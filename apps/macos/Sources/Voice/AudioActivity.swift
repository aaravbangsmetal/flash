import Foundation

public enum AudioLevel {
    public static func rms(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { rms($0) }
    }

    public static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
        }
        return Float((sum / Double(samples.count)).squareRoot())
    }
}

/// Detects the user talking over Flash. With voice processing on, Flash's own
/// speech is cancelled, so a short run of loud frames is the user.
public struct BargeInDetector: Sendable {
    public let threshold: Float
    public let requiredFrames: Int
    public let frameDuration: TimeInterval
    private var loudFrames = 0

    /// 0.03 RMS sits above typical echo-cancelled residual and below speech;
    /// two 20 ms frames keep the detector well inside the 150 ms budget.
    public init(
        threshold: Float = 0.03,
        requiredFrames: Int = 2,
        frameDuration: TimeInterval = 0.02
    ) {
        self.threshold = threshold
        self.requiredFrames = max(1, requiredFrames)
        self.frameDuration = frameDuration
    }

    public var latency: TimeInterval {
        Double(requiredFrames) * frameDuration
    }

    public mutating func reset() {
        loudFrames = 0
    }

    public mutating func process(
        level: Float,
        isSpeaking: Bool,
        interruptingEnabled: Bool
    ) -> Bool {
        guard isSpeaking, interruptingEnabled else {
            loudFrames = 0
            return false
        }
        if level >= threshold {
            loudFrames += 1
            if loudFrames >= requiredFrames {
                loudFrames = 0
                return true
            }
        } else {
            loudFrames = 0
        }
        return false
    }
}

/// Detects speech and the pause that ends the user's turn.
public struct SpeechActivityDetector: Sendable {
    public enum Event: Equatable, Sendable {
        case speechStarted
        case turnEnded
    }

    public let threshold: Float
    public let silenceDuration: TimeInterval
    private var isSpeaking = false
    private var silence: TimeInterval = 0

    /// 0.8 s of silence after speech ends the user's turn.
    public init(threshold: Float = 0.02, silenceDuration: TimeInterval = 0.8) {
        self.threshold = threshold
        self.silenceDuration = silenceDuration
    }

    public var hasSpeech: Bool {
        isSpeaking
    }

    public mutating func reset() {
        isSpeaking = false
        silence = 0
    }

    public mutating func process(level: Float, frameDuration: TimeInterval) -> Event? {
        if level >= threshold {
            silence = 0
            if !isSpeaking {
                isSpeaking = true
                return .speechStarted
            }
            return nil
        }
        guard isSpeaking else { return nil }
        silence += frameDuration
        if silence >= silenceDuration {
            isSpeaking = false
            silence = 0
            return .turnEnded
        }
        return nil
    }
}
