import AVFoundation
import CoreBridge
import CoreGraphics
import Foundation
import ImageIO
import Settings
import Shared
import Speech
import SwiftUI
import UniformTypeIdentifiers
import Voice

/// P1.3 voice checks: pure parsers and detectors on synthetic streams. This
/// file also checks P2.8's cloud speech round trips, the live-engine media
/// bridge, and the real-level and echo-cancellation paths (#21, #32). No mic,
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
        registry.add("voice.live-player-path") { try checkLivePlayerPath() }
        registry.add("voice.live-levels-pipeline") { try checkLiveLevelsPipeline() }
        registry.add("voice.speech-selection") { try checkSpeechSelection() }
        registry.add("voice.voice-settings-keys") { try checkVoiceSettingsKeys() }
        registry.add("voice.provider-model") { try checkProviderModel() }
        registry.add("voice.pcm16-codec") { try checkPCM16Codec() }
        registry.add("voice.pcm16-tap-off-main") { try await checkPCM16TapOffMain() }
        registry.add("voice.cloud-turn-recorder") { try checkCloudTurnRecorder() }
        registry.add("voice.speech-router") { try await checkSpeechRouter() }
        registry.add("voice.speech-core-roundtrip") { try await checkSpeechCoreRoundTrip() }
        registry.add("voice.speech-failure-notices") { try checkSpeechFailureNotices() }
        registry.add("voice.live-media-policy") { try checkLiveMediaPolicy() }
        registry.add("voice.live-frame-encoder") { try checkLiveFrameEncoder() }
        addVoiceSurfaces(registry)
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
        // The mic tap is installed on `micEngine.inputNode` in startEngine, so
        // the player and the tap share the engine that runs voice processing.
        let controller = VoiceController()
        try expect(controller.speechSharesMicEngine, "speech must play on the mic's voice-processing engine")
        try expect(
            controller.speechPlayerNode.engine === controller.micEngine,
            "the player node must be attached to the engine that owns the mic tap"
        )
    }

    /// #32: live-engine audio and provider voices take the same path choice as
    /// system speech. While the mic is open and the engine runs, they play on
    /// the voice-processing engine so echo cancellation has Flash's speech as
    /// its reference; with the mic muted they use the output-only engine.
    private static func checkLivePlayerPath() throws {
        try expect(
            VoiceController.playbackPath(
                current: nil,
                micLive: true,
                engineRunning: true,
                playerConnected: true
            ) == .voiceProcessing,
            "a new answer plays on the mic engine while the mic is open"
        )
        try expect(
            VoiceController.playbackPath(
                current: nil,
                micLive: false,
                engineRunning: true,
                playerConnected: true
            ) == .outputOnly,
            "with the mic off, answers never open the mic engine"
        )
        try expect(
            VoiceController.playbackPath(
                current: nil,
                micLive: true,
                engineRunning: false,
                playerConnected: true
            ) == .outputOnly,
            "a stopped mic engine falls back to output-only"
        )
        try expect(
            VoiceController.playbackPath(
                current: nil,
                micLive: true,
                engineRunning: true,
                playerConnected: false
            ) == .outputOnly,
            "the player must be connected to the mic engine"
        )
        try expect(
            VoiceController.playbackPath(
                current: .voiceProcessing,
                micLive: false,
                engineRunning: true,
                playerConnected: true
            ) == .voiceProcessing,
            "an answer stays on the engine it started on"
        )
        try expect(
            VoiceController.playbackPath(
                current: .voiceProcessing,
                micLive: true,
                engineRunning: false,
                playerConnected: true
            ) == .outputOnly,
            "a stopped mic engine moves the rest of the answer"
        )
        try expect(
            VoiceController.playbackPath(
                current: .outputOnly,
                micLive: true,
                engineRunning: true,
                playerConnected: true
            ) == .outputOnly,
            "an answer that started output-only never hops engines"
        )
    }

    /// #21: the notch's levels come from measured samples. The mic's 20 ms RMS
    /// windows become the user's level while listening, and the player tap's
    /// windows become Flash's level while speaking. Nothing here is random or
    /// resting, and nil means no audio.
    private static func checkLiveLevelsPipeline() throws {
        let wave = sine(amplitude: 0.1)
        let framesPerWindow = 960
        var windows: [Double] = []
        for start in stride(from: 0, to: wave.count, by: framesPerWindow) {
            let slice = Array(wave[start..<min(wave.count, start + framesPerWindow)])
            windows.append(VoiceLevelMeter.level(rms: AudioLevel.rms(slice)))
        }
        try expect(windows.count == 5, "100 ms is five 20 ms windows")

        var userTimeline = VoiceLevelTimeline()
        userTimeline.push(windows)
        var userLevel = 0.0
        for _ in 0..<6 {
            userLevel = userTimeline.tick(elapsed: 1.0 / 30.0)
        }
        let expected = (20 * log10(0.1 / 2.0.squareRoot()) + 50) / 40
        try expect(abs(userLevel - expected) < 0.02, "user level \(userLevel), expected \(expected)")
        let listening = VoiceLevels(user: userLevel, flash: nil)
        try expect(
            listening.notchLevel(for: .listening, muted: false) == userLevel,
            "the notch gets the measured user level while listening"
        )
        try expect(listening.notchLevel(for: .listening, muted: true) == nil, "muted draws no level")

        let loudWindows = Array(
            repeating: VoiceLevelMeter.level(rms: AudioLevel.rms(sine(amplitude: 0.3))),
            count: 5
        )
        var flashTimeline = VoiceLevelTimeline()
        flashTimeline.push(loudWindows)
        var flashLevel = 0.0
        for _ in 0..<6 {
            flashLevel = flashTimeline.tick(elapsed: 1.0 / 30.0)
        }
        try expect(flashLevel > 0.5, "flash level \(flashLevel) should be lively")
        let speaking = VoiceLevels(user: 0.1, flash: flashLevel)
        try expect(
            speaking.notchLevel(for: .speaking, muted: false) == flashLevel,
            "the notch gets Flash's measured level while speaking"
        )
        try expect(
            speaking.notchLevel(for: .speaking, muted: true) == flashLevel,
            "mute does not hide Flash's own level"
        )

        // Deterministic: the same samples always give the same level.
        var again = VoiceLevelTimeline()
        again.push(loudWindows)
        var againLevel = 0.0
        for _ in 0..<6 {
            againLevel = again.tick(elapsed: 1.0 / 30.0)
        }
        try expect(againLevel == flashLevel, "the level path is deterministic")

        // Real silence is a measured 0 (flat dots), not nil (no audio).
        let quiet = VoiceLevels(
            user: VoiceLevelMeter.level(rms: AudioLevel.rms([Float](repeating: 0, count: 960))),
            flash: nil
        )
        try expect(quiet.notchLevel(for: .listening, muted: false) == 0, "silence is a measured zero")
        try expect(
            VoiceLevels.silent.notchLevel(for: .listening, muted: false) == nil,
            "no mic audio is nil"
        )
        try expect(
            VoiceLevels.silent.notchLevel(for: .speaking, muted: false) == nil,
            "no speech audio is nil"
        )
    }

    // MARK: Cloud speech and live media (P2.8 app half)

    private static func checkSpeechSelection() throws {
        let onDevice = SpeechSelection.resolve(
            speechToText: .onDevice,
            voiceSource: .system,
            cloudBaseURL: "https://example.test/v1",
            cloudModel: "whisper-1",
            cloudKey: "sk-transcribe",
            providerBaseURL: "https://example.test/v1",
            providerModel: "tts-1",
            providerVoice: "alloy",
            providerKey: "sk-synth"
        )
        try expect(onDevice.transcribe == nil && onDevice.synthesize == nil, "Apple speech sends no cloud providers")

        let cloud = SpeechSelection.resolve(
            speechToText: .cloud,
            voiceSource: .provider,
            cloudBaseURL: "  https://example.test/v1  ",
            cloudModel: " whisper-1 ",
            cloudKey: " sk-transcribe ",
            providerBaseURL: "   ",
            providerModel: " tts-1 ",
            providerVoice: " alloy ",
            providerKey: "sk-synth"
        )
        try expect(
            cloud.transcribe == SpeechProviderChoice(
                baseURL: "https://example.test/v1",
                model: "whisper-1",
                apiKey: "sk-transcribe"
            ),
            "transcribe provider: \(String(describing: cloud.transcribe))"
        )
        try expect(
            cloud.synthesize == SpeechProviderChoice(
                baseURL: nil,
                model: "tts-1",
                voice: "alloy",
                apiKey: "sk-synth"
            ),
            "synthesize provider: \(String(describing: cloud.synthesize))"
        )
        let debug = String(describing: cloud)
        try expect(!debug.contains("sk-transcribe") && !debug.contains("sk-synth"), "selection debug leaked a key")
        try expect(debug.contains("<redacted>"), "selection debug redacts keys")

        // Model and voice are the user's provider values; blank fields mean the
        // provider's documented default, never a built-in list.
        let bare = SpeechSelection.resolve(
            speechToText: .cloud,
            voiceSource: .provider,
            cloudBaseURL: " ",
            cloudModel: "",
            cloudKey: "",
            providerBaseURL: "",
            providerModel: " ",
            providerVoice: "",
            providerKey: nil
        )
        try expect(bare.transcribe == SpeechProviderChoice(), "blank transcribe fields become defaults")
        try expect(bare.synthesize == SpeechProviderChoice(), "blank synthesize fields become defaults")

        let local = SpeechSelection.resolve(
            speechToText: .local,
            voiceSource: .system,
            cloudBaseURL: "",
            cloudModel: "whisper-1",
            cloudKey: nil,
            providerBaseURL: "",
            providerModel: "tts-1",
            providerVoice: "alloy",
            providerKey: nil
        )
        try expect(local.transcribe == nil, "only the cloud option sends a transcribe provider")
    }

    private static func checkVoiceSettingsKeys() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        try expect(SettingsKeys.speechCloudBaseURL.read(from: defaults).isEmpty, "cloud base URL default")
        try expect(SettingsKeys.speechCloudModel.read(from: defaults).isEmpty, "cloud model default")
        try expect(SettingsKeys.voiceSource.read(from: defaults) == .system, "voice source default")
        try expect(SettingsKeys.providerVoiceBaseURL.read(from: defaults).isEmpty, "provider base URL default")
        try expect(SettingsKeys.providerVoiceModel.read(from: defaults).isEmpty, "provider model default")
        try expect(SettingsKeys.providerVoice.read(from: defaults).isEmpty, "provider voice default")
        try expect(SettingsKeys.liveScreenFrames.read(from: defaults) == false, "live frames default off")

        SettingsKeys.speechCloudBaseURL.write("https://example.test/v1", to: defaults)
        SettingsKeys.speechCloudModel.write("whisper-1", to: defaults)
        SettingsKeys.voiceSource.write(.provider, to: defaults)
        SettingsKeys.providerVoiceBaseURL.write("https://example.test/v1", to: defaults)
        SettingsKeys.providerVoiceModel.write("tts-1", to: defaults)
        SettingsKeys.providerVoice.write("alloy", to: defaults)
        SettingsKeys.liveScreenFrames.write(true, to: defaults)
        try expect(SettingsKeys.speechCloudBaseURL.read(from: defaults) == "https://example.test/v1", "cloud base URL write")
        try expect(SettingsKeys.speechCloudModel.read(from: defaults) == "whisper-1", "cloud model write")
        try expect(SettingsKeys.voiceSource.read(from: defaults) == .provider, "voice source write")
        try expect(SettingsKeys.providerVoiceBaseURL.read(from: defaults) == "https://example.test/v1", "provider base URL write")
        try expect(SettingsKeys.providerVoiceModel.read(from: defaults) == "tts-1", "provider model write")
        try expect(SettingsKeys.providerVoice.read(from: defaults) == "alloy", "provider voice write")
        try expect(SettingsKeys.liveScreenFrames.read(from: defaults) == true, "live frames write")
        try expect(SpeechSecrets.transcribe != SpeechSecrets.synthesize, "one Keychain account per direction")
        try expect(SpeechSecrets.transcribe.hasPrefix("speech."), "speech key names are namespaced")
    }

    private static func checkProviderModel() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = MemorySecretStore()
        var changes = 0
        let model = VoiceProviderModel(defaults: defaults, secrets: secrets) { changes += 1 }
        try expect(model.cloudBaseURL.isEmpty && model.cloudModel.isEmpty, "cloud fields start empty")
        try expect(model.voiceSource == .system, "system voice is the default")
        try expect(!model.hasTranscribeKey && !model.hasSynthesizeKey, "no keys start stored")
        try expect(!model.liveScreenFrames, "live frames start off")

        model.cloudBaseURL = "https://example.test/v1"
        model.cloudModel = "whisper-1"
        model.voiceSource = .provider
        model.providerVoiceBaseURL = "https://example.test/v1"
        model.providerVoiceModel = "tts-1"
        model.providerVoice = "alloy"
        model.liveScreenFrames = true
        try expect(SettingsKeys.speechCloudBaseURL.read(from: defaults) == "https://example.test/v1", "base URL persisted")
        try expect(SettingsKeys.speechCloudModel.read(from: defaults) == "whisper-1", "model persisted")
        try expect(SettingsKeys.voiceSource.read(from: defaults) == .provider, "voice source persisted")
        try expect(SettingsKeys.providerVoiceBaseURL.read(from: defaults) == "https://example.test/v1", "provider base URL persisted")
        try expect(SettingsKeys.providerVoiceModel.read(from: defaults) == "tts-1", "provider model persisted")
        try expect(SettingsKeys.providerVoice.read(from: defaults) == "alloy", "provider voice persisted")
        try expect(SettingsKeys.liveScreenFrames.read(from: defaults) == true, "live frames persisted")
        try expect(changes >= 7, "every edit notified the coordinator")

        // Keys live only in the secret store, trimmed, never in defaults.
        model.transcribeKeyDraft = "  sk-transcribe  "
        model.saveTranscribeKey()
        try expect(model.hasTranscribeKey && model.transcribeKeyDraft.isEmpty, "key saved and draft cleared")
        try expect(try secrets.read(for: SpeechSecrets.transcribe) == "sk-transcribe", "trimmed key stored")
        try expect(defaults.string(forKey: SpeechSecrets.transcribe) == nil, "key never written to defaults")
        try expect(defaults.string(forKey: "sk-transcribe") == nil, "key value never written to defaults")
        try expect(!String(describing: model).contains("sk-transcribe"), "model debug leaked the key")

        model.synthesizeKeyDraft = "   "
        model.saveSynthesizeKey()
        try expect(model.keyError != nil && !model.hasSynthesizeKey, "blank key is rejected with a message")
        model.synthesizeKeyDraft = "sk-synth"
        model.saveSynthesizeKey()
        try expect(model.hasSynthesizeKey && model.keyError == nil, "second key saved")
        try expect(try secrets.read(for: SpeechSecrets.synthesize) == "sk-synth", "second key stored in Keychain store")

        let reloaded = VoiceProviderModel(defaults: defaults, secrets: secrets)
        try expect(reloaded.cloudModel == "whisper-1" && reloaded.voiceSource == .provider, "settings reload")
        try expect(reloaded.hasTranscribeKey && reloaded.hasSynthesizeKey, "key presence reloads")
        try expect(reloaded.providerVoice == "alloy" && reloaded.liveScreenFrames, "provider fields reload")

        model.removeTranscribeKey()
        try expect(!model.hasTranscribeKey && (try secrets.read(for: SpeechSecrets.transcribe)) == nil, "key removed")
        model.removeSynthesizeKey()
        try expect(!model.hasSynthesizeKey, "second key removed")
    }

    // MARK: PCM16 and cloud turns

    private static func checkPCM16Codec() throws {
        let samples: [Int16] = [0, 100, -100, 32_767, -32_768, 42]
        let data = PCM16Audio.data(samples: samples)
        try expect(data.count == samples.count * 2, "two bytes per sample")
        try expect(data[0] == 0 && data[1] == 0, "zero is little-endian")
        try expect(data[2] == 100 && data[3] == 0, "100 is little-endian")
        try expect(data[4] == 0x9C && data[5] == 0xFF, "-100 is 0xFF9C little-endian")

        guard let buffer = PCM16Audio.buffer(pcm16: data, rate: 16_000) else {
            throw CheckFailure("could not decode PCM16")
        }
        try expect(buffer.frameLength == 6, "frame count")
        try expect(buffer.format.sampleRate == 16_000 && buffer.format.channelCount == 1, "buffer format")
        try expect(PCM16Audio.samples(from: buffer) == samples, "samples round trip")

        if let odd = PCM16Audio.buffer(pcm16: data + Data([0x7F]), rate: 16_000) {
            try expect(odd.frameLength == 6, "a trailing odd byte is dropped")
        } else {
            throw CheckFailure("odd-length PCM16 should still decode the whole samples")
        }
        try expect(PCM16Audio.buffer(pcm16: data, rate: 7_999) == nil, "rates under 8 kHz are invalid")
        try expect(PCM16Audio.buffer(pcm16: data, rate: 48_001) == nil, "rates over 48 kHz are invalid")
        try expect(PCM16Audio.buffer(pcm16: Data(), rate: 16_000) == nil, "empty audio is invalid")
        try expect(PCM16Audio.buffer(pcm16: Data([1]), rate: 16_000) == nil, "one byte is invalid")
        try expect(PCM16Audio.buffer(pcm16: data, rate: 8_000) != nil, "8 kHz is valid")
        try expect(PCM16Audio.buffer(pcm16: data, rate: 48_000) != nil, "48 kHz is valid")
        try expect(PCM16Audio.isValidRate(24_000) && PCM16Audio.isValidRate(16_000), "live rates are valid")
    }

    /// The PCM16 mic tap runs on the audio thread, resamples 48 kHz float to
    /// the target rate, and reports real levels. This drives the real tap
    /// block from a background queue with a synthetic buffer, so a main-actor
    /// tap or a wrong conversion fails here instead of in a live session.
    private static func checkPCM16TapOffMain() async throws {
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
        let wave = sine(amplitude: 0.2)
        for index in 0..<wave.count {
            samples[0][index] = wave[index]
        }
        let log = PCM16TapLog()
        let block = AudioPCMTap.block(
            converter: converter,
            outputFormat: output,
            inputSampleRate: input.sampleRate,
            onChunk: { data in
                log.recordChunk(data, offMain: !Thread.isMainThread)
            },
            onLevels: { levels, frameDuration, _ in
                log.recordLevels(count: levels.count, peak: levels.max() ?? 0, frameDuration: frameDuration, offMain: !Thread.isMainThread)
            }
        )
        let when = AVAudioTime(sampleTime: 0, atRate: input.sampleRate)
        let sendable = UncheckedBuffer(buffer: buffer, tap: block)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                sendable.tap(sendable.buffer, when)
                done.resume()
            }
        }
        let chunks = log.chunks()
        let levelEntries = log.levels()
        try expect(!chunks.isEmpty, "the tap produced no PCM16 chunks")
        try expect(chunks.allSatisfy(\.offMain), "the PCM16 tap ran on the main thread")
        try expect(levelEntries.count == 1 && levelEntries[0].count == 5, "expected five 20 ms level windows")
        // A 0.2-peak sine has RMS 0.2/√2 ≈ 0.14.
        try expect((levelEntries.first?.peak ?? 0) > 0.1, "tap level too low")
        try expect(abs((levelEntries.first?.frameDuration ?? 0) - 0.02) < 1e-9, "20 ms windows")
        try expect(levelEntries.allSatisfy(\.offMain), "the tap levels ran on the main thread")

        let data = chunks.reduce(into: Data()) { $0.append($1.data) }
        // 100 ms at 16 kHz is 1,600 frames: 3,200 bytes. The resampler holds a
        // few milliseconds back for its filter, so allow up to 20 ms short.
        try expect(data.count >= 2_560 && data.count <= 3_200, "100 ms at 16 kHz was \(data.count) bytes")
        try expect(data.count % 2 == 0, "PCM16 chunks are whole samples")
        guard let decoded = PCM16Audio.buffer(pcm16: data, rate: 16_000) else {
            throw CheckFailure("tap chunks are not valid PCM16")
        }
        let floats = PCM16Audio.samples(from: decoded).map { Float($0) / 32_768 }
        let level = AudioLevel.rms(floats)
        let expected = Float(0.2 / 2.0.squareRoot())
        try expect(abs(level - expected) < 0.03, "decoded RMS \(level), expected about \(expected)")
    }

    private static func checkCloudTurnRecorder() throws {
        var recorder = CloudTurnRecorder(rate: 16_000, maximumDuration: 1.0)
        try expect(recorder.isEmpty && !recorder.isFull, "starts empty")
        try expect(recorder.append(Data()) == false, "empty chunk does not fill it")
        let half = Data(repeating: 1, count: 16_000)
        try expect(recorder.append(half) == false, "half a second is under the limit")
        try expect(abs(recorder.duration - 0.5) < 1e-6, "duration from bytes and rate")
        try expect(recorder.append(half) == true, "one second reaches the limit")
        try expect(recorder.isFull, "recorder is full")
        let taken = recorder.take()
        try expect(taken.count == 32_000, "take returns every byte")
        try expect(taken == half + half, "take returns the recorded audio in order")
        try expect(recorder.isEmpty && !recorder.isFull, "take clears the recorder")
        _ = recorder.append(Data(repeating: 2, count: 4))
        try expect(recorder.take() == Data(repeating: 2, count: 4), "the next turn is separate")
        recorder.reset()
        try expect(recorder.isEmpty, "reset clears it")

        var sixty = CloudTurnRecorder()
        try expect(sixty.rate == 16_000 && sixty.maximumDuration == 60, "defaults match the protocol limit")
        let almost = Data(repeating: 0, count: 16_000 * 2 * 60 - 320)
        try expect(sixty.append(almost) == false, "just under 60 seconds")
        try expect(sixty.append(Data(repeating: 0, count: 320)) == true, "60 seconds stops the turn")
    }

    /// The router's request/response round trip against a scripted core: one
    /// answer per ID, safe provider errors, late or unknown replies dropped,
    /// send failure and timeout both safe.
    private static func checkSpeechRouter() async throws {
        let log = SpeechRouterLog()
        let router = CoreSpeechRouter(
            transcribeTimeout: .seconds(2),
            synthesizeTimeout: .seconds(2),
            sendTranscribe: { id, pcm16, rate, language in
                log.recordTranscribe(id: id, pcm16: pcm16, rate: rate, language: language)
                return true
            },
            sendSynthesize: { id, text, voice in
                log.recordSynthesize(id: id, text: text, voice: voice)
                return true
            }
        )

        // Transcribe success.
        let audio = PCM16Audio.data(samples: [1, 2, 3, 4])
        let transcribeTask = Task {
            await router.transcribe(pcm16: audio, rate: 16_000, language: "en")
        }
        try await waitForRouter { log.transcribes.count == 1 }
        let sent = log.transcribes[0]
        try expect(sent.pcm16 == audio && sent.rate == 16_000 && sent.language == "en", "transcribe request fields")
        try expect(router.pendingCount == 1, "one request pending")
        router.resolveTranscript(id: sent.id, ok: true, text: "open notes", error: nil)
        let transcript = await transcribeTask.value
        try expect(transcript == .success("open notes"), "transcript result: \(transcript)")
        try expect(router.pendingCount == 0, "answered request is cleared")
        // A second answer for the same ID is ignored safely.
        router.resolveTranscript(id: sent.id, ok: true, text: "again", error: nil)
        router.resolveTranscript(id: "unknown", ok: false, text: "", error: nil)

        // Transcribe provider error with HTTP status.
        let failedTask = Task { await router.transcribe(pcm16: audio, rate: 16_000, language: nil) }
        try await waitForRouter { log.transcribes.count == 2 }
        let failedID = log.transcribes[1].id
        router.resolveTranscript(
            id: failedID,
            ok: false,
            text: "",
            error: ProviderFailure(code: .unauthorized, status: 401)
        )
        let failed = await failedTask.value
        try expect(
            failed == .failure(.provider(ProviderFailure(code: .unauthorized, status: 401))),
            "transcribe error: \(failed)"
        )
        if case .failure(let error) = failed {
            let notice = SpeechFailure(error)
            try expect(notice.code == "unauthorized", "error code kept")
            try expect(notice.notice.contains("401"), "HTTP status is named safely: \(notice.notice)")
        }

        // Synthesize success, with the provider voice override.
        let synthTask = Task { await router.synthesize(text: "Done.", voice: "alloy") }
        try await waitForRouter { log.synthesizes.count == 1 }
        let synth = log.synthesizes[0]
        try expect(synth.text == "Done." && synth.voice == "alloy", "synthesize request fields")
        let pcm = PCM16Audio.data(samples: [10, -10, 20])
        router.resolveAudio(id: synth.id, ok: true, pcm16: pcm, rate: 24_000, error: nil)
        let audioResult = await synthTask.value
        try expect(audioResult == .success(SpeechAudio(pcm16: pcm, rate: 24_000)), "audio result: \(audioResult)")

        // Synthesize with a bad reply: ok but no audio or an invalid rate.
        let badTask = Task { await router.synthesize(text: "Bad.", voice: nil) }
        try await waitForRouter { log.synthesizes.count == 2 }
        router.resolveAudio(id: log.synthesizes[1].id, ok: true, pcm16: Data(), rate: 24_000, error: nil)
        let bad = await badTask.value
        try expect(bad == .failure(.provider(ProviderFailure(code: .badResponse))), "empty audio: \(bad)")
        try expect(log.synthesizes[1].voice == nil, "no override when no voice is set")

        let rateTask = Task { await router.synthesize(text: "Rate.", voice: nil) }
        try await waitForRouter { log.synthesizes.count == 3 }
        router.resolveAudio(id: log.synthesizes[2].id, ok: true, pcm16: pcm, rate: 0, error: nil)
        let badRate = await rateTask.value
        try expect(badRate == .failure(.provider(ProviderFailure(code: .badResponse))), "bad rate: \(badRate)")

        // Synthesize provider failure.
        let errorTask = Task { await router.synthesize(text: "Fail.", voice: nil) }
        try await waitForRouter { log.synthesizes.count == 4 }
        router.resolveAudio(
            id: log.synthesizes[3].id,
            ok: false,
            pcm16: Data(),
            rate: 0,
            error: ProviderFailure(code: .noProvider)
        )
        let synthError = await errorTask.value
        try expect(
            synthError == .failure(.provider(ProviderFailure(code: .noProvider))),
            "synthesize error: \(synthError)"
        )

        // A core that refuses the send answers `unavailable` at once.
        let refusing = CoreSpeechRouter(
            sendTranscribe: { _, _, _, _ in false },
            sendSynthesize: { _, _, _ in false }
        )
        let unavailable = await refusing.transcribe(pcm16: audio, rate: 16_000, language: nil)
        try expect(unavailable == .failure(.unavailable), "send failure: \(unavailable)")
        let unavailableSynth = await refusing.synthesize(text: "Hi", voice: nil)
        try expect(unavailableSynth == .failure(.unavailable), "send failure synth: \(unavailableSynth)")

        // No reply within the timeout answers safely and clears the waiter.
        let slow = CoreSpeechRouter(
            transcribeTimeout: .milliseconds(30),
            synthesizeTimeout: .milliseconds(30),
            sendTranscribe: { _, _, _, _ in true },
            sendSynthesize: { _, _, _ in true }
        )
        let timedOut = await slow.transcribe(pcm16: audio, rate: 16_000, language: nil)
        try expect(timedOut == .failure(.timedOut), "timeout: \(timedOut)")
        let timedOutSynth = await slow.synthesize(text: "Slow", voice: nil)
        try expect(timedOutSynth == .failure(.timedOut), "synth timeout: \(timedOutSynth)")
        try expect(slow.pendingCount == 0, "timed-out requests are cleared")
    }

    /// Real C ABI round trips for the speech messages that never open a
    /// socket: `config.speech`, the protocol's own size and rate limits, and
    /// the missing-provider error all answer with safe codes through the
    /// actual core. Valid requests are left to the core's provider handlers.
    private static func checkSpeechCoreRoundTrip() async throws {
        let log = CoreSpeechLog()
        let core = CoreClient { event in log.events.append(event) }
        try expect(core.hello(tools: []), "hello rejected")
        let speech = SpeechConfigMessage(
            transcribe: SpeechProviderMessage(model: "whisper-1", apiKey: "sk-test-transcribe"),
            synthesize: SpeechProviderMessage(model: "tts-1", voice: "alloy", apiKey: "sk-test-synth")
        )
        try expect(
            core.config(brain: nil, settings: [:], speech: speech),
            "config with speech rejected"
        )

        func transcript(id: String, pcm16: Data, rate: Int) async throws -> CoreEvent {
            try expect(core.speechTranscribe(id: id, pcm16: pcm16, rate: rate), "speech.transcribe rejected")
            let events = try await waitForCoreSpeech(log) { events in
                events.contains { event in
                    if case .speechTranscript(let got, _, _, _) = event { return got == id }
                    return false
                }
            }
            return events.first { event in
                if case .speechTranscript(let got, _, _, _) = event { return got == id }
                return false
            } ?? .unknown(type: "missing")
        }

        func audio(id: String, text: String, voice: String?) async throws -> CoreEvent {
            try expect(core.speechSynthesize(id: id, text: text, voice: voice), "speech.synthesize rejected")
            let events = try await waitForCoreSpeech(log) { events in
                events.contains { event in
                    if case .speechAudio(let got, _, _, _, _) = event { return got == id }
                    return false
                }
            }
            return events.first { event in
                if case .speechAudio(let got, _, _, _, _) = event { return got == id }
                return false
            } ?? .unknown(type: "missing")
        }

        // Empty audio and a rate outside 8–48 kHz are bad requests.
        let empty = try await transcript(id: "stt-empty", pcm16: Data(), rate: 16_000)
        guard case .speechTranscript(_, let emptyOK, _, let emptyError) = empty else {
            throw CheckFailure("expected a transcript answer, got \(empty)")
        }
        try expect(!emptyOK && emptyError == ProviderFailure(code: .badRequest), "empty audio: \(empty)")
        let badRate = try await transcript(id: "stt-rate", pcm16: PCM16Audio.data(samples: [1, 2]), rate: 100)
        guard case .speechTranscript(_, let rateOK, _, let rateError) = badRate else {
            throw CheckFailure("expected a transcript answer, got \(badRate)")
        }
        try expect(!rateOK && rateError == ProviderFailure(code: .badRequest), "bad rate: \(badRate)")

        // Over 60 seconds of audio is too large; the key never appears.
        let longAudio = Data(repeating: 0, count: 8_000 * 2 * 61)
        let tooLong = try await transcript(id: "stt-long", pcm16: longAudio, rate: 8_000)
        guard case .speechTranscript(_, let longOK, _, let longError) = tooLong else {
            throw CheckFailure("expected a transcript answer, got \(tooLong)")
        }
        try expect(!longOK && longError == ProviderFailure(code: .tooLarge), "over 60 s: \(tooLong)")
        try expect(!String(describing: tooLong).contains("sk-test"), "speech result leaked a key")

        // Empty and over-long text are rejected before any provider call.
        let emptyText = try await audio(id: "tts-empty", text: "   ", voice: nil)
        guard case .speechAudio(_, let emptyTextOK, _, _, let emptyTextError) = emptyText else {
            throw CheckFailure("expected a speech.audio answer, got \(emptyText)")
        }
        try expect(!emptyTextOK && emptyTextError == ProviderFailure(code: .badRequest), "empty text: \(emptyText)")
        let longText = try await audio(id: "tts-long", text: String(repeating: "a", count: 4_097), voice: nil)
        guard case .speechAudio(_, let longTextOK, _, _, let longTextError) = longText else {
            throw CheckFailure("expected a speech.audio answer, got \(longText)")
        }
        try expect(!longTextOK && longTextError == ProviderFailure(code: .tooLarge), "over 4,096 chars: \(longText)")

        // Without a configured provider, both directions answer `no_provider`.
        let bareLog = CoreSpeechLog()
        let bare = CoreClient { event in bareLog.events.append(event) }
        try expect(bare.hello(tools: []), "bare hello rejected")
        try expect(bare.config(brain: nil, settings: [:]), "bare config rejected")
        try expect(bare.speechTranscribe(id: "none-stt", pcm16: Data([1, 2]), rate: 16_000), "bare transcribe rejected")
        let bareEvents = try await waitForCoreSpeech(bareLog) { events in
            events.contains { event in
                if case .speechTranscript(let got, _, _, _) = event { return got == "none-stt" }
                return false
            }
        }
        let noProvider = bareEvents.contains { event in
            if case .speechTranscript(_, let ok, _, let error) = event {
                return !ok && error == ProviderFailure(code: .noProvider)
            }
            return false
        }
        try expect(noProvider, "missing provider should answer no_provider: \(bareEvents)")
    }

    private static func waitForCoreSpeech(
        _ log: CoreSpeechLog,
        timeout: Duration = .seconds(5),
        _ predicate: @MainActor ([CoreEvent]) -> Bool
    ) async throws -> [CoreEvent] {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate(log.events) { return log.events }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure("timed out waiting for a core speech result: \(log.events)")
    }

    private static func checkSpeechFailureNotices() throws {
        var codes = Set<String>()
        for code in ProviderErrorCode.allCases {
            let status: Int? = code == .unauthorized || code == .providerError ? 500 : nil
            let failure = SpeechFailure(.provider(ProviderFailure(code: code, status: status)))
            try expect(!failure.notice.isEmpty, "\(code) has a notice")
            try expect(failure.code == code.rawValue, "\(code) code")
            try expect(!failure.notice.contains("sk-"), "\(code) notice looks like a key")
            try expect(!failure.notice.contains("http://") && !failure.notice.contains("https://"), "\(code) notice carries a URL")
            codes.insert(failure.code)
        }
        try expect(codes.count == ProviderErrorCode.allCases.count, "every provider code has one notice")
        try expect(
            SpeechFailure(.provider(ProviderFailure(code: .unauthorized, status: 401))).notice.contains("401"),
            "unauthorized names the HTTP status"
        )
        try expect(
            SpeechFailure(.provider(ProviderFailure(code: .missingKey))).notice.contains("Settings › Voice"),
            "missing key says where to add it"
        )
        try expect(
            SpeechFailure(.provider(ProviderFailure(code: .noProvider))).notice.contains("Settings › Voice"),
            "no provider says where to choose one"
        )
        try expect(SpeechFailure(.unavailable).code == "unavailable", "unavailable code")
        try expect(SpeechFailure(.timedOut).code == "timeout", "timeout code")
        try expect(!SpeechFailure(.timedOut).notice.isEmpty, "timeout notice")
        let status = VoiceStatus.cloudSpeechFailed(SpeechFailure(.timedOut))
        try expect(status == .cloudSpeechFailed(SpeechFailure(.timedOut)), "status equality")
    }

    private static func checkLiveMediaPolicy() throws {
        try expect(LiveMediaPolicy.isLive(.openaiRealtime), "openai_realtime is live")
        try expect(LiveMediaPolicy.isLive(.geminiLive), "gemini_live is live")
        for kind in [BrainKind.openaiCompatible, .anthropic, .gemini, .codex, .bedrock, .vertex, .azureOpenAI, nil] {
            try expect(!LiveMediaPolicy.isLive(kind), "\(String(describing: kind)) is not live")
        }
        try expect(LiveMediaPolicy.microphoneRate(for: .openaiRealtime) == 24_000, "OpenAI Realtime takes 24 kHz")
        try expect(LiveMediaPolicy.microphoneRate(for: .geminiLive) == 16_000, "Gemini Live takes 16 kHz")
        try expect(LiveMediaPolicy.microphoneRate(for: .openaiCompatible) == nil, "text engines have no live rate")
        try expect(LiveMediaPolicy.sendsScreenFrames(kind: .geminiLive, enabled: true), "Gemini Live takes frames when on")
        try expect(!LiveMediaPolicy.sendsScreenFrames(kind: .geminiLive, enabled: false), "frames stay off by default")
        try expect(!LiveMediaPolicy.sendsScreenFrames(kind: .openaiRealtime, enabled: true), "audio-only live engine ignores frames")
        try expect(LiveMediaPolicy.frameInterval == 1.0, "at most one frame a second")
        try expect(LiveMediaPolicy.frameMaxSide == 1_024, "longest side 1,024 px")
        try expect(LiveMediaPolicy.frameMaxBytes == 512 * 1_024, "at most 512 KiB")
        try expect(LiveMediaPolicy.cloudSampleRate == 16_000, "cloud STT at 16 kHz")
        try expect(LiveMediaPolicy.cloudMaxDuration == 60, "cloud turns stop at 60 s")

        // Pacing: the first frame goes at once, then never faster than 1 Hz.
        var feed = LiveScreenFeed()
        try expect(feed.shouldSend(at: 100), "first frame is due at once")
        feed.markSent(at: 100)
        try expect(!feed.shouldSend(at: 100.5), "half a second later is too soon")
        try expect(feed.shouldSend(at: 101.0), "one second later is due")
        feed.markSent(at: 101.0)
        try expect(!feed.shouldSend(at: 101.999), "just under a second is too soon")
        feed.reset()
        try expect(feed.shouldSend(at: 101.999), "reset makes the next frame due")

        // Frame limits copy docs/protocol.md › Screen frames for live engines.
        try expect(LiveFrame(jpeg: Data([1]), width: 1_024, height: 576).isWithinLimits, "1,024 px fits")
        try expect(!LiveFrame(jpeg: Data([1]), width: 1_025, height: 576).isWithinLimits, "1,025 px is too wide")
        try expect(!LiveFrame(jpeg: Data([1]), width: 0, height: 576).isWithinLimits, "empty width is invalid")
        try expect(!LiveFrame(jpeg: Data(), width: 100, height: 100).isWithinLimits, "empty JPEG is invalid")
        try expect(
            !LiveFrame(jpeg: Data(repeating: 0, count: 512 * 1_024 + 1), width: 100, height: 100).isWithinLimits,
            "over 512 KiB is invalid"
        )

        // Target size keeps the aspect ratio and never grows an image.
        let small = LiveFrameEncoder.targetSize(width: 400, height: 300, maxSide: 1_024)
        try expect(small.width == 400 && small.height == 300, "small images are not upscaled")
        let landscape = LiveFrameEncoder.targetSize(width: 3_024, height: 1_964, maxSide: 1_024)
        try expect(landscape.width == 1_024 && landscape.height == 665, "landscape target \(landscape)")
        let portrait = LiveFrameEncoder.targetSize(width: 1_000, height: 3_000, maxSide: 1_024)
        try expect(portrait.width == 341 && portrait.height == 1_024, "portrait target \(portrait)")
        let tiny = LiveFrameEncoder.targetSize(width: 1, height: 1, maxSide: 1_024)
        try expect(tiny.width == 1 && tiny.height == 1, "tiny images stay at least one pixel")
    }

    private static func checkLiveFrameEncoder() throws {
        // Flat and noisy synthetic images stand in for a screen: no capture.
        let flat = try makeImage(width: 1_600, height: 900, noisy: false)
        guard let flatFrame = LiveFrameEncoder.encode(image: flat) else {
            throw CheckFailure("flat image did not encode")
        }
        try expect(flatFrame.width == 1_024 && flatFrame.height == 576, "flat frame size \(flatFrame.width)x\(flatFrame.height)")
        try expect(flatFrame.isWithinLimits, "flat frame is within limits")
        try expect(flatFrame.jpeg.count < 512 * 1_024, "flat frame is under 512 KiB")
        try expect(flatFrame.jpeg.prefix(2) == Data([0xFF, 0xD8]), "encoded data is JPEG")
        if let source = CGImageSourceCreateWithData(flatFrame.jpeg as CFData, nil),
           let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            try expect(decoded.width == flatFrame.width && decoded.height == flatFrame.height, "JPEG dims match the frame")
        } else {
            throw CheckFailure("JPEG did not decode")
        }

        let noisy = try makeImage(width: 1_024, height: 1_024, noisy: true)
        guard let noisyFrame = LiveFrameEncoder.encode(image: noisy) else {
            throw CheckFailure("noisy image did not encode")
        }
        try expect(noisyFrame.isWithinLimits, "noisy frame \(noisyFrame.jpeg.count) bytes must fit 512 KiB")
        try expect(noisyFrame.width <= 1_024 && noisyFrame.height <= 1_024, "noisy frame size")

        let one = try makeImage(width: 1, height: 1, noisy: false)
        try expect(LiveFrameEncoder.encode(image: one)?.isWithinLimits == true, "1x1 image encodes")
    }

    private static func makeImage(width: Int, height: Int, noisy: Bool) throws -> CGImage {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw CheckFailure("no sRGB colour space")
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt32 = 0x1234_5678
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 1_664_525 &+ 1_013_904_223
            let grey = UInt8((index / 4) % 256)
            let red = noisy ? UInt8((state >> 24) & 0xFF) : grey
            let green = noisy ? UInt8((state >> 16) & 0xFF) : grey
            let blue = noisy ? UInt8((state >> 8) & 0xFF) : UInt8((index / 4 / width) % 256)
            pixels[index] = red
            pixels[index + 1] = green
            pixels[index + 2] = blue
            pixels[index + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else {
            throw CheckFailure("could not build a synthetic image")
        }
        return image
    }

    private static func waitForRouter(
        timeout: Duration = .seconds(2),
        _ predicate: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw CheckFailure("timed out waiting for a speech request")
    }

    // MARK: Voice page captures

    private static func addVoiceSurfaces(_ registry: CheckRegistry) {
        let cloudSize = CGSize(width: 560, height: 1_060)
        registry.addSurface("settings-voice-cloud", size: cloudSize) {
            let fixture = makeVoiceFixture()
            return AnyView(SnapshotSurface(size: cloudSize) {
                VoiceSettingsPage(
                    model: fixture.model,
                    catalog: FakeVoiceCatalog(options: [
                        VoiceOption(id: "voice.example.ava", name: "Ava", language: "English (United States)"),
                        VoiceOption(id: "voice.example.tom", name: "Tom", language: "English (United Kingdom)"),
                    ]),
                    provider: fixture.provider
                )
            })
        }
    }

    private static func makeVoiceFixture() -> (model: SettingsModel, provider: VoiceProviderModel) {
        let (defaults, suite) = makeDefaults()
        SettingsKeys.speechToText.write(.cloud, to: defaults)
        SettingsKeys.speechCloudBaseURL.write("https://api.openai.com/v1", to: defaults)
        SettingsKeys.speechCloudModel.write("whisper-1", to: defaults)
        SettingsKeys.voiceSource.write(.provider, to: defaults)
        SettingsKeys.providerVoiceModel.write("tts-1", to: defaults)
        SettingsKeys.providerVoice.write("alloy", to: defaults)
        SettingsKeys.liveScreenFrames.write(true, to: defaults)
        SettingsKeys.voiceIdentifier.write("voice.example.ava", to: defaults)
        let secrets = MemorySecretStore()
        try? secrets.save("sk-fixture", for: SpeechSecrets.transcribe)
        let model = SettingsModel(defaults: defaults)
        let provider = VoiceProviderModel(defaults: defaults, secrets: secrets)
        defaults.removePersistentDomain(forName: suite)
        return (model, provider)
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
            !detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
            "one loud frame is not enough"
        )
        try expect(
            detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
            "two loud frames trigger barge-in"
        )
        try expect(
            !detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
            "detector resets after firing"
        )
        try expect(
            detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
            "second pair triggers again"
        )

        // A quiet frame resets the run.
        try expect(
            !detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
            "first loud frame"
        )
        try expect(
            !detector.process(level: 0.0, isSpeaking: true, interruptingEnabled: true),
            "quiet frame resets the run"
        )
        try expect(
            !detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
            "loud frame after quiet starts over"
        )
        try expect(
            detector.process(level: 0.08, isSpeaking: true, interruptingEnabled: true),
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

private final class PCM16TapLog: @unchecked Sendable {
    struct Chunk {
        let data: Data
        let offMain: Bool
    }

    struct LevelEntry {
        let count: Int
        let peak: Float
        let frameDuration: TimeInterval
        let offMain: Bool
    }

    private let lock = NSLock()
    private var recordedChunks: [Chunk] = []
    private var recordedLevels: [LevelEntry] = []

    func recordChunk(_ data: Data, offMain: Bool) {
        lock.lock()
        recordedChunks.append(Chunk(data: data, offMain: offMain))
        lock.unlock()
    }

    func recordLevels(count: Int, peak: Float, frameDuration: TimeInterval, offMain: Bool) {
        lock.lock()
        recordedLevels.append(
            LevelEntry(count: count, peak: peak, frameDuration: frameDuration, offMain: offMain)
        )
        lock.unlock()
    }

    func chunks() -> [Chunk] {
        lock.lock()
        defer { lock.unlock() }
        return recordedChunks
    }

    func levels() -> [LevelEntry] {
        lock.lock()
        defer { lock.unlock() }
        return recordedLevels
    }
}

@MainActor
private final class CoreSpeechLog {
    var events: [CoreEvent] = []
}

@MainActor
private final class SpeechRouterLog {
    struct Transcribe {
        let id: String
        let pcm16: Data
        let rate: Int
        let language: String?
    }

    struct Synthesize {
        let id: String
        let text: String
        let voice: String?
    }

    private(set) var transcribes: [Transcribe] = []
    private(set) var synthesizes: [Synthesize] = []

    func recordTranscribe(id: String, pcm16: Data, rate: Int, language: String?) {
        transcribes.append(Transcribe(id: id, pcm16: pcm16, rate: rate, language: language))
    }

    func recordSynthesize(id: String, text: String, voice: String?) {
        synthesizes.append(Synthesize(id: id, text: text, voice: voice))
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
