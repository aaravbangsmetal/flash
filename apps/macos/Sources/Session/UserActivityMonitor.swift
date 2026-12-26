import AppKit
import CoreGraphics
import Foundation
import Shared

/// The kinds of real user input that end a takeover run. Mouse drag events
/// count as pointer movement; every mouse button's press counts as a click.
public enum UserActivityKind: Equatable, Sendable {
    case pointerMoved
    case pointerDown
    case key
}

/// One input event as the monitor sees it. `sourceUserData` is the CGEvent's
/// `eventSourceUserData`; Flash's own synthetic events carry a marker there.
public struct UserActivityEvent: Equatable, Sendable {
    public let kind: UserActivityKind
    public let sourceUserData: Int64

    public init(kind: UserActivityKind, sourceUserData: Int64 = 0) {
        self.kind = kind
        self.sourceUserData = sourceUserData
    }
}

/// Decides whether an event is the user's own input rather than one Flash
/// posted. Pure so checks can exercise both without touching an event tap.
public struct UserActivityFilter: Equatable, Sendable {
    public let syntheticMarker: Int64

    public init(syntheticMarker: Int64) {
        self.syntheticMarker = syntheticMarker
    }

    public func isRealUserActivity(_ event: UserActivityEvent) -> Bool {
        event.sourceUserData != syntheticMarker
    }
}

/// Pure state for one takeover run: only real input while monitoring counts,
/// and the run stops at most once no matter how many events arrive.
public struct UserActivityState: Equatable, Sendable {
    public private(set) var isMonitoring = false
    public private(set) var hasStopped = false

    public init() {}

    public mutating func begin() {
        isMonitoring = true
        hasStopped = false
    }

    public mutating func end() {
        isMonitoring = false
        hasStopped = false
    }

    /// Returns true exactly once per run, when a real input event arrives.
    public mutating func handle(
        _ event: UserActivityEvent,
        filter: UserActivityFilter
    ) -> Bool {
        guard isMonitoring, !hasStopped, filter.isRealUserActivity(event) else { return false }
        hasStopped = true
        return true
    }
}

/// When the app watches for real input that ends a takeover run. Takeover is
/// active while a session is open and the core is acting, either because the
/// user chose Takeover in Settings or because a takeover-only tool was
/// allowed for this step in Background mode.
public enum TakeoverPolicy {
    public static func monitorsInput(
        controlMode: ControlMode,
        state: SessionState,
        isSessionOpen: Bool,
        takeoverToolRequested: Bool
    ) -> Bool {
        guard isSessionOpen, state == .acting else { return false }
        return controlMode == .takeover || takeoverToolRequested
    }

    /// True for tools docs/protocol.md allows only in takeover mode.
    public static func isTakeoverTool(_ name: String) -> Bool {
        name == "ui.drag"
    }
}

/// The takeover input watcher the coordinator drives. The app uses
/// `SystemUserActivityEventMonitor`; checks inject a fake so no event monitor
/// is ever installed in tests.
@MainActor
public protocol UserActivityMonitoring: AnyObject {
    var onUserActivity: (() -> Void)? { get set }
    func start()
    func stop()
}

/// Installs the input monitor while a takeover run is active. The system one
/// uses NSEvent monitors (never an event tap) and never swallows an event.
@MainActor
public protocol UserActivityEventMonitoring: AnyObject {
    var isInstalled: Bool { get }
    @discardableResult
    func install(_ handler: @escaping @MainActor (UserActivityEvent) -> Void) -> Bool
    func remove()
}

@MainActor
public final class UserActivityMonitor: UserActivityMonitoring {
    public var onUserActivity: (() -> Void)?

    private var state = UserActivityState()
    private let filter: UserActivityFilter
    private let events: any UserActivityEventMonitoring

    public init(
        syntheticMarker: Int64,
        events: (any UserActivityEventMonitoring)? = nil
    ) {
        self.filter = UserActivityFilter(syntheticMarker: syntheticMarker)
        self.events = events ?? SystemUserActivityEventMonitor()
    }

    public func start() {
        state.begin()
        guard !events.isInstalled else { return }
        let handler: @MainActor (UserActivityEvent) -> Void = { [weak self] event in
            self?.receive(event)
        }
        if !events.install(handler) {
            FlashLog.session.error("takeover input monitor unavailable code=event_monitor")
        }
    }

    public func stop() {
        state.end()
        events.remove()
    }

    private func receive(_ event: UserActivityEvent) {
        guard state.handle(event, filter: filter) else { return }
        FlashLog.session.info("takeover input stop code=user")
        onUserActivity?()
    }
}

/// The live NSEvent monitors: a global one for input in other apps and a
/// local one for input in Flash's own windows. Nothing is swallowed.
@MainActor
public final class SystemUserActivityEventMonitor: UserActivityEventMonitoring {
    nonisolated(unsafe) private var globalMonitor: Any?
    nonisolated(unsafe) private var localMonitor: Any?

    public init() {}

    deinit {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
        }
    }

    public var isInstalled: Bool {
        globalMonitor != nil
    }

    private static let mask: NSEvent.EventTypeMask = [
        .mouseMoved,
        .leftMouseDragged,
        .rightMouseDragged,
        .otherMouseDragged,
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .keyDown,
    ]

    @discardableResult
    public func install(_ handler: @escaping @MainActor (UserActivityEvent) -> Void) -> Bool {
        remove()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.mask) { event in
            guard let input = UserActivityTranslator.translate(event) else { return }
            Task { @MainActor in handler(input) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.mask) { event in
            if let input = UserActivityTranslator.translate(event) {
                MainActor.assumeIsolated { handler(input) }
            }
            return event
        }
        return globalMonitor != nil
    }

    public func remove() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
        }
        globalMonitor = nil
        localMonitor = nil
    }
}

/// Maps the AppKit event types the monitor listens for into the pure value.
public enum UserActivityTranslator {
    public static func kind(for type: NSEvent.EventType) -> UserActivityKind? {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return .pointerMoved
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return .pointerDown
        case .keyDown:
            return .key
        default:
            return nil
        }
    }

    public static func translate(_ event: NSEvent) -> UserActivityEvent? {
        guard let kind = kind(for: event.type) else { return nil }
        let marker = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
        return UserActivityEvent(kind: kind, sourceUserData: marker)
    }
}
