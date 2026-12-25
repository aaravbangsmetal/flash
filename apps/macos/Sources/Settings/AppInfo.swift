import Foundation

/// The bundled app's version, shown in About. Tests pass their own values.
public struct AppInfo: Equatable, Sendable {
    public let version: String
    public let build: String

    public init(version: String, build: String) {
        self.version = version
        self.build = build
    }

    public static var current: AppInfo {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return AppInfo(version: version, build: build)
    }
}
