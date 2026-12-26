import Foundation
import Observation
import Shared

/// Display names and phase notes for the protocol's brain routes. The routes
/// come from `BrainKind`, never a separate list in the UI.
public enum BrainKindLabels {
    public static func title(for kind: BrainKind) -> String {
        switch kind {
        case .openaiCompatible: "OpenAI-compatible"
        case .anthropic: "Anthropic API"
        case .gemini: "Gemini API"
        case .codex: "Codex (ChatGPT plan)"
        case .openaiRealtime: "OpenAI Realtime"
        case .geminiLive: "Gemini Live"
        case .bedrock: "Amazon Bedrock"
        case .vertex: "Google Vertex"
        case .azureOpenAI: "Azure OpenAI"
        }
    }

    public static func note(for kind: BrainKind) -> String? {
        switch kind {
        case .openaiCompatible, .anthropic:
            nil
        case .gemini:
            "Gemini API support arrives in a later phase."
        case .codex:
            "Uses your installed codex CLI and its sign-in. No key is stored."
        case .openaiRealtime:
            "A live engine; arrives in a later phase."
        case .geminiLive:
            "A live engine; arrives in a later phase."
        case .bedrock, .vertex:
            "Cloud credentials arrive in a later phase."
        case .azureOpenAI:
            "Endpoint and API version fields arrive in a later phase."
        }
    }
}

/// Stands in when a model has no core probe yet, such as a preview built
/// without one. Test connection reports that the provider isn't available
/// instead of calling the network from the app.
private struct UnavailableBrainModelProbe: BrainModelProbing {
    func models(for config: BrainConfigMessage) async throws -> [String] {
        throw BrainProbeError.unsupportedProvider
    }
}

/// The Brains section's state: provider, Keychain-backed key, Test connection
/// and the picked models. Everything persisted goes through `SettingsKeys` or
/// `SecretStoring`.
@MainActor
@Observable
public final class BrainSetupModel {
    public enum Connection: Equatable, Sendable {
        case idle
        case testing
        case connected(count: Int)
        case failed(message: String)
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: any SecretStoring
    @ObservationIgnored private let probe: any BrainModelProbing
    @ObservationIgnored private let onChange: @MainActor () -> Void

    public var kind: BrainKind { didSet { kindChanged(from: oldValue) } }
    public var baseURL: String { didSet { persist(SettingsKeys.baseURL, baseURL) } }
    public var fastModel: String { didSet { persist(SettingsKeys.fastModel, fastModel) } }
    public var smartModel: String { didSet { persist(SettingsKeys.smartModel, smartModel) } }

    public var apiKeyDraft = ""
    public private(set) var hasStoredKey: Bool
    public private(set) var keyError: String?
    public private(set) var models: [String]
    public private(set) var connection: Connection

    /// `initialModels` and `initialConnection` are for previews and captures;
    /// the app starts idle with no list until Test connection succeeds.
    public init(
        defaults: UserDefaults = .standard,
        secrets: any SecretStoring = KeychainSecretStore(),
        probe: (any BrainModelProbing)? = nil,
        initialModels: [String] = [],
        initialConnection: Connection = .idle,
        onChange: @escaping @MainActor () -> Void = {}
    ) {
        self.defaults = defaults
        self.secrets = secrets
        self.probe = probe ?? UnavailableBrainModelProbe()
        self.onChange = onChange
        let kind = SettingsKeys.defaultBrainKind.read(from: defaults)
        self.kind = kind
        self.baseURL = SettingsKeys.baseURL.read(from: defaults)
        self.fastModel = SettingsKeys.fastModel.read(from: defaults)
        self.smartModel = SettingsKeys.smartModel.read(from: defaults)
        self.hasStoredKey = Self.storedKey(for: kind, in: secrets) != nil
        self.models = initialModels
        self.connection = initialConnection
    }

    /// True when the provider can be tested and lists models.
    public var canTestConnection: Bool {
        kind != .codex
    }

    /// False for routes whose credentials aren't a single API key, or whose
    /// sign-in is external.
    public var showsAPIKeyField: Bool {
        kind != .codex && kind != .bedrock && kind != .vertex
    }

    /// True when the route needs a key. Local OpenAI-compatible servers may
    /// not, so the key field stays optional there.
    public var keyIsRequired: Bool {
        kind != .codex
            && kind != .openaiCompatible
            && kind != .bedrock
            && kind != .vertex
    }

    public func saveKeyAndTest() async {
        let key = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            keyError = "Enter an API key first."
            return
        }
        do {
            try secrets.save(key, for: kind.rawValue)
        } catch {
            keyError = "Couldn't save the key to your Keychain."
            return
        }
        keyError = nil
        apiKeyDraft = ""
        hasStoredKey = true
        onChange()
        await testConnection()
    }

    public func removeKey() {
        do {
            try secrets.delete(for: kind.rawValue)
        } catch {
            keyError = "Couldn't remove the key from your Keychain."
            return
        }
        keyError = nil
        hasStoredKey = false
        apiKeyDraft = ""
        models = []
        connection = .idle
        onChange()
    }

    public func testConnection() async {
        connection = .testing
        let requestedKind = kind
        let key = Self.storedKey(for: requestedKind, in: secrets) ?? ""
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // The stored base URL belongs to OpenAI-compatible routes; another
        // provider's test must never carry it with that provider's key.
        let config = BrainConfigMessage(
            kind: requestedKind,
            model: fastModel,
            baseURL: requestedKind == .openaiCompatible && !trimmedBase.isEmpty ? trimmedBase : nil,
            apiKey: key.isEmpty ? nil : key
        )
        do {
            let found = try await probe.models(for: config)
            guard kind == requestedKind else { return }
            models = found
            if fastModel.isEmpty, let first = found.first {
                fastModel = first
            }
            connection = .connected(count: found.count)
        } catch let error as BrainProbeError {
            guard kind == requestedKind else { return }
            models = []
            connection = .failed(message: error.message)
        } catch is CancellationError {
            guard kind == requestedKind else { return }
            models = []
            connection = .idle
        } catch {
            guard kind == requestedKind else { return }
            models = []
            connection = .failed(message: BrainProbeError.failed.message)
        }
    }

    private func kindChanged(from old: BrainKind) {
        guard kind != old else { return }
        SettingsKeys.defaultBrainKind.write(kind, to: defaults)
        // Model picks belong to the old provider, so drop them and the list.
        if !fastModel.isEmpty { fastModel = "" }
        if !smartModel.isEmpty { smartModel = "" }
        apiKeyDraft = ""
        keyError = nil
        models = []
        connection = .idle
        hasStoredKey = Self.storedKey(for: kind, in: secrets) != nil
        onChange()
    }

    private func persist<T: Sendable>(_ key: SettingKey<T>, _ value: T) {
        key.write(value, to: defaults)
        onChange()
    }

    private static func storedKey(for kind: BrainKind, in secrets: any SecretStoring) -> String? {
        guard let key = try? secrets.read(for: kind.rawValue), !key.isEmpty else {
            return nil
        }
        return key
    }
}
