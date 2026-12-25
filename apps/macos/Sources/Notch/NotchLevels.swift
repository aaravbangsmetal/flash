import CoreGraphics
import Design

/// A rolling history of the measured voice level, newest first. Each
/// published level pushes one sample, so bar `i` is the level `i` publishes
/// ago and the bars move exactly as the voice does. Nothing here is random
/// or animated on its own: silence is flat and still.
public struct LevelHistory: Equatable, Sendable {
    /// Newest first; always `capacity` long.
    public private(set) var samples: [Double]

    public init(capacity: Int = Tokens.Notch.levelBarCount) {
        samples = Array(repeating: 0, count: max(0, capacity))
    }

    public static var silent: LevelHistory {
        LevelHistory()
    }

    /// Records one published level. Nil means there is no audio, so the
    /// history drops to silence at once rather than scrolling out.
    public mutating func push(_ level: Double?) {
        guard !samples.isEmpty else { return }
        guard let level else {
            samples = Array(repeating: 0, count: samples.count)
            return
        }
        samples.removeLast()
        samples.insert(Self.clamp(level), at: 0)
    }

    public var isSilent: Bool {
        samples.allSatisfy { $0 == 0 }
    }

    /// Bar heights for samples, newest first: a dot at `minHeight` for
    /// silence, growing linearly to `maxHeight` at full level.
    public static func barHeights(
        _ samples: [Double],
        minHeight: CGFloat = Tokens.Notch.levelBarWidth,
        maxHeight: CGFloat = Tokens.Notch.levelBarHeight
    ) -> [CGFloat] {
        let floor = max(0, min(minHeight, maxHeight))
        return samples.map { sample in
            floor + (maxHeight - floor) * CGFloat(clamp(sample))
        }
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
}
