import SwiftUI
import Design
import Shared

/// Placeholder content for the first-launch window until P1.6.
public struct PlaceholderOnboardingView: View {
    public init() {}

    public var body: some View {
        VStack(spacing: Tokens.Spacing.m) {
            Image(systemName: "sparkles")
                .font(.largeTitle)
            Text("Welcome to Flash")
                .font(.title2)
        }
        .padding(Tokens.Spacing.xl)
    }
}
