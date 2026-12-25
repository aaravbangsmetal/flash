import Foundation

/// The project's own pages, linked from About.
public struct AboutLinks: Equatable, Sendable {
    public let source: URL?
    public let license: URL?
    public let issues: URL?

    public init(source: URL?, license: URL?, issues: URL?) {
        self.source = source
        self.license = license
        self.issues = issues
    }

    public static var project: AboutLinks {
        let repository = "https://github.com/aaravbangsmetal/flash"
        return AboutLinks(
            source: URL(string: repository),
            license: URL(string: "\(repository)/blob/main/LICENSE"),
            issues: URL(string: "\(repository)/issues")
        )
    }
}
