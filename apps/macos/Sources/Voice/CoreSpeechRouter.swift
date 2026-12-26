import Foundation
import Shared

/// Mono 16-bit PCM audio a provider voice returns (docs/protocol.md › Speech).
public struct SpeechAudio: Equatable, Sendable {
    public let pcm16: Data
    public let rate: Int

    public init(pcm16: Data, rate: Int) {
        self.pcm16 = pcm16
        self.rate = rate
    }
}

/// Why a cloud speech request failed. Safe codes only; never provider text,
/// a URL or a key (docs/protocol.md › Provider errors).
public enum SpeechRouteError: Error, Equatable, Sendable {
    case unavailable
    case timedOut
    case provider(ProviderFailure)

    public var code: String {
        switch self {
        case .unavailable: "unavailable"
        case .timedOut: "timeout"
        case .provider(let failure): failure.code.rawValue
        }
    }
}

/// The one-line safe notice a failed cloud speech request shows in the notch.
public struct SpeechFailure: Equatable, Sendable {
    public let code: String
    public let notice: String

    public init(_ error: SpeechRouteError) {
        self.code = error.code
        switch error {
        case .unavailable:
            self.notice = "Flash couldn't send its speech request. Start a new session to try again."
        case .timedOut:
            self.notice = "The speech provider took too long to answer. Try again."
        case .provider(let failure):
            self.notice = Self.notice(for: failure)
        }
    }

    public init(code: String, notice: String) {
        self.code = code
        self.notice = notice
    }

    static func notice(for failure: ProviderFailure) -> String {
        switch failure.code {
        case .missingKey:
            return "Add an API key for the speech provider in Settings › Voice."
        case .invalidKey:
            return "The speech key contains characters an HTTP header can't carry."
        case .invalidUrl:
            return "The speech provider's base URL isn't a valid address."
        case .insecureUrl:
            return "Use https for the speech provider, or localhost for a local server."
        case .noProvider:
            return "No cloud speech provider is set up. Choose one in Settings › Voice."
        case .unsupported:
            return "This core can't use the cloud speech provider yet."
        case .badRequest:
            return "The speech provider couldn't use that request."
        case .tooLarge:
            return "That was too long for the speech provider. Try a shorter request."
        case .unauthorized:
            if let status = failure.status {
                return "The speech provider rejected the key (HTTP \(status))."
            }
            return "The speech provider rejected the key."
        case .providerError:
            if let status = failure.status {
                return "The speech provider returned an error (HTTP \(status))."
            }
            return "The speech provider returned an error."
        case .unreachable:
            return "Couldn't reach the speech provider. Check your connection and the base URL."
        case .timeout:
            return "The speech provider took too long to answer."
        case .badResponse:
            return "The speech provider's answer didn't match its documented shape."
        case .failed:
            return "The speech request failed."
        }
    }
}

/// Cloud speech through the core: `speech.transcribe` and `speech.synthesize`
/// requests are sent with the key in core memory, and the core's replies are
/// routed back by ID.
@MainActor
public protocol SpeechRouting: AnyObject {
    func transcribe(pcm16: Data, rate: Int, language: String?) async -> Result<String, SpeechRouteError>
    func synthesize(text: String, voice: String?) async -> Result<SpeechAudio, SpeechRouteError>
}

/// A voice that can take the cloud speech router the coordinator owns.
@MainActor
public protocol SpeechRoutingHost: AnyObject {
    var speechRouter: (any SpeechRouting)? { get set }
}

/// A voice that streams live-engine audio to the core and plays the core's
/// `audio` events through the same echo-cancelled engine.
@MainActor
public protocol LiveAudioVoiceIO: AnyObject {
    /// Microphone PCM16 chunks while a live engine is running.
    var onAudioChunk: ((Data, Int) -> Void)? { get set }
    /// Open the mic for a live engine and stream PCM16 at `rate`.
    func startLive(rate: Int)
    /// Play one `audio` event's PCM16 through the voice engine.
    func playAudio(_ pcm16: Data, rate: Int)
}

/// Sends cloud speech requests to the core and matches its one-answer replies.
/// Every request has its own ID and at most one reply; replies for unknown or
/// already-answered IDs are dropped, and a missing reply times out safely.
@MainActor
public final class CoreSpeechRouter: SpeechRouting {
    public typealias Transcriber = @MainActor (_ id: String, _ pcm16: Data, _ rate: Int, _ language: String?) -> Bool
    public typealias Synthesizer = @MainActor (_ id: String, _ text: String, _ voice: String?) -> Bool

    private enum Waiter {
        case transcript(CheckedContinuation<Result<String, SpeechRouteError>, Never>)
        case audio(CheckedContinuation<Result<SpeechAudio, SpeechRouteError>, Never>)
    }

    private struct Pending {
        let waiter: Waiter
        let timer: Task<Void, Never>
    }

    private let sendTranscribe: Transcriber
    private let sendSynthesize: Synthesizer
    private let transcribeTimeout: Duration
    private let synthesizeTimeout: Duration
    private var pending: [String: Pending] = [:]
    private var counter = 0

    public init(
        transcribeTimeout: Duration = .seconds(75),
        synthesizeTimeout: Duration = .seconds(45),
        sendTranscribe: @escaping Transcriber,
        sendSynthesize: @escaping Synthesizer
    ) {
        self.transcribeTimeout = transcribeTimeout
        self.synthesizeTimeout = synthesizeTimeout
        self.sendTranscribe = sendTranscribe
        self.sendSynthesize = sendSynthesize
    }

    public func transcribe(
        pcm16: Data,
        rate: Int,
        language: String? = nil
    ) async -> Result<String, SpeechRouteError> {
        await withCheckedContinuation { continuation in
            let id = nextID("stt")
            let timer = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: transcribeTimeout)
                guard !Task.isCancelled else { return }
                self.timeOut(id: id)
            }
            pending[id] = Pending(waiter: .transcript(continuation), timer: timer)
            guard sendTranscribe(id, pcm16, rate, language) else {
                if let entry = pending.removeValue(forKey: id) {
                    entry.timer.cancel()
                    if case .transcript(let waiting) = entry.waiter {
                        waiting.resume(returning: .failure(.unavailable))
                    }
                }
                return
            }
        }
    }

    public func synthesize(text: String, voice: String? = nil) async -> Result<SpeechAudio, SpeechRouteError> {
        await withCheckedContinuation { continuation in
            let id = nextID("tts")
            let timer = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: synthesizeTimeout)
                guard !Task.isCancelled else { return }
                self.timeOut(id: id)
            }
            pending[id] = Pending(waiter: .audio(continuation), timer: timer)
            guard sendSynthesize(id, text, voice) else {
                if let entry = pending.removeValue(forKey: id) {
                    entry.timer.cancel()
                    if case .audio(let waiting) = entry.waiter {
                        waiting.resume(returning: .failure(.unavailable))
                    }
                }
                return
            }
        }
    }

    /// Routes one `speech.transcript` event from the core.
    public func resolveTranscript(id: String, ok: Bool, text: String, error: ProviderFailure?) {
        guard let entry = pending.removeValue(forKey: id),
              case .transcript(let continuation) = entry.waiter
        else { return }
        entry.timer.cancel()
        if ok {
            continuation.resume(returning: .success(text))
        } else {
            continuation.resume(returning: .failure(.provider(error ?? ProviderFailure(code: .failed))))
        }
    }

    /// Routes one `speech.audio` event from the core.
    public func resolveAudio(id: String, ok: Bool, pcm16: Data, rate: Int, error: ProviderFailure?) {
        guard let entry = pending.removeValue(forKey: id),
              case .audio(let continuation) = entry.waiter
        else { return }
        entry.timer.cancel()
        guard ok else {
            continuation.resume(returning: .failure(.provider(error ?? ProviderFailure(code: .failed))))
            return
        }
        guard !pcm16.isEmpty, PCM16Audio.isValidRate(rate) else {
            continuation.resume(returning: .failure(.provider(ProviderFailure(code: .badResponse))))
            return
        }
        continuation.resume(returning: .success(SpeechAudio(pcm16: pcm16, rate: rate)))
    }

    /// Number of requests still waiting for a reply or timeout.
    public var pendingCount: Int { pending.count }

    private func timeOut(id: String) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        switch entry.waiter {
        case .transcript(let continuation):
            continuation.resume(returning: .failure(.timedOut))
        case .audio(let continuation):
            continuation.resume(returning: .failure(.timedOut))
        }
    }

    private func nextID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)"
    }
}
