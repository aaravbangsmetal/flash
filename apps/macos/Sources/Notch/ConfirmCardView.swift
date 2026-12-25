import Design
import SwiftUI

/// The question with Deny (Esc) and Allow (⌘↩). The notch card and the card
/// at the target share it, so both read and behave the same.
@MainActor
struct ConfirmContent: View {
    let confirm: NotchConfirm
    let secondary: Color
    let onConfirm: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(confirm.text)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Flash asks before this kind of step.")
                        .font(.caption)
                        .foregroundStyle(secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: Tokens.Spacing.s) {
                Spacer(minLength: 0)
                Button("Deny") { onConfirm(false) }
                    .keyboardShortcut(.escape, modifiers: [])
                    .buttonStyle(.bordered)
                    .help("Deny (Esc)")
                Button("Allow") { onConfirm(true) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .help("Allow (⌘↩)")
            }
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Flash is asking")
    }
}

/// The confirmation card shown at the target, next to Flash's cursor. It is
/// always full size and full opacity; no style request reaches it.
@MainActor
public struct ConfirmCardView: View {
    public let confirm: NotchConfirm
    public let onConfirm: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.notchPreviewMaterial) private var previewMaterial

    public init(confirm: NotchConfirm, onConfirm: @escaping (Bool) -> Void = { _ in }) {
        self.confirm = confirm
        self.onConfirm = onConfirm
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Layout.cardRadius, style: .continuous)
        ConfirmContent(
            confirm: confirm,
            secondary: contrast == .increased ? .primary : .secondary,
            onConfirm: onConfirm
        )
        .padding(Tokens.Spacing.l)
        .frame(width: Tokens.Confirm.cardWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if reduceTransparency || previewMaterial {
                // Offscreen captures can't rasterise Liquid Glass; they show
                // the same opaque surface Reduce Transparency uses.
                shape.fill(Color(nsColor: .windowBackgroundColor))
            }
        }
        .modifier(ConfirmGlass(enabled: !(reduceTransparency || previewMaterial), shape: shape))
        .overlay {
            if reduceTransparency || previewMaterial || contrast == .increased {
                shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: Tokens.Cursor.outline)
            }
        }
    }
}

private struct ConfirmGlass<S: Shape>: ViewModifier {
    let enabled: Bool
    let shape: S

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.glassEffect(.regular, in: shape)
        } else {
            content
        }
    }
}
