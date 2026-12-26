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
    /// Takeover stopped by real user input.
    case user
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
    case bedrock
    case vertex
    case azureOpenAI = "azure_openai"
}

/// A point or an element from `screen.read` ("#12").
public enum ScreenTarget: Equatable, Sendable {
    case element(String)
    case point(CGPoint)
}

/// The brain half of a `config` message. `Debug` never shows a secret.
public struct BrainConfigMessage: Codable, Sendable, Equatable, CustomDebugStringConvertible {
    public var kind: BrainKind
    public var model: String
    public var baseURL: String?
    public var apiKey: String?
    /// Cloud routes: Bedrock region or Vertex location.
    public var region: String?
    /// Vertex project id.
    public var project: String?
    /// Azure OpenAI endpoint.
    public var endpoint: String?
    /// Azure OpenAI API version.
    public var apiVersion: String?
    /// Bedrock access key id.
    public var accessKeyID: String?
    /// Bedrock secret access key.
    public var secretAccessKey: String?
    /// Bedrock session token.
    public var sessionToken: String?
    /// Vertex OAuth access token.
    public var accessToken: String?

    public init(
        kind: BrainKind,
        model: String,
        baseURL: String? = nil,
        apiKey: String? = nil,
        region: String? = nil,
        project: String? = nil,
        endpoint: String? = nil,
        apiVersion: String? = nil,
        accessKeyID: String? = nil,
        secretAccessKey: String? = nil,
        sessionToken: String? = nil,
        accessToken: String? = nil
    ) {
        self.kind = kind
        self.model = model
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.region = region
        self.project = project
        self.endpoint = endpoint
        self.apiVersion = apiVersion
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.accessToken = accessToken
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case model
        case baseURL = "base_url"
        case apiKey = "api_key"
        case region
        case project
        case endpoint
        case apiVersion = "api_version"
        case accessKeyID = "access_key_id"
        case secretAccessKey = "secret_access_key"
        case sessionToken = "session_token"
        case accessToken = "access_token"
    }

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "kind": .string(kind.rawValue),
            "model": .string(model),
        ]
        let optional: [(String, String?)] = [
            ("base_url", baseURL),
            ("api_key", apiKey),
            ("region", region),
            ("project", project),
            ("endpoint", endpoint),
            ("api_version", apiVersion),
            ("access_key_id", accessKeyID),
            ("secret_access_key", secretAccessKey),
            ("session_token", sessionToken),
            ("access_token", accessToken),
        ]
        for (key, value) in optional {
            if let value {
                object[key] = .string(value)
            }
        }
        return object
    }

    public var debugDescription: String {
        func redacted(_ value: String?) -> String {
            value == nil ? "nil" : "<redacted>"
        }
        return "BrainConfigMessage(kind: \(kind.rawValue), model: \(model), baseURL: \(baseURL ?? "nil"), apiKey: \(redacted(apiKey)), region: \(region ?? "nil"), project: \(project ?? "nil"), endpoint: \(endpoint ?? "nil"), apiVersion: \(apiVersion ?? "nil"), accessKeyID: \(redacted(accessKeyID)), secretAccessKey: \(redacted(secretAccessKey)), sessionToken: \(redacted(sessionToken)), accessToken: \(redacted(accessToken)))"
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
        "ui.move",
        "window.list",
        "window.arrange",
        "window.focus",
        "app.open",
        "url.open",
        "cursor.point",
        "draw.mark",
        "draw.text",
        "draw.edit",
        "draw.erase",
        "wait",
    ]
}
