import Foundation
import Shared

/// `VoiceIO` plus the hooks the coordinator needs: a barge-in signal for
/// `user.interrupt`, the measured voice levels for the notch, listening status
/// so a failure is shown instead of silence, and a flush for the last
/// sentence of a `say` stream.
@MainActor
public protocol InterruptibleVoiceIO: VoiceIO {
    var onInterrupt: (() -> Void)? { get set }
    /// Measured levels about 30 times a second while the mic or Flash's own
    /// speech has audio, then `.silent` once when both stop.
    var onLevels: ((VoiceLevels) -> Void)? { get set }
    /// Where listening has got to: preparing speech assets, live, or failed.
    var onStatus: ((VoiceStatus) -> Void)? { get set }
    /// True while any answer audio (system or live-engine) is still playing.
    var isSpeaking: Bool { get }
    /// Fires when an answer starts or finishes playing.
    var onSpeakingChanged: ((Bool) -> Void)? { get set }
    func finishSpeaking()
}

public enum VoiceStatus: Equatable, Sendable {
    /// Downloading or installing the speech-to-text assets for the locale.
    case preparingSpeech
    /// The mic is on and its audio reaches the transcriber.
    case listening
    case failed(VoiceFailure)
    /// A cloud transcribe or provider voice request failed; `notice` is a
    /// safe one-liner with no provider text, URL or key.
    case cloudSpeechFailed(SpeechFailure)
}

/// Why listening could not start. The raw values are the codes in the log.
public enum VoiceFailure: String, CaseIterable, Sendable {
    case microphoneDenied = "microphone_denied"
    case speechRecognitionDenied = "speech_recognition_denied"
    case transcriberUnavailable = "transcriber_unavailable"
    case localeUnsupported = "locale_unsupported"
    case assetInstallFailed = "asset_install_failed"
    case audioFormatUnavailable = "audio_format_unavailable"
    case analyzerFailed = "analyzer_failed"
    case audioEngineFailed = "audio_engine_failed"

    /// The one line the notch shows. A permission failure names the
    /// permission and where to allow it (docs/behaviour.md › When something
    /// goes wrong).
    public var notice: String {
        switch self {
        case .microphoneDenied:
            "Flash can't hear you. Allow Microphone for Flash in System Settings › Privacy & Security."
        case .speechRecognitionDenied:
            "Flash can't turn speech into text. Allow Speech Recognition for Flash in System Settings › Privacy & Security."
        case .transcriberUnavailable:
            "Speech recognition isn't available on this Mac."
        case .localeUnsupported:
            "Speech recognition doesn't support your language yet."
        case .assetInstallFailed:
            "Flash couldn't download speech recognition. Check your connection and start a new session."
        case .audioFormatUnavailable, .audioEngineFailed:
            "Flash couldn't open the microphone. Check the input in System Settings › Sound."
        case .analyzerFailed:
            "Speech recognition couldn't start. Start a new session to try again."
        }
    }

    /// True when allowing a permission in System Settings fixes it.
    public var isPermission: Bool {
        self == .microphoneDenied || self == .speechRecognitionDenied
    }
}
