import AVFoundation
import CoreMedia
import Foundation
import Shared
import Speech

/// Live mic, streaming speech-to-text and spoken answers.
///
/// The mic runs through `AVAudioEngine` with voice processing on, so Flash's
/// own speech is cancelled before it reaches the transcriber and the barge-in
/// detector. `SpeechAnalyzer`/`SpeechTranscriber` streams volatile and final
/// results; a pause closes the user's turn. Answers are spoken sentence by
/// sentence with a system voice.
@MainActor
public final class VoiceController: NSObject, InterruptibleVoiceIO, AVSpeechSynthesizerDelegate {
    public var onPartial: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?
    public var onInterrupt: (() -> Void)?
    public var onLevel: ((Double) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var chunker = SpeechChunker()
    private var speechActive = false

    private let engine = AVAudioEngine()
    private var isListening = false
    private var listenGeneration = 0
    private var setupTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var tapInstalled = false

    private var transcript = TranscriptAccumulator()
    private var activity = SpeechActivityDetector()
    private var bargeIn = BargeInDetector()
    private var lastAudioTime: TimeInterval = 0

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: VoiceIO

    public func start() {
        guard !isListening else { return }
        isListening = true
        listenGeneration += 1
        let generation = listenGeneration
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            await self?.beginListening(generation: generation)
        }
    }

    public func stop() {
        guard isListening || setupTask != nil || analyzer != nil else { return }
        isListening = false
        listenGeneration += 1
        teardown()
    }

    public func speak(_ text: String) {
        guard !text.isEmpty else { return }
        for sentence in chunker.append(text) {
            enqueue(sentence)
        }
    }

    public func finishSpeaking() {
        if let remainder = chunker.flush() {
            enqueue(remainder)
        }
    }

    public func interrupt() {
        chunker.reset()
        synthesizer.stopSpeaking(at: .immediate)
        speechActive = false
    }

    // MARK: Speech out

    private func enqueue(_ sentence: String) {
        let utterance = AVSpeechUtterance(string: sentence)
        if let voice = systemVoice() {
            utterance.voice = voice
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speechActive = true
        synthesizer.speak(utterance)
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

    @objc nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didStart utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in self?.refreshSpeechActive() }
    }

    @objc nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in self?.refreshSpeechActive() }
    }

    @objc nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in self?.refreshSpeechActive() }
    }

    private func refreshSpeechActive() {
        speechActive = synthesizer.isSpeaking
    }

    // MARK: Listening

    private func beginListening(generation: Int) async {
        guard isListening, generation == listenGeneration else { return }
        guard await requestPermissions() else {
            finishListening(generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else { return }
        guard SpeechTranscriber.isAvailable else {
            finishListening(generation: generation)
            return
        }
        let supported = await SpeechTranscriber.supportedLocales
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
            ?? supported.first
        guard let locale else {
            finishListening(generation: generation)
            return
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]
            ) {
                try await request.downloadAndInstall()
            }
            _ = try? await AssetInventory.reserve(locale: locale)
        } catch {
            finishListening(generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else { return }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        ), analyzerFormat.sampleRate > 0, analyzerFormat.channelCount > 0 else {
            finishListening(generation: generation)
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
            }
        }
        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            try await analyzer.start(inputSequence: stream)
        } catch {
            resultsTask?.cancel()
            resultsTask = nil
            self.continuation?.finish()
            self.continuation = nil
            Task { await analyzer.cancelAndFinishNow() }
            finishListening(generation: generation)
            return
        }
        guard isListening, generation == listenGeneration else {
            resultsTask?.cancel()
            resultsTask = nil
            self.continuation?.finish()
            self.continuation = nil
            Task { await analyzer.cancelAndFinishNow() }
            return
        }
        self.analyzer = analyzer

        do {
            try startEngine(analyzerFormat: analyzerFormat)
        } catch {
            self.analyzer = nil
            resultsTask?.cancel()
            resultsTask = nil
            self.continuation?.finish()
            self.continuation = nil
            Task { await analyzer.cancelAndFinishNow() }
            finishListening(generation: generation)
        }
    }

    private func startEngine(analyzerFormat: AVAudioFormat) throws {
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
        guard let converter = AVAudioConverter(from: inputFormat, to: analyzerFormat) else {
            throw VoiceError.noConverter
        }
        guard let continuation = self.continuation else {
            throw VoiceError.noStream
        }
        let tapBlock = AudioTap.block(
            converter: converter,
            outputFormat: analyzerFormat,
            inputSampleRate: inputFormat.sampleRate,
            continuation: continuation,
            onLevels: { [weak self] levels, frameDuration, audioTime in
                Task { @MainActor [weak self] in
                    self?.handleLevels(
                        levels,
                        frameDuration: frameDuration,
                        audioTime: audioTime
                    )
                }
            }
        )
        let bufferSize = AVAudioFrameCount(max(1, Int(inputFormat.sampleRate * 0.1)))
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
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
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
        lastAudioTime = 0
    }

    private func requestPermissions() async -> Bool {
        guard await requestMicrophoneAccess() else { return false }
        return await requestSpeechAccess()
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            // The handler runs on a system queue; see CallbackBridge.
            return await CallbackBridge.value { done in
                AVCaptureDevice.requestAccess(for: .audio, completionHandler: done)
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func requestSpeechAccess() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            let status = await CallbackBridge.value { done in
                SFSpeechRecognizer.requestAuthorization(done)
            }
            return status == .authorized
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
            finishUserTurn(at: lastAudioTime)
        }
    }

    private func handleLevels(
        _ levels: [Float],
        frameDuration: TimeInterval,
        audioTime: TimeInterval
    ) {
        guard isListening else { return }
        if let peak = levels.max() {
            onLevel?(Double(min(max(peak, 0), 1)))
        }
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
            if let event = activity.process(level: level, frameDuration: frameDuration) {
                switch event {
                case .speechStarted:
                    break
                case .turnEnded:
                    finishUserTurn(at: time)
                }
            }
        }
    }

    private func finishUserTurn(at time: TimeInterval) {
        if let text = transcript.finishTurn(at: time) {
            onFinal?(text)
        }
        if let analyzer {
            Task { try? await analyzer.finalize(through: nil) }
        }
    }

    private func handleBargeIn() {
        guard speechActive, SettingsKeys.interrupting.read() else { return }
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

/// Runs on the audio thread. It computes short RMS windows for barge-in and
/// speech activity, converts the mic buffer to the analyzer format, and feeds
/// the analyzer's input stream.
private final class AudioTapState: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let inputSampleRate: Double
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let onLevels: @Sendable ([Float], TimeInterval, TimeInterval) -> Void
    private var framesFed: Int64 = 0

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
        let startTime = Double(framesFed) / inputSampleRate
        let endTime = Double(framesFed + Int64(frameCount)) / inputSampleRate
        framesFed += Int64(frameCount)

        let subframeCount = max(1, Int(inputSampleRate * 0.02))
        if let levels = levels(in: buffer, subframeCount: subframeCount) {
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
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, status != .error, output.frameLength > 0 else { return }
        let start = CMTime(seconds: startTime, preferredTimescale: 600)
        continuation.yield(AnalyzerInput(buffer: output, bufferStartTime: start))
    }

    private func levels(in buffer: AVAudioPCMBuffer, subframeCount: Int) -> [Float]? {
        guard let channelData = buffer.floatChannelData else { return nil }
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return nil }
        let frameCount = Int(buffer.frameLength)
        var result: [Float] = []
        result.reserveCapacity((frameCount + subframeCount - 1) / subframeCount)
        var offset = 0
        while offset < frameCount {
            let count = min(subframeCount, frameCount - offset)
            var sum: Float = 0
            for channelIndex in 0..<channelCount {
                let pointer = UnsafeBufferPointer(
                    start: channelData[channelIndex].advanced(by: offset),
                    count: count
                )
                sum += AudioLevel.rms(pointer)
            }
            result.append(sum / Float(channelCount))
            offset += count
        }
        return result
    }
}
