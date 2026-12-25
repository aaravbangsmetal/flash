import AVFoundation
import Foundation
import Shared
import Speech
import Voice

/// P1.3 voice checks: pure parsers and detectors on synthetic streams. No mic,
/// speech model or synthesizer is started here.
@MainActor
enum VoiceChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("voice.speech-chunker") { try checkSpeechChunker() }
        registry.add("voice.transcript-accumulator") { try checkTranscriptAccumulator() }
        registry.add("voice.audio-level") { try checkAudioLevel() }
        registry.add("voice.barge-in") { try checkBargeIn() }
        registry.add("voice.speech-activity") { try checkSpeechActivity() }
        registry.add("voice.tap-block-runs-off-main") { try await checkTapBlockOffMain() }
        registry.add("voice.callback-bridge-any-thread") { try await checkCallbackBridge() }
    }

    // MARK: Audio thread isolation

    /// The mic tap runs on the audio thread. Under Swift 6 a tap closure that
    /// inherited the main actor traps on its first buffer; this calls the real
    /// tap block from a background queue with a synthetic buffer, so a
    /// regression crashes this check instead of the live app.
    private static func checkTapBlockOffMain() async throws {
        guard let input = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let output = AVAudioFormat(
                  commonFormat: .pcmFormatInt16,
                  sampleRate: 16_000,
                  channels: 1,
                  interleaved: true
              ),
              let converter = AVAudioConverter(from: input, to: output),
              let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4_800),
              let samples = buffer.floatChannelData
        else {
            throw CheckFailure("could not build audio formats")
        }
        buffer.frameLength = 4_800
        for index in 0..<Int(buffer.frameLength) {
            samples[0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 48_000) * 0.2)
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let levels = LevelLog()
        let block = AudioTap.block(
            converter: converter,
            outputFormat: output,
            inputSampleRate: input.sampleRate,
            continuation: continuation,
            onLevels: { values, frameDuration, _ in
                levels.record(count: values.count, peak: values.max() ?? 0, frameDuration: frameDuration)
            }
        )
        let when = AVAudioTime(sampleTime: 0, atRate: input.sampleRate)
        let sendable = UncheckedBuffer(buffer: buffer, tap: block)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                try? expectOffMain()
                sendable.tap(sendable.buffer, when)
                continuation.finish()
                done.resume()
            }
        }
        var fed: [AnalyzerInput] = []
        for await item in stream {
            fed.append(item)
        }
        let recorded = levels.snapshot()
        try expect(recorded.count == 1, "tap reported levels \(recorded.count) times")
        // 4,800 frames at 48 kHz is 100 ms: five 20 ms windows.
        try expect(recorded.first?.count == 5, "expected 5 windows of 20 ms, got \(recorded.first?.count ?? 0)")
        try expect((recorded.first?.peak ?? 0) > 0.1, "sine level too low")
        try expect(fed.count == 1, "analyzer got \(fed.count) buffers")
        try expect(fed.first?.bufferStartTime?.seconds == 0, "first buffer should start at zero")
    }

    /// Permission handlers run on system queues. The bridge must resume from
    /// any thread without assuming the main actor.
    private static func checkCallbackBridge() async throws {
        let granted = await CallbackBridge.value { (done: @escaping @Sendable (Bool) -> Void) in
            DispatchQueue.global().async {
                done(!Thread.isMainThread)
            }
        }
        try expect(granted, "the handler did not run off the main thread")
        let status = await CallbackBridge.value { (done: @escaping @Sendable (Int) -> Void) in
            Thread.detachNewThread { done(7) }
        }
        try expect(status == 7, "bridge returned \(status)")
    }

    // MARK: SpeechChunker

    private static func checkSpeechChunker() throws {
        var chunker = SpeechChunker()
        try expect(chunker.append("Hello").isEmpty, "partial word should wait")
        try expect(chunker.append(" world. How") == ["Hello world."], "first sentence")
        try expect(chunker.append(" are you?") == ["How are you?"], "second sentence")
        try expect(chunker.flush() == nil, "nothing left after a complete sentence")

        var multiple = SpeechChunker()
        try expect(
            multiple.append("One. Two! Three?") == ["One.", "Two!", "Three?"],
            "multiple sentences in one chunk"
        )

        var decimal = SpeechChunker()
        try expect(
            decimal.append("Pi is 3.14 today.") == ["Pi is 3.14 today."],
            "a decimal point is not a sentence boundary"
        )

        var ellipsis = SpeechChunker()
        try expect(
            ellipsis.append("Wait... what?") == ["Wait...", "what?"],
            "ellipsis then question"
        )

        var quoted = SpeechChunker()
        try expect(
            quoted.append("He said \"Hi.\" Then left.") == ["He said \"Hi.\"", "Then left."],
            "closing quote stays with the sentence"
        )

        var bracketed = SpeechChunker()
        try expect(
            bracketed.append("(Hello.) Next.") == ["(Hello.)", "Next."],
            "closing bracket stays with the sentence"
        )

        var newline = SpeechChunker()
        try expect(
            newline.append("First line\nSecond line.") == ["First line", "Second line."],
            "newline ends a sentence"
        )

        var split = SpeechChunker()
        try expect(split.append("Hel").isEmpty, "mid-word chunk waits")
        try expect(split.append("lo.") == ["Hello."], "sentence completes across chunks")

        var trailing = SpeechChunker()
        try expect(trailing.append("Hello. ") == ["Hello."], "trailing space is skipped")
        try expect(trailing.flush() == nil, "trailing space leaves nothing")

        var cjk = SpeechChunker()
        try expect(cjk.append("你好。世界！") == ["你好。", "世界！"], "CJK punctuation")

        var remainder = SpeechChunker()
        try expect(remainder.append("Hello").isEmpty, "no terminator yet")
        try expect(remainder.flush() == "Hello", "flush returns the remainder")
        try expect(remainder.flush() == nil, "flush clears the remainder")

        var empty = SpeechChunker()
        try expect(empty.append("").isEmpty, "empty chunk")
        try expect(empty.append("   ").isEmpty, "whitespace chunk")
        try expect(empty.flush() == nil, "whitespace flush")

        var reset = SpeechChunker()
        _ = reset.append("Hello")
        reset.reset()
        try expect(reset.flush() == nil, "reset clears the buffer")
    }

    // MARK: TranscriptAccumulator

    private static func checkTranscriptAccumulator() throws {
        var transcript = TranscriptAccumulator()
        try expect(transcript.combined.isEmpty, "starts empty")
        try expect(
            transcript.apply(text: "Hel", isFinal: false, rangeStart: 0, rangeEnd: 0.5) == "Hel",
            "first volatile result"
        )
        try expect(
            transcript.apply(text: "Hello", isFinal: false, rangeStart: 0, rangeEnd: 0.6) == "Hello",
            "volatile result replaces the previous guess"
        )
        try expect(
            transcript.apply(text: "Hello", isFinal: true, rangeStart: 0, rangeEnd: 0.6) == nil,
            "final result with the same text does not repeat the partial"
        )
        try expect(transcript.finalized == "Hello", "final text is kept")
        try expect(transcript.volatile.isEmpty, "volatile text is cleared on final")

        try expect(
            transcript.apply(text: " How", isFinal: false, rangeStart: 0.6, rangeEnd: 1.0)
                == "Hello How",
            "next volatile result appends to the final text"
        )
        try expect(
            transcript.apply(text: " How are you?", isFinal: true, rangeStart: 0.6, rangeEnd: 1.2)
                == "Hello How are you?",
            "next final result"
        )
        try expect(
            transcript.finishTurn(at: 2.0) == "Hello How are you?",
            "finishTurn returns the combined text"
        )
        try expect(transcript.combined.isEmpty, "finishTurn clears the transcript")
        try expect(transcript.boundary == 2.0, "finishTurn records the boundary")
        try expect(transcript.finishTurn(at: 2.1) == nil, "empty turn returns nil")

        // Results from before the boundary are stale and ignored.
        try expect(
            !transcript.accepts(rangeStart: 1.9, rangeEnd: 2.0),
            "stale range is not accepted"
        )
        try expect(
            transcript.accepts(rangeStart: 2.0, rangeEnd: 2.02),
            "short range after the boundary is accepted"
        )
        try expect(
            transcript.apply(text: "stale", isFinal: true, rangeStart: 1.9, rangeEnd: 2.0) == nil,
            "stale result is ignored"
        )
        try expect(
            transcript.apply(text: "New", isFinal: false, rangeStart: 2.0, rangeEnd: 2.5)
                == "New",
            "new result after the boundary is accepted"
        )
        try expect(
            transcript.apply(text: "", isFinal: false, rangeStart: 2.0, rangeEnd: 2.5) == nil,
            "empty volatile result does not emit a partial"
        )
        try expect(transcript.combined.isEmpty, "empty volatile result clears the guess")
        try expect(
            transcript.apply(text: "New!", isFinal: true, rangeStart: 2.0, rangeEnd: 2.02)
                == "New!",
            "a short result right after the boundary is accepted"
        )
        try expect(transcript.finishTurn(at: 2.1) == "New!", "short turn finishes")
        try expect(transcript.combined.isEmpty, "short turn clears the transcript")

        var multiple = TranscriptAccumulator()
        try expect(
            multiple.apply(text: "One.", isFinal: true, rangeStart: 0, rangeEnd: 0.5) == "One.",
            "first final"
        )
        try expect(
            multiple.apply(text: " Two.", isFinal: true, rangeStart: 0.5, rangeEnd: 1.0)
                == "One. Two.",
            "second final appends"
        )

        var reset = TranscriptAccumulator()
        _ = reset.apply(text: "Hello", isFinal: false, rangeStart: 0, rangeEnd: 0.5)
        _ = reset.finishTurn(at: 1.0)
        reset.reset()
        try expect(reset.boundary == 0, "reset clears the boundary")
        try expect(
            reset.apply(text: "Again", isFinal: false, rangeStart: 0, rangeEnd: 0.5) == "Again",
            "reset accepts results from time zero"
        )
    }

    // MARK: AudioLevel

    private static func checkAudioLevel() throws {
        try expect(AudioLevel.rms([]) == 0, "empty buffer is silent")
        try expect(AudioLevel.rms([Float](repeating: 0, count: 16)) == 0, "zeros are silent")
        try expect(abs(AudioLevel.rms([1, -1]) - 1) < 0.0001, "full-scale square wave")
        try expect(abs(AudioLevel.rms([0.5, 0.5]) - 0.5) < 0.0001, "constant half scale")
        let expected = Float((0.125 as Double).squareRoot())
        try expect(abs(AudioLevel.rms([0.3, -0.4]) - expected) < 0.0001, "RMS of two samples")
    }

    // MARK: BargeInDetector

    private static func checkBargeIn() throws {
        var detector = BargeInDetector()
        try expect(detector.latency <= 0.15, "barge-in latency must fit in 150 ms")
        try expect(detector.latency == 0.04, "default latency is two 20 ms frames")

        try expect(
            !detector.process(level: 0.5, isSpeaking: false, interruptingEnabled: true),
            "loud audio while Flash is silent is not barge-in"
        )
        try expect(
            !detector.process(level: 0.5, isSpeaking: true, interruptingEnabled: false),
            "interrupting off ignores loud audio"
        )
        try expect(
            !detector.process(level: 0.01, isSpeaking: true, interruptingEnabled: true),
            "quiet audio is not barge-in"
        )
        try expect(
            !detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "one loud frame is not enough"
        )
        try expect(
            detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "two loud frames trigger barge-in"
        )
        try expect(
            !detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "detector resets after firing"
        )
        try expect(
            detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "second pair triggers again"
        )

        // A quiet frame resets the run.
        try expect(
            !detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "first loud frame"
        )
        try expect(
            !detector.process(level: 0.0, isSpeaking: true, interruptingEnabled: true),
            "quiet frame resets the run"
        )
        try expect(
            !detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "loud frame after quiet starts over"
        )
        try expect(
            detector.process(level: 0.04, isSpeaking: true, interruptingEnabled: true),
            "second loud frame after quiet triggers"
        )

        // The threshold is inclusive.
        var boundary = BargeInDetector(threshold: 0.03, requiredFrames: 1, frameDuration: 0.02)
        try expect(
            boundary.process(level: 0.03, isSpeaking: true, interruptingEnabled: true),
            "level equal to the threshold counts"
        )
        try expect(boundary.latency == 0.02, "one-frame latency")

        var reset = BargeInDetector()
        _ = reset.process(level: 0.5, isSpeaking: true, interruptingEnabled: true)
        reset.reset()
        try expect(
            !reset.process(level: 0.5, isSpeaking: true, interruptingEnabled: true),
            "reset clears the loud-frame count"
        )
    }

    // MARK: SpeechActivityDetector

    private static func checkSpeechActivity() throws {
        var detector = SpeechActivityDetector(threshold: 0.02, silenceDuration: 0.8)
        try expect(detector.process(level: 0, frameDuration: 0.02) == nil, "silence is idle")
        try expect(
            detector.process(level: 0.05, frameDuration: 0.02) == .speechStarted,
            "speech starts"
        )
        try expect(
            detector.process(level: 0.05, frameDuration: 0.02) == nil,
            "continued speech has no event"
        )

        // 0.78 s of silence is not enough; the next 20 ms frame ends the turn.
        for _ in 0..<39 {
            try expect(
                detector.process(level: 0, frameDuration: 0.02) == nil,
                "silence before the pause threshold"
            )
        }
        try expect(
            detector.process(level: 0, frameDuration: 0.02) == .turnEnded,
            "pause ends the turn"
        )
        try expect(detector.process(level: 0, frameDuration: 0.02) == nil, "idle after turn end")

        // Speech resets the silence count.
        try expect(
            detector.process(level: 0.05, frameDuration: 0.02) == .speechStarted,
            "speech starts again"
        )
        for _ in 0..<25 {
            _ = detector.process(level: 0, frameDuration: 0.02)
        }
        try expect(
            detector.process(level: 0.05, frameDuration: 0.02) == nil,
            "speech resets the pause timer"
        )
        for _ in 0..<39 {
            try expect(
                detector.process(level: 0, frameDuration: 0.02) == nil,
                "pause timer restarts after speech"
            )
        }
        try expect(
            detector.process(level: 0, frameDuration: 0.02) == .turnEnded,
            "pause ends the turn after speech resumes"
        )

        // Threshold is inclusive.
        var boundary = SpeechActivityDetector(threshold: 0.02, silenceDuration: 0.1)
        try expect(
            boundary.process(level: 0.02, frameDuration: 0.02) == .speechStarted,
            "level equal to the threshold counts as speech"
        )

        var reset = SpeechActivityDetector()
        _ = reset.process(level: 0.05, frameDuration: 0.02)
        reset.reset()
        try expect(!reset.hasSpeech, "reset clears speech state")
        try expect(reset.process(level: 0, frameDuration: 0.02) == nil, "reset returns to idle")
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition {
            throw CheckFailure(message())
        }
    }
}

private func expectOffMain() throws {
    if Thread.isMainThread {
        throw CheckFailure("tap ran on the main thread")
    }
}

/// Lets the check hand one buffer to the background queue that plays the
/// audio thread; nothing else touches it meanwhile.
/// Carries the buffer and the SDK's non-Sendable tap type onto the queue the
/// way AVAudioEngine hands them to its own audio thread.
private struct UncheckedBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let tap: AVAudioNodeTapBlock
}

private final class LevelLog: @unchecked Sendable {
    struct Entry {
        let count: Int
        let peak: Float
        let frameDuration: TimeInterval
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(count: Int, peak: Float, frameDuration: TimeInterval) {
        lock.lock()
        entries.append(Entry(count: count, peak: peak, frameDuration: frameDuration))
        lock.unlock()
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
