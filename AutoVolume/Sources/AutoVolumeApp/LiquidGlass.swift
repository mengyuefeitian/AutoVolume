import SwiftUI
import AppKit

// Liquid Glass (macOS 26+) helpers. The app still deploys to macOS 14, so every use is gated with
// `#available`; older systems keep the previous material/bordered look.

extension View {
    /// Rounded Liquid Glass card on macOS 26+; unchanged on older systems.
    @ViewBuilder
    func liquidGlassCard(cornerRadius: CGFloat = 14) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self
        }
    }

    /// Glass button on macOS 26+ (prominent = tinted primary action), bordered buttons before that.
    @ViewBuilder
    func glassButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.glass) }
        } else {
            if prominent { self.buttonStyle(.borderedProminent) } else { self.buttonStyle(.bordered) }
        }
    }

    /// The pre-26 frosted background; on macOS 26+ the system's glass surface is used instead.
    @ViewBuilder
    func legacyMaterialBackground() -> some View {
        if #available(macOS 26.0, *) {
            self
        } else {
            self.background(.regularMaterial)
        }
    }
}

@MainActor
enum WindowPlacement {
    /// Centers `window` in the visible area (below the menu bar, above the Dock) of the screen the
    /// pointer is on, which is where the status-bar item that opened it lives.
    static func centerOnActiveScreen(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        window.layoutIfNeeded()
        var frame = window.frame
        frame.origin.x = (visible.midX - frame.width / 2).rounded()
        frame.origin.y = (visible.midY - frame.height / 2).rounded()
        window.setFrame(frame, display: true)
    }
}

@MainActor
enum GlassWindow {
    /// Content height added for the (transparent) title bar when content extends under it.
    static var titleBarInset: CGFloat {
        if #available(macOS 26.0, *) { return 28 } else { return 0 }
    }

    /// Concrete tint for a given appearance: dark in Dark mode, light in Light mode.
    ///
    /// Liquid Glass samples whatever sits behind the window. These windows are `.floating`, so a
    /// white page behind one makes the glass bright, while SwiftUI's `Color.primary` resolves from
    /// the *appearance* (white in Dark mode) — white text on a bright surface, unreadable.
    ///
    /// This deliberately returns a plain NSColor instead of a name-based dynamic colour:
    /// `NSGlassEffectView` resolves `tintColor` once when it builds its material recipe, so a
    /// dynamic colour stays stuck on the old appearance until something forces a redraw.
    /// Raise `alpha` if a very bright backdrop still washes the surface out.
    static func legibleTextTint(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark
            ? NSColor(calibratedWhite: 0.10, alpha: 0.72)
            : NSColor(calibratedWhite: 1.00, alpha: 0.72)
    }

    /// Puts `content` inside a Liquid Glass surface that fills the window (macOS 26+). Returns false on
    /// older systems so the caller keeps its regular content view controller.
    ///
    /// - Parameter legibleText: use the appearance-aware tinted glass for text-heavy windows.
    ///   The tint is rebuilt on appearance / key / activation changes so the surface never has
    ///   to wait for a click to become readable. `false` keeps the raw, fully adaptive glass.
    @discardableResult
    static func install(_ content: NSView, in window: NSWindow, legibleText: Bool = false) -> Bool {
        guard #available(macOS 26.0, *) else { return false }
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        let glass: NSGlassEffectView = legibleText ? LegibleGlassEffectView() : NSGlassEffectView()
        glass.cornerRadius = 0
        glass.contentView = content
        window.contentView = glass
        return true
    }
}

/// Holds notification tokens outside the `@MainActor` view so they can be torn down in a
/// nonisolated `deinit`.
private final class GlassObservationBag {
    private var tokens: [NSObjectProtocol] = []

    func replace(with newTokens: [NSObjectProtocol]) {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens = newTokens
    }

    deinit {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
    }
}

/// A glass surface that re-applies its tint whenever the rendering context changes.
///
/// `NSGlassEffectView` caches the material recipe derived from `tintColor`. Switching the system
/// appearance, moving a floating window over a bright backdrop, or changing key / app-active
/// state can leave that recipe stale — the surface stays washed out until the next user
/// interaction forces a redraw ("click to fix"). Rebuilding the tint on each transition, with a
/// colour resolved for the *current* effective appearance, removes that dependency on a click.
@available(macOS 26.0, *)
@MainActor
private final class LegibleGlassEffectView: NSGlassEffectView {
    private let observations = GlassObservationBag()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeTransitions()
        refreshTint()
        // The window is ordered in after `install`; refresh once more after first layout so the
        // recipe is built against the final backdrop.
        DispatchQueue.main.async { [weak self] in self?.refreshTint() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTint()
    }

    private func refreshTint() {
        let resolved = GlassWindow.legibleTextTint(for: effectiveAppearance)
        // Assigning an equal NSColor can be a no-op in AppKit; clear first so the cached recipe
        // is definitely rebuilt, then force a display pass.
        tintColor = nil
        tintColor = resolved
        needsDisplay = true
        // Semantic text colours inside the SwiftUI host can be cached the same way the glass
        // recipe is; redraw it too so text and surface always resolve from the same appearance.
        contentView?.needsDisplay = true
        displayIfNeeded()
    }

    private func observeTransitions() {
        guard let window else {
            observations.replace(with: [])
            return
        }
        let center = NotificationCenter.default
        let windowNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didResignMainNotification
        ]
        let appNames: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification
        ]
        var tokens: [NSObjectProtocol] = []
        for name in windowNames {
            tokens.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshTint() }
            })
        }
        for name in appNames {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshTint() }
            })
        }
        observations.replace(with: tokens)
    }
}
