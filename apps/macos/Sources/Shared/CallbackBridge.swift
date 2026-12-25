import Foundation

/// Waits for a system completion handler that may run on any thread.
///
/// In Swift 6 a closure written inside a main-actor method inherits main-actor
/// isolation unless its parameter type is `@Sendable`. Many Objective-C
/// handlers (microphone and speech permission requests, audio taps) are not
/// annotated, so such a closure traps when the system calls it on its own
/// queue. Every handler built here is `@Sendable` and runs on any thread.
public enum CallbackBridge {
    public static func value<T: Sendable>(
        _ start: @Sendable (@escaping @Sendable (T) -> Void) -> Void
    ) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            start { value in
                continuation.resume(returning: value)
            }
        }
    }
}
