import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Shared
import Tools

/// P1.4 tool checks: pure compactor on a recorded tree fixture, compactor
/// speed, permission gates, argument parsing, event construction and pointer
/// restoration. Nothing here posts an event, opens the mic or launches an app.
@MainActor
enum ToolsChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("tools.register-coverage") { try await checkRegistration() }
        registry.add("tools.compactor-fixture") { try checkCompactorFixture() }
        registry.add("tools.compactor-speed") { try checkCompactorSpeed() }
        registry.add("tools.permissions") { try await checkPermissions() }
        registry.add("tools.screen-read") { try await checkScreenRead() }
        registry.add("tools.screen-shot") { try await checkScreenShot() }
        registry.add("tools.key-combo") { try checkKeyCombo() }
        registry.add("tools.event-construction") { try checkEventConstruction() }
        registry.add("tools.input-driver") { try checkInputDriver() }
        registry.add("tools.click-tool") { try await checkClickTool() }
        registry.add("tools.type-keys-scroll") { try await checkTypeKeysScroll() }
        registry.add("tools.accessibility-args") { try await checkAccessibilityArgs() }
        registry.add("tools.wait") { try await checkWait() }
        registry.add("tools.draw-tools") { try await checkDrawTools() }
        registry.add("tools.app-and-url") { try await checkAppAndURL() }
        registry.add("tools.app-open-waits-for-front") { try await checkAppOpenWaitsForFront() }
        registry.add("tools.screen-read-waits-for-window") { try await checkScreenReadWaitsForWindow() }
        registry.add("tools.set-value-falls-back-to-typing") { try await checkSetValueFallback() }
    }

    // MARK: Audit fixes

    /// `app.open` returns only once the opened app is in front, so the next
    /// `screen.read` describes it rather than the app the user was in.
    private static func checkAppOpenWaitsForFront() async throws {
        let notes = URL(fileURLWithPath: "/Applications/Fixture.app")
        let front = FrontmostScript(pids: [11, 11, 11, 42])
        let sleeps = SleeperLog()
        let sleeper = ToolSleeper { duration in await sleeps.record(duration) }
        let tool = AppOpenTool(
            resolve: { name, _ in name == "Fixture" ? notes : nil },
            launch: { url in url == notes ? 42 : 0 },
            frontmostPID: { front.next() },
            sleeper: sleeper
        )
        let opened = await tool.run(args: ["name": .string("Fixture")])
        try expectTrue(opened.ok && opened.output == nil, "app.open -> \(opened)")
        let waited = await sleeps.durations.count
        try expectTrue(waited == 3, "expected 3 polls before the app came forward, got \(waited)")

        let stuck = AppOpenTool(
            resolve: { _, _ in notes },
            launch: { _ in 42 },
            frontmostPID: { 11 },
            sleeper: ToolSleeper { _ in }
        )
        let behind = await stuck.run(args: ["bundle_id": .string("com.example.fixture")])
        try expectTrue(behind.ok, "an opened app is still a success")
        try expectTrue(
            behind.output?.stringValue?.contains("still in front") == true,
            "the model should hear the app is behind: \(behind)"
        )

        struct LaunchFailed: Error {}
        let failing = AppOpenTool(
            resolve: { _, _ in notes },
            launch: { _ in throw LaunchFailed() },
            frontmostPID: { nil },
            sleeper: ToolSleeper { _ in }
        )
        let failed = await failing.run(args: ["name": .string("Fixture")])
        try expectTrue(!failed.ok && failed.error == "bad_message", "launch failure -> \(failed)")
        let missing = await failing.run(args: ["name": .string("Nope")])
        try expectTrue(!missing.ok && missing.error == "bad_message", "missing app -> \(missing)")
    }

    /// A just-opened app may have no window for a moment; `screen.read`
    /// waits for it, and a read that finds nothing clears old references.
    private static func checkScreenReadWaitsForWindow() async throws {
        let permissions = FakePermissions()
        let store = ElementStore()
        let box = AXElementBox(AXUIElementCreateApplication(getpid()))
        store.replace(["#9": box])
        let tree = AXNode(id: 0, role: "AXWindow", title: "Fixture")
        let reader = ScriptedReader(results: [nil, nil, AXTreeRead(tree: tree, elements: [0: box])])
        let tool = ScreenReadTool(
            permissions: permissions,
            store: store,
            reader: reader,
            appPID: { _ in 42 },
            sleeper: ToolSleeper { _ in }
        )
        let read = await tool.run(args: [:])
        try expectTrue(read.ok, "screen.read after a late window -> \(read)")
        try expectTrue(read.output?.stringValue == "#1 window \"Fixture\"", "text \(String(describing: read.output))")
        try expectTrue(await reader.calls == 3, "expected 3 reads")
        try expectTrue(store.box(for: "#9") == nil && store.box(for: "#1") != nil, "store not replaced")

        let never = ScriptedReader(results: [])
        let empty = ScreenReadTool(
            permissions: permissions,
            store: store,
            reader: never,
            appPID: { _ in 42 },
            sleeper: ToolSleeper { _ in }
        )
        let none = await empty.run(args: [:])
        try expectTrue(!none.ok && none.error == "bad_message", "no window -> \(none)")
        try expectTrue(await never.calls == ToolLimits.maxWindowPolls + 1, "poll count")
        try expectTrue(store.count == 0, "a failed read kept stale references")
    }

    /// When an editor refuses an Accessibility value, `ui.set_value` focuses
    /// it, selects all and types; when Accessibility works it never types.
    private static func checkSetValueFallback() async throws {
        let permissions = FakePermissions()
        let store = ElementStore()
        store.replace(["#4": AXElementBox(AXUIElementCreateApplication(getpid()))])
        let args: JSONObject = ["target": .string("#4"), "text": .string("hello")]

        func tool(
            set: AXError,
            focus: AXError = .success,
            secure: Bool = false,
            input: RecordingInput
        ) -> SetValueTool {
            SetValueTool(
                permissions: permissions,
                store: store,
                driver: InputDriver(poster: input),
                secureInput: { secure },
                setValue: { _, _ in set },
                focus: { _ in focus }
            )
        }

        let direct = RecordingInput()
        let setResult = await tool(set: .success, input: direct).run(args: args)
        try expectTrue(setResult.ok && direct.posted.isEmpty, "AX success must not type")

        let typed = RecordingInput()
        let fallback = await tool(set: .attributeUnsupported, input: typed).run(args: args)
        try expectTrue(fallback.ok, "fallback -> \(fallback)")
        try expectTrue(typed.posted.count == 4, "expected cmd+a down/up then one text chunk, got \(typed.posted.count)")
        let selectAll = typed.posted[0]
        try expectTrue(
            selectAll.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_A)
                && selectAll.flags.contains(.maskCommand),
            "first event is not cmd+a"
        )
        var length = 0
        var units = [UniChar](repeating: 0, count: 8)
        typed.posted[2].keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &units)
        try expectTrue(String(utf16CodeUnits: units, count: length) == "hello", "typed text")
        try expectTrue(typed.warps.isEmpty, "typing must not move the pointer")

        let unfocused = RecordingInput()
        let noFocus = await tool(set: .cannotComplete, focus: .cannotComplete, input: unfocused).run(args: args)
        try expectTrue(!noFocus.ok && unfocused.posted.isEmpty, "no focus, no typing")

        let secure = RecordingInput()
        let blocked = await tool(set: .attributeUnsupported, secure: true, input: secure).run(args: args)
        try expectTrue(blocked.error == "blocked_by_os" && secure.posted.isEmpty, "secure input -> \(blocked)")

        let disabled = RecordingInput()
        let missing = await tool(set: .apiDisabled, input: disabled).run(args: args)
        try expectTrue(missing.error == "permission_missing" && disabled.posted.isEmpty, "api disabled")
    }

    // MARK: Fixtures

    private static let recordedTree = """
    {
      "id": 1,
      "role": "AXWindow",
      "title": "Notes",
      "children": [
        {
          "id": 2,
          "role": "AXGroup",
          "title": "Toolbar",
          "children": [
            {"id": 3, "role": "AXButton", "title": "New Note"},
            {"id": 4, "role": "AXButton", "title": "Delete", "enabled": false},
            {"id": 5, "role": "AXSplitter"}
          ]
        },
        {
          "id": 6,
          "role": "AXGroup",
          "children": [
            {"id": 7, "role": "AXStaticText", "value": "  All Notes \\n"},
            {"id": 8, "role": "AXImage"}
          ]
        },
        {
          "id": 9,
          "role": "AXGroup",
          "hidden": true,
          "title": "Hidden Panel",
          "children": [
            {"id": 10, "role": "AXButton", "title": "Secret"}
          ]
        },
        {
          "id": 11,
          "role": "AXImage",
          "title": "Zero",
          "frame": {"x": 0, "y": 0, "width": 0, "height": 20}
        },
        {
          "id": 12,
          "role": "AXTextField",
          "subrole": "AXSecureTextField",
          "title": "Password",
          "value": "hunter2"
        },
        {
          "id": 13,
          "role": "AXTextField",
          "title": "Search",
          "value": "hello \\"world\\"",
          "focused": true
        },
        {
          "id": 14,
          "role": "AXTextArea",
          "title": "Body",
          "value": "line one\\nline two"
        },
        {
          "id": 15,
          "role": "AXCheckBox",
          "title": "Remember me",
          "value": "1",
          "enabled": false
        }
      ]
    }
    """

    private static func decodeFixture() throws -> AXNode {
        try JSONDecoder().decode(AXNode.self, from: Data(recordedTree.utf8))
    }

    // MARK: Checks

    private static func checkRegistration() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = ToolRegistry()
        let input = RecordingInput()
        FlashTools.registerAll(
            in: registry,
            overlay: FakeOverlay(),
            permissions: FakePermissions(),
            screenshotStore: ScreenshotStore(directory: directory),
            input: input
        )
        let expected = ProtocolTool.all.filter { $0 != "ui.drag" }
        try expectTrue(registry.names == expected, "names \(registry.names), expected \(expected)")
        try expectTrue(registry.names.count == 16, "expected 16 tools, got \(registry.names.count)")
        let drag = await registry.run(name: "ui.drag", args: [:])
        try expectTrue(!drag.ok && drag.error == "unknown_tool", "ui.drag should be unknown_tool")
        try expectTrue(input.posted.isEmpty && input.warps.isEmpty, "registration posted input")
    }

    private static func checkCompactorFixture() throws {
        let root = try decodeFixture()
        let compacted = AXCompactor.compact(root)
        let expected = """
        #1 window "Notes"
        #2 group "Toolbar"
        #3 button "New Note"
        #4 button "Delete" [disabled]
        #5 static text value="All Notes"
        #6 text field "Password" value=<secure>
        #7 text field "Search" value="hello \\"world\\"" [focused]
        #8 text area "Body" value="line one line two"
        #9 check box "Remember me" value="1" [disabled]
        """
        try expectTrue(compacted.text == expected, "compacted text was:\n\(compacted.text)")
        try expectTrue(!compacted.truncated, "fixture should not be truncated")
        let expectedReferences: [Int: Int] = [
            1: 1, 2: 2, 3: 3, 4: 4, 5: 7, 6: 12, 7: 13, 8: 14, 9: 15,
        ]
        try expectTrue(compacted.references == expectedReferences, "refs \(compacted.references)")
        try expectTrue(!compacted.text.contains("hunter2"), "secure value leaked")
        try expectTrue(!compacted.text.contains("Secret"), "hidden subtree leaked")
        try expectTrue(!compacted.text.contains("Zero"), "zero-size node emitted")

        // The statistics group has no name and is not interactive: its children
        // must still be visited, and the decorative image must stay out.
        try expectTrue(!compacted.text.contains("image"), "decorative image emitted")

        let shallow = AXCompactor.compact(root, limits: AXCompactLimits(maxDepth: 2, maxNodes: 250))
        try expectTrue(shallow.truncated, "depth bound should report truncation")
        try expectTrue(shallow.text.contains("New Note") == false, "depth 2 emitted grandchildren")
        try expectTrue(shallow.text.contains("Search"), "depth 2 dropped a child")

        let bounded = AXCompactor.compact(root, limits: AXCompactLimits(maxDepth: 8, maxNodes: 3))
        try expectTrue(bounded.truncated, "count bound should report truncation")
        try expectTrue(bounded.references.count == 3, "expected 3 refs, got \(bounded.references.count)")
        try expectTrue(bounded.text.split(separator: "\n").count == 3, "expected 3 lines")

        let empty = AXCompactor.compact(root, limits: AXCompactLimits(maxDepth: 1, maxNodes: 250))
        try expectTrue(empty.text == "#1 window \"Notes\"", "depth 1 text \(empty.text)")
    }

    private static func checkCompactorSpeed() throws {
        let root = largeTree(count: 1000)
        let limits = AXCompactLimits(maxDepth: 8, maxNodes: 2000)
        let warm = AXCompactor.compact(root, limits: limits)
        try expectTrue(warm.references.count == 1000, "expected 1000 refs, got \(warm.references.count)")
        var bestMs = Double.greatestFiniteMagnitude
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let result = AXCompactor.compact(root, limits: limits)
            let elapsed = ContinuousClock.now - start
            try expectTrue(result.references.count == 1000, "run lost nodes")
            bestMs = min(bestMs, milliseconds(elapsed))
        }
        print(String(format: "compactor 1000 nodes: best of 5 = %.2f ms", bestMs))
        try expectTrue(bestMs < 50, "compactor took \(bestMs) ms for 1000 nodes")
    }

    private static func largeTree(count: Int) -> AXNode {
        var children: [AXNode] = []
        children.reserveCapacity(count)
        for index in 1..<count {
            let role: String
            switch index % 4 {
            case 0: role = "AXButton"
            case 1: role = "AXStaticText"
            case 2: role = "AXTextField"
            default: role = "AXGroup"
            }
            children.append(
                AXNode(
                    id: index,
                    role: role,
                    title: role == "AXStaticText" ? nil : "Item \(index)",
                    value: role == "AXStaticText" ? "Value \(index)" : nil
                )
            )
        }
        return AXNode(id: 0, role: "AXWindow", title: "Large", children: children)
    }

    private static func checkPermissions() async throws {
        let permissions = FakePermissions(accessibility: false, screenRecording: false)
        let registry = ToolRegistry()
        let input = RecordingInput()
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        FlashTools.registerAll(
            in: registry,
            overlay: FakeOverlay(),
            permissions: permissions,
            screenshotStore: ScreenshotStore(directory: directory),
            capturer: FakeCapturer(),
            input: input,
            sleeper: ToolSleeper { _ in }
        )

        let cases: [(String, JSONObject, String)] = [
            ("screen.read", [:], "accessibility"),
            ("screen.shot", [:], "screen_recording"),
            ("ui.press", ["target": .string("#1")], "accessibility"),
            ("ui.set_value", ["target": .string("#1"), "text": .string("x")], "accessibility"),
            ("ui.focus", ["target": .string("#1")], "accessibility"),
            ("ui.click", ["target": .object(["x": .number(1), "y": .number(2)])], "accessibility"),
            ("ui.type", ["text": .string("hi")], "accessibility"),
            ("ui.keys", ["combo": .string("cmd+c")], "accessibility"),
            ("ui.scroll", ["dx": .number(0), "dy": .number(10)], "accessibility"),
            ("wait", ["until": .object(["target": .string("#1")])], "accessibility"),
        ]
        for (name, args, permission) in cases {
            let result = await registry.run(name: name, args: args)
            try expectTrue(!result.ok, "\(name) succeeded without permission")
            try expectTrue(result.error == "permission_missing", "\(name) error \(result.error ?? "nil")")
            let reported = result.output?["permission"]?.stringValue
            try expectTrue(reported == permission, "\(name) reported permission \(reported ?? "nil")")
        }
        try expectTrue(input.posted.isEmpty && input.warps.isEmpty, "permission failure moved input")

        // `wait` with milliseconds needs no Accessibility permission.
        let waitResult = await registry.run(name: "wait", args: ["ms": .number(0)])
        try expectTrue(waitResult.ok, "wait ms should not need a permission")
    }

    private static func checkScreenRead() async throws {
        let permissions = FakePermissions()
        let store = ElementStore()
        let box = AXElementBox(AXUIElementCreateSystemWide())
        let tree = AXNode(
            id: 10,
            role: "AXWindow",
            title: "Demo",
            children: [
                AXNode(id: 11, role: "AXButton", title: "OK"),
                AXNode(id: 12, role: "AXTextField", title: "Name", value: "Ada"),
            ]
        )
        let read = AXTreeRead(
            tree: tree,
            elements: [10: box, 11: box, 12: box]
        )
        let reader = RecordingReader(result: read)
        let tool = ScreenReadTool(
            permissions: permissions,
            store: store,
            reader: reader,
            appPID: { _ in 42 }
        )
        let result = await tool.run(args: [:])
        try expectTrue(result.ok, "screen.read failed: \(result.error ?? "nil")")
        let expected = """
        #1 window "Demo"
        #2 button "OK"
        #3 text field "Name" value="Ada"
        """
        try expectTrue(result.output?.stringValue == expected, "output \(result.output ?? .null)")
        try expectTrue(store.count == 3, "store has \(store.count) refs")
        try expectTrue(store.box(for: "#2") != nil, "missing #2")
        try expectTrue(store.box(for: "#99") == nil, "unexpected #99")

        var calls = await reader.calls
        try expectTrue(calls.count == 1 && calls[0].maxDepth == ToolLimits.defaultScreenDepth, "default depth \(calls)")
        try expectTrue(calls[0].pid == 42, "pid \(calls[0].pid)")

        _ = await tool.run(args: ["depth": .number(999)])
        _ = await tool.run(args: ["depth": .number(0)])
        calls = await reader.calls
        try expectTrue(calls[1].maxDepth == ToolLimits.maxScreenDepth, "depth clamp high \(calls[1])")
        try expectTrue(calls[2].maxDepth == 1, "depth clamp low \(calls[2])")

        let badDepth = await tool.run(args: ["depth": .string("deep")])
        try expectTrue(badDepth.error == "bad_message", "bad depth error \(badDepth.error ?? "nil")")
        let badApp = await tool.run(args: ["app": .number(3)])
        try expectTrue(badApp.error == "bad_message", "bad app error \(badApp.error ?? "nil")")
        let emptyApp = await tool.run(args: ["app": .string("  ")])
        try expectTrue(emptyApp.error == "bad_message", "empty app error \(emptyApp.error ?? "nil")")

        // A second read replaces the reference map rather than merging it.
        let single = AXNode(id: 20, role: "AXWindow", title: "One")
        let secondReader = RecordingReader(result: AXTreeRead(tree: single, elements: [20: box]))
        let secondStore = ElementStore()
        let secondTool = ScreenReadTool(
            permissions: permissions,
            store: secondStore,
            reader: secondReader,
            appPID: { _ in 7 }
        )
        _ = await secondTool.run(args: ["app": .string("Demo")])
        try expectTrue(secondStore.count == 1, "second read kept old refs")
        try expectTrue(secondStore.box(for: "#1") != nil, "second read missing #1")

        let missing = ScreenReadTool(
            permissions: permissions,
            store: ElementStore(),
            reader: RecordingReader(result: nil),
            appPID: { _ in 7 }
        )
        let noWindow = await missing.run(args: [:])
        try expectTrue(noWindow.error == "bad_message", "no window error \(noWindow.error ?? "nil")")
        let noApp = ScreenReadTool(
            permissions: permissions,
            store: ElementStore(),
            reader: reader,
            appPID: { _ in nil }
        )
        let noAppResult = await noApp.run(args: [:])
        try expectTrue(noAppResult.error == "bad_message", "no app error \(noAppResult.error ?? "nil")")
    }

    private static func checkScreenShot() async throws {
        let directory = temporaryDirectory().appendingPathComponent("shots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let store = ScreenshotStore(directory: directory)
        let captured = CapturedScreen(pngData: Data([0x89, 0x50, 0x4E, 0x47]), width: 1280, height: 800, scale: 2)
        let permissions = FakePermissions(screenRecording: true)
        let tool = ScreenShotTool(
            permissions: permissions,
            store: store,
            capturer: FakeCapturer(screen: captured),
            displayID: { _ in 1 }
        )
        let region: JSONObject = [
            "x": .number(0), "y": .number(0), "width": .number(100), "height": .number(50),
        ]
        let result = await tool.run(args: ["region": .object(region)])
        try expectTrue(result.ok, "screen.shot failed: \(result.error ?? "nil")")
        guard let output = result.output?.objectValue,
              let path = output["path"]?.stringValue
        else {
            throw CheckFailure("missing output path")
        }
        try expectTrue(path.hasPrefix(directory.path), "path \(path) outside store directory")
        try expectTrue(output["width"]?.intValue == 1280, "width \(output["width"] ?? .null)")
        try expectTrue(output["height"]?.intValue == 800, "height \(output["height"] ?? .null)")
        try expectTrue(output["scale"]?.doubleValue == 2, "scale \(output["scale"] ?? .null)")
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        try expectTrue(mode == 0o600, "screenshot mode \(mode.map(String.init) ?? "nil")")
        try expectTrue(FileManager.default.fileExists(atPath: path), "screenshot missing")
        store.cleanup()
        try expectTrue(!FileManager.default.fileExists(atPath: path), "cleanup kept screenshot")

        let badRegion = await tool.run(args: [
            "region": .object(["x": .number(0), "y": .number(0), "width": .number(0), "height": .number(5)]),
        ])
        try expectTrue(badRegion.error == "bad_message", "zero region \(badRegion.error ?? "nil")")

        let badDisplay = await tool.run(args: ["display": .number(0)])
        try expectTrue(badDisplay.error == "bad_message", "display 0 \(badDisplay.error ?? "nil")")

        let noDisplay = ScreenShotTool(
            permissions: permissions,
            store: store,
            capturer: FakeCapturer(screen: captured),
            displayID: { _ in nil }
        )
        let noDisplayResult = await noDisplay.run(args: ["display": .number(9)])
        try expectTrue(noDisplayResult.error == "bad_message", "missing display \(noDisplayResult.error ?? "nil")")

        let outside = ScreenShotTool(
            permissions: permissions,
            store: store,
            capturer: FakeCapturer(screen: captured, error: .invalidRegion),
            displayID: { _ in 1 }
        )
        let outsideResult = await outside.run(args: [:])
        try expectTrue(outsideResult.error == "bad_message", "invalid region \(outsideResult.error ?? "nil")")

        let failed = ScreenShotTool(
            permissions: permissions,
            store: store,
            capturer: FakeCapturer(screen: captured, error: .noDisplay),
            displayID: { _ in 1 }
        )
        let failedResult = await failed.run(args: [:])
        try expectTrue(failedResult.error == "blocked_by_os", "capture error \(failedResult.error ?? "nil")")

        // The session-end hook removes files taken through the registry.
        let cleanupDirectory = temporaryDirectory().appendingPathComponent("shots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cleanupDirectory.deletingLastPathComponent()) }
        let cleanupStore = ScreenshotStore(directory: cleanupDirectory)
        let registry = ToolRegistry()
        FlashTools.registerAll(
            in: registry,
            permissions: permissions,
            screenshotStore: cleanupStore,
            capturer: FakeCapturer(screen: captured),
            input: RecordingInput()
        )
        let shot = await registry.run(name: "screen.shot", args: [:])
        guard let shotPath = shot.output?["path"]?.stringValue else {
            throw CheckFailure("cleanup shot had no path")
        }
        try expectTrue(FileManager.default.fileExists(atPath: shotPath), "cleanup shot missing")
        FlashTools.cleanUpTemporaryFiles()
        try expectTrue(!FileManager.default.fileExists(atPath: shotPath), "session cleanup kept shot")
    }

    private static func checkKeyCombo() throws {
        let combo = try unwrap(KeyCombo(parsing: "cmd+shift+t"), "cmd+shift+t did not parse")
        try expectTrue(combo.keyCode == CGKeyCode(kVK_ANSI_T), "key code \(combo.keyCode)")
        try expectTrue(combo.flags == [.maskCommand, .maskShift], "flags \(combo.flags.rawValue)")
        try expectTrue(combo.key == "t", "key \(combo.key)")

        let escape = try unwrap(KeyCombo(parsing: "ESC"), "ESC did not parse")
        try expectTrue(escape.keyCode == CGKeyCode(kVK_Escape), "escape code \(escape.keyCode)")
        try expectTrue(escape.flags.isEmpty, "escape flags \(escape.flags.rawValue)")

        let ctrlOpt = try unwrap(KeyCombo(parsing: "ctrl+option+delete"), "ctrl+option+delete")
        try expectTrue(ctrlOpt.keyCode == CGKeyCode(kVK_Delete), "delete code \(ctrlOpt.keyCode)")
        try expectTrue(ctrlOpt.flags == [.maskControl, .maskAlternate], "ctrl opt flags")

        let space = try unwrap(KeyCombo(parsing: "cmd+space"), "cmd+space")
        try expectTrue(space.keyCode == CGKeyCode(kVK_Space), "space code \(space.keyCode)")
        try expectTrue(space.flags == [.maskCommand], "space flags")

        let f5 = try unwrap(KeyCombo(parsing: "f5"), "f5")
        try expectTrue(f5.keyCode == CGKeyCode(kVK_F5), "f5 code \(f5.keyCode)")

        let punctuation = try unwrap(KeyCombo(parsing: "cmd+["), "cmd+[")
        try expectTrue(punctuation.keyCode == CGKeyCode(kVK_ANSI_LeftBracket), "bracket code")

        for bad in ["", "cmd+", "+", "cmd+shift", "cmd+a+b", "cmd+notakey", "cmd++"] {
            try expectTrue(KeyCombo(parsing: bad) == nil, "\(bad) should not parse")
        }
    }

    private static func checkEventConstruction() throws {
        let combo = try unwrap(KeyCombo(parsing: "cmd+shift+t"), "combo")
        let keyEvents = InputEventFactory.keyEvents(for: combo)
        try expectTrue(keyEvents.count == 2, "expected down and up")
        try expectTrue(keyEvents[0].type == .keyDown && keyEvents[1].type == .keyUp, "key types")
        for event in keyEvents {
            try expectTrue(
                event.getIntegerValueField(.keyboardEventKeycode) == Int64(CGKeyCode(kVK_ANSI_T)),
                "keycode \(event.getIntegerValueField(.keyboardEventKeycode))"
            )
            try expectTrue(event.flags == combo.flags, "event flags \(event.flags.rawValue)")
        }

        let text = "Hello, 世界 😀 café — " + String(repeating: "x", count: 45)
        let unicode = InputEventFactory.unicodeEvents(for: text)
        try expectTrue(!unicode.isEmpty && unicode.count % 2 == 0, "unicode events \(unicode.count)")
        var rebuilt = ""
        var previousChunk = ""
        for (index, event) in unicode.enumerated() {
            try expectTrue(event.type == (index % 2 == 0 ? .keyDown : .keyUp), "unicode types")
            let chunk = unicodeString(of: event)
            try expectTrue(chunk.utf16.count <= InputEventFactory.maxUnicodeChunk, "chunk too long")
            if index % 2 == 0 {
                rebuilt += chunk
                previousChunk = chunk
            } else {
                try expectTrue(chunk == previousChunk, "key up chunk differs from key down")
            }
        }
        try expectTrue(rebuilt == text, "unicode round trip failed: \(rebuilt.debugDescription) vs \(text.debugDescription)")
        try expectTrue(InputEventFactory.unicodeEvents(for: "").isEmpty, "empty text events")

        let point = CGPoint(x: 12, y: 34)
        let clicks = InputEventFactory.clickEvents(at: point, button: .left, count: 2)
        try expectTrue(clicks.count == 5, "expected move + 2 click pairs, got \(clicks.count)")
        try expectTrue(clicks[0].type == .mouseMoved, "first event is not move")
        let expectedTypes: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp]
        let expectedStates: [Int64] = [1, 1, 2, 2]
        for index in 0..<4 {
            let event = clicks[index + 1]
            try expectTrue(event.type == expectedTypes[index], "click type \(index)")
            try expectTrue(
                event.getIntegerValueField(.mouseEventClickState) == expectedStates[index],
                "click state \(index)"
            )
            try expectTrue(event.location == point, "click location \(event.location)")
        }
        try expectTrue(InputEventFactory.clickEvents(at: point, button: .left, count: 1).count == 3, "single click")
        let right = InputEventFactory.clickEvents(at: point, button: .right, count: 1)
        try expectTrue(right[1].type == .rightMouseDown && right[2].type == .rightMouseUp, "right click")
        let middle = InputEventFactory.clickEvents(at: point, button: .middle, count: 1)
        try expectTrue(middle[1].type == .otherMouseDown && middle[2].type == .otherMouseUp, "middle click")

        let scroll = try unwrap(
            InputEventFactory.scrollEvent(at: point, dx: 10, dy: -20),
            "scroll event"
        )
        try expectTrue(scroll.location == point, "scroll location \(scroll.location)")
        try expectTrue(
            scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 20,
            "vertical delta \(scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))"
        )
        try expectTrue(
            scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -10,
            "horizontal delta \(scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))"
        )
        let huge = try unwrap(
            InputEventFactory.scrollEvent(at: point, dx: 1e18, dy: -1e18),
            "huge scroll"
        )
        try expectTrue(
            huge.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == Int64(Int32.max),
            "huge vertical delta"
        )
        try expectTrue(
            huge.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == Int64(Int32.min),
            "huge horizontal delta"
        )
    }

    private static func checkInputDriver() throws {
        let input = RecordingInput(location: CGPoint(x: 5, y: 6))
        let driver = InputDriver(poster: input)
        let target = CGPoint(x: 100, y: 200)
        try expectTrue(driver.click(at: target, button: .left, count: 1), "click failed")
        try expectTrue(input.warps == [target, CGPoint(x: 5, y: 6)], "warps \(input.warps)")
        try expectTrue(input.pointerLocation == CGPoint(x: 5, y: 6), "pointer not restored")
        try expectTrue(input.posted.count == 3, "click posted \(input.posted.count)")
        try expectTrue(input.posted[1].location == target, "click moved location")
        try expectTrue(
            input.posted[1].getIntegerValueField(.mouseEventClickState) == 1,
            "click state"
        )

        input.warps.removeAll()
        input.posted.removeAll()
        try expectTrue(driver.click(at: target, button: .left, count: 3), "triple click failed")
        try expectTrue(input.warps == [target, CGPoint(x: 5, y: 6)], "click warps")
        try expectTrue(input.posted.count == 7, "triple click posted \(input.posted.count)")

        input.warps.removeAll()
        input.posted.removeAll()
        try expectTrue(driver.scroll(at: nil, dx: 5, dy: 10), "scroll failed")
        try expectTrue(input.warps.isEmpty, "scroll without target moved pointer")
        try expectTrue(input.posted.count == 1, "scroll posted \(input.posted.count)")
        let scrollEvent = try unwrap(input.posted.first, "scroll event")
        try expectTrue(scrollEvent.location == CGPoint(x: 5, y: 6), "scroll location \(scrollEvent.location)")
        try expectTrue(
            scrollEvent.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -10,
            "scroll vertical"
        )
        try expectTrue(
            scrollEvent.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -5,
            "scroll horizontal"
        )

        input.warps.removeAll()
        input.posted.removeAll()
        try expectTrue(driver.scroll(at: target, dx: 0, dy: -5), "targeted scroll failed")
        try expectTrue(input.warps == [target, CGPoint(x: 5, y: 6)], "scroll warps \(input.warps)")
        try expectTrue(input.pointerLocation == CGPoint(x: 5, y: 6), "scroll pointer not restored")
        try expectTrue(input.posted.first?.location == target, "scroll target location")

        input.warps.removeAll()
        input.posted.removeAll()
        try expectTrue(driver.type("hi"), "type failed")
        try expectTrue(input.posted.count == 2, "type posted \(input.posted.count)")
        try expectTrue(input.warps.isEmpty, "typing moved pointer")

        input.posted.removeAll()
        let combo = try unwrap(KeyCombo(parsing: "cmd+c"), "combo")
        try expectTrue(driver.keys(combo), "keys failed")
        try expectTrue(input.posted.count == 2, "keys posted \(input.posted.count)")
        try expectTrue(input.warps.isEmpty, "keys moved pointer")
    }

    private static func checkClickTool() async throws {
        let permissions = FakePermissions()
        let store = ElementStore()
        let input = RecordingInput(location: CGPoint(x: 1, y: 2))
        let tool = ClickTool(
            permissions: permissions,
            store: store,
            driver: InputDriver(poster: input)
        )
        let point = CGPoint(x: 50, y: 60)
        let result = await tool.run(args: [
            "target": .object(["x": .number(50), "y": .number(60)]),
            "button": .string("right"),
            "count": .number(2),
        ])
        try expectTrue(result.ok, "click failed: \(result.error ?? "nil")")
        try expectTrue(input.posted.count == 5, "right double click posted \(input.posted.count)")
        try expectTrue(input.posted[1].type == .rightMouseDown, "right down")
        try expectTrue(input.posted[4].type == .rightMouseUp, "right up")
        try expectTrue(
            input.posted[4].getIntegerValueField(.mouseEventClickState) == 2,
            "double click state"
        )
        try expectTrue(input.warps == [point, CGPoint(x: 1, y: 2)], "warps \(input.warps)")

        input.posted.removeAll()
        input.warps.removeAll()
        for args: JSONObject in [
            ["target": .object(["x": .number(1), "y": .number(2)]), "button": .string("sideways")],
            ["target": .object(["x": .number(1), "y": .number(2)]), "count": .number(0)],
            ["target": .object(["x": .number(1), "y": .number(2)]), "count": .number(4)],
            ["target": .string("#4")],
            ["target": .string("nope")],
            [:],
        ] {
            let bad = await tool.run(args: args)
            try expectTrue(!bad.ok && bad.error == "bad_message", "args \(args) -> \(bad)")
        }
        try expectTrue(input.posted.isEmpty && input.warps.isEmpty, "bad click args moved input")
    }

    private static func checkTypeKeysScroll() async throws {
        let store = ElementStore()
        let input = RecordingInput(location: CGPoint(x: 7, y: 8))
        let driver = InputDriver(poster: input)
        let permissions = FakePermissions()
        let type = TypeTool(permissions: permissions, driver: driver, secureInput: { false })
        let keys = KeysTool(permissions: permissions, driver: driver, secureInput: { false })
        let scroll = ScrollTool(permissions: permissions, store: store, driver: driver)

        let typed = await type.run(args: ["text": .string("hi")])
        try expectTrue(typed.ok, "type failed")
        try expectTrue(input.posted.count == 2, "type posted \(input.posted.count)")
        try expectTrue(unicodeString(of: input.posted[0]) == "hi", "typed text")

        input.posted.removeAll()
        let badText = await type.run(args: ["text": .number(3)])
        try expectTrue(badText.error == "bad_message", "non-string text")
        let missingText = await type.run(args: [:])
        try expectTrue(missingText.error == "bad_message", "missing text")
        try expectTrue(input.posted.isEmpty, "bad type posted events")

        let blockedType = TypeTool(
            permissions: permissions,
            driver: driver,
            secureInput: { true }
        )
        let blockedTypeResult = await blockedType.run(args: ["text": .string("secret")])
        try expectTrue(blockedTypeResult.error == "blocked_by_os", "secure type \(blockedTypeResult.error ?? "nil")")
        try expectTrue(input.posted.isEmpty, "secure type posted events")

        let keyed = await keys.run(args: ["combo": .string("cmd+shift+t")])
        try expectTrue(keyed.ok, "keys failed")
        try expectTrue(input.posted.count == 2, "keys posted \(input.posted.count)")
        try expectTrue(
            input.posted[0].getIntegerValueField(.keyboardEventKeycode) == Int64(CGKeyCode(kVK_ANSI_T)),
            "keys keycode"
        )
        try expectTrue(input.posted[0].flags == [.maskCommand, .maskShift], "keys flags")

        input.posted.removeAll()
        let badCombo = await keys.run(args: ["combo": .string("cmd+")])
        try expectTrue(badCombo.error == "bad_message", "bad combo \(badCombo.error ?? "nil")")
        try expectTrue(input.posted.isEmpty, "bad combo posted")

        let blockedKeys = KeysTool(permissions: permissions, driver: driver, secureInput: { true })
        let blockedKeysResult = await blockedKeys.run(args: ["combo": .string("cmd+c")])
        try expectTrue(blockedKeysResult.error == "blocked_by_os", "secure keys")
        try expectTrue(input.posted.isEmpty, "secure keys posted")

        input.posted.removeAll()
        let scrolled = await scroll.run(args: [
            "target": .object(["x": .number(30), "y": .number(40)]),
            "dx": .number(1),
            "dy": .number(2),
        ])
        try expectTrue(scrolled.ok, "scroll failed")
        try expectTrue(input.posted.count == 1, "scroll posted \(input.posted.count)")
        try expectTrue(input.posted[0].location == CGPoint(x: 30, y: 40), "scroll location")
        try expectTrue(input.warps == [CGPoint(x: 30, y: 40), CGPoint(x: 7, y: 8)], "scroll warps")
        try expectTrue(input.pointerLocation == CGPoint(x: 7, y: 8), "scroll pointer restored")

        input.posted.removeAll()
        input.warps.removeAll()
        for args: JSONObject in [
            ["dx": .number(1)],
            ["dy": .number(1)],
            ["dx": .string("x"), "dy": .number(1)],
            ["dx": .number(1), "dy": .number(2), "target": .string("#9")],
            ["dx": .number(1), "dy": .number(2), "target": .string("bad")],
        ] {
            let bad = await scroll.run(args: args)
            try expectTrue(!bad.ok && bad.error == "bad_message", "scroll args \(args) -> \(bad)")
        }
        try expectTrue(input.posted.isEmpty && input.warps.isEmpty, "bad scroll moved input")
    }

    private static func checkAccessibilityArgs() async throws {
        let permissions = FakePermissions()
        let store = ElementStore()
        let press = PressTool(permissions: permissions, store: store)
        let set = SetValueTool(permissions: permissions, store: store)
        let focus = FocusTool(permissions: permissions, store: store)

        // Missing references and malformed targets stop before any AX call.
        for args: JSONObject in [[:], ["target": .string("bad")], ["target": .string("#1")], ["target": .object(["x": .string("a"), "y": .number(1)])]] {
            let result = await press.run(args: args)
            try expectTrue(!result.ok && result.error == "bad_message", "press \(args) -> \(result)")
            let focusResult = await focus.run(args: args)
            try expectTrue(!focusResult.ok && focusResult.error == "bad_message", "focus \(args)")
        }
        let missingText = await set.run(args: ["target": .string("#1")])
        try expectTrue(missingText.error == "bad_message", "set without text")
        let badText = await set.run(args: ["target": .string("#1"), "text": .number(2)])
        try expectTrue(badText.error == "bad_message", "set with number text")
        let noTarget = await set.run(args: ["target": .string("#1"), "text": .string("x")])
        try expectTrue(noTarget.error == "bad_message", "set with missing ref")

        let noPermission = FakePermissions(accessibility: false, screenRecording: false)
        let denied = await PressTool(permissions: noPermission, store: store).run(args: ["target": .string("#1")])
        try expectTrue(denied.error == "permission_missing", "press permission \(denied.error ?? "nil")")
    }

    private static func checkWait() async throws {
        let log = SleeperLog()
        let sleeper = ToolSleeper { duration in await log.record(duration) }
        let probe = Probe(results: [])
        let permissions = FakePermissions()
        let tool = WaitTool(permissions: permissions, sleeper: sleeper) { target in
            probe.targets.append(target)
            return probe.next()
        }

        let slept = await tool.run(args: ["ms": .number(100)])
        try expectTrue(slept.ok, "wait ms failed")
        let durations = await log.durations
        try expectTrue(durations == [.milliseconds(100)], "sleep durations \(durations)")
        await log.reset()

        _ = await tool.run(args: ["ms": .number(999_999)])
        try expectTrue(await log.durations == [.milliseconds(5000)], "ms should clamp to 5000")
        await log.reset()

        _ = await tool.run(args: ["ms": .number(-5)])
        _ = await tool.run(args: ["ms": .number(0)])
        try expectTrue(await log.durations.isEmpty, "zero/negative wait slept")

        for args: JSONObject in [
            [:],
            ["ms": .number(1), "until": .object(["target": .string("#1")])],
            ["ms": .string("soon")],
            ["until": .object([:])],
            ["until": .object(["target": .string("bad")])],
            ["until": .string("#1")],
        ] {
            let bad = await tool.run(args: args)
            try expectTrue(bad.error == "bad_message", "wait \(args) -> \(bad)")
        }

        probe.targets.removeAll()
        probe.results = [false, false, true]
        await log.reset()
        let found = await tool.run(args: ["until": .object(["target": .string("#1")])])
        try expectTrue(found.ok, "wait until failed: \(found.error ?? "nil")")
        try expectTrue(await log.durations == [.milliseconds(100), .milliseconds(100)], "until polls")
        try expectTrue(probe.targets == [.element("#1"), .element("#1"), .element("#1")], "until targets \(probe.targets)")

        probe.results = Array(repeating: false, count: 60)
        await log.reset()
        let timedOut = await tool.run(args: ["until": .object(["target": .string("#2")])])
        try expectTrue(!timedOut.ok && timedOut.error == "bad_message", "timeout result \(timedOut)")
        try expectTrue(await log.durations.count == ToolLimits.maxWaitPolls - 1, "timeout polls")

        probe.targets.removeAll()
        let denied = await WaitTool(
            permissions: FakePermissions(accessibility: false, screenRecording: false),
            sleeper: sleeper
        ) { target in
            probe.targets.append(target)
            return true
        }.run(args: ["until": .object(["target": .string("#1")])])
        try expectTrue(denied.error == "permission_missing", "wait until permission")
        try expectTrue(probe.targets.isEmpty, "probe ran without permission")
    }

    private static func checkDrawTools() async throws {
        let overlay = FakeOverlay()
        let cursor = CursorPointTool(overlay: overlay)
        let mark = DrawMarkTool(overlay: overlay)
        let edit = DrawEditTool(overlay: overlay)
        let erase = DrawEraseTool(overlay: overlay)

        let pointed = await cursor.run(args: ["target": .string("#4"), "label": .string("Click Send")])
        try expectTrue(pointed.ok, "cursor.point failed")
        try expectTrue(overlay.points.count == 1, "points \(overlay.points.count)")
        try expectTrue(overlay.points[0].0 == .element("#4"), "point target")
        try expectTrue(overlay.points[0].1 == "Click Send", "point label")

        let added = await mark.run(args: [
            "id": .string("m1"),
            "kind": .string("arrow"),
            "at": .object(["x": .number(1), "y": .number(2)]),
            "to": .string("#3"),
            "text": .string("hi"),
            "style": .object(["size": .string("xl"), "color": .string("red")]),
        ])
        try expectTrue(added.ok, "draw.mark failed: \(added.error ?? "nil")")
        let expected = DrawMark(
            id: "m1",
            kind: .arrow,
            at: .point(CGPoint(x: 1, y: 2)),
            to: .element("#3"),
            text: "hi",
            style: DrawStyle(size: .extraLarge, color: "red")
        )
        try expectTrue(overlay.marks == [expected], "mark \(overlay.marks)")

        let plain = await mark.run(args: [
            "id": .string("m2"),
            "kind": .string("box"),
            "at": .object(["x": .number(3), "y": .number(4)]),
        ])
        try expectTrue(plain.ok, "plain mark failed")
        try expectTrue(overlay.marks.count == 2 && overlay.marks[1].style == nil, "default style should be nil")

        let before = overlay.marks.count
        for args: JSONObject in [
            ["id": .string(""), "kind": .string("box"), "at": .string("#1")],
            ["id": .string("m3"), "kind": .string("star"), "at": .string("#1")],
            ["id": .string("m3"), "kind": .string("box"), "at": .string("nope")],
            ["kind": .string("box"), "at": .string("#1")],
            ["id": .string("m3"), "kind": .string("box"), "at": .string("#1"), "to": .string("bad")],
            ["id": .string("m3"), "kind": .string("box"), "at": .string("#1"), "text": .number(4)],
            ["id": .string("m3"), "kind": .string("box"), "at": .string("#1"), "style": .object(["color": .string("#ff0000")])],
            ["id": .string("m3"), "kind": .string("box"), "at": .string("#1"), "style": .object(["size": .string("huge")])],
            ["id": .string("m3"), "kind": .string("box"), "at": .string("#1"), "style": .string("red")],
        ] {
            let bad = await mark.run(args: args)
            try expectTrue(!bad.ok && bad.error == "bad_message", "draw.mark \(args) -> \(bad)")
        }
        try expectTrue(overlay.marks.count == before, "bad draw.mark appended a mark")

        let edited = await edit.run(args: [
            "id": .string("m1"),
            "style": .object(["size": .string("s"), "color": .string("blue")]),
            "at": .object(["x": .number(9), "y": .number(8)]),
        ])
        try expectTrue(edited.ok, "draw.edit failed")
        try expectTrue(overlay.edits.count == 1, "edits \(overlay.edits.count)")
        try expectTrue(overlay.edits[0].0 == "m1", "edit id")
        try expectTrue(overlay.edits[0].1 == DrawStyle(size: .small, color: "blue"), "edit style")
        try expectTrue(overlay.edits[0].2 == .point(CGPoint(x: 9, y: 8)), "edit target")
        let badEditColor = await edit.run(args: [
            "id": .string("m1"),
            "style": .object(["color": .string("chartreuse")]),
        ])
        try expectTrue(badEditColor.error == "bad_message", "edit bad color")
        let badEditAt = await edit.run(args: ["id": .string("m1"), "at": .string("bad")])
        try expectTrue(badEditAt.error == "bad_message", "edit bad target")
        let missingEditID = await edit.run(args: [:])
        try expectTrue(missingEditID.error == "bad_message", "edit missing id")
        try expectTrue(overlay.edits.count == 1, "bad edit reached overlay")

        let erased = await erase.run(args: ["id": .string("m1")])
        try expectTrue(erased.ok, "erase failed")
        let erasedAll = await erase.run(args: ["id": .string("all")])
        try expectTrue(erasedAll.ok, "erase all failed")
        try expectTrue(overlay.erases.count == 2 && overlay.erases[0] == "m1" && overlay.erases[1] == nil, "erases \(overlay.erases)")
        let badErase = await erase.run(args: ["id": .string("")])
        try expectTrue(badErase.error == "bad_message", "erase empty id")
        try expectTrue(overlay.erases.count == 2, "bad erase reached overlay")

        // Style parser defaults and nil handling.
        try expectTrue(try DrawStyleParser.parse(nil) == nil, "nil style")
        try expectTrue(try DrawStyleParser.parse(.null) == nil, "null style")
        try expectTrue(
            try DrawStyleParser.parse(.object(["color": .string("Green")])) == DrawStyle(size: .medium, color: "green"),
            "style defaults"
        )
        try expectTrue(
            try DrawStyleParser.parse(.object([:])) == DrawStyle(size: .medium, color: "accent"),
            "empty style"
        )

        // Without a wired overlay, the cursor/draw tools fail honestly.
        let bare = FakeOverlay()
        let bareMark = await DrawMarkTool(overlay: nil).run(args: [
            "id": .string("x"), "kind": .string("box"), "at": .string("#1"),
        ])
        try expectTrue(bareMark.error == "bad_message", "nil overlay mark")
        let barePoint = await CursorPointTool(overlay: nil).run(args: ["target": .string("#1")])
        try expectTrue(barePoint.error == "bad_message", "nil overlay point")
        try expectTrue(bare.marks.isEmpty && bare.points.isEmpty, "nil overlay drew")
    }

    private static func checkAppAndURL() async throws {
        let app = AppOpenTool()
        for args: JSONObject in [
            [:],
            ["name": .number(1)],
            ["bundle_id": .number(2)],
            ["name": .string("Notes"), "bundle_id": .string("com.apple.Notes")],
            ["bundle_id": .string("com.example.flash.missing-\(UUID().uuidString)")],
            ["name": .string("Flash Missing App \(UUID().uuidString)")],
        ] {
            let result = await app.run(args: args)
            try expectTrue(!result.ok && result.error == "bad_message", "app.open \(args) -> \(result)")
        }

        let url = URLOpenTool()
        for value: JSONValue in [
            .number(3),
            .string(""),
            .string("   "),
            .string("not a url"),
            .string("example.com"),
        ] {
            let result = await url.run(args: ["url": value])
            try expectTrue(!result.ok && result.error == "bad_message", "url.open \(value) -> \(result)")
        }
        let missing = await url.run(args: [:])
        try expectTrue(missing.error == "bad_message", "url.open missing url")
    }

    // MARK: Helpers

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-tools-test-\(UUID().uuidString)", isDirectory: true)
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }

    private static func unicodeString(of event: CGEvent) -> String {
        var length = 0
        event.keyboardGetUnicodeString(
            maxStringLength: 0,
            actualStringLength: &length,
            unicodeString: nil
        )
        guard length > 0 else { return "" }
        var units = [UniChar](repeating: 0, count: length)
        var actual = 0
        event.keyboardGetUnicodeString(
            maxStringLength: length,
            actualStringLength: &actual,
            unicodeString: &units
        )
        return String(utf16CodeUnits: Array(units.prefix(actual)), count: actual)
    }
}

private func expectTrue(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}

private func unwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw CheckFailure(message) }
    return value
}

@MainActor
private final class FakePermissions: ToolPermissions {
    var hasAccessibility: Bool
    var hasScreenRecording: Bool

    init(accessibility: Bool = true, screenRecording: Bool = true) {
        hasAccessibility = accessibility
        hasScreenRecording = screenRecording
    }
}

@MainActor
private final class FakeOverlay: OverlayPresenting {
    var points: [(ScreenTarget, String?)] = []
    var marks: [DrawMark] = []
    var edits: [(String, DrawStyle?, ScreenTarget?)] = []
    var erases: [String?] = []
    var texts: [(String, ScreenTarget?, TextSize, Bool)] = []

    func point(at target: ScreenTarget, label: String?) {
        points.append((target, label))
    }

    func ripple(at point: CGPoint) {}

    func mark(_ mark: DrawMark) {
        marks.append(mark)
    }

    func edit(id: String, style: DrawStyle?, at: ScreenTarget?) {
        edits.append((id, style, at))
    }

    func erase(id: String?) {
        erases.append(id)
    }

    func showText(_ text: String, near target: ScreenTarget?, size: TextSize, pinned: Bool) {
        texts.append((text, target, size, pinned))
    }
}

@MainActor
private final class RecordingInput: InputPosting {
    var pointerLocation: CGPoint
    var warps: [CGPoint] = []
    var posted: [CGEvent] = []

    init(location: CGPoint = CGPoint(x: 10, y: 20)) {
        pointerLocation = location
    }

    func warpPointer(to point: CGPoint) {
        warps.append(point)
        pointerLocation = point
    }

    func post(_ event: CGEvent) {
        posted.append(event)
    }
}

private actor RecordingReader: AXTreeReading {
    let result: AXTreeRead?
    var calls: [(pid: Int32, maxDepth: Int, maxNodes: Int)] = []

    init(result: AXTreeRead?) {
        self.result = result
    }

    func read(pid: Int32, maxDepth: Int, maxNodes: Int) async -> AXTreeRead? {
        calls.append((pid, maxDepth, maxNodes))
        return result
    }
}

private struct FakeCapturer: ScreenCapturing {
    var screen: CapturedScreen
    var error: ScreenCaptureError?

    init(
        screen: CapturedScreen = CapturedScreen(pngData: Data(), width: 0, height: 0, scale: 1),
        error: ScreenCaptureError? = nil
    ) {
        self.screen = screen
        self.error = error
    }

    func capture(displayID: CGDirectDisplayID, region: CGRect?) async throws -> CapturedScreen {
        if let error { throw error }
        return screen
    }
}

private actor SleeperLog {
    var durations: [Duration] = []

    func record(_ duration: Duration) {
        durations.append(duration)
    }

    func reset() {
        durations.removeAll()
    }
}

@MainActor
private final class Probe {
    var results: [Bool]
    var targets: [ScreenTarget] = []

    init(results: [Bool]) {
        self.results = results
    }

    func next() -> Bool {
        guard !results.isEmpty else { return false }
        return results.removeFirst()
    }
}

@MainActor
private final class FrontmostScript {
    private var pids: [Int32]

    init(pids: [Int32]) {
        self.pids = pids
    }

    func next() -> Int32? {
        guard pids.count > 1 else { return pids.first }
        return pids.removeFirst()
    }
}

private actor ScriptedReader: AXTreeReading {
    private var results: [AXTreeRead?]
    private(set) var calls = 0

    init(results: [AXTreeRead?]) {
        self.results = results
    }

    func read(pid: Int32, maxDepth: Int, maxNodes: Int) async -> AXTreeRead? {
        calls += 1
        guard !results.isEmpty else { return nil }
        return results.removeFirst()
    }
}
