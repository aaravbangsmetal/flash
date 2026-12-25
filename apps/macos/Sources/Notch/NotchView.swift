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

    @Namespace private var shapeNamespace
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
            if presentation != .idle {
                surface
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

    // MARK: Surfaces

    @ViewBuilder
    private var surface: some View {
        switch presentation {
        case .idle:
            EmptyView()
        case .listening:
            listeningSurface
        case .thinking:
            thinkingSurface
        case .acting:
            cardSurface { actingContent }
        case .speaking:
            cardSurface { speakingContent }
        case .confirm(let confirm):
            cardSurface { confirmContent(confirm) }
        }
    }

    private var listeningSurface: some View {
        let size = metrics.restSize
        return notchSurface(width: size.width, height: size.height) {
            listeningContent
        }
    }

    private var thinkingSurface: some View {
        let size = metrics.restSize
        return notchSurface(width: size.width, height: size.height) {
            thinkingContent
        }
    }

    private func cardSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        notchSurface(width: metrics.cardWidth, height: nil) {
            cardBody(content: content)
        }
    }

    /// One surface: mixed material or solid notch behind, content in front,
    /// both moving through the same matched-geometry id.
    private func notchSurface<Content: View>(
        width: CGFloat?,
        height: CGFloat?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(width: width, height: height)
            .transition(contentTransition)
            .background(alignment: .top) {
                surfaceBackground
                    .modifier(
                        SurfaceMorph(
                            enabled: !reduceMotion,
                            id: "flash.notch.surface",
                            namespace: shapeNamespace
                        )
                    )
                    .transition(reduceMotion ? contentTransition : .identity)
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(NotchCoordinateSpace.root))
            } action: { rect in
                onFrameChange?(rect)
            }
    }

    @ViewBuilder
    private var surfaceBackground: some View {
        switch metrics.surface {
        case .notch:
            NotchShape(style: .notched).fill(Color.black)
        case .pill:
            if reduceTransparency {
                NotchShape(style: .pill).fill(Color(nsColor: .windowBackgroundColor))
            } else if previewMaterial {
                NotchShape(style: .pill).fill(.regularMaterial)
            } else {
                NotchShape(style: .pill)
                    .fill(Color.clear)
                    .glassEffect(.regular, in: NotchShape(style: .pill))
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
            .frame(height: cutout.height)
        } else {
            HStack(spacing: 0) {
                glyph
                Spacer(minLength: Tokens.Spacing.s)
                VoiceLevelView(level: voiceLevel, reduceMotion: reduceMotion)
            }
            .padding(.horizontal, Tokens.Spacing.m)
            .frame(height: Tokens.Notch.pillHeight)
        }
    }

    @ViewBuilder
    private var thinkingContent: some View {
        Group {
            if let cutout = metrics.cutout {
                HStack(spacing: 0) {
                    glyph.frame(width: Tokens.Notch.earWidth)
                    Color.clear
                        .frame(width: cutout.width)
                        .accessibilityHidden(true)
                    Color.clear
                        .frame(width: Tokens.Notch.earWidth)
                        .accessibilityHidden(true)
                }
                .frame(height: cutout.height)
            } else {
                HStack(spacing: 0) {
                    glyph
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Tokens.Spacing.m)
                .frame(height: Tokens.Notch.pillHeight)
            }
        }
        .overlay(alignment: .bottom) {
            ShimmerEdge(
                cornerRadius: Tokens.Notch.cornerRadius,
                reduceMotion: reduceMotion
            )
        }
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
            HStack(spacing: Tokens.Spacing.s) {
                if !route.isEmpty {
                    Text(route)
                        .font(.caption)
                        .foregroundStyle(secondaryColor)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button("Stop") { onStop() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var speakingContent: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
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
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func confirmContent(_ confirm: NotchConfirm) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                glyph
                Text(confirm.text)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Tokens.Spacing.s) {
                Spacer(minLength: 0)
                Button("Deny") { onConfirm(false) }
                    .keyboardShortcut(.escape, modifiers: [])
                    .buttonStyle(.bordered)
                    .help("Deny (Esc)")
                Button("Allow") { onConfirm(true) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .help("Allow (⌘↩)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Shared pieces

    private var glyph: some View {
        Image(systemName: "sparkles")
            .font(.callout)
            .fontWeight(.semibold)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            glyph
            if !request.isEmpty {
                Text(request)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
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
                    StepRow(step: step)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var secondaryColor: Color {
        contrast == .increased ? .primary : .secondary
    }

    private var morphAnimation: Animation {
        reduceMotion
            ? .easeInOut(duration: Tokens.Notch.contentFade)
            : .smooth(duration: Tokens.Notch.morphDuration)
    }

    private var contentTransition: AnyTransition {
        if reduceMotion {
            return .opacity.animation(.easeInOut(duration: Tokens.Notch.contentFade))
        }
        return .opacity.animation(
            .easeOut(duration: Tokens.Notch.contentFade)
                .delay(Tokens.Notch.contentDelay)
        )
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

private struct SurfaceMorph: ViewModifier {
    let enabled: Bool
    let id: String
    let namespace: Namespace.ID

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.matchedGeometryEffect(id: id, in: namespace)
        } else {
            content
        }
    }
}

@MainActor
private struct StepRow: View {
    let step: NotchStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(color)
                .accessibilityLabel(statusLabel)
            Text(step.label)
                .font(.callout)
                .foregroundStyle(.primary)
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

/// Four capsule bars. A real level from the voice module replaces the resting
/// animation once that is wired; Reduce Motion keeps the bars still.
@MainActor
private struct VoiceLevelView: View {
    let level: Double?
    let reduceMotion: Bool

    private let weights: [CGFloat] = [0.4, 0.85, 0.65, 0.45]

    var body: some View {
        Group {
            if reduceMotion {
                bars(levels: levels(for: level ?? 0.6))
            } else if let level {
                bars(levels: levels(for: level))
            } else {
                TimelineView(.animation) { timeline in
                    bars(levels: restingLevels(at: timeline.date))
                }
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

    private func levels(for value: Double) -> [CGFloat] {
        let clamped = CGFloat(min(1, max(0, value)))
        let scale = 0.25 + 0.75 * clamped
        return weights.map { $0 * scale }
    }

    private func restingLevels(at date: Date) -> [CGFloat] {
        let time = date.timeIntervalSinceReferenceDate
        return weights.enumerated().map { index, weight in
            let wave = 0.5 + 0.5 * sin(time * (3.2 + Double(index) * 0.7) + Double(index) * 1.3)
            return weight * CGFloat(0.35 + 0.65 * wave)
        }
    }
}

/// A short highlight that travels along the lower edge while thinking.
@MainActor
private struct ShimmerEdge: View {
    let cornerRadius: CGFloat
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let shimmerWidth = Tokens.Notch.shimmerWidth
            let shimmerHeight = Tokens.Notch.shimmerHeight
            let inset = cornerRadius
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
                    capsule(width: shimmerWidth, height: shimmerHeight)
                        .position(
                            x: inset + travel * phase(at: timeline.date) + shimmerWidth / 2,
                            y: lineY
                        )
                        .opacity(0.85)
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
        return CGFloat(triangle)
    }
}
