import AppKit
import CoreGraphics
import Design
import Foundation
import Shared
import SwiftUI

/// Flash's cursor, ripples, drawings and on-screen text on every display.
/// One click-through overlay window is kept per `NSScreen` and rebuilt when
/// the set of displays changes.
@MainActor
public final class OverlayPresenter: NSObject, OverlayPresenting {
    public let model: OverlayModel

    /// Resolves an Accessibility element reference ("#12") to a protocol
    /// global point. The Tools module can set this once it owns element
    /// resolution; without it, element targets are ignored.
    public var resolveElement: (@MainActor (String) -> CGPoint?)?

    private let screensProvider: @MainActor () -> [OverlayScreen]
    private let primaryHeightProvider: @MainActor () -> CGFloat
    private let reduceMotion: @MainActor () -> Bool
    private let pointerProvider: @MainActor () -> CGPoint?
    private let windowFactory: (@MainActor (OverlayScreen, OverlayModel, CGRect) -> any OverlayWindowHandle)?

    private var screens: [OverlayScreen] = []
    private var primaryHeight: CGFloat = 0
    private var windows: [any OverlayWindowHandle] = []
    private var wakeTask: Task<Void, Never>?

    public convenience override init() {
        self.init(
            model: OverlayModel(),
            screensProvider: { ScreenGeometry.currentScreens() },
            primaryHeightProvider: { ScreenGeometry.primaryHeight() },
            reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
            pointerProvider: { ScreenGeometry.pointerLocation() },
            windowFactory: { screen, model, frame in
                let root = AnyView(OverlayScreenView(screen: screen, model: model))
                return OverlayWindow(frame: frame, content: NSHostingView(rootView: root))
            }
        )
    }

    /// Designated initialiser. Injecting the screen list and a window factory
    /// lets the checks drive the presenter without a display.
    public init(
        model: OverlayModel = OverlayModel(),
        screensProvider: @escaping @MainActor () -> [OverlayScreen],
        primaryHeightProvider: @escaping @MainActor () -> CGFloat,
        reduceMotion: @escaping @MainActor () -> Bool,
        pointerProvider: @escaping @MainActor () -> CGPoint? = { nil },
        windowFactory: (@MainActor (OverlayScreen, OverlayModel, CGRect) -> any OverlayWindowHandle)? = nil,
        resolveElement: (@MainActor (String) -> CGPoint?)? = nil
    ) {
        self.model = model
        self.screensProvider = screensProvider
        self.primaryHeightProvider = primaryHeightProvider
        self.reduceMotion = reduceMotion
        self.pointerProvider = pointerProvider
        self.windowFactory = windowFactory
        self.resolveElement = resolveElement
        super.init()

        if let start = pointerProvider() {
            model.update { $0.placeCursor(at: start) }
        }
        synchronizeScreens()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    // MARK: OverlayPresenting

    public func point(at target: ScreenTarget, label: String?) {
        guard let point = resolvedPoint(target) else { return }
        let now = Date()
        let reduce = reduceMotion()
        model.update {
            $0.point(at: point, label: label, now: now, reduceMotion: reduce)
        }
        scheduleWake()
    }

    public func ripple(at point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let now = Date()
        model.update { $0.addRipple(at: point, now: now) }
        scheduleWake()
    }

    public func mark(_ mark: DrawMark) {
        guard let at = resolvedPoint(mark.at) else { return }
        var to: CGPoint?
        if let requested = mark.to {
            guard let resolved = resolvedPoint(requested) else { return }
            to = resolved
        }
        let now = Date()
        model.update {
            $0.addMark(
                id: mark.id,
                kind: mark.kind,
                at: at,
                to: to,
                text: mark.text,
                style: mark.style,
                now: now
            )
        }
        scheduleWake()
    }

    public func edit(id: String, style: DrawStyle?, at target: ScreenTarget?) {
        if id == "that" || id == "it" {
            edit(OverlayEdit(id: "that", style: style, at: target))
            return
        }
        var anchor: CGPoint?
        if let target {
            guard let point = resolvedPoint(target) else { return }
            anchor = point
        }
        let now = Date()
        model.update {
            _ = $0.edit(id: id, style: style, at: anchor, now: now)
        }
        scheduleWake()
    }

    public func edit(_ change: OverlayEdit) {
        var resolved = change
        if change.id == "it" {
            resolved.id = "that"
        }
        if let target = change.at {
            guard let point = resolvedPoint(target) else { return }
            resolved.at = .point(point)
        }
        let pointer = pointerProvider()
        let screen = pointer.flatMap { OverlayGeometry.screen(containing: $0, in: screens) }
            ?? OverlayGeometry.nearestScreen(to: pointer ?? .zero, in: screens)
        let now = Date()
        model.update {
            _ = $0.edit(resolved, pointer: pointer, on: screen, now: now)
        }
        scheduleWake()
    }

    public func erase(id: String?) {
        if id == "that" || id == "it" {
            let pointer = pointerProvider()
            let screen = pointer.flatMap { OverlayGeometry.screen(containing: $0, in: screens) }
                ?? OverlayGeometry.nearestScreen(to: pointer ?? .zero, in: screens)
            let now = Date()
            model.update {
                _ = $0.eraseTarget("that", pointer: pointer, on: screen, now: now)
            }
            scheduleWake()
            return
        }
        model.update { $0.erase(id: id) }
        scheduleWake()
    }

    public func showText(
        _ text: String,
        near target: ScreenTarget?,
        size: TextSize,
        pinned: Bool
    ) {
        let now = Date()
        let anchor = target.flatMap(resolvedPoint)
            ?? model.contents.cursor.position
            ?? defaultAnchor()
        model.update {
            _ = $0.addText(
                text: text,
                anchor: anchor,
                size: size,
                pinned: pinned,
                now: now
            )
        }
        scheduleWake()
    }

    // MARK: Extra controls for restyling and session boundaries

    /// Keeps a mark or text card on screen until it is erased.
    public func pin(id: String) {
        model.update { _ = $0.pin(id: id) }
        scheduleWake()
    }

    /// Hides Flash's cursor (used when a session ends).
    public func hide() {
        wakeTask?.cancel()
        wakeTask = nil
        model.update { $0.hideCursor() }
    }

    // MARK: Target resolution

    private func resolvedPoint(_ target: ScreenTarget) -> CGPoint? {
        switch target {
        case .point(let point):
            guard point.x.isFinite, point.y.isFinite else { return nil }
            return point
        case .element(let reference):
            guard let point = resolveElement?(reference),
                  point.x.isFinite,
                  point.y.isFinite else {
                return nil
            }
            return point
        }
    }

    private func defaultAnchor() -> CGPoint {
        if let first = screens.first {
            return CGPoint(x: first.frame.midX, y: first.frame.midY)
        }
        return .zero
    }

    // MARK: Screens and windows

    @objc private func screenParametersDidChange(_ notification: Notification) {
        synchronizeScreens()
    }

    private func synchronizeScreens() {
        let current = screensProvider()
        primaryHeight = primaryHeightProvider()
        guard current != screens || (windowFactory != nil && windows.isEmpty) else { return }
        screens = current
        rebuildWindows()
    }

    private func rebuildWindows() {
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
        guard let windowFactory else { return }
        for screen in screens {
            let frame = OverlayGeometry.appKitFrame(
                fromTopLeftFrame: screen.frame,
                primaryHeight: primaryHeight
            )
            let window = windowFactory(screen, model, frame)
            window.orderFrontRegardless()
            windows.append(window)
        }
    }

    // MARK: Timeline wake-ups

    /// The views animate from the clock while something is moving or fading.
    /// Timers land only on the moments the state itself changes: a travel or
    /// ripple ends, a fade starts or finishes, or an item expires.
    private func scheduleWake() {
        wakeTask?.cancel()
        let now = Date()
        guard let wake = model.contents.nextWake(after: now) else {
            wakeTask = nil
            return
        }
        let delay = max(wake.timeIntervalSince(now), 0)
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.wake()
        }
    }

    private func wake() {
        let now = Date()
        model.update { $0.tick(now: now) }
        scheduleWake()
    }
}
