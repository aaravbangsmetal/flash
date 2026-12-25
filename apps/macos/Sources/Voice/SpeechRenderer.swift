import AVFoundation
import Foundation

/// An audio buffer handed from a system queue to the main actor. The sender
/// never touches it again, so passing it across is safe.
public struct SpeechBuffer: @unchecked Sendable {
    public let buffer: AVAudioPCMBuffer

    public init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

/// Converts `AVSpeechSynthesizer.write` output into the one format the speech
/// player node is connected with, so every voice plays through the same
/// connection without reconnecting the graph.
///
/// The synthesizer calls back on its own serial queue, and `SpeechRenderer`'s
/// state is guarded by a lock so `reset()` can come from the main actor.
public final class SpeechRenderer: @unchecked Sendable {
    public let outputFormat: AVAudioFormat
    private let lock = NSLock()
    private var converter: AVAudioConverter?

    public init(outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
    }

    /// Converts one synthesizer buffer. Returns nil for an empty or
    /// unconvertible buffer.
    public func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard input.frameLength > 0 else { return nil }
        // Always convert, even between equal formats: the copy means the
        // synthesizer is free to reuse its buffer once the callback returns.
        guard let converter = converterFor(input.format) else { return nil }
        return run(converter, input: input, endOfStream: false)
    }

    /// Drains the resampler's tail at the end of an utterance and readies the
    /// converter for the next one.
    public func finishUtterance() -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let converter else { return nil }
        let tail = run(converter, input: nil, endOfStream: true)
        converter.reset()
        return tail
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        converter?.reset()
    }

    private func converterFor(_ format: AVAudioFormat) -> AVAudioConverter? {
        if let converter, converter.inputFormat == format {
            return converter
        }
        converter = AVAudioConverter(from: format, to: outputFormat)
        return converter
    }

    private func run(
        _ converter: AVAudioConverter,
        input: AVAudioPCMBuffer?,
        endOfStream: Bool
    ) -> AVAudioPCMBuffer? {
        let inputFrames = Double(input?.frameLength ?? 0)
        let ratio = outputFormat.sampleRate / max(1, converter.inputFormat.sampleRate)
        // The slack covers frames the resampler held back from earlier calls.
        let capacity = AVAudioFrameCount((inputFrames * ratio).rounded(.up)) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if let input, !supplied {
                supplied = true
                outStatus.pointee = .haveData
                return input
            }
            outStatus.pointee = endOfStream ? .endOfStream : .noDataNow
            return nil
        }
        guard error == nil, status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    /// The synthesizer's buffer callback. `AVSpeechSynthesizer.BufferCallback`
    /// is not `@Sendable`, so a closure written inside the main-actor
    /// controller would inherit main-actor isolation and trap on the
    /// synthesizer's queue; this builds it in a nonisolated context.
    /// `deliver` gets each converted buffer in order, then nil once the
    /// utterance has finished.
    public static func callback(
        renderer: SpeechRenderer,
        deliver: @escaping @Sendable (SpeechBuffer?) -> Void
    ) -> AVSpeechSynthesizer.BufferCallback {
        { @Sendable buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            if pcm.frameLength == 0 {
                // A zero-length buffer marks the end of the utterance.
                if let tail = renderer.finishUtterance() {
                    deliver(SpeechBuffer(tail))
                }
                deliver(nil)
                return
            }
            if let converted = renderer.convert(pcm) {
                deliver(SpeechBuffer(converted))
            }
        }
    }

    /// A player-node completion handler built off the main actor, for the
    /// same reason as `callback`.
    public static func completion(
        _ body: @escaping @Sendable () -> Void
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { @Sendable _ in body() }
    }
}

/// Measures what a node plays: 20 ms RMS windows from a tap on its output,
/// so Flash's voice level comes from the real samples at playback time.
public enum PlaybackLevelTap {
    public static func block(
        windowDuration: TimeInterval = 0.02,
        onLevels: @escaping @Sendable ([Float]) -> Void
    ) -> AVAudioNodeTapBlock {
        { @Sendable buffer, _ in
            let rate = buffer.format.sampleRate
            guard rate > 0 else { return }
            let window = max(1, Int(rate * windowDuration))
            if let levels = AudioLevel.windowRMS(in: buffer, windowFrames: window) {
                onLevels(levels)
            }
        }
    }
}
