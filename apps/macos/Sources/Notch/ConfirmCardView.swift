import Design
import SwiftUI

/// The question with Deny (Esc) and Allow (⌘↩). The notch card and the card
/// at the target share it, so both read and behave the same.
@MainActor
struct ConfirmContent: View {
    let confirm: NotchConfirm
    let secondary: Color
    let onConfirm: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    /// Moves VoiceOver to the question when the card appears, so the user
    /// hears what is being asked before the two answers.
    @AccessibilityFocusState private var questionFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.headline)
                    .foregroundStyle(contrast == .increased ? Color.primary : Color.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(confirm.text)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(NotchAccessibility.confirmCaption)
                        .font(.caption)
                        .foregroundStyle(secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityFocused($questionFocused)
            }
            HStack(spacing: Tokens.Spacing.s) {
                Spacer(minLength: 0)
                Button("Deny") { onConfirm(false) }
                    .keyboardShortcut(NotchAccessibility.confirmDenyShortcut)
                    .buttonStyle(.bordered)
                    .help("Deny (Esc)")
                    .accessibilityHint(NotchAccessibility.denyHint)
                Button("Allow") { onConfirm(true) }
                    .keyboardShortcut(NotchAccessibility.confirmAllowShortcut)
                    .buttonStyle(.borderedProminent)
                    .help("Allow (⌘↩)")
                    .accessibilityHint(NotchAccessibility.allowHint)
            }
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NotchAccessibility.confirmBandLabel)
        .onAppear { questionFocused = true }
    }
}

/// The confirmation card shown at the target, next to Flash's cursor. It is
/// a native macOS alert-style panel: system window background, a hairline
/// separator and standard buttons. It is always full size and full opacity;
/// no style request reaches it.
@MainActor
public struct ConfirmCardView: View {
    public let confirm: NotchConfirm
    public let onConfirm: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    public init(confirm: NotchConfirm, onConfirm: @escaping (Bool) -> Void = { _ in }) {
        self.confirm = confirm
        self.onConfirm = onConfirm
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Confirm.cornerRadius, style: .continuous)
        ConfirmContent(
            confirm: confirm,
            secondary: contrast == .increased ? .primary : .secondary,
            onConfirm: onConfirm
        )
        .padding(Tokens.Spacing.l)
        .frame(width: Tokens.Confirm.cardWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
        .overlay {
            shape.strokeBorder(
                Color(nsColor: contrast == .increased ? .labelColor : .separatorColor),
                lineWidth: contrast == .increased ? Tokens.Cursor.outline : 1
            )
        }
    }
}
