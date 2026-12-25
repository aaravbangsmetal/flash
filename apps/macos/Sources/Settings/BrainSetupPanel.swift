import Design
import Shared
import SwiftUI

/// The provider, Keychain key, Test connection and model pickers, shared by
/// Settings › Brains and the first-launch brain step.
@MainActor
public struct BrainSetupPanel: View {
    private let model: BrainSetupModel
    @State private var showAllModels: Bool

    public init(
        model: BrainSetupModel? = nil,
        probe: (any BrainModelProbing)? = nil,
        onChange: @escaping @MainActor () -> Void = {}
    ) {
        let resolved = model ?? BrainSetupModel(probe: probe, onChange: onChange)
        self.model = resolved
        _showAllModels = State(initialValue: !resolved.models.isEmpty)
    }

    public var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Provider", selection: $model.kind) {
                    ForEach(BrainKind.allCases, id: \.self) { kind in
                        Text(BrainKindLabels.title(for: kind)).tag(kind)
                    }
                }
                if model.kind == .openaiCompatible {
                    TextField(
                        "Base URL",
                        text: $model.baseURL,
                        prompt: Text("Provider API address")
                    )
                    Text("Leave empty for OpenAI's API, or enter another provider's or local server's API address.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let note = BrainKindLabels.note(for: model.kind) {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Provider")
            }

            if model.showsAPIKeyField {
                Section {
                    if model.hasStoredKey {
                        LabeledContent("API key") {
                            Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        Button("Remove Key", role: .destructive) {
                            model.removeKey()
                        }
                    } else {
                        SecureField(
                            "API key",
                            text: $model.apiKeyDraft,
                            prompt: Text("Paste the provider's API key")
                        )
                        .onSubmit {
                            Task { await model.saveKeyAndTest() }
                        }
                        Button("Save Key") {
                            Task { await model.saveKeyAndTest() }
                        }
                        .disabled(
                            model.apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || model.connection == .testing
                        )
                    }
                    if let keyError = model.keyError {
                        Label(keyError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                } header: {
                    Text("API key")
                } footer: {
                    Text("Keys live in your login Keychain and are sent only to this provider. Saving a key tests it straight away.")
                }
            }

            Section("Connection") {
                Button {
                    Task { await model.testConnection() }
                } label: {
                    HStack(spacing: Tokens.Spacing.s) {
                        if model.connection == .testing {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(model.connection == .testing ? "Testing…" : "Test Connection")
                    }
                }
                .disabled(model.connection == .testing || !model.canTestConnection)
                connectionStatus
            }

            if model.canTestConnection {
                Section {
                    if model.models.isEmpty {
                        Text("Models appear here after Test Connection.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Fast model", selection: $model.fastModel) {
                            ForEach(fastOptions, id: \.self) { identifier in
                                Text(identifier).tag(identifier)
                            }
                        }
                        Picker("Smart model", selection: $model.smartModel) {
                            Text("None").tag("")
                            ForEach(fastOptions, id: \.self) { identifier in
                                Text(identifier).tag(identifier)
                            }
                        }
                        DisclosureGroup("All models (\(model.models.count))", isExpanded: $showAllModels) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                                    ForEach(model.models, id: \.self) { identifier in
                                        Text(identifier)
                                            .font(.callout)
                                            .foregroundStyle(
                                                identifier == model.fastModel || identifier == model.smartModel
                                                    ? .primary
                                                    : .secondary
                                            )
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: Tokens.Brains.modelListHeight)
                        }
                    }
                } header: {
                    Text("Models")
                } footer: {
                    Text("These are the models the provider reported. Pick a fast model for most work, and optionally a smart model for when the fast one asks for help.")
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.connection) { _, connection in
            if case .connected = connection {
                showAllModels = true
            }
        }
    }

    @ViewBuilder
    private var connectionStatus: some View {
        switch model.connection {
        case .idle:
            Text("Test the key to list the models this provider offers.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .testing:
            Text("Checking the key with the provider…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .connected(let count):
            Label(
                count == 0
                    ? "Connected, but the provider listed no models."
                    : "Connected — \(count) model\(count == 1 ? "" : "s") available.",
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
            .font(.callout)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.callout)
        }
    }

    private var fastOptions: [String] {
        var options = model.models
        if !model.fastModel.isEmpty && !options.contains(model.fastModel) {
            options.insert(model.fastModel, at: 0)
        }
        return options
    }
}
