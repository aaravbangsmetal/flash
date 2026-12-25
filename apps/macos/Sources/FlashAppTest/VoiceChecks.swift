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
        registry.add("voice.level-meter") { try checkLevelMeter() }
        registry.add("voice.level-envelope") { try checkLevelEnvelope() }
        registry.add("voice.level-timeline") { try checkLevelTimeline() }
        registry.add("voice.notch-level-by-state") { try checkNotchLevelByState() }
        registry.add("voice.transcriber-locale") { try await checkTranscriberLocale() }
        registry.add("voice.failure-notices") { try checkFailureNotices() }
        registry.add("voice.speech-renderer-off-main") { try await checkSpeechRendererOffMain() }
        registry.add("voice.playback-level-tap") { try await checkPlaybackLevelTap() }
        registry.add("voice.speech-shares-mic-engine") { try checkSpeechSharesMicEngine() }
    }

    // MARK: Voice level

    /// A buffer of `count` samples of a sine with the given peak amplitude.
    private static func sine(amplitude: Double, frequency: Double = 1_000, rate: Double = 48_000, count: Int = 4_800) -> [Float] {
        (0..<count).map { index in
            Float(amplitude * sin(2 * .pi * frequency * Double(index) / rate))
        }
    }

    private static func checkLevelMeter() throws {
        try expect(VoiceLevelMeter.level(rms: 0 as Double) == 0, "silence gives 0")
        try expect(VoiceLevelMeter.level(rms: AudioLevel.rms([Float](repeating: 0, count: 960))) == 0, "zeros give 0")
        try expect(VoiceLevelMeter.dbfs(rms: 0) == VoiceLevelMeter.silenceDBFS, "silence has a finite dBFS")
        try expect(VoiceLevelMeter.level(rms: Double.nan) == 0, "NaN is silence")
        try expect(VoiceLevelMeter.level(rms: AudioLevel.rms([Float](repeating: 1, count: 960))) == 1, "full scale gives 1")
        try expect(VoiceLevelMeter.level(rms: AudioLevel.rms(sine(amplitude: 1))) == 1, "full-scale sine gives 1")
        // -50 dBFS is the floor and -10 dBFS the ceiling.
        try expect(VoiceLevelMeter.level(rms: pow(10, -50.0 / 20)) < 1e-9, "the floor gives 0")
        try expect(abs(VoiceLevelMeter.level(rms: pow(10, -10.0 / 20)) - 1) < 1e-9, "the ceiling gives 1")
        try expect(abs(VoiceLevelMeter.level(rms: pow(10, -30.0 / 20)) - 0.5) < 1e-9, "-30 dBFS is half way")
        // A 0.1-peak sine has RMS 0.1/√2, about -23.01 dBFS: (50 - 23.01) / 40.
        let quiet = VoiceLevelMeter.level(rms: AudioLevel.rms(sine(amplitude: 0.1)))
        let expected = (20 * log10(0.1 / 2.0.squareRoot()) + 50) / 40
        try expect(abs(quiet - expected) < 0.002, "0.1 sine level \(quiet), expected \(expected)")
        try expect(abs(expected - 0.6747) < 0.001, "expected value for the 0.1 sine")
        try expect(VoiceLevelMeter.level(rms: AudioLevel.rms(sine(amplitude: 0.001))) == 0, "a sine under the floor gives 0")
        // Deterministic: the same audio always gives the same level.
        let again = VoiceLevelMeter.level(rms: AudioLevel.rms(sine(amplitude: 0.1)))
        try expect(again == quiet, "the level path is deterministic")
    }

    private static func checkLevelEnvelope() throws {
        var rise = LevelEnvelope()
        rise.process(1, duration: 0.02)
        try expect(abs(rise.value - (1 - exp(-0.02 / 0.015))) < 1e-9, "attack follows its time constant")
        rise.process(1, duration: 0.03)
        try expect(rise.value > 0.95, "attack reaches the level within 50 ms")

        var fall = LevelEnvelope()
        fall.process(1, duration: 1)
        try expect(fall.value > 0.999, "settles at the target")
        fall.process(0, duration: 0.05)
        try expect(abs(fall.value - exp(-0.05 / 0.2)) < 1e-6, "release follows its time constant")
        try expect(fall.value > 0.7, "release is slower than attack")
        fall.process(0, duration: 2)
        try expect(fall.value < 0.001, "release falls to silence")

        var clamp = LevelEnvelope()
        clamp.process(4, duration: 1)
        try expect(clamp.value <= 1, "levels above 1 are clamped")
        clamp.process(.nan, duration: 0.02)
        try expect(clamp.value.isFinite && clamp.value < 1, "NaN is treated as silence")
        let before = clamp.value
        clamp.process(1, duration: 0)
        try expect(clamp.value == before, "zero duration doesn't move")
        clamp.reset()
        try expect(clamp.value == 0, "reset is silence")
    }

    private static func checkLevelTimeline() throws {
        var timeline = VoiceLevelTimeline()
        try expect(timeline.tick(elapsed: 1 / 30) == 0, "nothing queued is silence")
        // One 100 ms tap buffer arrives as five 20 ms windows at once.
        timeline.push([1, 1, 1, 1, 1])
        try expect(abs(timeline.queuedDuration - 0.1) < 1e-9, "five windows queued")
        let first = timeline.tick(elapsed: 1 / 30)
        try expect(abs(first - (1 - exp(-0.02 / 0.015))) < 1e-9, "a 33 ms tick plays one 20 ms window")
        var ticks = 1
        while timeline.queuedDuration > 0, ticks < 20 {
            _ = timeline.tick(elapsed: 1 / 30)
            ticks += 1
        }
        try expect(ticks == 3, "100 ms of windows plays over three 30 Hz ticks, took \(ticks)")
        let held = timeline.level
        try expect(timeline.tick(elapsed: 1 / 30) == held, "an empty queue holds until the next buffer")

        var capped = VoiceLevelTimeline()
        capped.push([Double](repeating: 0.5, count: 100))
        try expect(capped.queuedDuration <= capped.maximumLag + 1e-9, "the queue never lags more than its cap")
        capped.reset()
        try expect(capped.level == 0 && capped.queuedDuration == 0, "reset clears the queue and level")
    }

    private static func checkNotchLevelByState() throws {
        let levels = VoiceLevels(user: 0.4, flash: 0.7)
        try expect(levels.notchLevel(for: .listening, muted: false) == 0.4, "listening shows the user's voice")
        try expect(levels.notchLevel(for: .listening, muted: true) == nil, "muted shows no level")
        try expect(levels.notchLevel(for: .speaking, muted: false) == 0.7, "speaking shows Flash's voice")
        try expect(levels.notchLevel(for: .speaking, muted: true) == 0.7, "mute doesn't hide Flash's voice")
        for state in [SessionState.idle, .thinking, .acting] {
            try expect(levels.notchLevel(for: state, muted: false) == nil, "\(state) has no level")
        }
        try expect(VoiceLevels.silent.notchLevel(for: .speaking, muted: false) == nil, "no speech audio is nil")
        try expect(VoiceLevels.silent.notchLevel(for: .listening, muted: false) == nil, "no mic audio is nil")
    }

    // MARK: Listening setup

    private static func checkTranscriberLocale() async throws {
        let candidates = TranscriberLocale.candidates(
            current: Locale(identifier: "en_IN"),
            preferredLanguages: ["en-IN", "fr-FR", "en-IN"]
        )
        try expect(
            candidates.map(\.identifier) == ["en_IN", "en-IN", "fr-FR"],
            "candidates keep order without duplicates: \(candidates.map(\.identifier))"
        )
        let supported = ["fr_FR", "de_DE"]
        let picked = await TranscriberLocale.pick(from: candidates) { locale in
            let key = locale.identifier.replacingOccurrences(of: "-", with: "_")
            return supported.contains(key) ? Locale(identifier: key) : nil
        }
        try expect(picked?.identifier == "fr_FR", "the first supported preferred language wins")
        let none = await TranscriberLocale.pick(from: [Locale(identifier: "xx_YY")]) { _ in nil }
        try expect(none == nil, "no supported preference is a failure, never an arbitrary locale")
    }

    private static func checkFailureNotices() throws {
        var codes = Set<String>()
        for failure in VoiceFailure.allCases {
            try expect(!failure.notice.isEmpty, "\(failure) has a notice")
            try expect(failure.rawValue.allSatisfy { $0.isLowercase || $0 == "_" }, "\(failure) code is snake case")
            codes.insert(failure.rawValue)
        }
        try expect(codes.count == VoiceFailure.allCases.count, "failure codes are unique")
        try expect(VoiceFailure.microphoneDenied.isPermission, "microphone is a permission")
        try expect(VoiceFailure.speechRecognitionDenied.isPermission, "speech recognition is a permission")
        try expect(!VoiceFailure.assetInstallFailed.isPermission, "asset install isn't a permission")
        try expect(VoiceFailure.microphoneDenied.notice.contains("Microphone"), "names the microphone")
        try expect(VoiceFailure.speechRecognitionDenied.notice.contains("Speech Recognition"), "names speech recognition")
        try expect(VoiceFailure.microphoneDenied.notice.contains("System Settings"), "says where to allow it")
    }

    // MARK: Speech out

    /// `AVSpeechSynthesizer.write` calls back on its own queue. This drives the
    /// real buffer callback from a background queue with a synthesizer-like
    /// 22.05 kHz Int16 buffer, then the zero-length end marker, so a callback
    /// that inherited the main actor crashes here instead of in the app.
    private static func checkSpeechRendererOffMain() async throws {
        guard let output = VoiceController.playbackFormat,
              let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 22_050, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 2_205),
              let end = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 1),
              let samples = buffer.int16ChannelData
        else {
            throw CheckFailure("could not build speech buffers")
        }
        buffer.frameLength = 2_205
        for index in 0..<Int(buffer.frameLength) {
            samples[0][index] = Int16(8_000 * sin(2 * .pi * 440 * Double(index) / 22_050))
        }
        end.frameLength = 0
        let renderer = SpeechRenderer(outputFormat: output)
        let log = SpeechLog()
        let callback = SpeechRenderer.callback(renderer: renderer) { delivered in
            log.record(delivered.map { Int($0.buffer.frameLength) }, offMain: !Thread.isMainThread,
                       format: delivered?.buffer.format)
        }
        let input = UncheckedSpeech(buffer: buffer, end: end, callback: callback)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                input.callback(input.buffer)
                input.callback(input.end)
                done.resume()
            }
        }
        let entries = log.snapshot()
        try expect(entries.allSatisfy(\.offMain), "speech callback ran on the main thread")
        try expect(entries.last?.frames == nil, "the end marker is delivered last")
        try expect(entries.dropLast().allSatisfy { $0.frames != nil }, "only the last delivery is the end")
        try expect(entries.dropLast().allSatisfy { $0.format == output }, "every buffer is in the playback format")
        let frames = entries.compactMap(\.frames).reduce(0, +)
        // 100 ms at 22.05 kHz becomes about 4,800 frames at 48 kHz.
        try expect(abs(frames - 4_800) <= 64, "resampled frame count \(frames)")
    }

    private static func checkPlaybackLevelTap() async throws {
        guard let format = VoiceController.playbackFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800),
              let samples = buffer.floatChannelData
        else {
            throw CheckFailure("could not build a playback buffer")
        }
        buffer.frameLength = 4_800
        let wave = sine(amplitude: 0.1)
        for index in 0..<wave.count {
            samples[0][index] = wave[index]
        }
        let log = LevelLog()
        let block = PlaybackLevelTap.block { levels in
            log.record(count: levels.count, peak: levels.max() ?? 0, frameDuration: 0.02)
        }
        let sendable = UncheckedBuffer(buffer: buffer, tap: block)
        let when = AVAudioTime(sampleTime: 0, atRate: format.sampleRate)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                sendable.tap(sendable.buffer, when)
                done.resume()
            }
        }
        let entries = log.snapshot()
        try expect(entries.count == 1, "the playback tap reported \(entries.count) times")
        try expect(entries.first?.count == 5, "100 ms is five 20 ms windows")
        let level = VoiceLevelMeter.level(rms: entries.first?.peak ?? 0)
        try expect(abs(level - 0.6747) < 0.01, "Flash's level comes from its samples: \(level)")
    }

    private static func checkSpeechSharesMicEngine() throws {
        // Building the controller opens no device; it only attaches the node.
        let controller = VoiceController()
        try expect(controller.speechSharesMicEngine, "speech must play on the mic's voice-processing engine")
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

private struct UncheckedSpeech: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let end: AVAudioPCMBuffer
    let callback: AVSpeechSynthesizer.BufferCallback
}

private final class SpeechLog: @unchecked Sendable {
    struct Entry {
        let frames: Int?
        let offMain: Bool
        let format: AVAudioFormat?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(_ frames: Int?, offMain: Bool, format: AVAudioFormat?) {
        lock.lock()
        entries.append(Entry(frames: frames, offMain: offMain, format: format))
        lock.unlock()
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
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
