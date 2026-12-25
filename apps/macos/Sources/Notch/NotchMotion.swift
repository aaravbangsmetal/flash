import Design
import SwiftUI

/// The notch's motion, from tokens. The live view and the frame-strip
/// captures both read it, so the captures sample the same springs and
/// content timing the panel animates with.
public enum NotchMotion {
    /// Opening: grows out of the notch with a slight overshoot.
    public static let openSpring = Spring(duration: Tokens.Notch.morphDuration, bounce: Tokens.Notch.morphBounce)
    /// Closing: critically damped, so it settles into the hardware without
    /// passing it.
    public static let closeSpring = Spring(duration: Tokens.Notch.closeDuration, bounce: 0)
    /// Size changes inside the open card.
    public static let resizeSpring = Spring(duration: Tokens.Notch.resizeDuration, bounce: 0)

    /// The spring for a move between modes: open when growing, close when
    /// shrinking, resize when the mode stays and only content changes.
    public static func spring(from: NotchSurfaceMode, to: NotchSurfaceMode) -> Spring {
        if to > from { return openSpring }
        if to < from { return closeSpring }
        return resizeSpring
    }

    /// The animation for a move between modes. Reduce Motion swaps every
    /// spring for a quick fade.
    public static func animation(from: NotchSurfaceMode, to: NotchSurfaceMode, reduceMotion: Bool) -> Animation {
        if reduceMotion {
            return .easeInOut(duration: Tokens.Notch.crossFade)
        }
        return .spring(spring(from: from, to: to))
    }

    /// Fraction of the way from the old size to the new one, `time` seconds
    /// after a move starts. Above 1 is overshoot.
    public static func progress(_ spring: Spring, at time: TimeInterval) -> Double {
        spring.value(target: 1.0, time: max(0, time))
    }

    /// How visible entering content is at `time`: nothing until the shape
    /// has had `notch.contentDelay` to lead, then an ease-out over
    /// `notch.contentFade`. Matches `contentTransition`'s insertion.
    public static func enteringPhase(at time: TimeInterval) -> Double {
        let elapsed = time - Tokens.Notch.contentDelay
        guard elapsed > 0 else { return 0 }
        return UnitCurve.easeOut.value(at: min(1, elapsed / Tokens.Notch.contentFade))
    }

    /// How visible leaving content is at `time`: an ease-in over
    /// `notch.contentFadeOut`, so it is gone well before the shape closes.
    public static func leavingPhase(at time: TimeInterval) -> Double {
        1 - UnitCurve.easeIn.value(at: min(1, max(0, time) / Tokens.Notch.contentFadeOut))
    }

    /// Content entering and leaving the shape: blur, scale from the top
    /// edge and opacity together. Reduce Motion keeps only the fade.
    @MainActor
    static func contentTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity.animation(.easeInOut(duration: Tokens.Notch.crossFade))
        }
        let reveal = AnyTransition.modifier(
            active: NotchContentReveal(phase: 0),
            identity: NotchContentReveal(phase: 1)
        )
        return .asymmetric(
            insertion: reveal.animation(
                .easeOut(duration: Tokens.Notch.contentFade).delay(Tokens.Notch.contentDelay)
            ),
            removal: reveal.animation(.easeIn(duration: Tokens.Notch.contentFadeOut))
        )
    }

    /// State changes inside the open card: a plain cross-fade in place.
    @MainActor
    static var crossFade: AnyTransition {
        .opacity.animation(.easeInOut(duration: Tokens.Notch.crossFade))
    }
}

/// Content's reveal at `phase` 0 (hidden: blurred, slightly small,
/// transparent) to 1 (settled). Shared by the transition and the captures.
struct NotchContentReveal: ViewModifier {
    let phase: Double

    func body(content: Content) -> some View {
        let scale = Tokens.Notch.contentScale + (1 - Tokens.Notch.contentScale) * phase
        content
            .opacity(phase)
            .blur(radius: Tokens.Notch.contentBlur * (1 - phase))
            .scaleEffect(scale, anchor: .top)
    }
}
