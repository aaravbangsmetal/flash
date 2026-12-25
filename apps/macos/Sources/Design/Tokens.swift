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
    }

    public enum Cursor {
        /// Slightly under the system pointer's 24 pt so Flash's cursor reads as
        /// its own without being hard to follow.
        public static let size: CGFloat = 18
        /// Gap to the label capsule: one 8-pt grid step.
        public static let labelGap: CGFloat = 8
        /// Shortest flight: the design's 250 ms floor.
        public static let flightMin: TimeInterval = 0.25
        /// Longest flight: the design's 400 ms ceiling.
        public static let flightMax: TimeInterval = 0.40
    }

    public enum Marks {
        /// Stroke for arrows, circles, boxes and highlights: 3 pt reads on
        /// Retina and still looks light.
        public static let stroke: CGFloat = 3
        /// How long a mark stays before fading; long enough to read, short
        /// enough not to clutter.
        public static let lifetime: TimeInterval = 8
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
}
