import AppKit
import Design
import Shared

/// P1.1's notch panel. Owns the pure model and an AppKit panel that is created
/// the first time a state other than idle is shown.
@MainActor
public final class NotchPresenter: NotchPresenting {
    private let model: NotchModel
    private var panel: NotchPanel?
    private var hostingView: NotchHostingView?
    private var displayMetrics: NotchDisplayMetrics?
    private var lastPresentation: NotchPresentation?
    private var shrinkTask: Task<Void, Never>?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    public var state: SessionState {
        get { model.state }
        set { model.state = newValue }
    }

    public var steps: [NotchStep] {
        get { model.steps }
        set { model.steps = newValue }
    }

    public var answer: String {
        get { model.answer }
        set { model.answer = newValue }
    }

    /// The user's turn, shown at the top of the card. Empty hides the line.
    public var request: String {
        get { model.request }
        set { model.request = newValue }
    }

    /// The route line in the card footer. Empty hides it.
    public var route: String {
        get { model.route }
        set { model.route = newValue }
    }

    /// 0...1 measured voice level; nil draws a resting wave.
    public var voiceLevel: Double? {
        get { model.voiceLevel }
        set { model.voiceLevel = newValue }
    }

    /// Called when the Stop button is pressed. P1.7 wires this to the session.
    public var onStop: (() -> Void)? {
        get { model.onStop }
        set { model.onStop = newValue }
    }

    public init() {
        self.model = NotchModel()
        model.onPresentationChange = { [weak self] in self?.presentationChanged() }
        model.onSurfaceFrameChange = { [weak self] _ in self?.updateInteraction() }
        self.screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenParametersChanged()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    public func confirm(id: String, text: String, target: ScreenTarget?) async -> Bool {
        await model.requestConfirm(id: id, text: text, target: target)
    }

    // MARK: Panel

    private func presentationChanged() {
        let presentation = model.presentation
        if presentation != lastPresentation {
            lastPresentation = presentation
            model.surfaceFrame = nil
        }
        guard case .idle = presentation else {
            show(presentation: presentation)
            return
        }
        shrinkTask?.cancel()
        shrinkTask = nil
        panel?.orderOut(nil)
        hostingView?.interactiveRect = nil
        panel?.ignoresMouseEvents = true
    }

    private func show(presentation: NotchPresentation) {
        guard let current = NotchScreenSelection.metrics(
            for: NSScreen.screens,
            main: NSScreen.main
        )?.metrics else {
            panel?.orderOut(nil)
            return
        }
        let panel = ensurePanel(metrics: current)
        if case .confirm = presentation {
            // Non-activating panels take key equivalents without activating Flash.
            panel.makeKeyAndOrderFront(nil)
        } else {
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
            if panel.isKeyWindow {
                // Give the keyboard back to the user's app while the card stays up.
                panel.orderOut(nil)
                panel.orderFrontRegardless()
            }
        }
        updateInteraction()
    }

    private func ensurePanel(metrics newMetrics: NotchDisplayMetrics) -> NotchPanel {
        if let panel, let hostingView {
            if displayMetrics != newMetrics {
                displayMetrics = newMetrics
                model.surfaceFrame = nil
                hostingView.rootView = NotchRootView(model: model, metrics: newMetrics)
                hostingView.frame = CGRect(origin: .zero, size: newMetrics.panelSize)
                panel.setFrame(newMetrics.panelFrame, display: true)
            }
            return panel
        }
        let panel = NotchPanel()
        let container = NotchContentView()
        container.autoresizesSubviews = false
        let host = NotchHostingView(rootView: NotchRootView(model: model, metrics: newMetrics))
        host.frame = CGRect(origin: .zero, size: newMetrics.panelSize)
        container.addSubview(host)
        panel.contentView = container
        panel.setFrame(newMetrics.panelFrame, display: false)
        self.panel = panel
        self.hostingView = host
        self.displayMetrics = newMetrics
        return panel
    }

    /// Only the acting and confirm cards take clicks. The panel stays
    /// click-through when the shape is not interactive, and shrinks to the card
    /// while it is so transparent space never blocks the app underneath.
    private func updateInteraction() {
        guard let panel, let hostingView else { return }
        let presentation = model.presentation
        let interactive = Self.isInteractive(presentation)
        let rect = interactive ? model.surfaceFrame : nil
        updatePanelFrame(presentation: presentation, surfaceRect: rect)
        hostingView.interactiveRect = rect
        panel.ignoresMouseEvents = !(interactive && rect != nil)
    }

    private func updatePanelFrame(presentation: NotchPresentation, surfaceRect: CGRect?) {
        guard let panel, let base = displayMetrics?.panelFrame else { return }
        guard Self.isInteractive(presentation) else {
            shrinkTask?.cancel()
            shrinkTask = nil
            if !panel.frame.equalTo(base) {
                panel.setFrame(base, display: true)
            }
            return
        }
        // Wait for SwiftUI's next layout report, keeping the current frame so a
        // card morphing into another card is not clipped.
        guard let rect = surfaceRect else { return }
        let target = tightFrame(for: rect)
        shrinkTask?.cancel()
        shrinkTask = nil
        let atBase = abs(panel.frame.height - base.height) < 0.5
        if !atBase, target.height < panel.frame.height - 0.5 {
            // Let the taller card collapse with the morph before trimming the window.
            shrinkTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Tokens.Notch.morphDuration))
                guard !Task.isCancelled else { return }
                self?.applyCurrentTightFrame()
            }
            return
        }
        if !panel.frame.equalTo(target) {
            panel.setFrame(target, display: true)
        }
    }

    private func applyCurrentTightFrame() {
        guard let panel,
              Self.isInteractive(model.presentation),
              let rect = model.surfaceFrame else {
            return
        }
        let target = tightFrame(for: rect)
        if !panel.frame.equalTo(target) {
            panel.setFrame(target, display: true)
        }
    }

    private func tightFrame(for surfaceRect: CGRect) -> CGRect {
        displayMetrics?.tightPanelFrame(for: surfaceRect) ?? .zero
    }

    private static func isInteractive(_ presentation: NotchPresentation) -> Bool {
        switch presentation {
        case .acting, .confirm:
            return true
        case .idle, .listening, .thinking, .speaking:
            return false
        }
    }

    private func screenParametersChanged() {
        guard let panel, panel.isVisible else { return }
        if let current = NotchScreenSelection.metrics(
            for: NSScreen.screens,
            main: NSScreen.main
        )?.metrics {
            _ = ensurePanel(metrics: current)
            updateInteraction()
        } else {
            panel.orderOut(nil)
        }
    }
}
