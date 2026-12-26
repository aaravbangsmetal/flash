import AppKit
import CoreGraphics
import Design
import Foundation
import Overlay
import Shared
import SwiftUI
import Tools

/// P1.2: coordinate conversion across displays, cursor flight and fades,
/// ripples, marks, text cards, the overlay window contract and the
/// `cursor.point` / `draw.*` tool catalog driving the presenter end to end.
@MainActor
enum OverlayChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("overlay.geometry") { try checkGeometry() }
        registry.add("overlay.motion") { try checkMotion() }
        registry.add("overlay.shapes") { try checkShapes() }
        registry.add("overlay.pointer-hotspot") { try checkPointerHotspot() }
        registry.add("overlay.pointer-shape") { try checkPointerShape() }
        registry.add("overlay.edge-clamping") { try checkEdgeClamping() }
        registry.add("overlay.marks") { try checkMarks() }
        registry.add("overlay.text") { try checkText() }
        registry.add("overlay.cursor-and-ripple") { try checkCursorAndRipple() }
        registry.add("overlay.window-spec") { try checkWindowSpec() }
        registry.add("overlay.presenter-across-displays") { try await checkPresenter() }
        registry.add("overlay.tool-catalog-wiring") { try await checkToolCatalogWiring() }
        registry.add("overlay.voice-restyle") { try await checkVoiceRestyle() }

        registry.addSurface("overlay-cursor") {
            AnyView(OverlayPreviewView(mode: .marks))
        }
        registry.addSurface("overlay-text") {
            AnyView(OverlayPreviewView(mode: .text))
        }
        registry.addSurface("overlay-edges") {
            AnyView(OverlayPreviewView(mode: .edges))
        }
        registry.addSurface(
            "overlay-pointer",
            size: CGSize(width: Tokens.Notch.cardWidth * 2, height: Tokens.Notch.cardWidth / 2)
        ) {
            AnyView(CursorPointerPreview())
        }
    }

    // MARK: Geometry

    private static func checkGeometry() throws {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let right = CGRect(x: 1440, y: 100, width: 1280, height: 800)
        let above = CGRect(x: 200, y: 900, width: 1000, height: 600)
        let appKitFrames = [main, right, above]

        let primaryHeight = OverlayGeometry.primaryHeight(appKitFrames: appKitFrames)
        try expect(primaryHeight == 900, "primary height was \(primaryHeight)")
        try expect(
            OverlayGeometry.primaryHeight(appKitFrames: [right, main]) == 900,
            "primary display found at the origin even when not first"
        )

        let mainTopLeft = OverlayGeometry.topLeftFrame(
            appKitFrame: main,
            primaryHeight: primaryHeight
        )
        let rightTopLeft = OverlayGeometry.topLeftFrame(
            appKitFrame: right,
            primaryHeight: primaryHeight
        )
        let aboveTopLeft = OverlayGeometry.topLeftFrame(
            appKitFrame: above,
            primaryHeight: primaryHeight
        )
        try expect(mainTopLeft == CGRect(x: 0, y: 0, width: 1440, height: 900), "main frame")
        try expect(
            rightTopLeft == CGRect(x: 1440, y: 0, width: 1280, height: 800),
            "display to the right was \(rightTopLeft)"
        )
        try expect(
            aboveTopLeft == CGRect(x: 200, y: -600, width: 1000, height: 600),
            "display above was \(aboveTopLeft)"
        )

        // Round-trip AppKit frames through protocol coordinates.
        for frame in appKitFrames {
            let converted = OverlayGeometry.topLeftFrame(
                appKitFrame: frame,
                primaryHeight: primaryHeight
            )
            let back = OverlayGeometry.appKitFrame(
                fromTopLeftFrame: converted,
                primaryHeight: primaryHeight
            )
            try expect(back == frame, "frame round trip \(frame) -> \(converted) -> \(back)")
        }

        let screens = [
            OverlayScreen(displayID: 1, frame: mainTopLeft, scale: 2),
            OverlayScreen(displayID: 2, frame: rightTopLeft, scale: 1),
            OverlayScreen(displayID: 3, frame: aboveTopLeft, scale: 2),
        ]

        try expect(
            OverlayGeometry.screen(containing: CGPoint(x: 100, y: 100), in: screens)?.displayID == 1,
            "point on the main display"
        )
        try expect(
            OverlayGeometry.screen(containing: CGPoint(x: 1500, y: 100), in: screens)?.displayID == 2,
            "point on the display to the right"
        )
        try expect(
            OverlayGeometry.screen(containing: CGPoint(x: 300, y: -500), in: screens)?.displayID == 3,
            "point on the display above"
        )
        let gap = CGPoint(x: 1500, y: 850)
        try expect(
            OverlayGeometry.screen(containing: gap, in: screens) == nil,
            "point below the right display is outside every screen"
        )
        try expect(
            OverlayGeometry.nearestScreen(to: gap, in: screens)?.displayID == 2,
            "nearest screen to the gap"
        )

        // Protocol global point -> screen-local top-left point.
        let rightLocal = OverlayGeometry.localPoint(CGPoint(x: 1500, y: 100), on: screens[1])
        try expect(rightLocal == CGPoint(x: 60, y: 100), "right local was \(rightLocal)")
        let aboveLocal = OverlayGeometry.localPoint(CGPoint(x: 300, y: -500), on: screens[2])
        try expect(aboveLocal == CGPoint(x: 100, y: 100), "above local was \(aboveLocal)")
        let backToGlobal = OverlayGeometry.globalPoint(rightLocal, on: screens[1])
        try expect(backToGlobal == CGPoint(x: 1500, y: 100), "local back to global")

        let localRect = OverlayGeometry.localRect(
            CGRect(x: 1440, y: 0, width: 1280, height: 800),
            on: screens[1]
        )
        try expect(localRect == CGRect(x: 0, y: 0, width: 1280, height: 800), "local rect")

        // A pointer in AppKit coordinates lands on the same global point.
        let pointer = OverlayGeometry.topLeftPoint(
            appKitPoint: CGPoint(x: 1500, y: 800),
            primaryHeight: 900
        )
        try expect(pointer == CGPoint(x: 1500, y: 100), "pointer conversion was \(pointer)")
    }

    // MARK: Motion

    private static func checkMotion() throws {
        let minDuration = Tokens.Cursor.flightMin
        let maxDuration = Tokens.Cursor.flightMax
        try expect(CursorMotion.flightDuration(distance: 0) == minDuration, "zero distance is the minimum")
        try expect(
            CursorMotion.flightDuration(distance: Tokens.Cursor.flightDistance) == maxDuration,
            "far distance hits the maximum"
        )
        try expect(
            CursorMotion.flightDuration(distance: Tokens.Cursor.flightDistance * 4) == maxDuration,
            "very far distance stays at the maximum"
        )
        let short = CursorMotion.flightDuration(distance: 60)
        let middle = CursorMotion.flightDuration(distance: Tokens.Cursor.flightDistance / 2)
        let far = CursorMotion.flightDuration(distance: Tokens.Cursor.flightDistance * 0.9)
        try expect(short >= minDuration && short < middle, "short flight")
        try expect(middle > short && middle < far, "middle flight")
        try expect(far > middle && far <= maxDuration, "far flight")

        let from = CGPoint(x: 100, y: 200)
        let to = CGPoint(x: 400, y: 200)
        let path = FlightPath(from: from, to: to)
        try expect(path.duration == CursorMotion.flightDuration(distance: 300), "path duration")
        try expect(path.point(at: 0) == from, "flight starts at the cursor")
        try expect(path.point(at: 1) == to, "flight ends on the target")
        try expect(path.point(at: -1) == from, "progress below zero clamps")
        try expect(path.point(at: 2) == to, "progress above one clamps")
        let midpoint = path.point(at: 0.5)
        try expectClose(midpoint.x, 250, accuracy: 0.001, "midpoint x \(midpoint.x)")
        try expect(midpoint.y < from.y, "flight bows off the straight line: \(midpoint.y)")
        let quarter = path.point(at: 0.25)
        try expect(quarter.x > from.x && quarter.x < midpoint.x, "curve advances smoothly")
        try expect(quarter.y < from.y, "quarter bows too")

        let still = FlightPath(from: from, to: from)
        try expect(still.duration == minDuration, "zero-length flight uses the floor")
        try expect(still.point(at: 0.5) == from, "zero-length flight stays put")

        // Normal flight travels along the curve.
        let flight = CursorMotion.travel(from: from, to: to, reduceMotion: false)
        guard case .fly = flight else {
            throw CheckFailure("expected a flight when Reduce Motion is off")
        }
        try expect(flight.duration == path.duration, "travel duration")
        let flightStart = flight.frame(at: 0)
        try expect(flightStart.point == from && flightStart.opacity == 1 && !flightStart.finished, "flight start")
        let flightMid = flight.frame(elapsed: flight.duration / 2)
        try expect(flightMid.point != from && flightMid.point != to, "flight is mid-air")
        try expect(flightMid.opacity == 1 && !flightMid.finished, "flight stays opaque")
        let flightEnd = flight.frame(elapsed: flight.duration)
        try expect(flightEnd.point == to && flightEnd.opacity == 1 && flightEnd.finished, "flight end")
        let flightPast = flight.frame(elapsed: flight.duration * 3)
        try expect(flightPast.point == to && flightPast.finished, "flight past its end")

        // Reduce Motion replaces flight with a cross-fade in place.
        let fade = CursorMotion.travel(from: from, to: to, reduceMotion: true)
        guard case .fade(let fadeFrom, let fadeTo, let fadeDuration) = fade else {
            throw CheckFailure("expected a fade when Reduce Motion is on")
        }
        try expect(fadeFrom == from && fadeTo == to, "fade endpoints")
        try expect(fadeDuration == Tokens.Cursor.fadeDuration, "fade duration from tokens")
        try expect(fade.destination == to, "fade destination")
        let fade0 = fade.frame(at: 0)
        try expect(fade0.point == from && fade0.opacity == 1 && !fade0.finished, "fade start")
        let fadeQuarter = fade.frame(at: 0.25)
        try expect(fadeQuarter.point == from, "first half fades out in place")
        try expectClose(fadeQuarter.opacity, 0.5, accuracy: 0.001, "fade quarter opacity")
        let fadeHalf = fade.frame(at: 0.5)
        try expect(fadeHalf.point == to, "second half is at the destination")
        try expectClose(fadeHalf.opacity, 0, accuracy: 0.001, "fade midpoint opacity")
        let fadeThreeQuarter = fade.frame(at: 0.75)
        try expect(fadeThreeQuarter.point == to, "second half stays in place")
        try expectClose(fadeThreeQuarter.opacity, 0.5, accuracy: 0.001, "fade three-quarter opacity")
        let fadeEnd = fade.frame(at: 1)
        try expect(fadeEnd.point == to && fadeEnd.opacity == 1 && fadeEnd.finished, "fade end")

        // Ripple expands and fades; Reduce Motion keeps its size and fades.
        let rippleStart = RippleMotion.frame(at: 0, reduceMotion: false)
        try expect(rippleStart.diameter == Tokens.Cursor.size, "ripple starts at cursor size")
        try expect(rippleStart.opacity == 1 && !rippleStart.finished, "ripple start")
        let rippleMid = RippleMotion.frame(at: 0.5, reduceMotion: false)
        try expect(
            rippleMid.diameter > Tokens.Cursor.size && rippleMid.diameter < Tokens.Cursor.rippleSize,
            "ripple grows"
        )
        try expectClose(rippleMid.opacity, 0.5, accuracy: 0.001, "ripple fade")
        let rippleEnd = RippleMotion.frame(at: 1, reduceMotion: false)
        try expect(rippleEnd.diameter == Tokens.Cursor.rippleSize, "ripple ends at full size")
        try expect(rippleEnd.opacity == 0 && rippleEnd.finished, "ripple end")

        let reducedStart = RippleMotion.frame(at: 0, reduceMotion: true)
        let reducedMid = RippleMotion.frame(at: 0.5, reduceMotion: true)
        try expect(reducedStart.diameter == Tokens.Cursor.rippleSize, "reduced ripple is static")
        try expect(reducedMid.diameter == Tokens.Cursor.rippleSize, "reduced ripple stays static")
        try expectClose(reducedMid.opacity, 0.5, accuracy: 0.001, "reduced ripple still fades")

        try expect(CursorMotion.cursorScale(for: .medium) == 1, "medium cursor scale")
        try expect(
            CursorMotion.cursorScale(for: .small) < CursorMotion.cursorScale(for: .medium)
                && CursorMotion.cursorScale(for: .medium) < CursorMotion.cursorScale(for: .large),
            "cursor size scales are ordered"
        )
        try expect(
            CursorMotion.markStroke(for: .large) == Tokens.Marks.stroke * Tokens.Marks.sizeLargeScale,
            "large mark stroke"
        )
        try expect(
            CursorMotion.arrowHeadLength(for: .extraLarge)
                == Tokens.Marks.arrowHeadLength * Tokens.Marks.sizeExtraLargeScale,
            "extra-large arrowhead"
        )
        try expect(OverlayStyle.contrastScale(increased: false) == 1, "normal contrast scale")
        try expect(
            OverlayStyle.contrastScale(increased: true) == Tokens.Marks.increasedContrastScale,
            "increased contrast scale"
        )
    }

    // MARK: Shapes and layout

    private static func checkShapes() throws {
        let size = Tokens.Cursor.size
        let cursorBounds = CursorShape.path(size: size).boundingBoxOfPath
        try expect(!cursorBounds.isNull && cursorBounds.width > 0 && cursorBounds.height > 0, "cursor path")
        try expect(cursorBounds.minX >= -0.001 && cursorBounds.minY >= -0.001, "cursor fits its box origin")
        try expect(cursorBounds.maxX <= size + 0.001, "cursor width is within size: \(cursorBounds)")
        try expect(cursorBounds.maxY <= size + 0.001, "cursor height is within size: \(cursorBounds)")
        let offsetBounds = CursorShape.path(size: size, origin: CGPoint(x: 100, y: 50)).boundingBoxOfPath
        try expect(
            abs(offsetBounds.minX - (cursorBounds.minX + 100)) < 0.001
                && abs(offsetBounds.minY - (cursorBounds.minY + 50)) < 0.001,
            "cursor tip origin offset"
        )
        let largeBounds = CursorShape.path(size: size * 1.5).boundingBoxOfPath
        try expect(largeBounds.width > cursorBounds.width, "cursor scales with size")

        let arrow = MarkGeometry.arrowPath(
            from: CGPoint(x: 10, y: 10),
            to: CGPoint(x: 110, y: 10),
            headLength: 14,
            headAngleDegrees: 28
        )
        let arrowBounds = arrow.boundingBoxOfPath
        try expect(!arrow.isEmpty, "arrow path is drawn")
        try expect(arrowBounds.minX >= 9.999 && arrowBounds.maxX <= 110.001, "arrow x span \(arrowBounds)")
        try expect(arrowBounds.minY < 10 && arrowBounds.maxY > 10, "arrowhead spreads across the shaft")
        try expect(arrowBounds.height < 20, "arrowhead stays compact")
        let emptyArrow = MarkGeometry.arrowPath(
            from: CGPoint(x: 5, y: 5),
            to: CGPoint(x: 5, y: 5),
            headLength: 14,
            headAngleDegrees: 28
        )
        try expect(emptyArrow.isEmpty, "zero-length arrow draws nothing")

        let circle = MarkGeometry.circleRect(center: CGPoint(x: 50, y: 50), edge: CGPoint(x: 80, y: 50))
        try expect(circle == CGRect(x: 20, y: 20, width: 60, height: 60), "circle from centre and edge")
        let dot = MarkGeometry.circleRect(
            center: CGPoint(x: 50, y: 50),
            edge: CGPoint(x: 50, y: 50),
            minimumRadius: 3
        )
        try expect(dot.width == 6 && dot.height == 6, "tiny circle keeps a minimum radius")
        let defaultCircle = MarkGeometry.circleRect(center: CGPoint(x: 0, y: 0), edge: nil)
        try expect(
            defaultCircle.width == Tokens.Marks.defaultSpan
                && defaultCircle.midX == 0
                && defaultCircle.midY == 0,
            "circle without an edge uses the default span"
        )

        let box = MarkGeometry.rect(from: CGPoint(x: 100, y: 80), to: CGPoint(x: 20, y: 30))
        try expect(box == CGRect(x: 20, y: 30, width: 80, height: 50), "box rect spans its corners")
        let flat = MarkGeometry.rect(
            from: CGPoint(x: 10, y: 40),
            to: CGPoint(x: 10, y: 90),
            minimum: 3
        )
        try expect(flat.width == 3 && flat.height == 50, "flat box keeps a minimum thickness")
        let single = MarkGeometry.rect(from: CGPoint(x: 20, y: 20), to: nil)
        try expect(
            single.width == Tokens.Marks.defaultSpan && single.midX == 20 && single.midY == 20,
            "single-point box is centred and uses the default span"
        )

        let screen = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 408, height: 420),
            scale: 2
        )
        let side = Tokens.Cursor.size
        let labelSize = CGSize(width: 90, height: 24)
        let label = OverlayLayout.labelFrame(
            cursor: CGPoint(x: 100, y: 100),
            cursorSide: side,
            labelSize: labelSize,
            on: screen
        )
        try expect(
            label.origin == CGPoint(x: 100 + side + Tokens.Cursor.labelGap, y: 100 + side / 2 - 12),
            "label sits beside the cursor, centred on its body: \(label)"
        )
        let cardSize = CGSize(width: Tokens.Marks.textWidth, height: 60)
        let text = OverlayLayout.textFrame(anchor: CGPoint(x: 50, y: 50), cardSize: cardSize, on: screen)
        try expect(text.origin == CGPoint(x: 62, y: 62), "text card sits just past its anchor: \(text)")

        // A second display at a non-zero origin converts the same way.
        let second = OverlayScreen(
            displayID: 2,
            frame: CGRect(x: 1440, y: 0, width: 1280, height: 800),
            scale: 1
        )
        let secondLabel = OverlayLayout.labelFrame(
            cursor: CGPoint(x: 1540, y: 100),
            cursorSide: side,
            labelSize: labelSize,
            on: second
        )
        try expect(secondLabel == label, "label placement is per screen: \(secondLabel)")
        let secondText = OverlayLayout.textFrame(
            anchor: CGPoint(x: 1490, y: 50),
            cardSize: cardSize,
            on: second
        )
        try expect(secondText == text, "text placement is per screen: \(secondText)")
    }

    /// The pointer is a compact arrowhead: a chevron base instead of a tail,
    /// mirrored across its axis, with rounded corners everywhere but the tip.
    private static func checkPointerShape() throws {
        let side: CGFloat = 100
        let path = CursorShape.path(size: side)
        let bounds = path.boundingBoxOfPath
        try expect(path.contains(CGPoint(x: 40, y: 52)), "the body between the edges is filled")
        try expect(!path.contains(CGPoint(x: 30, y: 75)), "the base is cut in a chevron")
        try expect(!path.contains(CGPoint(x: 50, y: 80)), "there is no tail")
        try expect(bounds.width < side * 0.7 && bounds.height < side * 0.95, "compact: \(bounds)")
        // Rounded foot and wing: their sharp corners are outside the fill.
        try expect(!path.contains(CGPoint(x: 0.5, y: 91.5)), "the foot is rounded")
        try expect(!path.contains(CGPoint(x: 64.5, y: 64.8)), "the wing is rounded")
        try expect(Tokens.Cursor.border >= 1.5 && Tokens.Cursor.border <= 2, "border is 1.5–2 pt")
    }

    /// The pointer's tip is the hotspot: the path's top-left extreme is the
    /// origin it is drawn at, and the point just inside the tip is filled.
    private static func checkPointerHotspot() throws {
        for side in [Tokens.Cursor.size, Tokens.Cursor.size * Tokens.Cursor.largeScale, 64] {
            for origin in [CGPoint.zero, CGPoint(x: 312.5, y: 87.25), CGPoint(x: -40, y: 1200)] {
                let path = CursorShape.path(size: side, origin: origin)
                let bounds = path.boundingBoxOfPath
                try expect(
                    abs(bounds.minX - origin.x) < 0.0001 && abs(bounds.minY - origin.y) < 0.0001,
                    "tip must be the top-left extreme at \(origin): \(bounds)"
                )
                try expect(CursorShape.hotspot(origin: origin) == origin, "hotspot is the origin")
                try expect(
                    path.contains(CGPoint(x: origin.x + side * 0.02, y: origin.y + side * 0.06)),
                    "the area just inside the tip is filled"
                )
                try expect(
                    !path.contains(CGPoint(x: origin.x + side * 0.05, y: origin.y + side * 0.01)),
                    "the tip is sharp: right of the tip is empty"
                )
                try expect(
                    path.contains(CGPoint(x: origin.x + side * 0.01, y: origin.y + side * 0.7)),
                    "the left edge runs straight down from the tip"
                )
                try expect(bounds.height > bounds.width * 1.3, "an arrow is taller than it is wide: \(bounds)")
            }
        }
        try expect(
            CursorMetrics.side(systemPointerHeight: nil, setting: .medium) == Tokens.Cursor.size,
            "without a system size the token is used"
        )
        try expect(
            CursorMetrics.side(systemPointerHeight: 30, setting: .large)
                == min(30 * Tokens.Cursor.systemScale, 13) * Tokens.Cursor.largeScale,
            "the system pointer size scales by the token and setting, capped small"
        )
        try expect(
            CursorMetrics.side(systemPointerHeight: CGFloat.nan, setting: .small)
                == Tokens.Cursor.size * Tokens.Cursor.smallScale,
            "a bad system size falls back to the token"
        )
    }

    /// #17: labels and text cards stay fully on screen at every edge, using
    /// their measured size, and stay below the menu bar and notch.
    private static func checkEdgeClamping() throws {
        let screen = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1470, height: 956),
            scale: 2,
            visibleFrame: CGRect(x: 0, y: 33, width: 1470, height: 844)
        )
        let label = CGSize(width: 140, height: 26)
        let side = Tokens.Cursor.size
        let labelArea = OverlayLayout.safeArea(on: screen, inset: Tokens.Spacing.s)
        let cardArea = OverlayLayout.safeArea(on: screen, inset: Tokens.Spacing.m)
        let anchors = [
            CGPoint(x: 735, y: 0),       // top, under the notch
            CGPoint(x: 735, y: 955),     // bottom, over the Dock
            CGPoint(x: 0, y: 400),       // left
            CGPoint(x: 1469, y: 400),    // right
            CGPoint(x: 1469, y: 955),    // bottom-right corner
            CGPoint(x: 0, y: 0),         // top-left corner
        ]
        for anchor in anchors {
            let frame = OverlayLayout.labelFrame(cursor: anchor, cursorSide: side, labelSize: label, on: screen)
            try expect(labelArea.contains(frame), "label at \(anchor) is off screen: \(frame)")
            try expect(frame.size == label, "label keeps its measured size")
            for height in [40, 220, 600] as [CGFloat] {
                let size = CGSize(width: Tokens.Marks.textWidth, height: height)
                let card = OverlayLayout.textFrame(anchor: anchor, cardSize: size, on: screen)
                try expect(cardArea.contains(card), "card \(height) at \(anchor) is off screen: \(card)")
            }
        }
        // Near the right edge the label flips to the cursor's left instead of
        // covering it.
        let flipped = OverlayLayout.labelFrame(
            cursor: CGPoint(x: 1400, y: 400),
            cursorSide: side,
            labelSize: label,
            on: screen
        )
        try expect(flipped.maxX <= 1400, "label flips left of the cursor: \(flipped)")
        // Near the bottom a card goes above its anchor.
        let above = OverlayLayout.textFrame(
            anchor: CGPoint(x: 300, y: 860),
            cardSize: CGSize(width: Tokens.Marks.textWidth, height: 120),
            on: screen
        )
        try expect(above.maxY <= 860, "card moves above an anchor near the bottom: \(above)")
        // A card taller than the screen keeps its top in view.
        let tall = OverlayLayout.textFrame(
            anchor: CGPoint(x: 300, y: 500),
            cardSize: CGSize(width: Tokens.Marks.textWidth, height: 2_000),
            on: screen
        )
        try expect(tall.minY == cardArea.minY, "an oversized card starts at the top: \(tall)")
        // A visible frame outside the screen falls back to the whole screen.
        let odd = OverlayScreen(
            displayID: 9,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            scale: 1,
            visibleFrame: CGRect(x: 5_000, y: 0, width: 10, height: 10)
        )
        try expect(odd.visibleFrame == odd.frame, "a bad visible frame falls back: \(odd.visibleFrame)")
    }

    // MARK: Marks

    private static func checkMarks() throws {
        let now = date(5_000)
        var contents = OverlayContents()

        contents.addMark(
            id: "m1",
            kind: .arrow,
            at: CGPoint(x: 10, y: 20),
            to: CGPoint(x: 110, y: 60),
            text: nil,
            style: DrawStyle(size: .large, color: "red"),
            now: now
        )
        try expect(contents.marks.count == 1, "one mark added")
        let arrow = contents.marks[0]
        try expect(arrow.id == "m1" && arrow.kind == .arrow, "mark identity")
        try expect(arrow.at == CGPoint(x: 10, y: 20) && arrow.to == CGPoint(x: 110, y: 60), "mark points")
        try expect(arrow.style == DrawStyle(size: .large, color: "red"), "mark style")
        try expect(
            arrow.expiresAt == now.addingTimeInterval(Tokens.Marks.lifetime),
            "mark lifetime comes from tokens"
        )

        // No style gets the accent, medium default.
        contents.addMark(id: "m2", kind: .box, at: CGPoint(x: 0, y: 0), style: nil, now: now)
        let box = try mark("m2", in: contents)
        try expect(
            box.style == DrawStyle(size: .medium, color: "accent"),
            "default style was \(box.style)"
        )

        // Raw and unknown colours are rejected, known names normalise.
        contents.addMark(
            id: "m3",
            kind: .circle,
            at: CGPoint(x: 50, y: 50),
            style: DrawStyle(size: .small, color: "#ff0000"),
            now: now
        )
        try expect(try mark("m3", in: contents).style.color == "accent", "hex colour is rejected")
        contents.addMark(
            id: "m4",
            kind: .highlight,
            at: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 80, y: 20),
            style: DrawStyle(size: .medium, color: "Blue"),
            now: now
        )
        try expect(try mark("m4", in: contents).style.color == "blue", "colour names are normalised")
        contents.addMark(
            id: "m5",
            kind: .arrow,
            at: CGPoint(x: 10, y: 10),
            to: CGPoint(x: 50, y: 30),
            style: DrawStyle(size: .medium, color: "chartreuse"),
            now: now
        )
        try expect(try mark("m5", in: contents).style.color == "accent", "unknown colour is rejected")

        // Same ID replaces in place instead of duplicating.
        let countBefore = contents.marks.count
        contents.addMark(
            id: "m2",
            kind: .text,
            at: CGPoint(x: 5, y: 6),
            text: "Note",
            style: DrawStyle(size: .large, color: "green"),
            now: now.addingTimeInterval(1)
        )
        try expect(contents.marks.count == countBefore, "re-marking an ID replaces it")
        let replaced = try mark("m2", in: contents)
        try expect(replaced.kind == .text && replaced.text == "Note", "replacement contents")
        try expect(replaced.style == DrawStyle(size: .large, color: "green"), "replacement style")
        try expect(
            replaced.expiresAt == now.addingTimeInterval(1 + Tokens.Marks.lifetime),
            "replacement refreshes lifetime"
        )

        // Edit restyles and translates the whole mark, keeping lifetime.
        let oldBoxExpiry = try mark("m2", in: contents).expiresAt
        try expect(
            contents.edit(
                id: "m2",
                style: DrawStyle(size: .extraLarge, color: "purple"),
                at: CGPoint(x: 40, y: 50),
                now: now.addingTimeInterval(2)
            ),
            "edit finds the mark"
        )
        let edited = try mark("m2", in: contents)
        try expect(edited.style == DrawStyle(size: .extraLarge, color: "purple"), "style edit")
        try expect(edited.at == CGPoint(x: 40, y: 50), "move changes the anchor")
        try expect(edited.expiresAt == oldBoxExpiry, "edit keeps the lifetime")
        try expect(
            contents.edit(
                id: "m5",
                style: DrawStyle(size: .small, color: "#00ff00"),
                at: CGPoint(x: 60, y: 40),
                now: now
            ),
            "edit arrow"
        )
        let movedArrow = try mark("m5", in: contents)
        try expect(movedArrow.at == CGPoint(x: 60, y: 40), "arrow tail moved")
        try expect(
            movedArrow.to == CGPoint(x: 100, y: 60),
            "arrow head keeps its relative position: \(String(describing: movedArrow.to))"
        )
        try expect(movedArrow.style == DrawStyle(size: .small, color: "accent"), "raw colour on edit rejected")
        try expect(
            !contents.edit(id: "missing", style: nil, at: nil, now: now),
            "editing an unknown ID is a no-op"
        )

        // Single erase removes only that mark.
        contents.erase(id: "m1")
        try expect(contents.marks.allSatisfy { $0.id != "m1" }, "erased mark is gone")
        try expect(contents.marks.contains { $0.id == "m3" }, "other marks stay")

        // Erase all clears both marks and text.
        contents.addText(
            text: "Caption",
            anchor: CGPoint(x: 10, y: 10),
            size: .medium,
            pinned: false,
            now: now
        )
        contents.erase(id: nil)
        try expect(contents.marks.isEmpty, "erase nil clears marks")
        try expect(contents.texts.isEmpty, "erase nil clears text")
        contents.addMark(id: "all-check", kind: .box, at: .zero, now: now)
        contents.erase(id: "all")
        try expect(contents.marks.isEmpty, "erase all clears marks")

        // Lifetime, fade and expiry.
        var timed = OverlayContents()
        timed.addMark(id: "live", kind: .box, at: .zero, now: now)
        let live = try mark("live", in: timed)
        try expectClose(timed.markOpacity(live, at: now), 0, accuracy: 0.001, "fades in from zero")
        try expectClose(
            timed.markOpacity(live, at: now.addingTimeInterval(Tokens.Marks.fadeDuration / 2)),
            0.5,
            accuracy: 0.001,
            "mid fade-in opacity"
        )
        try expectClose(
            timed.markOpacity(live, at: now.addingTimeInterval(Tokens.Marks.fadeDuration)),
            1,
            accuracy: 0.001,
            "fully visible after fade-in"
        )
        let expiry = now.addingTimeInterval(Tokens.Marks.lifetime)
        let fadeOutAt = expiry.addingTimeInterval(-Tokens.Marks.fadeDuration / 2)
        try expectClose(timed.markOpacity(live, at: fadeOutAt), 0.5, accuracy: 0.001, "mid fade-out opacity")
        try expect(timed.isAnimating(at: now.addingTimeInterval(0.01)), "animating while fading in")
        try expect(!timed.isAnimating(at: now.addingTimeInterval(Tokens.Marks.fadeDuration + 0.1)), "idle while resting")
        try expect(timed.isAnimating(at: fadeOutAt), "animating while fading out")
        try expect(
            timed.nextWake(after: now) == now.addingTimeInterval(Tokens.Marks.fadeDuration),
            "wake at the end of fade-in"
        )
        timed.tick(now: expiry.addingTimeInterval(-0.01))
        try expect(timed.marks.count == 1, "mark stays until its lifetime ends")
        timed.tick(now: expiry)
        try expect(timed.marks.isEmpty, "mark removed at expiry")
        try expect(timed.nextWake(after: expiry) == nil, "no wake-ups after expiry")

        // Pinning keeps a mark until it is erased.
        var pinned = OverlayContents()
        pinned.addMark(id: "keep", kind: .box, at: .zero, now: now)
        try expect(pinned.pin(id: "keep"), "pin finds the mark")
        let kept = try mark("keep", in: pinned)
        try expect(kept.pinned && kept.expiresAt == nil, "pinned mark has no expiry")
        pinned.tick(now: now.addingTimeInterval(Tokens.Marks.lifetime * 10))
        try expect(pinned.marks.count == 1, "pinned mark survives its lifetime")
        try expect(!pinned.pin(id: "missing"), "pinning an unknown ID is a no-op")
        pinned.erase(id: "keep")
        try expect(pinned.marks.isEmpty, "pinned mark can still be erased")
    }

    // MARK: On-screen text

    private static func checkText() throws {
        let now = date(6_000)
        var contents = OverlayContents()

        let first = contents.addText(
            text: "  Here is the answer.  ",
            anchor: CGPoint(x: 50, y: 60),
            size: .large,
            pinned: false,
            now: now
        )
        try expect(first == "text-1", "first text ID was \(first)")
        let second = contents.addText(
            text: "Stays put",
            anchor: CGPoint(x: 80, y: 90),
            size: .extraLarge,
            pinned: true,
            now: now
        )
        try expect(second == "text-2", "second text ID was \(second)")
        try expect(contents.texts.count == 2, "two text cards")
        let unpinned = contents.texts[0]
        try expect(unpinned.text == "Here is the answer.", "text is trimmed")
        try expect(unpinned.anchor == CGPoint(x: 50, y: 60) && unpinned.size == .large, "text placement")
        try expect(unpinned.color == .primary, "default text colour")
        try expect(
            unpinned.expiresAt == now.addingTimeInterval(Tokens.Marks.lifetime),
            "text lifetime from tokens"
        )
        let pinned = contents.texts[1]
        try expect(pinned.pinned && pinned.expiresAt == nil, "pinned text never expires")

        // Restyle and move an on-screen text card.
        try expect(
            contents.edit(
                id: first,
                style: DrawStyle(size: .small, color: "blue"),
                at: CGPoint(x: 70, y: 80),
                now: now
            ),
            "edit finds the text card"
        )
        let edited = try text(first, in: contents)
        try expect(edited.size == .small && edited.color == .blue, "text style edit")
        try expect(edited.anchor == CGPoint(x: 70, y: 80), "text moved")
        try expect(
            contents.edit(
                id: second,
                style: DrawStyle(size: .medium, color: "#00ff00"),
                at: nil,
                now: now
            ),
            "edit second card"
        )
        let rejected = try text(second, in: contents)
        try expect(rejected.size == .medium && rejected.color == .accent, "raw colour rejected on text")
        try expect(
            contents.edit(id: "missing", style: nil, at: nil, now: now) == false,
            "editing unknown text is a no-op"
        )

        // Only the unpinned card expires.
        try expect(contents.isAnimating(at: now.addingTimeInterval(0.05)), "text fades in")
        try expectClose(
            contents.textOpacity(unpinned, at: now.addingTimeInterval(Tokens.Marks.fadeDuration / 2)),
            0.5,
            accuracy: 0.001,
            "text fade-in"
        )
        try expect(contents.nextWake(after: now) == now.addingTimeInterval(Tokens.Marks.fadeDuration), "text wake")
        let expiry = now.addingTimeInterval(Tokens.Marks.lifetime)
        try expectClose(
            contents.textOpacity(pinned, at: expiry.addingTimeInterval(100)),
            1,
            accuracy: 0.001,
            "pinned text stays opaque"
        )
        contents.tick(now: expiry)
        try expect(contents.texts.map(\.id) == [second], "unpinned text expired")

        // Pin an unpinned card, then erase by ID.
        let third = contents.addText(
            text: "Pin me",
            anchor: .zero,
            size: .small,
            pinned: false,
            now: expiry
        )
        try expect(contents.pin(id: third), "pin an unpinned text card")
        contents.tick(now: expiry.addingTimeInterval(Tokens.Marks.lifetime * 2))
        try expect(contents.texts.contains { $0.id == third }, "pinned text survives")
        contents.erase(id: third)
        try expect(contents.texts.allSatisfy { $0.id != third }, "erased text is gone")
        contents.erase(id: nil)
        try expect(contents.texts.isEmpty, "erase all clears text")
    }

    // MARK: Cursor and ripple

    private static func checkCursorAndRipple() throws {
        let now = date(7_000)
        var contents = OverlayContents()

        // Hidden until Flash first points somewhere, but it knows where the
        // user's pointer is so the first flight starts there.
        try expect(contents.cursor.frame(at: now) == nil, "cursor starts hidden")
        contents.placeCursor(at: CGPoint(x: 50, y: 50))
        try expect(contents.cursor.frame(at: now) == nil, "placing the cursor keeps it hidden")

        contents.point(
            at: CGPoint(x: 250, y: 50),
            label: "Click Send",
            now: now,
            reduceMotion: false
        )
        try expect(contents.cursor.isVisible, "pointing shows the cursor")
        try expect(contents.cursor.label == "Click Send", "pointing shows the label")
        guard case .fly(let path)? = contents.cursor.travel?.travel else {
            throw CheckFailure("expected a flight")
        }
        try expect(path.from == CGPoint(x: 50, y: 50), "flight starts at the pointer")
        try expect(path.to == CGPoint(x: 250, y: 50), "flight ends at the target")
        try expect(contents.cursor.position == CGPoint(x: 250, y: 50), "logical destination")

        let startFrame = contents.cursor.frame(at: now)
        try expect(startFrame?.point == CGPoint(x: 50, y: 50), "starts at the old point")
        try expect(startFrame?.opacity == 1, "starts opaque")
        let midTime = now.addingTimeInterval(path.duration / 2)
        let midFrame = contents.cursor.frame(at: midTime)
        guard let midPoint = midFrame?.point else {
            throw CheckFailure("cursor has no mid-flight frame")
        }
        try expect(midPoint.x > 50 && midPoint.x < 250, "mid-flight x is between the endpoints")
        try expect(midPoint.y < 50, "mid-flight bows above the straight line")
        try expect(contents.isAnimating(at: now), "animating during flight")
        try expect(
            contents.nextWake(after: now) == now.addingTimeInterval(path.duration),
            "wake when the flight lands"
        )

        let landTime = now.addingTimeInterval(path.duration + 0.001)
        let landed = contents.cursor.frame(at: landTime)
        try expect(landed?.point == CGPoint(x: 250, y: 50), "lands on the target")
        try expect(landed?.opacity == 1 && landed?.finished == true, "landing frame")
        contents.tick(now: landTime)
        try expect(contents.cursor.travel == nil, "travel cleared after landing")
        try expect(contents.cursor.position == CGPoint(x: 250, y: 50), "rests at the target")
        try expect(contents.cursor.label == "Click Send", "label stays while resting")
        try expect(!contents.isAnimating(at: landTime), "idle at rest")

        // Moving again starts from rest; no label clears the old one.
        contents.point(
            at: CGPoint(x: 300, y: 90),
            label: nil,
            now: landTime,
            reduceMotion: false
        )
        guard case .fly(let nextPath)? = contents.cursor.travel?.travel else {
            throw CheckFailure("expected a second flight")
        }
        try expect(nextPath.from == CGPoint(x: 250, y: 50), "starts from the resting point")
        try expect(contents.cursor.label == nil, "nil label clears the capsule")

        // A new target mid-flight redirects from the current position.
        let halfway = landTime.addingTimeInterval(nextPath.duration / 2)
        let current = contents.cursor.frame(at: halfway)?.point
        contents.point(
            at: CGPoint(x: 100, y: 300),
            label: "Turn",
            now: halfway,
            reduceMotion: false
        )
        guard case .fly(let redirect)? = contents.cursor.travel?.travel else {
            throw CheckFailure("expected a redirected flight")
        }
        try expect(redirect.from == current, "redirect starts mid-air: \(redirect.from) vs \(String(describing: current))")
        try expect(redirect.to == CGPoint(x: 100, y: 300), "redirect target")

        // Same point does not create a flight.
        contents.tick(now: halfway.addingTimeInterval(redirect.duration + 0.01))
        let rest = contents.cursor.position
        contents.point(at: CGPoint(x: 100, y: 300), label: "Keep", now: date(7_100), reduceMotion: false)
        try expect(contents.cursor.travel == nil, "same point causes no travel")
        try expect(contents.cursor.position == rest, "position unchanged")
        try expect(contents.cursor.label == "Keep", "label updated")

        // With Reduce Motion, flight becomes a cross-fade in place.
        var reduced = OverlayContents()
        reduced.placeCursor(at: CGPoint(x: 100, y: 100))
        reduced.point(
            at: CGPoint(x: 400, y: 100),
            label: "Open",
            now: now,
            reduceMotion: true
        )
        guard case .fade(let fadeFrom, let fadeTo, let fadeDuration)? = reduced.cursor.travel?.travel else {
            throw CheckFailure("expected a fade with Reduce Motion")
        }
        try expect(fadeFrom == CGPoint(x: 100, y: 100), "fade starts in place")
        try expect(fadeTo == CGPoint(x: 400, y: 100), "fade ends at the target")
        try expect(fadeDuration == Tokens.Cursor.fadeDuration, "fade duration from tokens")
        let fadeStart = reduced.cursor.frame(at: now)
        try expect(fadeStart?.point == CGPoint(x: 100, y: 100) && fadeStart?.opacity == 1, "fade start")
        let fadeQuarter = reduced.cursor.frame(at: now.addingTimeInterval(fadeDuration / 4))
        try expect(fadeQuarter?.point == CGPoint(x: 100, y: 100), "fades out in place")
        try expectClose(
            fadeQuarter?.opacity ?? -1,
            0.5,
            accuracy: 0.001,
            "quarter fade opacity"
        )
        let fadeHalf = reduced.cursor.frame(at: now.addingTimeInterval(fadeDuration / 2))
        try expect(fadeHalf?.point == CGPoint(x: 400, y: 100), "reappears at the target")
        try expectClose(fadeHalf?.opacity ?? -1, 0, accuracy: 0.001, "mid fade opacity")
        let fadeEnd = reduced.cursor.frame(at: now.addingTimeInterval(fadeDuration))
        try expect(fadeEnd?.point == CGPoint(x: 400, y: 100), "fade ends at the target")
        try expect(fadeEnd?.opacity == 1 && fadeEnd?.finished == true, "fade end frame")
        try expect(
            reduced.nextWake(after: now) == now.addingTimeInterval(fadeDuration),
            "wake when the fade finishes"
        )
        reduced.tick(now: now.addingTimeInterval(fadeDuration + 0.01))
        try expect(reduced.cursor.travel == nil, "fade travel cleared")
        try expect(reduced.cursor.position == CGPoint(x: 400, y: 100), "rests at the fade target")

        // No known starting point: the cursor appears on the target.
        var fresh = OverlayContents()
        fresh.point(
            at: CGPoint(x: 77, y: 88),
            label: "Ping",
            now: now,
            reduceMotion: false
        )
        try expect(fresh.cursor.travel == nil, "no starting point means no flight")
        let freshFrame = fresh.cursor.frame(at: now)
        try expect(freshFrame?.point == CGPoint(x: 77, y: 88), "appears at the target")
        try expect(freshFrame?.opacity == 1, "appears opaque")
        try expect(fresh.cursor.label == "Ping", "shows its label")

        // Hide removes the cursor until Flash points again.
        fresh.hideCursor()
        try expect(fresh.cursor.frame(at: now) == nil, "hidden cursor draws nothing")
        try expect(fresh.cursor.label == nil && fresh.cursor.travel == nil, "hidden cursor clears state")

        // Ripple lifetime and wake-up.
        var ripples = OverlayContents()
        let rippleID = ripples.addRipple(at: CGPoint(x: 10, y: 20), now: now)
        try expect(rippleID == "ripple-1", "first ripple ID")
        let secondRipple = ripples.addRipple(at: CGPoint(x: 30, y: 40), now: now)
        try expect(secondRipple == "ripple-2", "second ripple ID")
        try expect(ripples.ripples.count == 2, "ripples added")
        try expect(ripples.cursor.isVisible, "a ripple reveals the cursor")
        try expect(ripples.cursor.position == CGPoint(x: 10, y: 20), "cursor rests at the first ripple")
        let ripple = ripples.ripples[0]
        let rippleStart = ripple.frame(at: now, reduceMotion: false)
        try expect(rippleStart.diameter == Tokens.Cursor.size && rippleStart.opacity == 1, "ripple start")
        let rippleMid = ripple.frame(
            at: now.addingTimeInterval(Tokens.Cursor.rippleDuration / 2),
            reduceMotion: false
        )
        try expect(
            rippleMid.diameter > Tokens.Cursor.size && rippleMid.diameter < Tokens.Cursor.rippleSize,
            "ripple grows"
        )
        try expectClose(rippleMid.opacity, 0.5, accuracy: 0.001, "ripple half opacity")
        let rippleEnd = ripple.frame(
            at: now.addingTimeInterval(Tokens.Cursor.rippleDuration),
            reduceMotion: false
        )
        try expect(rippleEnd.finished && rippleEnd.opacity == 0, "ripple finishes")
        let reducedRipple = ripple.frame(at: now, reduceMotion: true)
        try expect(reducedRipple.diameter == Tokens.Cursor.rippleSize, "reduced ripple does not grow")
        try expect(ripples.isAnimating(at: now), "ripples animate")
        try expect(
            ripples.nextWake(after: now) == now.addingTimeInterval(Tokens.Cursor.rippleDuration),
            "wake when the ripple ends"
        )
        ripples.tick(now: now.addingTimeInterval(Tokens.Cursor.rippleDuration + 0.001))
        try expect(ripples.ripples.isEmpty, "ripples removed after their duration")
        try expect(!ripples.isAnimating(at: now.addingTimeInterval(Tokens.Cursor.rippleDuration + 0.002)), "idle after ripple")
    }

    // MARK: Window contract

    private static func checkWindowSpec() throws {
        try expect(OverlayWindowSpec.styleMask.contains(.borderless), "borderless window")
        try expect(OverlayWindowSpec.styleMask.contains(.nonactivatingPanel), "non-activating panel")
        try expect(OverlayWindowSpec.ignoresMouseEvents, "clicks pass through")
        try expect(OverlayWindowSpec.sharingType == .none, "screen captures cannot see the overlay")
        for behavior in [
            NSWindow.CollectionBehavior.canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ] {
            try expect(
                OverlayWindowSpec.collectionBehavior.contains(behavior),
                "missing collection behavior \(behavior)"
            )
        }
        try expect(!OverlayWindowSpec.isOpaque, "overlay is see-through")
        try expect(!OverlayWindowSpec.hasShadow, "no window shadow")
        try expect(!OverlayWindowSpec.hidesOnDeactivate, "stays up when the app is inactive")
        try expect(OverlayWindowSpec.becomesKeyOnlyIfNeeded, "does not steal key")
        try expect(
            OverlayWindowSpec.level.rawValue >= NSWindow.Level.statusBar.rawValue,
            "floats above the menu bar"
        )
    }

    // MARK: Presenter across displays

    private static func checkPresenter() async throws {
        let main = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2
        )
        let right = OverlayScreen(
            displayID: 2,
            frame: CGRect(x: 1440, y: 0, width: 1280, height: 800),
            scale: 1
        )
        let above = OverlayScreen(
            displayID: 3,
            frame: CGRect(x: 200, y: -600, width: 1000, height: 600),
            scale: 2
        )
        let screens = MutableScreens([main, right])
        let model = OverlayModel()
        let factory = FakeWindowFactory()
        let presenter = OverlayPresenter(
            model: model,
            screensProvider: { screens.current },
            primaryHeightProvider: { 900 },
            reduceMotion: { false },
            pointerProvider: { CGPoint(x: 100, y: 100) },
            windowFactory: { screen, _, frame in
                factory.make(screen: screen, frame: frame)
            }
        )

        // One window per display, positioned in AppKit coordinates.
        try expect(factory.created.count == 2, "expected 2 overlay windows, got \(factory.created.count)")
        try expect(
            factory.created.map(\.screen.displayID) == [1, 2],
            "one window for each display in order"
        )
        try expect(factory.created.allSatisfy(\.fronted), "windows are shown")
        try expect(
            factory.created[0].frame == CGRect(x: 0, y: 0, width: 1440, height: 900),
            "main window frame was \(factory.created[0].frame)"
        )
        try expect(
            factory.created[1].frame == CGRect(x: 1440, y: 100, width: 1280, height: 800),
            "right window frame was \(factory.created[1].frame)"
        )

        // Unchanged screens do not rebuild.
        NotificationCenter.default.post(
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        try expect(factory.created.count == 2, "same screens keep the same windows")
        try expect(factory.created.allSatisfy { !$0.orderedOut }, "same screens are not hidden")

        // A changed set rebuilds: old windows go out, one new window per new display.
        screens.current = [main, above]
        NotificationCenter.default.post(
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        try expect(factory.created.count == 4, "rebuilt for the new display set: \(factory.created.count)")
        try expect(factory.created[0].orderedOut && factory.created[1].orderedOut, "old windows hidden")
        let rebuilt = Array(factory.created.suffix(2))
        try expect(rebuilt.map(\.screen.displayID) == [1, 3], "new windows follow the new screens")
        try expect(rebuilt.allSatisfy { $0.fronted && !$0.orderedOut }, "new windows shown")
        try expect(
            rebuilt[1].frame == CGRect(x: 200, y: 900, width: 1000, height: 600),
            "display above the main display converts back to AppKit y=900: \(rebuilt[1].frame)"
        )

        // Bring the right-hand display back for the cross-display commands.
        screens.current = [main, right]
        NotificationCenter.default.post(
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        try expect(factory.created.count == 6, "second rebuild created two more windows")
        try expect(
            factory.created.suffix(2).map(\.screen.displayID) == [1, 2],
            "restored screens get one window each"
        )
        try expect(factory.created[2].orderedOut && factory.created[3].orderedOut, "second pair hidden")

        // The cursor starts where the user's pointer is, hidden until needed.
        try expect(model.contents.cursor.position == CGPoint(x: 100, y: 100), "initial pointer position")
        try expect(model.contents.cursor.isVisible == false, "hidden before first use")

        // cursor.point to a point on the second display.
        presenter.point(at: .point(CGPoint(x: 1600, y: 300)), label: "Click Save")
        try expect(model.contents.cursor.label == "Click Save", "point label")
        guard case .fly(let flight)? = model.contents.cursor.travel?.travel else {
            throw CheckFailure("expected a flight across displays")
        }
        try expect(flight.from == CGPoint(x: 100, y: 100), "flight starts at the pointer")
        try expect(flight.to == CGPoint(x: 1600, y: 300), "flight crosses to the other display")
        try expect(
            OverlayGeometry.screen(containing: flight.to, in: screens.current)?.displayID == 2,
            "target is on the second display"
        )

        // Element targets resolve through the optional hook once Tools fills it.
        presenter.resolveElement = { reference in
            reference == "#4" ? CGPoint(x: 1500, y: 250) : nil
        }
        presenter.point(at: .element("#4"), label: "Element")
        try expect(model.contents.cursor.position == CGPoint(x: 1500, y: 250), "element target resolved")
        presenter.point(at: .element("#99"), label: "Missing")
        try expect(model.contents.cursor.label == "Element", "unresolved element is ignored")

        // draw.mark across displays, including an arrow spanning two screens.
        presenter.mark(
            DrawMark(
                id: "arrow",
                kind: .arrow,
                at: .point(CGPoint(x: 100, y: 200)),
                to: .point(CGPoint(x: 1700, y: 400)),
                style: DrawStyle(size: .large, color: "red")
            )
        )
        let arrow = try mark("arrow", in: model.contents)
        try expect(arrow.at == CGPoint(x: 100, y: 200), "arrow tail on the main display")
        try expect(arrow.to == CGPoint(x: 1700, y: 400), "arrow head on the second display")
        try expect(arrow.style == DrawStyle(size: .large, color: "red"), "arrow style")

        presenter.mark(
            DrawMark(
                id: "circle",
                kind: .circle,
                at: .element("#4"),
                to: nil,
                style: DrawStyle(size: .small, color: "#123456")
            )
        )
        let circle = try mark("circle", in: model.contents)
        try expect(circle.at == CGPoint(x: 1500, y: 250), "circle on the second display")
        try expect(circle.style == DrawStyle(size: .small, color: "accent"), "raw colour rejected by presenter")

        presenter.mark(
            DrawMark(
                id: "unresolved",
                kind: .box,
                at: .element("#404"),
                style: nil
            )
        )
        try expect(model.contents.marks.allSatisfy { $0.id != "unresolved" }, "unresolved mark is dropped")

        // draw.edit moves a mark across displays and restyles it.
        presenter.edit(
            id: "arrow",
            style: DrawStyle(size: .small, color: "blue"),
            at: .point(CGPoint(x: 1500, y: 250))
        )
        let moved = try mark("arrow", in: model.contents)
        try expect(moved.style == DrawStyle(size: .small, color: "blue"), "edit style")
        try expect(moved.at == CGPoint(x: 1500, y: 250), "edit moved the anchor across displays")
        try expect(
            moved.to == CGPoint(x: 3100, y: 450),
            "edit translated the head by the same delta: \(String(describing: moved.to))"
        )

        // On-screen text near a target on another display, or near the cursor.
        presenter.showText(
            "Done.",
            near: .point(CGPoint(x: 1600, y: 300)),
            size: .large,
            pinned: true
        )
        try expect(model.contents.texts.count == 1, "text card shown")
        let firstText = model.contents.texts[0]
        try expect(firstText.text == "Done.", "text content")
        try expect(firstText.anchor == CGPoint(x: 1600, y: 300), "text anchored at the target")
        try expect(firstText.size == .large && firstText.pinned, "text size and pin")

        presenter.showText("By cursor", near: nil, size: .small, pinned: false)
        let secondText = model.contents.texts[1]
        try expect(secondText.anchor == CGPoint(x: 1500, y: 250), "text falls back to the cursor")
        try expect(!secondText.pinned, "unpinned text")

        // draw.erase one, then all.
        presenter.erase(id: "arrow")
        try expect(model.contents.marks.allSatisfy { $0.id != "arrow" }, "erase one mark")
        try expect(model.contents.marks.contains { $0.id == "circle" }, "other marks stay")
        presenter.erase(id: nil)
        try expect(model.contents.marks.isEmpty, "erase all marks")
        try expect(model.contents.texts.isEmpty, "erase all text")

        presenter.hide()
        try expect(model.contents.cursor.frame(at: Date()) == nil, "hide hides the cursor")
    }

    // MARK: Restyle by voice

    /// P2.6: "that" picks the item under the pointer, else the newest; the
    /// relative size, colour, move and pin edits work on marks and cards
    /// through the same `draw.edit` / `draw.erase` handlers the model uses.
    private static func checkVoiceRestyle() async throws {
        let now = date(8_000)
        var contents = OverlayContents()
        contents.addMark(
            id: "old",
            kind: .box,
            at: CGPoint(x: 100, y: 100),
            to: CGPoint(x: 180, y: 160),
            style: DrawStyle(size: .medium, color: "accent"),
            now: now
        )
        let card = contents.addText(
            text: "Newer card",
            anchor: CGPoint(x: 400, y: 400),
            size: .small,
            pinned: false,
            now: now.addingTimeInterval(1)
        )

        // Under the pointer beats newest; empty space falls back to newest.
        try expect(
            contents.targetID("that", pointer: CGPoint(x: 120, y: 120), on: nil, now: now.addingTimeInterval(2))
                == "old",
            "pointer over the older mark"
        )
        try expect(
            contents.targetID("that", pointer: CGPoint(x: 430, y: 430), on: nil, now: now.addingTimeInterval(2))
                == card,
            "pointer over the newer card"
        )
        try expect(
            contents.targetID("that", pointer: CGPoint(x: 1_000, y: 800), on: nil, now: now.addingTimeInterval(2))
                == card,
            "empty pointer falls back to the newest item"
        )
        var empty = OverlayContents()
        try expect(
            empty.targetID("that", pointer: CGPoint(x: 1, y: 1), on: nil, now: now) == nil,
            "no items to restyle"
        )
        try expect(
            !empty.eraseTarget("that", pointer: CGPoint(x: 1, y: 1), now: now),
            "erase target with no items is false"
        )

        // Restyle the mark under the pointer, then the card in open space.
        try expect(
            contents.edit(
                OverlayEdit(id: "that", sizeStep: 1),
                pointer: CGPoint(x: 120, y: 120),
                now: now
            ),
            "grow the mark under the pointer"
        )
        var editedMark = try mark("old", in: contents)
        try expect(editedMark.style.size == .large, "mark grew one step")
        var editedText = try text(card, in: contents)
        try expect(editedText.size == .small, "card kept its size")

        try expect(
            contents.edit(
                OverlayEdit(id: "that", color: "red"),
                pointer: CGPoint(x: 430, y: 430),
                now: now
            ),
            "make the card under the pointer red"
        )
        editedText = try text(card, in: contents)
        try expect(editedText.color == .red && editedText.size == .small, "colour keeps the current size")
        try expect(
            contents.edit(
                OverlayEdit(id: card, move: .left),
                pointer: nil,
                now: now
            ),
            "move the card left"
        )
        editedText = try text(card, in: contents)
        try expect(editedText.anchor == CGPoint(x: 400 - Tokens.Marks.moveStep, y: 400), "card moved left")
        try expect(
            contents.edit(
                OverlayEdit(id: card, move: .down),
                pointer: nil,
                now: now
            ),
            "move the card down"
        )
        editedText = try text(card, in: contents)
        try expect(
            editedText.anchor == CGPoint(
                x: 400 - Tokens.Marks.moveStep,
                y: 400 + Tokens.Marks.moveStep
            ),
            "card moved down"
        )

        // Pin keeps it past its lifetime; unpin restores a fresh lifetime.
        try expect(
            contents.edit(
                OverlayEdit(id: "that", pinned: true),
                pointer: CGPoint(x: 120, y: 120),
                now: now
            ),
            "pin the mark under the pointer"
        )
        editedMark = try mark("old", in: contents)
        try expect(editedMark.pinned && editedMark.expiresAt == nil, "pinned mark has no expiry")
        let future = now.addingTimeInterval(Tokens.Marks.lifetime * 3)
        try expect(
            contents.edit(
                OverlayEdit(id: "old", pinned: false),
                pointer: nil,
                now: future
            ),
            "unpin the mark"
        )
        editedMark = try mark("old", in: contents)
        try expect(
            !editedMark.pinned && editedMark.expiresAt == future.addingTimeInterval(Tokens.Marks.lifetime),
            "unpinned mark gets a fresh lifetime"
        )

        // "move that" moves the newest item to the pointer.
        try expect(
            contents.edit(
                OverlayEdit(id: "that", move: .pointer),
                pointer: CGPoint(x: 900, y: 700),
                now: now
            ),
            "move the newest card to the pointer"
        )
        editedText = try text(card, in: contents)
        try expect(editedText.anchor == CGPoint(x: 900, y: 700), "card moved to the pointer")

        // Closing "that" erases only the item under the pointer.
        contents.addMark(
            id: "other",
            kind: .box,
            at: CGPoint(x: 600, y: 100),
            to: CGPoint(x: 650, y: 150),
            style: nil,
            now: now
        )
        try expect(
            contents.edit(OverlayEdit(id: "old", pinned: true), pointer: nil, now: now),
            "pin old before closing"
        )
        try expect(
            contents.eraseTarget("that", pointer: CGPoint(x: 120, y: 120), now: now),
            "erase the target under the pointer"
        )
        try expect(contents.marks.allSatisfy { $0.id != "old" }, "erased only the target")
        try expect(contents.marks.contains { $0.id == "other" }, "other marks stay")

        // The app's tool handlers drive the presenter the same way.
        let main = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2
        )
        let pointer = MutablePointer(current: CGPoint(x: 120, y: 120))
        let model = OverlayModel()
        let presenter = OverlayPresenter(
            model: model,
            screensProvider: { [main] },
            primaryHeightProvider: { 900 },
            reduceMotion: { false },
            pointerProvider: { pointer.current }
        )
        let registry = ToolRegistry()
        FlashTools.registerAll(
            in: registry,
            overlay: presenter,
            screenshotStore: ScreenshotStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("flash-restyle-\(UUID().uuidString)", isDirectory: true)
            )
        )
        let marked = await registry.run(
            name: "draw.mark",
            args: [
                "id": .string("m1"),
                "kind": .string("box"),
                "at": .object(["x": .number(100), "y": .number(100)]),
                "to": .object(["x": .number(180), "y": .number(160)]),
                "style": .object(["size": .string("m"), "color": .string("accent")]),
            ]
        )
        try expect(marked.ok, "mark for restyle")
        presenter.showText("Card", near: .point(CGPoint(x: 400, y: 400)), size: .small, pinned: false)

        // "make it red" and "bigger" arrive as draw.edit with the "that" id.
        let red = await registry.run(
            name: "draw.edit",
            args: ["id": .string("that"), "color": .string("red")]
        )
        try expect(red.ok, "draw.edit colour on that")
        try expect(
            model.contents.marks.first?.style == DrawStyle(size: .medium, color: "red"),
            "mark under the pointer changed colour"
        )
        let bigger = await registry.run(
            name: "draw.edit",
            args: ["id": .string("that"), "sizeStep": .number(1)]
        )
        try expect(bigger.ok, "draw.edit sizeStep on that")
        try expect(model.contents.marks.first?.style.size == .large, "mark grew in place")

        // Pointer over the card picks the card; moving left uses the token.
        pointer.current = CGPoint(x: 430, y: 430)
        let left = await registry.run(
            name: "draw.edit",
            args: ["id": .string("that"), "move": .string("left")]
        )
        try expect(left.ok, "draw.edit move on that")
        try expect(
            model.contents.texts.first?.anchor == CGPoint(x: 400 - Tokens.Marks.moveStep, y: 400),
            "card moved left by the token"
        )
        let pinned = await registry.run(
            name: "draw.edit",
            args: ["id": .string("that"), "pinned": .bool(true)]
        )
        try expect(pinned.ok, "pin the card under the pointer")
        try expect(model.contents.texts.first?.pinned == true, "card pinned")
        try expect(model.contents.texts.first?.expiresAt == nil, "pinned card has no expiry")

        // Pointer elsewhere: "that" is the newest item (the card), so closing
        // it removes the card and leaves the mark.
        pointer.current = CGPoint(x: 1_200, y: 800)
        let closed = await registry.run(name: "draw.erase", args: ["id": .string("that")])
        try expect(closed.ok, "close the card")
        try expect(model.contents.texts.isEmpty, "newest card erased")
        try expect(model.contents.marks.count == 1, "mark untouched")
        let closedAgain = await registry.run(name: "draw.erase", args: ["id": .string("all")])
        try expect(closedAgain.ok && model.contents.marks.isEmpty, "erase all still clears marks")
        let closedEmpty = await registry.run(name: "draw.erase", args: ["id": .string("that")])
        try expect(closedEmpty.ok && model.contents.marks.isEmpty, "closing that with nothing is a quiet no-op")

        // Bad new arguments are refused before reaching the overlay.
        let bad = await registry.run(
            name: "draw.edit",
            args: ["id": .string("m1"), "color": .string("chartreuse")]
        )
        try expect(!bad.ok && bad.error == "bad_message", "bad colour")
        let badMove = await registry.run(
            name: "draw.edit",
            args: ["id": .string("m1"), "move": .string("sideways")]
        )
        try expect(!badMove.ok && badMove.error == "bad_message", "bad move")
        let badStep = await registry.run(
            name: "draw.edit",
            args: ["id": .string("m1"), "sizeStep": .number(2)]
        )
        try expect(!badStep.ok && badStep.error == "bad_message", "bad sizeStep")
        let badPin = await registry.run(
            name: "draw.edit",
            args: ["id": .string("m1"), "pinned": .string("yes")]
        )
        try expect(!badPin.ok && badPin.error == "bad_message", "bad pinned")
    }

    // MARK: Tool catalog wiring

    /// The real `FlashTools` catalog drives a real `OverlayPresenter` (with
    /// injected screens and no windows) for all four overlay tools.
    private static func checkToolCatalogWiring() async throws {
        let main = OverlayScreen(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2
        )
        let right = OverlayScreen(
            displayID: 2,
            frame: CGRect(x: 1440, y: 0, width: 1280, height: 800),
            scale: 2
        )
        let model = OverlayModel()
        let presenter = OverlayPresenter(
            model: model,
            screensProvider: { [main, right] },
            primaryHeightProvider: { 900 },
            reduceMotion: { false },
            resolveElement: { reference in
                reference == "#12" ? CGPoint(x: 24, y: 36) : nil
            }
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-overlay-checks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = ToolRegistry()
        FlashTools.registerAll(
            in: registry,
            overlay: presenter,
            screenshotStore: ScreenshotStore(directory: directory)
        )
        for name in ["cursor.point", "draw.mark", "draw.edit", "draw.erase"] {
            try expect(registry.names.contains(name), "catalog includes \(name)")
        }

        // cursor.point to a global point on the second display, with a label.
        let pointed = await registry.run(
            name: "cursor.point",
            args: [
                "target": .object(["x": .number(1700), "y": .number(120)]),
                "label": .string("Click Send"),
            ]
        )
        try expect(pointed.ok, "cursor.point succeeded")
        try expect(model.contents.cursor.isVisible, "cursor visible after cursor.point")
        try expect(model.contents.cursor.label == "Click Send", "cursor label")
        try expect(
            model.contents.cursor.position == CGPoint(x: 1700, y: 120),
            "cursor target was \(String(describing: model.contents.cursor.position))"
        )

        // Element targets resolve through the presenter's hook.
        let elementPointed = await registry.run(
            name: "cursor.point",
            args: ["target": .string("#12")]
        )
        try expect(elementPointed.ok, "element cursor.point succeeded")
        try expect(
            model.contents.cursor.position == CGPoint(x: 24, y: 36),
            "element target resolved to \(String(describing: model.contents.cursor.position))"
        )

        // draw.mark adds a box on the second display; a repeat ID replaces it.
        let marked = await registry.run(
            name: "draw.mark",
            args: [
                "id": .string("m1"),
                "kind": .string("box"),
                "at": .object(["x": .number(1500), "y": .number(100)]),
                "to": .object(["x": .number(1800), "y": .number(240)]),
                "style": .object(["size": .string("l"), "color": .string("blue")]),
            ]
        )
        try expect(marked.ok, "draw.mark succeeded")
        try expect(model.contents.marks.count == 1, "one mark added")
        try expect(
            model.contents.marks.first?.at == CGPoint(x: 1500, y: 100),
            "mark at \(String(describing: model.contents.marks.first?.at))"
        )
        try expect(
            model.contents.marks.first?.style == DrawStyle(size: .large, color: "blue"),
            "mark style"
        )

        // draw.edit restyles and moves it; both endpoints translate.
        let edited = await registry.run(
            name: "draw.edit",
            args: [
                "id": .string("m1"),
                "style": .object(["size": .string("s"), "color": .string("red")]),
                "at": .object(["x": .number(1460), "y": .number(60)]),
            ]
        )
        try expect(edited.ok, "draw.edit succeeded")
        try expect(model.contents.marks.first?.at == CGPoint(x: 1460, y: 60), "mark moved")
        try expect(
            model.contents.marks.first?.to == CGPoint(x: 1760, y: 200),
            "mark to translated to \(String(describing: model.contents.marks.first?.to))"
        )
        try expect(
            model.contents.marks.first?.style == DrawStyle(size: .small, color: "red"),
            "mark restyled"
        )

        // draw.erase removes one mark, and "all" clears the rest.
        let erased = await registry.run(name: "draw.erase", args: ["id": .string("m1")])
        try expect(erased.ok, "draw.erase one succeeded")
        try expect(model.contents.marks.isEmpty, "mark erased")
        let second = await registry.run(
            name: "draw.mark",
            args: [
                "id": .string("m2"),
                "kind": .string("circle"),
                "at": .object(["x": .number(40), "y": .number(40)]),
                "to": .object(["x": .number(90), "y": .number(40)]),
            ]
        )
        try expect(second.ok, "second mark added")
        let erasedAll = await registry.run(name: "draw.erase", args: ["id": .string("all")])
        try expect(erasedAll.ok, "draw.erase all succeeded")
        try expect(model.contents.marks.isEmpty, "all marks erased")

        // Bad arguments never reach the overlay.
        let bad = await registry.run(
            name: "draw.mark",
            args: [
                "id": .string("m3"),
                "kind": .string("box"),
                "at": .object(["x": .number(1), "y": .number(2)]),
                "style": .object(["color": .string("#ff0000")]),
            ]
        )
        try expect(!bad.ok && bad.error == "bad_message", "raw colour rejected")
        let badPoint = await registry.run(name: "cursor.point", args: ["target": .string("nope")])
        try expect(!badPoint.ok && badPoint.error == "bad_message", "bad target rejected")
        try expect(model.contents.marks.isEmpty, "rejected mark did not draw")
        try expect(
            model.contents.cursor.position == CGPoint(x: 24, y: 36),
            "rejected point left the cursor alone"
        )
    }

    // MARK: Helpers

    private static func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    private static func mark(_ id: String, in contents: OverlayContents) throws -> OverlayMark {
        guard let mark = contents.marks.first(where: { $0.id == id }) else {
            throw CheckFailure("missing mark \(id)")
        }
        return mark
    }

    private static func text(_ id: String, in contents: OverlayContents) throws -> OverlayText {
        guard let text = contents.texts.first(where: { $0.id == id }) else {
            throw CheckFailure("missing text \(id)")
        }
        return text
    }
}

@MainActor
private final class MutablePointer {
    var current: CGPoint?

    init(current: CGPoint?) {
        self.current = current
    }
}

@MainActor
private final class MutableScreens {
    var current: [OverlayScreen]

    init(_ screens: [OverlayScreen]) {
        current = screens
    }
}

@MainActor
private final class FakeOverlayWindow: OverlayWindowHandle {
    let screen: OverlayScreen
    let frame: CGRect
    var fronted = false
    var orderedOut = false

    init(screen: OverlayScreen, frame: CGRect) {
        self.screen = screen
        self.frame = frame
    }

    func orderOut(_ sender: Any?) {
        orderedOut = true
    }

    func orderFrontRegardless() {
        fronted = true
    }
}

@MainActor
private final class FakeWindowFactory {
    var created: [FakeOverlayWindow] = []

    func make(screen: OverlayScreen, frame: CGRect) -> any OverlayWindowHandle {
        let window = FakeOverlayWindow(screen: screen, frame: frame)
        created.append(window)
        return window
    }
}

private func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}

private func expectClose(
    _ actual: Double,
    _ expected: Double,
    accuracy: Double,
    _ message: @autoclosure () -> String
) throws {
    if abs(actual - expected) > accuracy {
        throw CheckFailure("\(message()): \(actual) vs \(expected)")
    }
}

private func expectClose(
    _ actual: CGFloat,
    _ expected: CGFloat,
    accuracy: CGFloat,
    _ message: @autoclosure () -> String
) throws {
    if abs(actual - expected) > accuracy {
        throw CheckFailure("\(message()): \(actual) vs \(expected)")
    }
}
