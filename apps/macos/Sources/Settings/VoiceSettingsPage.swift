import Design
import Shared
import SwiftUI

/// Voice: speech to text, system voice, spoken answers and interrupting.
@MainActor
public struct VoiceSettingsPage: View {
    private let model: SettingsModel
    private let voices: [VoiceOption]

    public init(model: SettingsModel, catalog: any VoiceCatalog) {
        self.model = model
        self.voices = catalog.voices()
    }

    public var body: some View {
        @Bindable var model = model
        let voiceOptions = VoiceOptions.withCurrent(model.voiceIdentifier, in: voices)
        Form {
            Section {
                Picker("Speech to text", selection: $model.speechToText) {
                    Text("On-device (Apple)").tag(SpeechToText.onDevice)
                }
            } header: {
                Text("Listening")
            } footer: {
                Text("Flash hears you with Apple's on-device speech to text. Cloud and local speech options come in a later phase.")
            }

            Section {
                Picker("Voice", selection: $model.voiceIdentifier) {
                    Text("System default").tag("")
                    ForEach(voiceOptions) { voice in
                        Text(voice.displayName).tag(voice.id)
                    }
                }
                Toggle("Speak answers", isOn: $model.speakAnswers)
                Toggle("Stop speaking when I talk", isOn: $model.interrupting)
            } header: {
                Text("Speaking")
            } footer: {
                Text("Speak answers reads replies aloud with the chosen system voice. Stopping when you talk needs the microphone and echo cancellation.")
            }
        }
        .formStyle(.grouped)
    }
}
