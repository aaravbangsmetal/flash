import AppKit
import Foundation
import Shared

/// The session keys plus the timeout and speech-activity hooks the coordinator
/// needs. `SessionKeyMonitoring` stays the shared contract; this adds the
/// session lifecycle the timeout needs.
@MainActor
public protocol SessionControlling: SessionKeyMonitoring {
    var onTimeout: (() -> Void)? { get set }
    func sessionDidStart()
    func sessionDidStop()
    func noteSpeech()
    /// Re-reads Accessibility trust and reinstalls the key monitors on a new
    /// grant (#34).
    func accessibilityMayHaveChanged()
}

/// Installs and removes the key monitors. The app uses `SystemKeyMonitors`;
/// the checks inject a fake, so no monitor is ever installed in a test.
@MainActor
public protocol KeyMonitorInstalling: AnyObject {
    func install(_ handler: @escaping @MainActor (KeyInputEvent) -> Void)
    func remove()
}

/// Decides when the global monitors must be reinstalled. A global key monitor
/// installed before Accessibility is granted receives nothing, and macOS
/// doesn't start delivering to it after the grant, so each change from not
/// trusted to trusted needs exactly one reinstall (#34).
public struct AccessibilityTrustTracker: Sendable, Equatable {
    public private(set) var trusted: Bool?

    public init() {}

    /// Records the latest trust. Returns true exactly once per change from
    /// not trusted to trusted; the first observation only sets the baseline.
    public mutating func update(trusted now: Bool) -> Bool {
        defer { trusted = now }
        return trusted == false && now
    }
}

/// Live ⌃⌥ tap and Esc Esc detector. The NSEvent monitors only feed the pure
/// state machines; they never swallow an event, so a single Esc reaches the
/// app the user is in.
///
/// `NSEvent.addGlobalMonitorForEvents` only delivers key events to an app
/// trusted for Accessibility (see NSEvent.h), so while Flash isn't trusted it
/// re-checks once a second and reinstalls the monitors the moment it is.
@MainActor
public final class SessionKeyMonitor: SessionControlling {
    public var onStart: (() -> Void)?
    public var onStop: (() -> Void)?
    public var onMuteToggle: (() -> Void)?
    public var onTimeout: (() -> Void)?

    private var router = SessionKeyRouter()
    private var timeout = SessionTimeout(duration: 0)
    private var timeoutTask: Task<Void, Never>?
    private let installer: (any KeyMonitorInstalling)?
    private let isTrusted: @MainActor () -> Bool
    private let trustPollInterval: Duration
    private var trust = AccessibilityTrustTracker()
    private var trustTask: Task<Void, Never>?
    private let defaults: UserDefaults
    private let now: @Sendable () -> TimeInterval

    /// - Parameters:
    ///   - installMonitors: false installs nothing and never checks trust.
    ///   - installer: the monitors to install; the system ones by default.
    ///   - isTrusted: Accessibility trust; `AXIsProcessTrusted` by default.
    public init(
        installMonitors: Bool = true,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        installer: (any KeyMonitorInstalling)? = nil,
        isTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        trustPollInterval: Duration = .seconds(1)
    ) {
        self.defaults = defaults
        self.now = now
        self.isTrusted = isTrusted
        self.trustPollInterval = trustPollInterval
        self.installer = installMonitors ? (installer ?? SystemKeyMonitors()) : nil
        guard let installer = self.installer else { return }
        installer.install { [weak self] input in self?.handle(input) }
        accessibilityMayHaveChanged()
    }

    deinit {
        timeoutTask?.cancel()
        trustTask?.cancel()
    }

    /// Re-reads Accessibility trust, reinstalls the monitors on a new grant,
    /// and keeps checking while Flash isn't trusted. The coordinator calls it
    /// after asking for Accessibility; the poll catches grants made later in
    /// System Settings.
    public func accessibilityMayHaveChanged() {
        guard let installer else { return }
        let trusted = isTrusted()
        let changed = trust.trusted != trusted
        if trust.update(trusted: trusted) {
            installer.remove()
            installer.install { [weak self] input in self?.handle(input) }
            FlashLog.session.info("key monitors reinstalled after accessibility grant")
        } else if changed {
            FlashLog.session.info("accessibility trusted=\(trusted, privacy: .public)")
        }
        if trusted {
            trustTask?.cancel()
            trustTask = nil
        } else if trustTask == nil {
            let interval = trustPollInterval
            trustTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled, let self else { return }
                    self.accessibilityMayHaveChanged()
                }
            }
        }
    }

    public func sessionDidStart() {
        router.sessionDidStart()
        timeout = SessionTimeout(
            duration: TimeInterval(SettingsKeys.sessionTimeout.read(from: defaults))
        )
        timeout.start(at: now())
        scheduleTimeout()
    }

    public func sessionDidStop() {
        router.sessionDidStop()
        stopTimeout()
    }

    public func noteSpeech() {
        guard timeout.isActive else { return }
        timeout.noteSpeech(at: now())
        scheduleTimeout()
    }

    private func handle(_ event: KeyInputEvent) {
        guard let action = router.handle(event) else { return }
        switch action {
        case .start:
            timeout = SessionTimeout(
                duration: TimeInterval(SettingsKeys.sessionTimeout.read(from: defaults))
            )
            timeout.start(at: now())
            scheduleTimeout()
            onStart?()
        case .stop:
            stopTimeout()
            onStop?()
        case .muteToggle:
            onMuteToggle?()
        }
    }

    private func scheduleTimeout() {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let remaining = timeout.remaining(at: now()) else { return }
        if remaining <= 0 {
            timeoutFired()
            return
        }
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            self?.timeoutFired()
        }
    }

    private func timeoutFired() {
        guard timeout.isActive else { return }
        guard timeout.isExpired(at: now()) else {
            scheduleTimeout()
            return
        }
        timeout.stop()
        timeoutTask = nil
        router.sessionDidStop()
        onTimeout?()
    }

    private func stopTimeout() {
        timeoutTask?.cancel()
        timeoutTask = nil
        timeout.stop()
    }
}

/// The real NSEvent monitors: a global one for other apps and a local one for
/// Flash's own windows.
@MainActor
public final class SystemKeyMonitors: KeyMonitorInstalling {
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

    public func install(_ handler: @escaping @MainActor (KeyInputEvent) -> Void) {
        remove()
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            let input = KeyEventTranslator.translate(event)
            Task { @MainActor in handler(input) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            let input = KeyEventTranslator.translate(event)
            MainActor.assumeIsolated { handler(input) }
            return event
        }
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

enum KeyEventTranslator {
    static func translate(_ event: NSEvent) -> KeyInputEvent {
        let time = event.timestamp
        switch event.type {
        case .flagsChanged:
            return KeyInputEvent(
                kind: .flagsChanged(modifiers(from: event.modifierFlags)),
                time: time
            )
        case .keyDown:
            return KeyInputEvent(
                kind: .keyDown(keyCode: event.keyCode, isRepeat: event.isARepeat),
                time: time
            )
        case .keyUp:
            return KeyInputEvent(kind: .keyUp(keyCode: event.keyCode), time: time)
        default:
            return KeyInputEvent(kind: .flagsChanged([]), time: time)
        }
    }

    static func modifiers(from flags: NSEvent.ModifierFlags) -> ModifierSet {
        var modifiers: ModifierSet = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.function) { modifiers.insert(.function) }
        return modifiers
    }
}
