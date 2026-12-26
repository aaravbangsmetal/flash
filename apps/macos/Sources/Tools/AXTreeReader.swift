import ApplicationServices
import CoreGraphics
import Foundation

/// A reference from `screen.read`, boxed so it can move between the main actor
/// and a background AX task. AXUIElement is safe to use from any thread; the
/// box itself holds no mutable state.
public struct AXElementBox: @unchecked Sendable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }
}

public struct AXTreeRead: Sendable {
    public let tree: AXNode
    public let elements: [Int: AXElementBox]

    public init(tree: AXNode, elements: [Int: AXElementBox]) {
        self.tree = tree
        self.elements = elements
    }
}

/// Reads one app's front window into a pure snapshot. Async so the live
/// implementation can keep Accessibility IPC off the main thread.
public protocol AXTreeReading: Sendable {
    func read(pid: Int32, maxDepth: Int, maxNodes: Int) async -> AXTreeRead?
}

public struct LiveAXTreeReader: AXTreeReading {
    public init() {}

    public func read(pid: Int32, maxDepth: Int, maxNodes: Int) async -> AXTreeRead? {
        await Task.detached(priority: .userInitiated) {
            AXReader.read(pid: pid, maxDepth: maxDepth, maxNodes: maxNodes)
        }.value
    }
}

/// Raw Accessibility calls. Every method here is synchronous and meant to run
/// off the main thread; `AXBridge` does the hopping.
enum AXReader {
    private static let readAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXIdentifierAttribute,
        kAXEnabledAttribute,
        kAXFocusedAttribute,
        kAXHiddenAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXChildrenAttribute,
    ]

    private static let roleIndex = 0
    private static let subroleIndex = 1
    private static let titleIndex = 2
    private static let descriptionIndex = 3
    private static let valueIndex = 4
    private static let identifierIndex = 5
    private static let enabledIndex = 6
    private static let focusedIndex = 7
    private static let hiddenIndex = 8
    private static let positionIndex = 9
    private static let sizeIndex = 10
    private static let childrenIndex = 11

    private struct Attributes {
        var role: String?
        var subrole: String?
        var title: String?
        var description: String?
        var value: String?
        var identifier: String?
        var enabled: Bool
        var focused: Bool
        var hidden: Bool
        var frame: AXRect?
        var children: [AXUIElement]
    }

    // MARK: Reading

    static func read(pid: Int32, maxDepth: Int, maxNodes: Int) -> AXTreeRead? {
        guard maxDepth > 0, maxNodes > 0,
              pid != Int32(ProcessInfo.processInfo.processIdentifier)
        else { return nil }
        let application = AXUIElementCreateApplication(pid)
        // A hung app should cost half a second, not the default timeout.
        AXUIElementSetMessagingTimeout(application, 0.5)
        // Chromium browsers and Electron apps keep their page tree out of
        // Accessibility until asked. Setting these is harmless for native
        // apps and makes web content readable without naming any app.
        AXUIElementSetAttributeValue(
            application,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
        AXUIElementSetAttributeValue(
            application,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
        guard let window = windowElement(of: application) else { return nil }
        var nextID = 0
        var remaining = maxNodes
        var elements: [Int: AXElementBox] = [:]
        guard let tree = snapshot(
            window,
            nextID: &nextID,
            remaining: &remaining,
            depth: 0,
            maxDepth: maxDepth,
            elements: &elements
        ) else { return nil }
        return AXTreeRead(tree: tree, elements: elements)
    }

    private static func windowElement(of application: AXUIElement) -> AXUIElement? {
        if let window = element(from: copyAttribute(application, kAXFocusedWindowAttribute)) {
            return window
        }
        if let window = element(from: copyAttribute(application, kAXMainWindowAttribute)) {
            return window
        }
        if let windows = copyAttribute(application, kAXWindowsAttribute) as? [AXUIElement],
           let first = windows.first
        {
            return first
        }
        return nil
    }

    private static func snapshot(
        _ element: AXUIElement,
        nextID: inout Int,
        remaining: inout Int,
        depth: Int,
        maxDepth: Int,
        elements: inout [Int: AXElementBox]
    ) -> AXNode? {
        guard remaining > 0, depth < maxDepth else { return nil }
        guard let attributes = attributes(of: element) else { return nil }
        let id = nextID
        nextID += 1
        remaining -= 1
        let secure = attributes.subrole == "AXSecureTextField"
            || attributes.role == "AXSecureTextField"
        var node = AXNode(
            id: id,
            role: attributes.role ?? "",
            subrole: attributes.subrole,
            title: attributes.title,
            description: attributes.description,
            // Never carry a password field's contents, even if the app exposes it.
            value: secure ? nil : attributes.value,
            identifier: attributes.identifier,
            enabled: attributes.enabled,
            focused: attributes.focused,
            hidden: attributes.hidden,
            frame: attributes.frame
        )
        elements[id] = AXElementBox(element)
        if !attributes.hidden, !attributes.children.isEmpty, depth + 1 < maxDepth, remaining > 0 {
            var children: [AXNode] = []
            for child in attributes.children {
                guard remaining > 0 else { break }
                if let childNode = snapshot(
                    child,
                    nextID: &nextID,
                    remaining: &remaining,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    elements: &elements
                ) {
                    children.append(childNode)
                }
            }
            node.children = children
        }
        return node
    }

    private static func attributes(of element: AXUIElement) -> Attributes? {
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element,
            readAttributes as CFArray,
            [],
            &raw
        )
        guard error == .success,
              let values = raw as? [Any],
              values.count == readAttributes.count
        else { return nil }
        let position = pointValue(values[positionIndex])
        let size = sizeValue(values[sizeIndex])
        var frame: AXRect?
        if let position, let size {
            frame = AXRect(
                x: Double(position.x),
                y: Double(position.y),
                width: Double(size.width),
                height: Double(size.height)
            )
        }
        return Attributes(
            role: stringValue(values[roleIndex]),
            subrole: stringValue(values[subroleIndex]),
            title: stringValue(values[titleIndex]),
            description: stringValue(values[descriptionIndex]),
            value: stringValue(values[valueIndex]),
            identifier: stringValue(values[identifierIndex]),
            enabled: boolValue(values[enabledIndex]) ?? true,
            focused: boolValue(values[focusedIndex]) ?? false,
            hidden: boolValue(values[hiddenIndex]) ?? false,
            frame: frame,
            children: (values[childrenIndex] as? [AXUIElement]) ?? []
        )
    }

    private static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private static func element(from value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func stringValue(_ raw: Any?) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let text = raw as? String { return text }
        if let attributed = raw as? NSAttributedString { return attributed.string }
        if let number = raw as? NSNumber { return number.stringValue }
        return nil
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        guard let raw, !(raw is NSNull) else { return nil }
        return (raw as? NSNumber)?.boolValue
    }

    private static func pointValue(_ raw: Any?) -> CGPoint? {
        guard let raw, let object = raw as AnyObject?,
              CFGetTypeID(object) == AXValueGetTypeID()
        else { return nil }
        let value = unsafeDowncast(object, to: AXValue.self)
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    private static func sizeValue(_ raw: Any?) -> CGSize? {
        guard let raw, let object = raw as AnyObject?,
              CFGetTypeID(object) == AXValueGetTypeID()
        else { return nil }
        let value = unsafeDowncast(object, to: AXValue.self)
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    // MARK: Acting

    static func press(_ element: AXUIElement) -> AXError {
        let pressError = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if pressError == .success { return .success }
        if pressError == .actionUnsupported || pressError == .cannotComplete {
            if AXUIElementPerformAction(element, kAXConfirmAction as CFString) == .success {
                return .success
            }
            if AXUIElementPerformAction(element, kAXPickAction as CFString) == .success {
                return .success
            }
        }
        return pressError
    }

    static func setValue(_ element: AXUIElement, text: String) -> AXError {
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
    }

    static func setFocused(_ element: AXUIElement) -> AXError {
        let first = AXUIElementSetAttributeValue(
            element,
            kAXFocusedAttribute as CFString,
            kCFBooleanTrue
        )
        if first == .success { return .success }
        // Some controls only accept focus once their window is raised.
        if AXUIElementPerformAction(element, kAXRaiseAction as CFString) == .success {
            return AXUIElementSetAttributeValue(
                element,
                kAXFocusedAttribute as CFString,
                kCFBooleanTrue
            )
        }
        return first
    }

    static func frame(of element: AXUIElement) -> AXRect? {
        let attributes: [String] = [kAXPositionAttribute, kAXSizeAttribute]
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element,
            attributes as CFArray,
            [],
            &raw
        )
        guard error == .success,
              let values = raw as? [Any],
              values.count == 2,
              let position = pointValue(values[0]),
              let size = sizeValue(values[1])
        else { return nil }
        return AXRect(
            x: Double(position.x),
            y: Double(position.y),
            width: Double(size.width),
            height: Double(size.height)
        )
    }

    static func center(of element: AXUIElement) -> CGPoint? {
        frame(of: element)?.center
    }

    static func exists(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        guard error == .success, let role = value as? String else { return false }
        return !role.isEmpty
    }

    static func element(at point: CGPoint) -> AXElementBox? {
        let systemWide = AXUIElementCreateSystemWide()
        var raw: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(point.x),
            Float(point.y),
            &raw
        )
        guard error == .success, let raw, exists(raw) else { return nil }
        return AXElementBox(raw)
    }
}

/// Hops each blocking Accessibility call onto a background task.
enum AXBridge {
    static func press(_ box: AXElementBox) async -> AXError {
        await Task.detached(priority: .userInitiated) { AXReader.press(box.element) }.value
    }

    static func setValue(_ box: AXElementBox, text: String) async -> AXError {
        await Task.detached(priority: .userInitiated) {
            AXReader.setValue(box.element, text: text)
        }.value
    }

    static func setFocused(_ box: AXElementBox) async -> AXError {
        await Task.detached(priority: .userInitiated) { AXReader.setFocused(box.element) }.value
    }

    static func center(of box: AXElementBox) async -> CGPoint? {
        await Task.detached(priority: .userInitiated) { AXReader.center(of: box.element) }.value
    }

    static func exists(_ box: AXElementBox) async -> Bool {
        await Task.detached(priority: .userInitiated) { AXReader.exists(box.element) }.value
    }

    static func element(at point: CGPoint) async -> AXElementBox? {
        await Task.detached(priority: .userInitiated) { AXReader.element(at: point) }.value
    }
}
