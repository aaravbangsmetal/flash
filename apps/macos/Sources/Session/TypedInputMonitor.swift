import ApplicationServices
import CoreGraphics
import Foundation
import Shared

/// A typed-input update from the session: `partial` while composing and
/// `final` when Return sends the turn.
public enum TypedInputEvent: Equatable, Sendable {
    case partial(String)
    case final(String)
}

/// Typed input for the coordinator. The app uses `TypedInputMonitor`; checks
/// inject a fake tap so no event tap is ever installed in tests.
@MainActor
public protocol TypedInputMonitoring: AnyObject {
    var onPartial: ((String) -> Void)? { get set }
    var onFinal: ((String) -> Void)? { get set }
    func start()
    func stop()
}

/// The system keyboard interception behind `TypedInputMonitor`. Injectable so
/// checks drive the monitor without installing a real event tap.
@MainActor
public protocol TypedKeyTapping: AnyObject {
    var isInstalled: Bool { get }
    /// Installs the tap if it can be created. `handler` receives events on an
    /// arbitrary thread and must hop to the main actor itself.
    @discardableResult
    func install(_ handler: @escaping @Sendable (TypedInputEvent) -> Void) -> Bool
    func disable()
    func remove()
}

/// Keeps typed keys inside Flash while a session is active. A session start
/// installs the tap and resets the composition; stopping removes the tap, so
/// ordinary typing reaches the frontmost app untouched again.
@MainActor
public final class TypedInputMonitor: TypedInputMonitoring {
    public var onPartial: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?

    private let tap: any TypedKeyTapping
    private let isTrusted: @MainActor () -> Bool
    private let trustPollInterval: Duration
    private var isActive = false
    private var trustTask: Task<Void, Never>?

    public init(
        tap: (any TypedKeyTapping)? = nil,
        isTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        trustPollInterval: Duration = .seconds(1)
    ) {
        self.tap = tap ?? SystemTypedKeyTap()
        self.isTrusted = isTrusted
        self.trustPollInterval = trustPollInterval
    }

    deinit {
        trustTask?.cancel()
    }

    public func start() {
        if isActive {
            trustTask?.cancel()
            trustTask = nil
            tap.disable()
            tap.remove()
        }
        isActive = true
        install()
        FlashLog.session.info("typed input active=\(self.tap.isInstalled, privacy: .public)")
    }

    public func stop() {
        guard isActive || tap.isInstalled else { return }
        isActive = false
        trustTask?.cancel()
        trustTask = nil
        tap.disable()
        tap.remove()
        FlashLog.session.info("typed input stopped")
    }

    private func receive(_ event: TypedInputEvent) {
        guard isActive else { return }
        switch event {
        case .partial(let text):
            onPartial?(text)
        case .final(let text):
            onFinal?(text)
        }
    }

    @discardableResult
    private func install() -> Bool {
        guard isActive, !tap.isInstalled else { return tap.isInstalled }
        guard isTrusted() else {
            startTrustPoll()
            return false
        }
        let handler: @Sendable (TypedInputEvent) -> Void = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.receive(event)
                }
            }
        }
        if tap.install(handler) {
            trustTask?.cancel()
            trustTask = nil
            return true
        }
        startTrustPoll()
        return false
    }

    private func startTrustPoll() {
        guard isActive, trustTask == nil else { return }
        let interval = trustPollInterval
        trustTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, self.isActive else { return }
                if self.isTrusted(), self.install() {
                    return
                }
            }
        }
    }
}

/// The live CGEvent tap. It swallows typed keys only while active; a key it
/// did not swallow (Esc, shortcuts, navigation) passes to the frontmost app
/// unchanged. The callback runs on the main run loop and only the small
/// locked buffer touches state, so the tap never waits on the main actor.
@MainActor
public final class SystemTypedKeyTap: TypedKeyTapping {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let buffer = TypedInputBuffer()

    public init() {}

    public var isInstalled: Bool { tap != nil }

    public func install(_ handler: @escaping @Sendable (TypedInputEvent) -> Void) -> Bool {
        remove()
        buffer.activate(handler)
        let mask = Self.mask
        let refcon = Unmanaged.passUnretained(buffer).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: typedKeyTapCallback,
            userInfo: refcon
        ) else {
            buffer.deactivate()
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        buffer.setPort(port)
        CGEvent.tapEnable(tap: port, enable: true)
        self.tap = port
        self.source = source
        return true
    }

    public func disable() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
    }

    public func remove() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        buffer.setPort(nil)
        buffer.deactivate()
        tap = nil
        source = nil
    }

    private static var mask: CGEventMask {
        (CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue))
    }
}

/// The tap callback's side: a small lock-guarded machine and the delivery
/// closure. No typed text is ever logged or stored beyond the composition.
final class TypedInputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var machine = TypedInputMachine()
    private var active = false
    private var handler: (@Sendable (TypedInputEvent) -> Void)?
    private var port: CFMachPort?

    func activate(_ handler: @escaping @Sendable (TypedInputEvent) -> Void) {
        lock.lock()
        active = true
        machine = TypedInputMachine()
        self.handler = handler
        lock.unlock()
    }

    func deactivate() {
        lock.lock()
        active = false
        machine = TypedInputMachine()
        handler = nil
        lock.unlock()
    }

    func setPort(_ port: CFMachPort?) {
        lock.lock()
        self.port = port
        lock.unlock()
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = self.port
            lock.unlock()
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return pass
        }
        let key: TypedKeyEvent
        switch type {
        case .keyDown:
            key = TypedKeyEvent(
                kind: .keyDown(
                    keyCode: UInt16(
                        truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)
                    ),
                    characters: Self.unicodeString(from: event),
                    isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                ),
                modifiers: Self.modifiers(from: event.flags)
            )
        case .keyUp:
            key = TypedKeyEvent(
                kind: .keyUp(
                    keyCode: UInt16(
                        truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)
                    )
                ),
                modifiers: Self.modifiers(from: event.flags)
            )
        default:
            return pass
        }

        lock.lock()
        let action = active ? machine.handle(key) : .pass
        let handler = self.handler
        lock.unlock()

        switch action {
        case .pass:
            return pass
        case .consume:
            return nil
        case .partial(let text):
            handler?(.partial(text))
            return nil
        case .send(let text):
            handler?(.final(text))
            return nil
        }
    }

    static func unicodeString(from event: CGEvent) -> String {
        var length = 0
        var units = [UniChar](repeating: 0, count: 32)
        event.keyboardGetUnicodeString(
            maxStringLength: units.count,
            actualStringLength: &length,
            unicodeString: &units
        )
        guard length > 0 else { return "" }
        return String(utf16CodeUnits: units, count: min(length, units.count))
    }

    static func modifiers(from flags: CGEventFlags) -> ModifierSet {
        var modifiers: ModifierSet = []
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskSecondaryFn) { modifiers.insert(.function) }
        return modifiers
    }
}

private let typedKeyTapCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let buffer = Unmanaged<TypedInputBuffer>.fromOpaque(refcon).takeUnretainedValue()
    return buffer.handle(type: type, event: event)
}
