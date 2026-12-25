import Design
import Foundation
import Shared
import SwiftUI

/// Sample overlay contents for the light and dark captures. It renders
/// through the same `OverlayStageView` the live windows use, so the captures
/// show the real cursor, label, ripple, marks and text card.
public struct OverlayPreviewView: View {
    public enum Mode: Sendable {
        case marks
        case text
        /// A label and a card against the right and bottom edges, clamped.
        case edges
    }

    public let mode: Mode
    private let screen = OverlayScreen(
        displayID: 1,
        frame: CGRect(x: 0, y: 0, width: 408, height: 420),
        scale: 2
    )
    private let now = Date(timeIntervalSinceReferenceDate: 1_000)

    public init(mode: Mode = .marks) {
        self.mode = mode
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(.background)
            OverlayStageView(
                screen: screen,
                contents: contents,
                now: now,
                cursorSize: .medium
            )
        }
        .frame(width: screen.frame.width, height: screen.frame.height)
        // ImageRenderer cannot rasterise Liquid Glass, so the offscreen
        // captures use the opaque Reduce Transparency surface instead.
        .environment(\.overlayOpaqueSurfaces, true)
    }

    private var contents: OverlayContents {
        switch mode {
        case .marks:
            return marksContents()
        case .text:
            return textContents()
        case .edges:
            return edgeContents()
        }
    }

    private func marksContents() -> OverlayContents {
        var contents = OverlayContents()
        contents.placeCursor(at: CGPoint(x: 96, y: 328))
        contents.point(
            at: CGPoint(x: 256, y: 146),
            label: "Click Send",
            now: now.addingTimeInterval(-1.5),
            reduceMotion: false
        )
        _ = contents.addRipple(at: CGPoint(x: 256, y: 146), now: now.addingTimeInterval(-0.2))
        contents.addMark(
            id: "arrow",
            kind: .arrow,
            at: CGPoint(x: 44, y: 72),
            to: CGPoint(x: 156, y: 128),
            style: DrawStyle(size: .medium, color: "blue"),
            now: now.addingTimeInterval(-1)
        )
        contents.addMark(
            id: "circle",
            kind: .circle,
            at: CGPoint(x: 92, y: 196),
            to: CGPoint(x: 128, y: 196),
            style: DrawStyle(size: .medium, color: "red"),
            now: now.addingTimeInterval(-1)
        )
        contents.addMark(
            id: "box",
            kind: .box,
            at: CGPoint(x: 40, y: 252),
            to: CGPoint(x: 172, y: 322),
            style: DrawStyle(size: .large, color: "green"),
            now: now.addingTimeInterval(-1)
        )
        contents.addMark(
            id: "highlight",
            kind: .highlight,
            at: CGPoint(x: 190, y: 238),
            to: CGPoint(x: 362, y: 272),
            style: DrawStyle(size: .medium, color: "yellow"),
            now: now.addingTimeInterval(-1)
        )
        contents.addMark(
            id: "label",
            kind: .text,
            at: CGPoint(x: 52, y: 356),
            text: "Note this",
            style: DrawStyle(size: .large, color: "purple"),
            now: now.addingTimeInterval(-1)
        )
        return contents
    }

    private func edgeContents() -> OverlayContents {
        var contents = OverlayContents()
        contents.placeCursor(at: CGPoint(x: 360, y: 60))
        contents.point(
            at: CGPoint(x: 360, y: 60),
            label: "Click Download",
            now: now.addingTimeInterval(-1.5),
            reduceMotion: false
        )
        _ = contents.addText(
            text: "This card was anchored at the bottom-right corner and moved up and left to stay on screen.",
            anchor: CGPoint(x: 400, y: 410),
            size: .medium,
            pinned: true,
            now: now.addingTimeInterval(-1)
        )
        return contents
    }

    private func textContents() -> OverlayContents {
        var contents = OverlayContents()
        contents.placeCursor(at: CGPoint(x: 84, y: 88))
        contents.point(
            at: CGPoint(x: 84, y: 88),
            label: "Typing…",
            now: now.addingTimeInterval(-1.5),
            reduceMotion: false
        )
        contents.addMark(
            id: "highlight",
            kind: .highlight,
            at: CGPoint(x: 60, y: 132),
            to: CGPoint(x: 338, y: 172),
            style: DrawStyle(size: .medium, color: "yellow"),
            now: now.addingTimeInterval(-1)
        )
        _ = contents.addText(
            text: "Here's what I found on this page.",
            anchor: CGPoint(x: 110, y: 150),
            size: .large,
            pinned: true,
            now: now.addingTimeInterval(-1)
        )
        return contents
    }
}

/// Flash's pointer enlarged on light, dark and coloured backgrounds, with a
/// crosshair on each target point to show the tip is the hotspot.
public struct CursorPointerPreview: View {
    private let tiles: [Color] = [
        Color(nsColor: .windowBackgroundColor),
        Color(nsColor: .textBackgroundColor),
        Color(nsColor: .systemGray),
        Color(nsColor: .systemBlue),
        Color(nsColor: .systemYellow),
    ]

    public init() {}

    public var body: some View {
        let side = Tokens.Cursor.size * Tokens.Marks.sizeExtraLargeScale * 2
        HStack(spacing: 0) {
            ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                Canvas { context, size in
                    let tip = CGPoint(x: size.width / 2 - side / 4, y: size.height / 2 - side / 2)
                    var cross = Path()
                    cross.move(to: CGPoint(x: tip.x - Tokens.Spacing.s, y: tip.y))
                    cross.addLine(to: CGPoint(x: tip.x + Tokens.Spacing.s, y: tip.y))
                    cross.move(to: CGPoint(x: tip.x, y: tip.y - Tokens.Spacing.s))
                    cross.addLine(to: CGPoint(x: tip.x, y: tip.y + Tokens.Spacing.s))
                    var local = context
                    OverlayCanvas.drawPointer(
                        at: tip,
                        side: side,
                        opacity: 1,
                        increasedContrast: false,
                        in: &local
                    )
                    context.stroke(cross, with: .color(.red), lineWidth: 1)
                    // The real-size pointer below, as it appears on screen.
                    var small = context
                    OverlayCanvas.drawPointer(
                        at: CGPoint(x: size.width / 2 - Tokens.Cursor.size / 4, y: size.height - Tokens.Cursor.size * 2),
                        side: Tokens.Cursor.size,
                        opacity: 1,
                        increasedContrast: false,
                        in: &small
                    )
                }
                .background(tile)
            }
        }
    }
}
