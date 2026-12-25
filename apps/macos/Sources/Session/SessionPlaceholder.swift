import Foundation
import Shared

/// Stands in until P1.3 replaces it with the real event tap and key state
/// machine. It never installs a tap or listens for input.
@MainActor
public final class PlaceholderSessionKeys: SessionKeyMonitoring {
    public var onStart: (() -> Void)?
    public var onStop: (() -> Void)?
    public var onMuteToggle: (() -> Void)?

    public init() {}
}
