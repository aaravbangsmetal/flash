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
    private var closeTask: Task<Void, Never>?
    private var confirmPanel: ConfirmPanel?
    /// The placed frame for the pending question, keyed by its ID so a
    /// superseded question never reuses another's frame.
    private var confirmFrame: (id: String, frame: CGRect)?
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

    /// The route the coordinator reports; the card doesn't show it.
    public var route: String {
        get { model.route }
        set { model.route = newValue }
    }

    /// 0...1 measured voice level; nil means no audio and flat bars.
    public var voiceLevel: Double? {
        get { model.voiceLevel }
        set { model.voiceLevel = newValue }
    }

    /// Called when the Stop button is pressed. P1.7 wires this to the session.
    public var onStop: (() -> Void)? {
        get { model.onStop }
        set { model.onStop = newValue }
    }

    /// Resolves an Accessibility element reference ("#12") to a protocol
    /// global point, so a confirm aimed at an element can appear beside it.
    public var resolveElement: (@MainActor (String) -> CGPoint?)?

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

    /// Asks at the target, next to Flash's cursor, when the target is on a
    /// display; otherwise the notch card asks (docs/behaviour.md › Asking first).
    public func confirm(id: String, text: String, target: ScreenTarget?) async -> Bool {
        let point = targetPoint(target) ?? pointerPoint() ?? screenCentre()
        let request = NotchConfirm(id: id, text: text, target: point.map { .point($0) })
        let frame = placeConfirm(request)
        confirmFrame = frame.map { (id, $0) }
        return await model.requestConfirm(
            id: id,
            text: text,
            target: request.target,
            atTarget: frame != nil
        )
    }

    private func pointerPoint() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    private func screenCentre() -> CGPoint? {
        guard let screen = NSScreen.main else { return nil }
        let primaryHeight = NSScreen.screens.first { $0.frame.origin == .zero }?.frame.height
            ?? screen.frame.maxY
        return CGPoint(x: screen.frame.midX, y: primaryHeight - screen.frame.midY)
    }

    // MARK: Confirm at the target

    private func targetPoint(_ target: ScreenTarget?) -> CGPoint? {
        switch target {
        case .point(let point):
            return point
        case .element(let reference):
            return resolveElement?(reference)
        case nil:
            return nil
        }
    }

    /// Measures the card and finds it a frame beside the target, or nil for
    /// the notch fallback.
    private func placeConfirm(_ request: NotchConfirm) -> CGRect? {
        guard let point = targetPoint(request.target) else { return nil }
        let panel = confirmPanel ?? ConfirmPanel()
        confirmPanel = panel
        panel.prepare(confirm: request) { [weak self] allow in
            self?.model.resolveConfirm(allow: allow)
        }
        let size = panel.cardSize
        let current = ConfirmPlacement.currentScreens()
        guard let frame = ConfirmPlacement.frame(
            target: point,
            cardSize: size,
            screens: current.screens
        ) else {
            return nil
        }
        return ConfirmPlacement.appKitFrame(topLeft: frame, primaryHeight: current.primaryHeight)
    }

    private func syncConfirmPanel() {
        guard let pending = model.pendingConfirm,
              model.confirmAtTarget,
              let placed = confirmFrame,
              placed.id == pending.id,
              let panel = confirmPanel else {
            confirmPanel?.orderOut(nil)
            return
        }
        panel.setFrame(placed.frame, display: true)
        // Non-activating, so Esc and ⌘↩ reach the card without activating Flash.
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: Panel

    private func presentationChanged() {
        syncConfirmPanel()
        let presentation = model.presentation
        if presentation != lastPresentation {
            lastPresentation = presentation
            model.surfaceFrame = nil
        }
        guard case .idle = presentation else {
            closeTask?.cancel()
            closeTask = nil
            show(presentation: presentation)
            return
        }
        shrinkTask?.cancel()
        shrinkTask = nil
        hostingView?.interactiveRect = nil
        panel?.ignoresMouseEvents = true
        if let panel, let base = displayMetrics?.panelFrame, !panel.frame.equalTo(base) {
            panel.setFrame(base, display: true)
        }
        // Keep the panel up while the shape closes back into the notch, then
        // take it off screen.
        closeTask?.cancel()
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Tokens.Notch.closeHold))
            guard !Task.isCancelled, let self, case .idle = self.model.presentation else { return }
            self.panel?.orderOut(nil)
        }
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

    /// Only the open step, answer and confirm cards take the pointer. The
    /// panel stays click-through otherwise, and shrinks to the card while it
    /// is interactive so transparent space never blocks the app underneath.
    private func updateInteraction() {
        guard let panel, let hostingView else { return }
        let presentation = model.presentation
        let interactive = isInteractive
        let rect = interactive ? model.surfaceFrame : nil
        updatePanelFrame(presentation: presentation, surfaceRect: rect)
        hostingView.interactiveRect = rect
        panel.ignoresMouseEvents = !(interactive && rect != nil)
    }

    private func updatePanelFrame(presentation: NotchPresentation, surfaceRect: CGRect?) {
        guard let panel, let base = displayMetrics?.panelFrame else { return }
        guard isInteractive else {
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
                try? await Task.sleep(for: .seconds(Tokens.Notch.closeDuration))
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
              isInteractive,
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

    /// The same rule the view uses for its pointer feedback.
    private var isInteractive: Bool {
        NotchSurfacePlan(
            presentation: model.presentation,
            request: model.request,
            steps: model.steps,
            answer: model.answer
        ).isInteractive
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
