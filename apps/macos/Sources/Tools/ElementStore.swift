import AppKit
import CoreGraphics
import Foundation
import Shared

/// The reference map kept from the last `screen.read`. A later action resolves
/// `"#N"` through here; references never outlive the next read.
@MainActor
public final class ElementStore {
    private var elements: [String: AXElementBox] = [:]
    private var centers: [String: CGPoint] = [:]
    private var pids: [String: Int32] = [:]

    public init() {}

    public func replace(
        _ elements: [String: AXElementBox],
        centers: [String: CGPoint] = [:],
        pids: [String: Int32] = [:]
    ) {
        self.elements = elements
        self.centers = centers
        self.pids = pids
    }

    public func box(for reference: String) -> AXElementBox? {
        elements[reference]
    }

    /// The element's centre from the last `screen.read`, for the overlay's
    /// synchronous target lookup.
    public func center(for reference: String) -> CGPoint? {
        centers[reference]
    }

    /// The process that owns the element behind a reference, when known.
    public func pid(for reference: String) -> Int32? {
        pids[reference]
    }

    public var count: Int {
        elements.count
    }

    public func removeAll() {
        elements.removeAll()
        centers.removeAll()
        pids.removeAll()
    }
}

/// Resolves protocol targets to live AX elements or points. Every AX call is
/// detached so the main actor never waits on another process.
@MainActor
enum AXTarget {
    static func resolve(_ target: ScreenTarget, in store: ElementStore) async -> AXElementBox? {
        switch target {
        case .element(let reference):
            return store.box(for: reference)
        case .point(let point):
            return await AXBridge.element(at: point)
        }
    }

    static func center(of target: ScreenTarget, in store: ElementStore) async -> CGPoint? {
        switch target {
        case .point(let point):
            return point
        case .element(let reference):
            guard let box = store.box(for: reference) else { return nil }
            return await AXBridge.center(of: box)
        }
    }

    /// Brings the app that owns an element to the front before a synthetic
    /// click, drag, scroll or typing fallback, so the event lands in the app
    /// the element came from rather than whatever happened to be in front.
    @MainActor
    static func activate(pid: Int32) async {
        guard let app = NSRunningApplication(processIdentifier: pid),
              !app.isActive
        else { return }
        app.unhide()
        app.activate(options: [.activateAllWindows])
        try? await Task.sleep(for: .milliseconds(80))
    }

    @MainActor
    static func activate(reference: String, in store: ElementStore) async {
        guard let pid = store.pid(for: reference) else { return }
        await activate(pid: pid)
    }

    static func probe(_ target: ScreenTarget, in store: ElementStore) async -> Bool {
        switch target {
        case .element(let reference):
            guard let box = store.box(for: reference) else { return false }
            return await AXBridge.exists(box)
        case .point(let point):
            return await AXBridge.element(at: point) != nil
        }
    }
}
