import ApplicationServices
import CoreGraphics
import Foundation
import Shared

/// Typed reads for the tool argument objects defined by the core's catalog
/// (docs/protocol.md › Tools). Unknown keys are ignored, as the protocol says.
extension JSONObject {
    func string(_ key: String) -> String? {
        self[key]?.stringValue
    }

    func number(_ key: String) -> Double? {
        self[key]?.doubleValue
    }

    func int(_ key: String) -> Int? {
        self[key]?.intValue
    }

    func object(_ key: String) -> JSONObject? {
        self[key]?.objectValue
    }
}

/// Parses a protocol target: an element reference from `screen.read` ("#12")
/// or a global screen point `{x, y}` (origin at the main display's top-left).
public enum TargetParser {
    public static func parse(_ value: JSONValue?) -> ScreenTarget? {
        guard let value else { return nil }
        switch value {
        case .string(let text):
            guard text.hasPrefix("#"), text.count > 1 else { return nil }
            let digits = text.dropFirst()
            guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return .element(text)
        case .object(let object):
            guard let x = object["x"]?.doubleValue,
                  let y = object["y"]?.doubleValue,
                  x.isFinite, y.isFinite
            else { return nil }
            return .point(CGPoint(x: x, y: y))
        default:
            return nil
        }
    }
}

/// Failures carry one of the protocol's error codes (docs/protocol.md).
extension ToolResult {
    static func success(output: JSONValue? = nil) -> ToolResult {
        ToolResult(ok: true, output: output)
    }

    static func failure(
        _ code: ErrorCode,
        message: String? = nil,
        extra: JSONObject = [:]
    ) -> ToolResult {
        var output = extra
        if let message {
            output["message"] = .string(message)
        }
        return ToolResult(
            ok: false,
            output: output.isEmpty ? nil : .object(output),
            error: code.rawValue
        )
    }

    static func badArguments(_ message: String) -> ToolResult {
        failure(.badMessage, message: message)
    }

    static func permissionMissing(_ permission: String) -> ToolResult {
        failure(.permissionMissing, extra: ["permission": .string(permission)])
    }
}

/// The system permissions the tools need, injectable so checks can prove a
/// missing permission returns `permission_missing` without touching TCC.
@MainActor
public protocol ToolPermissions: AnyObject {
    var hasAccessibility: Bool { get }
    var hasScreenRecording: Bool { get }
}

@MainActor
public final class SystemToolPermissions: ToolPermissions {
    public init() {}

    public var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    public var hasScreenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }
}

/// Async sleeping, injectable so `wait` checks do not sleep.
public struct ToolSleeper: Sendable {
    public let sleep: @Sendable (Duration) async -> Void

    public init(sleep: @escaping @Sendable (Duration) async -> Void) {
        self.sleep = sleep
    }

    public static let live = ToolSleeper { duration in
        try? await Task.sleep(for: duration)
    }
}

/// Bounds that keep one tool call cheap and finite.
public enum ToolLimits {
    public static let defaultScreenDepth = 10
    public static let maxScreenDepth = 16
    /// References kept from one `screen.read`.
    public static let maxScreenNodes = 250
    /// Raw Accessibility nodes read before compacting; skipped nodes still cost
    /// a read, so the read cap leaves room for them.
    public static let maxObservedNodes = 600
    public static let maxWaitMilliseconds = 5000
    public static let waitPollMilliseconds = 100
    public static let maxWaitPolls = 50
    public static let maxClickCount = 3
    /// `app.open` waits up to 3 s for the app to come to the front.
    public static let activationPollMilliseconds = 50
    public static let maxActivationPolls = 60
    /// `screen.read` waits up to 1 s for a just-opened app's window.
    public static let windowPollMilliseconds = 100
    public static let maxWindowPolls = 10
}
