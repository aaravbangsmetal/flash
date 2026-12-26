import Design
import Shared
import SwiftUI

/// Look: how answers appear, cursor size, on-screen text size and notch motion.
@MainActor
public struct LookSettingsPage: View {
    private let model: SettingsModel

    public init(model: SettingsModel) {
        self.model = model
    }

    public var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Answer with", selection: $model.answerWith) {
                    Text("Voice").tag(AnswerWith.voice)
                    Text("Screen").tag(AnswerWith.screen)
                    Text("Both").tag(AnswerWith.both)
                }
                Text(answerExplanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Answers")
            }

            Section {
                Picker("Cursor size", selection: $model.cursorSize) {
                    Text("Small").tag(CursorSize.small)
                    Text("Medium").tag(CursorSize.medium)
                    Text("Large").tag(CursorSize.large)
                }
                Picker("On-screen text", selection: $model.textSize) {
                    Text("S")
                        .tag(TextSize.small)
                        .accessibilityLabel(SettingsAccessibility.onScreenTextOption(.small))
                    Text("M")
                        .tag(TextSize.medium)
                        .accessibilityLabel(SettingsAccessibility.onScreenTextOption(.medium))
                    Text("L")
                        .tag(TextSize.large)
                        .accessibilityLabel(SettingsAccessibility.onScreenTextOption(.large))
                    Text("XL")
                        .tag(TextSize.extraLarge)
                        .accessibilityLabel(SettingsAccessibility.onScreenTextOption(.extraLarge))
                }
            } header: {
                Text("Cursor and text")
            } footer: {
                Text("Text size applies to answers and notes Flash puts on screen.")
            }

            Section {
                Toggle("Notch animation", isOn: $model.notchAnimation)
            } header: {
                Text("Notch")
            } footer: {
                Text("Animate the notch between states. With Reduce Motion on, Flash uses fades instead.")
            }
        }
        .formStyle(.grouped)
    }

    private var answerExplanation: String {
        switch model.answerWith {
        case .voice:
            "Flash speaks the answer and shows a one-line caption in the notch."
        case .screen:
            "Flash writes the answer in the notch card, or beside its cursor when the answer is about something on screen."
        case .both:
            "Flash speaks the answer and shows it on screen."
        }
    }
}
