import AppKit
import Design
import Foundation
import Notch
import Shared
import SwiftUI

/// P1.1: notch geometry, panel options, the state model and the rendered states.
@MainActor
enum NotchChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("notch.geometry.notched") { try checkNotchedGeometry() }
        registry.add("notch.geometry.no-notch") { try checkNoNotchGeometry() }
        registry.add("notch.geometry.external-display") { try checkExternalDisplayGeometry() }
        registry.add("notch.geometry.clamping") { try checkGeometryClamping() }
        registry.add("notch.geometry.screen-selection") { try checkScreenSelection() }
        registry.add("notch.geometry.tight-panel") { try checkTightPanelFrames() }
        registry.add("notch.panel.configuration") { try checkPanelConfiguration() }
        registry.add("notch.shape") { try checkShape() }
        registry.add("notch.model.states") { try checkModelStates() }
        registry.add("notch.model.steps-stream") { try checkStepStream() }
        registry.add("notch.model.confirm-allow") { try await checkConfirmAllow() }
        registry.add("notch.model.confirm-deny") { try await checkConfirmDeny() }
        registry.add("notch.model.confirm-idle-denies") { try await checkConfirmIdleDenies() }
        registry.add("notch.model.confirm-supersede") { try await checkConfirmSupersede() }

        let names = registerRenderSurfaces(in: registry)
        let expected = Set(["notch", "pill"].flatMap { variant in
            ["idle", "listening", "thinking", "acting", "speaking", "confirm"].map { "\(variant)-\($0)" }
        })
        registry.add("notch.render.states") {
            let missing = expected.subtracting(names)
            try expect(missing.isEmpty, "missing render surfaces: \(missing.sorted())")
        }
        registerAccessibilitySurfaces(in: registry)
    }

    // MARK: Fixtures

    /// A 14-inch laptop with a 179 × 32 notch, matching what NSScreen reports.
    static let notchedScreen = NotchDisplayMetrics(
        frame: CGRect(x: 0, y: 0, width: 1470, height: 956),
        visibleFrame: CGRect(x: 0, y: 79, width: 1470, height: 844),
        auxiliaryTopLeft: CGRect(x: 0, y: 924, width: 645.5, height: 32),
        auxiliaryTopRight: CGRect(x: 824.5, y: 924, width: 645.5, height: 32),
        safeAreaTop: 32
    )

    /// A laptop without a notch: empty auxiliary areas, 25-pt menu bar.
    static let plainScreen = NotchDisplayMetrics(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
        auxiliaryTopLeft: .zero,
        auxiliaryTopRight: .zero,
        safeAreaTop: 0
    )

    /// A 1080p external display to the right of the built-in one.
    static let externalScreen = NotchDisplayMetrics(
        frame: CGRect(x: 1470, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1470, y: 0, width: 1920, height: 1055),
        auxiliaryTopLeft: .zero,
        auxiliaryTopRight: .zero,
        safeAreaTop: 0
    )

    private static let request = "Open Notes and write a haiku"
    private static let route = "OpenAI"
    private static let actingSteps = [
        NotchStep(id: "s1", label: "Open Notes", status: .done),
        NotchStep(id: "s2", label: "Write a haiku", status: .running),
    ]
    private static let answer = "Here is a haiku:\n\nSmall lines on the page,\na quiet thought takes shape,\nthen the work is done."
    private static let confirm = NotchConfirm(id: "c1", text: "Send this message?")

    // MARK: Geometry

    private static func checkNotchedGeometry() throws {
        let m = notchedScreen
        try expect(m.hasNotch, "expected a notch")
        try expect(m.surface == .notch, "expected the notch surface")
        try expect(
            m.cutout == CGRect(x: 645.5, y: 0, width: 179, height: 32),
            "cutout \(String(describing: m.cutout))"
        )
        try expect(m.centerX == 735, "centerX \(m.centerX)")
        try expect(m.cardWidth == Tokens.Notch.cardWidth, "cardWidth \(m.cardWidth)")
        try expect(m.cardMaxHeight == Tokens.Notch.cardMaxHeight, "cardMaxHeight \(m.cardMaxHeight)")

        let rest = m.restSize
        try expect(
            rest == CGSize(
                width: 179 + Tokens.Notch.earWidth * 2,
                height: 32
            ),
            "rest size \(rest)"
        )
        try expect(m.panelSize == CGSize(width: 360, height: 420), "panel size \(m.panelSize)")
        try expect(
            m.panelFrame == CGRect(x: 555, y: 536, width: 360, height: 420),
            "panel frame \(m.panelFrame)"
        )
        try expect(m.panelFrame.maxY == m.screenFrame.maxY, "panel must sit at the top edge")
        try expect(m.panelFrame.midX == m.screenFrame.minX + m.centerX, "panel must centre on the notch")

        let listening = try unwrap(m.shapeFrame(for: .listening, contentHeight: 0))
        try expect(
            listening == CGRect(
                x: (360 - rest.width) / 2,
                y: 0,
                width: rest.width,
                height: 32
            ),
            "listening frame \(listening)"
        )
        let thinking = try unwrap(m.shapeFrame(for: .thinking, contentHeight: 0))
        try expect(thinking == listening, "thinking frame \(thinking)")
        try expect(m.shapeFrame(for: .idle, contentHeight: 0) == nil, "idle must be hidden")

        let acting = try unwrap(m.shapeFrame(for: .acting, contentHeight: 100))
        try expect(acting.width == 360, "acting width \(acting.width)")
        try expect(acting.minX == 0, "card should span the panel")
        try expect(acting.minY == 0, "card must start at the top edge")
        try expect(acting.height == 152, "acting height \(acting.height)")

        let capped = try unwrap(m.shapeFrame(for: .speaking, contentHeight: 5_000))
        try expect(capped.height == Tokens.Notch.cardMaxHeight, "capped height \(capped.height)")

        // The hardware band and padding leave a content ceiling below the card cap.
        let expectedContent = Tokens.Notch.cardMaxHeight
            - m.notchBandHeight
            - m.cardTopPadding
            - m.cardBottomPadding
        try expect(m.maxContentHeight == expectedContent, "content ceiling \(m.maxContentHeight)")
    }

    private static func checkNoNotchGeometry() throws {
        let m = plainScreen
        try expect(!m.hasNotch, "expected no notch")
        try expect(m.cutout == nil, "cutout \(String(describing: m.cutout))")
        try expect(m.surface == .pill, "expected the pill surface")
        try expect(m.menuBarHeight == 25, "menu bar height \(m.menuBarHeight)")
        try expect(m.panelTopOffset == 25 + Tokens.Spacing.s, "panel top offset \(m.panelTopOffset)")
        try expect(
            m.restSize == CGSize(width: Tokens.Notch.pillWidth, height: Tokens.Notch.pillHeight),
            "rest size \(m.restSize)"
        )

        let panel = m.panelSize
        try expect(panel.width == Tokens.Notch.cardWidth, "panel width \(panel.width)")
        try expect(panel.height == Tokens.Notch.cardMaxHeight, "panel height \(panel.height)")
        try expect(
            m.panelFrame == CGRect(
                x: 540,
                y: 900 - m.panelTopOffset - panel.height,
                width: panel.width,
                height: panel.height
            ),
            "panel frame \(m.panelFrame)"
        )
        try expect(m.panelFrame.maxY == 900 - m.panelTopOffset, "panel starts below the menu bar")

        let listening = try unwrap(m.shapeFrame(for: .listening, contentHeight: 0))
        try expect(
            listening == CGRect(
                x: (panel.width - Tokens.Notch.pillWidth) / 2,
                y: 0,
                width: Tokens.Notch.pillWidth,
                height: Tokens.Notch.pillHeight
            ),
            "listening pill \(listening)"
        )
        let acting = try unwrap(m.shapeFrame(for: .acting, contentHeight: 120))
        try expect(acting.minY == 0, "card must start at the panel's top")
        try expect(acting.width == Tokens.Notch.cardWidth, "card width \(acting.width)")
        try expect(acting.height == 120 + m.cardChromeHeight, "card height \(acting.height)")
        let confirm = NotchConfirm(id: "c1", text: "Send this message?")
        let capped = try unwrap(m.shapeFrame(for: .confirm(confirm), contentHeight: 5_000))
        try expect(capped.height == Tokens.Notch.cardMaxHeight, "capped height \(capped.height)")
    }

    private static func checkExternalDisplayGeometry() throws {
        let m = externalScreen
        try expect(!m.hasNotch, "external displays have no notch")
        try expect(m.surface == .pill, "external display must use the pill")
        try expect(m.menuBarHeight == 25, "menu bar height \(m.menuBarHeight)")
        try expect(m.panelTopOffset == 25 + Tokens.Spacing.s, "panel top offset \(m.panelTopOffset)")

        let panel = m.panelFrame
        try expect(panel.midX == 1470 + 960, "panel must centre on the external display: \(panel)")
        try expect(panel.maxY == m.screenFrame.maxY - m.panelTopOffset, "panel must start below the menu bar")
        try expect(panel.minX >= m.screenFrame.minX, "panel left of screen: \(panel)")
        try expect(panel.maxX <= m.screenFrame.maxX, "panel right of screen: \(panel)")

        let pill = try unwrap(m.shapeFrame(for: .listening, contentHeight: 0))
        try expect(
            pill == CGRect(
                x: (m.panelSize.width - Tokens.Notch.pillWidth) / 2,
                y: 0,
                width: Tokens.Notch.pillWidth,
                height: Tokens.Notch.pillHeight
            ),
            "external pill \(pill)"
        )

        // With the menu bar hidden, the pill still keeps a small gap from the top.
        let hiddenBar = NotchDisplayMetrics(
            frame: m.screenFrame,
            visibleFrame: m.screenFrame,
            auxiliaryTopLeft: .zero,
            auxiliaryTopRight: .zero,
            safeAreaTop: 0
        )
        try expect(hiddenBar.menuBarHeight == 0, "menu bar height \(hiddenBar.menuBarHeight)")
        try expect(hiddenBar.panelTopOffset == Tokens.Spacing.s, "top offset \(hiddenBar.panelTopOffset)")
        try expect(hiddenBar.surface == .pill, "auto-hidden menu bar must stay a pill")

        // A safe-area inset without unobscured auxiliary areas is a menu bar, not a notch.
        let safeAreaOnly = NotchDisplayMetrics(
            frame: m.screenFrame,
            visibleFrame: m.visibleFrame,
            auxiliaryTopLeft: .zero,
            auxiliaryTopRight: .zero,
            safeAreaTop: 25
        )
        try expect(!safeAreaOnly.hasNotch, "safe area alone must not read as a notch")
        try expect(safeAreaOnly.surface == .pill, "safe area alone must use the pill")
    }

    private static func checkGeometryClamping() throws {
        let narrow = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 320, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 320, height: 575),
            auxiliaryTopLeft: .zero,
            auxiliaryTopRight: .zero,
            safeAreaTop: 0
        )
        let expectedWidth = 320 - Tokens.Spacing.l * 2
        try expect(narrow.cardWidth == expectedWidth, "narrow card width \(narrow.cardWidth)")
        let panel = narrow.panelFrame
        try expect(panel.minX == Tokens.Spacing.l, "narrow panel x \(panel.minX)")
        try expect(panel.maxX == 320 - Tokens.Spacing.l, "narrow panel maxX \(panel.maxX)")
        let card = try unwrap(narrow.shapeFrame(for: .acting, contentHeight: 100))
        try expect(card.width == expectedWidth, "narrow shape width \(card.width)")
        try expect(card.height == 100 + narrow.cardChromeHeight, "narrow shape height \(card.height)")

        let short = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 300),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 275),
            auxiliaryTopLeft: .zero,
            auxiliaryTopRight: .zero,
            safeAreaTop: 0
        )
        let expectedMax = 300 - short.panelTopOffset - Tokens.Spacing.l
        try expect(short.cardMaxHeight == expectedMax, "short card ceiling \(short.cardMaxHeight)")
        try expect(short.panelFrame.minY == Tokens.Spacing.l, "short panel bottom \(short.panelFrame.minY)")
        let tall = try unwrap(short.shapeFrame(for: .speaking, contentHeight: 5_000))
        try expect(tall.height == expectedMax, "short shape height \(tall.height)")
        try expect(short.panelFrame.height == expectedMax, "short panel height \(short.panelFrame.height)")

        // A screen narrower than the notch still keeps the resting shape on screen.
        let tiny = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 180, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 180, height: 575),
            auxiliaryTopLeft: CGRect(x: 0, y: 568, width: 40, height: 32),
            auxiliaryTopRight: CGRect(x: 140, y: 568, width: 40, height: 32),
            safeAreaTop: 32
        )
        try expect(tiny.hasNotch, "tiny screen should keep its notch")
        try expect(tiny.cardWidth == 180 - Tokens.Spacing.l * 2, "tiny card width \(tiny.cardWidth)")
    }

    private static func checkScreenSelection() throws {
        try expect(NotchScreenSelection.select(hasNotch: [false, true], mainIndex: 0) == 1, "built-in notch wins")
        try expect(NotchScreenSelection.select(hasNotch: [false, true], mainIndex: 1) == 1, "main with notch")
        try expect(NotchScreenSelection.select(hasNotch: [true, true], mainIndex: 1) == 1, "main notch preferred")
        try expect(NotchScreenSelection.select(hasNotch: [true, false], mainIndex: 1) == 0, "first notch wins")
        try expect(NotchScreenSelection.select(hasNotch: [false, false], mainIndex: 1) == 1, "main fallback")
        try expect(NotchScreenSelection.select(hasNotch: [false, false], mainIndex: nil) == 0, "first screen fallback")
        try expect(NotchScreenSelection.select(hasNotch: [], mainIndex: 0) == nil, "no screens")
        try expect(NotchScreenSelection.select(hasNotch: [false], mainIndex: 4) == 0, "out-of-range main")
    }

    private static func checkTightPanelFrames() throws {
        // Notch card: the window top stays at the screen edge.
        let notchCard = try unwrap(notchedScreen.shapeFrame(for: .acting, contentHeight: 100))
        let notchTight = notchedScreen.tightPanelFrame(for: notchCard)
        try expect(notchTight.maxY == notchedScreen.screenFrame.maxY, "notch tight top \(notchTight)")
        try expect(notchTight.height == notchCard.height, "notch tight height \(notchTight.height)")
        try expect(notchTight.midX == 735, "notch tight centre \(notchTight.midX)")
        try expect(notchTight.minY >= notchedScreen.screenFrame.minY, "notch tight on screen")

        // Pill card: the window top is the pill's top, below the menu bar.
        let pillCard = try unwrap(plainScreen.shapeFrame(for: .acting, contentHeight: 120))
        let pillTight = plainScreen.tightPanelFrame(for: pillCard)
        try expect(
            pillTight.maxY == plainScreen.screenFrame.maxY - plainScreen.panelTopOffset,
            "pill tight top \(pillTight)"
        )
        try expect(pillTight.height == pillCard.height, "pill tight height \(pillTight.height)")
        try expect(pillTight.midX == 720, "pill tight centre \(pillTight.midX)")

        // A card narrower than the resting notch on a tiny screen stays centred.
        let tiny = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 180, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 180, height: 575),
            auxiliaryTopLeft: CGRect(x: 0, y: 568, width: 40, height: 32),
            auxiliaryTopRight: CGRect(x: 140, y: 568, width: 40, height: 32),
            safeAreaTop: 32
        )
        let card = try unwrap(tiny.shapeFrame(for: .confirm(NotchConfirm(id: "c", text: "?")), contentHeight: 40))
        let tight = tiny.tightPanelFrame(for: card)
        try expect(tight.minX >= tiny.screenFrame.minX, "tiny tight left \(tight.minX)")
        try expect(tight.maxX <= tiny.screenFrame.maxX, "tiny tight right \(tight.maxX)")
        try expect(tight.midX == tiny.centerX, "tiny tight centre \(tight.midX)")
    }

    // MARK: Panel and shape

    private static func checkPanelConfiguration() throws {
        try expect(
            NotchPanelDefaults.styleMask == [.borderless, .nonactivatingPanel],
            "style mask \(NotchPanelDefaults.styleMask)"
        )
        try expect(NotchPanelDefaults.level == .statusBar, "level \(NotchPanelDefaults.level.rawValue)")
        let behavior = NotchPanelDefaults.collectionBehavior
        try expect(behavior.contains(.canJoinAllSpaces), "missing canJoinAllSpaces")
        try expect(behavior.contains(.fullScreenAuxiliary), "missing fullScreenAuxiliary")
        try expect(behavior.contains(.stationary), "missing stationary")
        try expect(behavior.contains(.ignoresCycle), "missing ignoresCycle")
        try expect(NotchPanelDefaults.sharingType == NSWindow.SharingType.none, "sharingType must be none")
    }

    private static func checkShape() throws {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 40)
        let notched = NotchShape(style: .notched).path(in: rect)
        let pill = NotchShape(style: .pill).path(in: rect)

        try expect(
            abs(notched.boundingRect.width - rect.width) < 0.01
                && abs(notched.boundingRect.height - rect.height) < 0.01,
            "notched bounds \(notched.boundingRect)"
        )
        try expect(
            abs(pill.boundingRect.width - rect.width) < 0.01
                && abs(pill.boundingRect.height - rect.height) < 0.01,
            "pill bounds \(pill.boundingRect)"
        )
        try expect(notched.contains(CGPoint(x: 1, y: 1)), "notch top corner must be square")
        try expect(!pill.contains(CGPoint(x: 1, y: 1)), "pill top corner must be rounded")
        try expect(!notched.contains(CGPoint(x: 1, y: 39)), "notch bottom corner must be rounded")
        try expect(!pill.contains(CGPoint(x: 1, y: 39)), "pill bottom corner must be rounded")
    }

    // MARK: Model

    private static func checkModelStates() throws {
        let model = NotchModel()
        try expect(model.presentation == .idle, "initial presentation \(model.presentation)")

        model.state = .listening
        try expect(model.presentation == .listening, "listening")
        model.state = .thinking
        try expect(model.presentation == .thinking, "thinking")
        model.state = .acting
        try expect(model.presentation == .acting, "acting")
        model.state = .speaking
        try expect(model.presentation == .speaking, "speaking")

        var stopped = 0
        model.onStop = { stopped += 1 }
        model.requestStop()
        try expect(stopped == 1, "Stop should call onStop")

        model.request = "open Notes"
        model.route = "OpenAI"
        model.state = .idle
        try expect(model.presentation == .idle, "idle")
        try expect(model.steps.isEmpty && model.answer.isEmpty, "idle clears steps and answer")
        try expect(model.request.isEmpty && model.route.isEmpty, "idle clears request and route")
    }

    private static func checkStepStream() throws {
        let model = NotchModel()
        model.state = .acting

        // Each `step` event arrives as its own update, in order.
        model.steps = [NotchStep(id: "s1", label: "Open Notes", status: .running)]
        try expect(model.steps.count == 1 && model.steps[0].status == .running, "first step")
        model.steps = [NotchStep(id: "s1", label: "Open Notes", status: .done)]
        model.steps.append(NotchStep(id: "s2", label: "Write a haiku", status: .running))
        try expect(model.steps[0].status == .done, "first step done")
        try expect(model.steps[1].label == "Write a haiku", "second step label")
        model.steps[1].status = .failed
        try expect(model.steps[1].status == .failed, "failed step")
        try expect(model.presentation == .acting, "card stays open while acting")

        // `say` chunks append to the answer while speaking.
        model.state = .speaking
        try expect(model.presentation == .speaking, "speaking")
        try expect(model.answer.isEmpty, "answer starts empty")
        model.answer += "Small lines "
        try expect(model.answer == "Small lines ", "first chunk")
        model.answer += "on the page."
        try expect(model.answer == "Small lines on the page.", "second chunk")
        try expect(model.steps.count == 2, "steps stay while the answer streams")
    }

    private static func checkConfirmAllow() async throws {
        let model = NotchModel()
        model.state = .acting
        let task = Task { @MainActor in
            await model.requestConfirm(id: "c1", text: "Send it?", target: .element("#4"))
        }
        try await waitForPending(model, id: "c1")
        try expect(
            model.presentation == .confirm(NotchConfirm(id: "c1", text: "Send it?", target: .element("#4"))),
            "confirm presentation \(model.presentation)"
        )
        model.resolveConfirm(allow: true)
        let answer = await task.value
        try expect(answer, "Allow must resolve true")
        try expect(model.pendingConfirm == nil, "confirm cleared")
        try expect(model.presentation == .acting, "state resumes after confirm")
    }

    private static func checkConfirmDeny() async throws {
        let model = NotchModel()
        model.state = .acting
        let task = Task { @MainActor in
            await model.requestConfirm(id: "c2", text: "Delete it?", target: nil)
        }
        try await waitForPending(model, id: "c2")
        model.resolveConfirm(allow: false)
        let answer = await task.value
        try expect(!answer, "Deny must resolve false")
        try expect(model.pendingConfirm == nil, "confirm cleared")
    }

    private static func checkConfirmIdleDenies() async throws {
        let model = NotchModel()
        model.state = .acting
        let task = Task { @MainActor in
            await model.requestConfirm(id: "c3", text: "Send it?", target: nil)
        }
        try await waitForPending(model, id: "c3")
        model.state = .idle
        let answer = await task.value
        try expect(!answer, "ending the session must deny a pending confirm")
        try expect(model.pendingConfirm == nil, "confirm cleared on idle")
    }

    private static func checkConfirmSupersede() async throws {
        let model = NotchModel()
        model.state = .acting
        let first = Task { @MainActor in
            await model.requestConfirm(id: "c4", text: "First?", target: nil)
        }
        try await waitForPending(model, id: "c4")
        let second = Task { @MainActor in
            await model.requestConfirm(id: "c5", text: "Second?", target: nil)
        }
        try await waitForPending(model, id: "c5")
        let firstAnswer = await first.value
        try expect(!firstAnswer, "a superseded confirm must deny")
        try expect(model.pendingConfirm?.id == "c5", "second confirm should be pending")
        model.resolveConfirm(allow: true)
        let secondAnswer = await second.value
        try expect(secondAnswer, "second confirm should resolve true")
    }

    private static func waitForPending(_ model: NotchModel, id: String) async throws {
        for _ in 0..<200 {
            if model.pendingConfirm?.id == id { return }
            await Task.yield()
        }
        throw CheckFailure("confirm \(id) never became pending")
    }

    // MARK: Render surfaces

    private static func registerRenderSurfaces(in registry: CheckRegistry) -> Set<String> {
        var names: Set<String> = []
        let variants: [(String, NotchDisplayMetrics)] = [
            ("notch", notchedScreen),
            ("pill", plainScreen),
        ]
        for (variant, metrics) in variants {
            let surfaces: [(String, NotchPresentation, [NotchStep], String, String, String)] = [
                ("idle", .idle, [], "", "", ""),
                ("listening", .listening, [], "", "", ""),
                ("thinking", .thinking, [], "", "", ""),
                ("acting", .acting, actingSteps, "", request, route),
                ("speaking", .speaking, actingSteps, answer, request, route),
                ("confirm", .confirm(confirm), [], "", "", ""),
            ]
            for (state, presentation, steps, answer, request, route) in surfaces {
                let name = "\(variant)-\(state)"
                names.insert(name)
                registry.addSurface(name) {
                    renderCanvas(
                        metrics: metrics,
                        presentation: presentation,
                        steps: steps,
                        answer: answer,
                        request: request,
                        route: route
                    )
                }
            }
        }
        return names
    }

    private static func registerAccessibilitySurfaces(in registry: CheckRegistry) {
        registry.addSurface("notch-listening-reduce-motion") {
            renderCanvas(
                metrics: notchedScreen,
                presentation: .listening,
                steps: [],
                answer: "",
                request: "",
                route: "",
                reduceMotion: true
            )
        }
        registry.addSurface("notch-acting-increased-contrast") {
            renderCanvas(
                metrics: notchedScreen,
                presentation: .acting,
                steps: actingSteps,
                answer: "",
                request: request,
                route: route,
                contrast: .increased
            )
        }
        registry.addSurface("pill-thinking-reduce-motion") {
            renderCanvas(
                metrics: plainScreen,
                presentation: .thinking,
                steps: [],
                answer: "",
                request: "",
                route: "",
                reduceMotion: true
            )
        }
        registry.addSurface("pill-acting-reduce-transparency") {
            renderCanvas(
                metrics: plainScreen,
                presentation: .acting,
                steps: actingSteps,
                answer: "",
                request: request,
                route: route,
                reduceTransparency: true
            )
        }
    }

    /// A window-background stand-in behind the notch so light and dark captures
    /// show the black shape and glass pill against something.
    private static func renderCanvas(
        metrics: NotchDisplayMetrics,
        presentation: NotchPresentation,
        steps: [NotchStep],
        answer: String,
        request: String,
        route: String,
        reduceMotion: Bool = false,
        contrast: ColorSchemeContrast = .standard,
        reduceTransparency: Bool = false
    ) -> AnyView {
        AnyView(
            ZStack(alignment: .top) {
                Rectangle()
                    .fill(Color(nsColor: .windowBackgroundColor))
                NotchView(
                    metrics: metrics,
                    presentation: presentation,
                    steps: steps,
                    answer: answer,
                    request: request,
                    route: route,
                    contrastOverride: contrast == .increased ? .increased : nil,
                    reduceMotionOverride: reduceMotion ? true : nil,
                    reduceTransparencyOverride: reduceTransparency ? true : nil
                )
                .padding(.top, metrics.panelTopOffset)
                .environment(\.notchPreviewMaterial, true)
            }
        )
    }
}

private func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}

private func unwrap<T>(_ value: T?) throws -> T {
    guard let value else {
        throw CheckFailure("expected a value")
    }
    return value
}
