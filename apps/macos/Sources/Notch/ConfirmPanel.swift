import AppKit
import SwiftUI

/// The window for the confirmation card at its target. It uses the notch
/// panel's options (every Space, over full-screen apps, out of screen
/// captures), takes clicks, and can become key without activating Flash so
/// Esc and ⌘↩ reach the card.
@MainActor
final class ConfirmPanel: NSPanel {
    private let host = NSHostingView(rootView: AnyView(EmptyView()))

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
        ignoresMouseEvents = false
        // The system window shadow follows the card's rounded glass.
        hasShadow = true
        contentView = host
    }

    /// Loads the question without showing it, so it can be measured first.
    func prepare(confirm: NotchConfirm, onConfirm: @escaping (Bool) -> Void) {
        host.rootView = AnyView(ConfirmCardView(confirm: confirm, onConfirm: onConfirm))
        host.layoutSubtreeIfNeeded()
    }

    /// The card's measured size at its token width.
    var cardSize: CGSize {
        host.fittingSize
    }
}
