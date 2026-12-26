import Foundation

/// The update feed URL and public EdDSA key the bundle was built with.
/// `scripts/bundle` writes them to Info.plist from `FLASH_FEED_URL` and
/// `FLASH_PUBLIC_ED_KEY`; nothing here is secret.
public struct UpdateConfiguration: Equatable, Sendable {
    /// Info.plist key Sparkle reads the appcast URL from.
    public static let feedURLKey = "SUFeedURL"
    /// Info.plist key Sparkle reads the public EdDSA key from.
    public static let publicKeyKey = "SUPublicEDKey"
    /// Info.plist key that enables scheduled update checks without a prompt.
    public static let automaticChecksKey = "SUEnableAutomaticChecks"
    /// Info.plist key for the seconds between scheduled checks.
    public static let checkIntervalKey = "SUScheduledCheckInterval"

    public let feedURL: URL?
    public let publicKey: String?

    public init(feedURL: URL?, publicKey: String?) {
        self.feedURL = feedURL
        self.publicKey = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static let disabled = UpdateConfiguration(feedURL: nil, publicKey: nil)

    public static var current: UpdateConfiguration {
        UpdateConfiguration(bundle: .main)
    }

    public init(bundle: Bundle) {
        self.init(infoDictionary: bundle.infoDictionary)
    }

    public init(infoDictionary info: [String: Any]?) {
        let urlString = info?[Self.feedURLKey] as? String
        let key = info?[Self.publicKeyKey] as? String
        self.init(feedURL: urlString.flatMap(URL.init(string:)), publicKey: key)
    }

    /// Updates run only when a feed URL and a well-formed public key exist.
    public var isConfigured: Bool {
        guard let feedURL, let publicKey else { return false }
        return Self.isValidFeedURL(feedURL) && UpdateSignature.isValidPublicKey(publicKey)
    }

    /// Updates download executable code, so the feed must be HTTPS.
    public static func isValidFeedURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host() ?? "").isEmpty
    }
}
