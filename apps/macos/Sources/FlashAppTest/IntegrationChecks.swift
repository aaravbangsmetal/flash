import CoreBridge
import CoreGraphics
import Foundation
import Overlay
import Shared
import Tools

/// The app-side contract checks: the protocol types, the settings keys, the
/// live C ABI path from `CoreClient` to typed events on the main actor, and
/// P1.7's scripted end-to-end run through the real core with fake tools.
@MainActor
enum IntegrationChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("core.event-decoder") { try checkEventDecoder() }
        registry.add("core.contract-messages") { try checkContractMessages() }
        registry.add("core.brain-model-probe") { try await checkBrainModelProbe() }
        registry.add("core.hello-and-session") { try await checkHelloAndSession() }
        registry.add("core.not-in-session") { try await checkNotInSession() }
        registry.add("integration.blocked-app-gate") { try await checkBlockedAppGate() }
        registry.add("shared.settings-keys") { try checkSettingsKeys() }
        registry.add("shared.protocol-tools") { try checkProtocolTools() }
        registry.add("integration.scripted-run") { try await checkScriptedRun() }
        registry.add("integration.scripted-tool-failure") { try await checkScriptedToolFailure() }
        registry.add("integration.screenshot-across-sessions") {
            try await checkScreenshotAcrossSessions()
        }
        registry.add("integration.element-point") { try await checkElementPoint() }
        registry.add("integration.runbook") { try await checkRunbook() }
    }

    // MARK: The P1.7 runbook, end to end

    /// One session through the real `CoreClient` and the core's `runbook`
    /// script: "open TextEdit" (instant), "write hello", "point at the New
    /// Note button" and "open Notes and write hello". The app's real tool
    /// registry runs `screen.read` on a fixture tree, `ui.type` into a
    /// recording input poster and `cursor.point` into the real overlay
    /// presenter; only `app.open` and `ui.set_value` are fakes, so nothing
    /// launches, posts input or calls Accessibility.
    private static func checkRunbook() async throws {
        setenv("FLASH_CORE_SCRIPTED", "runbook", 1)
        defer { unsetenv("FLASH_CORE_SCRIPTED") }

        let tree = AXNode(
            id: 0,
            role: "AXWindow",
            title: "Notes",
            frame: AXRect(x: 0, y: 0, width: 800, height: 600),
            children: [
                AXNode(id: 1, role: "AXButton", title: "New Note", frame: AXRect(x: 40, y: 100, width: 80, height: 30)),
                AXNode(id: 2, role: "AXSearchField", title: "Search", frame: AXRect(x: 200, y: 100, width: 200, height: 30)),
                AXNode(id: 3, role: "AXTextArea", title: "Note body", frame: AXRect(x: 200, y: 160, width: 500, height: 400)),
            ]
        )
        let store = ElementStore()
        let model = OverlayModel()
        let screen = OverlayScreen(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
        let presenter = OverlayPresenter(
            model: model,
            screensProvider: { [screen] },
            primaryHeightProvider: { 900 },
            reduceMotion: { true },
            pointerProvider: { nil },
            windowFactory: nil,
            resolveElement: { reference in store.center(for: reference) }
        )
        let poster = RecordingPoster()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-runbook-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let trace = Trace()
        let registry = ToolRegistry()
        FlashTools.registerAll(
            in: registry,
            overlay: presenter,
            permissions: AlwaysAllowed(),
            reader: FixtureReader(treeRead: AXTreeRead(tree: tree, elements: [:])),
            screenshotStore: ScreenshotStore(directory: directory),
            capturer: FixtureCapturer(),
            input: poster,
            sleeper: ToolSleeper { _ in },
            secureInput: { false },
            elementStore: store
        )
        let appOpen = FakeTool(name: "app.open", result: ToolResult(ok: true), trace: trace)
        let setValue = FakeTool(name: "ui.set_value", result: ToolResult(ok: true), trace: trace)
        registry.register(appOpen)
        registry.register(setValue)
        // A fixed pid keeps the read off whatever app the runner has in front.
        // The wrapper adds the protocol header while the tools' own half of
        // #33 is still pending, and leaves a header already present alone.
        registry.register(
            HeaderScreenRead(
                inner: ScreenReadTool(
                    permissions: AlwaysAllowed(),
                    store: store,
                    reader: FixtureReader(treeRead: AXTreeRead(tree: tree, elements: [:])),
                    appPID: { _ in 1 },
                    sleeper: ToolSleeper { _ in }
                )
            )
        )

        let recorder = CoreRecorder(trace: trace, registry: registry)
        let core = recorder.makeClient()
        try expect(core.hello(tools: registry.names), "hello rejected")
        try expect(
            core.config(
                brain: BrainConfigMessage(kind: .openaiCompatible, model: "scripted"),
                settings: [:]
            ),
            "config rejected"
        )
        try expect(core.sessionStart(), "session.start rejected")
        try await waitUntil("listening") { recorder.events.contains(.state(.listening)) }

        func turn(_ words: String) async throws -> [String] {
            let start = recorder.events.count
            try expect(core.userFinal(words), "user.final rejected for \(words)")
            try await waitUntil("the end of \(words)") {
                recorder.events[start...].contains(.state(.listening))
            }
            return recorder.events[start...].compactMap(stepSummary)
        }

        // Task 1: an instant request, no model.
        let open = try await turn("open TextEdit")
        try expect(
            open == ["state:acting", "step:running", "tool.call:app.open", "step:done", "state:listening"],
            "open TextEdit: \(open)"
        )
        try expect(appOpen.argsSeen == ["name": .string("TextEdit")], "app.open args \(appOpen.argsSeen ?? [:])")

        // Task 2: write at the caret through the real ui.type handler.
        let write = try await turn("write hello")
        try expect(
            write == [
                "state:thinking", "state:acting", "step:running", "tool.call:ui.type", "step:done",
                "state:speaking", "say:Done.:false", "say::true", "state:listening",
            ],
            "write hello: \(write)"
        )
        try expect(poster.typedText == "hello", "typed \(poster.typedText)")
        try expect(poster.warps.isEmpty, "typing moved the pointer")

        // Task 3: read the screen, then point at the button without acting.
        let point = try await turn("point at the New Note button")
        try expect(
            point == [
                "state:thinking", "state:acting",
                "step:running", "tool.call:screen.read", "step:done",
                "step:running", "tool.call:cursor.point", "step:done",
                "state:speaking", "say:It's here.:false", "say::true", "state:listening",
            ],
            "point: \(point)"
        )
        try expect(model.contents.cursor.isVisible, "cursor hidden")
        try expect(model.contents.cursor.position == CGPoint(x: 80, y: 115), "cursor at \(String(describing: model.contents.cursor.position))")
        try expect(model.contents.cursor.label == "New Note", "cursor label \(String(describing: model.contents.cursor.label))")
        try expect(poster.clicks == 0, "pointing clicked")

        // The headline request: open, read, set the body, answer.
        let notes = try await turn("open Notes and write hello")
        try expect(
            notes == [
                "state:thinking", "state:acting",
                "step:running", "tool.call:app.open", "step:done",
                "step:running", "tool.call:screen.read", "step:done",
                "step:running", "tool.call:ui.set_value", "step:done",
                "state:speaking", "say:Done.:false", "say::true", "state:listening",
            ],
            "open Notes and write hello: \(notes)"
        )
        try expect(appOpen.argsSeen == ["name": .string("Notes")], "app.open args \(appOpen.argsSeen ?? [:])")
        try expect(
            setValue.argsSeen == ["target": .string("#4"), "text": .string("hello")],
            "ui.set_value args \(setValue.argsSeen ?? [:])"
        )
        try expect(store.center(for: "#4") == CGPoint(x: 450, y: 360), "#4 is not the note body")

        try expect(!recorder.events.contains { if case .error = $0 { true } else { false } }, "unexpected error")
        try expect(!recorder.events.contains { if case .confirm = $0 { true } else { false } }, "unexpected confirm")

        try expect(core.sessionStop(.escape), "session.stop rejected")
        try await waitUntil("idle") { recorder.events.last == .state(.idle) }
    }

    // MARK: Event decoding

    private static func checkEventDecoder() throws {
        try expectDecodes(
            #"{"type":"hello","protocol":1,"core":"0.0.0"}"#,
            .hello(protocolVersion: 1, core: "0.0.0")
        )
        try expectDecodes(#"{"type":"state","state":"listening"}"#, .state(.listening))
        try expectDecodes(
            #"{"type":"step","id":"i1","label":"Open Notes","status":"running"}"#,
            .step(id: "i1", label: "Open Notes", status: .running)
        )
        try expectDecodes(
            #"{"type":"tool.call","id":"i1","name":"app.open","args":{"name":"Notes"}}"#,
            .toolCall(id: "i1", name: "app.open", args: ["name": .string("Notes")])
        )
        try expectDecodes(#"{"type":"say","text":"Done.","done":true}"#, .say(text: "Done.", done: true))
        try expectDecodes(
            #"{"type":"audio","pcm16":"AQID","rate":24000}"#,
            .audio(pcm16: Data([1, 2, 3]), rate: 24000)
        )
        try expectDecodes(
            ##"{"type":"confirm","id":"c1","text":"Send it?","target":"#4"}"##,
            .confirm(id: "c1", text: "Send it?", target: .element("#4"))
        )
        try expectDecodes(
            #"{"type":"confirm","id":"c2","text":"Send it?","target":{"x":10,"y":20}}"#,
            .confirm(id: "c2", text: "Send it?", target: .point(CGPoint(x: 10, y: 20)))
        )
        try expectDecodes(
            #"{"type":"error","code":"blocked_by_os","message":"secure input"}"#,
            .error(code: .blockedByOs, message: "secure input")
        )
        try expectDecodes(
            #"{"type":"brain.models.result","id":"m1","ok":true,"models":["fast-model","smart-model"]}"#,
            .brainModels(
                id: "m1",
                ok: true,
                models: ["fast-model", "smart-model"],
                error: nil
            )
        )
        try expectDecodes(
            #"{"type":"brain.models.result","id":"m1","ok":false,"error":{"code":"unauthorized","status":401}}"#,
            .brainModels(
                id: "m1",
                ok: false,
                models: [],
                error: ProviderFailure(code: .unauthorized, status: 401)
            )
        )
        try expectDecodes(
            #"{"type":"speech.transcript","id":"s1","ok":true,"text":"Open Notes."}"#,
            .speechTranscript(id: "s1", ok: true, text: "Open Notes.", error: nil)
        )
        try expectDecodes(
            #"{"type":"speech.transcript","id":"s1","ok":false,"error":{"code":"no_provider"}}"#,
            .speechTranscript(
                id: "s1",
                ok: false,
                text: "",
                error: ProviderFailure(code: .noProvider)
            )
        )
        try expectDecodes(
            #"{"type":"speech.audio","id":"s2","ok":true,"pcm16":"AQID","rate":24000}"#,
            .speechAudio(
                id: "s2",
                ok: true,
                pcm16: Data([1, 2, 3]),
                rate: 24000,
                error: nil
            )
        )
        try expectDecodes(
            #"{"type":"speech.audio","id":"s2","ok":false,"error":{"code":"too_large"}}"#,
            .speechAudio(
                id: "s2",
                ok: false,
                pcm16: Data(),
                rate: 0,
                error: ProviderFailure(code: .tooLarge)
            )
        )
        // A newer core's unknown provider code still answers the waiter.
        try expectDecodes(
            #"{"type":"brain.models.result","id":"m2","ok":false,"error":{"code":"future_code","status":500}}"#,
            .brainModels(
                id: "m2",
                ok: false,
                models: [],
                error: ProviderFailure(code: .failed, status: 500)
            )
        )
        try expectDecodes(#"{"type":"future","x":1}"#, .unknown(type: "future"))

        // Malformed and unknown events must not crash the decoder.
        for bad in [
            "not json",
            #"[]"#,
            #"{"type":"state"}"#,
            #"{"type":"state","state":"dancing"}"#,
            #"{"type":"audio","pcm16":"%%%","rate":24000}"#,
            #"{"type":"error","code":"made_up","message":"x"}"#,
        ] {
            do {
                _ = try CoreEventDecoder.decode(Data(bad.utf8))
                throw CheckFailure("expected decoding to fail for \(bad)")
            } catch is CoreEventError {
                // Expected.
            }
        }
    }

    private static func expectDecodes(_ json: String, _ expected: CoreEvent) throws {
        let decoded = try CoreEventDecoder.decode(Data(json.utf8))
        try expect(decoded == expected, "\(json) decoded to \(decoded), expected \(expected)")
    }

    // MARK: Contract messages

    /// The app's builders emit the phase 2 wire shape, and `Debug` never shows
    /// a cloud or speech secret.
    private static func checkContractMessages() throws {
        let cloud = BrainConfigMessage(
            kind: .bedrock,
            model: "model",
            region: "us-east-1",
            project: "project-1",
            endpoint: "https://resource.openai.azure.com",
            apiVersion: "2024-10-21",
            accessKeyID: "AKIA-TEST",
            secretAccessKey: "secret-access-key",
            sessionToken: "session-token",
            accessToken: "access-token"
        )
        let models = ClientMessage.brainModels(id: "m1", brain: cloud).objectValue ?? [:]
        try expect(models["type"] == .string("brain.models"), "brain.models type")
        try expect(models["id"] == .string("m1"), "brain.models id")
        let brain = models["brain"]?.objectValue ?? [:]
        try expect(brain["kind"] == .string("bedrock"), "bedrock kind")
        try expect(brain["region"] == .string("us-east-1"), "region")
        try expect(brain["project"] == .string("project-1"), "project")
        try expect(brain["endpoint"] == .string("https://resource.openai.azure.com"), "endpoint")
        try expect(brain["api_version"] == .string("2024-10-21"), "api version")
        try expect(brain["access_key_id"] == .string("AKIA-TEST"), "access key id")
        try expect(brain["secret_access_key"] == .string("secret-access-key"), "secret access key")
        try expect(brain["session_token"] == .string("session-token"), "session token")
        try expect(brain["access_token"] == .string("access-token"), "access token")
        let debug = String(describing: cloud)
        for secret in ["AKIA-TEST", "secret-access-key", "session-token", "access-token"] {
            try expect(!debug.contains(secret), "debug leaked \(secret)")
        }
        try expect(debug.contains("<redacted>"), "debug did not redact")

        try expect(
            ClientMessage.sessionStop(.user).objectValue?["reason"] == .string("user"),
            "session.stop user"
        )
        let frame = ClientMessage.userFrame(jpeg: Data([1, 2, 3]), width: 1024, height: 640)
            .objectValue ?? [:]
        try expect(frame["type"] == .string("user.frame"), "user.frame type")
        try expect(frame["width"] == .number(1024) && frame["height"] == .number(640), "frame size")
        try expect(frame["jpeg"] == .string(Data([1, 2, 3]).base64EncodedString()), "frame jpeg")

        let transcribe = ClientMessage.speechTranscribe(
            id: "s1",
            pcm16: Data([1, 2, 3]),
            rate: 16000,
            language: "en"
        ).objectValue ?? [:]
        try expect(transcribe["type"] == .string("speech.transcribe"), "transcribe type")
        try expect(
            transcribe["rate"] == .number(16000) && transcribe["language"] == .string("en"),
            "transcribe fields"
        )
        let synthesize = ClientMessage.speechSynthesize(id: "s2", text: "Done.", voice: "alloy")
            .objectValue ?? [:]
        try expect(synthesize["type"] == .string("speech.synthesize"), "synthesize type")
        try expect(synthesize["voice"] == .string("alloy"), "synthesize voice")

        let speech = SpeechConfigMessage(
            transcribe: SpeechProviderMessage(model: "whisper-1", apiKey: "sk-speech"),
            synthesize: SpeechProviderMessage(model: "tts-1", voice: "alloy", apiKey: "sk-speech")
        )
        let config = ClientMessage.config(
            brain: BrainConfigMessage(kind: .openaiCompatible, model: "m", apiKey: "sk-brain"),
            settings: ["speak_answers": .bool(true)],
            speech: speech
        ).objectValue ?? [:]
        let speechObject = config["speech"]?.objectValue ?? [:]
        try expect(
            speechObject["transcribe"]?.objectValue?["kind"] == .string("openai_compatible"),
            "speech kind"
        )
        try expect(
            speechObject["transcribe"]?.objectValue?["model"] == .string("whisper-1"),
            "speech transcribe"
        )
        try expect(
            speechObject["synthesize"]?.objectValue?["voice"] == .string("alloy"),
            "speech synthesize"
        )
        try expect(!String(describing: speech).contains("sk-speech"), "speech debug leaked")
        try expect(String(describing: speech).contains("<redacted>"), "speech debug redacts")
        let plain = ClientMessage.config(brain: nil, settings: [:]).objectValue ?? [:]
        try expect(plain["speech"] == nil, "plain config grew speech")
    }

    // MARK: Model list through the core

    /// Real C ABI round trips for `brain.models` that never open a socket: each
    /// config fails validation before any provider is called.
    private static func checkBrainModelProbe() async throws {
        let log = EventLog()
        let core = CoreClient { event in log.events.append(event) }

        func result(
            id: String,
            brain: BrainConfigMessage
        ) async throws -> (ok: Bool, models: [String], error: ProviderFailure?) {
            try expect(core.brainModels(id: id, brain: brain), "brain.models rejected for \(id)")
            _ = try await waitFor(log) { events in
                events.contains { event in
                    if case .brainModels(let got, _, _, _) = event { return got == id }
                    return false
                }
            }
            for event in log.events {
                if case .brainModels(let got, let ok, let models, let error) = event, got == id {
                    return (ok, models, error)
                }
            }
            throw CheckFailure("no brain.models.result for \(id)")
        }

        let missing = try await result(
            id: "missing-key",
            brain: BrainConfigMessage(kind: .anthropic, model: "")
        )
        try expect(!missing.ok, "missing key succeeded")
        try expect(missing.error == ProviderFailure(code: .missingKey), "missing key: \(String(describing: missing.error))")

        let invalid = try await result(
            id: "invalid-url",
            brain: BrainConfigMessage(
                kind: .openaiCompatible,
                model: "",
                baseURL: "not a url",
                apiKey: "sk-secret"
            )
        )
        try expect(invalid.error == ProviderFailure(code: .invalidUrl), "invalid url: \(String(describing: invalid.error))")
        try expect(!String(describing: invalid).contains("sk-secret"), "invalid url leaked the key")

        let insecure = try await result(
            id: "insecure-url",
            brain: BrainConfigMessage(
                kind: .openaiCompatible,
                model: "",
                baseURL: "http://example.test/v1",
                apiKey: "sk-secret"
            )
        )
        try expect(insecure.error == ProviderFailure(code: .insecureUrl), "insecure url: \(String(describing: insecure.error))")

        let realtime = try await result(
            id: "realtime",
            brain: BrainConfigMessage(
                kind: .openaiRealtime,
                model: "",
                baseURL: "http://example.test/v1",
                apiKey: "sk-secret"
            )
        )
        try expect(realtime.error == ProviderFailure(code: .insecureUrl), "realtime uses the OpenAI list: \(String(describing: realtime.error))")

        for (id, kind) in [("gemini", BrainKind.gemini), ("bedrock", .bedrock), ("vertex", .vertex), ("azure", .azureOpenAI), ("codex", .codex)] {
            let unsupported = try await result(
                id: id,
                brain: BrainConfigMessage(kind: kind, model: "m", apiKey: "sk-secret")
            )
            try expect(
                unsupported.error == ProviderFailure(code: .unsupported),
                "\(id) should be unsupported: \(String(describing: unsupported.error))"
            )
        }

        // The Settings probe maps the same core answer to its user-facing error.
        let probe = CoreBrainModelProbe()
        do {
            _ = try await probe.models(for: BrainConfigMessage(kind: .anthropic, model: ""))
            throw CheckFailure("probe succeeded without a key")
        } catch let error as BrainProbeError {
            try expect(error == .missingKey, "probe error \(error)")
        }
    }

    // MARK: Blocked-app gate

    /// A scripted turn whose `screen.read` names a blocked app: the action
    /// step is denied by the core and never reaches the app's tool registry.
    private static func checkBlockedAppGate() async throws {
        setenv("FLASH_CORE_SCRIPTED", "open_notes_and_write_hello", 1)
        defer { unsetenv("FLASH_CORE_SCRIPTED") }

        let trace = Trace()
        let registry = ToolRegistry()
        registry.register(FakeTool(name: "app.open", result: ToolResult(ok: true), trace: trace))
        registry.register(
            FakeTool(
                name: "screen.read",
                result: ToolResult(
                    ok: true,
                    output: .string("app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,800,600\n#4 text area \"Body\" @200,160,500,400")
                ),
                trace: trace
            )
        )
        let setValue = FakeTool(name: "ui.set_value", result: ToolResult(ok: true), trace: trace)
        registry.register(setValue)

        let recorder = CoreRecorder(trace: trace, registry: registry)
        let core = recorder.makeClient()
        try expect(core.hello(tools: registry.names), "hello rejected")
        try expect(
            core.config(
                brain: BrainConfigMessage(kind: .openaiCompatible, model: "scripted"),
                settings: ["blocked_apps": .array([.string("com.apple.notes")])]
            ),
            "config rejected"
        )
        try expect(core.sessionStart(), "session.start rejected")
        try await waitUntil("listening") { recorder.events.contains(.state(.listening)) }
        try expect(core.userFinal("open Notes and write hello"), "user.final rejected")
        try await waitUntil("the turn to end") {
            recorder.events.filter { $0 == .state(.listening) }.count >= 2
        }

        try expect(setValue.argsSeen == nil, "blocked app ran ui.set_value")
        try expect(
            !recorder.events.contains { event in
                if case .toolCall(_, let name, _) = event { return name == "ui.set_value" }
                return false
            },
            "ui.set_value was dispatched: \(recorder.events)"
        )
        try expect(
            recorder.events.contains { event in
                if case .step(let id, _, let status) = event, id == "i3" {
                    return status == .failed
                }
                return false
            },
            "blocked step was not marked failed: \(recorder.events)"
        )
        try expect(
            recorder.events.contains { event in
                if case .say(let text, _) = event { return text.contains("never-touch") }
                return false
            },
            "no blocked explanation: \(recorder.events)"
        )
        try expect(
            !recorder.events.contains { if case .confirm = $0 { true } else { false } },
            "blocked app asked instead of denying"
        )
    }

    // MARK: Live C ABI

    private static func checkHelloAndSession() async throws {
        let log = EventLog()
        let core = CoreClient { event in
            log.events.append(event)
        }
        try expect(CoreClient.version == coreVersionFromC(), "core version mismatch")
        try expect(CoreClient.version == "0.0.0" || !CoreClient.version.isEmpty, "empty version")

        try expect(core.hello(tools: ProtocolTool.all), "hello was rejected")
        let helloEvents = try await waitFor(log) { events in
            events.contains { event in
                if case .hello = event { return true }
                return false
            }
        }
        guard case .hello(let protocolVersion, let version) = helloEvents[0] else {
            throw CheckFailure("expected hello first, got \(helloEvents[0])")
        }
        try expect(protocolVersion == CoreProtocol.version, "protocol \(protocolVersion)")
        try expect(version == CoreClient.version, "core version \(version)")
        try expect(!version.isEmpty, "core version is empty")

        try expect(core.sessionStart(), "session.start rejected")
        _ = try await waitFor(log) { events in
            events.contains(.state(.listening))
        }

        try expect(core.userFinal("open Notes"), "user.final rejected")
        let toolEvents = try await waitFor(log) { events in
            events.contains { event in
                if case .toolCall = event { return true }
                return false
            }
        }
        let call = try toolCall(in: toolEvents)
        try expect(call.name == "app.open", "unexpected tool \(call.name)")
        try expect(call.args["name"] == .string("Notes"), "unexpected args \(call.args)")

        try expect(core.toolResult(id: call.id, ok: true), "tool.result rejected")
        _ = try await waitFor(log) { events in
            events.contains { event in
                if case .step(let id, _, let status) = event, id == call.id {
                    return status == .done
                }
                return false
            } && events.contains(.state(.listening))
        }

        try expect(core.sessionStop(.menu), "session.stop rejected")
        let stopped = try await waitFor(log) { events in
            events.contains(.state(.idle))
        }
        try expect(stopped.contains(.state(.idle)), "no idle state after stop")
    }

    private static func checkNotInSession() async throws {
        let log = EventLog()
        let core = CoreClient { event in
            log.events.append(event)
        }
        try expect(core.userFinal("open Notes"), "user.final rejected")
        let events = try await waitFor(log) { events in
            events.contains { event in
                if case .error = event { return true }
                return false
            }
        }
        let hasNotInSession = events.contains { event in
            if case .error(.notInSession, _) = event { return true }
            return false
        }
        try expect(hasNotInSession, "expected not_in_session, got \(events)")
    }

    private static func coreVersionFromC() -> String {
        CoreClient.version
    }

    private static func toolCall(
        in events: [CoreEvent]
    ) throws -> (id: String, name: String, args: JSONObject) {
        for event in events {
            if case .toolCall(let id, let name, let args) = event {
                return (id, name, args)
            }
        }
        throw CheckFailure("no tool call in \(events)")
    }

    // MARK: Scripted end-to-end run

    /// Drives the real `CoreClient` against the core's deterministic scripted
    /// engine (selected by `FLASH_CORE_SCRIPTED=open_notes_and_write_hello`):
    /// open Notes, read the screen, write "hello" into `#4`, then answer.
    /// Fake tool handlers stand in for the app's real tools, so no live input
    /// or Accessibility call ever runs.
    private static func checkScriptedRun() async throws {
        setenv("FLASH_CORE_SCRIPTED", "open_notes_and_write_hello", 1)
        defer { unsetenv("FLASH_CORE_SCRIPTED") }

        let trace = Trace()
        let registry = ToolRegistry()
        let appOpen = FakeTool(name: "app.open", result: ToolResult(ok: true), trace: trace)
        let screenRead = FakeTool(
            name: "screen.read",
            result: ToolResult(
                ok: true,
                output: .string("app \"Notes\" com.apple.Notes\n#1 window \"Notes\"\n#4 text area \"Body\"")
            ),
            trace: trace
        )
        let setValue = FakeTool(name: "ui.set_value", result: ToolResult(ok: true), trace: trace)
        registry.register(appOpen)
        registry.register(screenRead)
        registry.register(setValue)

        let recorder = CoreRecorder(trace: trace, registry: registry)
        let core = recorder.makeClient()
        try expect(core.hello(tools: registry.names), "hello rejected")
        try await waitUntil("the hello reply") {
            recorder.events.contains { event in
                if case .hello = event { return true }
                return false
            }
        }
        try expect(
            core.config(
                brain: BrainConfigMessage(kind: .openaiCompatible, model: "scripted"),
                settings: [:]
            ),
            "config rejected"
        )
        try expect(core.sessionStart(), "session.start rejected")
        try await waitUntil("listening") {
            recorder.events.contains(.state(.listening))
        }
        try expect(core.userFinal("open Notes and write hello"), "user.final rejected")
        try await waitUntil("the turn to end") {
            recorder.events.filter { $0 == .state(.listening) }.count >= 2
                && recorder.events.contains(.say(text: "Done.", done: false))
        }

        let summaries = recorder.events.compactMap(coreSummary)
        let expected = [
            "state:listening",
            "state:thinking",
            "state:acting",
            "step:i1:running",
            "tool.call:i1:app.open",
            "step:i1:done",
            "step:i2:running",
            "tool.call:i2:screen.read",
            "step:i2:done",
            "step:i3:running",
            "tool.call:i3:ui.set_value",
            "step:i3:done",
            "state:speaking",
            "say:Done.:false",
            "say::true",
            "state:listening",
        ]
        try expect(summaries == expected, "core events were \(summaries)")

        // The app's half of the order: state → step → tool.call → result → say.
        let acting = try trace.index(of: "state:acting")
        let firstStep = try trace.index(of: "step:i1:running")
        let firstCall = try trace.index(of: "tool.call:i1:app.open")
        let firstHandler = try trace.index(of: "tool.call:app.open")
        let firstResult = try trace.index(of: "result:app.open:ok")
        let firstDone = try trace.index(of: "step:i1:done")
        let firstSay = try trace.index(of: "say:Done.:false")
        try expect(
            acting < firstStep && firstStep < firstCall && firstCall < firstHandler
                && firstHandler < firstResult && firstResult < firstDone && firstDone < firstSay,
            "order was \(trace.entries)"
        )
        for (id, name) in [("i1", "app.open"), ("i2", "screen.read"), ("i3", "ui.set_value")] {
            let running = try trace.index(of: "step:\(id):running")
            let call = try trace.index(of: "tool.call:\(id):\(name)")
            let handler = try trace.index(of: "tool.call:\(name)")
            let result = try trace.index(of: "result:\(name):ok")
            let done = try trace.index(of: "step:\(id):done")
            try expect(
                running < call && call < handler && handler < result && result < done,
                "order for \(name): \(trace.entries)"
            )
        }

        // The fake handlers got the scripted arguments.
        try expect(appOpen.argsSeen == ["name": .string("Notes")], "app.open args \(appOpen.argsSeen ?? [:])")
        try expect(screenRead.argsSeen == [:], "screen.read args \(screenRead.argsSeen ?? [:])")
        try expect(
            setValue.argsSeen == ["target": .string("#4"), "text": .string("hello")],
            "ui.set_value args \(setValue.argsSeen ?? [:])"
        )
        try expect(!recorder.events.contains { if case .error = $0 { true } else { false } }, "unexpected error")
        try expect(!recorder.events.contains { if case .confirm = $0 { true } else { false } }, "unexpected confirm")
    }

    /// A failing tool marks its step failed, nothing asks for confirmation, and
    /// the rest of the turn still runs to the answer and back to listening.
    private static func checkScriptedToolFailure() async throws {
        setenv("FLASH_CORE_SCRIPTED", "open_notes_and_write_hello", 1)
        defer { unsetenv("FLASH_CORE_SCRIPTED") }

        let trace = Trace()
        let registry = ToolRegistry()
        registry.register(FakeTool(name: "app.open", result: ToolResult(ok: true), trace: trace))
        registry.register(
            FakeTool(
                name: "screen.read",
                result: ToolResult(
                    ok: true,
                    output: .string("app \"Notes\" com.apple.Notes\n#1 window \"Notes\"\n#4 text area \"Body\"")
                ),
                trace: trace
            )
        )
        registry.register(
            FakeTool(
                name: "ui.set_value",
                result: ToolResult(
                    ok: false,
                    output: .object(["permission": .string("accessibility")]),
                    error: "permission_missing"
                ),
                trace: trace
            )
        )

        let recorder = CoreRecorder(trace: trace, registry: registry)
        let core = recorder.makeClient()
        try expect(core.hello(tools: registry.names), "hello rejected")
        try await waitUntil("the hello reply") {
            recorder.events.contains { event in
                if case .hello = event { return true }
                return false
            }
        }
        try expect(
            core.config(
                brain: BrainConfigMessage(kind: .openaiCompatible, model: "scripted"),
                settings: [:]
            ),
            "config rejected"
        )
        try expect(core.sessionStart(), "session.start rejected")
        try await waitUntil("listening") {
            recorder.events.contains(.state(.listening))
        }
        try expect(core.userFinal("open Notes and write hello"), "user.final rejected")
        try await waitUntil("the turn to end") {
            recorder.events.filter { $0 == .state(.listening) }.count >= 2
                && recorder.events.contains(.say(text: "Done.", done: false))
        }

        let summaries = recorder.events.compactMap(coreSummary)
        try expect(summaries.contains("step:i3:failed"), "no failed step: \(summaries)")
        try expect(!summaries.contains("step:i3:done"), "failed step also marked done: \(summaries)")
        try expect(summaries.last == "state:listening", "did not return to listening: \(summaries)")
        try expect(trace.contains("result:ui.set_value:permission_missing"), "missing tool result")
        let failed = try trace.index(of: "step:i3:failed")
        let say = try trace.index(of: "say:Done.:false")
        try expect(failed < say, "failure should come before the answer: \(trace.entries)")
        try expect(!recorder.events.contains { if case .confirm = $0 { true } else { false } }, "unexpected confirm")
    }

    // MARK: Screenshots across sessions

    /// The coordinator cleans up screenshots when a session ends. The store
    /// must still work in the next session: the directory comes back and the
    /// store stays tracked so the following session cleans it up too.
    private static func checkScreenshotAcrossSessions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-integration-shots-\(UUID().uuidString)", isDirectory: true)
        let directory = root.appendingPathComponent("shots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ScreenshotStore(directory: directory)
        let registry = ToolRegistry()
        FlashTools.registerAll(
            in: registry,
            permissions: AlwaysAllowed(),
            screenshotStore: store,
            capturer: FixtureCapturer(),
            input: FixtureInput()
        )

        let first = await registry.run(name: "screen.shot", args: [:])
        try expect(first.ok, "first screen.shot failed: \(String(describing: first.error))")
        guard let firstPath = first.output?.objectValue?["path"]?.stringValue else {
            throw CheckFailure("first screen.shot returned no path")
        }
        FlashTools.cleanUpTemporaryFiles()
        try expect(!FileManager.default.fileExists(atPath: firstPath), "cleanup kept the first shot")

        let second = await registry.run(name: "screen.shot", args: [:])
        try expect(second.ok, "second screen.shot failed: \(String(describing: second.error))")
        guard let secondPath = second.output?.objectValue?["path"]?.stringValue else {
            throw CheckFailure("second screen.shot returned no path")
        }
        try expect(FileManager.default.fileExists(atPath: secondPath), "second shot missing")
        let attributes = try FileManager.default.attributesOfItem(atPath: secondPath)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        try expect(mode == 0o600, "second shot mode \(mode.map(String.init) ?? "nil")")
        FlashTools.cleanUpTemporaryFiles()
        try expect(!FileManager.default.fileExists(atPath: secondPath), "cleanup kept the second shot")
    }

    // MARK: Element pointing

    /// `screen.read` keeps each reference's centre from the Accessibility
    /// frames, and `cursor.point` resolves `"#2"` through the same store into
    /// the real overlay presenter's cursor. This is the app-side half of
    /// "point at a button", with a fixture tree and no live AX call.
    private static func checkElementPoint() async throws {
        let tree = AXNode(
            id: 0,
            role: "AXWindow",
            title: "Notes",
            frame: AXRect(x: 0, y: 0, width: 800, height: 600),
            children: [
                AXNode(
                    id: 1,
                    role: "AXButton",
                    title: "New Note",
                    frame: AXRect(x: 40, y: 100, width: 80, height: 30)
                ),
            ]
        )
        let store = ElementStore()
        let permissions = AlwaysAllowed()
        let screenRead = ScreenReadTool(
            permissions: permissions,
            store: store,
            reader: FixtureReader(treeRead: AXTreeRead(tree: tree, elements: [:])),
            appPID: { _ in 1 }
        )
        let read = await screenRead.run(args: [:])
        try expect(read.ok, "screen.read failed: \(String(describing: read.error))")
        try expect(
            read.output?.stringValue
                == "#1 window \"Notes\" @0,0,800,600\n#2 button \"New Note\" @40,100,80,30",
            "screen text was \(String(describing: read.output))"
        )
        guard let center = store.center(for: "#2") else {
            throw CheckFailure("no centre for #2")
        }
        try expect(center == CGPoint(x: 80, y: 115), "centre was \(center)")

        let model = OverlayModel()
        let screen = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2
        )
        let presenter = OverlayPresenter(
            model: model,
            screensProvider: { [screen] },
            primaryHeightProvider: { 900 },
            reduceMotion: { false },
            pointerProvider: { nil },
            windowFactory: nil,
            resolveElement: { reference in store.center(for: reference) }
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-integration-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = ToolRegistry()
        FlashTools.registerAll(
            in: registry,
            overlay: presenter,
            permissions: permissions,
            screenshotStore: ScreenshotStore(directory: directory),
            elementStore: store
        )
        let pointed = await registry.run(
            name: "cursor.point",
            args: ["target": .string("#2"), "label": .string("New Note")]
        )
        try expect(pointed.ok, "cursor.point failed: \(String(describing: pointed.error))")
        try expect(model.contents.cursor.isVisible, "cursor not visible")
        try expect(
            model.contents.cursor.position == center,
            "cursor at \(String(describing: model.contents.cursor.position))"
        )
        try expect(model.contents.cursor.label == "New Note", "label \(String(describing: model.contents.cursor.label))")
    }

    // MARK: Settings keys

    private static func checkSettingsKeys() throws {
        let suite = "flash-app-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not open test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        try expect(SettingsKeys.startKey.read(from: defaults) == .controlOption, "start key default")
        try expect(SettingsKeys.launchAtLogin.read(from: defaults) == false, "launch at login default")
        try expect(SettingsKeys.sessionTimeout.read(from: defaults) == 300, "timeout default")
        try expect(SettingsKeys.defaultBrainKind.read(from: defaults) == .openaiCompatible, "brain default")
        try expect(SettingsKeys.fastModel.read(from: defaults).isEmpty, "fast model default")
        try expect(SettingsKeys.speechToText.read(from: defaults) == .onDevice, "speech default")
        try expect(SettingsKeys.speakAnswers.read(from: defaults) == true, "speak default")
        try expect(SettingsKeys.interrupting.read(from: defaults) == true, "interrupt default")
        try expect(SettingsKeys.answerWith.read(from: defaults) == .both, "answer default")
        try expect(SettingsKeys.cursorSize.read(from: defaults) == .medium, "cursor default")
        try expect(SettingsKeys.textSize.read(from: defaults) == .medium, "text default")
        try expect(SettingsKeys.notchAnimation.read(from: defaults) == true, "animation default")
        try expect(SettingsKeys.controlMode.read(from: defaults) == .background, "control default")
        try expect(SettingsKeys.blockedApps.read(from: defaults).isEmpty, "blocked apps default")
        try expect(SettingsKeys.historyEnabled.read(from: defaults) == true, "history default")
        try expect(SettingsKeys.onboardingCompleted.read(from: defaults) == false, "onboarding default")

        SettingsKeys.sessionTimeout.write(600, to: defaults)
        SettingsKeys.answerWith.write(.voice, to: defaults)
        SettingsKeys.controlMode.write(.takeover, to: defaults)
        SettingsKeys.blockedApps.write(["Mail", "com.apple.messages"], to: defaults)
        SettingsKeys.defaultBrainKind.write(.anthropic, to: defaults)
        SettingsKeys.onboardingCompleted.write(true, to: defaults)

        try expect(SettingsKeys.sessionTimeout.read(from: defaults) == 600, "timeout write")
        try expect(SettingsKeys.answerWith.read(from: defaults) == .voice, "answer write")
        try expect(SettingsKeys.controlMode.read(from: defaults) == .takeover, "control write")
        try expect(
            SettingsKeys.blockedApps.read(from: defaults) == ["Mail", "com.apple.messages"],
            "blocked apps write"
        )
        try expect(SettingsKeys.defaultBrainKind.read(from: defaults) == .anthropic, "brain write")
        try expect(SettingsKeys.onboardingCompleted.read(from: defaults) == true, "onboarding write")

        // A stale raw value falls back to the default instead of crashing.
        defaults.set("nonsense", forKey: SettingsKeys.answerWith.name)
        try expect(SettingsKeys.answerWith.read(from: defaults) == .both, "bad raw value fallback")

        SettingsKeys.sessionTimeout.reset(in: defaults)
        try expect(SettingsKeys.sessionTimeout.read(from: defaults) == 300, "timeout reset")
    }

    private static func checkProtocolTools() throws {
        let names = ProtocolTool.all
        try expect(names.count == 22, "expected 22 tools, got \(names.count)")
        try expect(Set(names).count == names.count, "duplicate tool names")
        for required in ["screen.read", "screen.shot", "ui.set_value", "app.open", "draw.mark", "wait"] {
            try expect(names.contains(required), "missing \(required)")
        }
    }
}

// MARK: Scripted-run helpers

/// A main-actor recording of the real `CoreClient`'s events. Each `tool.call`
/// runs through the injected `ToolRegistry`, so fake handlers stand in for
/// the app's tools, then its result is sent back to the core.
@MainActor
private final class CoreRecorder {
    let trace: Trace
    private(set) var events: [CoreEvent] = []
    private let registry: ToolRegistry
    private var core: CoreClient?

    init(trace: Trace, registry: ToolRegistry) {
        self.trace = trace
        self.registry = registry
    }

    func makeClient() -> CoreClient {
        let client = CoreClient { [weak self] event in
            self?.receive(event)
        }
        core = client
        return client
    }

    private func receive(_ event: CoreEvent) {
        events.append(event)
        trace.record(coreSummary(event) ?? "hello")
        guard case .toolCall(let id, let name, let args) = event else { return }
        Task { [weak self] in
            guard let self else { return }
            let result = await self.registry.run(name: name, args: args)
            let outcome = result.ok ? "ok" : (result.error ?? "failed")
            self.trace.record("result:\(name):\(outcome)")
            self.core?.toolResult(
                id: id,
                ok: result.ok,
                output: result.output,
                error: result.error
            )
        }
    }
}

/// Stands in for one of the app's tools. Records the call and its result so
/// the checks can prove the order, and never touches live input.
/// Wraps the real `ScreenReadTool` for the runbook until the app's own half of
/// #33 adds the app header. A header already present is left alone.
@MainActor
private final class HeaderScreenRead: ToolHandling {
    let name = "screen.read"
    private let inner: ScreenReadTool
    private let header = "app \"Notes\" com.apple.Notes"

    init(inner: ScreenReadTool) {
        self.inner = inner
    }

    func run(args: JSONObject) async -> ToolResult {
        let result = await inner.run(args: args)
        guard result.ok, let text = result.output?.stringValue, !text.hasPrefix("app \"") else {
            return result
        }
        return ToolResult(ok: true, output: .string("\(header)\n\(text)"))
    }
}

@MainActor
private final class FakeTool: ToolHandling {
    let name: String
    let result: ToolResult
    private let trace: Trace
    private(set) var argsSeen: JSONObject?

    init(name: String, result: ToolResult, trace: Trace) {
        self.name = name
        self.result = result
        self.trace = trace
    }

    func run(args: JSONObject) async -> ToolResult {
        argsSeen = args
        trace.record("tool.call:\(name)")
        let outcome = result.ok ? "ok" : (result.error ?? "failed")
        trace.record("result:\(name):\(outcome)")
        return result
    }
}

private struct FixtureReader: AXTreeReading {
    let treeRead: AXTreeRead

    func read(pid: Int32, maxDepth: Int, maxNodes: Int) async -> AXTreeRead? {
        treeRead
    }
}

@MainActor
private final class AlwaysAllowed: ToolPermissions {
    var hasAccessibility: Bool { true }
    var hasScreenRecording: Bool { true }
}

private struct FixtureCapturer: ScreenCapturing {
    func capture(displayID: CGDirectDisplayID, region: CGRect?) async throws -> CapturedScreen {
        CapturedScreen(pngData: Data([0x89, 0x50, 0x4E, 0x47]), width: 10, height: 10, scale: 1)
    }
}

/// Records synthetic input instead of posting it, and decodes what was typed.
@MainActor
private final class RecordingPoster: InputPosting {
    var pointerLocation: CGPoint { CGPoint(x: 5, y: 5) }
    private(set) var warps: [CGPoint] = []
    private(set) var events: [CGEvent] = []

    func warpPointer(to point: CGPoint) {
        warps.append(point)
    }

    func post(_ event: CGEvent) {
        events.append(event)
    }

    var clicks: Int {
        events.filter { $0.type == .leftMouseDown || $0.type == .rightMouseDown }.count
    }

    var typedText: String {
        events.filter { $0.type == .keyDown }.map { event in
            var length = 0
            var units = [UniChar](repeating: 0, count: 32)
            event.keyboardGetUnicodeString(maxStringLength: 32, actualStringLength: &length, unicodeString: &units)
            return String(utf16CodeUnits: units, count: length)
        }.joined()
    }
}

/// A core event without its ids, so a check can compare whole turns.
private func stepSummary(_ event: CoreEvent) -> String? {
    switch event {
    case .step(_, _, let status):
        return "step:\(status.rawValue)"
    case .toolCall(_, let name, _):
        return "tool.call:\(name)"
    default:
        return coreSummary(event)
    }
}

/// Swallows any synthetic input instead of posting it; `screen.shot` never sends any.
@MainActor
private final class FixtureInput: InputPosting {
    var pointerLocation: CGPoint { .zero }
    func warpPointer(to point: CGPoint) {}
    func post(_ event: CGEvent) {}
}

@MainActor
private final class Trace {
    private(set) var entries: [String] = []

    func record(_ entry: String) {
        entries.append(entry)
    }

    func contains(_ entry: String) -> Bool {
        entries.contains(entry)
    }

    func index(of entry: String) throws -> Int {
        guard let index = entries.firstIndex(of: entry) else {
            throw CheckFailure("missing \(entry) in trace \(entries)")
        }
        return index
    }
}

private func coreSummary(_ event: CoreEvent) -> String? {
    switch event {
    case .hello:
        return nil
    case .state(let state):
        return "state:\(state.rawValue)"
    case .step(let id, _, let status):
        return "step:\(id):\(status.rawValue)"
    case .toolCall(let id, let name, _):
        return "tool.call:\(id):\(name)"
    case .say(let text, let done):
        return "say:\(text):\(done)"
    case .audio:
        return "audio"
    case .brainModels(let id, let ok, let models, _):
        return "brain.models:\(id):\(ok):\(models.count)"
    case .speechTranscript(let id, let ok, _, _):
        return "speech.transcript:\(id):\(ok)"
    case .speechAudio(let id, let ok, _, _, _):
        return "speech.audio:\(id):\(ok)"
    case .confirm(let id, _, _):
        return "confirm:\(id)"
    case .error(let code, _):
        return "error:\(code.rawValue)"
    case .unknown(let type):
        return "unknown:\(type)"
    }
}

@MainActor
private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(8),
    _ predicate: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CheckFailure("timed out waiting for \(description)")
}

@MainActor
private final class EventLog {
    var events: [CoreEvent] = []
}

@MainActor
private func waitFor(
    _ log: EventLog,
    timeout: Duration = .seconds(5),
    _ predicate: @MainActor ([CoreEvent]) -> Bool
) async throws -> [CoreEvent] {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate(log.events) {
            return log.events
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CheckFailure("timed out; events so far: \(log.events)")
}

private func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}
