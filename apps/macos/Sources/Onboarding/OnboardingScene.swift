import Shared
import SwiftUI

public enum OnboardingWindow {
    public static let id = "flash.onboarding"
    public static let title = "Welcome to Flash"
}

/// The first-launch window scene. It opens at launch only while onboarding is
/// unfinished, so later launches go straight to the menu bar.
@MainActor
public struct OnboardingScene<PermissionsStep: View, BrainStep: View>: Scene {
    private let permissionsStep: @MainActor () -> PermissionsStep
    private let brainStep: @MainActor () -> BrainStep
    private let onRevealNotch: @MainActor () -> Void

    public init(
        permissionsStep: @escaping @MainActor () -> PermissionsStep,
        brainStep: @escaping @MainActor () -> BrainStep,
        onRevealNotch: @escaping @MainActor () -> Void = {}
    ) {
        self.permissionsStep = permissionsStep
        self.brainStep = brainStep
        self.onRevealNotch = onRevealNotch
    }

    public var body: some Scene {
        Window(OnboardingWindow.title, id: OnboardingWindow.id) {
            OnboardingView(
                permissionsStep: permissionsStep,
                brainStep: brainStep,
                onRevealNotch: onRevealNotch
            )
        }
        .defaultLaunchBehavior(SettingsKeys.onboardingCompleted.read() ? .suppressed : .presented)
        .windowResizability(.contentSize)
    }
}
