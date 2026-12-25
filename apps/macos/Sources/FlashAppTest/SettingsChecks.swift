import AppKit
import AVFoundation
import Design
import Foundation
import Settings
import Shared
import Speech
import SwiftUI

/// P1.6 Settings checks: bindings, Keychain, model probing, permissions and
/// the render surfaces for every settings page.
@MainActor
enum SettingsChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("settings.sections") { try checkSections() }
        registry.add("settings.bindings") { try checkBindings() }
        registry.add("settings.brain-provider") { try checkBrainProvider() }
        registry.add("settings.keychain") { try checkKeychain() }
        registry.add("settings.brain-probe") { try checkBrainProbe() }
        registry.add("settings.brain-setup") { try await checkBrainSetup() }
        registry.add("settings.permissions") { try await checkPermissions() }
        registry.add("settings.session-permission-order") { try checkSessionPermissionOrder() }
        registry.add("settings.about-and-voice") { try checkAboutAndVoice() }

        let pageSize = CGSize(width: 560, height: 760)

        surface("settings-general", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(GeneralSettingsPage(model: fixture.model, launch: fixture.launch))
        }
        surface("settings-brains", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(BrainSetupPanel(model: fixture.brain))
        }
        surface("settings-brains-connected", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make(brainConnected: true)
            return AnyView(BrainSetupPanel(model: fixture.brain))
        }
        surface("settings-voice", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(VoiceSettingsPage(model: fixture.model, catalog: fixture.voices))
        }
        surface("settings-look", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(LookSettingsPage(model: fixture.model))
        }
        surface("settings-control", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make(blockedApps: ["com.apple.mail", "Notes"])
            return AnyView(ControlSettingsPage(model: fixture.model))
        }
        surface("settings-permissions", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(PermissionsPanel(service: fixture.permissions))
        }
        surface("settings-privacy", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(PrivacySettingsPage(model: fixture.model, history: fixture.history))
        }
        surface("settings-about", size: pageSize, in: registry) {
            let fixture = SettingsFixtures.make()
            return AnyView(
                AboutSettingsPage(
                    appInfo: fixture.appInfo,
                    coreVersion: "0.1.0",
                    links: .project
                )
            )
        }
    }

    private static func surface(
        _ name: String,
        size: CGSize,
        in registry: CheckRegistry,
        content: @escaping @MainActor () -> AnyView
    ) {
        registry.addSurface(name, size: size) {
            AnyView(SnapshotSurface(size: size) { content() })
        }
    }

    // MARK: Sections

    private static func checkSections() throws {
        let titles = SettingsSection.allCases.map(\.title)
        try expectSetting(
            titles == ["General", "Brains", "Voice", "Look", "Control", "Permissions", "Privacy", "About"],
            "unexpected sections \(titles)"
        )
        let symbols = SettingsSection.allCases.map(\.systemImage)
        try expectSetting(Set(symbols).count == symbols.count, "duplicate sidebar symbols")
        for symbol in symbols {
            try expectSetting(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "missing symbol \(symbol)")
        }
    }

    // MARK: Bindings

    private static func checkBindings() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var changes = 0
        let model = SettingsModel(defaults: defaults) { changes += 1 }
        try expectSetting(model.startKey == .controlOption, "start key default")
        try expectSetting(model.sessionTimeout == 300, "timeout default")
        try expectSetting(model.sessionTimeoutEnabled, "timeout on by default")
        try expectSetting(model.sessionTimeoutMinutes == 5, "five minute default")
        try expectSetting(model.historyEnabled, "history default")

        model.launchAtLogin = true
        model.sessionTimeout = 600
        model.speechToText = .cloud
        model.voiceIdentifier = "voice.test"
        model.speakAnswers = false
        model.interrupting = false
        model.answerWith = .screen
        model.cursorSize = .large
        model.textSize = .extraLarge
        model.notchAnimation = false
        model.controlMode = .takeover
        model.addBlockedApps(["com.apple.mail", "Notes", "com.apple.mail", "  "])
        model.historyEnabled = false

        try expectSetting(SettingsKeys.launchAtLogin.read(from: defaults), "launch at login written")
        try expectSetting(SettingsKeys.sessionTimeout.read(from: defaults) == 600, "timeout written")
        try expectSetting(SettingsKeys.speechToText.read(from: defaults) == .cloud, "speech written")
        try expectSetting(SettingsKeys.voiceIdentifier.read(from: defaults) == "voice.test", "voice written")
        try expectSetting(SettingsKeys.speakAnswers.read(from: defaults) == false, "speak written")
        try expectSetting(SettingsKeys.interrupting.read(from: defaults) == false, "interrupt written")
        try expectSetting(SettingsKeys.answerWith.read(from: defaults) == .screen, "answer written")
        try expectSetting(SettingsKeys.cursorSize.read(from: defaults) == .large, "cursor written")
        try expectSetting(SettingsKeys.textSize.read(from: defaults) == .extraLarge, "text written")
        try expectSetting(SettingsKeys.notchAnimation.read(from: defaults) == false, "animation written")
        try expectSetting(SettingsKeys.controlMode.read(from: defaults) == .takeover, "control written")
        try expectSetting(
            SettingsKeys.blockedApps.read(from: defaults) == ["com.apple.mail", "Notes"],
            "blocked apps written and deduped"
        )
        try expectSetting(SettingsKeys.historyEnabled.read(from: defaults) == false, "history written")
        try expectSetting(changes > 0, "onChange was not called")

        model.removeBlockedApp("com.apple.mail")
        try expectSetting(
            SettingsKeys.blockedApps.read(from: defaults) == ["Notes"],
            "blocked app removed"
        )
        try expectSetting(
            BlockedApps.adding(["Notes"], to: ["Notes"]) == ["Notes"],
            "blocked apps keeps one copy"
        )
        try expectSetting(
            BlockedApps.displayName(for: "Notes") == "Notes",
            "an app stored by name is shown as its name"
        )

        model.sessionTimeoutEnabled = false
        try expectSetting(model.sessionTimeout == 0, "timeout off writes zero")
        try expectSetting(SettingsKeys.sessionTimeout.read(from: defaults) == 0, "zero persisted")
        model.sessionTimeoutEnabled = true
        try expectSetting(model.sessionTimeout == 300, "timeout on restores default")
        model.sessionTimeoutMinutes = 12
        try expectSetting(model.sessionTimeout == 720, "minutes convert to seconds")
        model.sessionTimeoutMinutes = 999
        try expectSetting(model.sessionTimeout == 3600, "minutes clamp at an hour")
        model.sessionTimeoutMinutes = 0
        try expectSetting(model.sessionTimeout == 60, "minutes clamp at one minute")

        model.startKey = .controlOption
        try expectSetting(SettingsKeys.startKey.read(from: defaults) == .controlOption, "start key written")
    }

    // MARK: Brain provider

    private static func checkBrainProvider() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = MemorySecretStore()
        let settings = BrainSettings(defaults: defaults, secrets: secrets)

        try expectSetting(settings.currentBrain() == nil, "no model means no brain")

        SettingsKeys.defaultBrainKind.write(.anthropic, to: defaults)
        SettingsKeys.fastModel.write("claude-test", to: defaults)
        SettingsKeys.baseURL.write("https://api.anthropic.com/", to: defaults)
        try secrets.save("sk-ant-test", for: "anthropic")

        guard let brain = settings.currentBrain() else {
            throw CheckFailure("expected a brain")
        }
        try expectSetting(brain.kind == .anthropic, "brain kind")
        try expectSetting(brain.model == "claude-test", "brain model")
        // The base URL field belongs to OpenAI-compatible brains; a stored one
        // must not carry another provider's key to that address.
        try expectSetting(brain.baseURL == nil, "anthropic brain took the stored base URL")
        try expectSetting(brain.apiKey == "sk-ant-test", "brain key")
        let debug = String(describing: brain)
        try expectSetting(!debug.contains("sk-ant-test"), "debug leaked the key")
        try expectSetting(debug.contains("<redacted>"), "debug did not redact the key")

        SettingsKeys.defaultBrainKind.write(.openaiCompatible, to: defaults)
        SettingsKeys.baseURL.write(" http://localhost:11434/v1 ", to: defaults)
        try expectSetting(
            settings.currentBrain()?.baseURL == "http://localhost:11434/v1",
            "openai-compatible brain lost its base URL"
        )
        SettingsKeys.defaultBrainKind.write(.anthropic, to: defaults)
        try expectSetting(settings.currentBrain()?.baseURL == nil, "switching provider kept the base URL")

        SettingsKeys.controlMode.write(.takeover, to: defaults)
        SettingsKeys.blockedApps.write(["Mail"], to: defaults)
        SettingsKeys.sessionTimeout.write(0, to: defaults)
        SettingsKeys.answerWith.write(.screen, to: defaults)
        SettingsKeys.speakAnswers.write(false, to: defaults)
        SettingsKeys.interrupting.write(false, to: defaults)
        SettingsKeys.historyEnabled.write(false, to: defaults)

        let json = settings.currentSettings()
        try expectSetting(json["control_mode"] == .string("takeover"), "control_mode")
        try expectSetting(json["blocked_apps"] == .array([.string("Mail")]), "blocked_apps")
        try expectSetting(json["session_timeout"] == .number(0), "session_timeout")
        try expectSetting(json["answer_with"] == .string("screen"), "answer_with")
        try expectSetting(json["speak_answers"] == .bool(false), "speak_answers")
        try expectSetting(json["interrupting"] == .bool(false), "interrupting")
        try expectSetting(json["history_enabled"] == .bool(false), "history_enabled")
        try expectSetting(!json.values.contains { $0.stringValue?.contains("sk-ant-test") == true }, "config leaked key")
    }

    // MARK: Keychain

    private static func checkKeychain() throws {
        let provider = "flash.test.\(UUID().uuidString)"
        defer { try? Keychain.delete(for: provider) }
        let store = KeychainSecretStore()

        try expectSetting(try store.read(for: provider) == nil, "empty before save")
        try store.save("sk-keychain-one", for: provider)
        try expectSetting(try store.read(for: provider) == "sk-keychain-one", "read after save")
        try store.save("sk-keychain-two", for: provider)
        try expectSetting(try store.read(for: provider) == "sk-keychain-two", "update replaces")
        try expectSetting(store.hasKey(for: provider), "hasKey after save")
        try store.delete(for: provider)
        try expectSetting(try store.read(for: provider) == nil, "nil after delete")
        try store.delete(for: provider)
    }

    // MARK: Model probe

    private static func checkBrainProbe() throws {
        let openAI = BrainConfigMessage(
            kind: .openaiCompatible,
            model: "",
            baseURL: "https://openrouter.ai/api/v1/",
            apiKey: "sk-secret"
        )
        let openAIRequest = try BrainProbeEndpoint.request(for: openAI)
        try expectSetting(
            openAIRequest.url?.absoluteString == "https://openrouter.ai/api/v1/models",
            "OpenAI-compatible URL \(String(describing: openAIRequest.url))"
        )
        try expectSetting(openAIRequest.httpMethod == "GET", "method")
        try expectSetting(openAIRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-secret", "auth header")
        try expectSetting(openAIRequest.url?.absoluteString.contains("sk-secret") == false, "key in URL")
        try expectSetting(openAIRequest.timeoutInterval == Tokens.Brains.testTimeout, "timeout")

        let defaultOpenAI = try BrainProbeEndpoint.request(
            for: BrainConfigMessage(kind: .openaiCompatible, model: "", baseURL: nil, apiKey: "sk")
        )
        try expectSetting(
            defaultOpenAI.url?.absoluteString == "https://api.openai.com/v1/models",
            "default OpenAI URL"
        )

        let localRequest = try BrainProbeEndpoint.request(
            for: BrainConfigMessage(
                kind: .openaiCompatible,
                model: "",
                baseURL: "http://localhost:11434/v1",
                apiKey: nil
            )
        )
        try expectSetting(
            localRequest.url?.absoluteString == "http://localhost:11434/v1/models",
            "local URL"
        )
        try expectSetting(localRequest.value(forHTTPHeaderField: "Authorization") == nil, "local auth header")

        let anthropicRequest = try BrainProbeEndpoint.request(
            for: BrainConfigMessage(kind: .anthropic, model: "", apiKey: "sk-ant")
        )
        try expectSetting(
            anthropicRequest.url?.absoluteString == "https://api.anthropic.com/v1/models?limit=1000",
            "Anthropic URL"
        )
        try expectSetting(anthropicRequest.value(forHTTPHeaderField: "x-api-key") == "sk-ant", "Anthropic key header")
        try expectSetting(
            anthropicRequest.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01",
            "Anthropic version header"
        )

        let geminiRequest = try BrainProbeEndpoint.request(
            for: BrainConfigMessage(kind: .gemini, model: "", apiKey: "gemini-secret")
        )
        try expectSetting(
            geminiRequest.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000",
            "Gemini URL"
        )
        try expectSetting(geminiRequest.value(forHTTPHeaderField: "x-goog-api-key") == "gemini-secret", "Gemini key header")
        try expectSetting(geminiRequest.url?.absoluteString.contains("gemini-secret") == false, "Gemini key in URL")

        try expectProbeError(.missingKey) {
            _ = try BrainProbeEndpoint.request(
                for: BrainConfigMessage(kind: .openaiCompatible, model: "", baseURL: nil, apiKey: nil)
            )
        }
        try expectProbeError(.missingKey) {
            _ = try BrainProbeEndpoint.request(
                for: BrainConfigMessage(kind: .anthropic, model: "", apiKey: "  ")
            )
        }
        try expectProbeError(.insecureBaseURL) {
            _ = try BrainProbeEndpoint.request(
                for: BrainConfigMessage(
                    kind: .openaiCompatible,
                    model: "",
                    baseURL: "http://example.com/v1",
                    apiKey: "sk"
                )
            )
        }
        try expectProbeError(.invalidBaseURL) {
            _ = try BrainProbeEndpoint.request(
                for: BrainConfigMessage(kind: .openaiCompatible, model: "", baseURL: "not a url", apiKey: "sk")
            )
        }
        try expectProbeError(.unsupportedProvider) {
            _ = try BrainProbeEndpoint.request(
                for: BrainConfigMessage(kind: .codex, model: "")
            )
        }

        let openAIFixture = Data(
            #"{"object":"list","data":[{"id":"gpt-5","object":"model"},{"id":"gpt-5-mini","object":"model"},{"id":"gpt-5","object":"model"},{"id":"  ","object":"model"}]}"#.utf8
        )
        try expectSetting(
            try BrainProbeEndpoint.models(from: openAIFixture, kind: .openaiCompatible) == ["gpt-5", "gpt-5-mini"],
            "OpenAI fixture parse"
        )
        let anthropicFixture = Data(
            #"{"data":[{"type":"model","id":"claude-sonnet-4-5","display_name":"Claude Sonnet 4.5"},{"type":"model","id":"claude-haiku-4-5","display_name":"Claude Haiku 4.5"}],"has_more":false}"#.utf8
        )
        try expectSetting(
            try BrainProbeEndpoint.models(from: anthropicFixture, kind: .anthropic)
                == ["claude-haiku-4-5", "claude-sonnet-4-5"],
            "Anthropic fixture parse"
        )
        let geminiFixture = Data(
            #"{"models":[{"name":"models/gemini-2.5-pro"},{"name":"models/gemini-2.5-flash"}]}"#.utf8
        )
        try expectSetting(
            try BrainProbeEndpoint.models(from: geminiFixture, kind: .gemini) == ["gemini-2.5-flash", "gemini-2.5-pro"],
            "Gemini fixture parse"
        )
        try expectSetting(
            try BrainProbeEndpoint.models(from: Data(#"{"data":[]}"#.utf8), kind: .openaiCompatible).isEmpty,
            "empty fixture"
        )
        try expectProbeError(.badResponse) {
            _ = try BrainProbeEndpoint.models(from: Data("not json".utf8), kind: .openaiCompatible)
        }
        try expectProbeError(.badResponse) {
            _ = try BrainProbeEndpoint.models(from: Data(#"{"models":[]}"#.utf8), kind: .anthropic)
        }
    }

    // MARK: Brain setup

    private static func checkBrainSetup() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = MemorySecretStore()
        let probe = StubBrainProbe(result: .success(["gpt-5", "gpt-5-mini", "o4-mini"]))
        var changes = 0
        let model = BrainSetupModel(defaults: defaults, secrets: secrets, probe: probe) {
            changes += 1
        }

        try expectSetting(model.kind == .openaiCompatible, "default provider")
        try expectSetting(!model.hasStoredKey, "no key at first")
        try expectSetting(model.models.isEmpty, "no models at first")
        try expectSetting(model.connection == .idle, "idle at first")
        try expectSetting(model.canTestConnection, "OpenAI-compatible can be tested")
        try expectSetting(!model.keyIsRequired, "local OpenAI-compatible servers may not need a key")

        model.baseURL = "https://api.openai.com/v1/"
        model.apiKeyDraft = "  sk-test  "
        await model.saveKeyAndTest()
        try expectSetting(secrets.value(for: "openai_compatible") == "sk-test", "key trimmed and saved")
        try expectSetting(model.hasStoredKey && model.apiKeyDraft.isEmpty, "saved key state")
        try expectSetting(model.connection == .connected(count: 3), "connected state \(model.connection)")
        try expectSetting(model.models == ["gpt-5", "gpt-5-mini", "o4-mini"], "models listed")
        try expectSetting(model.fastModel == "gpt-5", "first model picked as fast")
        try expectSetting(SettingsKeys.fastModel.read(from: defaults) == "gpt-5", "fast model persisted")
        try expectSetting(probe.received.last?.apiKey == "sk-test", "probe got the key")
        try expectSetting(probe.received.last?.baseURL == "https://api.openai.com/v1/", "probe got the base URL")
        try expectSetting(changes > 0, "onChange was not called")

        probe.result = .failure(BrainProbeError.unauthorized(401))
        model.apiKeyDraft = "sk-bad"
        await model.saveKeyAndTest()
        guard case .failed(let message) = model.connection else {
            throw CheckFailure("expected a failed connection, got \(model.connection)")
        }
        try expectSetting(message.contains("401"), "failure names the status: \(message)")
        try expectSetting(!message.contains("sk-bad"), "failure leaked the key")
        try expectSetting(model.models.isEmpty, "failed test clears the list")

        model.smartModel = "gpt-5"
        model.kind = .anthropic
        try expectSetting(SettingsKeys.defaultBrainKind.read(from: defaults) == .anthropic, "provider persisted")
        try expectSetting(model.fastModel.isEmpty && model.smartModel.isEmpty, "model picks reset on switch")
        try expectSetting(model.models.isEmpty && model.connection == .idle, "model list reset on switch")
        try expectSetting(!model.hasStoredKey, "keys are per provider")
        try expectSetting(model.keyIsRequired, "Anthropic needs a key")

        probe.result = .success(["claude-a", "claude-b"])
        model.apiKeyDraft = "sk-ant"
        await model.saveKeyAndTest()
        try expectSetting(secrets.value(for: "anthropic") == "sk-ant", "Anthropic key saved")
        try expectSetting(secrets.value(for: "openai_compatible") == "sk-bad", "other provider's key untouched")
        try expectSetting(model.fastModel == "claude-a", "Anthropic fast model")

        model.removeKey()
        try expectSetting(!model.hasStoredKey, "key removed")
        try expectSetting(secrets.value(for: "anthropic") == nil, "secret deleted")
        try expectSetting(model.models.isEmpty && model.connection == .idle, "removal clears the test")

        model.kind = .codex
        try expectSetting(!model.canTestConnection, "Codex has no model list")
        model.apiKeyDraft = "   "
        await model.saveKeyAndTest()
        try expectSetting(model.keyError == "Enter an API key first.", "empty key is refused")
    }

    // MARK: Permissions

    private static func checkPermissions() async throws {
        let titles = PermissionKind.allCases.map(\.title)
        try expectSetting(
            titles == ["Accessibility", "Screen Recording", "Microphone", "Speech Recognition"],
            "permission order"
        )
        for kind in PermissionKind.allCases {
            try expectSetting(
                NSImage(systemSymbolName: kind.systemImage, accessibilityDescription: nil) != nil,
                "missing symbol \(kind.systemImage)"
            )
        }
        // #41: Accessibility applies live, so only Screen Recording may need
        // a relaunch.
        let footer = PermissionsPanel.footerText
        try expectSetting(footer.contains("Accessibility applies right away"), "footer says Accessibility is live")
        try expectSetting(footer.contains("Screen Recording may need Flash to restart"), "footer names the relaunch case")
        try expectSetting(
            !footer.contains("Accessibility and Screen Recording"),
            "footer still says Accessibility waits for a relaunch"
        )

        try expectSetting(PermissionState(avStatus: .authorized) == .granted, "AV authorized")
        try expectSetting(PermissionState(avStatus: .denied) == .denied, "AV denied")
        try expectSetting(PermissionState(avStatus: .restricted) == .denied, "AV restricted")
        try expectSetting(PermissionState(avStatus: .notDetermined) == .notDetermined, "AV not determined")
        try expectSetting(PermissionState(speechStatus: .authorized) == .granted, "speech authorized")
        try expectSetting(PermissionState(speechStatus: .denied) == .denied, "speech denied")
        try expectSetting(PermissionState(speechStatus: .restricted) == .denied, "speech restricted")
        try expectSetting(PermissionState(speechStatus: .notDetermined) == .notDetermined, "speech not determined")

        var urls = Set<String>()
        for kind in PermissionKind.allCases {
            guard let url = SystemPermissionService.settingsURL(for: kind) else {
                throw CheckFailure("no settings URL for \(kind)")
            }
            try expectSetting(url.scheme == "x-apple.systempreferences", "wrong scheme for \(url)")
            try expectSetting(url.absoluteString.contains("Privacy_"), "missing privacy anchor for \(url)")
            urls.insert(url.absoluteString)
        }
        try expectSetting(urls.count == PermissionKind.allCases.count, "settings URLs collide")
        try expectSetting(
            SystemPermissionService.settingsURL(for: .accessibility)?.absoluteString
                .hasSuffix("Privacy_Accessibility") == true,
            "accessibility anchor"
        )
        try expectSetting(
            SystemPermissionService.settingsURL(for: .screenRecording)?.absoluteString
                .hasSuffix("Privacy_ScreenCapture") == true,
            "screen recording anchor"
        )
        try expectSetting(
            SystemPermissionService.settingsURL(for: .microphone)?.absoluteString
                .hasSuffix("Privacy_Microphone") == true,
            "microphone anchor"
        )
        try expectSetting(
            SystemPermissionService.settingsURL(for: .speechRecognition)?.absoluteString
                .hasSuffix("Privacy_SpeechRecognition") == true,
            "speech anchor"
        )

        let service = FakePermissionService(
            snapshot: PermissionSnapshot(
                accessibility: .denied,
                screenRecording: .denied,
                microphone: .notDetermined,
                speechRecognition: .denied
            )
        )
        let model = PermissionsModel(service: service)
        try expectSetting(model.state(for: .accessibility) == .denied, "initial accessibility")
        try expectSetting(model.state(for: .microphone) == .notDetermined, "initial microphone")
        service.snapshot.accessibility = .granted
        model.refresh()
        try expectSetting(model.state(for: .accessibility) == .granted, "row turns green on refresh")

        await model.request(.microphone)
        try expectSetting(service.requested == [.microphone], "request forwarded")
        model.openSettings(for: .screenRecording)
        try expectSetting(service.opened == [.screenRecording], "settings pane opened")

        let pollService = FakePermissionService(
            snapshot: PermissionSnapshot(
                accessibility: .denied,
                screenRecording: .denied,
                microphone: .denied,
                speechRecognition: .denied
            )
        )
        let pollModel = PermissionsModel(service: pollService)
        let pollTask = Task { await pollModel.poll() }
        try await Task.sleep(for: .milliseconds(120))
        pollService.snapshot.microphone = .granted
        let deadline = ContinuousClock.now + .seconds(2)
        while pollModel.state(for: .microphone) != .granted, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        pollTask.cancel()
        try expectSetting(pollModel.state(for: .microphone) == .granted, "polling turns the row green")
        try expectSetting(PermissionSnapshot.allGranted.state(for: .speechRecognition) == .granted, "all granted")
    }

    /// Session start asks Microphone, then Speech Recognition, then
    /// Accessibility, each at most once, and names a missing one.
    private static func checkSessionPermissionOrder() throws {
        try expectSetting(
            SessionPermissions.requestOrder == [.microphone, .speechRecognition, .accessibility],
            "request order"
        )
        var snapshot = PermissionSnapshot(
            accessibility: .notDetermined,
            screenRecording: .notDetermined,
            microphone: .notDetermined,
            speechRecognition: .notDetermined
        )
        var requested: Set<PermissionKind> = []
        var asked: [PermissionKind] = []
        // Simulate the user allowing each prompt as it appears.
        while case .request(let kind) = SessionPermissions.next(in: snapshot, requested: requested) {
            asked.append(kind)
            requested.insert(kind)
            switch kind {
            case .microphone: snapshot.microphone = .granted
            case .speechRecognition: snapshot.speechRecognition = .granted
            case .accessibility: snapshot.accessibility = .granted
            case .screenRecording: snapshot.screenRecording = .granted
            }
            try expectSetting(asked.count <= 3, "asked too many times")
        }
        try expectSetting(asked == [.microphone, .speechRecognition, .accessibility], "asked in order: \(asked)")
        try expectSetting(
            SessionPermissions.next(in: snapshot, requested: requested) == .ready,
            "ready once all three are granted; Screen Recording isn't required"
        )

        // A denied microphone is reported, and nothing after it is asked.
        snapshot.microphone = .denied
        try expectSetting(
            SessionPermissions.next(in: snapshot, requested: []) == .missing(.microphone),
            "denied microphone is missing"
        )
        // Accessibility after its prompt is still not trusted: report it, don't prompt again.
        snapshot.microphone = .granted
        snapshot.accessibility = .denied
        try expectSetting(
            SessionPermissions.next(in: snapshot, requested: [.accessibility]) == .missing(.accessibility),
            "accessibility pending in System Settings is missing"
        )
        snapshot.accessibility = .notDetermined
        try expectSetting(
            SessionPermissions.next(in: snapshot, requested: [.accessibility]) == .missing(.accessibility),
            "a prompt is shown at most once per session"
        )

        for kind in PermissionKind.allCases {
            let notice = SessionPermissions.notice(for: kind)
            try expectSetting(notice.contains("System Settings"), "\(kind) notice says where")
        }
        try expectSetting(SessionPermissions.notice(for: .microphone).contains("Microphone"), "names the microphone")
        try expectSetting(SessionPermissions.notice(for: .accessibility).contains("Accessibility"), "names accessibility")

        // Accessibility and Screen Recording have no "not asked" state of their own.
        try expectSetting(PermissionState(trusted: true, prompted: false) == .granted, "trusted is granted")
        try expectSetting(PermissionState(trusted: true, prompted: true) == .granted, "trusted after prompt")
        try expectSetting(PermissionState(trusted: false, prompted: false) == .notDetermined, "never prompted asks")
        try expectSetting(PermissionState(trusted: false, prompted: true) == .denied, "prompted and untrusted opens Settings")
    }

    // MARK: About, voices and history

    private static func checkAboutAndVoice() throws {
        let voices = [
            VoiceOption(id: "a", name: "Ava", language: "English"),
            VoiceOption(id: "b", name: "Tom", language: "English"),
        ]
        try expectSetting(
            VoiceOptions.withCurrent("b", in: voices).map(\.id) == ["a", "b"],
            "existing voice stays in place"
        )
        let withMissing = VoiceOptions.withCurrent("gone", in: voices)
        try expectSetting(withMissing.count == 3, "missing saved voice is shown")
        try expectSetting(withMissing.first?.id == "gone", "missing saved voice first")
        try expectSetting(VoiceOptions.withCurrent("", in: voices).count == 2, "no saved voice adds nothing")
        try expectSetting(voices[0].displayName == "Ava — English", "voice display name")

        guard let source = AboutLinks.project.source,
              let license = AboutLinks.project.license,
              let issues = AboutLinks.project.issues
        else {
            throw CheckFailure("about links are missing")
        }
        try expectSetting(source.absoluteString == "https://github.com/aaravbangsmetal/flash", "source link")
        try expectSetting(license.absoluteString.hasSuffix("/blob/main/LICENSE"), "license link")
        try expectSetting(issues.absoluteString.hasSuffix("/issues"), "issues link")

        let counter = Counter()
        let token = NotificationCenter.default.addObserver(
            forName: SystemHistoryClearer.notification,
            object: nil,
            queue: nil
        ) { _ in
            counter.bump()
        }
        SystemHistoryClearer().clear()
        NotificationCenter.default.removeObserver(token)
        try expectSetting(counter.value == 1, "clear history posted once")

        let info = AppInfo(version: "1.2.3", build: "45")
        try expectSetting(info.version == "1.2.3" && info.build == "45", "app info")
        try expectSetting(!AppInfo.current.version.isEmpty, "current app version")
    }

    private static func expectProbeError(_ expected: BrainProbeError, _ body: () throws -> Void) throws {
        do {
            try body()
            throw CheckFailure("expected \(expected)")
        } catch let error as BrainProbeError {
            try expectSetting(error == expected, "expected \(expected), got \(error)")
        }
    }
}

// MARK: - Support

func makeDefaults() -> (UserDefaults, String) {
    let suite = "flash-app-test-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    return (defaults, suite)
}

func expectSetting(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}

final class MemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: String] = [:]

    func read(for provider: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return keys[provider]
    }

    func save(_ key: String, for provider: String) throws {
        lock.lock()
        defer { lock.unlock() }
        keys[provider] = key
    }

    func delete(for provider: String) throws {
        lock.lock()
        defer { lock.unlock() }
        keys.removeValue(forKey: provider)
    }

    func value(for provider: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return keys[provider]
    }
}

@MainActor
final class StubBrainProbe: BrainModelProbing {
    var result: Result<[String], Error>
    private(set) var received: [BrainConfigMessage] = []

    init(result: Result<[String], Error>) {
        self.result = result
    }

    func models(for config: BrainConfigMessage) async throws -> [String] {
        received.append(config)
        return try result.get()
    }
}

@MainActor
final class FakePermissionService: PermissionService {
    var snapshot: PermissionSnapshot
    private(set) var requested: [PermissionKind] = []
    private(set) var opened: [PermissionKind] = []
    var grantOnRequest: PermissionKind?

    init(snapshot: PermissionSnapshot) {
        self.snapshot = snapshot
    }

    func current() -> PermissionSnapshot {
        snapshot
    }

    func request(_ kind: PermissionKind) async {
        requested.append(kind)
        if grantOnRequest == kind {
            switch kind {
            case .accessibility: snapshot.accessibility = .granted
            case .screenRecording: snapshot.screenRecording = .granted
            case .microphone: snapshot.microphone = .granted
            case .speechRecognition: snapshot.speechRecognition = .granted
            }
        }
    }

    func openSettings(for kind: PermissionKind) {
        opened.append(kind)
    }
}

@MainActor
final class FakeVoiceCatalog: VoiceCatalog {
    let options: [VoiceOption]

    init(options: [VoiceOption]) {
        self.options = options
    }

    func voices() -> [VoiceOption] {
        options
    }
}

@MainActor
final class FakeLaunchAtLogin: LaunchAtLoginControlling {
    var isEnabled: Bool
    var failNext = false

    init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    func setEnabled(_ enabled: Bool) throws {
        if failNext {
            failNext = false
            throw CheckFailure("launch item refused")
        }
        isEnabled = enabled
    }
}

@MainActor
final class RecordingHistory: HistoryClearing {
    private(set) var clears = 0

    func clear() {
        clears += 1
    }
}

/// A defaults suite and services for SwiftUI previews and captures. The suite
/// is discarded once the models have read it, so renders never touch the real
/// settings.
@MainActor
struct SettingsFixtures {
    let model: SettingsModel
    let brain: BrainSetupModel
    let permissions: FakePermissionService
    let voices: FakeVoiceCatalog
    let launch: FakeLaunchAtLogin
    let history: RecordingHistory
    let appInfo: AppInfo

    static func make(
        brainConnected: Bool = false,
        blockedApps: [String] = ["com.apple.mail"]
    ) -> SettingsFixtures {
        let suite = "flash-app-test-render-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("could not open fixture defaults")
        }
        SettingsKeys.blockedApps.write(blockedApps, to: defaults)
        SettingsKeys.baseURL.write("https://api.openai.com/v1", to: defaults)
        SettingsKeys.fastModel.write("gpt-5-mini", to: defaults)
        SettingsKeys.smartModel.write("gpt-5", to: defaults)
        SettingsKeys.voiceIdentifier.write("voice.example.ava", to: defaults)
        SettingsKeys.sessionTimeout.write(300, to: defaults)

        let secrets = MemorySecretStore()
        try? secrets.save("sk-fixture", for: BrainKind.openaiCompatible.rawValue)
        let sampleModels = ["gpt-5", "gpt-5-mini", "o4-mini"]
        let brain = BrainSetupModel(
            defaults: defaults,
            secrets: secrets,
            probe: StubBrainProbe(result: .success(sampleModels)),
            initialModels: brainConnected ? sampleModels : [],
            initialConnection: brainConnected ? .connected(count: sampleModels.count) : .idle
        )
        let model = SettingsModel(defaults: defaults)
        defaults.removePersistentDomain(forName: suite)

        return SettingsFixtures(
            model: model,
            brain: brain,
            permissions: FakePermissionService(
                snapshot: PermissionSnapshot(
                    accessibility: .granted,
                    screenRecording: .denied,
                    microphone: .notDetermined,
                    speechRecognition: .granted
                )
            ),
            voices: FakeVoiceCatalog(options: [
                VoiceOption(id: "voice.example.ava", name: "Ava", language: "English (United States)"),
                VoiceOption(id: "voice.example.tom", name: "Tom", language: "English (United Kingdom)"),
            ]),
            launch: FakeLaunchAtLogin(isEnabled: false),
            history: RecordingHistory(),
            appInfo: AppInfo(version: "0.1.0", build: "1")
        )
    }
}

/// Draws a real NSHostingView offscreen so captures include the native
/// AppKit-backed controls (Forms, pickers, sidebars) that `ImageRenderer`
/// alone cannot draw. The raster is then returned as a SwiftUI `Image`.
@MainActor
struct SnapshotSurface<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    private let size: CGSize
    private let content: Content

    init(size: CGSize, @ViewBuilder content: () -> Content) {
        self.size = size
        self.content = content()
    }

    var body: some View {
        if let image = Snapshot.render(content, size: size, scheme: colorScheme) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
        } else {
            content
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

@MainActor
enum Snapshot {
    static func render<Content: View>(
        _ content: Content,
        size: CGSize,
        scheme: ColorScheme
    ) -> NSImage? {
        _ = NSApplication.shared
        let root = content
            .environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .active)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.appearance = appearance
        // Lists and split views only populate once hosted in a window. This
        // window is never ordered on screen.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return nil
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func bump() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
