import Design
import Foundation
import Onboarding
import Settings
import SwiftUI

/// P1.6 onboarding checks: step flow, four-step content and render surfaces.
@MainActor
enum OnboardingChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("onboarding.flow") { try checkFlow() }
        registry.add("onboarding.steps") { try checkSteps() }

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
