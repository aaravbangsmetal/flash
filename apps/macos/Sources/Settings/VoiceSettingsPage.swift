import Design
import Shared
import SwiftUI

/// Voice: speech to text (on-device Apple or a cloud provider), voices (system
/// or a provider voice), provider keys in the Keychain, spoken answers,
/// interrupting and the optional live-engine screen feed.
@MainActor
public struct VoiceSettingsPage: View {
    private let model: SettingsModel
    private let voices: [VoiceOption]
    @State private var provider: VoiceProviderModel
    @Environment(\.colorSchemeContrast) private var contrast

    public init(
        model: SettingsModel,
        catalog: any VoiceCatalog,
        provider: VoiceProviderModel? = nil
    ) {
        self.model = model
        self.voices = catalog.voices()
        _provider = State(initialValue: provider ?? VoiceProviderModel())
    }

    public var body: some View {
        @Bindable var model = model
        @Bindable var provider = provider
        let voiceOptions = VoiceOptions.withCurrent(model.voiceIdentifier, in: voices)
        Form {
            Section {
                Picker("Speech to text", selection: $model.speechToText) {
                    Text("On-device (Apple)").tag(SpeechToText.onDevice)
                    Text("Cloud provider").tag(SpeechToText.cloud)
                }
                if model.speechToText == .cloud {
                    TextField(
                        "Base URL",
                        text: $provider.cloudBaseURL,
                        prompt: Text("Provider API address")
                    )
                    .accessibilityLabel(SettingsAccessibility.speechToTextBaseURL)
                    TextField(
                        "Model",
                        text: $provider.cloudModel,
                        prompt: Text("Provider's speech-to-text model")
                    )
                    .accessibilityLabel(SettingsAccessibility.speechToTextModel)
                }
            } header: {
                Text("Listening")
            } footer: {
                Text("On-device uses Apple's speech recognition and never leaves your Mac. Cloud sends each recorded turn to your speech provider through Flash's core; leave Base URL empty for the provider's default or enter an OpenAI-compatible server.")
            }

            if model.speechToText == .cloud {
                Section {
                    if provider.hasTranscribeKey {
                        LabeledContent("API key") {
                            Label(
                                SettingsAccessibility.keychainSaved,
                                systemImage: "checkmark.circle.fill"
                            )
                            .foregroundStyle(contrast == .increased ? Color.primary : Color.green)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(SettingsAccessibility.keychainSaved)
                        }
                        Button("Remove Key", role: .destructive) {
                            provider.removeTranscribeKey()
                        }
                        .accessibilityLabel(SettingsAccessibility.removeSpeechToTextKey)
                        .accessibilityHint(SettingsAccessibility.removeKeyHint)
                    } else {
                        SecureField(
                            "API key",
                            text: $provider.transcribeKeyDraft,
                            prompt: Text("Paste the provider's API key")
                        )
                        .onSubmit {
                            provider.saveTranscribeKey()
                        }
                        .accessibilityLabel(SettingsAccessibility.speechToTextKey)
                        Button("Save Key") {
                            provider.saveTranscribeKey()
                        }
                        .disabled(
                            provider.transcribeKeyDraft
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                        .accessibilityLabel(SettingsAccessibility.saveSpeechToTextKey)
                        .accessibilityHint(SettingsAccessibility.saveKeyHint)
                    }
                    if let keyError = provider.keyError {
                        Label(keyError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(contrast == .increased ? Color.primary : Color.red)
                            .font(.footnote)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(keyError)
                    }
                } header: {
                    Text("Cloud speech-to-text key")
                } footer: {
                    Text("Keys live in your login Keychain and are sent only to this provider, through the core.")
                }
            }

            Section {
                Picker("Voice", selection: $provider.voiceSource) {
                    Text("System voice").tag(VoiceSource.system)
                    Text("Provider voice").tag(VoiceSource.provider)
                }
                if provider.voiceSource == .system {
                    Picker("System voice", selection: $model.voiceIdentifier) {
                        Text("System default").tag("")
                        ForEach(voiceOptions) { voice in
                            Text(voice.displayName).tag(voice.id)
                        }
                    }
                } else {
                    TextField(
                        "Base URL",
                        text: $provider.providerVoiceBaseURL,
                        prompt: Text("Provider API address")
                    )
                    .accessibilityLabel(SettingsAccessibility.providerVoiceBaseURL)
                    TextField(
                        "Model",
                        text: $provider.providerVoiceModel,
                        prompt: Text("Provider's speech model")
                    )
                    .accessibilityLabel(SettingsAccessibility.providerVoiceModel)
                    TextField(
                        "Voice",
                        text: $provider.providerVoice,
                        prompt: Text("The provider's voice id")
                    )
                    .accessibilityLabel(SettingsAccessibility.providerVoiceID)
                }
                Toggle("Speak answers", isOn: $model.speakAnswers)
                Toggle("Stop speaking when I talk", isOn: $model.interrupting)
            } header: {
                Text("Speaking")
            } footer: {
                Text("Speak answers reads replies aloud. System voices use the chosen voice on this Mac; provider voices send each sentence to your speech provider through the core and play the returned audio. Stopping when you talk needs the microphone and echo cancellation.")
            }

            if provider.voiceSource == .provider {
                Section {
                    if provider.hasSynthesizeKey {
                        LabeledContent("API key") {
                            Label(
                                SettingsAccessibility.keychainSaved,
                                systemImage: "checkmark.circle.fill"
                            )
                            .foregroundStyle(contrast == .increased ? Color.primary : Color.green)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(SettingsAccessibility.keychainSaved)
                        }
                        Button("Remove Key", role: .destructive) {
                            provider.removeSynthesizeKey()
                        }
                        .accessibilityLabel(SettingsAccessibility.removeProviderVoiceKey)
                        .accessibilityHint(SettingsAccessibility.removeKeyHint)
                    } else {
                        SecureField(
                            "API key",
                            text: $provider.synthesizeKeyDraft,
                            prompt: Text("Paste the provider's API key")
                        )
                        .onSubmit {
                            provider.saveSynthesizeKey()
                        }
                        .accessibilityLabel(SettingsAccessibility.providerVoiceKey)
                        Button("Save Key") {
                            provider.saveSynthesizeKey()
                        }
                        .disabled(
                            provider.synthesizeKeyDraft
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                        .accessibilityLabel(SettingsAccessibility.saveProviderVoiceKey)
                        .accessibilityHint(SettingsAccessibility.saveKeyHint)
                    }
                } header: {
                    Text("Provider voice key")
                } footer: {
                    Text("Keys live in your login Keychain and are sent only to this provider, through the core.")
                }
            }

            Section {
                Toggle("Send low-rate screen frames", isOn: $provider.liveScreenFrames)
            } header: {
                Text("Live engines")
            } footer: {
                Text("Gemini Live can see the screen at most once a second, downscaled so its longest side is 1,024 pixels. Needs Screen Recording and a Gemini Live brain; other live engines use audio only.")
            }
        }
        .formStyle(.grouped)
    }
}
