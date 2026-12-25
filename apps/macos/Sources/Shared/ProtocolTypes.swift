import CoreGraphics
import Foundation

/// The protocol version both sides speak (docs/protocol.md).
public enum CoreProtocol {
    public static let version = 1
}

public enum SessionState: String, Codable, Sendable, CaseIterable {
    case idle
    case listening
    case thinking
    case acting
    case speaking
}

public enum StepStatus: String, Codable, Sendable, CaseIterable {
    case running
    case done
    case failed
}

public enum StopReason: String, Codable, Sendable, CaseIterable {
    case escape
    case timeout
    case menu
    case quit
}

public enum ErrorCode: String, Codable, Sendable, CaseIterable {
    case badMessage = "bad_message"
    case protocolMismatch = "protocol_mismatch"
    case noBrain = "no_brain"
    case notInSession = "not_in_session"
    case unknownTool = "unknown_tool"
    case brainFailed = "brain_failed"
    case brainTimeout = "brain_timeout"
    case permissionMissing = "permission_missing"
    case blockedByOs = "blocked_by_os"
}

public enum BrainKind: String, Codable, Sendable, CaseIterable {
    case openaiCompatible = "openai_compatible"
    case anthropic
    case gemini
    case codex
    case openaiRealtime = "openai_realtime"
    case geminiLive = "gemini_live"
}

/// A point or an element from `screen.read` ("#12").
public enum ScreenTarget: Equatable, Sendable {
    case element(String)
    case point(CGPoint)
}

/// The brain half of a `config` message. `Debug` never shows the key.
public struct BrainConfigMessage: Codable, Sendable, Equatable, CustomDebugStringConvertible {
    public var kind: BrainKind
    public var model: String
    public var baseURL: String?
    public var apiKey: String?

    public init(kind: BrainKind, model: String, baseURL: String? = nil, apiKey: String? = nil) {
        self.kind = kind
        self.model = model
        self.baseURL = baseURL
        self.apiKey = apiKey
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case model
        case baseURL = "base_url"
        case apiKey = "api_key"
    }

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "kind": .string(kind.rawValue),
            "model": .string(model),
        ]
        if let baseURL {
            object["base_url"] = .string(baseURL)
        }
        if let apiKey {
            object["api_key"] = .string(apiKey)
        }
        return object
    }

    public var debugDescription: String {
        let key = apiKey.map { _ in "<redacted>" } ?? "nil"
        return "BrainConfigMessage(kind: \(kind.rawValue), model: \(model), baseURL: \(baseURL ?? "nil"), apiKey: \(key))"
    }
}

/// The tool names an app can implement (docs/protocol.md › Tools).
public enum ProtocolTool {
    public static let all: [String] = [
        "screen.read",
        "screen.shot",
        "ui.press",
        "ui.set_value",
        "ui.focus",
        "ui.click",
        "ui.type",
        "ui.keys",
        "ui.scroll",
        "ui.drag",
        "app.open",
        "url.open",
        "cursor.point",
        "draw.mark",
        "draw.edit",
        "draw.erase",
        "wait",
    ]
}
