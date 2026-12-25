import Foundation
import Shared

/// `VoiceIO` plus the two hooks the coordinator needs: a barge-in signal for
/// `user.interrupt`, and a flush for the last sentence of a `say` stream.
@MainActor
public protocol InterruptibleVoiceIO: VoiceIO {
    var onInterrupt: (() -> Void)? { get set }
    func finishSpeaking()
}
