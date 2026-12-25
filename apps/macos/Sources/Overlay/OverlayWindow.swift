import AppKit
import CoreGraphics

/// The window settings one click-through overlay needs (docs/design.md ›
/// Flash's cursor, docs/phases.md › P1.2). Kept as data so the checks can
/// assert them without opening a window on a real display.
public enum OverlayWindowSpec {
    public static let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
    public static let level: NSWindow.Level = .screenSaver
    public static let collectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .stationary,
        .ignoresCycle,
    ]
    public static let ignoresMouseEvents = true
    public static let sharingType: NSWindow.SharingType = .none
    public static let isOpaque = false
    public static let hasShadow = false
    public static let hidesOnDeactivate = false
    public static let becomesKeyOnlyIfNeeded = true
}

/// A handle the presenter keeps for each display's overlay. Production is
/// `OverlayWindow`; the checks substitute a recording fake.
@MainActor
public protocol OverlayWindowHandle: AnyObject {
    func orderOut(_ sender: Any?)
    func orderFrontRegardless()
}

/// The one borderless, click-through window a display's overlay lives in.
/// It joins every Space, floats over full-screen apps and stays out of screen
/// captures.
@MainActor
final class OverlayWindow: NSPanel, OverlayWindowHandle {
    init(frame: CGRect, content: NSView) {
        super.init(
            contentRect: frame,
            styleMask: OverlayWindowSpec.styleMask,
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = OverlayWindowSpec.becomesKeyOnlyIfNeeded
        isReleasedWhenClosed = false
        isOpaque = OverlayWindowSpec.isOpaque
        backgroundColor = .clear
        hasShadow = OverlayWindowSpec.hasShadow
        ignoresMouseEvents = OverlayWindowSpec.ignoresMouseEvents
        sharingType = OverlayWindowSpec.sharingType
        hidesOnDeactivate = OverlayWindowSpec.hidesOnDeactivate
        animationBehavior = .none
        acceptsMouseMovedEvents = false
        level = OverlayWindowSpec.level
        collectionBehavior = OverlayWindowSpec.collectionBehavior
        contentView = content
        content.frame = CGRect(origin: .zero, size: frame.size)
        content.autoresizingMask = [.width, .height]
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
