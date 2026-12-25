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
                cursorSize: SettingsKeys.cursorSize.read(),
                systemPointerHeight: NSCursor.arrow.image.size.height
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
    /// The system arrow's height, when AppKit reports it; nil uses the token.
    public let systemPointerHeight: CGFloat?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.overlayOpaqueSurfaces) private var opaqueSurfaces
    @Environment(\.colorSchemeContrast) private var contrast

    public init(
        screen: OverlayScreen,
        contents: OverlayContents,
        now: Date,
        cursorSize: CursorSize,
        systemPointerHeight: CGFloat? = nil
    ) {
        self.screen = screen
        self.contents = contents
        self.now = now
        self.cursorSize = cursorSize
        self.systemPointerHeight = systemPointerHeight
    }

    private var cursorSide: CGFloat {
        CursorMetrics.side(systemPointerHeight: systemPointerHeight, setting: cursorSize)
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
                    cursorSide: cursorSide,
                    increasedContrast: contrast == .increased,
                    in: &local
                )
            }
            .frame(width: screen.frame.width, height: screen.frame.height)
            .clipped()

            ForEach(contents.texts) { text in
                let opacity = contents.textOpacity(text, at: now)
                if opacity > 0 {
                    MeasuredPlacement(kind: .text(anchor: text.anchor), screen: screen) {
                        OnScreenTextCard(
                            text: text,
                            opacity: opacity,
                            reduceTransparency: reduceTransparency || opaqueSurfaces
                        )
                    }
                }
            }

            if let frame = contents.cursor.frame(at: now),
               let label = contents.cursor.label,
               !label.isEmpty,
               frame.opacity > 0 {
                MeasuredPlacement(
                    kind: .label(cursor: frame.point, cursorSide: cursorSide),
                    screen: screen
                ) {
                    CursorLabelView(
                        text: label,
                        reduceTransparency: reduceTransparency || opaqueSurfaces
                    )
                    .opacity(frame.opacity)
                }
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
        cursorSide: CGFloat,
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
            let accent = SystemColorName.accent.color
            context.fill(
                Path(ellipseIn: rect),
                with: .color(accent.opacity(frame.opacity * Tokens.Cursor.rippleFillOpacity))
            )
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(accent.opacity(frame.opacity)),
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
            drawPointer(
                at: frame.point,
                side: cursorSide,
                opacity: frame.opacity,
                increasedContrast: increasedContrast,
                in: &context
            )
        }
    }

    /// The pointer: accent fill, a white outline drawn inside the silhouette
    /// so the tip stays exactly on the hotspot, and a soft shadow that lifts
    /// it off light and dark content alike.
    static func drawPointer(
        at tip: CGPoint,
        side: CGFloat,
        opacity: Double,
        increasedContrast: Bool,
        in context: inout GraphicsContext
    ) {
        let shape = Path(CursorShape.path(size: side, origin: tip))
        let outline = Tokens.Cursor.outline * OverlayStyle.contrastScale(increased: increasedContrast)
        var shadowed = context
        shadowed.opacity = opacity
        shadowed.addFilter(
            .shadow(
                color: Color.black.opacity(Tokens.Cursor.shadowOpacity),
                radius: Tokens.Cursor.shadowRadius,
                x: 0,
                y: Tokens.Cursor.shadowOffset
            )
        )
        shadowed.drawLayer { layer in
            layer.fill(shape, with: .color(SystemColorName.accent.color))
            var rim = layer
            rim.clip(to: shape)
            rim.stroke(
                shape,
                with: .color(Color.white),
                style: StrokeStyle(lineWidth: outline * 2, lineJoin: .round)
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
        // A soft halo in the window background colour under every stroke, so a
        // mark reads on busy content in light and dark.
        let halo = Color(nsColor: .windowBackgroundColor)
            .opacity(opacity * Tokens.Marks.haloOpacity)
        let haloStyle = StrokeStyle(
            lineWidth: strokeWidth + Tokens.Marks.haloWidth * 2,
            lineCap: .round,
            lineJoin: .round
        )
        let ink = GraphicsContext.Shading.color(baseColor.opacity(opacity))

        switch mark.kind {
        case .arrow:
            guard let to = mark.to else { return }
            let parts = MarkGeometry.arrowParts(
                from: mark.at,
                to: to,
                headLength: CursorMotion.arrowHeadLength(for: mark.style.size),
                headAngleDegrees: Tokens.Marks.arrowHeadAngle
            )
            let shaft = Path(parts.shaft)
            let head = Path(parts.head)
            context.stroke(shaft, with: .color(halo), style: haloStyle)
            context.stroke(head, with: .color(halo), style: haloStyle)
            context.stroke(shaft, with: ink, style: lineStyle)
            context.fill(head, with: ink)
            // Round the head's corners to match the shaft's round caps.
            context.stroke(head, with: ink, style: StrokeStyle(lineWidth: strokeWidth / 2, lineJoin: .round))
        case .circle:
            let rect = MarkGeometry.circleRect(
                center: mark.at,
                edge: mark.to,
                minimumRadius: strokeWidth
            )
            let path = Path(ellipseIn: rect)
            context.stroke(path, with: .color(halo), style: haloStyle)
            context.stroke(path, with: ink, style: lineStyle)
        case .box:
            let rect = MarkGeometry.rect(from: mark.at, to: mark.to, minimum: strokeWidth)
            let radius = min(
                Tokens.Marks.cornerRadius,
                min(rect.width, rect.height) / 2
            )
            let path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
            context.stroke(path, with: .color(halo), style: haloStyle)
            context.stroke(path, with: ink, style: lineStyle)
        case .highlight:
            let rect = MarkGeometry.rect(from: mark.at, to: mark.to, minimum: strokeWidth)
            let radius = min(
                Tokens.Marks.cornerRadius,
                min(rect.width, rect.height) / 2
            )
            context.fill(
                Path(roundedRect: rect, cornerRadius: radius, style: .continuous),
                with: .color(baseColor.opacity(opacity * Tokens.Marks.highlightOpacity))
            )
        case .text:
            guard let string = mark.text, !string.isEmpty else { return }
            let styled = Text(string)
                .font(OverlayStyle.font(for: mark.style.size).weight(.semibold))
                .foregroundStyle(baseColor.opacity(opacity))
            var lifted = context
            lifted.addFilter(.shadow(color: halo, radius: Tokens.Marks.haloWidth))
            lifted.draw(styled, at: mark.at, anchor: .topLeading)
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
            .fontWeight(.medium)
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

public extension EnvironmentValues {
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
