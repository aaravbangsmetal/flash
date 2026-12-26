import Foundation

/// Collects one cloud speech-to-text turn's mono PCM16 audio and stops at the
/// protocol's 60-second limit. Pure and tested; the mic tap feeds it.
public struct CloudTurnRecorder: Sendable {
    public let rate: Int
    public let maximumDuration: TimeInterval
    public private(set) var pcm16 = Data()

    public init(
        rate: Int = LiveMediaPolicy.cloudSampleRate,
        maximumDuration: TimeInterval = LiveMediaPolicy.cloudMaxDuration
    ) {
        self.rate = rate
        self.maximumDuration = maximumDuration
    }

    public var duration: TimeInterval {
        Double(pcm16.count / 2) / Double(max(1, rate))
    }

    public var isEmpty: Bool { pcm16.isEmpty }

    public var isFull: Bool {
        duration >= maximumDuration - 1e-9
    }

    /// Appends a chunk. Returns true when the turn reached the duration limit
    /// and should be sent now (docs/protocol.md › Speech: at most 60 seconds).
    public mutating func append(_ chunk: Data) -> Bool {
        guard !chunk.isEmpty else { return isFull }
        pcm16.append(chunk)
        return isFull
    }

    /// Returns the recorded audio and clears the recorder. The returned data
    /// keeps its own storage, so the next turn starts empty.
    public mutating func take() -> Data {
        let taken = pcm16
        pcm16 = Data()
        return taken
    }

    public mutating func reset() {
        pcm16 = Data()
    }
}
