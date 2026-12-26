import AVFoundation
import Foundation

/// Voice processing exposes the input as a multi-channel buffer whose channels
/// repeat the same processed signal. Converting that layout straight to mono
/// can produce silence, so copy channel 0 into a plain mono buffer first.
public enum AudioMono {
    public static func format(for input: AVAudioFormat) -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: input.sampleRate,
            channels: 1,
            interleaved: false
        )
    }

    public static func buffer(from buffer: AVAudioPCMBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        guard frames > 0,
              buffer.format.commonFormat == .pcmFormatFloat32,
              let source = buffer.floatChannelData,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let destination = output.floatChannelData?[0]
        else { return nil }
        output.frameLength = AVAudioFrameCount(frames)
        destination.update(from: source[0], count: frames)
        return output
    }
}

public enum AudioLevel {
    /// RMS of each `windowFrames`-long window, averaged across channels.
    /// Runs on audio threads, so it only reads the buffer.
    public static func windowRMS(in buffer: AVAudioPCMBuffer, windowFrames: Int) -> [Float]? {
        guard let channelData = buffer.floatChannelData, windowFrames > 0 else { return nil }
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return nil }
        let frameCount = Int(buffer.frameLength)
        var result: [Float] = []
        result.reserveCapacity((frameCount + windowFrames - 1) / windowFrames)
        var offset = 0
        while offset < frameCount {
            let count = min(windowFrames, frameCount - offset)
            var sum: Float = 0
            for channelIndex in 0..<channelCount {
                let pointer = UnsafeBufferPointer(
                    start: channelData[channelIndex].advanced(by: offset),
                    count: count
                )
                sum += rms(pointer)
            }
            result.append(sum / Float(channelCount))
            offset += count
        }
        return result
    }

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
