import CoreGraphics
import Foundation
import Shared

/// The reference map kept from the last `screen.read`. A later action resolves
/// `"#N"` through here; references never outlive the next read.
@MainActor
public final class ElementStore {
    private var elements: [String: AXElementBox] = [:]

    public init() {}

    public func replace(_ elements: [String: AXElementBox]) {
        self.elements = elements
    }

    public func box(for reference: String) -> AXElementBox? {
        elements[reference]
    }

    public var count: Int {
        elements.count
    }

    public func removeAll() {
        elements.removeAll()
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
