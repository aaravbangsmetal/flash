import Design
import SwiftUI

/// The live permission rows, used by Settings › Permissions and the
/// first-launch permissions step.
@MainActor
public struct PermissionsPanel: View {
    /// The footer copy. Accessibility applies live; only Screen Recording may
    /// wait for a relaunch (issue #41).
    public static let footerText = """
    Flash checks these while this page is open, so a row turns green as soon as you allow it in System Settings. Accessibility applies right away. Screen Recording may need Flash to restart.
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

    var body: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            Image(systemName: kind.systemImage)
                .font(.title3)
                .foregroundStyle(state.isGranted ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(kind.title)
                    .font(.body)
                Text(kind.purpose)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Tokens.Spacing.s)
            Label(state.label, systemImage: state.systemImage)
                .font(.callout)
                .foregroundStyle(statusColor)
                .fixedSize(horizontal: true, vertical: false)
            if state != .granted {
                Button(state == .notDetermined ? "Allow…" : "Open Settings…") {
                    if state == .notDetermined {
                        request()
                    } else {
                        openSettings()
                    }
                }
            }
        }
        .padding(.vertical, Tokens.Spacing.xs)
    }

    private var statusColor: Color {
        switch state {
        case .granted: .green
        case .denied: .orange
        case .notDetermined: .secondary
        }
    }
}
