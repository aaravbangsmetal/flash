import Foundation
import Shared

/// Lists a provider's models through the core's `brain.models` message. Each
/// call uses its own short-lived core client, so Settings doesn't need the
/// session's client; the core runs the request on a worker thread and the key
/// only ever lives in core memory.
@MainActor
public struct CoreBrainModelProbe: BrainModelProbing {
    /// Slightly longer than the core's provider timeout, so a slow provider
    /// reports the core's own safe error instead of this one.
    static let timeout = Duration.seconds(45)

    public init() {}

    public func models(for config: BrainConfigMessage) async throws -> [String] {
        guard !Task.isCancelled else { throw CancellationError() }
        let id = "probe-\(UUID().uuidString)"
        let waiter = ModelResultWaiter()
        let client = CoreClient { event in
            guard case .brainModels(let resultID, let ok, let models, let error) = event,
                  resultID == id
            else { return }
            waiter.finish(ok: ok, models: models, error: error)
        }
        guard client.brainModels(id: id, brain: config) else {
            throw BrainProbeError.unreachable
        }
        let result = try await waiter.wait(for: Self.timeout)
        withExtendedLifetime(client) {}
        return result
    }
}

/// Bridges the core's callback to the `async` probe. Both run on the main
/// actor, so no lock is needed.
@MainActor
private final class ModelResultWaiter {
    private var continuation: CheckedContinuation<[String], Error>?
    private var pending: Result<[String], Error>?
    private var timeoutTask: Task<Void, Never>?

    func wait(for duration: Duration) async throws -> [String] {
        if let pending {
            return try pending.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
                self?.finish(ok: false, models: [], error: ProviderFailure(code: .timeout))
            }
        }
    }

    func finish(ok: Bool, models: [String], error: ProviderFailure?) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let result: Result<[String], Error> = ok
            ? .success(models)
            : .failure(BrainProbeError(failure: error ?? ProviderFailure(code: .failed)))
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        } else if pending == nil {
            pending = result
        }
    }
}
