import Foundation

public enum NTFSQuitPromptAction: Equatable, Sendable {
    case retry
    case cancel
    case quitAnyway
}

/// The dialog the App shows when a quit cannot go ahead (spec 6.5). Pure, so it is tested
/// without AppKit; the App turns it into an `NSAlert`.
public struct NTFSQuitPrompt: Equatable {
    public typealias Button = (title: String, action: NTFSQuitPromptAction)

    public var title: String
    public var message: String
    /// The first button is the default.
    public var buttons: [Button]

    /// Longest volume or process name shown before it is cut, counting the trailing `…`.
    static let maxNameLength = 40
    static let maxProcessLines = 8

    public init(title: String, message: String, buttons: [Button]) {
        self.title = title
        self.message = message
        self.buttons = buttons
    }

    public static func == (lhs: NTFSQuitPrompt, rhs: NTFSQuitPrompt) -> Bool {
        lhs.title == rhs.title && lhs.message == rhs.message &&
            lhs.buttons.map(\.title) == rhs.buttons.map(\.title) &&
            lhs.buttons.map(\.action) == rhs.buttons.map(\.action)
    }

    /// `.ready` → nil (quit). `.busy` → Retry Quit / Cancel, plus Quit Anyway when no
    /// process is named. `.unconfirmed` or nil (no answer) → Retry / Cancel / Quit Anyway.
    /// `language` nil uses the App's current language.
    public static func make(for outcome: NTFSQuitOutcome?, language: ResolvedLanguage? = nil) -> NTFSQuitPrompt? {
        let language = language ?? L10n.resolved
        func text(_ key: L10nKey, _ args: String...) -> String { L10n.t(key, args: args, in: language) }

        switch outcome {
        case .ready:
            return nil
        case .busy(let volumes):
            let names = volumes.map { truncated($0.volumeName) }
                .joined(separator: language == .zh || language == .ja ? "、" : ", ")
            let title = text(.quitBusyTitle, names)
            let retryQuit: Button = (text(.quitButtonRetryQuit), .retry)
            let cancel: Button = (text(.quitButtonCancel), .cancel)
            guard let list = processList(volumes, language: language) else {
                // No named holder means nothing the user can stop; without Quit Anyway they
                // could never quit or shut down (spec 6.5). It never unmounts.
                return NTFSQuitPrompt(title: title, message: text(.quitBusyNoProcessesMessage),
                                      buttons: [retryQuit, cancel, (text(.quitButtonQuitAnyway), .quitAnyway)])
            }
            return NTFSQuitPrompt(title: title, message: text(.quitBusyMessage, list), buttons: [retryQuit, cancel])
        case .unconfirmed, nil:
            return NTFSQuitPrompt(
                title: text(.quitUnconfirmedTitle),
                message: text(.quitUnconfirmedMessage),
                buttons: [(text(.quitButtonRetry), .retry), (text(.quitButtonCancel), .cancel),
                          (text(.quitButtonQuitAnyway), .quitAnyway)])
        }
    }

    /// One flat list across all volumes, a process holding several of them listed once.
    /// nil when no volume names a process.
    private static func processList(_ volumes: [NTFSBusyVolume], language: ResolvedLanguage) -> String? {
        var seen = Set<String>()
        var unique: [NTFSBusyProcess] = []
        for process in volumes.flatMap(\.processes) {
            let shortened = NTFSBusyProcess(pid: process.pid, name: truncated(process.name))
            if seen.insert("\(shortened.pid)\u{0}\(shortened.name)").inserted { unique.append(shortened) }
        }
        guard !unique.isEmpty else { return nil }
        let display = NTFSBusyProcesses.displayLines(unique, limit: maxProcessLines)
        var lines = display.lines
        if display.hiddenCount > 0 {
            lines.append(L10n.t(.quitBusyMore, args: [String(display.hiddenCount)], in: language))
        }
        return lines.joined(separator: "\n")
    }

    static func truncated(_ name: String) -> String {
        guard name.count > maxNameLength else { return name }
        return String(name.prefix(maxNameLength - 1)) + "…"
    }
}

/// Decides whether quitting has to ask the Agent first.
public enum NTFSQuitPreflight {
    /// True when there might be a live read-write NTFS mount. An unreadable mount record is
    /// not "no mounts": the flow runs and the Agent answers `.unconfirmed` if it can't tell either.
    public static func mightHaveLiveMounts(
        store: NTFSMountedVolumesStore = NTFSMountedVolumesStore(),
        isLive: (NTFSVolume) -> Bool = { NTFSLiveReadWriteMounts.isLive($0) }
    ) -> Bool {
        guard let volumes = try? store.load() else { return true }
        return volumes.contains(where: isLive)
    }
}

/// A one-shot "may quit" granted just before Sparkle relaunches for an approved update.
/// Sparkle's own terminate then goes through `applicationShouldTerminate`; without this the
/// user would see the same dialog again (e.g. after Quit Anyway, the disk is still mounted).
/// It expires so an aborted install doesn't let a much later quit skip the check.
public struct NTFSQuitApproval {
    private let window: TimeInterval
    private var expiresAt: Date?

    public init(window: TimeInterval) {
        self.window = window
    }

    public mutating func grant(now: Date = Date()) {
        expiresAt = now.addingTimeInterval(window)
    }

    public mutating func clear() {
        expiresAt = nil
    }

    /// True at most once per grant, and only before the window ends.
    public mutating func consume(now: Date = Date()) -> Bool {
        defer { expiresAt = nil }
        guard let expiresAt else { return false }
        return now < expiresAt
    }
}
