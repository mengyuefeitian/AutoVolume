/// A window whose stacking level can be read and changed (NSWindow in the app; fakes in tests).
public protocol LevelAdjustableWindow: AnyObject {
    associatedtype Level: Equatable
    var level: Level { get set }
}

/// Keeps floating windows from covering an app-modal alert.
///
/// Sparkle shows its modal alerts ("You're up to date", errors) at normal level while our settings
/// and editor windows float. The floating window then hid the alert's buttons, and the app-modal
/// loop refused clicks everywhere else, so the whole app looked frozen. Lower the floating windows
/// before the alert runs and put them back once it is dismissed.
public final class ModalAlertWindowLevelGuard<Window: LevelAdjustableWindow> {
    private struct LoweredWindow {
        weak var window: Window?
    }

    private let floating: Window.Level
    private let normal: Window.Level
    private var lowered: [LoweredWindow] = []

    public init(floating: Window.Level, normal: Window.Level) {
        self.floating = floating
        self.normal = normal
    }

    /// Drops every window at exactly the floating level to normal. Other levels (status item,
    /// menus) are left alone.
    public func lowerFloatingWindows(in windows: [Window]) {
        for window in windows where window.level == floating {
            window.level = normal
            lowered.append(LoweredWindow(window: window))
        }
    }

    /// Re-floats the windows lowered by the last `lowerFloatingWindows` call that still exist.
    public func restore() {
        let windows = lowered.compactMap(\.window)
        lowered = []
        for window in windows {
            window.level = floating
        }
    }
}
