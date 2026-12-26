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

/// One frozen moment of a transition, for the frame-strip captures. The
/// shape is `progress` of the way between `other` and its natural size
/// (toward it when `entering`, away from it otherwise), and the band and card
/// content are at the given reveal phases.
public struct NotchMotionSample: Equatable, Sendable {
    public let other: CGSize
    public let progress: Double
    public let entering: Bool
    public let bandPhase: Double
    public let bodyPhase: Double

    public init(other: CGSize, progress: Double, entering: Bool, bandPhase: Double, bodyPhase: Double) {
        self.other = other
        self.progress = progress
        self.entering = entering
        self.bandPhase = bandPhase
        self.bodyPhase = bodyPhase
    }
}

/// Observes the model and drives the notch view. The panel hosts this.
@MainActor
struct NotchRootView: View {
    let model: NotchModel
    let metrics: NotchDisplayMetrics

    /// The panel is created on the first state other than idle. Its first
    /// frame shows the closed notch, so even the first open grows out of it.
    @State private var appeared = false

    var body: some View {
        NotchView(
            metrics: metrics,
            presentation: appeared ? model.presentation : .idle,
            steps: model.steps,
            answer: model.answer,
            request: model.request,
            levels: model.levelHistory,
            onStop: { model.requestStop() },
            onConfirm: { allow in model.resolveConfirm(allow: allow) },
            onFrameChange: { rect in model.surfaceFrame = rect }
        )
        .onAppear { appeared = true }
    }
}

/// Every state in docs/design.md › The notch, for a given display geometry.
/// Pure SwiftUI, so `--render` can capture each state offscreen.
///
/// One persistent shape grows out of the hardware notch. Its size comes from
/// a layout that measures the current content in the same pass, so a state
/// change and the size it needs animate in one spring. The band row (state
/// indicator and level bars beside the notch) stays put while the card body
/// below it blurs in and out.
@MainActor
public struct NotchView: View {
    public let metrics: NotchDisplayMetrics
    public let presentation: NotchPresentation
    public let steps: [NotchStep]
    public let answer: String
    public let request: String
    public let levels: LevelHistory
    public let onStop: () -> Void
    public let onConfirm: (Bool) -> Void
    public let onFrameChange: ((CGRect) -> Void)?

    @Environment(\.colorScheme) private var inheritedColorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.notchPreviewMaterial) private var previewMaterial

    /// The mode the shape last settled toward, so a move can tell opening
    /// from closing and pick its spring.
    @State private var settledMode: NotchSurfaceMode = .closed
    @State private var hovering = false
    @State private var pressing = false

    private let contrastOverride: ColorSchemeContrast?
    private let reduceMotionOverride: Bool?
    private let reduceTransparencyOverride: Bool?
    private let sample: NotchMotionSample?

    public init(
        metrics: NotchDisplayMetrics,
        presentation: NotchPresentation,
        steps: [NotchStep] = [],
        answer: String = "",
        request: String = "",
        levels: LevelHistory = .silent,
        onStop: @escaping () -> Void = {},
        onConfirm: @escaping (Bool) -> Void = { _ in },
        onFrameChange: ((CGRect) -> Void)? = nil,
        contrastOverride: ColorSchemeContrast? = nil,
        reduceMotionOverride: Bool? = nil,
        reduceTransparencyOverride: Bool? = nil,
        sample: NotchMotionSample? = nil
    ) {
        self.metrics = metrics
        self.presentation = presentation
        self.steps = steps
        self.answer = answer
        self.request = request
        self.levels = levels
        self.onStop = onStop
        self.onConfirm = onConfirm
        self.onFrameChange = onFrameChange
        self.contrastOverride = contrastOverride
        self.reduceMotionOverride = reduceMotionOverride
        self.reduceTransparencyOverride = reduceTransparencyOverride
        self.sample = sample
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

    private var plan: NotchSurfacePlan {
        // The notch is a live status surface only: it never shows a request,
        // steps, an answer or a question. Text goes on screen only when the
        // user asks for it; confirmations live next to the cursor.
        if case .confirm = presentation {
            return NotchSurfacePlan(presentation: .thinking, request: "", steps: [], answer: "")
        }
        return NotchSurfacePlan(presentation: presentation, request: "", steps: [], answer: "")
    }

    /// The pill has no closed shape; it hides instead.
    private var isVisible: Bool {
        plan.mode != .closed || metrics.hasNotch
    }

    public var body: some View {
        let plan = plan
        ZStack(alignment: .top) {
            if isVisible {
                surface(plan: plan)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(.named(NotchCoordinateSpace.root))
        .environment(\.colorScheme, metrics.hasNotch ? .dark : inheritedColorScheme)
        // The inner animation wins when both change, so a state change that
        // opens or closes the shape uses its spring, not the resize spring.
        .animation(
            NotchMotion.animation(from: settledMode, to: plan.mode, reduceMotion: reduceMotion),
            value: MotionKey(mode: plan.mode, presentation: presentation, metrics: metrics)
        )
        .animation(
            NotchMotion.animation(from: plan.mode, to: plan.mode, reduceMotion: reduceMotion),
            value: ContentKey(steps: steps, answer: answer, request: request)
        )
        .onChange(of: plan.mode, initial: true) { _, mode in
            settledMode = mode
            if !plan.isInteractive {
                hovering = false
                pressing = false
            }
        }
    }

    // MARK: Surface

    private var shapeStyle: NotchShape.Style {
        metrics.hasNotch ? .notched : .pill
    }

    private var shape: NotchShape {
        NotchShape(style: shapeStyle, base: metrics.baseSize)
    }

    /// The pointer feedback on an open, interactive card: the black surface
    /// swells slightly under the pointer and eases back while pressed.
    private var grow: CGFloat {
        guard sample == nil, plan.isInteractive, !reduceMotion else { return 0 }
        if pressing { return Tokens.Notch.pressGrow }
        return hovering ? Tokens.Notch.hoverGrow : 0
    }

    @ViewBuilder
    private func surface(plan: NotchSurfacePlan) -> some View {
        let layout = NotchSurfaceLayout(
            mode: plan.mode,
            closedSize: metrics.closedSize ?? .zero,
            compactSize: metrics.compactSize,
            cardWidth: metrics.cardWidth,
            maxHeight: metrics.cardMaxHeight,
            bandHeight: metrics.bandHeight,
            sample: sample
        )
        let body = layout {
            if plan.mode != .closed {
                band(plan: plan)
                    .modifier(NotchContentReveal(phase: sample?.bandPhase ?? 1))
                    .layoutValue(key: NotchSurfaceRole.self, value: .band)
                    .transition(NotchMotion.contentTransition(reduceMotion: reduceMotion))
            }
            if plan.mode == .expanded, let section = plan.section {
                cardBody(section: section)
                    .modifier(NotchContentReveal(phase: sample?.bodyPhase ?? 1))
                    .layoutValue(key: NotchSurfaceRole.self, value: .body)
                    .transition(NotchMotion.contentTransition(reduceMotion: reduceMotion))
            }
        }
        .clipShape(shape)
        .background(alignment: .top) {
            surfaceBackground
                .padding(.horizontal, -grow)
                .padding(.bottom, -grow)
                .animation(.spring(NotchMotion.openSpring), value: grow)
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
        .onHover { inside in
            hovering = inside && plan.isInteractive
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in pressing = plan.isInteractive }
                .onEnded { _ in pressing = false }
        )
        .accessibilityElement(children: .contain)

        if reduceMotion {
            // Reduce Motion: each mode is its own surface that cross-fades in
            // place, so nothing springs or grows.
            body
                .id(plan.mode)
                .transition(.opacity.animation(.easeInOut(duration: Tokens.Notch.crossFade)))
        } else {
            body
                .transition(
                    .opacity.combined(with: .scale(scale: Tokens.Notch.hideScale, anchor: .top))
                )
        }
    }

    @ViewBuilder
    private var surfaceBackground: some View {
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

    // MARK: Band

    /// The row beside the hardware notch: the state indicator on the left
    /// shoulder and the level bars or progress on the right. It keeps the
    /// same place in the compact and the open shape, so it never jumps.
    @ViewBuilder
    private func band(plan: NotchSurfacePlan) -> some View {
        Group {
            if let cutout = metrics.cutout {
                HStack(spacing: 0) {
                    indicator(plan.indicator)
                        .frame(width: metrics.slotWidth)
                    Color.clear
                        .frame(width: cutout.width)
                        .accessibilityHidden(true)
                    accessory(plan.accessory)
                        .frame(width: metrics.slotWidth)
                }
                .frame(width: metrics.compactSize.width, height: cutout.height)
            } else {
                // No hardware to stay beside: the pill's row spans the shape,
                // so open, the indicator lines up with the card's text and
                // moves with the edge as the pill grows.
                let open = plan.mode == .expanded
                HStack(spacing: Tokens.Spacing.s) {
                    indicator(plan.indicator)
                    Spacer(minLength: Tokens.Spacing.s)
                    accessory(plan.accessory)
                }
                .padding(.horizontal, open ? metrics.cardHorizontalPadding : Tokens.Spacing.m)
                .frame(width: open ? metrics.cardWidth : metrics.compactSize.width, height: metrics.bandHeight)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(plan.indicator?.accessibilityLabel ?? NotchAccessibility.confirmBandLabel)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder
    private func indicator(_ indicator: NotchIndicator?) -> some View {
        if let indicator {
            Image(systemName: indicator.symbol)
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.pulse, isActive: indicator == .thinking && !reduceMotion && sample == nil)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func accessory(_ accessory: NotchAccessory) -> some View {
        switch accessory {
        case .none:
            EmptyView()
        case .levels:
            LevelBarsView(levels: levels, reduceMotion: reduceMotion)
        case .progress:
            ActivityIndicator(active: !reduceMotion && sample == nil)
                .font(.subheadline)
                .foregroundStyle(secondaryColor)
        }
    }

    // MARK: Card

    private func cardBody(section: NotchCardSection) -> some View {
        CappedHeightLayout(maximum: metrics.maxContentHeight) {
            ViewThatFits(in: .vertical) {
                cardContent(section: section)
                ScrollView(.vertical) {
                    cardContent(section: section)
                }
                .scrollIndicators(.automatic)
            }
        }
        .padding(.horizontal, metrics.cardHorizontalPadding)
        .padding(.top, metrics.cardTopPadding)
        .padding(.bottom, metrics.cardBottomPadding)
        .frame(width: metrics.cardWidth, alignment: .topLeading)
    }

    /// The request stays put on top while the section below cross-fades in
    /// place, so moving from your words to steps to the answer never jumps.
    private func cardContent(section: NotchCardSection) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            if section != .confirm {
                header(section: section)
            }
            ZStack(alignment: .topLeading) {
                sectionContent(section)
                    .id(section)
                    .transition(NotchMotion.crossFade)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func header(section: NotchCardSection) -> some View {
        let showsStop = section == .steps || section == .answer
        let title = request.isEmpty ? placeholderTitle(for: section) : request
        if !title.isEmpty || showsStop {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(
                        NotchAccessibility.titleLabel(title, placeholder: request.isEmpty)
                    )
                if showsStop {
                    stopButton
                }
            }
        }
    }

    private func placeholderTitle(for section: NotchCardSection) -> String {
        switch section {
        case .steps:
            return "Working on it"
        case .request, .answer, .confirm:
            return ""
        }
    }

    /// Esc Esc stops from the keyboard; this is the pointer and VoiceOver
    /// way to do the same, so it stays, reduced to one quiet control.
    private var stopButton: some View {
        Button {
            onStop()
        } label: {
            Label("Stop", systemImage: "stop.fill")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .help("Stop (Esc Esc)")
        .accessibilityLabel(NotchAccessibility.stopLabel)
        .accessibilityHint(NotchAccessibility.stopHint)
    }

    @ViewBuilder
    private func sectionContent(_ section: NotchCardSection) -> some View {
        switch section {
        case .request:
            EmptyView()
        case .steps:
            stepsList
        case .answer:
            if !answer.isEmpty {
                Text(answer)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(Tokens.Spacing.xs / 2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(NotchAccessibility.answerLabel(answer))
            }
        case .confirm:
            if case .confirm(let confirm) = presentation {
                ConfirmContent(confirm: confirm, secondary: secondaryColor, onConfirm: onConfirm)
            }
        }
    }

    @ViewBuilder
    private var stepsList: some View {
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                ForEach(steps) { step in
                    StepRow(
                        step: step,
                        secondary: secondaryColor,
                        animated: !reduceMotion && sample == nil
                    )
                    .transition(NotchMotion.crossFade)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(NotchAccessibility.stepsLabel)
        }
    }

    private var secondaryColor: Color {
        contrast == .increased ? .primary : .secondary
    }
}

private struct MotionKey: Equatable {
    let mode: NotchSurfaceMode
    let presentation: NotchPresentation
    let metrics: NotchDisplayMetrics
}

private struct ContentKey: Equatable {
    let steps: [NotchStep]
    let answer: String
    let request: String
}

/// Which part of the surface a child is.
private enum NotchSurfaceRoleValue: Sendable {
    case band
    case body
}

private struct NotchSurfaceRole: LayoutValueKey {
    static let defaultValue: NotchSurfaceRoleValue? = nil
}

/// Sizes the shape to its mode and to the current card content, measured in
/// the same layout pass, so a change and its new size animate together.
/// Content that is fading out is still placed but never holds the shape
/// open, and everything hangs from the top edge, centred under the notch.
private struct NotchSurfaceLayout: Layout {
    let mode: NotchSurfaceMode
    let closedSize: CGSize
    let compactSize: CGSize
    let cardWidth: CGFloat
    let maxHeight: CGFloat
    let bandHeight: CGFloat
    let sample: NotchMotionSample?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = naturalSize(subviews: subviews)
        guard let sample else { return natural }
        let from = sample.entering ? sample.other : natural
        let to = sample.entering ? natural : sample.other
        let t = CGFloat(sample.progress)
        return CGSize(
            width: max(0, from.width + (to.width - from.width) * t),
            height: max(0, from.height + (to.height - from.height) * t)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            switch subview[NotchSurfaceRole.self] {
            case .body:
                let size = bodySize(subview)
                subview.place(
                    at: CGPoint(x: bounds.midX, y: bounds.minY + bandHeight),
                    anchor: .top,
                    proposal: ProposedViewSize(size)
                )
            case .band, nil:
                let size = subview.sizeThatFits(.unspecified)
                subview.place(
                    at: CGPoint(x: bounds.midX, y: bounds.minY),
                    anchor: .top,
                    proposal: ProposedViewSize(size)
                )
            }
        }
    }

    private func naturalSize(subviews: Subviews) -> CGSize {
        switch mode {
        case .closed:
            return closedSize
        case .compact:
            return compactSize
        case .expanded:
            // The newest body is the current one; an older one is leaving.
            let body = subviews.last { $0[NotchSurfaceRole.self] == .body }
            let height = body.map { bodySize($0).height } ?? 0
            return CGSize(width: cardWidth, height: min(maxHeight, bandHeight + height))
        }
    }

    private func bodySize(_ subview: LayoutSubview) -> CGSize {
        let size = subview.sizeThatFits(
            ProposedViewSize(width: cardWidth, height: max(0, maxHeight - bandHeight))
        )
        return CGSize(width: cardWidth, height: size.height)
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

/// The system's own progress symbol, animated by the system's variable
/// colour effect while active and still otherwise.
@MainActor
private struct ActivityIndicator: View {
    let active: Bool

    var body: some View {
        Image(systemName: "progress.indicator")
            .symbolEffect(.variableColor.iterative.dimInactiveLayers.nonReversing, isActive: active)
            .accessibilityHidden(true)
    }
}

/// A step: a live activity indicator while it runs, then a calm check in
/// secondary text when done. Only a failure uses colour.
@MainActor
private struct StepRow: View {
    let step: NotchStep
    let secondary: Color
    let animated: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            statusImage
                .font(.callout)
                .fontWeight(.semibold)
                .frame(width: Tokens.Spacing.l)
                .accessibilityHidden(true)
            Text(step.label)
                .font(.callout)
                .fontWeight(step.status == .running ? .medium : .regular)
                .foregroundStyle(step.status == .running ? .primary : secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.label)
        .accessibilityValue(NotchAccessibility.stepStatusLabel(step.status))
        .animation(.easeInOut(duration: Tokens.Notch.crossFade), value: step.status)
    }

    @ViewBuilder
    private var statusImage: some View {
        switch step.status {
        case .running:
            ActivityIndicator(active: animated)
                .foregroundStyle(.primary)
        case .done:
            Image(systemName: "checkmark")
                .foregroundStyle(secondary)
        case .failed:
            Image(systemName: "xmark")
                .foregroundStyle(.red)
        }
    }
}

/// The level bars: bar `i` is the measured level `i` publishes ago, newest
/// next to the notch, eased over one publish. They are flat and still when
/// there is no audio, and nothing moves that the voice didn't move.
@MainActor
struct LevelBarsView: View {
    let levels: LevelHistory
    let reduceMotion: Bool

    var body: some View {
        let heights = LevelHistory.barHeights(levels.samples)
        HStack(alignment: .center, spacing: Tokens.Notch.levelBarSpacing) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(Color.primary)
                    .frame(width: Tokens.Notch.levelBarWidth, height: heights[index])
            }
        }
        .frame(height: Tokens.Notch.levelBarHeight)
        // Reduce Motion: bars still report the level, without easing.
        .animation(reduceMotion ? nil : .smooth(duration: Tokens.Notch.levelResponse), value: heights)
        .accessibilityHidden(true)
    }
}
