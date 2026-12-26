import CoreGraphics
import SwiftUI

/// Every size, spacing, radius and duration in the UI (docs/design.md › Tokens).
/// Values follow Apple's 4-pt grid and standard control metrics; new tokens are
/// added here and documented in docs/design.md in the same pull request.
public enum Tokens {
    public enum Notch {
        /// Width the compact state adds on each side of the hardware notch:
        /// room for the state indicator or the level bars, plus the shoulder
        /// curve, on the 4-pt grid.
        public static let sideWidth: CGFloat = 36
        /// Expanded card width: 360 pt, the standard macOS popover width.
        public static let cardWidth: CGFloat = 360
        /// Expanded card ceiling: keeps the card on screen on a 13-inch display.
        public static let cardMaxHeight: CGFloat = 420
        /// Bottom corners of the closed notch: rounder than the hardware's own
        /// corners, so the black shape never shows past them.
        public static let closedCornerRadius: CGFloat = 10
        /// Largest bottom corner radius, reached as the card grows tall.
        public static let cornerRadiusMax: CGFloat = 22
        /// Corner radius gained per point the shape drops below the notch, so
        /// corners scale with the surface instead of jumping between sizes.
        public static let cornerGrowth: CGFloat = 0.08
        /// Largest concave shoulder where the shape meets the menu bar edge.
        public static let shoulderRadiusMax: CGFloat = 12
        /// Shoulder radius gained per point the shape widens on each side. It
        /// is 0 when closed, so the closed shape is exactly the hardware.
        public static let shoulderGrowth: CGFloat = 0.25
        /// Resting glass pill width where there is no hardware notch: fits the
        /// state indicator and the level bars with breathing room.
        public static let pillWidth: CGFloat = 140
        /// Resting pill height: matches the 32-pt notch band beside the menu bar.
        public static let pillHeight: CGFloat = 32
        /// Opening spring: response time of the shape growing out of the notch.
        public static let morphDuration: TimeInterval = 0.42
        /// Opening spring bounce: about 2% overshoot, enough to feel physical
        /// without wobbling.
        public static let morphBounce: Double = 0.22
        /// Closing spring: critically damped and quicker, so it settles back
        /// into the hardware without overshooting.
        public static let closeDuration: TimeInterval = 0.30
        /// Spring for size changes inside the open card, such as a new step or
        /// a streaming answer.
        public static let resizeDuration: TimeInterval = 0.32
        /// Content fade-in once the shape has started opening.
        public static let contentFade: TimeInterval = 0.22
        /// Delay before content starts to appear, so the shape leads.
        public static let contentDelay: TimeInterval = 0.06
        /// Quick fade for content leaving, so it is gone before the shape closes.
        public static let contentFadeOut: TimeInterval = 0.10
        /// Blur radius content enters from and leaves to.
        public static let contentBlur: CGFloat = 6
        /// Scale content enters from, anchored at the top edge.
        public static let contentScale: CGFloat = 0.94
        /// Cross-fade between states inside the open card.
        public static let crossFade: TimeInterval = 0.18
        /// How long the panel stays up after idle so the close morph can finish.
        public static let closeHold: TimeInterval = 0.45
        /// Scale the pill shrinks toward as it fades out at idle.
        public static let hideScale: CGFloat = 0.9
        /// How far the open surface grows on each side while hovered.
        public static let hoverGrow: CGFloat = 3
        /// How far it stays grown while pressed: less than hover, so a press
        /// reads as pushing in.
        public static let pressGrow: CGFloat = 1
        /// Number of level bars: each one is the measured level one sample
        /// further back in time.
        public static let levelBarCount: Int = 5
        /// Level bar width; a silent bar is a dot this wide.
        public static let levelBarWidth: CGFloat = 3
        /// Gap between level bars.
        public static let levelBarSpacing: CGFloat = 2
        /// Tallest level bar: 14 pt fits inside the 32-pt notch band.
        public static let levelBarHeight: CGFloat = 14
        /// Easing between two level samples, about one publish interval.
        public static let levelResponse: TimeInterval = 0.08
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
        public static let size: CGFloat = 12
        /// Flash's cursor relative to the system arrow's height.
        public static let systemScale: CGFloat = 0.52
        /// Soft drop shadow under the pointer so it lifts off light content.
        public static let shadowRadius: CGFloat = 2
        public static let shadowOffset: CGFloat = 0.5
        public static let shadowOpacity: Double = 0.24
        /// Gap to the label capsule: one 8-pt grid step.
        public static let labelGap: CGFloat = 8
        /// Shortest flight: the design's 250 ms floor.
        public static let flightMin: TimeInterval = 0.08
        /// Longest flight: the design's 400 ms ceiling.
        public static let flightMax: TimeInterval = 0.16
        /// Distance at which a flight reaches `flightMax`; shorter hops take
        /// proportionally less time.
        public static let flightDistance: CGFloat = 600
        /// Gentle sideways bow as a fraction of the flight distance.
        public static let flightBow: CGFloat = 0.02
        /// Cap on the bow in points so long flights stay close to a line.
        public static let flightBowMax: CGFloat = 10
        /// Fade used instead of flight when Reduce Motion is on.
        public static let fadeDuration: TimeInterval = 0.20
        /// Hairline around glass surfaces under Increase Contrast and Reduce
        /// Transparency.
        public static let outline: CGFloat = 1.5
        /// White border drawn outside the pointer's dark fill, so it reads on
        /// dark content. The fill's tip stays exactly on the hotspot.
        public static let border: CGFloat = 1.5
        /// How far the pointer's fill is lifted from pure black toward white:
        /// near-black, so the border and shadow read as one object.
        public static let fillLift: Double = 0.02
        /// White hairline around the dark label capsule.
        public static let labelHairline: CGFloat = 1
        /// Faint dark fill inside the click ripple ring.
        public static let rippleFillOpacity: Double = 0.12
        /// Ring diameter at the end of a click ripple.
        public static let rippleSize: CGFloat = 22
        /// Ring line width for a click ripple; it gets the pointer's white
        /// border on both sides.
        public static let rippleStroke: CGFloat = 1.25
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
        /// Distance a relative "move that left/right/up/down" shifts a mark or card.
        public static let moveStep: CGFloat = 48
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
