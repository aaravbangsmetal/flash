import Foundation
import Shared

/// Stands in until P1.3 replaces it with the real mic, speech and voice. It
/// never opens the microphone.
@MainActor
public final class PlaceholderVoice: VoiceIO {
    public var onPartial: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?

    public init() {}

    public func start() {}
    public func stop() {}
    public func speak(_ text: String) {}
    public func interrupt() {}
}
