import Design
import SwiftUI

/// The live permission rows, used by Settings › Permissions and the
/// first-launch permissions step.
@MainActor
public struct PermissionsPanel: View {
    /// The footer copy. Accessibility applies live; only Screen Recording may
    /// wait for a relaunch (issue #41).
    public static let footerText = """
    Flash checks these while this page is open, so a row turns green as soon as you allow it in System Settings. Accessibility applies right away. Screen Recording may need Flash to restart. If Flash isn't listed for Screen Recording, add this app with + in that list.
    """

    @State private var model: PermissionsModel

    public init(service: (any PermissionService)? = nil) {
        let resolved = service ?? SystemPermissionService()
        _model = State(initialValue: PermissionsModel(service: resolved))
    }

    public var body: some View {
        Form {
            Section {
                ForEach(PermissionKind.allCases) { kind in
                    PermissionRow(
                        kind: kind,
                        state: model.state(for: kind),
                        request: {
                            Task { await model.request(kind) }
                        },
                        openSettings: {
                            model.openSettings(for: kind)
                        }
                    )
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text(Self.footerText)
            }
        }
        .formStyle(.grouped)
        .task {
            await model.poll()
        }
    }
}

private struct PermissionRow: View {
    let kind: PermissionKind
    let state: PermissionState
    let request: () -> Void
    let openSettings: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            Image(systemName: kind.systemImage)
                .font(.title3)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(kind.title)
                    .font(.body)
                Text(kind.purpose)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(SettingsAccessibility.permissionLabel(kind))
            .accessibilityValue(SettingsAccessibility.permissionStatus(state))
            Spacer(minLength: Tokens.Spacing.s)
            // The visible status carries words, never colour alone; the row
            // above exposes the same words as its value.
            Label(state.label, systemImage: state.systemImage)
                .font(.callout)
                .foregroundStyle(statusColor)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            if state != .granted {
                Button(state == .notDetermined ? "Allow…" : "Open Settings…") {
                    if state == .notDetermined {
                        request()
                    } else {
                        openSettings()
                    }
                }
                .accessibilityLabel(
                    SettingsAccessibility.permissionActionLabel(kind: kind, state: state)
                )
                .accessibilityHint(
                    SettingsAccessibility.permissionActionHint(kind: kind, state: state)
                )
            }
        }
        .padding(.vertical, Tokens.Spacing.xs)
    }

    private var statusColor: Color {
        if contrast == .increased { return .primary }
        switch state {
        case .granted: return .green
        case .denied: return .orange
        case .notDetermined: return .secondary
        }
    }

    private var iconColor: Color {
        if contrast == .increased { return .primary }
        return state.isGranted ? .green : .secondary
    }
}
