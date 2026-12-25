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
}

/// Live ⌃⌥ tap and Esc Esc detector. The NSEvent monitors only feed the pure
/// state machines; they never swallow an event, so a single Esc reaches the
/// app the user is in.
@MainActor
public final class SessionKeyMonitor: SessionControlling {
    public var onStart: (() -> Void)?
    public var onStop: (() -> Void)?
    public var onMuteToggle: (() -> Void)?
    public var onTimeout: (() -> Void)?

    private var router = SessionKeyRouter()
    private var timeout = SessionTimeout(duration: 0)
    private var timeoutTask: Task<Void, Never>?
    nonisolated(unsafe) private var globalMonitor: Any?
    nonisolated(unsafe) private var localMonitor: Any?
    private let defaults: UserDefaults
    private let now: @Sendable () -> TimeInterval

    public init(
        installMonitors: Bool = true,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.defaults = defaults
        self.now = now
        if installMonitors {
            installEventMonitors()
        }
    }

    deinit {
        timeoutTask?.cancel()
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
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

    private func installEventMonitors() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let input = KeyEventTranslator.translate(event)
            Task { @MainActor [weak self] in
                self?.handle(input)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let input = KeyEventTranslator.translate(event)
            MainActor.assumeIsolated {
                self?.handle(input)
            }
            return event
        }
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
