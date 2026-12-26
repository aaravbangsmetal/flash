import Accessibility
import Design
import Shared
import SwiftUI

/// The first-launch window: welcome, permissions, brain, and try it. The
/// permission rows and brain setup come from Settings so both surfaces share
/// one implementation.
@MainActor
public struct OnboardingView<PermissionsStep: View, BrainStep: View>: View {
    private let permissionsStep: @MainActor () -> PermissionsStep
    private let brainStep: @MainActor () -> BrainStep
    private let onRevealNotch: @MainActor () -> Void

    @State private var flow: OnboardingFlow
    @State private var revealTrigger = OnboardingRevealTrigger()
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorSchemeContrast) private var contrast

    public init(
        initialStep: OnboardingStep = .welcome,
        permissionsStep: @escaping @MainActor () -> PermissionsStep,
        brainStep: @escaping @MainActor () -> BrainStep,
        onRevealNotch: @escaping @MainActor () -> Void = {}
    ) {
        self.permissionsStep = permissionsStep
        self.brainStep = brainStep
        self.onRevealNotch = onRevealNotch
        _flow = State(initialValue: OnboardingFlow(step: initialStep))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footer
        }
        .padding(Tokens.Spacing.xl)
        .frame(
            width: Tokens.Onboarding.windowWidth,
            height: Tokens.Onboarding.windowHeight,
            alignment: .topLeading
        )
        .task(id: flow.step) {
            guard revealTrigger.shouldReveal(
                step: flow.step,
                completed: SettingsKeys.onboardingCompleted.read()
            ) else { return }
            onRevealNotch()
        }
        .onChange(of: flow.step) { _, step in
            AccessibilityNotification.Announcement(
                OnboardingAccessibility.stepAnnouncement(for: step)
            ).post()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(headline)
                    .font(.largeTitle)
                    .accessibilityHeading(.h1)
                Spacer(minLength: Tokens.Spacing.s)
                if !flow.isLast {
                    Button("Skip") {
                        complete()
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(secondaryText)
                    .keyboardShortcut(OnboardingAccessibility.skipShortcut)
                    .accessibilityHint(OnboardingAccessibility.skipHint)
                }
            }
            Text(subhead)
                .font(.body)
                .foregroundStyle(secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            ProgressView(value: flow.progress)
                .progressViewStyle(.linear)
                .frame(width: Tokens.Onboarding.progressWidth)
                .accessibilityLabel(OnboardingAccessibility.progressLabel)
                .accessibilityValue(OnboardingAccessibility.progressValue(for: flow.step))
        }
    }

    @ViewBuilder
    private var content: some View {
        switch flow.step {
        case .welcome:
            welcomeContent
        case .permissions:
            permissionsStep()
        case .brain:
            brainStep()
        case .tryIt:
            tryItContent
        }
    }

    private var welcomeContent: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text("Flash lives in your notch")
                    .font(.title3)
                Text("It appears at the top of the screen when you start a session, and gets out of your way when you're done.")
                    .font(.callout)
                    .foregroundStyle(secondaryText)
            }
            Text("Tap ⌃⌥ any time to start. Say what you want, and Flash does it on your Mac: opening apps, writing text, pointing at things.")
                .font(.body)
                .accessibilityLabel(
                    OnboardingAccessibility.spoken(
                        "Tap ⌃⌥ any time to start. Say what you want, and Flash does it on your Mac: opening apps, writing text, pointing at things."
                    )
                )
            Spacer(minLength: 0)
        }
    }

    private var tryItContent: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(alignment: .center, spacing: Tokens.Spacing.l) {
                Image(systemName: "keyboard")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                    .padding(Tokens.Spacing.l)
                    .glassEffect(in: RoundedRectangle(cornerRadius: Tokens.Layout.cardRadius, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                    Text("Tap ⌃⌥")
                        .font(.headline)
                        .accessibilityLabel(OnboardingAccessibility.spoken("Tap ⌃⌥"))
                    Text("Then say:")
                        .foregroundStyle(secondaryText)
                    Text("“open Notes and write hello”")
                        .font(.title3)
                }
            }
            Text("You can change permissions, models and everything else later in Settings.")
                .font(.callout)
                .foregroundStyle(secondaryText)
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack(spacing: Tokens.Spacing.m) {
            if flow.isLast {
                Button("Open Settings…") {
                    openSettings()
                    complete()
                }
                .buttonStyle(.borderless)
            }
            Spacer(minLength: Tokens.Spacing.s)
            if !flow.isFirst {
                Button("Back") {
                    flow.back()
                }
            }
            if flow.isLast {
                Button("Done") {
                    complete()
                }
                .keyboardShortcut(OnboardingAccessibility.primaryShortcut)
            } else {
                Button("Continue") {
                    flow.advance()
                }
                .keyboardShortcut(OnboardingAccessibility.primaryShortcut)
            }
        }
        .controlSize(.large)
    }

    private var secondaryText: Color {
        contrast == .increased ? .primary : .secondary
    }

    private var headline: String {
        OnboardingAccessibility.headline(for: flow.step)
    }

    private var subhead: String {
        switch flow.step {
        case .welcome:
            "Flash is an assistant that uses your Mac for you. Setup takes about a minute."
        case .permissions:
            "Each row turns green the moment you allow it. Flash only uses a permission during a session."
        case .brain:
            "Pick a provider and add a key. Flash tests it straight away and lists the models you can use."
        case .tryIt:
            "You're all set. Start with this one."
        }
    }

    private func complete() {
        SettingsKeys.onboardingCompleted.write(true)
        dismissWindow(id: OnboardingWindow.id)
    }
}
