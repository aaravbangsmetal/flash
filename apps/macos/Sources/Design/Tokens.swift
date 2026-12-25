import CoreGraphics
import SwiftUI

/// Every size, spacing, radius and duration in the UI (docs/design.md › Tokens).
/// Values follow Apple's 4-pt grid and standard control metrics; new tokens are
/// added here and documented in docs/design.md in the same pull request.
public enum Tokens {
    public enum Notch {
        /// Extra width each side while listening: 28 pt clears the voice level
        /// and glyph with a 4-pt-grid margin around the hardware notch.
        public static let earWidth: CGFloat = 28
        /// Expanded card width: 360 pt, the standard macOS popover width.
        public static let cardWidth: CGFloat = 360
        /// Expanded card ceiling: keeps the card on screen on a 13-inch display.
        public static let cardMaxHeight: CGFloat = 420
        /// Bottom corners follow the hardware notch's continuous curve.
        public static let cornerRadius: CGFloat = 16
        /// Resting glass pill width where there is no hardware notch: fits the
        /// glyph and the voice level with breathing room.
        public static let pillWidth: CGFloat = 140
        /// Resting pill height: matches the 32-pt notch band beside the menu bar.
        public static let pillHeight: CGFloat = 32
        /// Matched-geometry morph between states.
        public static let morphDuration: TimeInterval = 0.35
        /// Fade for content once the shape leads the transition.
        public static let contentFade: TimeInterval = 0.16
        /// Delay before content fades in, so the shape morphs first.
        public static let contentDelay: TimeInterval = 0.18
        /// Voice level bar width: thin enough for four bars in a notch ear.
        public static let levelBarWidth: CGFloat = 2
        /// Tallest voice level bar: 14 pt fits inside the 28-pt ear.
        public static let levelBarHeight: CGFloat = 14
        /// Thinking shimmer length: a short highlight on the lower edge.
        public static let shimmerWidth: CGFloat = 44
        /// Thinking shimmer thickness: a 2-pt line along the lower edge.
        public static let shimmerHeight: CGFloat = 2
        /// Time for the thinking shimmer to cross the lower edge.
        public static let shimmerDuration: TimeInterval = 1.6
        /// Concave fillet where an open notch flows into the menu bar edge.
        /// It starts at 0 when closed so the shape stays inside the hardware.
        public static let earRadius: CGFloat = 8
        /// Bottom corners of the closed notch: rounder than the hardware's own
        /// corners, so the black shape never shows past them.
        public static let closedCornerRadius: CGFloat = 10
        /// Bottom corners while listening and thinking, one step softer than
        /// the 32-pt band so the ears read as part of the hardware.
        public static let restCornerRadius: CGFloat = 12
        /// Spring bounce for the open and close morph; a touch of overshoot
        /// makes the shape feel physical without wobbling.
        public static let morphBounce: Double = 0.12
        /// Quick fade for content leaving, so it is gone before the shape closes.
        public static let contentFadeOut: TimeInterval = 0.10
        /// Response of the voice level bars to a new measured level.
        public static let levelResponse: TimeInterval = 0.12
        /// How long the panel stays up after idle so the close morph can finish.
        public static let closeHold: TimeInterval = 0.45
        /// Scale the pill shrinks toward as it fades out at idle.
        public static let hideScale: CGFloat = 0.9
    }

    public enum Confirm {
        /// Width of the confirmation card shown at its target.
        public static let cardWidth: CGFloat = 300
        /// Gap between the target point and the card, clearing Flash's
        /// cursor and its label.
        public static let targetGap: CGFloat = 36
        /// Smallest distance the card keeps from a screen edge.
        public static let screenInset: CGFloat = 12
    }

    public enum Cursor {
        /// Fallback pointer height when the system arrow's size is unknown.
        /// Slightly under the system pointer so Flash's cursor reads as its own.
        public static let size: CGFloat = 18
        /// Flash's cursor relative to the system arrow's height.
        public static let systemScale: CGFloat = 0.85
        /// Soft drop shadow under the pointer so it lifts off any background.
        public static let shadowRadius: CGFloat = 2.5
        public static let shadowOffset: CGFloat = 1
        public static let shadowOpacity: Double = 0.35
        /// Gap to the label capsule: one 8-pt grid step.
        public static let labelGap: CGFloat = 8
        /// Shortest flight: the design's 250 ms floor.
        public static let flightMin: TimeInterval = 0.25
        /// Longest flight: the design's 400 ms ceiling.
        public static let flightMax: TimeInterval = 0.40
        /// Distance at which a flight reaches `flightMax`; shorter hops take
        /// proportionally less time.
        public static let flightDistance: CGFloat = 600
        /// Gentle sideways bow as a fraction of the flight distance.
        public static let flightBow: CGFloat = 0.12
        /// Cap on the bow in points so long flights stay close to a line.
        public static let flightBowMax: CGFloat = 48
        /// Fade used instead of flight when Reduce Motion is on.
        public static let fadeDuration: TimeInterval = 0.20
        /// Contrasting outline around the cursor shape, drawn inside the
        /// silhouette so the tip stays exactly on the hotspot.
        public static let outline: CGFloat = 1.5
        /// Faint fill inside the click ripple ring.
        public static let rippleFillOpacity: Double = 0.18
        /// Ring diameter at the end of a click ripple.
        public static let rippleSize: CGFloat = 40
        /// Ring line width for a click ripple.
        public static let rippleStroke: CGFloat = 3
        /// How long a click ripple lasts.
        public static let rippleDuration: TimeInterval = 0.4
        /// Cursor size setting multipliers (`SettingsKeys.cursorSize`).
        public static let smallScale: CGFloat = 0.85
        public static let mediumScale: CGFloat = 1
        public static let largeScale: CGFloat = 1.2
    }

    public enum Marks {
        /// Stroke for arrows, circles, boxes and highlights: 3 pt reads on
        /// Retina and still looks light.
        public static let stroke: CGFloat = 3
        /// How long a mark stays before fading; long enough to read, short
        /// enough not to clutter.
        public static let lifetime: TimeInterval = 8
        /// Style size multipliers for arrows, circles, boxes and highlights.
        public static let sizeSmallScale: CGFloat = 0.75
        public static let sizeMediumScale: CGFloat = 1
        public static let sizeLargeScale: CGFloat = 1.5
        public static let sizeExtraLargeScale: CGFloat = 2
        /// Span used when a circle, box or highlight is given only one point.
        public static let defaultSpan: CGFloat = 96
        /// Corner radius for boxes, highlights and the text card.
        public static let cornerRadius: CGFloat = 8
        /// Arrowhead length and half-angle at the base style.
        public static let arrowHeadLength: CGFloat = 14
        public static let arrowHeadAngle: CGFloat = 28
        /// Opacity of a highlight's fill.
        public static let highlightOpacity: CGFloat = 0.35
        /// Fade in and fade out for marks and on-screen text.
        public static let fadeDuration: TimeInterval = 0.25
        /// Heavier strokes when Increase Contrast is on.
        public static let increasedContrastScale: CGFloat = 1.5
        /// Maximum width of an on-screen text card.
        public static let textWidth: CGFloat = 280
        /// Contrasting halo under strokes and text so marks read on any background.
        public static let haloWidth: CGFloat = 2
        public static let haloOpacity: Double = 0.7
    }

    public enum Spacing {
        /// 4-pt grid: tight gap inside one control.
        public static let xs: CGFloat = 4
        /// 8-pt grid: related items in a row.
        public static let s: CGFloat = 8
        /// 12 pt: standard gap between controls.
        public static let m: CGFloat = 12
        /// 16 pt: padding inside a card.
        public static let l: CGFloat = 16
        /// 24 pt: gap between sections.
        public static let xl: CGFloat = 24
    }

    public enum Layout {
        /// Liquid Glass card corners: 16 pt, matching the notch card and macOS
        /// popovers.
        public static let cardRadius: CGFloat = 16
    }

    public enum Settings {
        /// Smallest usable Settings window: room for the sidebar and a grouped
        /// form at the system's default Settings size.
        public static let windowMinWidth: CGFloat = 720
        public static let windowMinHeight: CGFloat = 520
        /// Sidebar column: close to System Settings, leaving the form room.
        public static let sidebarMinWidth: CGFloat = 180
        public static let sidebarIdealWidth: CGFloat = 200
        public static let sidebarMaxWidth: CGFloat = 220
    }

    public enum Onboarding {
        /// First-launch window: fixed so the four steps never resize or jump.
        public static let windowWidth: CGFloat = 640
        public static let windowHeight: CGFloat = 560
        /// Step progress indicator width.
        public static let progressWidth: CGFloat = 160
    }

    public enum Permissions {
        /// How often a visible permission row re-checks its system status.
        public static let pollInterval: TimeInterval = 0.5
    }

    public enum Brains {
        /// Upper bound for a Test connection request.
        public static let testTimeout: TimeInterval = 20
        /// Scrollable model list ceiling so long provider lists stay compact.
        public static let modelListHeight: CGFloat = 132
    }
}
