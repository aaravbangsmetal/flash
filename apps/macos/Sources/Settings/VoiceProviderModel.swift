import Foundation
import Observation
import Shared

/// Settings › Voice's cloud speech fields and Keychain keys. Everything
/// persisted goes through `SettingsKeys` or `SecretStoring`; keys are never
/// kept in defaults, logged or shown again after saving.
@MainActor
@Observable
public final class VoiceProviderModel {
    private enum Direction {
        case transcribe
        case synthesize
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: any SecretStoring
    @ObservationIgnored private let onChange: @MainActor () -> Void

    public var cloudBaseURL: String {
        didSet { persist(SettingsKeys.speechCloudBaseURL, cloudBaseURL) }
    }
    public var cloudModel: String {
        didSet { persist(SettingsKeys.speechCloudModel, cloudModel) }
    }
    public var voiceSource: VoiceSource {
        didSet { persist(SettingsKeys.voiceSource, voiceSource) }
    }
    public var providerVoiceBaseURL: String {
        didSet { persist(SettingsKeys.providerVoiceBaseURL, providerVoiceBaseURL) }
    }
    public var providerVoiceModel: String {
        didSet { persist(SettingsKeys.providerVoiceModel, providerVoiceModel) }
    }
    public var providerVoice: String {
        didSet { persist(SettingsKeys.providerVoice, providerVoice) }
    }
    public var liveScreenFrames: Bool {
        didSet { persist(SettingsKeys.liveScreenFrames, liveScreenFrames) }
    }

    public var transcribeKeyDraft = ""
    public var synthesizeKeyDraft = ""
    public private(set) var hasTranscribeKey: Bool
    public private(set) var hasSynthesizeKey: Bool
    public private(set) var keyError: String?

    public init(
        defaults: UserDefaults = .standard,
        secrets: any SecretStoring = KeychainSecretStore(),
        onChange: @escaping @MainActor () -> Void = {}
    ) {
        self.defaults = defaults
        self.secrets = secrets
        self.onChange = onChange
        self.cloudBaseURL = SettingsKeys.speechCloudBaseURL.read(from: defaults)
        self.cloudModel = SettingsKeys.speechCloudModel.read(from: defaults)
        self.voiceSource = SettingsKeys.voiceSource.read(from: defaults)
        self.providerVoiceBaseURL = SettingsKeys.providerVoiceBaseURL.read(from: defaults)
        self.providerVoiceModel = SettingsKeys.providerVoiceModel.read(from: defaults)
        self.providerVoice = SettingsKeys.providerVoice.read(from: defaults)
        self.liveScreenFrames = SettingsKeys.liveScreenFrames.read(from: defaults)
        self.hasTranscribeKey = secrets.hasKey(for: SpeechSecrets.transcribe)
        self.hasSynthesizeKey = secrets.hasKey(for: SpeechSecrets.synthesize)
    }

    public func saveTranscribeKey() {
        saveKey(transcribeKeyDraft, for: .transcribe)
    }

    public func saveSynthesizeKey() {
        saveKey(synthesizeKeyDraft, for: .synthesize)
    }

    public func removeTranscribeKey() {
        removeKey(for: .transcribe)
    }

    public func removeSynthesizeKey() {
        removeKey(for: .synthesize)
    }

    private func saveKey(_ draft: String, for direction: Direction) {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            keyError = "Enter an API key first."
            return
        }
        do {
            try secrets.save(key, for: account(direction))
        } catch {
            keyError = "Couldn't save the key to your Keychain."
            return
        }
        keyError = nil
        switch direction {
        case .transcribe:
            transcribeKeyDraft = ""
            hasTranscribeKey = true
        case .synthesize:
            synthesizeKeyDraft = ""
            hasSynthesizeKey = true
        }
        onChange()
    }

    private func removeKey(for direction: Direction) {
        do {
            try secrets.delete(for: account(direction))
        } catch {
            keyError = "Couldn't remove the key from your Keychain."
            return
        }
        keyError = nil
        switch direction {
        case .transcribe:
            transcribeKeyDraft = ""
            hasTranscribeKey = false
        case .synthesize:
            synthesizeKeyDraft = ""
            hasSynthesizeKey = false
        }
        onChange()
    }

    private func account(_ direction: Direction) -> String {
        switch direction {
        case .transcribe: SpeechSecrets.transcribe
        case .synthesize: SpeechSecrets.synthesize
        }
    }

    private func persist<T: Sendable>(_ key: SettingKey<T>, _ value: T) {
        key.write(value, to: defaults)
        onChange()
    }
}
