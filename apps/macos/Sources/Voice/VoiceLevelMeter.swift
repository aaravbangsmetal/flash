import Foundation
import Shared

/// Turns measured audio into the notch's 0...1 voice level.
///
/// RMS is converted to dBFS and mapped linearly between a noise floor and a
/// ceiling, because loudness is heard on a log scale: a linear RMS level
/// leaves normal speech near the bottom of the bars. Everything here is
/// deterministic; there is no randomness anywhere in the level path.
public enum VoiceLevelMeter {
    /// Below this, the room and the mic's self-noise read as silence.
    public static let floorDBFS: Double = -50
    /// Raised speech close to the mic reaches this; anything louder is full.
    public static let ceilingDBFS: Double = -10
    /// What `dbfs(rms:)` returns for digital silence instead of -infinity.
    public static let silenceDBFS: Double = -160

    public static func dbfs(rms: Double) -> Double {
        guard rms.isFinite, rms > 0 else { return silenceDBFS }
        return max(silenceDBFS, 20 * log10(rms))
    }

    /// 0 at or below `floor`, 1 at or above `ceiling`, linear in dB between.
    public static func normalized(
        dbfs: Double,
        floor: Double = floorDBFS,
        ceiling: Double = ceilingDBFS
    ) -> Double {
        guard dbfs.isFinite, ceiling > floor else { return 0 }
        return min(1, max(0, (dbfs - floor) / (ceiling - floor)))
    }

    public static func level(rms: Double) -> Double {
        normalized(dbfs: dbfs(rms: rms))
    }

    public static func level(rms: Float) -> Double {
        level(rms: Double(rms))
    }
}

/// A fast-attack, slower-release follower, so the bars jump with a syllable
/// and fall back smoothly instead of flickering between windows.
public struct LevelEnvelope: Sendable, Equatable {
    public let attack: TimeInterval
    public let release: TimeInterval
    public private(set) var value: Double = 0

    /// 15 ms attack follows a syllable's onset within one 20 ms window; 200 ms
    /// release keeps the bars from dropping between words.
    public init(attack: TimeInterval = 0.015, release: TimeInterval = 0.2) {
        self.attack = max(0, attack)
        self.release = max(0, release)
    }

    /// Moves toward `target` over `duration` seconds and returns the new value.
    @discardableResult
    public mutating func process(_ target: Double, duration: TimeInterval) -> Double {
        let clamped = min(1, max(0, target.isFinite ? target : 0))
        let tau = clamped > value ? attack : release
        guard duration > 0 else { return value }
        if tau <= 0 {
            value = clamped
        } else {
            let coefficient = 1 - exp(-duration / tau)
            value += (clamped - value) * coefficient
        }
        return value
    }

    public mutating func reset() {
        value = 0
    }
}

/// Re-times measured windows into a steady stream for the notch.
///
/// Audio taps deliver 100 ms or more of audio at a time, so publishing the
/// newest window would step the bars at 10 Hz. This queues the windows and
/// plays them back at wall-clock speed on each tick (about 30 Hz), through
/// the envelope. The queue is capped so the level never lags the audio by more
/// than `maximumLag`.
public struct VoiceLevelTimeline: Sendable {
    public let windowDuration: TimeInterval
    public let maximumLag: TimeInterval
    private var pending: [Double] = []
    private var carry: TimeInterval = 0
    public private(set) var envelope: LevelEnvelope

    public init(
        windowDuration: TimeInterval = 0.02,
        maximumLag: TimeInterval = 0.3,
        envelope: LevelEnvelope = LevelEnvelope()
    ) {
        self.windowDuration = max(0.001, windowDuration)
        self.maximumLag = max(self.windowDuration, maximumLag)
        self.envelope = envelope
    }

    public var level: Double { envelope.value }
    public var queuedDuration: TimeInterval { Double(pending.count) * windowDuration }

    /// Adds measured 0...1 window levels, oldest first.
    public mutating func push(_ levels: [Double]) {
        pending.append(contentsOf: levels)
        let limit = Int((maximumLag / windowDuration).rounded(.down))
        if pending.count > limit {
            pending.removeFirst(pending.count - limit)
        }
    }

    /// Plays back `elapsed` seconds of queued windows and returns the level.
    /// With nothing queued it holds: the next tap buffer is on its way.
    public mutating func tick(elapsed: TimeInterval) -> Double {
        guard elapsed > 0 else { return level }
        guard !pending.isEmpty else {
            carry = 0
            return level
        }
        carry += elapsed
        var consumed = 0
        // The epsilon keeps rounding in the running sum from holding a
        // window back a whole tick.
        while carry + 1e-9 >= windowDuration, consumed < pending.count {
            envelope.process(pending[consumed], duration: windowDuration)
            carry -= windowDuration
            consumed += 1
        }
        pending.removeFirst(consumed)
        if pending.isEmpty {
            carry = 0
        }
        return level
    }

    public mutating func reset() {
        pending.removeAll()
        carry = 0
        envelope.reset()
    }
}

/// The two measured levels Voice publishes on every tick. nil means that
/// source has no audio right now.
public struct VoiceLevels: Equatable, Sendable {
    /// The user's voice from the mic, while listening.
    public var user: Double?
    /// Flash's own speech, measured from the samples it plays.
    public var flash: Double?

    public init(user: Double? = nil, flash: Double? = nil) {
        self.user = user
        self.flash = flash
    }

    public static let silent = VoiceLevels()
}

public extension VoiceLevels {
    /// What the notch draws for a state: the user's voice while listening,
    /// Flash's own voice while speaking, and nil (no audio) otherwise or while
    /// the mic is muted.
    func notchLevel(for state: SessionState, muted: Bool) -> Double? {
        switch state {
        case .listening:
            muted ? nil : user
        case .speaking:
            flash
        case .idle, .thinking, .acting:
            nil
        }
    }
}

/// Picks the transcriber's locale: the user's current locale, then each of
/// their preferred languages, in order. It never falls back to an arbitrary
/// supported locale, because transcribing in a language the user doesn't
/// speak produces confident nonsense instead of a clear error.
public enum TranscriberLocale {
    public static func candidates(
        current: Locale = .current,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> [Locale] {
        var seen = Set<String>()
        var result: [Locale] = []
        for locale in [current] + preferredLanguages.map(Locale.init(identifier:)) {
            if seen.insert(locale.identifier).inserted {
                result.append(locale)
            }
        }
        return result
    }

    public static func pick(
        from candidates: [Locale],
        supported: @Sendable (Locale) async -> Locale?
    ) async -> Locale? {
        for candidate in candidates {
            if let match = await supported(candidate) {
                return match
            }
        }
        return nil
    }
}
