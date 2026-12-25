import CoreGraphics
import Foundation
import Shared

/// A typed event from the core (docs/protocol.md › Core → app).
public enum CoreEvent: Equatable, Sendable {
    case hello(protocolVersion: Int, core: String)
    case state(SessionState)
    case step(id: String, label: String, status: StepStatus)
    case toolCall(id: String, name: String, args: JSONObject)
    case say(text: String, done: Bool)
    case audio(pcm16: Data, rate: Int)
    case brainModels(id: String, ok: Bool, models: [String], error: ProviderFailure?)
    case speechTranscript(id: String, ok: Bool, text: String, error: ProviderFailure?)
    case speechAudio(id: String, ok: Bool, pcm16: Data, rate: Int, error: ProviderFailure?)
    case confirm(id: String, text: String, target: ScreenTarget?)
    case error(code: ErrorCode, message: String)
    /// A message from a newer core. Ignored by older apps.
    case unknown(type: String)
}

public enum CoreEventError: Error, Equatable, Sendable {
    case notAnObject
    case missingField(String)
    case badValue(String)
}

/// Decodes the core's JSON events into `CoreEvent`. Pure, so it is tested on
/// recorded event JSON without a core.
public enum CoreEventDecoder {
    public static func decode(_ data: Data) throws -> CoreEvent {
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw CoreEventError.notAnObject
        }
        guard let object = raw as? [String: Any] else {
            throw CoreEventError.notAnObject
        }
        guard let type = object["type"] as? String else {
            throw CoreEventError.missingField("type")
        }
        switch type {
        case "hello":
            return .hello(
                protocolVersion: int(object, "protocol") ?? 0,
                core: string(object, "core") ?? ""
            )
        case "state":
            let rawState = try requiredString(object, "state")
            guard let state = SessionState(rawValue: rawState) else {
                throw CoreEventError.badValue("state")
            }
            return .state(state)
        case "step":
            let id = try requiredString(object, "id")
            let label = try requiredString(object, "label")
            let rawStatus = try requiredString(object, "status")
            guard let status = StepStatus(rawValue: rawStatus) else {
                throw CoreEventError.badValue("status")
            }
            return .step(id: id, label: label, status: status)
        case "tool.call":
            let id = try requiredString(object, "id")
            let name = try requiredString(object, "name")
            let args = JSONValue(any: object["args"] ?? NSNull()).objectValue ?? [:]
            return .toolCall(id: id, name: name, args: args)
        case "say":
            return .say(
                text: try requiredString(object, "text"),
                done: bool(object, "done") ?? false
            )
        case "audio":
            let encoded = try requiredString(object, "pcm16")
            guard let pcm = Data(base64Encoded: encoded) else {
                throw CoreEventError.badValue("pcm16")
            }
            return .audio(pcm16: pcm, rate: int(object, "rate") ?? 0)
        case "brain.models.result":
            let ok = bool(object, "ok") ?? (object["error"] == nil)
            let models = (object["models"] as? [Any])?.compactMap { $0 as? String } ?? []
            return .brainModels(
                id: try requiredString(object, "id"),
                ok: ok,
                models: models,
                error: providerFailure(object["error"])
            )
        case "speech.transcript":
            let ok = bool(object, "ok") ?? (object["error"] == nil)
            return .speechTranscript(
                id: try requiredString(object, "id"),
                ok: ok,
                text: string(object, "text") ?? "",
                error: providerFailure(object["error"])
            )
        case "speech.audio":
            let ok = bool(object, "ok") ?? (object["error"] == nil)
            let pcm = try pcm16Data(object, ok: ok)
            return .speechAudio(
                id: try requiredString(object, "id"),
                ok: ok,
                pcm16: pcm,
                rate: int(object, "rate") ?? 0,
                error: providerFailure(object["error"])
            )
        case "confirm":
            return .confirm(
                id: try requiredString(object, "id"),
                text: try requiredString(object, "text"),
                target: target(object["target"])
            )
        case "error":
            let rawCode = try requiredString(object, "code")
            guard let code = ErrorCode(rawValue: rawCode) else {
                throw CoreEventError.badValue("code")
            }
            return .error(code: code, message: string(object, "message") ?? "")
        default:
            return .unknown(type: type)
        }
    }

    private static func string(_ object: [String: Any], _ key: String) -> String? {
        object[key] as? String
    }

    private static func requiredString(
        _ object: [String: Any],
        _ key: String
    ) throws -> String {
        guard let value = object[key] as? String else {
            throw CoreEventError.missingField(key)
        }
        return value
    }

    private static func int(_ object: [String: Any], _ key: String) -> Int? {
        (object[key] as? NSNumber)?.intValue
    }

    private static func bool(_ object: [String: Any], _ key: String) -> Bool? {
        (object[key] as? NSNumber)?.boolValue
    }

    private static func target(_ raw: Any?) -> ScreenTarget? {
        if let element = raw as? String {
            return .element(element)
        }
        if let point = raw as? [String: Any],
           let x = (point["x"] as? NSNumber)?.doubleValue,
           let y = (point["y"] as? NSNumber)?.doubleValue {
            return .point(CGPoint(x: x, y: y))
        }
        return nil
    }

    /// Failures from newer cores with an unknown code decode as `failed`, so
    /// the waiting screen still gets an answer.
    private static func providerFailure(_ raw: Any?) -> ProviderFailure? {
        guard let object = raw as? [String: Any] else { return nil }
        let rawCode = object["code"] as? String ?? ""
        let code = ProviderErrorCode(rawValue: rawCode) ?? .failed
        return ProviderFailure(code: code, status: int(object, "status"))
    }

    private static func pcm16Data(_ object: [String: Any], ok: Bool) throws -> Data {
        guard let encoded = object["pcm16"] as? String, !encoded.isEmpty else {
            if ok {
                throw CoreEventError.missingField("pcm16")
            }
            return Data()
        }
        guard let data = Data(base64Encoded: encoded) else {
            throw CoreEventError.badValue("pcm16")
        }
        return data
    }
}
