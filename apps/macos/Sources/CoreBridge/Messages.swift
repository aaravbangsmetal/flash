import Foundation
import Shared

/// Builders for the JSON messages the app sends to the core
/// (docs/protocol.md › App → core).
public enum ClientMessage {
    public static func hello(
        protocolVersion: Int = CoreProtocol.version,
        shell: String = "macos",
        tools: [String]
    ) -> JSONValue {
        .object([
            "type": .string("hello"),
            "protocol": .number(Double(protocolVersion)),
            "shell": .string(shell),
            "tools": .array(tools.map { .string($0) }),
        ])
    }

    public static func config(brain: BrainConfigMessage?, settings: JSONObject) -> JSONValue {
        .object([
            "type": .string("config"),
            "brain": brain.map { .object($0.jsonObject) } ?? .null,
            "settings": .object(settings),
        ])
    }

    public static let sessionStart = JSONValue.object(["type": .string("session.start")])

    public static func sessionStop(_ reason: StopReason) -> JSONValue {
        .object([
            "type": .string("session.stop"),
            "reason": .string(reason.rawValue),
        ])
    }

    public static func userPartial(_ text: String) -> JSONValue {
        .object([
            "type": .string("user.partial"),
            "text": .string(text),
        ])
    }

    public static func userFinal(_ text: String) -> JSONValue {
        .object([
            "type": .string("user.final"),
            "text": .string(text),
        ])
    }

    public static let userInterrupt = JSONValue.object(["type": .string("user.interrupt")])

    public static func userAudio(pcm16: Data, rate: Int) -> JSONValue {
        .object([
            "type": .string("user.audio"),
            "pcm16": .string(pcm16.base64EncodedString()),
            "rate": .number(Double(rate)),
        ])
    }

    public static func toolResult(
        id: String,
        ok: Bool,
        output: JSONValue? = nil,
        error: String? = nil
    ) -> JSONValue {
        var object: JSONObject = [
            "type": .string("tool.result"),
            "id": .string(id),
            "ok": .bool(ok),
            "output": output ?? .null,
        ]
        if let error {
            object["error"] = .string(error)
        }
        return .object(object)
    }

    public static func confirmResult(id: String, allow: Bool) -> JSONValue {
        .object([
            "type": .string("confirm.result"),
            "id": .string(id),
            "allow": .bool(allow),
        ])
    }
}
