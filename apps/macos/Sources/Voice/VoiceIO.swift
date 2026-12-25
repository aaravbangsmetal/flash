import Foundation
import Shared

/// `VoiceIO` plus the hooks the coordinator needs: a barge-in signal for
/// `user.interrupt`, the measured mic level for the notch, and a flush for the
/// last sentence of a `say` stream.
@MainActor
public protocol InterruptibleVoiceIO: VoiceIO {
    var onInterrupt: (() -> Void)? { get set }
    /// 0...1 microphone level while the user speaks.
    var onLevel: ((Double) -> Void)? { get set }
    func finishSpeaking()
}
