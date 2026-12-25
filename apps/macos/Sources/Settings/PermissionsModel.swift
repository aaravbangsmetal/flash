import Design
import Foundation
import Observation

/// Live permission state for the rows on screen. Polling catches grants the
/// user makes in System Settings, so rows turn green without any action here.
@MainActor
@Observable
public final class PermissionsModel {
    @ObservationIgnored private let service: any PermissionService
    public private(set) var snapshot: PermissionSnapshot

    public init(service: any PermissionService) {
        self.service = service
        self.snapshot = service.current()
    }

    public func refresh() {
        snapshot = service.current()
    }

    public func state(for kind: PermissionKind) -> PermissionState {
        snapshot.state(for: kind)
    }

    public func request(_ kind: PermissionKind) async {
        await service.request(kind)
        refresh()
    }

    public func openSettings(for kind: PermissionKind) {
        service.openSettings(for: kind)
    }

    /// Refreshes until the view disappears and cancels this task.
    public func poll() async {
        while !Task.isCancelled {
            refresh()
            do {
                try await Task.sleep(for: .seconds(Tokens.Permissions.pollInterval))
            } catch {
                break
            }
        }
    }
}
