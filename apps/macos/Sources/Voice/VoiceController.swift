import AVFoundation
import CoreMedia
import Foundation
import Shared
import Speech

/// Live mic, streaming speech-to-text and spoken answers.
///
/// The mic runs through `AVAudioEngine` with voice processing on.
/// `SpeechAnalyzer`/`SpeechTranscriber` streams volatile and final results; a
/// pause closes the user's turn. Answers are rendered sentence by sentence
/// with `AVSpeechSynthesizer.write` and played through an `AVAudioPlayerNode`
/// on the same voice-processing engine, so echo cancellation has Flash's own
/// voice as its reference and the barge-in detector doesn't hear it (#32).
/// While the mic is off (muted), answers play on a separate output-only engine
/// that never opens the mic.
///
/// Both voices are metered from their real samples and published about 30
/// times a second through `onLevels`.
@MainActor
public final class VoiceController: NSObject, InterruptibleVoiceIO, SpeechRoutingHost, LiveAudioVoiceIO {
    public var onPartial: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?
    public var onInterrupt: (() -> Void)?
    public var onLevels: ((VoiceLevels) -> Void)?
    public var onStatus: ((VoiceStatus) -> Void)?
    public var onSpeakingChanged: ((Bool) -> Void)?
    public var isSpeaking: Bool { speechActive }
    /// Cloud speech requests (`speech.transcribe`, `speech.synthesize`). nil
    /// falls back to on-device speech and system voices.
    public weak var speechRouter: (any SpeechRouting)?
    /// Microphone PCM16 chunks while a live engine is running.
    public var onAudioChunk: ((Data, Int) -> Void)?

    /// The one format every speech buffer is converted to before playback.
    public static let playbackFormat = AVAudioFormat(
        standardFormatWithSampleRate: 48_000,
        channels: 1
    )

    // Speech out
    private let synthesizer = AVSpeechSynthesizer()
    private var chunker = SpeechChunker()
    private var sentences: [String] = []
    private var rendering = false
    private var queuedBuffers = 0
    /// Bumped by `interrupt()`: renders and completions from before it are dropped.
    private var speechGeneration = 0
    /// Bumped when a player stops without an interrupt (the mic engine shut
    /// down mid-answer): its pending completions are dropped.
    private var playbackEpoch = 0
    private var speechPath: SpeechPath?
    private var speechStartedAt: ContinuousClock.Instant?
    private var reportedSpeaking = false
    private let renderer: SpeechRenderer?

    // Provider voice: sentences waiting for `speech.synthesize`, one in flight
    // at a time so the returned audio schedules in the order it was written.
    private struct TTSItem {
        let id: String
        let text: String
        let generation: Int
    }
    private var ttsQueue: [TTSItem] = []
    private var ttsInFlight: TTSItem?
    private var ttsCounter = 0

    // The voice-processing engine: mic tap plus Flash's speech.
    private let engine = AVAudioEngine()
    private let speechPlayer = AVAudioPlayerNode()
    private var speechPlayerConnected = false
    // Output only, for answers while the mic is off. Never touches inputNode.
    private var outputEngine: AVAudioEngine?
    private var outputPlayer: AVAudioPlayerNode?

    // Listening
    private var isListening = false
    private var micLive = false
    private var listenGeneration = 0
    private var setupTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var tapInstalled = false

    /// What the open mic is for: on-device Apple speech, cloud transcription,
    /// or streaming PCM16 to a live engine.
    private enum ListeningMode: Equatable {
        case onDevice
        case cloud
        case live(rate: Int)
    }
    private var mode: ListeningMode = .onDevice
    private var cloudRecorder = CloudTurnRecorder()
    private var cloudTranscribing = false

    private var transcript = TranscriptAccumulator()
    private var activity = SpeechActivityDetector()
    private var bargeIn = BargeInDetector()
    private var lastAudioTime: TimeInterval = 0
    /// The loudest 20 ms window of the current turn, logged in dBFS when the
    /// turn ends so the pause and barge-in thresholds can be tuned from a run.
    private var turnPeak: Float = 0

    // Levels
    private var userTimeline = VoiceLevelTimeline()
    private var flashTimeline = VoiceLevelTimeline()
    private var levelTask: Task<Void, Never>?

    public enum SpeechPath: Equatable, Sendable {
        case voiceProcessing
        case outputOnly
    }

    public override init() {
        renderer = Self.playbackFormat.map(SpeechRenderer.init(outputFormat:))
        super.init()
        // Attaching opens no audio device; the player is connected once voice
        // processing is on (startEngine).
        engine.attach(speechPlayer)
    }

    /// True when Flash's speech plays on the engine whose input the mic tap
    /// reads, which is what lets echo cancellation remove it (#32).
    public var speechSharesMicEngine: Bool {
        speechPlayer.engine === engine
    }

    /// Read-only nodes for the Voice checks: the player that plays Flash's
    /// speech and the engine that owns the mic tap must be the same engine.
    public var speechPlayerNode: AVAudioPlayerNode { speechPlayer }
    public var micEngine: AVAudioEngine { engine }

    /// Where the next speech buffer plays: on the mic's voice-processing engine
    /// while the mic is open and the engine is running (so echo cancellation
    /// has Flash's own voice as its reference, #32), otherwise on the
    /// output-only engine that never opens the mic.
    public static func playbackPath(
        current: SpeechPath?,
        micLive: Bool,
        engineRunning: Bool,
        playerConnected: Bool
    ) -> SpeechPath {
        if let current {
            return current == .voiceProcessing && playerConnected && engineRunning
                ? .voiceProcessing
                : .outputOnly
        }
        return micLive && engineRunning && playerConnected ? .voiceProcessing : .outputOnly
    }

    private var speechActive: Bool {
        rendering || !sentences.isEmpty || queuedBuffers > 0 || !ttsQueue.isEmpty || ttsInFlight != nil
    }

    /// True when answers use the provider voice and the core bridge exists.
    private var usesProviderVoice: Bool {
        SettingsKeys.voiceSource.read() == .provider && speechRouter != nil
    }

    // MARK: VoiceIO

    public func start() {
        guard !isListening else { return }
        mode = SettingsKeys.speechToText.read() == .cloud ? .cloud : .onDevice
        isListening = true
        listenGeneration += 1
        let generation = listenGeneration
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            await self?.beginListening(generation: generation)
        }
    }

    /// Opens the mic for a live engine. Local transcription stays off; the tap
    /// sends mono PCM16 chunks at `rate` to `onAudioChunk`.
    public func startLive(rate: Int) {
        guard !isListening else { return }
        mode = .live(rate: rate)
        isListening = true
        listenGeneration += 1
        let generation = listenGeneration
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            await self?.beginLiveListening(generation: generation)
        }
    }

    public func stop() {
        guard isListening || setupTask != nil || analyzer != nil else { return }
        isListening = false
        listenGeneration += 1
        teardown()
        FlashLog.voice.info("listening stopped")
    }

    public func speak(_ text: String) {
        guard !text.isEmpty else { return }
        for sentence in chunker.append(text) {
            enqueueUtterance(sentence)
        }
    }

    public func finishSpeaking() {
        if let remainder = chunker.flush() {
            enqueueUtterance(remainder)
        }
    }

    public func interrupt() {
        let wasActive = speechActive
        chunker.reset()
        sentences.removeAll()
        ttsQueue.removeAll()
        ttsInFlight = nil
        speechGeneration += 1
        if rendering {
            synthesizer.stopSpeaking(at: .immediate)
        }
        rendering = false
        // stop() drops every scheduled buffer at once, well inside the
        // 150 ms interruption budget.
        if speechPlayerConnected {
            speechPlayer.stop()
        }
        outputPlayer?.stop()
        queuedBuffers = 0
        renderer?.reset()
        if wasActive {
            FlashLog.speech.info("speech interrupted")
        }
        speechDidChange()
    }

    // MARK: Speech out

    private func enqueueUtterance(_ sentence: String) {
        if usesProviderVoice {
            enqueueProvider(sentence)
        } else {
            enqueue(sentence)
        }
    }

    private func enqueue(_ sentence: String) {
        if !speechActive {
            speechStartedAt = .now
        }
        sentences.append(sentence)
        renderNext()
        startLevelsIfNeeded()
    }

    /// One sentence for the provider voice. The core answers with
    /// `speech.audio`, which plays through the same player as system speech.
    private func enqueueProvider(_ sentence: String) {
        if !speechActive {
            speechStartedAt = .now
        }
        ttsCounter += 1
        ttsQueue.append(
            TTSItem(
                id: "tts-\(ttsCounter)-\(speechGeneration)",
                text: sentence,
                generation: speechGeneration
            )
        )
        pumpProviderSpeech()
        startLevelsIfNeeded()
    }

    private func pumpProviderSpeech() {
        guard ttsInFlight == nil, let router = speechRouter else { return }
        guard !ttsQueue.isEmpty else {
            speechDidChange()
            return
        }
        let item = ttsQueue.removeFirst()
        guard item.generation == speechGeneration else {
            pumpProviderSpeech()
            return
        }
        ttsInFlight = item
        let configured = SettingsKeys.providerVoice.read().trimmingCharacters(in: .whitespacesAndNewlines)
        let voice = configured.isEmpty ? nil : configured
        Task { [weak self] in
            let result = await router.synthesize(text: item.text, voice: voice)
            guard let self else { return }
            self.providerAudioArrived(item, result)
        }
    }

    private func providerAudioArrived(_ item: TTSItem, _ result: Result<SpeechAudio, SpeechRouteError>) {
        guard item.generation == speechGeneration else { return }
        if ttsInFlight?.id == item.id {
            ttsInFlight = nil
        }
        switch result {
        case .success(let audio):
            if let buffer = decodedPCM16(audio.pcm16, rate: audio.rate) {
                schedule(buffer, generation: item.generation)
            } else {
                FlashLog.speech.error("speech failed code=bad_audio")
                onStatus?(.cloudSpeechFailed(SpeechFailure(.provider(ProviderFailure(code: .badResponse)))))
            }
        case .failure(let error):
            let failure = SpeechFailure(error)
            FlashLog.speech.error("speech failed code=\(failure.code, privacy: .public)")
            onStatus?(.cloudSpeechFailed(failure))
        }
        if ttsQueue.isEmpty, ttsInFlight == nil {
            speechDidChange()
        } else {
            pumpProviderSpeech()
        }
    }

    /// Plays one `audio` event from a live engine through the voice engine:
    /// the voice-processing engine while the mic is open (so echo cancellation
    /// cancels it and the barge-in detector hears only the user), otherwise the
    /// output-only engine.
    public func playAudio(_ pcm16: Data, rate: Int) {
        guard let buffer = decodedPCM16(pcm16, rate: rate) else {
            FlashLog.speech.error("live audio failed code=bad_audio")
            return
        }
        if !speechActive {
            speechStartedAt = .now
        }
        schedule(buffer, generation: speechGeneration)
        startLevelsIfNeeded()
    }

    /// Converts protocol PCM16 at `rate` into the one playback format, using
    /// the same locked converter system speech uses.
    private func decodedPCM16(_ pcm16: Data, rate: Int) -> AVAudioPCMBuffer? {
        guard let renderer, let source = PCM16Audio.buffer(pcm16: pcm16, rate: rate) else {
            return nil
        }
        return renderer.convert(source)
    }

    private func renderNext() {
        guard !rendering, !sentences.isEmpty else { return }
        guard let renderer else {
            FlashLog.speech.error("speech failed code=no_playback_format")
            sentences.removeAll()
            return
        }
        let sentence = sentences.removeFirst()
        let utterance = AVSpeechUtterance(string: sentence)
        if let voice = systemVoice() {
            utterance.voice = voice
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        rendering = true
        let generation = speechGeneration
        let callback = SpeechRenderer.callback(renderer: renderer) { [weak self] buffer in
            // The main queue is FIFO, so buffers keep their order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.rendered(buffer, generation: generation)
                }
            }
        }
        synthesizer.write(utterance, toBufferCallback: callback)
    }

    private func rendered(_ buffer: SpeechBuffer?, generation: Int) {
        guard generation == speechGeneration else { return }
        guard let buffer else {
            rendering = false
            renderNext()
            speechDidChange()
            return
        }
        schedule(buffer.buffer, generation: generation)
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, generation: Int) {
        guard let player = playbackPlayer() else {
            FlashLog.speech.error("speech failed code=no_output")
            return
        }
        queuedBuffers += 1
        let epoch = playbackEpoch
        let done = SpeechRenderer.completion { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.bufferPlayed(generation: generation, epoch: epoch)
                }
            }
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack, completionHandler: done)
        if !player.isPlaying {
            player.play()
        }
    }

    private func bufferPlayed(generation: Int, epoch: Int) {
        guard generation == speechGeneration, epoch == playbackEpoch else { return }
        queuedBuffers = max(0, queuedBuffers - 1)
        speechDidChange()
    }

    /// The player for the next buffer. An answer stays on the path it started
    /// on so its sentences never overlap; it moves to the output-only engine
    /// only if the mic engine has stopped.
    private func playbackPlayer() -> AVAudioPlayerNode? {
        let path = Self.playbackPath(
            current: speechPath,
            micLive: micLive,
            engineRunning: engine.isRunning,
            playerConnected: speechPlayerConnected
        )
        speechPath = path
        if path == .voiceProcessing {
            return speechPlayer
        }
        return outputOnlyPlayer()
    }

    private func outputOnlyPlayer() -> AVAudioPlayerNode? {
        if let outputEngine, let outputPlayer {
            if !outputEngine.isRunning {
                do {
                    try outputEngine.start()
                } catch {
                    FlashLog.speech.error("output engine failed code=start")
                    return nil
                }
            }
            return outputPlayer
        }
        guard let format = Self.playbackFormat else { return nil }
        let outputEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        outputEngine.attach(player)
        outputEngine.connect(player, to: outputEngine.mainMixerNode, format: format)
        player.installTap(onBus: 0, bufferSize: 4_800, format: nil, block: flashLevelTap())
        outputEngine.prepare()
        do {
            try outputEngine.start()
        } catch {
            FlashLog.speech.error("output engine failed code=start")
            return nil
        }
        self.outputEngine = outputEngine
        self.outputPlayer = player
        return player
    }

    /// Called whenever speech may have started or finished.
    private func speechDidChange() {
        let active = speechActive
        if active != reportedSpeaking {
            reportedSpeaking = active
            onSpeakingChanged?(active)
        }
        guard !active else { return }
        if let start = speechStartedAt {
            FlashLog.speech.info("speech finished ms=\(FlashLog.milliseconds(since: start), privacy: .public)")
        }
        speechStartedAt = nil
        speechPath = nil
        flashTimeline.reset()
        if let outputEngine, outputEngine.isRunning {
            outputEngine.stop()
        }
    }

    private func flashLevelTap() -> AVAudioNodeTapBlock {
        PlaybackLevelTap.block { [weak self] levels in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handlePlaybackLevels(levels)
                }
            }
        }
    }

    private func handlePlaybackLevels(_ levels: [Float]) {
        guard speechActive else { return }
        flashTimeline.push(levels.map(VoiceLevelMeter.level(rms:)))
    }

    private func systemVoice() -> AVSpeechSynthesisVoice? {
        let identifier = SettingsKeys.voiceIdentifier.read()
        if !identifier.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: identifier) {
            return voice
        }
        if let language = Locale.preferredLanguages.first,
           let voice = AVSpeechSynthesisVoice(language: language) {
            return voice
        }
        return nil
    }

    // MARK: Levels

    private func startLevelsIfNeeded() {
        guard levelTask == nil else { return }
        levelTask = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                let now = ContinuousClock.now
                let elapsed = now - last
                last = now
                let seconds = Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18
                guard let self, self.publishLevels(elapsed: seconds) else { return }
            }
        }
    }

    /// Publishes one tick. Returns false, after publishing `.silent`, once
    /// neither voice has audio, which ends the loop.
    private func publishLevels(elapsed: TimeInterval) -> Bool {
        let user: Double? = micLive ? userTimeline.tick(elapsed: elapsed) : nil
        let flash: Double? = speechActive ? flashTimeline.tick(elapsed: elapsed) : nil
        let levels = VoiceLevels(user: user, flash: flash)
        onLevels?(levels)
        if levels == .silent {
            levelTask = nil
            return false
        }
        return true
    }

    // MARK: Listening

    private func fail(_ failure: VoiceFailure, generation: Int) {
        FlashLog.voice.error("listening failed code=\(failure.rawValue, privacy: .public)")
        let current = generation == listenGeneration
        finishListening(generation: generation)
        if current {
            onStatus?(.failed(failure))
        }
    }

    private func beginListening(generation: Int) async {
        let started = ContinuousClock.now
        guard isListening, generation == listenGeneration else { return }
        if mode == .cloud {
            // Cloud speech-to-text only needs the mic; Apple's speech
            // recognition never starts, so its permission isn't asked for.
            guard await requestMicrophoneAccess() else {
                fail(.microphoneDenied, generation: generation)
                return
            }
            guard isListening, generation == listenGeneration else { return }
            do {
                try startEngine(analyzerFormat: nil)
            } catch {
                fail(.audioEngineFailed, generation: generation)
                return
            }
            micLive = true
            startLevelsIfNeeded()
            FlashLog.voice.info(
                "listening ms=\(FlashLog.milliseconds(since: started), privacy: .public) cloud=true"
            )
            onStatus?(.listening)
            return
        }
        if let failure = await requestPermissions() {
            fail(failure, generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else { return }
        guard SpeechTranscriber.isAvailable else {
            fail(.transcriberUnavailable, generation: generation)
            return
        }
        let locale = await TranscriberLocale.pick(from: TranscriberLocale.candidates()) { candidate in
            await SpeechTranscriber.supportedLocale(equivalentTo: candidate)
        }
        guard let locale else {
            fail(.localeUnsupported, generation: generation)
            return
        }
        FlashLog.voice.info("transcriber locale=\(locale.identifier, privacy: .public)")
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        do {
            // Reserve first so the system keeps the assets once installed.
            _ = try? await AssetInventory.reserve(locale: locale)
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]
            ) {
                guard isListening, generation == listenGeneration else { return }
                onStatus?(.preparingSpeech)
                let installStart = ContinuousClock.now
                FlashLog.voice.info("speech assets installing")
                try await request.downloadAndInstall()
                FlashLog.voice.info(
                    "speech assets installed ms=\(FlashLog.milliseconds(since: installStart), privacy: .public)"
                )
            }
        } catch {
            fail(.assetInstallFailed, generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else { return }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        ), analyzerFormat.sampleRate > 0, analyzerFormat.channelCount > 0 else {
            fail(.audioFormatUnavailable, generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else { return }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.continuation = continuation
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled else { break }
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    let start = result.range.start.seconds
                    let end = result.range.end.seconds
                    self?.handleResult(
                        text: text,
                        isFinal: isFinal,
                        rangeStart: start,
                        rangeEnd: end
                    )
                }
            } catch {
                // Cancellation and recognition errors end this listening pass.
                FlashLog.voice.error("transcriber results ended code=error")
            }
        }
        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            try await analyzer.start(inputSequence: stream)
        } catch {
            discard(analyzer)
            fail(.analyzerFailed, generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else {
            discard(analyzer)
            return
        }
        self.analyzer = analyzer

        do {
            try startEngine(analyzerFormat: analyzerFormat)
        } catch {
            self.analyzer = nil
            discard(analyzer)
            fail(.audioEngineFailed, generation: generation)
            return
        }
        micLive = true
        startLevelsIfNeeded()
        FlashLog.voice.info(
            "listening ms=\(FlashLog.milliseconds(since: started), privacy: .public)"
        )
        onStatus?(.listening)
    }

    private func beginLiveListening(generation: Int) async {
        let started = ContinuousClock.now
        guard isListening, generation == listenGeneration, case .live = mode else { return }
        guard await requestMicrophoneAccess() else {
            fail(.microphoneDenied, generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else { return }
        do {
            try startEngine(analyzerFormat: nil)
        } catch {
            fail(.audioEngineFailed, generation: generation)
            return
        }
        micLive = true
        startLevelsIfNeeded()
        FlashLog.voice.info(
            "live listening ms=\(FlashLog.milliseconds(since: started), privacy: .public)"
        )
        onStatus?(.listening)
    }

    private func discard(_ analyzer: SpeechAnalyzer) {
        resultsTask?.cancel()
        resultsTask = nil
        continuation?.finish()
        continuation = nil
        Task { await analyzer.cancelAndFinishNow() }
    }

    /// Opens the voice-processing engine and installs the tap for the current
    /// mode: Apple's analyzer when `analyzerFormat` is given, otherwise PCM16
    /// for cloud transcription or a live engine.
    private func startEngine(analyzerFormat: AVAudioFormat?) throws {
        let inputNode = engine.inputNode
        if !inputNode.isVoiceProcessingEnabled {
            try inputNode.setVoiceProcessingEnabled(true)
        }
        // Keep levels predictable for the barge-in and pause detectors.
        inputNode.isVoiceProcessingAGCEnabled = false
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceError.noInputFormat
        }
        // Flash's speech joins this engine after voice processing is on, so
        // the processed output it cancels against includes Flash's voice.
        if !speechPlayerConnected, let playbackFormat = Self.playbackFormat {
            engine.connect(speechPlayer, to: engine.mainMixerNode, format: playbackFormat)
            speechPlayer.installTap(onBus: 0, bufferSize: 4_800, format: nil, block: flashLevelTap())
            speechPlayerConnected = true
        }
        let onLevels: @Sendable ([Float], TimeInterval, TimeInterval) -> Void = { [weak self] levels, frameDuration, audioTime in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleLevels(
                        levels,
                        frameDuration: frameDuration,
                        audioTime: audioTime
                    )
                }
            }
        }
        let tapBlock: AVAudioNodeTapBlock
        let bufferSize: AVAudioFrameCount
        guard let monoFormat = AudioMono.format(for: inputFormat) else {
            throw VoiceError.noConverter
        }
        if let analyzerFormat {
            guard let converter = AVAudioConverter(from: monoFormat, to: analyzerFormat) else {
                throw VoiceError.noConverter
            }
            guard let continuation = self.continuation else {
                throw VoiceError.noStream
            }
            tapBlock = AudioTap.block(
                converter: converter,
                outputFormat: analyzerFormat,
                inputSampleRate: inputFormat.sampleRate,
                continuation: continuation,
                onLevels: onLevels
            )
            bufferSize = AVAudioFrameCount(max(1, Int(inputFormat.sampleRate * 0.1)))
        } else {
            let targetRate: Int
            let chunkSeconds: Double
            switch mode {
            case .cloud:
                targetRate = LiveMediaPolicy.cloudSampleRate
                chunkSeconds = 0.1
            case .live(let rate):
                targetRate = rate
                chunkSeconds = 0.04
            case .onDevice:
                throw VoiceError.noStream
            }
            guard let pcmFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(targetRate),
                channels: 1,
                interleaved: true
            ), let converter = AVAudioConverter(from: monoFormat, to: pcmFormat) else {
                throw VoiceError.noConverter
            }
            let isCloud = mode == .cloud
            tapBlock = AudioPCMTap.block(
                converter: converter,
                outputFormat: pcmFormat,
                inputSampleRate: inputFormat.sampleRate,
                onChunk: { [weak self] data in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            if isCloud {
                                self?.handleCloudAudio(data)
                            } else {
                                self?.handleLiveAudio(data, rate: targetRate)
                            }
                        }
                    }
                },
                onLevels: onLevels
            )
            bufferSize = AVAudioFrameCount(max(1, Int(inputFormat.sampleRate * chunkSeconds)))
        }
        inputNode.installTap(
            onBus: 0,
            bufferSize: bufferSize,
            format: inputFormat,
            block: tapBlock
        )
        tapInstalled = true
        _ = engine.mainMixerNode
        engine.prepare()
        try engine.start()
        FlashLog.voice.info(
            "engine started rate=\(Int(inputFormat.sampleRate), privacy: .public) channels=\(inputFormat.channelCount, privacy: .public)"
        )
    }

    // MARK: Cloud and live audio

    private func handleCloudAudio(_ data: Data) {
        guard isListening, mode == .cloud, micLive, !cloudTranscribing else { return }
        if cloudRecorder.append(data) {
            finishCloudTurn()
        }
    }

    private func finishCloudTurn() {
        guard !cloudTranscribing, !cloudRecorder.isEmpty else { return }
        guard let router = speechRouter else {
            cloudRecorder.reset()
            onStatus?(.cloudSpeechFailed(SpeechFailure(.unavailable)))
            return
        }
        cloudTranscribing = true
        let audio = cloudRecorder.take()
        activity.reset()
        transcript.reset()
        let generation = listenGeneration
        let started = ContinuousClock.now
        Task { [weak self] in
            let result = await router.transcribe(
                pcm16: audio,
                rate: LiveMediaPolicy.cloudSampleRate,
                language: nil
            )
            guard let self, self.isListening, self.listenGeneration == generation, self.mode == .cloud else {
                return
            }
            self.cloudTranscribing = false
            switch result {
            case .success(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                FlashLog.voice.info(
                    "cloud transcribe ok ms=\(FlashLog.milliseconds(since: started), privacy: .public) bytes=\(audio.count, privacy: .public)"
                )
                if !trimmed.isEmpty {
                    self.onFinal?(trimmed)
                }
            case .failure(let error):
                let failure = SpeechFailure(error)
                FlashLog.voice.error("cloud transcribe failed code=\(failure.code, privacy: .public)")
                self.onStatus?(.cloudSpeechFailed(failure))
            }
        }
    }

    private func handleLiveAudio(_ data: Data, rate: Int) {
        guard isListening, mode == .live(rate: rate), micLive else { return }
        onAudioChunk?(data, rate)
    }

    private func finishListening(generation: Int) {
        guard generation == listenGeneration else { return }
        isListening = false
        listenGeneration += 1
        teardown()
    }

    private func teardown() {
        setupTask?.cancel()
        setupTask = nil
        resultsTask?.cancel()
        resultsTask = nil
        micLive = false
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if speechPath == .voiceProcessing, speechActive {
            // The mic engine is going away mid-answer. Its queued audio goes
            // with it; the rest of the answer plays on the output-only engine.
            speechPlayer.stop()
            playbackEpoch += 1
            queuedBuffers = 0
            speechPath = .outputOnly
        }
        engine.stop()
        continuation?.finish()
        continuation = nil
        if let analyzer {
            self.analyzer = nil
            Task { await analyzer.cancelAndFinishNow() }
        }
        transcript.reset()
        activity.reset()
        bargeIn.reset()
        cloudRecorder.reset()
        cloudTranscribing = false
        ttsQueue.removeAll()
        ttsInFlight = nil
        mode = .onDevice
        userTimeline.reset()
        turnPeak = 0
        lastAudioTime = 0
        speechDidChange()
    }

    private func requestPermissions() async -> VoiceFailure? {
        guard await requestMicrophoneAccess() else { return .microphoneDenied }
        guard await requestSpeechAccess() else { return .speechRecognitionDenied }
        return nil
    }

    private func requestMicrophoneAccess() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        FlashLog.permissions.info("microphone status=\(status.rawValue, privacy: .public)")
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            // The handler runs on a system queue; see CallbackBridge.
            let granted = await CallbackBridge.value { done in
                AVCaptureDevice.requestAccess(for: .audio, completionHandler: done)
            }
            FlashLog.permissions.info("microphone requested granted=\(granted, privacy: .public)")
            return granted
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func requestSpeechAccess() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        FlashLog.permissions.info("speech recognition status=\(status.rawValue, privacy: .public)")
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let result = await CallbackBridge.value { done in
                SFSpeechRecognizer.requestAuthorization(done)
            }
            FlashLog.permissions.info(
                "speech recognition requested status=\(result.rawValue, privacy: .public)"
            )
            return result == .authorized
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: Transcripts and barge-in

    private func handleResult(
        text: String,
        isFinal: Bool,
        rangeStart: TimeInterval,
        rangeEnd: TimeInterval
    ) {
        guard isListening else { return }
        let start = rangeStart.isFinite ? rangeStart : 0
        let end = rangeEnd.isFinite ? rangeEnd : start
        let accepted = transcript.accepts(rangeStart: start, rangeEnd: end)
        if let partial = transcript.apply(
            text: text,
            isFinal: isFinal,
            rangeStart: start,
            rangeEnd: end
        ) {
            onPartial?(partial)
        }
        // A final result that arrives after the pause already ended the turn
        // still becomes the user's turn instead of being stranded as a partial.
        if accepted, isFinal, !activity.hasSpeech, !transcript.combined.isEmpty {
            finishUserTurn(at: lastAudioTime, reason: "final")
        }
    }

    private func handleLevels(
        _ levels: [Float],
        frameDuration: TimeInterval,
        audioTime: TimeInterval
    ) {
        guard isListening else { return }
        userTimeline.push(levels.map(VoiceLevelMeter.level(rms:)))
        turnPeak = max(turnPeak, levels.max() ?? 0)
        lastAudioTime = max(lastAudioTime, audioTime)
        let interrupting = SettingsKeys.interrupting.read()
        let startTime = audioTime - Double(levels.count) * frameDuration
        for (index, level) in levels.enumerated() {
            let time = startTime + Double(index + 1) * frameDuration
            if bargeIn.process(
                level: level,
                isSpeaking: speechActive,
                interruptingEnabled: interrupting
            ) {
                handleBargeIn()
            }
            // A live engine's provider VAD owns turn detection; local barge-in
            // above already stopped the speaker and told the core to cancel.
            if case .live = mode { continue }
            // Cloud transcription pauses outside its own silence detector and
            // while a request is in flight.
            if mode == .cloud, cloudTranscribing { continue }
            if let event = activity.process(level: level, frameDuration: frameDuration) {
                switch event {
                case .speechStarted:
                    FlashLog.voice.debug("speech started")
                case .turnEnded:
                    finishUserTurn(at: time, reason: "pause")
                }
            }
        }
    }

    private func finishUserTurn(at time: TimeInterval, reason: StaticString) {
        switch mode {
        case .live:
            return
        case .cloud:
            finishCloudTurn()
            return
        case .onDevice:
            break
        }
        if let text = transcript.finishTurn(at: time) {
            let peak = Int(VoiceLevelMeter.dbfs(rms: Double(turnPeak)).rounded())
            FlashLog.voice.info(
                "turn ended by=\(String(describing: reason), privacy: .public) peak_dbfs=\(peak, privacy: .public)"
            )
            turnPeak = 0
            onFinal?(text)
        }
        if let analyzer {
            Task { try? await analyzer.finalize(through: nil) }
        }
    }

    private func handleBargeIn() {
        guard speechActive, SettingsKeys.interrupting.read() else { return }
        FlashLog.speech.info("barge-in")
        interrupt()
        onInterrupt?()
    }
}

private enum VoiceError: Error {
    case noInputFormat
    case noConverter
    case noStream
}

/// Builds the mic tap. `AVAudioNodeTapBlock` is not `@Sendable`, so a closure
/// written inside the main-actor `VoiceController` would inherit main-actor
/// isolation and trap on the audio thread's first buffer under Swift 6. This
/// builds it in a nonisolated context instead.
public enum AudioTap {
    public static func block(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        inputSampleRate: Double,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        onLevels: @escaping @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    ) -> AVAudioNodeTapBlock {
        let state = AudioTapState(
            converter: converter,
            outputFormat: outputFormat,
            inputSampleRate: inputSampleRate,
            continuation: continuation,
            onLevels: onLevels
        )
        return { @Sendable buffer, _ in
            state.process(buffer)
        }
    }
}

/// Runs on the audio thread. It computes short RMS windows for barge-in,
/// speech activity and the level meter, converts the mic buffer to the
/// analyzer format, and feeds the analyzer's input stream.
private final class AudioTapState: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let inputSampleRate: Double
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let onLevels: @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    private var framesFed: Int64 = 0
    private var outputFramesFed: Int64 = 0

    init(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        inputSampleRate: Double,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        onLevels: @escaping @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    ) {
        self.converter = converter
        self.outputFormat = outputFormat
        self.inputSampleRate = inputSampleRate
        self.continuation = continuation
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
        else {
            return
        }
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
        guard conversionError == nil, status != .error, output.frameLength > 0 else { return }
        // Resampling produces a slightly different frame count per buffer. The
        // analyzer rejects any gap between the timestamps of consecutive
        // inputs, so stamp each buffer from the output frames actually sent
        // rather than the input clock.
        let start = CMTime(
            value: outputFramesFed,
            timescale: CMTimeScale(outputFormat.sampleRate)
        )
        outputFramesFed += Int64(output.frameLength)
        continuation.yield(AnalyzerInput(buffer: output, bufferStartTime: start))
    }
}
