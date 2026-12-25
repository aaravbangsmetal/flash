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
    @State private var revealedNotch = false
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings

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
            guard flow.step == .welcome, !revealedNotch else { return }
            revealedNotch = true
            onRevealNotch()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(headline)
                    .font(.largeTitle)
                Spacer(minLength: Tokens.Spacing.s)
                if !flow.isLast {
                    Button("Skip") {
                        complete()
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityHint("Closes setup. Everything is in Settings.")
                }
            }
            Text(subhead)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ProgressView(value: flow.progress)
                .progressViewStyle(.linear)
                .frame(width: Tokens.Onboarding.progressWidth)
                .accessibilityLabel("Setup progress")
                .accessibilityValue("Step \(flow.step.number) of \(OnboardingStep.count)")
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
            HStack(alignment: .center, spacing: Tokens.Spacing.l) {
                Image(systemName: "sparkles")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                    .padding(Tokens.Spacing.l)
                    .glassEffect(in: RoundedRectangle(cornerRadius: Tokens.Layout.cardRadius, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text("Flash lives in your notch")
                        .font(.title3)
                    Text("It appears at the top of the screen when you start a session, and gets out of your way when you're done.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Tap ⌃⌥ any time to start. Say what you want, and Flash does it on your Mac: opening apps, writing text, pointing at things.")
                .font(.body)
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
                    Text("Then say:")
                        .foregroundStyle(.secondary)
                    Text("“open Notes and write hello”")
                        .font(.title3)
                }
            }
            Text("You can change permissions, models and everything else later in Settings.")
                .font(.callout)
                .foregroundStyle(.secondary)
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
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Continue") {
                    flow.advance()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

    private var headline: String {
        switch flow.step {
        case .welcome: "Welcome to Flash"
        case .permissions: "Give Flash its senses"
        case .brain: "Choose a brain"
        case .tryIt: "Try it"
        }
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
