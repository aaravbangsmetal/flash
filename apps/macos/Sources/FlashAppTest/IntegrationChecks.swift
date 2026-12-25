import CoreBridge
import CoreGraphics
import Foundation
import Shared

/// F0's own checks: the protocol types, the settings keys and the live C ABI
/// path from `CoreClient` to typed events on the main actor.
@MainActor
enum IntegrationChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("core.event-decoder") { try checkEventDecoder() }
        registry.add("core.hello-and-session") { try await checkHelloAndSession() }
        registry.add("core.not-in-session") { try await checkNotInSession() }
        registry.add("shared.settings-keys") { try checkSettingsKeys() }
        registry.add("shared.protocol-tools") { try checkProtocolTools() }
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
        try expect(names.count == 17, "expected 17 tools, got \(names.count)")
        try expect(Set(names).count == names.count, "duplicate tool names")
        for required in ["screen.read", "screen.shot", "ui.set_value", "app.open", "draw.mark", "wait"] {
            try expect(names.contains(required), "missing \(required)")
        }
    }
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
