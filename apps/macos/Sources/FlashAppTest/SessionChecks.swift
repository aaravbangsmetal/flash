import Foundation
import Session
import Shared

/// P1.3 session key state machines, timeout and mute routing. No event monitor
/// is installed here; the live monitor only feeds these pure machines.
@MainActor
enum SessionChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("session.control-option-tap") { try checkControlOptionTap() }
        registry.add("session.escape-escape") { try checkEscapeEscape() }
        registry.add("session.key-router") { try checkKeyRouter() }
        registry.add("session.timeout") { try checkTimeout() }
        registry.add("session.timeout-timer") { try await checkTimeoutTimer() }
        registry.add("session.trust-tracker") { try checkTrustTracker() }
        registry.add("session.monitors-reinstall-on-grant") { try await checkMonitorsReinstall() }
    }

    // MARK: Accessibility grant (#34)

    private static func checkTrustTracker() throws {
        var tracker = AccessibilityTrustTracker()
        try expect(!tracker.update(trusted: true), "trusted at launch needs no reinstall")
        try expect(!tracker.update(trusted: true), "staying trusted needs no reinstall")
        try expect(!tracker.update(trusted: false), "losing trust is no reinstall")
        try expect(tracker.update(trusted: true), "a new grant reinstalls")
        try expect(!tracker.update(trusted: true), "only once per grant")

        var untrusted = AccessibilityTrustTracker()
        try expect(!untrusted.update(trusted: false), "untrusted at launch")
        try expect(!untrusted.update(trusted: false), "still untrusted")
        try expect(untrusted.update(trusted: true), "granted later reinstalls")
    }

    /// A fake installer and a scripted trust value: the monitors are
    /// installed once at launch and reinstalled exactly once per grant, both
    /// from an explicit re-check and from the live poll.
    private static func checkMonitorsReinstall() async throws {
        let installer = FakeKeyMonitors()
        let trust = TrustValue()
        let monitor = SessionKeyMonitor(
            installer: installer,
            isTrusted: { trust.value },
            trustPollInterval: .milliseconds(20)
        )
        try expect(installer.installs == 1, "installed once at launch, got \(installer.installs)")
        try expect(installer.removes == 0, "nothing removed at launch")

        monitor.accessibilityMayHaveChanged()
        try expect(installer.installs == 1, "no change, no reinstall")

        trust.value = true
        try await waitUntil("the poll didn't reinstall after the grant") { installer.installs == 2 }
        try expect(installer.removes == 1, "the old monitors are removed first")
        monitor.accessibilityMayHaveChanged()
        try await Task.sleep(for: .milliseconds(100))
        try expect(installer.installs == 2, "exactly one reinstall per grant, got \(installer.installs)")

        trust.value = false
        monitor.accessibilityMayHaveChanged()
        try expect(installer.installs == 2, "revoking doesn't reinstall")
        trust.value = true
        monitor.accessibilityMayHaveChanged()
        try expect(installer.installs == 3, "a second grant reinstalls once more")

        // The reinstalled handler still drives the ⌃⌥ tap.
        let started = Flag()
        monitor.onStart = { started.value = true }
        for event in [KeyInputEvent(kind: .flagsChanged(.control), time: 0),
                      KeyInputEvent(kind: .flagsChanged([.control, .option]), time: 0.01),
                      KeyInputEvent(kind: .flagsChanged(.control), time: 0.02),
                      KeyInputEvent(kind: .flagsChanged([]), time: 0.03)] {
            installer.send(event)
        }
        try expect(started.value, "the reinstalled monitor starts a session")

        let quiet = FakeKeyMonitors()
        _ = SessionKeyMonitor(installMonitors: false, installer: quiet, isTrusted: { false })
        try expect(quiet.installs == 0, "installMonitors false installs nothing")
    }

    // MARK: ⌃⌥ tap

    private static func checkControlOptionTap() throws {
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .flags(.control, at: 0.02), .flags([], at: 0.03)], true,
                      "control then option down, option then control up")
        try expectTap([.flags(.option, at: 0), .flags([.control, .option], at: 0.01),
                       .flags(.option, at: 0.02), .flags([], at: 0.03)], true,
                      "option then control down, control then option up")
        try expectTap([.flags(.control, at: 0), .flags([], at: 0.01)], false,
                      "control alone is not a tap")
        try expectTap([.flags(.option, at: 0), .flags([], at: 0.01)], false,
                      "option alone is not a tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .keyDown(8, at: 0.02), .keyUp(8, at: 0.03),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], false,
                      "⌃⌥C is a shortcut, not a tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .keyDown(8, at: 0.02),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], false,
                      "a key down without key up still cancels the tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .keyUp(8, at: 0.02),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], false,
                      "a key up during the gesture cancels the tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .flags([.control, .option, .shift], at: 0.02),
                       .flags([.control, .option], at: 0.03),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], false,
                      "a third modifier cancels the tap")
        try expectTap([.flags(.shift, at: 0), .flags([.control, .option, .shift], at: 0.01),
                       .flags([.control, .option], at: 0.02),
                       .flags(.control, at: 0.03), .flags([], at: 0.04)], false,
                      "shift held before the tap cancels it")
        try expectTap([.flags(.control, at: 0), .flags([.control, .shift], at: 0.01),
                       .flags(.control, at: 0.02), .flags([.control, .option], at: 0.03),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], false,
                      "shift between the modifiers cancels the tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .flags([.control, .option, .command], at: 0.02),
                       .flags(.control, at: 0.03), .flags([], at: 0.04)], false,
                      "command cancels the tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .keyDown(KeyCode.escape, at: 0.02), .keyUp(KeyCode.escape, at: 0.03),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], false,
                      "Esc during the gesture cancels the tap")
        try expectTap([.flags(.control, at: 0), .flags([.control, .option], at: 0.01),
                       .flags(.control, at: 0.02), .flags([.control, .option], at: 0.03),
                       .flags(.control, at: 0.04), .flags([], at: 0.05)], true,
                      "re-pressing the released modifier still completes a tap")

        // Two clean taps in a row both fire.
        var detector = ControlOptionTapDetector()
        var taps = 0
        for time in [0.0, 1.0] {
            for event in tapEvents(at: time) where detector.handle(event) {
                taps += 1
            }
        }
        try expect(taps == 2, "expected two taps, got \(taps)")

        // A cancelled shortcut does not leave the detector stuck.
        var recovered = ControlOptionTapDetector()
        for event in [
            KeyInputEvent.flags(.control, at: 0),
            .flags([.control, .option], at: 0.01),
            .keyDown(8, at: 0.02),
            .flags(.control, at: 0.03),
            .flags([], at: 0.04),
        ] {
            _ = recovered.handle(event)
        }
        var fired = false
        for event in tapEvents(at: 1.0) where recovered.handle(event) {
            fired = true
        }
        try expect(fired, "detector did not recover after a cancelled shortcut")
    }

    private static func expectTap(
        _ events: [KeyInputEvent],
        _ expected: Bool,
        _ message: String
    ) throws {
        var detector = ControlOptionTapDetector()
        var fired = false
        for event in events where detector.handle(event) {
            fired = true
        }
        try expect(fired == expected, "\(message): expected \(expected), got \(fired)")
    }

    private static func tapEvents(at time: TimeInterval) -> [KeyInputEvent] {
        [
            .flags(.control, at: time),
            .flags([.control, .option], at: time + 0.01),
            .flags(.control, at: time + 0.02),
            .flags([], at: time + 0.03),
        ]
    }

    // MARK: Esc Esc

    private static func checkEscapeEscape() throws {
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyUp(KeyCode.escape, at: 0.05),
            .keyDown(KeyCode.escape, at: 0.2),
        ], true, "two Esc presses with a key up between them")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyDown(KeyCode.escape, at: 0.5),
        ], true, "second Esc exactly at the window edge")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyDown(KeyCode.escape, at: 0.501),
        ], false, "second Esc just outside the window")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyDown(8, at: 0.1),
            .keyDown(KeyCode.escape, at: 0.2),
        ], false, "another key between the Esc presses")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyDown(KeyCode.escape, at: 0.1),
            .keyDown(KeyCode.escape, at: 0.2),
        ], true, "three quick Esc presses fire once")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyDown(KeyCode.escape, isRepeat: true, at: 0.1),
            .keyDown(KeyCode.escape, at: 0.2),
        ], true, "a key repeat does not count as the second Esc")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .flags(.shift, at: 0.1),
            .flags([], at: 0.15),
            .keyDown(KeyCode.escape, at: 0.2),
        ], true, "a modifier change does not reset the Esc token")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .flags(.option, at: 0.1),
            .keyDown(KeyCode.escape, at: 0.2),
        ], false, "a modified Esc is not a plain Esc")
        try expectDouble([
            .keyDown(KeyCode.escape, at: 0),
            .keyUp(8, at: 0.1),
            .keyDown(KeyCode.escape, at: 0.2),
        ], true, "a key up does not reset the Esc token")

        var detector = EscapeEscapeDetector(window: 0.5)
        var fires = 0
        for event in [
            KeyInputEvent.keyDown(KeyCode.escape, at: 0),
            .keyDown(KeyCode.escape, at: 0.1),
            .keyDown(KeyCode.escape, at: 0.2),
        ] where detector.handle(event) {
            fires += 1
        }
        try expect(fires == 1, "three quick Esc presses should fire once, got \(fires)")

        var slow = EscapeEscapeDetector(window: 0.5)
        try expect(!slow.handle(.keyDown(KeyCode.escape, at: 0)), "first Esc")
        try expect(!slow.handle(.keyDown(KeyCode.escape, at: 0.6)), "late Esc starts a new token")
        try expect(slow.handle(.keyDown(KeyCode.escape, at: 1.0)), "second Esc within window")

        var custom = EscapeEscapeDetector(window: 0.2)
        try expect(!custom.handle(.keyDown(KeyCode.escape, at: 0)), "first Esc")
        try expect(custom.handle(.keyDown(KeyCode.escape, at: 0.2)), "custom window edge")
    }

    private static func expectDouble(
        _ events: [KeyInputEvent],
        _ expected: Bool,
        _ message: String
    ) throws {
        var detector = EscapeEscapeDetector()
        var fired = false
        for event in events where detector.handle(event) {
            fired = true
        }
        try expect(fired == expected, "\(message): expected \(expected), got \(fired)")
    }

    // MARK: Router

    private static func checkKeyRouter() throws {
        var router = SessionKeyRouter()
        var time: TimeInterval = 0

        try expect(feedTap(&router, at: &time) == .start, "tap starts an idle session")
        try expect(router.isActive, "router is active after start")
        try expect(feedTap(&router, at: &time) == .muteToggle, "tap during a session mutes")
        try expect(router.isActive, "mute keeps the session active")

        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == nil,
                   "single Esc has no session action")
        try expect(router.isActive, "single Esc keeps the session active")
        time += 1
        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == nil,
                   "Esc after the window has no session action")
        time += 0.1
        try expect(router.handle(.keyDown(8, at: time)) == nil, "other key")
        time += 0.1
        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == nil,
                   "Esc, other key, Esc has no session action")

        time += 1
        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == nil, "first Esc")
        time += 0.1
        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == .stop,
                   "Esc Esc stops the session")
        try expect(!router.isActive, "router is inactive after stop")

        time += 1
        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == nil, "first Esc while idle")
        time += 0.1
        try expect(router.handle(.keyDown(KeyCode.escape, at: time)) == nil,
                   "Esc Esc while idle has no action")

        try expect(feedTap(&router, at: &time) == .start, "tap starts again after stop")
        try expect(feedShortcut(&router, at: &time) == nil, "⌃⌥C is not a session action")
        try expect(router.isActive, "shortcut keeps the session active")

        router.sessionDidStop()
        try expect(!router.isActive, "sessionDidStop syncs the router")
        router.sessionDidStart()
        try expect(router.isActive, "sessionDidStart syncs the router")
        try expect(feedTap(&router, at: &time) == .muteToggle,
                   "tap mutes after a menu-started session")
    }

    private static func feedTap(
        _ router: inout SessionKeyRouter,
        at time: inout TimeInterval
    ) -> SessionKeyAction? {
        var action: SessionKeyAction?
        for event in tapEvents(at: time) {
            if let next = router.handle(event) {
                action = next
            }
        }
        time += 1
        return action
    }

    private static func feedShortcut(
        _ router: inout SessionKeyRouter,
        at time: inout TimeInterval
    ) -> SessionKeyAction? {
        var action: SessionKeyAction?
        for event in [
            KeyInputEvent.flags(.control, at: time),
            .flags([.control, .option], at: time + 0.01),
            .keyDown(8, at: time + 0.02),
            .keyUp(8, at: time + 0.03),
            .flags(.control, at: time + 0.04),
            .flags([], at: time + 0.05),
        ] {
            if let next = router.handle(event) {
                action = next
            }
        }
        time += 1
        return action
    }

    // MARK: Timeout

    private static func checkTimeout() throws {
        var timeout = SessionTimeout(duration: 300)
        try expect(!timeout.isActive, "timeout starts inactive")
        try expect(!timeout.isExpired(at: 1000), "inactive timeout never expires")
        try expect(timeout.deadline() == nil, "inactive timeout has no deadline")
        try expect(timeout.remaining(at: 1000) == nil, "inactive timeout has no remaining time")

        timeout.start(at: 100)
        try expect(timeout.isActive, "timeout is active after start")
        try expect(timeout.deadline() == 400, "deadline is start plus duration")
        try expect(timeout.remaining(at: 100) == 300, "full duration remains at start")
        try expect(!timeout.isExpired(at: 399.9), "not expired before the deadline")
        try expect(timeout.isExpired(at: 400), "expired at the deadline")
        try expect(timeout.isExpired(at: 401), "expired after the deadline")
        try expect(timeout.remaining(at: 500) == 0, "remaining clamps at zero")

        timeout.noteSpeech(at: 250)
        try expect(timeout.deadline() == 550, "speech moves the deadline")
        try expect(!timeout.isExpired(at: 549), "speech resets the timeout")
        try expect(timeout.isExpired(at: 550), "expires after the new deadline")

        timeout.stop()
        try expect(!timeout.isActive, "timeout is inactive after stop")
        try expect(!timeout.isExpired(at: 1000), "stopped timeout never expires")
        timeout.noteSpeech(at: 2000)
        try expect(timeout.lastSpeech == 250, "speech after stop is ignored")

        timeout.start(at: 3000)
        try expect(timeout.lastSpeech == 3000, "restart resets the last speech time")
        try expect(!timeout.isExpired(at: 3299), "restarted timeout waits full duration")
        try expect(timeout.isExpired(at: 3300), "restarted timeout expires")

        var off = SessionTimeout(duration: 0)
        off.start(at: 0)
        try expect(off.isActive, "zero timeout still tracks the session")
        try expect(!off.isEnabled, "zero timeout is off")
        try expect(off.deadline() == nil, "zero timeout has no deadline")
        try expect(!off.isExpired(at: 100_000), "zero timeout never expires")
        try expect(off.remaining(at: 100_000) == nil, "zero timeout has no remaining time")

        var negative = SessionTimeout(duration: -5)
        negative.start(at: 0)
        try expect(!negative.isExpired(at: 100_000), "negative timeout never expires")
    }

    private static func checkTimeoutTimer() async throws {
        let suite = "flash-session-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not open test defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        SettingsKeys.sessionTimeout.write(1, to: defaults)

        let monitor = SessionKeyMonitor(installMonitors: false, defaults: defaults)
        let fired = Flag()
        monitor.onTimeout = { fired.value = true }

        monitor.sessionDidStart()
        try await waitUntil("timeout did not fire") { fired.value }
        try expect(fired.value, "timeout should fire after one second")

        // Speech resets the timer: 0.5 s in, then another 0.7 s must not fire.
        fired.value = false
        monitor.sessionDidStart()
        try await Task.sleep(for: .milliseconds(500))
        monitor.noteSpeech()
        try await Task.sleep(for: .milliseconds(700))
        try expect(!fired.value, "speech should reset the timeout")
        try await waitUntil("timeout did not fire after speech") { fired.value }

        // Stopping the session cancels the timer.
        fired.value = false
        monitor.sessionDidStart()
        monitor.sessionDidStop()
        try await Task.sleep(for: .milliseconds(1200))
        try expect(!fired.value, "stopped session should not time out")
    }

    private static func waitUntil(
        _ message: String,
        timeout: Duration = .seconds(3),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure(message)
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition {
            throw CheckFailure(message())
        }
    }
}

@MainActor
private final class Flag {
    var value = false
}

@MainActor
private final class TrustValue {
    var value = false
}

@MainActor
private final class FakeKeyMonitors: KeyMonitorInstalling {
    private(set) var installs = 0
    private(set) var removes = 0
    private var handler: (@MainActor (KeyInputEvent) -> Void)?

    func install(_ handler: @escaping @MainActor (KeyInputEvent) -> Void) {
        installs += 1
        self.handler = handler
    }

    func remove() {
        removes += 1
        handler = nil
    }

    func send(_ event: KeyInputEvent) {
        handler?(event)
    }
}
