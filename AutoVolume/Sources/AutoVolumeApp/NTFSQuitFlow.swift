import AppKit
import AutoVolumeShared

/// Spec 6.5 safe quit, App side. Before the App quits (menu Quit, logout/shutdown, or a
/// Sparkle relaunch) the Agent unmounts every read-write NTFS disk without forcing and hands
/// it back read-only. A busy disk, or one the Agent can't confirm idle, keeps the App running
/// and shows a dialog; only "Quit Anyway" (offered when idleness is unconfirmed, or when a busy
/// disk names no process) quits without unmounting, which leaves the disk mounted read-write so
/// no transfer is interrupted.
@MainActor
final class NTFSQuitFlow {
    /// How long the Agent may take to check and unmount the disks.
    nonisolated static let prepareTimeout: TimeInterval = 30

    /// How long a relaunch approval covers the terminate Sparkle sends after `installHandler`.
    static let approvalWindow: TimeInterval = 10

    private let socketPath: String
    private let logger = AutoVolumeLogger.shared
    private(set) var isRunning = false
    private var relaunchApproval = NTFSQuitApproval(window: NTFSQuitFlow.approvalWindow)

    init(socketPath: String = NTFSQuitChannel.defaultSocketPath) {
        self.socketPath = socketPath
    }

    /// False only when the mount records load and none of them is a live read-write mount.
    static func mightHaveLiveMounts() -> Bool {
        NTFSQuitPreflight.mightHaveLiveMounts()
    }

    /// Call immediately before Sparkle's `installHandler`, after an `.update` flow said "may quit".
    func grantRelaunchApproval() {
        relaunchApproval.grant()
    }

    /// True once, within `approvalWindow` of `grantRelaunchApproval()`.
    func consumeRelaunchApproval() -> Bool {
        relaunchApproval.consume()
    }

    /// Calls `completion(true)` when the App may quit, `completion(false)` when it must stay.
    /// `reason` is only for the Agent's and our logs. One flow at a time: a second call while
    /// one is running gets `false`.
    ///
    /// `completion` always runs later on the main queue, never inside this call: the caller may
    /// be `applicationShouldTerminate`, which must return `.terminateLater` before anyone replies.
    func run(reason: NTFSQuitReason, completion: @escaping (Bool) -> Void) {
        let deliver: (Bool) -> Void = { canQuit in
            DispatchQueue.main.async { completion(canQuit) }
        }
        // Resets `isRunning` in the same main-queue block that calls `completion`, so no second flow can
        // start in between.
        let finish: (Bool) -> Void = { [weak self] canQuit in
            DispatchQueue.main.async {
                self?.isRunning = false
                completion(canQuit)
            }
        }
        guard !isRunning else {
            logger.info("NTFS quit (\(reason.rawValue)) ignored: a quit check is already running")
            deliver(false)
            return
        }
        relaunchApproval.clear()
        guard Self.mightHaveLiveMounts() else {
            deliver(true)
            return
        }
        isRunning = true
        logger.info("NTFS quit (\(reason.rawValue)) asking the Agent to prepare")
        prepare(reason: reason, completion: finish)
    }

    private func prepare(reason: NTFSQuitReason, completion: @escaping (Bool) -> Void) {
        let path = socketPath
        Task { @MainActor in
            // Off the main thread: the Agent may take up to `prepareTimeout` to answer.
            let outcome = await Task.detached {
                NTFSQuitChannelClient.send(.init(command: .prepare, reason: reason), path: path,
                                           timeout: Self.prepareTimeout)
            }.value
            self.handle(outcome, reason: reason, completion: completion)
        }
    }

    private func handle(_ outcome: NTFSQuitOutcome?, reason: NTFSQuitReason, completion: @escaping (Bool) -> Void) {
        logger.info("NTFS quit (\(reason.rawValue)) Agent answer: \(Self.describe(outcome))")
        guard let prompt = NTFSQuitPrompt.make(for: outcome) else {
            completion(true)
            return
        }
        switch showModal(prompt) {
        case .retry:
            logger.info("NTFS quit (\(reason.rawValue)): user chose Retry")
            prepare(reason: reason, completion: completion)
        case .cancel:
            logger.info("NTFS quit (\(reason.rawValue)): user cancelled; the App keeps running")
            relaunchApproval.clear()
            sendCancel(reason: reason)
            completion(false)
        case .quitAnyway:
            logger.warning("NTFS quit (\(reason.rawValue)): user chose Quit Anyway; read-write disks stay mounted")
            completion(true)
        }
    }

    private func showModal(_ prompt: NTFSQuitPrompt) -> NTFSQuitPromptAction {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        for button in prompt.buttons {
            let added = alert.addButton(withTitle: button.title)
            // A localized "取消" doesn't get Escape automatically.
            if button.action == .cancel { added.keyEquivalent = "\u{1b}" }
        }
        let response = ModalAlertLayering.runModal(alert)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard prompt.buttons.indices.contains(index) else { return .cancel }
        return prompt.buttons[index].action
    }

    /// Ends the Agent's quitting state and remounts read-write anything already handed back.
    /// Fire and forget: the App keeps running either way.
    private func sendCancel(reason: NTFSQuitReason) {
        let path = socketPath
        let logger = logger
        Task.detached {
            let answer = NTFSQuitChannelClient.send(.init(command: .cancel, reason: reason), path: path,
                                                    timeout: Self.prepareTimeout)
            if answer == nil {
                logger.warning("NTFS quit cancel (\(reason.rawValue)) got no answer from the Agent")
            }
        }
    }

    private nonisolated static func describe(_ outcome: NTFSQuitOutcome?) -> String {
        switch outcome {
        case .ready: return "ready"
        case .busy(let volumes): return "busy(\(volumes.map(\.volumeName).joined(separator: ", ")))"
        case .unconfirmed(let detail): return "unconfirmed(\(detail))"
        case nil: return "no answer"
        }
    }
}
