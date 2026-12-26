import CryptoKit
import Design
import Foundation
import Settings
import SwiftUI
import Updates

/// P2.9 auto-update checks: appcast parsing, version order, channel and
/// architecture selection, feed configuration and EdDSA signatures. The live
/// update is not run here: it needs a published release and a Developer ID
/// signed app.
@MainActor
enum UpdaterChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("updater.version-order") { try checkVersionOrder() }
        registry.add("updater.appcast-parse") { try checkAppcastParse() }
        registry.add("updater.channel-policy") { try checkChannelPolicy() }
        registry.add("updater.selection") { try checkSelection() }
        registry.add("updater.configuration") { try checkConfiguration() }
        registry.add("updater.signature") { try checkSignature() }
        registry.add("updater.start-disabled") { try checkStartDisabled() }
        registry.add("updater.package-appcast") { try checkPackageAppcast() }

        registry.addSurface("settings-about-updates", size: CGSize(width: 560, height: 760)) {
            AnyView(
                SnapshotSurface(size: CGSize(width: 560, height: 760)) {
                    AboutSettingsPage(
                        appInfo: AppInfo(version: "0.1.0", build: "1"),
                        coreVersion: "0.1.0",
                        links: .project,
                        updates: FakeUpdateChecker(isConfigured: true)
                    )
                }
            )
        }
    }

    // MARK: Version order

    private static func checkVersionOrder() throws {
        try expectUpdater(VersionComparison.compare("0.10.0", "0.9.0") == .orderedDescending, "0.10 beats 0.9")
        try expectUpdater(VersionComparison.compare("1.0", "1.0.0") == .orderedSame, "missing components are zero")
        try expectUpdater(VersionComparison.compare("0.0.1", "0.0.0") == .orderedDescending, "patch bump")
        try expectUpdater(VersionComparison.compare("0.1.0", "0.1.1") == .orderedAscending, "older patch")
        try expectUpdater(VersionComparison.compare("1.0.0-beta.1", "1.0.0") == .orderedAscending, "pre-release is older")
        try expectUpdater(VersionComparison.compare("1.0.0", "1.0.0-beta.1") == .orderedDescending, "release is newer")
        try expectUpdater(VersionComparison.compare("1.0.0-beta.2", "1.0.0-beta.10") == .orderedAscending, "beta.2 before beta.10")
        try expectUpdater(VersionComparison.compare("1.0.0-alpha", "1.0.0-beta") == .orderedAscending, "alpha before beta")
        try expectUpdater(VersionComparison.compare("1.0.0-1", "1.0.0-alpha") == .orderedAscending, "numeric identifier is lower")
        try expectUpdater(VersionComparison.compare("1.0.0+build.9", "1.0.0+build.1") == .orderedSame, "build metadata is ignored")
        try expectUpdater(VersionComparison.compare(" 0.2.0 ", "0.2.0") == .orderedSame, "whitespace is trimmed")

        try expectUpdater(VersionComparison.compareBuilds("10", "9") == .orderedDescending, "builds compare as numbers")
        try expectUpdater(VersionComparison.compareBuilds("42", "42") == .orderedSame, "equal builds")
        try expectUpdater(VersionComparison.compareBuilds("7", "42") == .orderedAscending, "older build")
        try expectUpdater(VersionComparison.compareBuilds("", "1") == .orderedAscending, "missing build is oldest")
    }

    // MARK: Appcast

    private static func checkAppcastParse() throws {
        let appcast = try AppcastParser.parse(Data(appcastFixture.utf8))
        try expectUpdater(appcast.items.count == 6, "parsed \(appcast.items.count) items")

        let first = appcast.items[0]
        try expectUpdater(first.title == "Flash 0.2.0", "title \(first.title)")
        try expectUpdater(first.version == "42", "sparkle:version")
        try expectUpdater(first.shortVersion == "0.2.0", "sparkle:shortVersionString")
        try expectUpdater(first.channel == "beta", "channel")
        try expectUpdater(
            first.downloadURL?.absoluteString == "https://github.com/aaravbangsmetal/flash/releases/download/v0.2.0/Flash-0.2.0.zip",
            "download URL \(String(describing: first.downloadURL))"
        )
        try expectUpdater(first.signature == validSignature, "edSignature")
        try expectUpdater(first.length == 12345, "length")
        try expectUpdater(first.minimumSystemVersion == "26.0", "minimum system version")
        try expectUpdater(first.hardwareRequirements == "arm64", "hardware requirements")
        try expectUpdater(first.releaseNotes?.contains("Fixes") == true, "release notes \(String(describing: first.releaseNotes))")
        try expectUpdater(first.isInstallable, "first item is installable")

        let stable = appcast.items[1]
        try expectUpdater(stable.channel == nil, "missing channel is the default channel")
        try expectUpdater(stable.shortVersion == "0.1.1", "short version")
        try expectUpdater(stable.isInstallable, "stable item is installable")

        let unsigned = appcast.items[2]
        try expectUpdater(!unsigned.isInstallable, "an item without a signature is not installable")

        let insecure = appcast.items[3]
        try expectUpdater(
            insecure.downloadURL?.scheme == "http" && !insecure.isInstallable,
            "an http download is not installable"
        )

        let prefixed = appcast.items[4]
        try expectUpdater(prefixed.version == "7", "sparkle prefix stripped from version")
        try expectUpdater(prefixed.channel == nil, "no channel")

        let notesLink = appcast.items[5]
        try expectUpdater(
            notesLink.releaseNotesLink?.absoluteString.hasSuffix("Flash-0.1.0.html") == true,
            "release notes link"
        )

        let empty = try AppcastParser.parse(Data("<rss><channel><title>Flash</title></channel></rss>".utf8))
        try expectUpdater(empty.items.isEmpty, "empty feed has no items")

        do {
            _ = try AppcastParser.parse(Data("not xml".utf8))
            throw CheckFailure("invalid XML should throw")
        } catch let error as AppcastError {
            try expectUpdater(error == .invalidXML, "error \(error)")
        }
    }

    // MARK: Channels

    private static func checkChannelPolicy() throws {
        try expectUpdater(UpdateChannelPolicy.allowedChannels(forVersion: "0.1.0") == ["beta"], "0.x sees beta")
        try expectUpdater(UpdateChannelPolicy.allowedChannels(forVersion: "0.0.1") == ["beta"], "0.0.x sees beta")
        try expectUpdater(UpdateChannelPolicy.allowedChannels(forVersion: "1.0.0-beta.1") == ["beta"], "pre-release sees beta")
        try expectUpdater(UpdateChannelPolicy.allowedChannels(forVersion: "1.0.0") == [], "1.0 sees the default channel only")
        try expectUpdater(UpdateChannelPolicy.allowedChannels(forVersion: "2.1.0") == [], "2.x sees the default channel only")
        try expectUpdater(UpdateChannelPolicy.allowedChannels(forVersion: " 0.2.0 ") == ["beta"], "whitespace is trimmed")

        try expectUpdater(UpdateChannelPolicy.channel(forVersion: "0.2.0") == "beta", "0.x appcast channel")
        try expectUpdater(UpdateChannelPolicy.channel(forVersion: "1.0.0") == nil, "stable appcast channel")
    }

    // MARK: Selection

    private static func checkSelection() throws {
        let appcast = try AppcastParser.parse(Data(selectionFixture.utf8))

        let preview = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "1",
            currentSystemVersion: "26.1",
            architecture: "arm64",
            allowedChannels: UpdateChannelPolicy.allowedChannels(forVersion: "0.1.0")
        )
        try expectUpdater(preview?.version == "42", "picked build \(String(describing: preview?.version))")
        try expectUpdater(preview?.shortVersion == "0.2.0", "picked version")

        // A 1.0 build does not get beta-channel items.
        let stable = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "40",
            currentSystemVersion: "26.1",
            architecture: "arm64",
            allowedChannels: UpdateChannelPolicy.allowedChannels(forVersion: "1.0.0")
        )
        try expectUpdater(stable?.version == "41", "default-channel release is still offered")
        try expectUpdater(stable?.channel == nil, "stable build did not get a beta item")

        // The beta build 43 requires macOS 27 and build 44 requires an Intel Mac.
        let older = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "40",
            currentSystemVersion: "26.1",
            architecture: "arm64",
            allowedChannels: ["beta"]
        )
        try expectUpdater(older?.version == "42", "macOS 26 skips the 27-only build: \(String(describing: older?.version))")

        let newerOS = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "40",
            currentSystemVersion: "27.0",
            architecture: "arm64",
            allowedChannels: ["beta"]
        )
        try expectUpdater(newerOS?.version == "43", "macOS 27 gets build 43: \(String(describing: newerOS?.version))")

        // x86_64 must not pick an arm64-only build.
        let intel = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "40",
            currentSystemVersion: "26.1",
            architecture: "x86_64",
            allowedChannels: ["beta"]
        )
        try expectUpdater(intel?.version == "44", "Intel gets its own build: \(String(describing: intel?.version))")

        // Current build and older builds are not offered.
        let upToDate = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "42",
            currentSystemVersion: "27.0",
            architecture: "arm64",
            allowedChannels: ["beta"]
        )
        try expectUpdater(upToDate?.version == "43", "only newer builds")

        let current = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "43",
            currentSystemVersion: "27.0",
            architecture: "arm64",
            allowedChannels: ["beta"]
        )
        try expectUpdater(current == nil, "nothing newer than 43")

        // Unsigned and http-only feeds are never chosen; ties pick the higher short version.
        let broken = Appcast(items: [
            AppcastItem(
                title: "Unsigned",
                version: "99",
                shortVersion: "9.9.0",
                downloadURL: URL(string: "https://example.com/Flash-9.9.zip"),
                signature: nil
            ),
            AppcastItem(
                title: "Insecure",
                version: "98",
                shortVersion: "9.8.0",
                downloadURL: URL(string: "http://example.com/Flash-9.8.zip"),
                signature: validSignature
            ),
            AppcastItem(
                title: "Same build, lower version",
                version: "50",
                shortVersion: "0.5.0",
                downloadURL: URL(string: "https://example.com/Flash-0.5.zip"),
                signature: validSignature
            ),
            AppcastItem(
                title: "Same build, higher version",
                version: "50",
                shortVersion: "0.5.1",
                downloadURL: URL(string: "https://example.com/Flash-0.5.1.zip"),
                signature: validSignature
            ),
        ])
        let best = UpdateSelector.bestItem(
            in: broken,
            currentBuild: "1",
            currentSystemVersion: "26.0",
            allowedChannels: []
        )
        try expectUpdater(best?.shortVersion == "0.5.1", "tie break \(String(describing: best?.shortVersion))")
    }

    // MARK: Configuration

    private static func checkConfiguration() throws {
        // Ed25519 public key: 32 raw bytes in base64.
        let publicKey = Data(repeating: 0xAB, count: 32).base64EncodedString()
        guard let feed = URL(string: "https://raw.githubusercontent.com/aaravbangsmetal/flash/appcast/appcast.xml"),
              let insecureFeed = URL(string: "http://example.com/appcast.xml"),
              let fileFeed = URL(string: "file:///tmp/appcast.xml")
        else {
            throw CheckFailure("could not build fixture URLs")
        }

        let configured = UpdateConfiguration(feedURL: feed, publicKey: publicKey)
        try expectUpdater(configured.isConfigured, "valid feed and key are configured")
        try expectUpdater(!UpdateConfiguration.disabled.isConfigured, "disabled is not configured")
        try expectUpdater(
            !UpdateConfiguration(feedURL: feed, publicKey: nil).isConfigured,
            "missing key is not configured"
        )
        try expectUpdater(
            !UpdateConfiguration(feedURL: nil, publicKey: publicKey).isConfigured,
            "missing feed is not configured"
        )
        try expectUpdater(
            !UpdateConfiguration(feedURL: insecureFeed, publicKey: publicKey).isConfigured,
            "http feed is refused"
        )
        try expectUpdater(
            !UpdateConfiguration(feedURL: feed, publicKey: "not-base64!!").isConfigured,
            "bad key is refused"
        )
        try expectUpdater(
            !UpdateConfiguration(feedURL: feed, publicKey: Data(repeating: 1, count: 16).base64EncodedString()).isConfigured,
            "short key is refused"
        )
        try expectUpdater(
            UpdateConfiguration.isValidFeedURL(feed),
            "https with a host is valid"
        )
        try expectUpdater(
            !UpdateConfiguration.isValidFeedURL(fileFeed),
            "file URL is refused"
        )

        let info: [String: Any] = [
            "SUFeedURL": "https://example.com/appcast.xml",
            "SUPublicEDKey": publicKey,
        ]
        let fromInfo = UpdateConfiguration(infoDictionary: info)
        try expectUpdater(fromInfo.isConfigured, "Info.plist keys are read")
        try expectUpdater(fromInfo.feedURL?.absoluteString == "https://example.com/appcast.xml", "feed URL from Info.plist")
        try expectUpdater(fromInfo.publicKey == publicKey, "public key from Info.plist")
        try expectUpdater(!UpdateConfiguration(infoDictionary: nil).isConfigured, "no Info.plist, no updates")

        // The keys `scripts/bundle` writes and Sparkle reads.
        try expectUpdater(UpdateConfiguration.feedURLKey == "SUFeedURL", "feed key")
        try expectUpdater(UpdateConfiguration.publicKeyKey == "SUPublicEDKey", "public key key")
        try expectUpdater(UpdateConfiguration.automaticChecksKey == "SUEnableAutomaticChecks", "automatic checks key")
        try expectUpdater(UpdateConfiguration.checkIntervalKey == "SUScheduledCheckInterval", "interval key")
    }

    // MARK: Signature

    private static func checkSignature() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let message = Data("Flash 0.2.0 archive bytes".utf8)
        let signature = try privateKey.signature(for: message).base64EncodedString()

        try expectUpdater(UpdateSignature.isValidPublicKey(publicKey), "public key is 32 bytes")
        try expectUpdater(UpdateSignature.isValidSignature(signature), "signature is 64 bytes")
        try expectUpdater(
            UpdateSignature.verify(signature: signature, for: message, publicKey: publicKey),
            "a real signature verifies"
        )
        try expectUpdater(
            !UpdateSignature.verify(signature: signature, for: Data("tampered".utf8), publicKey: publicKey),
            "a different payload fails"
        )
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        try expectUpdater(
            !UpdateSignature.verify(signature: signature, for: message, publicKey: otherKey),
            "another key fails"
        )
        let flipped = Data(base64Encoded: signature).map { data -> String in
            var copy = data
            copy[0] ^= 0x01
            return copy.base64EncodedString()
        } ?? ""
        try expectUpdater(
            !UpdateSignature.verify(signature: flipped, for: message, publicKey: publicKey),
            "a corrupted signature fails"
        )
        try expectUpdater(
            !UpdateSignature.verify(signature: "not base64", for: message, publicKey: publicKey),
            "malformed signature fails"
        )
        try expectUpdater(
            !UpdateSignature.verify(signature: signature, for: message, publicKey: "bad key"),
            "malformed key fails"
        )
        try expectUpdater(!UpdateSignature.isValidPublicKey(""), "empty key")
        try expectUpdater(!UpdateSignature.isValidSignature(""), "empty signature")
        try expectUpdater(
            !UpdateSignature.verify(signature: Data(repeating: 1, count: 10).base64EncodedString(), for: message, publicKey: publicKey),
            "short signature fails"
        )
    }

    // MARK: Updater

    private static func checkStartDisabled() throws {
        let updater = Updater(configuration: .disabled)
        try expectUpdater(!updater.isConfigured, "disabled configuration")
        updater.start()
        updater.start()
        updater.checkForUpdates()
        try expectUpdater(!updater.isConfigured, "still disabled after start")

        let fake = FakeUpdateChecker(isConfigured: true)
        try expectUpdater(fake.isConfigured, "fake configured")
        fake.checkForUpdates()
        fake.checkForUpdates()
        try expectUpdater(fake.checks == 2, "fake check count")

        let off = FakeUpdateChecker(isConfigured: false)
        try expectUpdater(!off.isConfigured, "fake unconfigured")
    }

    // MARK: Generated appcast

    /// The shape scripts/package writes: one item, beta channel, release notes
    /// as HTML in a CDATA description and the zip's EdDSA signature.
    private static func checkPackageAppcast() throws {
        let data = Data(packageFixture.utf8)
        let appcast = try AppcastParser.parse(data)
        try expectUpdater(appcast.items.count == 1, "one item")
        guard let item = appcast.items.first else { throw CheckFailure("missing item") }
        try expectUpdater(item.title == "Flash 0.1.0", "title \(item.title)")
        try expectUpdater(item.version == "1" && item.shortVersion == "0.1.0", "versions")
        try expectUpdater(item.channel == UpdateChannelPolicy.channel(forVersion: "0.1.0"), "channel matches the policy")
        try expectUpdater(item.minimumSystemVersion == "26.0", "minimum system")
        try expectUpdater(item.hardwareRequirements == "arm64", "architecture")
        try expectUpdater(item.length == 4321, "length")
        try expectUpdater(item.isInstallable, "signed https enclosure is installable")
        try expectUpdater(item.releaseNotes?.contains("<h3>Features</h3>") == true, "notes \(String(describing: item.releaseNotes))")
        try expectUpdater(
            item.downloadURL?.absoluteString
                == "https://github.com/aaravbangsmetal/flash/releases/download/v0.1.0/Flash-0.1.0.zip",
            "download URL"
        )

        let fresh = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "0",
            currentSystemVersion: "26.0",
            architecture: "arm64",
            allowedChannels: UpdateChannelPolicy.allowedChannels(forVersion: "0.1.0")
        )
        try expectUpdater(fresh?.version == "1", "a 0.0.x build sees the 0.1.0 preview")
        let same = UpdateSelector.bestItem(
            in: appcast,
            currentBuild: "1",
            currentSystemVersion: "26.0",
            architecture: "arm64",
            allowedChannels: ["beta"]
        )
        try expectUpdater(same == nil, "the same build is not offered again")

        let unsigned = packageFixture.replacingOccurrences(
            of: " sparkle:edSignature=\"\(validSignature)\" length=\"4321\"",
            with: " length=\"4321\""
        )
        let unsignedFeed = try AppcastParser.parse(Data(unsigned.utf8))
        try expectUpdater(unsignedFeed.items.first?.isInstallable == false, "an unsigned appcast is not installable")
    }

    private static let validSignature = Data(repeating: 0x5A, count: 64).base64EncodedString()

    private static let appcastFixture = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
      <channel>
        <title>Flash</title>
        <link>https://github.com/aaravbangsmetal/flash/releases</link>
        <description>Flash updates</description>
        <language>en</language>
        <item>
          <title>Flash 0.2.0</title>
          <sparkle:version>42</sparkle:version>
          <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
          <sparkle:channel>beta</sparkle:channel>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
          <description><![CDATA[<h3>Fixes</h3><ul><li>Faster start</li></ul>]]></description>
          <enclosure url="https://github.com/aaravbangsmetal/flash/releases/download/v0.2.0/Flash-0.2.0.zip" sparkle:edSignature="\(validSignature)" length="12345" type="application/octet-stream"/>
        </item>
        <item>
          <title>Flash 0.1.1</title>
          <sparkle:version>41</sparkle:version>
          <sparkle:shortVersionString>0.1.1</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <enclosure url="https://github.com/aaravbangsmetal/flash/releases/download/v0.1.1/Flash-0.1.1.zip" sparkle:edSignature="\(validSignature)" length="11000" type="application/octet-stream"/>
        </item>
        <item>
          <title>Unsigned</title>
          <sparkle:version>40</sparkle:version>
          <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
          <enclosure url="https://github.com/aaravbangsmetal/flash/releases/download/v0.1.0/Flash-0.1.0.zip" length="9000" type="application/octet-stream"/>
        </item>
        <item>
          <title>Insecure</title>
          <sparkle:version>39</sparkle:version>
          <sparkle:shortVersionString>0.0.9</sparkle:shortVersionString>
          <enclosure url="http://example.com/Flash-0.0.9.zip" sparkle:edSignature="\(validSignature)" length="8000" type="application/octet-stream"/>
        </item>
        <item>
          <title>Unprefixed</title>
          <version>7</version>
          <shortVersionString>0.0.7</shortVersionString>
          <enclosure url="https://example.com/Flash-0.0.7.zip" edSignature="\(validSignature)" length="700" type="application/octet-stream"/>
        </item>
        <item>
          <title>Notes link</title>
          <sparkle:version>6</sparkle:version>
          <sparkle:shortVersionString>0.0.6</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>27.0</sparkle:minimumSystemVersion>
          <sparkle:releaseNotesLink>https://github.com/aaravbangsmetal/flash/releases/download/v0.0.6/Flash-0.1.0.html</sparkle:releaseNotesLink>
          <enclosure url="https://example.com/Flash-0.0.6.zip" sparkle:edSignature="\(validSignature)" length="600" type="application/octet-stream"/>
        </item>
      </channel>
    </rss>
    """

    private static let packageFixture = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
      <channel>
        <title>Flash</title>
        <link>https://github.com/aaravbangsmetal/flash/releases</link>
        <description>Flash updates</description>
        <language>en</language>
        <item>
          <title>Flash 0.1.0</title>
          <pubDate>Sat, 26 Dec 2026 04:22:42 +0000</pubDate>
          <link>https://github.com/aaravbangsmetal/flash/releases/tag/v0.1.0</link>
          <sparkle:version>1</sparkle:version>
          <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
          <sparkle:channel>beta</sparkle:channel>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
          <description><![CDATA[<h3>Features</h3>
    <ul>
    <li>Check for updates</li>
    </ul>]]></description>
          <enclosure url="https://github.com/aaravbangsmetal/flash/releases/download/v0.1.0/Flash-0.1.0.zip" sparkle:edSignature="\(validSignature)" length="4321" type="application/octet-stream"/>
        </item>
      </channel>
    </rss>
    """

    private static let selectionFixture = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel>
        <title>Flash</title>
        <item>
          <sparkle:version>43</sparkle:version>
          <sparkle:shortVersionString>0.2.1</sparkle:shortVersionString>
          <sparkle:channel>beta</sparkle:channel>
          <sparkle:minimumSystemVersion>27.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
          <enclosure url="https://example.com/Flash-0.2.1.zip" sparkle:edSignature="\(validSignature)" length="3" type="application/octet-stream"/>
        </item>
        <item>
          <sparkle:version>44</sparkle:version>
          <sparkle:shortVersionString>0.2.2</sparkle:shortVersionString>
          <sparkle:channel>beta</sparkle:channel>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>x86_64</sparkle:hardwareRequirements>
          <enclosure url="https://example.com/Flash-0.2.2.zip" sparkle:edSignature="\(validSignature)" length="4" type="application/octet-stream"/>
        </item>
        <item>
          <sparkle:version>42</sparkle:version>
          <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
          <sparkle:channel>beta</sparkle:channel>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
          <enclosure url="https://example.com/Flash-0.2.0.zip" sparkle:edSignature="\(validSignature)" length="2" type="application/octet-stream"/>
        </item>
        <item>
          <sparkle:version>41</sparkle:version>
          <sparkle:shortVersionString>0.1.1</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
          <enclosure url="https://example.com/Flash-0.1.1.zip" sparkle:edSignature="\(validSignature)" length="1" type="application/octet-stream"/>
        </item>
      </channel>
    </rss>
    """
}

@MainActor
final class FakeUpdateChecker: UpdateChecking {
    var isConfigured: Bool
    private(set) var checks = 0

    init(isConfigured: Bool) {
        self.isConfigured = isConfigured
    }

    func checkForUpdates() {
        checks += 1
    }
}

private func expectUpdater(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}
