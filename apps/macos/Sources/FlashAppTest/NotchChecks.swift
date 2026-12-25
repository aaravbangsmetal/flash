import AppKit
import Design
import Foundation
import Notch
import Overlay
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
        registry.add("notch.shape.scaling") { try checkShapeScaling() }
        registry.add("notch.plan") { try checkSurfacePlan() }
        registry.add("notch.symbols") { try checkSymbols() }
        registry.add("notch.motion") { try checkMotion() }
        registry.add("notch.level-bars") { try checkLevelBars() }
        registry.add("notch.confirm.placement") { try checkConfirmPlacement() }
        registry.add("notch.confirm.at-target-model") { try await checkConfirmAtTargetModel() }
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

        let compact = m.compactSize
        try expect(compact == CGSize(width: 179 + Tokens.Notch.sideWidth * 2, height: 32), "compact size \(compact)")
        try expect(m.baseSize == CGSize(width: 179, height: 32), "base is the hardware notch")
        let grow = Tokens.Notch.hoverGrow
        try expect(m.panelSize == CGSize(width: 360 + grow * 2, height: 420 + grow), "panel size \(m.panelSize)")
        try expect(
            m.panelFrame == CGRect(x: 555 - grow, y: 536 - grow, width: 360 + grow * 2, height: 420 + grow),
            "panel frame \(m.panelFrame)"
        )
        try expect(m.panelFrame.maxY == m.screenFrame.maxY, "panel must sit at the top edge")
        try expect(m.panelFrame.midX == m.screenFrame.minX + m.centerX, "panel must centre on the notch")

        let listening = try unwrap(m.shapeFrame(for: .compact, contentHeight: 0))
        try expect(
            listening == CGRect(x: (m.panelSize.width - compact.width) / 2, y: 0, width: compact.width, height: 32),
            "compact frame \(listening)"
        )
        let closed = try unwrap(m.shapeFrame(for: .closed, contentHeight: 0))
        try expect(closed.size == CGSize(width: 179, height: 32), "closed is exactly the hardware notch: \(closed)")
        try expect(closed.midX == m.panelSize.width / 2, "closed shape centres on the notch")

        let acting = try unwrap(m.shapeFrame(for: .expanded, contentHeight: 100))
        try expect(acting.width == 360, "acting width \(acting.width)")
        try expect(acting.minX == grow, "card spans the panel inside the hover margin")
        try expect(acting.minY == 0, "card must start at the top edge")
        try expect(acting.height == 100 + m.cardChromeHeight, "acting height \(acting.height)")

        let capped = try unwrap(m.shapeFrame(for: .expanded, contentHeight: 5_000))
        try expect(capped.height == Tokens.Notch.cardMaxHeight, "capped height \(capped.height)")

        // Content stays inside the band and the card's shoulders.
        try expect(m.bandHeight == 32, "band is the hardware height")
        try expect(m.compactShoulder > 0 && m.compactShoulder < Tokens.Notch.sideWidth, "compact shoulder")
        try expect(m.slotWidth == Tokens.Notch.sideWidth - m.compactShoulder, "slot width \(m.slotWidth)")
        try expect(m.slotWidth >= barsWidth, "the level bars fit beside the notch: \(m.slotWidth)")
        try expect(m.cardHorizontalPadding == Tokens.Spacing.l + m.cardShoulder, "card padding clears the shoulders")

        // The hardware band and padding leave a content ceiling below the card cap.
        let expectedContent = Tokens.Notch.cardMaxHeight
            - m.bandHeight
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
            m.compactSize == CGSize(width: Tokens.Notch.pillWidth, height: Tokens.Notch.pillHeight),
            "compact size \(m.compactSize)"
        )
        try expect(m.closedSize == nil && m.shapeFrame(for: .closed, contentHeight: 0) == nil, "the pill hides when closed")

        let panel = m.panelSize
        try expect(panel.width == Tokens.Notch.cardWidth + Tokens.Notch.hoverGrow * 2, "panel width \(panel.width)")
        try expect(panel.height == Tokens.Notch.cardMaxHeight + Tokens.Notch.hoverGrow, "panel height \(panel.height)")
        try expect(
            m.panelFrame == CGRect(
                x: 540 - Tokens.Notch.hoverGrow,
                y: 900 - m.panelTopOffset - panel.height,
                width: panel.width,
                height: panel.height
            ),
            "panel frame \(m.panelFrame)"
        )
        try expect(m.panelFrame.maxY == 900 - m.panelTopOffset, "panel starts below the menu bar")

        let listening = try unwrap(m.shapeFrame(for: .compact, contentHeight: 0))
        try expect(
            listening == CGRect(
                x: (panel.width - Tokens.Notch.pillWidth) / 2,
                y: 0,
                width: Tokens.Notch.pillWidth,
                height: Tokens.Notch.pillHeight
            ),
            "listening pill \(listening)"
        )
        let acting = try unwrap(m.shapeFrame(for: .expanded, contentHeight: 120))
        try expect(acting.minY == 0, "card must start at the panel's top")
        try expect(acting.width == Tokens.Notch.cardWidth, "card width \(acting.width)")
        try expect(acting.height == 120 + m.cardChromeHeight, "card height \(acting.height)")
        let capped = try unwrap(m.shapeFrame(for: .expanded, contentHeight: 5_000))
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

        let pill = try unwrap(m.shapeFrame(for: .compact, contentHeight: 0))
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
        try expect(panel.minX == Tokens.Spacing.l - Tokens.Notch.hoverGrow, "narrow panel x \(panel.minX)")
        try expect(panel.maxX == 320 - Tokens.Spacing.l + Tokens.Notch.hoverGrow, "narrow panel maxX \(panel.maxX)")
        let card = try unwrap(narrow.shapeFrame(for: .expanded, contentHeight: 100))
        try expect(card.width == expectedWidth, "narrow shape width \(card.width)")
        try expect(card.height == 100 + narrow.cardChromeHeight, "narrow shape height \(card.height)")

        let short = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 300),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 275),
            auxiliaryTopLeft: .zero,
            auxiliaryTopRight: .zero,
            safeAreaTop: 0
        )
        let expectedMax = 300 - short.panelTopOffset - Tokens.Spacing.l - Tokens.Notch.hoverGrow
        try expect(short.cardMaxHeight == expectedMax, "short card ceiling \(short.cardMaxHeight)")
        try expect(short.panelFrame.minY == Tokens.Spacing.l, "short panel bottom \(short.panelFrame.minY)")
        let tall = try unwrap(short.shapeFrame(for: .expanded, contentHeight: 5_000))
        try expect(tall.height == expectedMax, "short shape height \(tall.height)")
        try expect(
            short.panelFrame.height == expectedMax + Tokens.Notch.hoverGrow,
            "short panel height \(short.panelFrame.height)"
        )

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
        let grow = Tokens.Notch.hoverGrow
        let notchCard = try unwrap(notchedScreen.shapeFrame(for: .expanded, contentHeight: 100))
        let notchTight = notchedScreen.tightPanelFrame(for: notchCard)
        try expect(notchTight.maxY == notchedScreen.screenFrame.maxY, "notch tight top \(notchTight)")
        try expect(notchTight.height == notchCard.height + grow, "notch tight height \(notchTight.height)")
        try expect(notchTight.width == notchCard.width + grow * 2, "notch tight holds the hover growth")
        try expect(notchTight.midX == 735, "notch tight centre \(notchTight.midX)")
        try expect(notchTight.minY >= notchedScreen.screenFrame.minY, "notch tight on screen")

        // Pill card: the window top is the pill's top, below the menu bar.
        let pillCard = try unwrap(plainScreen.shapeFrame(for: .expanded, contentHeight: 120))
        let pillTight = plainScreen.tightPanelFrame(for: pillCard)
        try expect(
            pillTight.maxY == plainScreen.screenFrame.maxY - plainScreen.panelTopOffset,
            "pill tight top \(pillTight)"
        )
        try expect(pillTight.height == pillCard.height + grow, "pill tight height \(pillTight.height)")
        try expect(pillTight.midX == 720, "pill tight centre \(pillTight.midX)")

        // A card narrower than the resting notch on a tiny screen stays centred.
        let tiny = NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 180, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 180, height: 575),
            auxiliaryTopLeft: CGRect(x: 0, y: 568, width: 40, height: 32),
            auxiliaryTopRight: CGRect(x: 140, y: 568, width: 40, height: 32),
            safeAreaTop: 32
        )
        let card = try unwrap(tiny.shapeFrame(for: .expanded, contentHeight: 40))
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
        let base = CGSize(width: 120, height: 32)
        let rect = CGRect(x: 0, y: 0, width: 200, height: 40)
        let notched = NotchShape(style: .notched, base: base).path(in: rect)
        let pill = NotchShape(style: .pill, base: base).path(in: rect)
        let geometry = NotchShapeGeometry(style: .notched, rect: rect, base: base)
        let ear = geometry.shoulder

        try expect(ear > 0, "an open shape has shoulders")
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
        // The top edge runs the full width and the shoulder curves concavely
        // down into the body, meeting its side tangentially.
        try expect(notched.contains(CGPoint(x: ear / 4, y: 0.05)), "shoulder must reach the top edge")
        try expect(!notched.contains(CGPoint(x: ear / 4, y: ear / 2)), "shoulder must be concave")
        try expect(notched.contains(CGPoint(x: ear + 1, y: 1)), "body top corner must be square")
        try expect(notched.contains(CGPoint(x: ear + 0.5, y: ear + 1)), "body side starts at the shoulder's end")
        try expect(!notched.contains(CGPoint(x: ear - 0.5, y: ear + 1)), "nothing outside the body below the shoulder")
        try expect(notched.contains(CGPoint(x: rect.maxX - ear / 4, y: 0.05)), "right shoulder reaches the top edge")
        try expect(!notched.contains(CGPoint(x: rect.maxX - ear / 4, y: ear / 2)), "right shoulder is concave")
        try expect(!notched.contains(CGPoint(x: ear + 1, y: 39)), "notch bottom corner must be rounded")
        try expect(notched.contains(CGPoint(x: rect.midX, y: 39)), "notch bottom edge is filled")
        try expect(!pill.contains(CGPoint(x: 1, y: 1)), "pill top corner must be rounded")
        try expect(!pill.contains(CGPoint(x: 1, y: 39)), "pill bottom corner must be rounded")

        // Closed: exactly the base, with no shoulder, so the shape never
        // spills past the hardware notch.
        let closedRect = CGRect(origin: .zero, size: base)
        let closedGeometry = NotchShapeGeometry(style: .notched, rect: closedRect, base: base)
        try expect(closedGeometry.shoulder == 0, "closed shape has no shoulder")
        try expect(closedGeometry.body == closedRect, "closed body is the hardware notch")
        try expect(closedGeometry.bottomRadius == Tokens.Notch.closedCornerRadius, "closed corners")
        let closed = NotchShape(style: .notched, base: base).path(in: closedRect)
        try expect(closed.contains(CGPoint(x: 0.5, y: 0.5)), "closed notch has square top corners")
        try expect(!closed.contains(CGPoint(x: 0.5, y: 31.5)), "closed notch has rounded bottom corners")

        // Radii clamp so shoulders and corners never cross on tiny or odd rects.
        let tiny = NotchShapeGeometry(
            style: .notched,
            rect: CGRect(x: 0, y: 0, width: 40, height: 6),
            base: CGSize(width: 0, height: 0)
        )
        try expect(tiny.shoulder == 3, "shoulder clamps to half the height: \(tiny.shoulder)")
        try expect(tiny.body.width == 34, "body keeps a positive width: \(tiny.body)")
        try expect(tiny.bottomRadius == 3, "corner clamps below the shoulder: \(tiny.bottomRadius)")
        let capsule = NotchShapeGeometry(style: .pill, rect: rect, base: CGSize(width: 140, height: 40))
        try expect(capsule.shoulder == 0 && capsule.topRadius == 20, "resting pill is a capsule")
    }

    /// Shoulders and corners are functions of the shape's size, so they grow
    /// with it continuously from the closed notch to the tallest card.
    private static func checkShapeScaling() throws {
        let m = notchedScreen
        let base = m.baseSize
        var lastShoulder: CGFloat = -1
        var lastCorner: CGFloat = -1
        for step in 0...20 {
            let t = CGFloat(step) / 20
            let size = CGSize(
                width: base.width + (m.cardWidth - base.width) * t,
                height: base.height + (m.cardMaxHeight - base.height) * t
            )
            let g = NotchShapeGeometry(style: .notched, rect: CGRect(origin: .zero, size: size), base: base)
            try expect(g.shoulder >= lastShoulder, "shoulder grows with the shape at \(t)")
            try expect(g.bottomRadius >= lastCorner, "corner grows with the shape at \(t)")
            lastShoulder = g.shoulder
            lastCorner = g.bottomRadius
        }
        try expect(lastShoulder == Tokens.Notch.shoulderRadiusMax, "card shoulder \(lastShoulder)")
        try expect(lastCorner == Tokens.Notch.cornerRadiusMax, "card corner \(lastCorner)")

        let compact = NotchShapeGeometry(
            style: .notched,
            rect: CGRect(origin: .zero, size: m.compactSize),
            base: base
        )
        try expect(
            compact.shoulder == Tokens.Notch.sideWidth * Tokens.Notch.shoulderGrowth,
            "compact shoulder \(compact.shoulder)"
        )
        try expect(compact.bottomRadius == Tokens.Notch.closedCornerRadius, "compact keeps the notch's corners")

        let plain = plainScreen
        let rest = NotchShapeGeometry(
            style: .pill,
            rect: CGRect(origin: .zero, size: plain.compactSize),
            base: plain.baseSize
        )
        try expect(rest.topRadius == Tokens.Notch.pillHeight / 2, "resting pill is a capsule")
        let card = NotchShapeGeometry(
            style: .pill,
            rect: CGRect(x: 0, y: 0, width: plain.cardWidth, height: 200),
            base: plain.baseSize
        )
        try expect(card.topRadius == Tokens.Notch.cornerRadiusMax, "pill card corners \(card.topRadius)")
    }

    // MARK: Plan, motion and levels

    private static var barsWidth: CGFloat {
        let count = CGFloat(Tokens.Notch.levelBarCount)
        return count * Tokens.Notch.levelBarWidth + (count - 1) * Tokens.Notch.levelBarSpacing
    }

    /// The shape drops below the notch only when there is text to show.
    private static func checkSurfacePlan() throws {
        func plan(
            _ presentation: NotchPresentation,
            request: String = "",
            steps: [NotchStep] = [],
            answer: String = ""
        ) -> NotchSurfacePlan {
            NotchSurfacePlan(presentation: presentation, request: request, steps: steps, answer: answer)
        }
        try expect(plan(.idle).mode == .closed, "idle is closed")
        try expect(plan(.idle, request: "x").mode == .closed, "idle stays closed")

        let listening = plan(.listening)
        try expect(listening.mode == .compact, "listening without words is compact")
        try expect(listening.indicator == .listening && listening.accessory == .levels, "listening shows levels")
        try expect(!listening.isInteractive, "compact stays click-through")
        let transcript = plan(.listening, request: "open")
        try expect(transcript.mode == .expanded && transcript.section == .request, "your words drop the card")
        try expect(!transcript.isInteractive, "the live transcript stays click-through")

        try expect(plan(.thinking).mode == .compact, "thinking without a request is compact")
        try expect(plan(.thinking).accessory == .progress, "thinking shows progress")
        try expect(plan(.acting).mode == .compact, "working with nothing to show is compact")
        try expect(plan(.acting).accessory == .progress, "working shows progress")
        let acting = plan(.acting, steps: actingSteps)
        try expect(acting.mode == .expanded && acting.section == .steps, "steps open the card")
        try expect(acting.isInteractive, "the step card takes Stop")
        try expect(acting.accessory == .none, "running steps carry the activity, not the band")

        try expect(plan(.speaking).mode == .compact, "speaking with no text is compact")
        try expect(plan(.speaking).accessory == .levels, "speaking shows Flash's own level")
        let speaking = plan(.speaking, answer: answer)
        try expect(speaking.mode == .expanded && speaking.section == .answer, "an answer opens the card")
        try expect(speaking.isInteractive, "the answer can be scrolled and selected")

        let asking = plan(.confirm(confirm))
        try expect(asking.mode == .expanded && asking.section == .confirm, "confirm is always open")
        try expect(asking.isInteractive && asking.indicator == nil, "confirm takes Deny and Allow")

        try expect(NotchSurfaceMode.closed < .compact && NotchSurfaceMode.compact < .expanded, "modes are ordered")
    }

    /// Every indicator and status glyph is a real SF Symbol on this system,
    /// and none of them is the retired sparkle.
    private static func checkSymbols() throws {
        let names = NotchIndicator.allCases.map(\.symbol)
            + ["progress.indicator", "checkmark", "xmark", "stop.fill", "exclamationmark.shield.fill"]
        for name in names {
            try expect(
                NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil,
                "missing SF Symbol \(name)"
            )
            try expect(!name.contains("sparkle"), "no sparkle glyph: \(name)")
        }
    }

    /// Opening overshoots slightly and settles; closing is critically damped
    /// and never passes its target; content leads out and follows in.
    private static func checkMotion() throws {
        let open = NotchMotion.openSpring
        let close = NotchMotion.closeSpring
        let samples = stride(from: 0.0, through: 1.5, by: 0.005)
        let openPeak = samples.map { NotchMotion.progress(open, at: $0) }.max() ?? 0
        try expect(openPeak > 1.005 && openPeak < 1.05, "open spring overshoots slightly: \(openPeak)")
        try expect(abs(NotchMotion.progress(open, at: 1.5) - 1) < 0.005, "open spring settles")

        var last = 0.0
        for time in samples {
            let value = NotchMotion.progress(close, at: time)
            try expect(value <= 1.0001, "close spring never overshoots: \(value) at \(time)")
            try expect(value >= last - 0.0001, "close spring is monotonic at \(time)")
            last = value
        }
        try expect(abs(last - 1) < 0.005, "close spring settles: \(last)")
        try expect(close.settlingDuration < open.settlingDuration, "closing is crisper than opening")

        try expect(NotchMotion.spring(from: .closed, to: .compact) == open, "opening uses the open spring")
        try expect(NotchMotion.spring(from: .compact, to: .expanded) == open, "dropping uses the open spring")
        try expect(NotchMotion.spring(from: .expanded, to: .closed) == close, "closing uses the close spring")
        try expect(NotchMotion.spring(from: .expanded, to: .expanded) == NotchMotion.resizeSpring, "resize spring")

        try expect(NotchMotion.enteringPhase(at: 0) == 0, "content waits for the shape")
        try expect(NotchMotion.enteringPhase(at: Tokens.Notch.contentDelay) == 0, "content starts after the delay")
        let entered = NotchMotion.enteringPhase(at: Tokens.Notch.contentDelay + Tokens.Notch.contentFade)
        try expect(abs(entered - 1) < 0.0001, "content settles after its fade")
        try expect(NotchMotion.leavingPhase(at: 0) == 1, "leaving content starts visible")
        try expect(NotchMotion.leavingPhase(at: Tokens.Notch.contentFadeOut) == 0, "leaving content is gone")
        try expect(
            Tokens.Notch.contentFadeOut < Tokens.Notch.closeDuration,
            "content leaves before the shape closes"
        )
        try expect(Tokens.Notch.closeHold >= Tokens.Notch.closeDuration, "the panel outlives the close")
    }

    /// The bars are a rolling history of the measured level: silence is flat,
    /// and a single loud sample moves through the bars one per publish.
    private static func checkLevelBars() throws {
        let count = Tokens.Notch.levelBarCount
        let flat = Tokens.Notch.levelBarWidth
        let top = Tokens.Notch.levelBarHeight

        var history = LevelHistory()
        try expect(history.samples == Array(repeating: 0, count: count), "starts silent")
        try expect(LevelHistory.barHeights(history.samples) == Array(repeating: flat, count: count), "silence is flat")

        for _ in 0..<(count * 2) {
            history.push(0)
        }
        try expect(history.isSilent, "zero levels stay silent")
        try expect(LevelHistory.barHeights(history.samples) == Array(repeating: flat, count: count), "zero is flat")

        // A step: one loud publish, then quiet ones. It walks outward from the
        // notch one bar per publish, and every other bar stays flat.
        history.push(1)
        for index in 0..<count {
            let heights = LevelHistory.barHeights(history.samples)
            for bar in 0..<count {
                let expected = bar == index ? top : flat
                try expect(heights[bar] == expected, "step at publish \(index): bar \(bar) is \(heights[bar])")
            }
            history.push(0)
        }
        try expect(history.isSilent, "the step scrolls out")

        // A held level fills the bars in order, newest first.
        var held = LevelHistory()
        held.push(0.5)
        held.push(0.5)
        let heights = LevelHistory.barHeights(held.samples)
        try expect(heights[0] == heights[1] && heights[1] > heights[2], "held level fills from the notch")
        try expect(heights[0] == flat + (top - flat) * 0.5, "levels map linearly: \(heights[0])")

        // No audio is flat at once; bad input never escapes 0...1.
        held.push(nil)
        try expect(held.isSilent, "nil drops to silence at once")
        held.push(.nan)
        held.push(7)
        held.push(-3)
        try expect(held.samples.allSatisfy { (0...1).contains($0) }, "levels clamp: \(held.samples)")
        try expect(held.samples[1] == 1 && held.samples[2] == 0, "clamped values: \(held.samples)")

        // The model pushes on every publish, even of an equal value.
        let model = NotchModel()
        model.voiceLevel = 0.4
        model.voiceLevel = 0.4
        try expect(model.levelHistory.samples[0] == 0.4 && model.levelHistory.samples[1] == 0.4, "each publish samples")
        model.voiceLevel = nil
        try expect(model.levelHistory.isSilent, "no audio is flat")
        model.state = .listening
        model.voiceLevel = 0.9
        model.state = .idle
        try expect(model.levelHistory.isSilent && model.voiceLevel == nil, "idle clears the level")
    }

    // MARK: Confirm at the target

    private static let mainDisplay = ConfirmScreen(
        frame: CGRect(x: 0, y: 0, width: 1470, height: 956),
        visibleFrame: CGRect(x: 0, y: 33, width: 1470, height: 844)
    )
    private static let rightDisplay = ConfirmScreen(
        frame: CGRect(x: 1470, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1470, y: 25, width: 1920, height: 1055)
    )

    private static func checkConfirmPlacement() throws {
        let card = CGSize(width: Tokens.Confirm.cardWidth, height: 120)
        let screens = [mainDisplay, rightDisplay]
        let gap = Tokens.Confirm.targetGap
        let inset = Tokens.Confirm.screenInset

        let middle = try unwrap(ConfirmPlacement.frame(target: CGPoint(x: 600, y: 400), cardSize: card, screens: screens))
        try expect(middle.minY == 400 + gap, "card sits below the cursor: \(middle)")
        try expect(middle.minX == 600 - Tokens.Spacing.l, "card lines up with the tip: \(middle)")
        try expect(middle.size == card, "card keeps its measured size")
        try expect(!middle.contains(CGPoint(x: 600, y: 400)), "card never covers the target")

        let low = try unwrap(ConfirmPlacement.frame(target: CGPoint(x: 600, y: 860), cardSize: card, screens: screens))
        try expect(low.maxY == 860 - gap, "card flips above near the bottom: \(low)")

        let right = try unwrap(ConfirmPlacement.frame(target: CGPoint(x: 1460, y: 300), cardSize: card, screens: screens))
        try expect(right.maxX == mainDisplay.frame.maxX - inset, "card clamps at the right edge: \(right)")

        let left = try unwrap(ConfirmPlacement.frame(target: CGPoint(x: 2, y: 300), cardSize: card, screens: screens))
        try expect(left.minX == inset, "card clamps at the left edge: \(left)")

        let top = try unwrap(ConfirmPlacement.frame(target: CGPoint(x: 700, y: 5), cardSize: card, screens: screens))
        try expect(top.minY >= mainDisplay.visibleFrame.minY + inset, "card stays below the menu bar: \(top)")

        let external = try unwrap(ConfirmPlacement.frame(target: CGPoint(x: 2000, y: 500), cardSize: card, screens: screens))
        try expect(rightDisplay.visibleFrame.contains(external), "card stays on the target's display: \(external)")

        try expect(
            ConfirmPlacement.frame(target: CGPoint(x: -50, y: 500), cardSize: card, screens: screens) == nil,
            "an off-screen target falls back to the notch"
        )
        try expect(
            ConfirmPlacement.frame(target: CGPoint(x: CGFloat.nan, y: 500), cardSize: card, screens: screens) == nil,
            "a bad target falls back to the notch"
        )
        try expect(
            ConfirmPlacement.frame(
                target: CGPoint(x: 600, y: 400),
                cardSize: CGSize(width: 2_000, height: 120),
                screens: screens
            ) == nil,
            "a card that can't fit falls back to the notch"
        )

        // AppKit conversion round trip for the panel frame.
        let appKit = ConfirmPlacement.appKitFrame(topLeft: middle, primaryHeight: 956)
        try expect(
            ConfirmPlacement.topLeftFrame(appKit: appKit, primaryHeight: 956) == middle,
            "frame converts to AppKit and back"
        )
    }

    private static func checkConfirmAtTargetModel() async throws {
        let model = NotchModel()
        model.state = .acting
        let answer = Task { @MainActor in
            await model.requestConfirm(
                id: "t1",
                text: "Send this message?",
                target: .point(CGPoint(x: 10, y: 10)),
                atTarget: true
            )
        }
        try await waitForPending(model, id: "t1")
        try expect(model.confirmAtTarget, "confirm is shown at the target")
        try expect(model.presentation == .acting, "notch keeps the current state while the card asks")
        model.resolveConfirm(allow: true)
        let allowed = await answer.value
        try expect(allowed, "allow resolves true")
        try expect(!model.confirmAtTarget, "flag clears once answered")

        let fallback = Task { @MainActor in
            await model.requestConfirm(id: "t2", text: "Delete?", target: nil)
        }
        try await waitForPending(model, id: "t2")
        try expect(!model.confirmAtTarget, "no target asks in the notch")
        if case .confirm(let shown) = model.presentation {
            try expect(shown.id == "t2", "notch shows the fallback question")
        } else {
            throw CheckFailure("notch should show the confirm card: \(model.presentation)")
        }
        model.resolveConfirm(allow: false)
        let denied = await fallback.value
        try expect(!denied, "deny resolves false")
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
            let surfaces: [(String, NotchPresentation, [NotchStep], String, String, LevelHistory)] = [
                ("idle", .idle, [], "", "", .silent),
                ("listening", .listening, [], "", "", speechLevels),
                ("listening-silent", .listening, [], "", "", .silent),
                ("listening-transcript", .listening, [], "", request, speechLevels),
                ("thinking", .thinking, [], "", "", .silent),
                ("working", .acting, [], "", "", .silent),
                ("acting", .acting, actingSteps, "", request, .silent),
                ("speaking", .speaking, actingSteps, answer, request, speechLevels),
                ("confirm", .confirm(confirm), [], "", "", .silent),
            ]
            for (state, presentation, steps, answer, request, levels) in surfaces {
                let name = "\(variant)-\(state)"
                names.insert(name)
                let plan = NotchSurfacePlan(presentation: presentation, request: request, steps: steps, answer: answer)
                registry.addSurface(name, size: canvasSize(for: plan.mode)) {
                    renderCanvas(
                        metrics: metrics,
                        presentation: presentation,
                        steps: steps,
                        answer: answer,
                        request: request,
                        levels: levels
                    )
                }
            }
        }
        registerMotionStrips(in: registry)
        return names
    }

    /// A short canvas for the closed and compact states, so the captures
    /// show the notch at a readable size; the card states get the tall one.
    private static func canvasSize(for mode: NotchSurfaceMode) -> CGSize {
        let width = Tokens.Notch.cardWidth + Tokens.Spacing.xl * 2
        switch mode {
        case .closed, .compact:
            return CGSize(width: width, height: Tokens.Notch.pillHeight * 3)
        case .expanded:
            return CGSize(width: width, height: Tokens.Notch.cardMaxHeight * 0.6)
        }
    }

    /// A recorded-looking level history: a syllable rising and falling,
    /// newest next to the notch.
    private static var speechLevels: LevelHistory {
        var levels = LevelHistory()
        for level in [0.15, 0.55, 0.9, 0.7, 0.35] {
            levels.push(level)
        }
        return levels
    }

    // MARK: Motion strips

    private enum StripTransition: String, CaseIterable {
        case open
        case morph
        case close
    }

    private static let stripCellWidth: CGFloat = 400
    private static let stripColumns = 4

    /// Frames of the open, morph and close motion, sampled from the same
    /// springs and content timing the live view uses (`NotchMotion`).
    private static func registerMotionStrips(in registry: CheckRegistry) {
        for transition in StripTransition.allCases {
            let times = stripTimes(transition)
            let rows = CGFloat((times.count + stripColumns - 1) / stripColumns)
            let size = CGSize(
                width: stripCellWidth * CGFloat(stripColumns),
                height: stripCellHeight(transition) * rows
            )
            registry.addSurface("notch-motion-\(transition.rawValue)", size: size) {
                motionStrip(transition, times: times)
            }
        }
    }

    private static func stripTimes(_ transition: StripTransition) -> [TimeInterval] {
        switch transition {
        case .open, .morph:
            return [0, 0.04, 0.08, 0.12, 0.18, 0.26, 0.36, 0.6]
        case .close:
            return [0, 0.03, 0.06, 0.09, 0.13, 0.18, 0.24, 0.4]
        }
    }

    private static func stripCellHeight(_ transition: StripTransition) -> CGFloat {
        switch transition {
        case .open:
            return 96
        case .morph, .close:
            return 236
        }
    }

    private static func stripSample(_ transition: StripTransition, at time: TimeInterval) -> NotchMotionSample {
        let m = notchedScreen
        switch transition {
        case .open:
            return NotchMotionSample(
                other: m.closedSize ?? .zero,
                progress: NotchMotion.progress(NotchMotion.spring(from: .closed, to: .compact), at: time),
                entering: true,
                bandPhase: NotchMotion.enteringPhase(at: time),
                bodyPhase: 1
            )
        case .morph:
            return NotchMotionSample(
                other: m.compactSize,
                progress: NotchMotion.progress(NotchMotion.spring(from: .compact, to: .expanded), at: time),
                entering: true,
                bandPhase: 1,
                bodyPhase: NotchMotion.enteringPhase(at: time)
            )
        case .close:
            let leaving = NotchMotion.leavingPhase(at: time)
            return NotchMotionSample(
                other: m.closedSize ?? .zero,
                progress: NotchMotion.progress(NotchMotion.spring(from: .expanded, to: .closed), at: time),
                entering: false,
                bandPhase: leaving,
                bodyPhase: leaving
            )
        }
    }

    private static func motionStrip(_ transition: StripTransition, times: [TimeInterval]) -> AnyView {
        let rows = stride(from: 0, to: times.count, by: stripColumns).map {
            Array(times[$0..<min($0 + stripColumns, times.count)])
        }
        let height = stripCellHeight(transition)
        return AnyView(
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(rows[row], id: \.self) { time in
                            stripFrame(transition, at: time)
                                .frame(width: stripCellWidth, height: height)
                                .clipped()
                        }
                    }
                }
            }
        )
    }

    private static func stripFrame(_ transition: StripTransition, at time: TimeInterval) -> some View {
        let m = notchedScreen
        let presentation: NotchPresentation = transition == .open ? .listening : .acting
        let steps = transition == .open ? [] : actingSteps
        let request = transition == .open ? "" : Self.request
        return ZStack(alignment: .top) {
            menuBarStandIn(metrics: m)
            NotchView(
                metrics: m,
                presentation: presentation,
                steps: steps,
                request: request,
                levels: speechLevels,
                sample: stripSample(transition, at: time)
            )
            // The hardware notch, outlined, so each frame shows the shape
            // growing out of it and returning into it.
            if let cutout = m.cutout {
                UnevenRoundedRectangle(
                    bottomLeadingRadius: Tokens.Notch.closedCornerRadius,
                    bottomTrailingRadius: Tokens.Notch.closedCornerRadius,
                    style: .continuous
                )
                .stroke(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .frame(width: cutout.width, height: cutout.height)
            }
        }
        .overlay(alignment: .bottomLeading) {
            Text("\(Int((time * 1000).rounded())) ms")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(Tokens.Spacing.s)
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(.quaternary).frame(width: 1)
        }
        .environment(\.notchPreviewMaterial, true)
    }

    /// A window background with a menu bar band across the top.
    private static func menuBarStandIn(metrics: NotchDisplayMetrics) -> some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: .windowBackgroundColor))
            Rectangle()
                .fill(.quaternary)
                .frame(height: metrics.hasNotch ? metrics.bandHeight : metrics.menuBarHeight)
        }
    }

    private static func registerAccessibilitySurfaces(in registry: CheckRegistry) {
        registry.addSurface("confirm-at-target", size: CGSize(width: 520, height: 320)) {
            confirmAtTargetCanvas()
        }
        registry.addSurface("notch-listening-reduce-motion", size: canvasSize(for: .compact)) {
            renderCanvas(
                metrics: notchedScreen,
                presentation: .listening,
                steps: [],
                answer: "",
                request: "",
                levels: speechLevels,
                reduceMotion: true
            )
        }
        registry.addSurface("notch-acting-increased-contrast", size: canvasSize(for: .expanded)) {
            renderCanvas(
                metrics: notchedScreen,
                presentation: .acting,
                steps: actingSteps,
                answer: "",
                request: request,
                contrast: .increased
            )
        }
        registry.addSurface("pill-thinking-reduce-motion", size: canvasSize(for: .compact)) {
            renderCanvas(
                metrics: plainScreen,
                presentation: .thinking,
                steps: [],
                answer: "",
                request: "",
                reduceMotion: true
            )
        }
        registry.addSurface("pill-acting-reduce-transparency", size: canvasSize(for: .expanded)) {
            renderCanvas(
                metrics: plainScreen,
                presentation: .acting,
                steps: actingSteps,
                answer: "",
                request: request,
                reduceTransparency: true
            )
        }
    }

    /// #20: the question at its target, beside Flash's cursor and label,
    /// over a stand-in Send button. Uses the live placement and card views.
    private static func confirmAtTargetCanvas() -> AnyView {
        let screen = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 520, height: 320),
            scale: 2
        )
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let target = CGPoint(x: 150, y: 74)
        var contents = OverlayContents()
        contents.placeCursor(at: target)
        contents.point(at: target, label: "Click Send", now: now.addingTimeInterval(-1.5), reduceMotion: false)
        let estimate = CGSize(width: Tokens.Confirm.cardWidth, height: 132)
        let frame = ConfirmPlacement.frame(
            target: target,
            cardSize: estimate,
            screens: [ConfirmScreen(frame: screen.frame, visibleFrame: screen.frame)]
        ) ?? .zero
        return AnyView(
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color(nsColor: .windowBackgroundColor))
                Button("Send") {}
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .position(x: target.x + Tokens.Spacing.s, y: target.y + Tokens.Spacing.xs)
                OverlayStageView(screen: screen, contents: contents, now: now, cursorSize: .medium)
                ConfirmCardView(confirm: NotchConfirm(id: "c1", text: "Send this message to Alex?"))
                    .offset(x: frame.minX, y: frame.minY)
            }
            .environment(\.overlayOpaqueSurfaces, true)
            .environment(\.notchPreviewMaterial, true)
        )
    }

    /// A window background and menu bar stand-in behind the notch so light and
    /// dark captures show the black shape and glass pill against something.
    private static func renderCanvas(
        metrics: NotchDisplayMetrics,
        presentation: NotchPresentation,
        steps: [NotchStep],
        answer: String,
        request: String,
        levels: LevelHistory = .silent,
        reduceMotion: Bool = false,
        contrast: ColorSchemeContrast = .standard,
        reduceTransparency: Bool = false
    ) -> AnyView {
        AnyView(
            ZStack(alignment: .top) {
                menuBarStandIn(metrics: metrics)
                NotchView(
                    metrics: metrics,
                    presentation: presentation,
                    steps: steps,
                    answer: answer,
                    request: request,
                    levels: levels,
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
