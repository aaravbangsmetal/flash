import CoreGraphics
import Foundation

/// A rectangle in global screen points (origin at the main display's top-left).
public struct AXRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.init(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var center: CGPoint {
        CGPoint(x: x + width / 2, y: y + height / 2)
    }

    /// The line token from `docs/protocol.md › Screen frames`: `@x,y,w,h`.
    /// Whole numbers stay whole; fractional points keep their exact value.
    public var token: String {
        "@\(Self.format(x)),\(Self.format(y)),\(Self.format(width)),\(Self.format(height))"
    }

    private static func format(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let normalized = value == 0 ? 0 : value
        var text = String(normalized)
        if text.hasSuffix(".0") {
            text.removeLast(2)
        }
        return text
    }
}

/// The first line of `screen.read`: `app "<localized name>" <bundle id>`.
/// A missing or unusable name or bundle id emits no header, which the safety
/// gate treats as an unknown app and asks about before acting.
public enum ScreenReadHeader {
    public static func line(name: String, bundleID: String) -> String? {
        let cleanName = sanitize(name)
        let cleanBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty,
              !cleanBundle.isEmpty,
              !cleanBundle.contains(where: { $0.isWhitespace })
        else { return nil }
        return "app \"\(cleanName)\" \(cleanBundle)"
    }

    /// A header is one line, so a newline in a name becomes a space. Quotes
    /// stay: the protocol's parser ends the name at the last quote.
    private static func sanitize(_ raw: String) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(raw.count)
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\u{00A0}" || scalar == " " {
                if !cleaned.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                cleaned.append(" ")
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One node of an Accessibility snapshot. Pure data so the compactor can be
/// tested on recorded trees without a live app or a permission.
public struct AXNode: Codable, Sendable, Equatable {
    public var id: Int
    public var role: String
    public var subrole: String?
    public var title: String?
    public var description: String?
    public var value: String?
    public var identifier: String?
    public var enabled: Bool
    public var focused: Bool
    public var hidden: Bool
    public var frame: AXRect?
    public var children: [AXNode]

    public init(
        id: Int = 0,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        hidden: Bool = false,
        frame: AXRect? = nil,
        children: [AXNode] = []
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.value = value
        self.identifier = identifier
        self.enabled = enabled
        self.focused = focused
        self.hidden = hidden
        self.frame = frame
        self.children = children
    }

    enum CodingKeys: String, CodingKey {
        case id
        case role
        case subrole
        case title
        case description
        case value
        case identifier
        case enabled
        case focused
        case hidden
        case frame
        case children
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? ""
        subrole = try container.decodeIfPresent(String.self, forKey: .subrole)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        value = try container.decodeIfPresent(String.self, forKey: .value)
        identifier = try container.decodeIfPresent(String.self, forKey: .identifier)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        focused = try container.decodeIfPresent(Bool.self, forKey: .focused) ?? false
        hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        frame = try container.decodeIfPresent(AXRect.self, forKey: .frame)
        children = try container.decodeIfPresent([AXNode].self, forKey: .children) ?? []
    }
}

public struct AXCompactLimits: Sendable, Equatable {
    public var maxDepth: Int
    public var maxNodes: Int

    public init(maxDepth: Int = 8, maxNodes: Int = 250) {
        self.maxDepth = maxDepth
        self.maxNodes = maxNodes
    }
}

public struct AXCompaction: Sendable, Equatable {
    /// Compact text, one element per line.
    public let text: String
    /// Reference number from `#N` to the node's `id`.
    public let references: [Int: Int]
    /// True when depth or count bounds cut the tree short.
    public let truncated: Bool

    public init(text: String, references: [Int: Int], truncated: Bool) {
        self.text = text
        self.references = references
        self.truncated = truncated
    }
}

/// Pure Accessibility-tree compactor (docs/architecture.md › Seeing the
/// screen). Walks pre-order, skips hidden and decorative elements, and emits
/// one line per element with a stable `#N` reference for later actions.
public enum AXCompactor {
    private static let alwaysDecorative: Set<String> = [
        "AXUnknown",
        "AXSplitter",
        "AXGrowArea",
        "AXLayoutItem",
        "AXLayoutArea",
        "AXRuler",
        "AXRulerMarker",
        "AXScrollBar",
        "AXValueIndicator",
        "AXListMarker",
        "AXRelevanceIndicator",
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXSecureTextField",
        "AXSlider",
        "AXPopUpButton",
        "AXComboBox",
        "AXLink",
        "AXMenuItem",
        "AXMenuButton",
        "AXTab",
        "AXSwitch",
        "AXIncrementor",
    ]

    private static let maxNameLength = 80
    private static let maxValueLength = 200

    public static func compact(
        _ root: AXNode,
        limits: AXCompactLimits = AXCompactLimits()
    ) -> AXCompaction {
        var builder = Builder(limits: limits)
        builder.visit(root, depth: 0)
        return AXCompaction(
            text: builder.lines.joined(separator: "\n"),
            references: builder.references,
            truncated: builder.truncated
        )
    }

    private struct Builder {
        let limits: AXCompactLimits
        var lines: [String] = []
        var references: [Int: Int] = [:]
        var emitted = 0
        var truncated = false

        init(limits: AXCompactLimits) {
            self.limits = limits
            lines.reserveCapacity(min(max(limits.maxNodes, 0), 64))
            references.reserveCapacity(min(max(limits.maxNodes, 0), 64))
        }

        mutating func visit(_ node: AXNode, depth: Int) {
            guard !node.hidden else { return }
            if let frame = node.frame, frame.width < 1 || frame.height < 1 {
                return
            }
            guard depth < limits.maxDepth else {
                truncated = true
                return
            }
            guard emitted < limits.maxNodes else {
                truncated = true
                return
            }
            if AXCompactor.shouldEmit(node) {
                emitted += 1
                references[emitted] = node.id
                lines.append(AXCompactor.line(for: node, ref: emitted))
            }
            guard !node.children.isEmpty else { return }
            for child in node.children {
                guard emitted < limits.maxNodes else {
                    truncated = true
                    return
                }
                guard depth + 1 < limits.maxDepth else {
                    truncated = true
                    return
                }
                visit(child, depth: depth + 1)
            }
        }
    }

    private static func isSecure(_ node: AXNode) -> Bool {
        node.subrole == "AXSecureTextField" || node.role == "AXSecureTextField"
    }

    private static func shouldEmit(_ node: AXNode) -> Bool {
        if alwaysDecorative.contains(node.role) { return false }
        if isSecure(node) { return true }
        if interactiveRoles.contains(node.role) { return true }
        if name(of: node) != nil { return true }
        if value(of: node) != nil { return true }
        return false
    }

    private static func name(of node: AXNode) -> String? {
        clean(node.title) ?? clean(node.description)
    }

    private static func value(of node: AXNode) -> String? {
        guard let raw = clean(node.value) else { return nil }
        guard raw != name(of: node) else { return nil }
        return raw
    }

    private static func line(for node: AXNode, ref: Int) -> String {
        var line = "#\(ref) \(roleLabel(node.role))"
        let nodeName = name(of: node)
        if let nodeName {
            line += " \"\(escape(truncate(nodeName, maxNameLength)))\""
        }
        if isSecure(node) {
            line += " value=<secure>"
        } else if let nodeValue = value(of: node) {
            line += " value=\"\(escape(truncate(nodeValue, maxValueLength)))\""
        }
        if !node.enabled {
            line += " [disabled]"
        }
        if node.focused {
            line += " [focused]"
        }
        // The frame is always the line's last token (docs/protocol.md ›
        // Screen frames), so the gate reads it without a separate field.
        if let frame = node.frame {
            line += " \(frame.token)"
        }
        return line
    }

    /// Lowercase words from an Accessibility role. Only ASCII letters and
    /// digits survive, so an untrusted role string can't add quotes, spaces,
    /// a frame or a new line that forges an element line in the compact text.
    static func roleLabel(_ role: String) -> String {
        var raw = role
        if raw.hasPrefix("AX") {
            raw.removeFirst(2)
        }
        var label = ""
        for character in raw where character.isASCII && (character.isLetter || character.isNumber) {
            if character.isUppercase, !label.isEmpty, !label.hasSuffix(" ") {
                label.append(" ")
            }
            label.append(contentsOf: character.lowercased())
        }
        return label.isEmpty ? "element" : label
    }

    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = ""
        cleaned.reserveCapacity(raw.count)
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar == "\u{0B}"
                || scalar == "\u{0C}" || scalar == " " || scalar == "\u{00A0}"
            {
                if !cleaned.isEmpty { pendingSpace = true }
                continue
            }
            if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            }
            if pendingSpace {
                cleaned.append(" ")
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func truncate(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    private static func escape(_ text: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "\\":
                escaped.append("\\\\")
            case "\"":
                escaped.append("\\\"")
            default:
                escaped.append(character)
            }
        }
        return escaped
    }
}
