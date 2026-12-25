import CoreBridge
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

/// Routes core events to the presenters, voice and tools, and user input back
/// to the core. Every module starts as a placeholder; each task swaps in its
/// own implementation here in one place.
@MainActor
@Observable
public final class AppCoordinator {
    public private(set) var coreVersion: String
    public private(set) var state: SessionState = .idle
    public private(set) var steps: [NotchStep] = []
    public private(set) var answer = ""
    public private(set) var isMuted = false
    public private(set) var lastErrorCode: ErrorCode?

    @ObservationIgnored private var core: CoreClient?
    @ObservationIgnored private let notch: any NotchPresenting
    @ObservationIgnored private let overlay: any OverlayPresenting
    @ObservationIgnored private let sessionKeys: any SessionControlling
    @ObservationIgnored private let voice: any InterruptibleVoiceIO
    @ObservationIgnored private let tools: ToolRegistry
    @ObservationIgnored private let brain: any BrainSettingsProviding

    public init() {
        let notch = PlaceholderNotchPresenter()
        let overlay = OverlayPresenter()
        let sessionKeys = SessionKeyMonitor()
        let voice = VoiceController()
        let tools = ToolRegistry()
        FlashTools.registerAll(in: tools, overlay: overlay)
        let brain = PlaceholderBrainSettings()

        self.notch = notch
        self.overlay = overlay
        self.sessionKeys = sessionKeys
        self.voice = voice
        self.tools = tools
        self.brain = brain
        self.coreVersion = CoreClient.version

        let core = CoreClient { [weak self] event in
            self?.handle(event)
        }
        self.core = core
        wireHandlers()
        core.hello(tools: tools.names)
        sendConfig()
    }

    public func startSession() {
        answer = ""
        notch.answer = ""
        steps = []
        notch.steps = []
        isMuted = false
        sessionKeys.sessionDidStart()
        core?.sessionStart()
    }

    public func stopSession(_ reason: StopReason) {
        isMuted = false
        sessionKeys.sessionDidStop()
        voice.stop()
        voice.interrupt()
        core?.sessionStop(reason)
    }

    /// Call after Settings changes the brain or a behaviour setting.
    public func configChanged() {
        sendConfig()
    }

    private func wireHandlers() {
        sessionKeys.onStart = { [weak self] in self?.startSession() }
        sessionKeys.onStop = { [weak self] in self?.stopSession(.escape) }
        sessionKeys.onMuteToggle = { [weak self] in self?.toggleMute() }
        sessionKeys.onTimeout = { [weak self] in self?.stopSession(.timeout) }
        voice.onPartial = { [weak self] text in
            self?.sessionKeys.noteSpeech()
            self?.core?.userPartial(text)
        }
        voice.onFinal = { [weak self] text in
            self?.sessionKeys.noteSpeech()
            self?.core?.userFinal(text)
        }
        voice.onInterrupt = { [weak self] in self?.core?.userInterrupt() }
    }

    private func toggleMute() {
        // Mute is app-side: the protocol has no mute message, so the core keeps
        // the session going and Voice stops feeding it.
        isMuted.toggle()
        if isMuted {
            voice.stop()
        } else if state != .idle {
            voice.start()
        }
    }

    private func sendConfig() {
        core?.config(brain: brain.currentBrain(), settings: brain.currentSettings())
    }

    private func handle(_ event: CoreEvent) {
        switch event {
        case .hello(let protocolVersion, let version):
            if protocolVersion == CoreProtocol.version, !version.isEmpty {
                coreVersion = version
            }
        case .state(let newState):
            state = newState
            notch.state = newState
            switch newState {
            case .listening:
                if isMuted {
                    voice.stop()
                } else {
                    voice.start()
                }
            case .thinking:
                answer = ""
                notch.answer = ""
            case .idle:
                isMuted = false
                sessionKeys.sessionDidStop()
                voice.stop()
                voice.interrupt()
            case .acting, .speaking:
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
                let result = await self.tools.run(name: name, args: args)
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
        case .confirm(let id, let text, let target):
            Task { [weak self] in
                guard let self else { return }
                let allow = await self.notch.confirm(id: id, text: text, target: target)
                self.core?.confirmResult(id: id, allow: allow)
            }
        case .error(let code, _):
            lastErrorCode = code
        case .unknown:
            break
        }
    }
}
