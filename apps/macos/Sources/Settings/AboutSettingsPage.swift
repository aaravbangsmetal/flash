import Design
import SwiftUI
import Updates

/// About: version, licenses and links.
@MainActor
public struct AboutSettingsPage: View {
    private let appInfo: AppInfo
    private let coreVersion: String
    private let links: AboutLinks
    private let updates: any UpdateChecking

    public init(
        appInfo: AppInfo,
        coreVersion: String,
        links: AboutLinks = .project,
        updates: any UpdateChecking = Updater.shared
    ) {
        self.appInfo = appInfo
        self.coreVersion = coreVersion
        self.links = links
        self.updates = updates
    }

    public var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text("Flash")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("Version \(appInfo.version) (\(appInfo.build))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, Tokens.Spacing.s)
            }

            Section("Version") {
                LabeledContent("App", value: "\(appInfo.version) (\(appInfo.build))")
                LabeledContent("Core", value: coreVersion.isEmpty ? "Unavailable" : coreVersion)
            }

            Section {
                Button("Check for Updates…") {
                    updates.checkForUpdates()
                }
                .disabled(!updates.isConfigured)
                .accessibilityHint(SettingsAccessibility.checkForUpdatesHint)
                if !updates.isConfigured {
                    Text("This build can't check for updates.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Updates")
            } footer: {
                if updates.isConfigured {
                    Text("Flash checks for updates automatically.")
                }
            }

            Section("Licenses") {
                Text("Flash is open source under the MIT License. Its third-party dependencies and their licenses are listed in the project's repository.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("Links") {
                if let source = links.source {
                    Link(destination: source) {
                        LabeledContent("Source Code", value: source.host() ?? "Open")
                    }
                    .accessibilityHint(SettingsAccessibility.linkHint)
                }
                if let license = links.license {
                    Link(destination: license) {
                        LabeledContent("License (MIT)", value: "MIT")
                    }
                    .accessibilityHint(SettingsAccessibility.linkHint)
                }
                if let issues = links.issues {
                    Link(destination: issues) {
                        LabeledContent("Report an Issue", value: "GitHub")
                    }
                    .accessibilityHint(SettingsAccessibility.linkHint)
                }
            }
        }
        .formStyle(.grouped)
    }
}
