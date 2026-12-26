import Foundation
import Shared

/// The cloud provider for one speech direction. `apiKey` lives in memory
/// only and is redacted in `Debug`.
public struct SpeechProviderMessage: Equatable, Sendable, CustomDebugStringConvertible {
    public var kind: SpeechKind
    public var baseURL: String?
    public var model: String?
    public var voice: String?
    public var apiKey: String?

    public init(
        kind: SpeechKind = .openaiCompatible,
        baseURL: String? = nil,
        model: String? = nil,
        voice: String? = nil,
        apiKey: String? = nil
    ) {
        self.kind = kind
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        self.apiKey = apiKey
    }

    public var jsonObject: JSONObject {
        var object: JSONObject = ["kind": .string(kind.rawValue)]
        let optional: [(String, String?)] = [
            ("base_url", baseURL),
            ("model", model),
            ("voice", voice),
            ("api_key", apiKey),
        ]
        for (key, value) in optional {
            if let value {
                object[key] = .string(value)
            }
        }
        return object
    }

    public var debugDescription: String {
        let key = apiKey == nil ? "nil" : "<redacted>"
        return "SpeechProviderMessage(kind: \(kind.rawValue), baseURL: \(baseURL ?? "nil"), model: \(model ?? "nil"), voice: \(voice ?? "nil"), apiKey: \(key))"
    }
}

public enum SpeechKind: String, Codable, Sendable, CaseIterable {
    case openaiCompatible = "openai_compatible"
}

/// `config.speech`: the configured cloud speech providers. Apple's speech
/// stays in the app and never goes in here.
public struct SpeechConfigMessage: Equatable, Sendable {
    public var transcribe: SpeechProviderMessage?
    public var synthesize: SpeechProviderMessage?

    public init(
        transcribe: SpeechProviderMessage? = nil,
        synthesize: SpeechProviderMessage? = nil
    ) {
        self.transcribe = transcribe
        self.synthesize = synthesize
    }

    public var jsonObject: JSONObject {
        var object: JSONObject = [:]
        if let transcribe {
            object["transcribe"] = .object(transcribe.jsonObject)
        }
        if let synthesize {
            object["synthesize"] = .object(synthesize.jsonObject)
        }
        return object
    }
}

/// Speech audio the core returns: 16-bit little-endian mono PCM.
public struct SpeechAudioChunk: Equatable, Sendable {
    public let pcm16: Data
    public let rate: Int

    public init(pcm16: Data, rate: Int) {
        self.pcm16 = pcm16
        self.rate = rate
    }
}
