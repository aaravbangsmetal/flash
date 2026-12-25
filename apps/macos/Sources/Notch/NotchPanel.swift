import AppKit
import SwiftUI

/// Window options that make the notch float over every Space and full-screen
/// app and stay out of screen captures. Exposed so checks can verify them
/// without opening a window.
public enum NotchPanelDefaults {
    public static let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
    public static let level: NSWindow.Level = .statusBar
    public static let collectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .stationary,
        .ignoresCycle,
        .canJoinAllApplications,
    ]
    public static let sharingType: NSWindow.SharingType = .none

    @MainActor
    static func apply(to panel: NSPanel) {
        panel.level = level
        panel.collectionBehavior = collectionBehavior
        panel.sharingType = sharingType
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = false
        panel.animationBehavior = .none
    }
}

@MainActor
final class NotchPanel: NSPanel {
    /// The confirm card needs key equivalents for Esc and ⌘↩ without
    /// activating Flash or taking main-window status.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    convenience init() {
        self.init(
            contentRect: .zero,
            styleMask: NotchPanelDefaults.styleMask,
            backing: .buffered,
            defer: false
        )
        NotchPanelDefaults.apply(to: self)
    }
}

/// The panel's content view. It stays top-left anchored while the window is
/// tight around an interactive card, so SwiftUI always lays out at full size
/// and the window clips the rest.
@MainActor
final class NotchContentView: NSView {
    override var isFlipped: Bool { true }
}

/// The panel may shrink to the card; only the card's current rect is clickable.
@MainActor
final class NotchHostingView: NSHostingView<NotchRootView> {
    var interactiveRect: CGRect?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let interactiveRect else { return nil }
        let local = convert(point, from: superview)
        let rootPoint = CGPoint(
            x: local.x,
            y: isFlipped ? local.y : bounds.height - local.y
        )
        guard interactiveRect.contains(rootPoint) else { return nil }
        return super.hitTest(point)
    }
}
