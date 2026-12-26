import AVFoundation
import Foundation

/// Builds a mic tap that reports 20 ms RMS windows for levels and the same
/// audio converted to mono 16-bit PCM at the target rate, for cloud
/// speech-to-text and live engines. Like `AudioTap`, the block is built in a
/// nonisolated context so it can run on the audio thread under Swift 6.
public enum AudioPCMTap {
    public static func block(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        inputSampleRate: Double,
        onChunk: @escaping @Sendable (Data) -> Void,
        onLevels: @escaping @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    ) -> AVAudioNodeTapBlock {
        let state = AudioPCMTapState(
            converter: converter,
            outputFormat: outputFormat,
            inputSampleRate: inputSampleRate,
            onChunk: onChunk,
            onLevels: onLevels
        )
        return { @Sendable buffer, _ in
            state.process(buffer)
        }
    }
}

/// Runs on the audio thread. It reads the input buffer for levels and converts
/// it to the PCM16 format the core expects.
private final class AudioPCMTapState: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let inputSampleRate: Double
    private let onChunk: @Sendable (Data) -> Void
    private let onLevels: @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    private var framesFed: Int64 = 0

    init(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        inputSampleRate: Double,
        onChunk: @escaping @Sendable (Data) -> Void,
        onLevels: @escaping @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    ) {
        self.converter = converter
        self.outputFormat = outputFormat
        self.inputSampleRate = inputSampleRate
        self.onChunk = onChunk
        self.onLevels = onLevels
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, inputSampleRate > 0 else { return }
        let endTime = Double(framesFed + Int64(frameCount)) / inputSampleRate
        framesFed += Int64(frameCount)

        let subframeCount = max(1, Int(inputSampleRate * 0.02))
        if let levels = AudioLevel.windowRMS(in: buffer, windowFrames: subframeCount) {
            let frameDuration = Double(subframeCount) / inputSampleRate
            onLevels(levels, frameDuration, endTime)
        }

        let capacity = AVAudioFrameCount(
            (Double(frameCount) * outputFormat.sampleRate / inputSampleRate).rounded(.up)
        ) + 1
        guard capacity > 0,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        else { return }
        guard let mono = AudioMono.buffer(from: buffer, format: converter.inputFormat) else { return }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return mono
        }
        guard conversionError == nil, status != .error, output.frameLength > 0,
              let samples = output.int16ChannelData?[0]
        else { return }
        let bytes = Int(output.frameLength) * 2
        let data = Data(bytes: UnsafeRawPointer(samples), count: bytes)
        if !data.isEmpty {
            onChunk(data)
        }
    }
}
