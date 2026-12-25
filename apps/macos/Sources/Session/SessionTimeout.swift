import Foundation

/// Tracks how long a session has gone without speech. A zero or negative
/// duration turns the timeout off.
public struct SessionTimeout: Sendable {
    public let duration: TimeInterval
    public private(set) var isActive = false
    public private(set) var lastSpeech: TimeInterval = 0

    public init(duration: TimeInterval) {
        self.duration = duration
    }

    public var isEnabled: Bool {
        duration > 0
    }

    public mutating func start(at time: TimeInterval) {
        isActive = true
        lastSpeech = time
    }

    public mutating func noteSpeech(at time: TimeInterval) {
        guard isActive else { return }
        lastSpeech = time
    }

    public mutating func stop() {
        isActive = false
    }

    public func deadline() -> TimeInterval? {
        guard isActive, isEnabled else { return nil }
        return lastSpeech + duration
    }

    public func isExpired(at time: TimeInterval) -> Bool {
        guard isActive, isEnabled else { return false }
        return time - lastSpeech >= duration
    }

    public func remaining(at time: TimeInterval) -> TimeInterval? {
        guard let deadline = deadline() else { return nil }
        return max(0, deadline - time)
    }
}
