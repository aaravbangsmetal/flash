import AppKit
import CoreBridge
import Design
import Foundation
import Notch
import Observation
import Onboarding
import Overlay
import Session
import Settings
import Shared
import Tools
import Voice

/// The coordinator's main-actor event handler, boxed so a core factory can
/// hand it to `CoreClient`'s escaping callback.
@MainActor
public final class CoreEventHandler {
    private let body: @MainActor @Sendable (CoreEvent) -> Void

    public init(_ body: @escaping @MainActor @Sendable (CoreEvent) -> Void) {
        self.body = body
    }

    public func callAsFunction(_ event: CoreEvent) {
        body(event)
    }
}

/// Builds the core bridge the coordinator drives. The app uses the real C ABI
/// client; the checks inject one that also records the core's events.
public typealias CoreClientFactory = @MainActor @Sendable (CoreEventHandler) -> CoreClient

/// A Settings section the app should bring forward, such as Brains when no
/// model is set up. `generation` changes on every request so asking twice for
/// the same section still switches to it.
public struct SettingsRequest: Equatable, Sendable {
    public let section: SettingsSection
    public let generation: Int

    public init(section: SettingsSection, generation: Int) {
        self.section = section
        self.generation = generation
    }
}

/// Routes core events to the presenters, voice and tools, and user input back
/// to the core. The default initialiser wires the real modules; the designated
/// initialiser takes each module as a parameter so a host can swap one out.
@MainActor
@Observable
public final class AppCoordinator {
    public private(set) var coreVersion: String
    public private(set) var state: SessionState = .idle
    public private(set) var steps: [NotchStep] = []
    public private(set) var answer = ""
    public private(set) var isMuted = false
    public private(set) var lastErrorCode: ErrorCode?
    public private(set) var settingsRequest: SettingsRequest?

    @ObservationIgnored private var core: CoreClient?
    @ObservationIgnored private let notch: any NotchPresenting
    @ObservationIgnored private let overlay: any OverlayPresenting
    @ObservationIgnored private let sessionKeys: any SessionControlling
    @ObservationIgnored private let typedInput: (any TypedInputMonitoring)?
    @ObservationIgnored private let voice: any InterruptibleVoiceIO
    @ObservationIgnored private let tools: ToolRegistry
    @ObservationIgnored private let brain: any BrainSettingsProviding
    @ObservationIgnored private let permissions: any PermissionService
    @ObservationIgnored private let reduceMotion: @MainActor () -> Bool
    @ObservationIgnored private var revealTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    /// Bumped on every start and stop, so a permission check from an earlier
    /// session can't start the mic in a later one.
    @ObservationIgnored private var sessionGeneration = 0
    /// Microphone, Speech Recognition and Accessibility were all granted for
    /// this session; until then the mic stays off.
    @ObservationIgnored private var permissionsReady = false
    /// True from `startSession` until the session stops or the core goes idle,
    /// so typed text only reaches the core during an active session.
    @ObservationIgnored private var isSessionOpen = false
    /// A one-line message the notch shows instead of silence, such as a
    /// missing permission. It holds the card until the core moves on.
    @ObservationIgnored private var notice: String?
    @ObservationIgnored private var levels = VoiceLevels.silent
    @ObservationIgnored private var turnStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var settingsGeneration = 0
    @ObservationIgnored private var routeTitle = ""

    public convenience init() {
        let overlay = OverlayPresenter()
        let elementStore = ElementStore()
        overlay.resolveElement = { reference in elementStore.center(for: reference) }
        let notch = NotchPresenter()
        notch.resolveElement = { reference in elementStore.center(for: reference) }
        let tools = ToolRegistry()
        FlashTools.registerAll(in: tools, overlay: overlay, elementStore: elementStore)
        self.init(
            notch: notch,
            overlay: overlay,
            sessionKeys: SessionKeyMonitor(),
            typedInput: TypedInputMonitor(),
            voice: VoiceController(),
            tools: tools,
            brain: BrainSettings(),
            permissions: SystemPermissionService(),
            coreFactory: { handler in CoreClient { event in handler(event) } }
        )
    }

    /// Designated initialiser: every module arrives here, so a host can build
    /// the coordinator with its own presenters, voice, tools or core client.
    public init(
        notch: any NotchPresenting,
        overlay: any OverlayPresenting,
        sessionKeys: any SessionControlling,
        typedInput: (any TypedInputMonitoring)? = nil,
        voice: any InterruptibleVoiceIO,
        tools: ToolRegistry,
        brain: any BrainSettingsProviding,
        permissions: any PermissionService,
        coreFactory: @escaping CoreClientFactory,
        reduceMotion: @escaping @MainActor () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    ) {
        self.notch = notch
        self.overlay = overlay
        self.sessionKeys = sessionKeys
        self.typedInput = typedInput
        self.voice = voice
        self.reduceMotion = reduceMotion
        self.tools = tools
        self.brain = brain
        self.permissions = permissions
        self.coreVersion = CoreClient.version
        FlashLog.app.info(
            "launch core=\(CoreClient.version, privacy: .public) protocol=\(CoreProtocol.version, privacy: .public)"
        )

        let handler = CoreEventHandler { [weak self] event in
            self?.handle(event)
        }
        let core = coreFactory(handler)
        self.core = core
        wireHandlers()
        core.hello(tools: tools.names)
        sendConfig()
    }

    public func startSession() {
        revealTask?.cancel()
        revealTask = nil
        clearTurn()
        notch.request = ""
        notch.route = routeTitle
        notch.voiceLevel = nil
        isMuted = false
        lastErrorCode = nil
        notice = nil
        levels = .silent
        sessionGeneration += 1
        permissionsReady = false
        isSessionOpen = true
        FlashLog.session.info("session start generation=\(self.sessionGeneration, privacy: .public)")
        sessionKeys.sessionDidStart()
        core?.sessionStart()
        typedInput?.start()
        showCursor()
        permissionTask?.cancel()
        let generation = sessionGeneration
        permissionTask = Task { [weak self] in
            await self?.preparePermissions(generation: generation)
        }
    }

    public func stopSession(_ reason: StopReason) {
        FlashLog.session.info("session stop reason=\(reason.rawValue, privacy: .public)")
        isSessionOpen = false
        revealTask?.cancel()
        revealTask = nil
        endPermissionCheck()
        isMuted = false
        sessionKeys.sessionDidStop()
        typedInput?.stop()
        voice.stop()
        voice.interrupt()
        endOfSession()
        core?.sessionStop(reason)
    }

    /// Call after Settings changes the brain or a behaviour setting.
    public func configChanged() {
        sendConfig()
    }

    /// Plays the notch's first-launch reveal once, while no session is running.
    public func revealNotch() {
        guard state == .idle, notch.state == .idle else { return }
        let plan = NotchRevealPlan(reduceMotion: reduceMotion())
        notch.state = .listening
        revealTask?.cancel()
        revealTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(plan.duration))
            guard !Task.isCancelled, let self, self.state == .idle else { return }
            self.notch.state = .idle
        }
    }

    // MARK: Permissions

    /// Asks for what a session needs in order (Microphone, Speech
    /// Recognition, Accessibility), re-reading the real state after each
    /// prompt. A missing permission is named in the notch and re-checked once
    /// a second, so the session carries on by itself once it is granted.
    private func preparePermissions(generation: Int) async {
        var requested: Set<PermissionKind> = []
        var reported: PermissionKind?
        while !Task.isCancelled, generation == sessionGeneration {
            let snapshot = permissions.current()
            switch SessionPermissions.next(in: snapshot, requested: requested) {
            case .ready:
                if reported != nil {
                    FlashLog.permissions.info("session permissions granted")
                    clearNotice()
                }
                permissionsReady = true
                if state == .listening, !isMuted {
                    voice.start()
                }
                return
            case .request(let kind):
                requested.insert(kind)
                await permissions.request(kind)
                if kind == .accessibility {
                    sessionKeys.accessibilityMayHaveChanged()
                }
            case .missing(let kind):
                if reported != kind {
                    reported = kind
                    FlashLog.permissions.error(
                        "session blocked code=permission_missing kind=\(kind.rawValue, privacy: .public)"
                    )
                    showNotice(SessionPermissions.notice(for: kind))
                    // Right after its own prompt, macOS's Accessibility alert
                    // already offers System Settings; otherwise open
                    // Settings › Permissions, whose row opens the right page.
                    if !requested.contains(kind) {
                        requestSettings(.permissions)
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func endPermissionCheck() {
        permissionTask?.cancel()
        permissionTask = nil
        sessionGeneration += 1
        permissionsReady = false
    }

    /// Shows a one-line message in the notch's answer card.
    private func showNotice(_ text: String) {
        notice = text
        notch.steps = []
        notch.answer = text
        notch.voiceLevel = nil
        notch.state = .speaking
    }

    private func clearNotice() {
        guard notice != nil else { return }
        notice = nil
        notch.answer = answer
        notch.steps = steps
        notch.state = state
    }

    private func handleVoiceStatus(_ status: VoiceStatus) {
        guard state != .idle else { return }
        switch status {
        case .preparingSpeech:
            showNotice("Getting speech recognition ready. This happens once.")
        case .listening:
            clearNotice()
        case .failed(let failure):
            showNotice(failure.notice)
            if failure.isPermission {
                requestSettings(.permissions)
            }
        }
    }

    /// Publishes one level sample. The notch adds a bar to its history on
    /// every write, so this is called once per Voice tick (about 30 Hz);
    /// state changes only clear it (`clearing`), never add a sample.
    private func updateVoiceLevel(clearing: Bool = false) {
        let level = notice == nil ? levels.notchLevel(for: state, muted: isMuted) : nil
        if level == nil, notch.voiceLevel == nil { return }
        if clearing, level != nil { return }
        notch.voiceLevel = level
    }

    private func wireHandlers() {
        sessionKeys.onStart = { [weak self] in self?.startSession() }
        sessionKeys.onStop = { [weak self] in self?.stopSession(.escape) }
        sessionKeys.onMuteToggle = { [weak self] in self?.toggleMute() }
        sessionKeys.onTimeout = { [weak self] in self?.stopSession(.timeout) }
        voice.onPartial = { [weak self] text in
            guard let self, self.state != .idle else { return }
            self.sendPartial(text, clearsWhenEmpty: false)
        }
        voice.onFinal = { [weak self] text in
            guard let self, self.state != .idle else { return }
            self.sendFinal(text, source: "voice")
        }
        typedInput?.onPartial = { [weak self] text in
            guard let self, self.isSessionOpen else { return }
            self.sendPartial(text, clearsWhenEmpty: true)
        }
        typedInput?.onFinal = { [weak self] text in
            guard let self, self.isSessionOpen else { return }
            self.sendFinal(text, source: "typed")
        }
        voice.onInterrupt = { [weak self] in
            guard let self, self.state != .idle else { return }
            self.core?.userInterrupt()
        }
        voice.onLevels = { [weak self] levels in
            guard let self else { return }
            self.levels = levels
            self.updateVoiceLevel()
        }
        voice.onStatus = { [weak self] status in
            self?.handleVoiceStatus(status)
        }
        notch.onStop = { [weak self] in self?.stopSession(.escape) }
    }

    private func showRequest(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        notch.request = trimmed
    }

    /// A partial from speech or typing: show it and let the core warm early.
    /// Typed input clears the line when the user deletes every character.
    private func sendPartial(_ text: String, clearsWhenEmpty: Bool) {
        sessionKeys.noteSpeech()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clearsWhenEmpty {
            notch.request = trimmed
        } else {
            showRequest(text)
        }
        core?.userPartial(text)
    }

    /// A finished turn from speech or typing. The typed text itself is never
    /// logged (AGENTS.md rule 6); only the source code is.
    private func sendFinal(_ text: String, source: String) {
        sessionKeys.noteSpeech()
        showRequest(text)
        clearTurn()
        turnStartedAt = .now
        FlashLog.session.info("user.final sent source=\(source, privacy: .public)")
        core?.userFinal(text)
    }

    /// Drops the previous turn's card content when a new request starts.
    private func clearTurn() {
        steps = []
        notch.steps = []
        answer = ""
        notch.answer = ""
    }

    private func showCursor() {
        guard let pointer = ScreenGeometry.pointerLocation() else { return }
        overlay.point(at: .point(pointer), label: nil)
    }

    private func toggleMute() {
        // Mute is app-side: the protocol has no mute message, so the core keeps
        // the session going and Voice stops feeding it.
        isMuted.toggle()
        FlashLog.session.info("mute=\(self.isMuted, privacy: .public)")
        if isMuted {
            voice.stop()
            notch.voiceLevel = nil
        } else if state != .idle, permissionsReady {
            voice.start()
        }
    }

    private func sendConfig() {
        let current = brain.currentBrain()
        core?.config(brain: current, settings: brain.currentSettings())
        routeTitle = current.map { BrainKindLabels.title(for: $0.kind) } ?? ""
        notch.route = routeTitle
    }

    private func endOfSession() {
        overlay.hide()
        notch.voiceLevel = nil
        FlashTools.cleanUpTemporaryFiles()
    }

    private func requestSettings(_ section: SettingsSection) {
        settingsGeneration += 1
        settingsRequest = SettingsRequest(section: section, generation: settingsGeneration)
    }

    private func handle(_ event: CoreEvent) {
        switch event {
        case .hello(let protocolVersion, let version):
            if protocolVersion == CoreProtocol.version, !version.isEmpty {
                coreVersion = version
            }
            if protocolVersion != CoreProtocol.version {
                FlashLog.core.error(
                    "core hello code=protocol_mismatch protocol=\(protocolVersion, privacy: .public)"
                )
            }
        case .state(let newState):
            let previous = state
            state = newState
            if previous != newState {
                logState(from: previous, to: newState)
            }
            // A notice holds the card while the core waits for the user; any
            // other state means the session has moved on.
            if notice != nil, newState != .listening {
                notice = nil
            }
            if notice == nil {
                notch.state = newState
            }
            // A new turn drops the previous card content. `user.final` clears it
            // in the voice handler; these transitions cover turns that did not
            // arrive through voice.
            if newState == .thinking || (previous == .listening && newState == .acting) {
                clearTurn()
            }
            updateVoiceLevel(clearing: true)
            switch newState {
            case .listening:
                if isMuted {
                    voice.stop()
                } else if permissionsReady {
                    voice.start()
                }
            case .idle:
                endPermissionCheck()
                isSessionOpen = false
                notice = nil
                isMuted = false
                clearTurn()
                sessionKeys.sessionDidStop()
                typedInput?.stop()
                voice.stop()
                voice.interrupt()
                endOfSession()
            case .thinking, .acting, .speaking:
                break
            }
        case .step(let id, let label, let status):
            if let index = steps.firstIndex(where: { $0.id == id }) {
                steps[index].label = label
                steps[index].status = status
            } else {
                steps.append(NotchStep(id: id, label: label, status: status))
            }
            notch.steps = steps
        case .toolCall(let id, let name, let args):
            Task { [weak self] in
                guard let self else { return }
                let started = ContinuousClock.now
                let result = await self.tools.run(name: name, args: args)
                let ms = FlashLog.milliseconds(since: started)
                if result.ok {
                    FlashLog.tools.info(
                        "tool id=\(id, privacy: .public) name=\(name, privacy: .public) ok ms=\(ms, privacy: .public)"
                    )
                } else {
                    FlashLog.tools.error(
                        "tool id=\(id, privacy: .public) name=\(name, privacy: .public) code=\(result.error ?? "none", privacy: .public) ms=\(ms, privacy: .public)"
                    )
                }
                guard self.state != .idle else { return }
                self.core?.toolResult(
                    id: id,
                    ok: result.ok,
                    output: result.output,
                    error: result.error
                )
            }
        case .say(let text, let done):
            if !text.isEmpty {
                answer += text
                notch.answer = answer
                if SettingsKeys.speakAnswers.read(), SettingsKeys.answerWith.read() != .screen {
                    voice.speak(text)
                }
            }
            if done {
                voice.finishSpeaking()
            }
        case .audio:
            // P2.1: live engines play PCM audio through Voice.
            break
        case .brainModels, .speechTranscript, .speechAudio:
            // Answers to the caller that asked (Settings, Voice; P2.8).
            break
        case .confirm(let id, let text, let target):
            Task { [weak self] in
                guard let self else { return }
                let allow = await self.notch.confirm(id: id, text: text, target: target)
                guard self.state != .idle else { return }
                self.core?.confirmResult(id: id, allow: allow)
            }
        case .error(let code, _):
            FlashLog.core.error("core error code=\(code.rawValue, privacy: .public)")
            lastErrorCode = code
            switch code {
            case .noBrain:
                requestSettings(.brains)
            case .permissionMissing:
                requestSettings(.permissions)
            default:
                break
            }
        case .unknown:
            FlashLog.core.error("core event code=unknown")
        }
    }

    private func logState(from previous: SessionState, to next: SessionState) {
        if let start = turnStartedAt, previous == .listening || previous == .thinking {
            FlashLog.session.info(
                "state \(previous.rawValue, privacy: .public)->\(next.rawValue, privacy: .public) since_final_ms=\(FlashLog.milliseconds(since: start), privacy: .public)"
            )
        } else {
            FlashLog.session.info(
                "state \(previous.rawValue, privacy: .public)->\(next.rawValue, privacy: .public)"
            )
        }
        if next == .speaking || next == .idle {
            turnStartedAt = nil
        }
    }
}
