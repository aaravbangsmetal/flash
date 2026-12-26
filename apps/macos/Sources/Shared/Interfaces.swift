import CoreGraphics
import Foundation

// The contracts between FlashApp's coordinator and each module. Every module
// ships a placeholder until its own task replaces it (docs/architecture.md).

/// The notch card. Every state, step and answer flows through here.
@MainActor
public protocol NotchPresenting: AnyObject {
    var state: SessionState { get set }
    var steps: [NotchStep] { get set }
    var answer: String { get set }
    /// The user's turn, shown at the top of the card. Empty hides the line.
    var request: String { get set }
    /// The route line in the card footer. Empty hides it.
    var route: String { get set }
    /// 0...1 measured voice level; nil draws a resting wave.
    var voiceLevel: Double? { get set }
    /// Called when the Stop button is pressed.
    var onStop: (() -> Void)? { get set }
    /// Shows the question with Deny and Allow; true means allow.
    func confirm(id: String, text: String, target: ScreenTarget?) async -> Bool
}

public struct NotchStep: Identifiable, Equatable, Sendable {
    public let id: String
    public var label: String
    public var status: StepStatus

    public init(id: String, label: String, status: StepStatus) {
        self.id = id
        self.label = label
        self.status = status
    }
}

/// Flash's cursor, click ripples, drawings and on-screen text.
@MainActor
public protocol OverlayPresenting: AnyObject {
    /// Glides the cursor to a target without acting.
    func point(at target: ScreenTarget, label: String?)
    /// Plays the click ripple at a global screen point.
    func ripple(at point: CGPoint)
    func mark(_ mark: DrawMark)
    func edit(id: String, style: DrawStyle?, at: ScreenTarget?)
    /// Restyles, moves or pins a mark or card. `id` may be `"that"` for the
    /// item under the user's pointer, else the newest item.
    func edit(_ change: OverlayEdit)
    /// Erases one mark, `"that"` for the item under the pointer, or every mark when `id` is nil.
    func erase(id: String?)
    func showText(_ text: String, near target: ScreenTarget?, size: TextSize, pinned: Bool)
    /// Hides Flash's cursor and its label when a session ends.
    func hide()
}

public extension OverlayPresenting {
    func hide() {}
    /// Test doubles and older shells need only the plain style edit.
    func edit(_ change: OverlayEdit) {
        if change.style != nil || change.at != nil {
            edit(id: change.id, style: change.style, at: change.at)
        }
    }
}

/// How a spoken restyle moves an item: a fixed step in one direction, or to
/// where the user's pointer is.
public enum OverlayMove: String, Equatable, Sendable {
    case left
    case right
    case up
    case down
    case pointer
}

/// One restyle, move or pin request for a mark or on-screen card.
public struct OverlayEdit: Equatable, Sendable {
    /// A mark or card id, or `"that"` for the item under the pointer, else the newest.
    public var id: String
    public var style: DrawStyle?
    /// A system colour name; keeps the current size.
    public var color: String?
    public var at: ScreenTarget?
    public var move: OverlayMove?
    /// Grow (1) or shrink (-1) one size step.
    public var sizeStep: Int?
    public var pinned: Bool?

    public init(
        id: String,
        style: DrawStyle? = nil,
        color: String? = nil,
        at: ScreenTarget? = nil,
        move: OverlayMove? = nil,
        sizeStep: Int? = nil,
        pinned: Bool? = nil
    ) {
        self.id = id
        self.style = style
        self.color = color
        self.at = at
        self.move = move
        self.sizeStep = sizeStep
        self.pinned = pinned
    }
}

public enum DrawKind: String, Sendable, CaseIterable {
    case arrow
    case circle
    case box
    case highlight
    case text
}

public struct DrawStyle: Equatable, Sendable {
    public var size: TextSize
    /// A system colour name; raw colour values are never accepted.
    public var color: String

    public init(size: TextSize, color: String) {
        self.size = size
        self.color = color
    }
}

public struct DrawMark: Equatable, Sendable {
    public let id: String
    public var kind: DrawKind
    public var at: ScreenTarget
    public var to: ScreenTarget?
    public var text: String?
    public var style: DrawStyle?

    public init(
        id: String,
        kind: DrawKind,
        at: ScreenTarget,
        to: ScreenTarget? = nil,
        text: String? = nil,
        style: DrawStyle? = nil
    ) {
        self.id = id
        self.kind = kind
        self.at = at
        self.to = to
        self.text = text
        self.style = style
    }
}

/// The session keys: tap ⌃⌥ to start, Esc Esc to stop, tap ⌃⌥ again to mute.
@MainActor
public protocol SessionKeyMonitoring: AnyObject {
    var onStart: (() -> Void)? { get set }
    var onStop: (() -> Void)? { get set }
    var onMuteToggle: (() -> Void)? { get set }
}

/// Mic, speech-to-text, speech out and interrupting.
@MainActor
public protocol VoiceIO: AnyObject {
    /// Live, unfinished words while the user speaks.
    var onPartial: ((String) -> Void)? { get set }
    /// The user's finished turn.
    var onFinal: ((String) -> Void)? { get set }
    func start()
    func stop()
    func speak(_ text: String)
    func interrupt()
}

/// One tool the app implements. The catalog lives in the core; this is the
/// app's half of a `tool.call`.
@MainActor
public protocol ToolHandling: AnyObject {
    var name: String { get }
    func run(args: JSONObject) async -> ToolResult
}

public struct ToolResult: Equatable, Sendable {
    public let ok: Bool
    public let output: JSONValue?
    /// An error code from docs/protocol.md, such as `permission_missing`.
    public let error: String?

    public init(ok: Bool, output: JSONValue? = nil, error: String? = nil) {
        self.ok = ok
        self.output = output
        self.error = error
    }
}

/// The tools this app implements, looked up by name. Its `names` go in `hello`
/// and in every `tool.result`.
@MainActor
public final class ToolRegistry {
    private var handlers: [String: any ToolHandling] = [:]
    private var order: [String] = []

    public init() {}

    public func register(_ handler: any ToolHandling) {
        if handlers[handler.name] == nil {
            order.append(handler.name)
        }
        handlers[handler.name] = handler
    }

    public var names: [String] { order }

    public func handler(named name: String) -> (any ToolHandling)? {
        handlers[name]
    }

    public func run(name: String, args: JSONObject) async -> ToolResult {
        guard let handler = handlers[name] else {
            return ToolResult(ok: false, error: "unknown_tool")
        }
        let clean = JSONValue.object(args).strippingNulls().objectValue ?? args
        return await handler.run(args: clean)
    }
}

/// Where the coordinator gets the brain and settings it sends in `config`.
@MainActor
public protocol BrainSettingsProviding: AnyObject {
    func currentBrain() -> BrainConfigMessage?
    /// The behaviour settings as a `config.settings` object.
    func currentSettings() -> JSONObject
}

/// A safe reason a provider request failed (docs/protocol.md › Provider
/// errors). It never carries provider text, a URL or a key.
public enum ProviderErrorCode: String, Codable, Sendable, CaseIterable {
    case missingKey = "missing_key"
    case invalidKey = "invalid_key"
    case invalidUrl = "invalid_url"
    case insecureUrl = "insecure_url"
    case noProvider = "no_provider"
    case unsupported
    case badRequest = "bad_request"
    case tooLarge = "too_large"
    case unauthorized
    case providerError = "provider_error"
    case unreachable
    case timeout
    case badResponse = "bad_response"
    case failed
}

/// Why a provider request failed, with the HTTP status when the provider
/// answered with an error.
public struct ProviderFailure: Equatable, Sendable {
    public let code: ProviderErrorCode
    public let status: Int?

    public init(code: ProviderErrorCode, status: Int? = nil) {
        self.code = code
        self.status = status
    }
}

/// Lists the models a provider offers for Test connection. The app's probe
/// asks the core (`brain.models`); tests substitute a stub.
@MainActor
public protocol BrainModelProbing {
    func models(for config: BrainConfigMessage) async throws -> [String]
}

/// Why Test connection failed. Messages never contain the key or headers.
public enum BrainProbeError: Error, Equatable, Sendable {
    case unsupportedProvider
    case missingKey
    case invalidKey
    case invalidBaseURL
    case insecureBaseURL
    case unauthorized(Int?)
    case server(Int?)
    case unreachable
    case timeout
    case badResponse
    case failed

    public init(failure: ProviderFailure) {
        switch failure.code {
        case .missingKey:
            self = .missingKey
        case .invalidKey:
            self = .invalidKey
        case .invalidUrl:
            self = .invalidBaseURL
        case .insecureUrl:
            self = .insecureBaseURL
        case .noProvider, .unsupported:
            self = .unsupportedProvider
        case .unauthorized:
            self = .unauthorized(failure.status)
        case .providerError:
            self = .server(failure.status)
        case .unreachable:
            self = .unreachable
        case .timeout:
            self = .timeout
        case .badResponse:
            self = .badResponse
        case .badRequest, .tooLarge, .failed:
            self = .failed
        }
    }

    public var message: String {
        switch self {
        case .unsupportedProvider:
            "This provider's models aren't available yet."
        case .missingKey:
            "Add an API key first."
        case .invalidKey:
            "The key contains characters an HTTP header can't carry."
        case .invalidBaseURL:
            "The base URL isn't a valid address."
        case .insecureBaseURL:
            "Use https, or localhost for a local server."
        case .unauthorized(let status):
            if let status {
                "The provider rejected the key (HTTP \(status))."
            } else {
                "The provider rejected the key."
            }
        case .server(let status):
            if let status {
                "The provider returned an error (HTTP \(status))."
            } else {
                "The provider returned an error."
            }
        case .unreachable:
            "Couldn't reach the provider. Check your connection and the base URL."
        case .timeout:
            "The provider took too long to answer."
        case .badResponse:
            "The provider's answer didn't look like a model list."
        case .failed:
            "The connection test failed."
        }
    }
}
