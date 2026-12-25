import Design
import SwiftUI

/// About: version, licenses and links.
@MainActor
public struct AboutSettingsPage: View {
    private let appInfo: AppInfo
    private let coreVersion: String
    private let links: AboutLinks

    public init(appInfo: AppInfo, coreVersion: String, links: AboutLinks = .project) {
        self.appInfo = appInfo
        self.coreVersion = coreVersion
        self.links = links
    }

    public var body: some View {
        Form {
            Section {
                HStack(spacing: Tokens.Spacing.l) {
                    Image(systemName: "sparkles")
                        .font(.largeTitle)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text("Flash")
                            .font(.title2)
                        Text("Version \(appInfo.version) (\(appInfo.build))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, Tokens.Spacing.s)
            }

            Section("Version") {
                LabeledContent("App", value: "\(appInfo.version) (\(appInfo.build))")
                LabeledContent("Core", value: coreVersion.isEmpty ? "Unavailable" : coreVersion)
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
                }
                if let license = links.license {
                    Link(destination: license) {
                        LabeledContent("License (MIT)", value: "MIT")
                    }
                }
                if let issues = links.issues {
                    Link(destination: issues) {
                        LabeledContent("Report an Issue", value: "GitHub")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
