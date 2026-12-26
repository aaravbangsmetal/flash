import AVFoundation
import Foundation

/// The 16-bit little-endian mono PCM the protocol uses for cloud speech and
/// live engines (docs/protocol.md › Speech, `user.audio`, `audio`).
public enum PCM16Audio {
    /// docs/protocol.md › Speech: rates from 8,000 to 48,000 Hz.
    public static let minimumRate = 8_000
    public static let maximumRate = 48_000

    public static func isValidRate(_ rate: Int) -> Bool {
        rate >= minimumRate && rate <= maximumRate
    }

    /// Wraps little-endian mono PCM16 in an `AVAudioPCMBuffer`, dropping a
    /// trailing odd byte. Returns nil for an invalid rate or empty audio.
    public static func buffer(pcm16: Data, rate: Int) -> AVAudioPCMBuffer? {
        guard isValidRate(rate), pcm16.count >= 2 else { return nil }
        let frames = pcm16.count / 2
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(rate),
            channels: 1,
            interleaved: true
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let channel = buffer.int16ChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm16.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            UnsafeMutableRawPointer(channel).copyMemory(from: base, byteCount: frames * 2)
        }
        return buffer
    }

    /// Little-endian bytes for mono Int16 samples.
    public static func data(samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let bits = UInt16(bitPattern: sample).littleEndian
            data.append(UInt8(bits & 0xFF))
            data.append(UInt8(bits >> 8))
        }
        return data
    }

    /// The Int16 samples of an `AVAudioPCMBuffer` in the protocol's format.
    public static func samples(from buffer: AVAudioPCMBuffer) -> [Int16] {
        guard let channel = buffer.int16ChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
