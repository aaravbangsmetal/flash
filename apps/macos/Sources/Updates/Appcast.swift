import Foundation

/// One update in a Sparkle appcast.
public struct AppcastItem: Equatable, Sendable {
    public var title: String
    /// `sparkle:version`, Flash's `CFBundleVersion`.
    public var version: String
    /// `sparkle:shortVersionString`, Flash's marketing version.
    public var shortVersion: String
    public var channel: String?
    public var downloadURL: URL?
    public var signature: String?
    public var length: Int?
    public var minimumSystemVersion: String?
    public var hardwareRequirements: String?
    public var releaseNotesLink: URL?
    public var releaseNotes: String?

    public init(
        title: String = "",
        version: String = "",
        shortVersion: String = "",
        channel: String? = nil,
        downloadURL: URL? = nil,
        signature: String? = nil,
        length: Int? = nil,
        minimumSystemVersion: String? = nil,
        hardwareRequirements: String? = nil,
        releaseNotesLink: URL? = nil,
        releaseNotes: String? = nil
    ) {
        self.title = title
        self.version = version
        self.shortVersion = shortVersion
        self.channel = channel
        self.downloadURL = downloadURL
        self.signature = signature
        self.length = length
        self.minimumSystemVersion = minimumSystemVersion
        self.hardwareRequirements = hardwareRequirements
        self.releaseNotesLink = releaseNotesLink
        self.releaseNotes = releaseNotes
    }

    /// An update that can actually be verified and downloaded.
    public var isInstallable: Bool {
        guard !version.isEmpty, let downloadURL, let signature, !signature.isEmpty else {
            return false
        }
        return UpdateConfiguration.isValidFeedURL(downloadURL)
    }
}

public struct Appcast: Equatable, Sendable {
    public var items: [AppcastItem]

    public init(items: [AppcastItem] = []) {
        self.items = items
    }
}

public enum AppcastError: Error, Equatable, Sendable {
    case invalidXML
}

/// Parses Sparkle's RSS appcast. The enclosure URL and signature are read from
/// the `enclosure` attributes, and Sparkle fields may be written with or
/// without the `sparkle:` prefix.
public enum AppcastParser {
    public static func parse(_ data: Data) throws -> Appcast {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed else {
            throw AppcastError.invalidXML
        }
        return Appcast(items: delegate.items)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var items: [AppcastItem] = []
        var failed = false
        private var item: AppcastItem?
        private var text = ""
        private var inReleaseNotes = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = localName(elementName)
            text = ""
            inReleaseNotes = false
            if name == "item" {
                item = AppcastItem()
                return
            }
            if name == "description", item != nil {
                inReleaseNotes = true
                return
            }
            guard name == "enclosure", var current = item else { return }
            let attributes = Dictionary(
                attributeDict.map { (localName($0.key), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
            if let rawURL = attributes["url"] {
                current.downloadURL = URL(string: rawURL)
            }
            if let length = attributes["length"] {
                current.length = Int(length)
            }
            current.signature = attributes["edSignature"] ?? attributes["signature"]
            item = current
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard item != nil else { return }
            if inReleaseNotes {
                let existing = item?.releaseNotes ?? ""
                item?.releaseNotes = existing + string
            } else {
                text += string
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName)
            guard var current = item else { return }
            if name == "description" {
                inReleaseNotes = false
                let notes = (current.releaseNotes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                current.releaseNotes = notes.isEmpty ? nil : notes
                item = current
                return
            }
            switch name {
            case "title":
                if current.title.isEmpty { current.title = text.trimmed }
            case "version":
                current.version = text.trimmed
            case "shortVersionString":
                current.shortVersion = text.trimmed
            case "channel":
                let channel = text.trimmed
                current.channel = channel.isEmpty ? nil : channel
            case "minimumSystemVersion":
                current.minimumSystemVersion = text.trimmed
            case "hardwareRequirements":
                current.hardwareRequirements = text.trimmed
            case "releaseNotesLink":
                current.releaseNotesLink = URL(string: text.trimmed)
            case "item":
                if current.shortVersion.isEmpty { current.shortVersion = current.version }
                items.append(current)
                item = nil
                text = ""
                return
            default:
                break
            }
            item = current
            text = ""
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard item != nil, inReleaseNotes else { return }
            let string = String(decoding: CDATABlock, as: UTF8.self)
            let existing = item?.releaseNotes ?? ""
            item?.releaseNotes = existing + string
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private func localName(_ name: String) -> String {
            name.split(separator: ":").last.map(String.init) ?? name
        }
    }
}

private extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
