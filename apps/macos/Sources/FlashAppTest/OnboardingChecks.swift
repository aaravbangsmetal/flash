import Design
import Foundation
import Notch
import Onboarding
import Settings
import SwiftUI

/// P1.6 onboarding checks: step flow, four-step content, the welcome notch
/// reveal and render surfaces.
@MainActor
enum OnboardingChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("onboarding.flow") { try checkFlow() }
        registry.add("onboarding.steps") { try checkSteps() }
        registry.add("onboarding.reveal-trigger") { try checkRevealTrigger() }
        registry.add("onboarding.reveal-timing") { try checkRevealTiming() }

        let size = CGSize(
            width: Tokens.Onboarding.windowWidth,
            height: Tokens.Onboarding.windowHeight
        )
        for step in OnboardingStep.allCases {
            registry.addSurface("onboarding-\(step.name)", size: size) {
                let fixture = SettingsFixtures.make(brainConnected: step == .brain)
                return AnyView(
                    SnapshotSurface(size: size) {
                        OnboardingView(
                            initialStep: step,
                            permissionsStep: { PermissionsPanel(service: fixture.permissions) },
                            brainStep: { BrainSetupPanel(model: fixture.brain) }
                        )
                    }
                )
            }
        }

        let revealSize = CGSize(
            width: Tokens.Notch.cardWidth + Tokens.Spacing.xl * 2,
            height: Tokens.Notch.pillHeight * 3
        )
        registry.addSurface("onboarding-reveal", size: revealSize) {
            revealCanvas(reduceMotion: false)
        }
        registry.addSurface("onboarding-reveal-reduce-motion", size: revealSize) {
            revealCanvas(reduceMotion: true)
        }
    }

    // MARK: Welcome reveal (#25)

    /// The reveal runs on the first Welcome step of unfinished onboarding,
    /// never after onboarding is done, and only once.
    private static func checkRevealTrigger() throws {
        var trigger = OnboardingRevealTrigger()
        try expectSetting(!trigger.shouldReveal(step: .permissions, completed: false),
                          "the permissions step does not reveal")
        try expectSetting(!trigger.didReveal, "skipping welcome has not spent the reveal")
        try expectSetting(!trigger.shouldReveal(step: .welcome, completed: true),
                          "finished onboarding does not reveal")
        try expectSetting(!trigger.didReveal, "finished onboarding has not spent the reveal")
        try expectSetting(trigger.shouldReveal(step: .welcome, completed: false),
                          "welcome reveals while onboarding is unfinished")
        try expectSetting(trigger.didReveal, "the reveal is marked spent")
        try expectSetting(!trigger.shouldReveal(step: .welcome, completed: false),
                          "welcome reveals only once")
        try expectSetting(!trigger.shouldReveal(step: .permissions, completed: false),
                          "moving on does not reveal again")

        var returned = OnboardingRevealTrigger()
        try expectSetting(returned.shouldReveal(step: .welcome, completed: false), "first welcome")
        try expectSetting(!returned.shouldReveal(step: .welcome, completed: false),
                          "going back to welcome does not reveal again")
    }

    /// The reveal holds the notch open using the spring tokens, and a shorter
    /// cross-fade timeline when Reduce Motion is on.
    private static func checkRevealTiming() throws {
        let normal = NotchRevealPlan(reduceMotion: false)
        let reduced = NotchRevealPlan(reduceMotion: true)
        try expectSetting(!normal.reduceMotion, "the full reveal is not reduced")
        try expectSetting(reduced.reduceMotion, "the reduced reveal is marked")
        try expectSetting(normal == .normal, "init picks the full plan")
        try expectSetting(reduced == .reduced, "init picks the reduced plan")
        try expectSetting(
            normal.duration
                == Tokens.Notch.morphDuration + Tokens.Notch.contentDelay + Tokens.Notch.morphDuration,
            "the full reveal uses the spring tokens, got \(normal.duration)"
        )
        try expectSetting(
            reduced.duration == Tokens.Notch.crossFade + Tokens.Notch.contentDelay + Tokens.Notch.crossFade,
            "the reduced reveal uses the cross-fade tokens, got \(reduced.duration)"
        )
        try expectSetting(normal.duration > 0, "the reveal lasts some time")
        try expectSetting(reduced.duration > 0, "the reduced reveal lasts some time")
        try expectSetting(reduced.duration < normal.duration, "Reduce Motion shortens the reveal")
    }

    private static func revealCanvas(reduceMotion: Bool) -> AnyView {
        let metrics = NotchChecks.notchedScreen
        return AnyView(
            ZStack(alignment: .top) {
                Color(nsColor: .windowBackgroundColor)
                Rectangle()
                    .fill(.quaternary)
                    .frame(height: metrics.hasNotch ? metrics.bandHeight : metrics.menuBarHeight)
                NotchView(
                    metrics: metrics,
                    presentation: .listening,
                    levels: .silent,
                    reduceMotionOverride: reduceMotion ? true : nil
                )
                .padding(.top, metrics.panelTopOffset)
                .environment(\.notchPreviewMaterial, true)
            }
        )
    }

    private static func checkFlow() throws {
        var flow = OnboardingFlow()
        try expectSetting(flow.step == .welcome, "starts at welcome")
        try expectSetting(flow.isFirst && !flow.isLast, "welcome is first")
        try expectSetting(flow.progress == 0.25, "welcome progress")

        try expectSetting(flow.back() == false, "cannot go back from welcome")
        try expectSetting(flow.step == .welcome, "welcome unchanged")

        try expectSetting(flow.advance() == false, "advance welcome")
        try expectSetting(flow.step == .permissions, "step two")
        try expectSetting(flow.advance() == false, "advance permissions")
        try expectSetting(flow.step == .brain, "step three")
        try expectSetting(flow.advance() == false, "advance brain")
        try expectSetting(flow.step == .tryIt, "step four")
        try expectSetting(flow.isLast && !flow.isFirst, "try it is last")
        try expectSetting(flow.progress == 1.0, "last progress")
        try expectSetting(flow.advance() == true, "advance past last means finish")
        try expectSetting(flow.step == .tryIt, "last step stays")

        try expectSetting(flow.back() == true, "back from last")
        try expectSetting(flow.step == .brain, "back to brain")
        try expectSetting(flow.back() == true, "back again")
        try expectSetting(flow.step == .permissions, "back to permissions")
        try expectSetting(flow.back() == true, "back again")
        try expectSetting(flow.step == .welcome, "back to welcome")
        try expectSetting(flow.back() == false, "back stops at welcome")
    }

    private static func checkSteps() throws {
        try expectSetting(OnboardingStep.allCases.count == 4, "four steps")
        try expectSetting(
            OnboardingStep.allCases.map(\.number) == [1, 2, 3, 4],
            "step numbers"
        )
        try expectSetting(
            OnboardingStep.allCases.map(\.name) == ["welcome", "permissions", "brain", "try"],
            "step names"
        )
        try expectSetting(OnboardingStep.count == 4, "step count")
        try expectSetting(!OnboardingWindow.id.isEmpty, "window id")
        try expectSetting(!OnboardingWindow.title.isEmpty, "window title")
    }
}

extension OnboardingStep {
    /// Stable slug for render file names.
    var name: String {
        switch self {
        case .welcome: "welcome"
        case .permissions: "permissions"
        case .brain: "brain"
        case .tryIt: "try"
        }
    }
}
