import CoreGraphics
import Foundation
import Shared

/// The reference map kept from the last `screen.read`. A later action resolves
/// `"#N"` through here; references never outlive the next read.
@MainActor
public final class ElementStore {
    private var elements: [String: AXElementBox] = [:]
    private var centers: [String: CGPoint] = [:]

    public init() {}

    public func replace(_ elements: [String: AXElementBox], centers: [String: CGPoint] = [:]) {
        self.elements = elements
        self.centers = centers
    }

    public func box(for reference: String) -> AXElementBox? {
        elements[reference]
    }

    /// The element's centre from the last `screen.read`, for the overlay's
    /// synchronous target lookup.
    public func center(for reference: String) -> CGPoint? {
        centers[reference]
    }

    public var count: Int {
        elements.count
    }

    public func removeAll() {
        elements.removeAll()
        centers.removeAll()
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
