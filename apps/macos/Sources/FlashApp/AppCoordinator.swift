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
    public private(set) var isSessionOpen = false
    public private(set) var isTypingToFlash = false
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
    /// VoiceOver announcements for state changes, steps, answers, notices,
    /// confirmations and mute. Injected so a host can substitute the poster.
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private var announcements = NotchAnnouncementTracker()
    @ObservationIgnored private var revealTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    /// Bumped on every start and stop, so a permission check from an earlier
    /// session can't start the mic in a later one.
    @ObservationIgnored private var sessionGeneration = 0
    /// Microphone, Speech Recognition and Accessibility were all granted for
    /// this session; until then the mic stays off.
    @ObservationIgnored private var permissionsReady = false
    /// A one-line message the notch shows instead of silence, such as a
    /// missing permission. It holds the card until the core moves on.
    @ObservationIgnored private var notice: String?
    @ObservationIgnored private var levels = VoiceLevels.silent
    @ObservationIgnored private var turnStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var settingsGeneration = 0
    @ObservationIgnored private var routeTitle = ""
    @ObservationIgnored private var brainKind: BrainKind?
    @ObservationIgnored private var speechRouter: CoreSpeechRouter?
    @ObservationIgnored private let frameSource: (any LiveFrameCapturing)?
    @ObservationIgnored private let userActivity: any UserActivityMonitoring
    @ObservationIgnored private let controlMode: @MainActor () -> ControlMode
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var frameFailures = 0
    /// Set once the core asks for a takeover-only tool this run; cleared when
    /// acting ends or the session stops.
    @ObservationIgnored private var takeoverToolRequested = false
    @ObservationIgnored private var isMonitoringTakeover = false
    @ObservationIgnored private var screenCaptureRequested = false
    /// A live engine reports `listening` as soon as its response ends, while
    /// its audio is still playing. Hold that state until the voice finishes.
    @ObservationIgnored private var deferredListening = false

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
            coreFactory: { handler in CoreClient { event in handler(event) } },
            frameSource: SystemLiveFrameSource()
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
        },
        frameSource: (any LiveFrameCapturing)? = nil,
        userActivity: (any UserActivityMonitoring)? = nil,
        controlMode: @escaping @MainActor () -> ControlMode = {
            SettingsKeys.controlMode.read()
        },
        announce: @escaping @MainActor (String) -> Void = { VoiceOverAnnouncer.post($0) }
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
        self.frameSource = frameSource
        self.userActivity = userActivity
            ?? UserActivityMonitor(syntheticMarker: InputEventFactory.syntheticMarker)
        self.controlMode = controlMode
        self.announce = announce
        self.coreVersion = CoreClient.version
        FlashLog.app.info(
            "launch core=\(CoreClient.version, privacy: .public) protocol=\(CoreProtocol.version, privacy: .public)"
        )

        let handler = CoreEventHandler { [weak self] event in
            self?.handle(event)
        }
        let core = coreFactory(handler)
        self.core = core
        let router = CoreSpeechRouter(
            sendTranscribe: { [weak self] id, pcm16, rate, language in
                self?.core?.speechTranscribe(id: id, pcm16: pcm16, rate: rate, language: language) ?? false
            },
            sendSynthesize: { [weak self] id, text, voice in
                self?.core?.speechSynthesize(id: id, text: text, voice: voice) ?? false
            }
        )
        self.speechRouter = router
        (voice as? any SpeechRoutingHost)?.speechRouter = router
        if let live = voice as? any LiveAudioVoiceIO {
            live.onAudioChunk = { [weak self] data, rate in
                guard let self, self.isSessionOpen, self.state != .idle else { return }
                self.core?.userAudio(pcm16: data, rate: rate)
            }
        }
        wireHandlers()
        core.hello(tools: tools.names)
        sendConfig()
    }

    public func startSession() {
        ScreenStreamKeeper.shared.start()
        revealTask?.cancel()
        revealTask = nil
        clearTurn()
        announcements.resetSteps()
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
        takeoverToolRequested = false
        FlashLog.session.info("session start generation=\(self.sessionGeneration, privacy: .public)")
        sessionKeys.sessionDidStart()
        core?.sessionStart()
        showCursor()
        updateTakeoverMonitoring()
        permissionTask?.cancel()
        let generation = sessionGeneration
        permissionTask = Task { [weak self] in
            await self?.preparePermissions(generation: generation)
        }
    }

    /// Starts the optional global keyboard capture. Typing stays in the
    /// frontmost app during a normal session; the user explicitly asks for
    /// this from the menu bar, and Return hands the keyboard back.
    public func beginTypedInput() {
        guard isSessionOpen, !isTypingToFlash else { return }
        isTypingToFlash = true
        typedInput?.start()
    }

    public func stopTypedInput() {
        guard isTypingToFlash else { return }
        isTypingToFlash = false
        typedInput?.stop()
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
        isTypingToFlash = false
        deferredListening = false
        ScreenStreamKeeper.shared.stop()
        voice.stop()
        voice.interrupt()
        endOfSession()
        core?.sessionStop(reason)
    }

    /// Call after Settings changes the brain, voice or a behaviour setting.
    public func configChanged() {
        sendConfig()
        if isSessionOpen, state != .idle {
            startLiveFramesIfNeeded()
        }
        updateTakeoverMonitoring()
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
                    startVoiceListening()
                }
                if !screenCaptureRequested {
                    screenCaptureRequested = true
                    if !permissions.current().screenRecording.isGranted {
                        // Never hold up the microphone while macOS shows the
                        // Screen Recording prompt or the capture times out.
                        Task { @MainActor [permissions] in
                            await permissions.request(.screenRecording)
                            ScreenStreamKeeper.shared.start()
                        }
                    }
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
        if notice != text, let line = NotchAccessibility.noticeAnnouncement(text) {
            announce(line)
        }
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
        case .cloudSpeechFailed(let failure):
            FlashLog.speech.error("provider speech failed code=\(failure.code, privacy: .public)")
            showNotice(failure.notice)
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
            self.typedInput?.stop()
            self.isTypingToFlash = false
            self.sendFinal(text, source: "typed")
        }
        voice.onSpeakingChanged = { [weak self] speaking in
            guard let self, !speaking, self.deferredListening,
                  self.isSessionOpen, self.state == .speaking
            else { return }
            self.deferredListening = false
            self.applyState(.listening)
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
        userActivity.onUserActivity = { [weak self] in
            self?.stopTakeoverForUserInput()
        }
    }

    /// Starts watching real input when a takeover run begins and stops when it
    /// ends. Background-mode acting with no takeover tool leaves the pointer
    /// and input alone.
    private func updateTakeoverMonitoring() {
        let shouldMonitor = TakeoverPolicy.monitorsInput(
            controlMode: controlMode(),
            state: state,
            isSessionOpen: isSessionOpen,
            takeoverToolRequested: takeoverToolRequested
        )
        guard shouldMonitor != isMonitoringTakeover else { return }
        isMonitoringTakeover = shouldMonitor
        if shouldMonitor {
            userActivity.start()
        } else {
            userActivity.stop()
        }
    }

    /// Real user input during takeover ends everything with reason `user`.
    private func stopTakeoverForUserInput() {
        guard isSessionOpen, state == .acting else { return }
        stopSession(.user)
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

    /// Mutes or unmutes the mic. Also reachable from the menu bar item, so
    /// mute works by keyboard and voice alone.
    public func toggleMute() {
        // Mute is app-side: the protocol has no mute message, so the core keeps
        // the session going and Voice stops feeding it.
        isMuted.toggle()
        FlashLog.session.info("mute=\(self.isMuted, privacy: .public)")
        if isMuted {
            voice.stop()
            notch.voiceLevel = nil
        } else if state != .idle, permissionsReady {
            startVoiceListening()
        }
        if isSessionOpen {
            announce(NotchAccessibility.muteAnnouncement(muted: isMuted))
        }
    }

    /// Live engines stream microphone audio to the core instead of running
    /// local speech recognition; text engines use Voice's normal start.
    private func startVoiceListening() {
        if let kind = brainKind, let rate = LiveMediaPolicy.microphoneRate(for: kind),
           let live = voice as? any LiveAudioVoiceIO {
            live.startLive(rate: rate)
            startLiveFramesIfNeeded()
        } else {
            voice.start()
        }
    }

    private var isLiveEngine: Bool {
        LiveMediaPolicy.isLive(brainKind)
    }

    private func sendConfig() {
        let current = brain.currentBrain()
        brainKind = current?.kind
        core?.config(brain: current, settings: brain.currentSettings(), speech: speechConfig())
        routeTitle = current.map { BrainKindLabels.title(for: $0.kind) } ?? ""
        notch.route = routeTitle
    }

    /// The cloud speech providers from Settings › Voice (docs/protocol.md ›
    /// Speech). Keys come from the Keychain and travel only in `config`; the
    /// core keeps them in memory. On-device speech and system voices send none.
    private func speechConfig() -> SpeechConfigMessage? {
        let selection = SpeechSelection.resolve(
            speechToText: SettingsKeys.speechToText.read(),
            voiceSource: SettingsKeys.voiceSource.read(),
            cloudBaseURL: SettingsKeys.speechCloudBaseURL.read(),
            cloudModel: SettingsKeys.speechCloudModel.read(),
            cloudKey: try? Keychain.read(for: SpeechSecrets.transcribe),
            providerBaseURL: SettingsKeys.providerVoiceBaseURL.read(),
            providerModel: SettingsKeys.providerVoiceModel.read(),
            providerVoice: SettingsKeys.providerVoice.read(),
            providerKey: try? Keychain.read(for: SpeechSecrets.synthesize)
        )
        guard selection.transcribe != nil || selection.synthesize != nil else { return nil }
        func message(_ choice: SpeechProviderChoice) -> SpeechProviderMessage {
            SpeechProviderMessage(
                kind: .openaiCompatible,
                baseURL: choice.baseURL,
                model: choice.model,
                voice: choice.voice,
                apiKey: choice.apiKey
            )
        }
        return SpeechConfigMessage(
            transcribe: selection.transcribe.map(message),
            synthesize: selection.synthesize.map(message)
        )
    }

    /// Gemini Live's optional low-rate screen feed (docs/protocol.md › Screen
    /// frames for live engines): at most one frame a second while the session
    /// is open. Screen content is untrusted and never logged.
    private func startLiveFramesIfNeeded() {
        frameTask?.cancel()
        frameTask = nil
        frameFailures = 0
        guard LiveMediaPolicy.sendsScreenFrames(
            kind: brainKind,
            enabled: SettingsKeys.liveScreenFrames.read()
        ), let frameSource else { return }
        frameTask = Task { [weak self] in
            var feed = LiveScreenFeed()
            while !Task.isCancelled {
                guard let self, self.isSessionOpen, self.state != .idle,
                      LiveMediaPolicy.sendsScreenFrames(
                          kind: self.brainKind,
                          enabled: SettingsKeys.liveScreenFrames.read()
                      )
                else { return }
                let now = Date.timeIntervalSinceReferenceDate
                if feed.shouldSend(at: now), self.permissions.current().screenRecording.isGranted {
                    do {
                        if let frame = try await frameSource.captureFrame(), frame.isWithinLimits {
                            self.core?.userFrame(jpeg: frame.jpeg, width: frame.width, height: frame.height)
                            feed.markSent(at: Date.timeIntervalSinceReferenceDate)
                        }
                    } catch {
                        self.frameFailures += 1
                        if self.frameFailures == 1 {
                            FlashLog.voice.error("live frame failed code=capture")
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func stopLiveFrames() {
        frameTask?.cancel()
        frameTask = nil
    }

    private func endOfSession() {
        stopLiveFrames()
        takeoverToolRequested = false
        updateTakeoverMonitoring()
        overlay.hide()
        notch.voiceLevel = nil
        FlashTools.cleanUpTemporaryFiles()
    }

    private func cursorTarget(for name: String, args: JSONObject) -> (ScreenTarget, String?)? {
        guard name.hasPrefix("ui.") else { return nil }
        let label: String? = switch name {
        case "ui.click": "Clicking…"
        case "ui.press": "Pressing…"
        case "ui.type": "Typing…"
        case "ui.focus": "Focusing…"
        case "ui.set_value": "Setting text…"
        case "ui.scroll": "Scrolling…"
        case "ui.drag": "Dragging…"
        case "ui.move": "Moving…"
        default: nil
        }
        if let target = TargetParser.parse(args["target"]) { return (target, label) }
        if name == "ui.drag", let from = TargetParser.parse(args["from"]) { return (from, label) }
        return nil
    }

    private func requestSettings(_ section: SettingsSection) {
        settingsGeneration += 1
        settingsRequest = SettingsRequest(section: section, generation: settingsGeneration)
    }

    private func applyState(_ newState: SessionState) {
        let previous = state
        state = newState
        if newState != .listening {
            deferredListening = false
        }
        if previous != newState {
            logState(from: previous, to: newState)
        }
        if let line = announcements.stateChanged(to: newState) {
            announce(line)
        }
        if notice != nil, newState != .listening {
            notice = nil
        }
        if notice == nil {
            notch.state = newState
        }
        if newState == .thinking || (previous == .listening && newState == .acting) {
            clearTurn()
        }
        updateVoiceLevel(clearing: true)
        switch newState {
        case .listening:
            if isMuted {
                voice.stop()
            } else if permissionsReady {
                startVoiceListening()
            }
        case .idle:
            endPermissionCheck()
            isSessionOpen = false
            notice = nil
            isMuted = false
            clearTurn()
            sessionKeys.sessionDidStop()
            typedInput?.stop()
            isTypingToFlash = false
            ScreenStreamKeeper.shared.stop()
            voice.stop()
            voice.interrupt()
            endOfSession()
        case .thinking, .acting, .speaking:
            break
        }
        if newState != .acting {
            takeoverToolRequested = false
        }
        updateTakeoverMonitoring()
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
            // A live engine finishes its response before the queued PCM has
            // played. Keep the speaking card up until the voice really ends.
            if newState == .listening, isLiveEngine, state == .speaking, voice.isSpeaking {
                deferredListening = true
                return
            }
            applyState(newState)
        case .step(let id, let label, let status):
            if let index = steps.firstIndex(where: { $0.id == id }) {
                steps[index].label = label
                steps[index].status = status
            } else {
                steps.append(NotchStep(id: id, label: label, status: status))
            }
            notch.steps = steps
            if let line = announcements.stepChanged(id: id, label: label, status: status) {
                announce(line)
            }
        case .toolCall(let id, let name, let args):
            // An allowed takeover tool starts (or confirms) a takeover run
            // even when Settings › Control is Background and the gate asked.
            if TakeoverPolicy.isTakeoverTool(name) {
                takeoverToolRequested = true
                updateTakeoverMonitoring()
            }
            Task { [weak self] in
                guard let self else { return }
                // Move Flash's cursor to the target before a UI action so the
                // user can see what is about to happen.
                if let (target, label) = self.cursorTarget(for: name, args: args) {
                    self.overlay.point(at: target, label: label)
                    try? await Task.sleep(for: .milliseconds(120))
                    guard self.state != .idle else { return }
                }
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
                // Live engines speak with their own `audio` events, so a
                // caption in `say` is never read aloud a second time.
                if !isLiveEngine,
                   SettingsKeys.speakAnswers.read(),
                   SettingsKeys.answerWith.read() != .screen {
                    voice.speak(text)
                }
            }
            if done {
                if !isLiveEngine {
                    voice.finishSpeaking()
                    // When Flash doesn't speak the answer aloud, VoiceOver
                    // reads it, so a screen-only or silent answer is never
                    // lost. Spoken answers aren't announced twice.
                    if let line = NotchAccessibility.answerAnnouncement(
                        answer,
                        speakAnswers: SettingsKeys.speakAnswers.read(),
                        answerWith: SettingsKeys.answerWith.read()
                    ) {
                        announce(line)
                    }
                }
            }
        case .audio(let pcm16, let rate):
            // Live engine speech plays through the same echo-cancelled voice
            // engine as answers, so the barge-in detector doesn't hear it.
            (voice as? any LiveAudioVoiceIO)?.playAudio(pcm16, rate: rate)
        case .brainModels:
            // Answers to the caller that asked (Settings' model probe).
            break
        case .speechTranscript(let id, let ok, let text, let error):
            speechRouter?.resolveTranscript(id: id, ok: ok, text: text, error: error)
        case .speechAudio(let id, let ok, let pcm16, let rate, let error):
            speechRouter?.resolveAudio(id: id, ok: ok, pcm16: pcm16, rate: rate, error: error)
        case .confirm(let id, let text, let target):
            announce(NotchAccessibility.confirmAnnouncement(text))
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
