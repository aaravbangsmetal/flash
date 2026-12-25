import Foundation

/// Combines SpeechTranscriber's volatile and final results into one live
/// transcript and closes a turn when the user pauses.
public struct TranscriptAccumulator: Sendable {
    public private(set) var finalized = ""
    public private(set) var volatile = ""
    public private(set) var boundary: TimeInterval = 0

    public init() {}

    public var combined: String {
        finalized + volatile
    }

    public func accepts(rangeStart: TimeInterval, rangeEnd: TimeInterval) -> Bool {
        rangeStart + 0.05 >= boundary && rangeEnd > boundary
    }

    /// Applies one result. Returns the new partial text when it changed.
    public mutating func apply(
        text: String,
        isFinal: Bool,
        rangeStart: TimeInterval,
        rangeEnd: TimeInterval
    ) -> String? {
        guard accepts(rangeStart: rangeStart, rangeEnd: rangeEnd) else {
            return nil
        }
        let previous = combined
        if isFinal {
            finalized += text
            volatile = ""
        } else {
            volatile = text
        }
        let next = combined
        guard next != previous, !next.isEmpty else { return nil }
        return next
    }

    /// Ends the current turn and returns its text. Results from before the
    /// boundary are ignored until new speech starts.
    public mutating func finishTurn(at time: TimeInterval) -> String? {
        let text = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        finalized = ""
        volatile = ""
        guard !text.isEmpty else { return nil }
        boundary = max(boundary, time)
        return text
    }

    public mutating func reset() {
        finalized = ""
        volatile = ""
        boundary = 0
    }
}
