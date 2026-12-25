import AppKit
import Design
import Shared
import SwiftUI

enum NotchCoordinateSpace {
    static let root = "flash.notch.root"
}

private struct NotchPreviewMaterialKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    /// `ImageRenderer` can't draw Liquid Glass yet. `--render` sets this so the
    /// pill captures show the shape as a system material; the live panel uses
    /// `glassEffect`.
    var notchPreviewMaterial: Bool {
        get { self[NotchPreviewMaterialKey.self] }
        set { self[NotchPreviewMaterialKey.self] = newValue }
    }
}

/// Observes the model and drives the notch view. The panel hosts this.
@MainActor
struct NotchRootView: View {
    let model: NotchModel
    let metrics: NotchDisplayMetrics

    var body: some View {
        NotchView(
            metrics: metrics,
            presentation: model.presentation,
            steps: model.steps,
            answer: model.answer,
            request: model.request,
            route: model.route,
            voiceLevel: model.voiceLevel,
            onStop: { model.requestStop() },
            onConfirm: { allow in model.resolveConfirm(allow: allow) },
            onFrameChange: { rect in model.surfaceFrame = rect }
        )
    }
}

/// Every state in docs/design.md › The notch, for a given display geometry.
/// Pure SwiftUI, so `--render` can capture each state offscreen.
@MainActor
public struct NotchView: View {
    public let metrics: NotchDisplayMetrics
    public let presentation: NotchPresentation
    public let steps: [NotchStep]
    public let answer: String
    public let request: String
    public let route: String
    public let voiceLevel: Double?
    public let onStop: () -> Void
    public let onConfirm: (Bool) -> Void
    public let onFrameChange: ((CGRect) -> Void)?

    @Environment(\.colorScheme) private var inheritedColorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.notchPreviewMaterial) private var previewMaterial

    private let contrastOverride: ColorSchemeContrast?
    private let reduceMotionOverride: Bool?
    private let reduceTransparencyOverride: Bool?

    public init(
        metrics: NotchDisplayMetrics,
        presentation: NotchPresentation,
        steps: [NotchStep] = [],
        answer: String = "",
        request: String = "",
        route: String = "",
        voiceLevel: Double? = nil,
        onStop: @escaping () -> Void = {},
        onConfirm: @escaping (Bool) -> Void = { _ in },
        onFrameChange: ((CGRect) -> Void)? = nil,
        contrastOverride: ColorSchemeContrast? = nil,
        reduceMotionOverride: Bool? = nil,
        reduceTransparencyOverride: Bool? = nil
    ) {
        self.metrics = metrics
        self.presentation = presentation
        self.steps = steps
        self.answer = answer
        self.request = request
        self.route = route
        self.voiceLevel = voiceLevel
        self.onStop = onStop
        self.onConfirm = onConfirm
        self.onFrameChange = onFrameChange
        self.contrastOverride = contrastOverride
        self.reduceMotionOverride = reduceMotionOverride
        self.reduceTransparencyOverride = reduceTransparencyOverride
    }

    private var contrast: ColorSchemeContrast {
        contrastOverride ?? systemContrast
    }

    private var reduceMotion: Bool {
        reduceMotionOverride ?? systemReduceMotion
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    public var body: some View {
        ZStack(alignment: .top) {
            if let key = surfaceKey {
                surface(for: key)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(.named(NotchCoordinateSpace.root))
        .environment(\.colorScheme, metrics.hasNotch ? .dark : inheritedColorScheme)
        .animation(morphAnimation, value: presentation)
        .animation(morphAnimation, value: steps)
        .animation(morphAnimation, value: answer)
        .animation(morphAnimation, value: request)
        .animation(morphAnimation, value: route)
        .animation(morphAnimation, value: metrics)
    }

    // MARK: Surface

    /// Which content the one shape holds. Idle on a notched display is the
    /// closed shape, exactly the hardware notch; the pill hides instead.
    private var surfaceKey: NotchSurfaceKey? {
        switch presentation {
        case .idle:
            return metrics.hasNotch ? .closed : nil
        case .listening:
            return .listening
        case .thinking:
            return .thinking
        case .acting:
            return .acting
        case .speaking:
            return .speaking
        case .confirm:
            return .confirm
        }
    }

    private var shapeStyle: NotchShape.Style {
        metrics.hasNotch ? .notched : .pill
    }

    /// One shape for every state. Its frame follows whichever content is
    /// current and its fillet and corner radii are animatable, so opening,
    /// growing into a card and closing are a single spring morph. Content
    /// fades in after the shape leads and fades out quickly before it closes.
    @ViewBuilder
    private func surface(for key: NotchSurfaceKey) -> some View {
        let radii = metrics.surfaceRadii(for: presentation)
        let shape = NotchShape(style: shapeStyle, earRadius: radii.ear, cornerRadius: radii.corner)
        let body = SurfaceStack(current: key) {
            stateContent(for: key)
                .layoutValue(key: NotchSurfaceKeyValue.self, value: key)
                .id(key)
                .transition(contentTransition)
        }
        .clipShape(shape)
        .background(alignment: .top) {
            surfaceBackground(shape)
        }
        .overlay {
            if metrics.surface == .pill, contrast == .increased || reduceTransparency {
                shape.stroke(Color(nsColor: .separatorColor), lineWidth: Tokens.Cursor.outline)
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(NotchCoordinateSpace.root))
        } action: { rect in
            onFrameChange?(rect)
        }

        if reduceMotion {
            // Reduce Motion: states cross-fade in place instead of morphing.
            body
                .id(key)
                .transition(.opacity.animation(.easeInOut(duration: Tokens.Notch.contentFade)))
        } else {
            body
                .transition(
                    .opacity.combined(with: .scale(scale: Tokens.Notch.hideScale, anchor: .top))
                )
        }
    }

    @ViewBuilder
    private func surfaceBackground(_ shape: NotchShape) -> some View {
        switch metrics.surface {
        case .notch:
            // Pure black so the shape is the hardware notch, not a copy of it.
            shape.fill(Color.black)
        case .pill:
            if reduceTransparency {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else if previewMaterial {
                shape.fill(.regularMaterial)
            } else {
                shape
                    .fill(Color.clear)
                    .glassEffect(.regular, in: shape)
            }
        }
    }

    @ViewBuilder
    private func stateContent(for key: NotchSurfaceKey) -> some View {
        switch key {
        case .closed:
            let size = metrics.closedSize ?? .zero
            Color.clear
                .frame(width: size.width, height: size.height)
                .accessibilityHidden(true)
        case .listening:
            listeningContent
                .frame(width: metrics.restSize.width, height: metrics.restSize.height)
        case .thinking:
            thinkingContent
                .frame(width: metrics.restSize.width, height: metrics.restSize.height)
        case .acting:
            cardBody { actingContent }
                .frame(width: metrics.cardWidth)
        case .speaking:
            cardBody { speakingContent }
                .frame(width: metrics.cardWidth)
        case .confirm:
            if case .confirm(let confirm) = presentation {
                cardBody {
                    ConfirmContent(confirm: confirm, secondary: secondaryColor, onConfirm: onConfirm)
                }
                .frame(width: metrics.cardWidth)
            }
        }
    }

    // MARK: Listening and thinking

    @ViewBuilder
    private var listeningContent: some View {
        if let cutout = metrics.cutout {
            HStack(spacing: 0) {
                glyph.frame(width: Tokens.Notch.earWidth)
                Color.clear
                    .frame(width: cutout.width)
                    .accessibilityHidden(true)
                VoiceLevelView(level: voiceLevel, reduceMotion: reduceMotion)
                    .frame(width: Tokens.Notch.earWidth)
            }
            .padding(.horizontal, metrics.contentInset)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Flash is listening")
        } else {
            HStack(spacing: Tokens.Spacing.s) {
                glyph
                Spacer(minLength: Tokens.Spacing.s)
                VoiceLevelView(level: voiceLevel, reduceMotion: reduceMotion)
            }
            .padding(.horizontal, Tokens.Spacing.m)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Flash is listening")
        }
    }

    @ViewBuilder
    private var thinkingContent: some View {
        Group {
            if let cutout = metrics.cutout {
                HStack(spacing: 0) {
                    pulsingGlyph.frame(width: Tokens.Notch.earWidth)
                    Color.clear
                        .frame(width: cutout.width)
                        .accessibilityHidden(true)
                    Color.clear
                        .frame(width: Tokens.Notch.earWidth)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, metrics.contentInset)
            } else {
                HStack(spacing: Tokens.Spacing.s) {
                    pulsingGlyph
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Tokens.Spacing.m)
            }
        }
        .overlay(alignment: .bottom) {
            ShimmerEdge(
                inset: metrics.contentInset + metrics.surfaceRadii(for: .thinking).corner,
                reduceMotion: reduceMotion
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Flash is thinking")
    }

    // MARK: Cards

    private func cardBody<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            if metrics.notchBandHeight > 0 {
                Color.clear
                    .frame(height: metrics.notchBandHeight)
                    .accessibilityHidden(true)
            }
            CappedHeightLayout(maximum: metrics.maxContentHeight) {
                ViewThatFits(in: .vertical) {
                    content()
                    ScrollView(.vertical) {
                        content()
                    }
                    .scrollIndicators(.automatic)
                }
            }
            .padding(.horizontal, metrics.cardHorizontalPadding)
            .padding(.top, metrics.cardTopPadding)
            .padding(.bottom, metrics.cardBottomPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actingContent: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            header
            stepsList
            HStack(alignment: .center, spacing: Tokens.Spacing.s) {
                if !route.isEmpty {
                    Label(route, systemImage: "cpu")
                        .font(.caption)
                        .foregroundStyle(secondaryColor)
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    onStop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Stop (Esc Esc)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var speakingContent: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .center, spacing: Tokens.Spacing.s) {
                glyph
                if !request.isEmpty {
                    Text(request)
                        .font(.callout)
                        .foregroundStyle(secondaryColor)
                        .lineLimit(1)
                }
                Spacer(minLength: Tokens.Spacing.s)
                VoiceLevelView(level: voiceLevel, reduceMotion: reduceMotion)
            }
            if answer.isEmpty {
                HStack(spacing: Tokens.Spacing.s) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Answering")
                        .font(.callout)
                        .foregroundStyle(secondaryColor)
                }
            } else {
                Text(answer)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(Tokens.Spacing.xs / 2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Shared pieces

    private var glyph: some View {
        Image(systemName: "sparkles")
            .font(.callout)
            .fontWeight(.semibold)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }

    private var pulsingGlyph: some View {
        glyph.symbolEffect(.pulse, isActive: !reduceMotion)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            glyph
            Text(request.isEmpty ? "Working on it" : request)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var stepsList: some View {
        if steps.isEmpty {
            HStack(spacing: Tokens.Spacing.s) {
                ProgressView()
                    .controlSize(.small)
                Text("Working")
                    .font(.callout)
                    .foregroundStyle(secondaryColor)
            }
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                ForEach(steps) { step in
                    StepRow(step: step, secondary: secondaryColor, reduceMotion: reduceMotion)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var secondaryColor: Color {
        contrast == .increased ? .primary : .secondary
    }

    /// The shape's spring. Reduce Motion swaps it for the content fade.
    private var morphAnimation: Animation {
        reduceMotion
            ? .easeInOut(duration: Tokens.Notch.contentFade)
            : .smooth(duration: Tokens.Notch.morphDuration, extraBounce: Tokens.Notch.morphBounce)
    }

    /// Content leads out quickly and follows the shape in after a delay.
    private var contentTransition: AnyTransition {
        if reduceMotion {
            return .opacity.animation(.easeInOut(duration: Tokens.Notch.contentFade))
        }
        return .asymmetric(
            insertion: .opacity.animation(
                .easeOut(duration: Tokens.Notch.contentFade)
                    .delay(Tokens.Notch.contentDelay)
            ),
            removal: .opacity.animation(.easeIn(duration: Tokens.Notch.contentFadeOut))
        )
    }
}

/// The content each state puts inside the one notch shape.
enum NotchSurfaceKey: String, Hashable, Sendable {
    case closed
    case listening
    case thinking
    case acting
    case speaking
    case confirm
}

private struct NotchSurfaceKeyValue: LayoutValueKey {
    static let defaultValue: NotchSurfaceKey? = nil
}

/// Sizes to the current state's content only, so content that is fading out
/// never holds the shape open, and centres every child under the top edge.
private struct SurfaceStack: Layout {
    let current: NotchSurfaceKey

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let active = subviews.last { $0[NotchSurfaceKeyValue.self] == current } ?? subviews.last
        return active?.sizeThatFits(.unspecified) ?? .zero
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            subview.place(
                at: CGPoint(x: bounds.midX, y: bounds.minY),
                anchor: .top,
                proposal: ProposedViewSize(size)
            )
        }
    }
}

/// Proposes at most `maximum` height without stretching shorter content.
private struct CappedHeightLayout: Layout {
    let maximum: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cap = max(0, min(proposal.height ?? maximum, maximum))
        let size = child.sizeThatFits(
            ProposedViewSize(width: proposal.width, height: cap)
        )
        return CGSize(
            width: proposal.width ?? size.width,
            height: min(size.height, cap)
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let child = subviews.first else { return }
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

@MainActor
private struct StepRow: View {
    let step: NotchStep
    let secondary: Color
    let reduceMotion: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(color)
                .symbolEffect(.pulse, isActive: step.status == .running && !reduceMotion)
                .accessibilityLabel(statusLabel)
            Text(step.label)
                .font(.callout)
                .foregroundStyle(step.status == .done ? secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var symbol: String {
        switch step.status {
        case .running:
            return "circle.dotted"
        case .done:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch step.status {
        case .running:
            return .accentColor
        case .done:
            return .green
        case .failed:
            return .red
        }
    }

    private var statusLabel: String {
        switch step.status {
        case .running:
            return "Running"
        case .done:
            return "Done"
        case .failed:
            return "Failed"
        }
    }
}

/// Four capsule bars. With a measured level from Voice they move with the
/// user's speech, each bar at its own gentle rhythm so speech never looks like
/// one block; without one they breathe at rest. Reduce Motion keeps them still.
@MainActor
private struct VoiceLevelView: View {
    let level: Double?
    let reduceMotion: Bool

    private let weights: [CGFloat] = [0.45, 0.9, 0.7, 0.5]

    var body: some View {
        Group {
            if reduceMotion {
                bars(levels: weights)
            } else {
                TimelineView(.animation) { timeline in
                    bars(levels: liveLevels(at: timeline.date))
                }
                .animation(.smooth(duration: Tokens.Notch.levelResponse), value: level)
            }
        }
        .accessibilityHidden(true)
    }

    private func bars(levels: [CGFloat]) -> some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.xs) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, value in
                Capsule(style: .continuous)
                    .fill(Color.accentColor)
                    .frame(
                        width: Tokens.Notch.levelBarWidth,
                        height: barHeight(for: value)
                    )
            }
        }
        .frame(height: Tokens.Notch.levelBarHeight)
    }

    private func barHeight(for value: CGFloat) -> CGFloat {
        let clamped = min(1, max(0.15, value))
        return max(Tokens.Notch.levelBarWidth, Tokens.Notch.levelBarHeight * clamped)
    }

    /// Each bar's height: its weight, scaled by the measured level (or a soft
    /// resting level), with a small per-bar wave so the bars feel alive.
    private func liveLevels(at date: Date) -> [CGFloat] {
        let time = date.timeIntervalSinceReferenceDate
        let measured = level.map { CGFloat(min(1, max(0, $0))) }
        let drive = measured.map { 0.3 + 0.7 * $0 } ?? 0.7
        let depth: CGFloat = measured == nil ? 0.45 : 0.3
        return weights.enumerated().map { index, weight in
            let wave = 0.5 + 0.5 * sin(time * (3.2 + Double(index) * 0.7) + Double(index) * 1.3)
            return weight * drive * (1 - depth + depth * CGFloat(wave))
        }
    }
}

/// A short highlight that travels along the lower edge while thinking.
@MainActor
private struct ShimmerEdge: View {
    let inset: CGFloat
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let shimmerWidth = Tokens.Notch.shimmerWidth
            let shimmerHeight = Tokens.Notch.shimmerHeight
            let travel = max(0, width - inset * 2 - shimmerWidth)

            let lineY = height - shimmerHeight / 2 - Tokens.Spacing.xs
            if reduceMotion {
                capsule(width: shimmerWidth, height: shimmerHeight)
                    .position(
                        x: inset + travel / 2 + shimmerWidth / 2,
                        y: lineY
                    )
                    .opacity(0.6)
            } else {
                TimelineView(.animation) { timeline in
                    let phase = phase(at: timeline.date)
                    capsule(width: shimmerWidth, height: shimmerHeight)
                        .position(
                            x: inset + travel * phase + shimmerWidth / 2,
                            y: lineY
                        )
                        // Brightest mid-sweep, softer as it turns at each end.
                        .opacity(0.45 + 0.5 * Double(sin(phase * .pi)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func capsule(width: CGFloat, height: CGFloat) -> some View {
        Capsule(style: .continuous)
            .fill(Color.accentColor)
            .frame(width: width, height: height)
    }

    private func phase(at date: Date) -> CGFloat {
        let duration = Tokens.Notch.shimmerDuration
        let wrapped = date.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: duration) / duration
        let triangle = wrapped < 0.5 ? wrapped * 2 : (1 - wrapped) * 2
        // Ease each sweep so it glides rather than bouncing off the ends.
        return CGFloat(triangle * triangle * (3 - 2 * triangle))
    }
}
