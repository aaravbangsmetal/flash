import AppKit
import Design
import Shared
import SwiftUI

/// The live overlay on one display. Redraws through a timeline only while
/// something is moving or fading; otherwise the window sits still.
public struct OverlayScreenView: View {
    private let screen: OverlayScreen
    private let model: OverlayModel

    public init(screen: OverlayScreen, model: OverlayModel) {
        self.screen = screen
        self.model = model
    }

    public var body: some View {
        TimelineView(.animation(paused: !model.contents.isAnimating(at: Date()))) { timeline in
            OverlayStageView(
                screen: screen,
                contents: model.contents,
                now: timeline.date,
                cursorSize: SettingsKeys.cursorSize.read()
            )
        }
        .frame(width: screen.frame.width, height: screen.frame.height)
    }
}

/// A static snapshot of the overlay for one display. Split from the timeline
/// so the checks and offscreen captures can render it at a fixed moment.
public struct OverlayStageView: View {
    public let screen: OverlayScreen
    public let contents: OverlayContents
    public let now: Date
    public let cursorSize: CursorSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.overlayOpaqueSurfaces) private var opaqueSurfaces
    @Environment(\.colorSchemeContrast) private var contrast

    public init(
        screen: OverlayScreen,
        contents: OverlayContents,
        now: Date,
        cursorSize: CursorSize
    ) {
        self.screen = screen
        self.contents = contents
        self.now = now
        self.cursorSize = cursorSize
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                var local = context
                local.translateBy(x: -screen.frame.minX, y: -screen.frame.minY)
                OverlayCanvas.draw(
                    contents: contents,
                    now: now,
                    reduceMotion: reduceMotion,
                    cursorSize: cursorSize,
                    increasedContrast: contrast == .increased,
                    in: &local
                )
            }
            .frame(width: screen.frame.width, height: screen.frame.height)
            .clipped()

            ForEach(contents.texts) { text in
                let opacity = contents.textOpacity(text, at: now)
                if opacity > 0 {
                    let origin = OverlayLayout.textOrigin(anchor: text.anchor, on: screen)
                    OnScreenTextCard(
                        text: text,
                        opacity: opacity,
                        reduceTransparency: reduceTransparency || opaqueSurfaces
                    )
                    .offset(x: origin.x, y: origin.y)
                }
            }

            if let frame = contents.cursor.frame(at: now),
               let label = contents.cursor.label,
               !label.isEmpty,
               frame.opacity > 0 {
                let origin = OverlayLayout.labelOrigin(
                    cursor: frame.point,
                    on: screen,
                    cursorSize: cursorSize
                )
                CursorLabelView(
                    text: label,
                    reduceTransparency: reduceTransparency || opaqueSurfaces
                )
                    .opacity(frame.opacity)
                    .offset(x: origin.x, y: origin.y)
            }
        }
        .frame(width: screen.frame.width, height: screen.frame.height, alignment: .topLeading)
        .clipped()
        .allowsHitTesting(false)
    }
}

/// Draws ripples, marks and the cursor in protocol global coordinates after
/// the stage translates the canvas into the screen's frame.
enum OverlayCanvas {
    static func draw(
        contents: OverlayContents,
        now: Date,
        reduceMotion: Bool,
        cursorSize: CursorSize,
        increasedContrast: Bool,
        in context: inout GraphicsContext
    ) {
        let contrastScale = OverlayStyle.contrastScale(increased: increasedContrast)

        for ripple in contents.ripples {
            let frame = ripple.frame(at: now, reduceMotion: reduceMotion)
            guard frame.opacity > 0, frame.diameter > 0 else { continue }
            let rect = CGRect(
                x: ripple.center.x - frame.diameter / 2,
                y: ripple.center.y - frame.diameter / 2,
                width: frame.diameter,
                height: frame.diameter
            )
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(SystemColorName.accent.color.opacity(frame.opacity)),
                style: StrokeStyle(lineWidth: Tokens.Cursor.rippleStroke * contrastScale)
            )
        }

        for mark in contents.marks {
            let opacity = contents.markOpacity(mark, at: now)
            guard opacity > 0 else { continue }
            draw(
                mark: mark,
                opacity: opacity,
                increasedContrast: increasedContrast,
                in: &context
            )
        }

        if let frame = contents.cursor.frame(at: now), frame.opacity > 0 {
            let side = Tokens.Cursor.size * CursorMotion.cursorScale(for: cursorSize)
            let shape = Path(CursorShape.path(size: side, origin: frame.point))
            context.fill(
                shape,
                with: .color(SystemColorName.accent.color.opacity(frame.opacity))
            )
            context.stroke(
                shape,
                with: .color(Color.primary.opacity(frame.opacity)),
                style: StrokeStyle(
                    lineWidth: Tokens.Cursor.outline * contrastScale,
                    lineJoin: .round
                )
            )
        }
    }

    private static func draw(
        mark: OverlayMark,
        opacity: Double,
        increasedContrast: Bool,
        in context: inout GraphicsContext
    ) {
        let baseColor = mark.style.systemColor.color
        let strokeWidth = CursorMotion.markStroke(for: mark.style.size)
            * OverlayStyle.contrastScale(increased: increasedContrast)
        let lineStyle = StrokeStyle(
            lineWidth: strokeWidth,
            lineCap: .round,
            lineJoin: .round
        )

        switch mark.kind {
        case .arrow:
            guard let to = mark.to else { return }
            let path = Path(
                MarkGeometry.arrowPath(
                    from: mark.at,
                    to: to,
                    headLength: CursorMotion.arrowHeadLength(for: mark.style.size),
                    headAngleDegrees: Tokens.Marks.arrowHeadAngle
                )
            )
            context.stroke(path, with: .color(baseColor.opacity(opacity)), style: lineStyle)
        case .circle:
            let rect = MarkGeometry.circleRect(
                center: mark.at,
                edge: mark.to,
                minimumRadius: strokeWidth
            )
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(baseColor.opacity(opacity)),
                style: lineStyle
            )
        case .box:
            let rect = MarkGeometry.rect(from: mark.at, to: mark.to, minimum: strokeWidth)
            let radius = min(
                Tokens.Marks.cornerRadius,
                min(rect.width, rect.height) / 2
            )
            context.stroke(
                Path(roundedRect: rect, cornerRadius: radius),
                with: .color(baseColor.opacity(opacity)),
                style: lineStyle
            )
        case .highlight:
            let rect = MarkGeometry.rect(from: mark.at, to: mark.to, minimum: strokeWidth)
            let radius = min(
                Tokens.Marks.cornerRadius,
                min(rect.width, rect.height) / 2
            )
            context.fill(
                Path(roundedRect: rect, cornerRadius: radius),
                with: .color(baseColor.opacity(opacity * Tokens.Marks.highlightOpacity))
            )
        case .text:
            guard let string = mark.text, !string.isEmpty else { return }
            let styled = Text(string)
                .font(OverlayStyle.font(for: mark.style.size))
                .foregroundStyle(baseColor.opacity(opacity))
            context.draw(styled, at: mark.at, anchor: .topLeading)
        }
    }
}

struct OnScreenTextCard: View {
    let text: OverlayText
    let opacity: Double
    let reduceTransparency: Bool

    var body: some View {
        Text(text.text)
            .font(OverlayStyle.font(for: text.size))
            .foregroundStyle(text.color.color)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Tokens.Spacing.m)
            .frame(width: Tokens.Marks.textWidth, alignment: .leading)
            .overlayGlass(
                .regular,
                shape: RoundedRectangle(
                    cornerRadius: Tokens.Marks.cornerRadius,
                    style: .continuous
                ),
                reduceTransparency: reduceTransparency
            )
            .opacity(opacity)
    }
}

struct CursorLabelView: View {
    let text: String
    let reduceTransparency: Bool

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, Tokens.Spacing.m)
            .padding(.vertical, Tokens.Spacing.xs)
            .overlayGlass(
                .regular,
                shape: Capsule(),
                reduceTransparency: reduceTransparency
            )
    }
}

/// Offscreen captures set this because `ImageRenderer` cannot rasterise
/// Liquid Glass; the live windows never do. It selects the same opaque surface
/// Reduce Transparency uses.
private struct OverlayOpaqueSurfacesKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var overlayOpaqueSurfaces: Bool {
        get { self[OverlayOpaqueSurfacesKey.self] }
        set { self[OverlayOpaqueSurfacesKey.self] = newValue }
    }
}

extension View {
    /// Liquid Glass, or an opaque system surface when Reduce Transparency is
    /// on (docs/design.md › Rules).
    @ViewBuilder
    func overlayGlass<S: Shape>(
        _ glass: Glass,
        shape: S,
        reduceTransparency: Bool
    ) -> some View {
        if reduceTransparency {
            // Opaque system surface, with a hairline edge so it still reads
            // against a matching background.
            background(.background, in: shape)
                .overlay(
                    shape.stroke(
                        Color.primary.opacity(0.12),
                        lineWidth: Tokens.Cursor.outline
                    )
                )
        } else {
            glassEffect(glass, in: shape)
        }
    }
}
