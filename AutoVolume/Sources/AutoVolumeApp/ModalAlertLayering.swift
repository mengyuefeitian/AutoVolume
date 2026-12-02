import AppKit
import AutoVolumeShared

extension NSWindow: @retroactive @MainActor LevelAdjustableWindow {}

/// Every app-modal alert must go through here. Our settings/editor windows float, while alerts open at
/// normal level: a floating window would cover the alert's buttons and the app-modal loop blocks every
/// other click, so the app looks frozen. Floating windows are lowered for the alert's lifetime.
@MainActor
enum ModalAlertLayering {
    private static let levelGuard = ModalAlertWindowLevelGuard<NSWindow>(floating: .floating, normal: .normal)

    static func willShowAlert() {
        NSApp.activate(ignoringOtherApps: true)
        levelGuard.lowerFloatingWindows(in: NSApp.windows)
    }

    static func didShowAlert() {
        levelGuard.restore()
    }

    @discardableResult
    static func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        willShowAlert()
        defer { didShowAlert() }
        return alert.runModal()
    }
}
