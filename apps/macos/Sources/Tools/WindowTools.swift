import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Shared

/// Where `window.arrange` puts a window on its display's visible area.
public enum WindowLayout: String, CaseIterable, Sendable {
    case left, right, top, bottom, center, maximize, minimize, fullscreen
    case topLeft = "top_left", topRight = "top_right", bottomLeft = "bottom_left", bottomRight = "bottom_right"

    public init?(_ raw: String) {
        let words = Set(raw.lowercased().split { !$0.isLetter }.map(String.init))
        let isLeft = words.contains("left")
        let isRight = !isLeft && words.contains("right")
        let isTop = !words.isDisjoint(with: ["top", "upper"])
        let isBottom = !isTop && !words.isDisjoint(with: ["bottom", "lower"])
        switch (isTop, isBottom) {
        case (true, _): self = isLeft ? .topLeft : isRight ? .topRight : .top
        case (_, true): self = isLeft ? .bottomLeft : isRight ? .bottomRight : .bottom
        default:
            if isLeft { self = .left }
            else if isRight { self = .right }
            else if words.contains("center") || words.contains("centre") { self = .center }
            else if !words.isDisjoint(with: ["min", "minimize", "minimise"]) { self = .minimize }
            else if words.contains("fullscreen") || (words.contains("full") && words.contains("screen")) { self = .fullscreen }
            else if words.contains("half") { self = .left }
            else if !words.isDisjoint(with: ["max", "maximize", "maximise", "full", "fill", "zoom"]) { self = .maximize }
            else { return nil }
        }
    }

    /// The window frame in top-left global points for `area` (also top-left).
    public func frame(in area: CGRect) -> CGRect? {
        switch self {
        case .minimize, .fullscreen, .center:
            return nil
        case .maximize:
            return area
        case .left, .right, .top, .bottom, .topLeft, .topRight, .bottomLeft, .bottomRight:
            let halfWidth = (area.width / 2).rounded(.down)
            let halfHeight = (area.height / 2).rounded(.down)
            let right = self == .right || self == .topRight || self == .bottomRight
            let bottom = self == .bottom || self == .bottomLeft || self == .bottomRight
            let fullWidth = self == .top || self == .bottom
            let fullHeight = self == .left || self == .right
            var frame = area
            if !fullWidth {
                frame.size.width = right ? area.width - halfWidth : halfWidth
                if right { frame.origin.x += halfWidth }
            }
            if !fullHeight {
                frame.size.height = bottom ? area.height - halfHeight : halfHeight
                if bottom { frame.origin.y += halfHeight }
            }
            return frame
        }
    }

    public var label: String {
        switch self {
        case .left: "on the left half"
        case .right: "on the right half"
        case .top: "on the top half"
        case .bottom: "on the bottom half"
        case .topLeft: "in the top-left corner"
        case .topRight: "in the top-right corner"
        case .bottomLeft: "in the bottom-left corner"
        case .bottomRight: "in the bottom-right corner"
        case .center: "centred on the screen"
        case .maximize: "across the screen"
        case .minimize: "minimized"
        case .fullscreen: "full screen"
        }
    }
}

/// Shared Accessibility helpers for the window tools. Runs off the main
/// thread only for calls; every caller awaits on the tool's async method.
enum WindowAX {
    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    static func bool(_ element: AXUIElement, _ name: String) -> Bool? {
        (attribute(element, name) as? NSNumber)?.boolValue
    }

    static func frame(of window: AXUIElement) -> CGRect? {
        guard let p = attribute(window, kAXPositionAttribute),
              let s = attribute(window, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(),
              CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeDowncast(s, to: AXValue.self), .cgSize, &size)
        else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func windows(of app: AXUIElement) -> [AXUIElement] {
        (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        if let w = attribute(app, kAXFocusedWindowAttribute),
           CFGetTypeID(w) == AXUIElementGetTypeID() {
            return unsafeDowncast(w, to: AXUIElement.self)
        }
        if let w = attribute(app, kAXMainWindowAttribute),
           CFGetTypeID(w) == AXUIElementGetTypeID() {
            return unsafeDowncast(w, to: AXUIElement.self)
        }
        return windows(of: app).first { bool($0, kAXMinimizedAttribute) != true } ?? windows(of: app).first
    }

    static func title(of window: AXUIElement) -> String {
        string(window, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func setPosition(_ point: CGPoint, on window: AXUIElement) -> Bool {
        var value = point
        guard let ax = AXValueCreate(.cgPoint, &value) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, ax) == .success
    }

    static func setSize(_ size: CGSize, on window: AXUIElement) -> Bool {
        var value = size
        guard let ax = AXValueCreate(.cgSize, &value) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, ax) == .success
    }

    /// Top-left global rect of every screen's visible frame (menu bar and Dock
    /// excluded), paired with the screen's full top-left frame.
    static func screensTopLeft() -> [(full: CGRect, visible: CGRect)] {
        let primaryHeight = NSScreen.screens.first { $0.frame.origin == .zero }?.frame.maxY
            ?? NSScreen.screens.first?.frame.maxY
            ?? 0
        return NSScreen.screens.map { screen in
            func topLeft(_ r: CGRect) -> CGRect {
                CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
            }
            return (topLeft(screen.frame), topLeft(screen.visibleFrame))
        }
    }

    static func visibleArea(for windowFrame: CGRect) -> CGRect? {
        let screens = screensTopLeft()
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        if let match = screens.first(where: { $0.full.contains(center) }) {
            return match.visible
        }
        let best = screens.max { a, b in
            a.full.intersection(windowFrame).width * a.full.intersection(windowFrame).height
                < b.full.intersection(windowFrame).width * b.full.intersection(windowFrame).height
        }
        return best?.visible
    }

    @MainActor
    static func runningApp(named name: String?) -> NSRunningApplication? {
        let own = ProcessInfo.processInfo.processIdentifier
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if SystemAppLookup.isBrowserRole(name), let app = SystemAppLookup.browser() {
                return app
            }
            let pid = SystemAppLookup.pid(forApp: name)
            guard let pid, pid != own else { return nil }
            return NSRunningApplication(processIdentifier: pid)
        }
        if let pid = SystemAppLookup.pid(forApp: nil), pid != own {
            return NSRunningApplication(processIdentifier: pid)
        }
        return nil
    }
}

/// `window.list`: the open apps with windows, their titles, frames and state.
@MainActor
public final class WindowListTool: ToolHandling {
    public let name = "window.list"
    private let permissions: any ToolPermissions

    public init(permissions: any ToolPermissions) {
        self.permissions = permissions
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else { return .permissionMissing("accessibility") }
        let own = ProcessInfo.processInfo.processIdentifier
        var lines: [String] = []
        let apps = NSWorkspace.shared.runningApplications
            .filter { app in
                app.activationPolicy == .regular
                    && app.processIdentifier != own
                    && app.isFinishedLaunching
            }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        for app in apps {
            let pid = app.processIdentifier
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 0.3)
            let windows = WindowAX.windows(of: ax).prefix(8).map { window -> (String, CGRect?, Bool, Bool, Bool) in
                let frame = WindowAX.frame(of: window)
                let minimized = WindowAX.bool(window, kAXMinimizedAttribute) ?? false
                let fullscreen = WindowAX.bool(window, "AXFullScreen") ?? false
                let focused = WindowAX.bool(window, kAXFocusedAttribute) ?? false
                return (WindowAX.title(of: window), frame, minimized, fullscreen, focused)
            }
            guard !windows.isEmpty else { continue }
            let appName = app.localizedName ?? "App"
            let bundle = app.bundleIdentifier ?? ""
            lines.append("app \"\(appName)\" bundle=\(bundle) pid=\(pid) front=\(app.isActive ? "yes" : "no")")
            for (title, frame, minimized, fullscreen, focused) in windows {
                var parts = ["window \"\(title)\""]
                if let frame {
                    parts.append("frame=\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))")
                }
                if minimized { parts.append("minimized") }
                if fullscreen { parts.append("fullscreen") }
                if focused { parts.append("focused") }
                lines.append("  " + parts.joined(separator: " "))
            }
        }
        return ToolResult(ok: true, output: .string(lines.isEmpty ? "No open windows." : lines.joined(separator: "\n")))
    }
}

/// `window.arrange`: move, tile, maximize, minimize or full-screen a window by
/// app name (or the frontmost other app), checking the window's own frame after.
@MainActor
public final class WindowArrangeTool: ToolHandling {
    public let name = "window.arrange"
    private let permissions: any ToolPermissions
    private let sleeper: ToolSleeper

    public init(permissions: any ToolPermissions, sleeper: ToolSleeper = .live) {
        self.permissions = permissions
        self.sleeper = sleeper
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else { return .permissionMissing("accessibility") }
        guard let rawLayout = args["layout"]?.stringValue ?? args["position"]?.stringValue,
              let layout = WindowLayout(rawLayout)
        else {
            return .badArguments("layout must be left, right, top, bottom, centre, a corner, maximize, minimize or fullscreen")
        }
        let appName = args["app"]?.stringValue
        let wantedTitle = args["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let running = WindowAX.runningApp(named: appName) else {
            return .badArguments(appName == nil ? "no frontmost app" : "app is not running")
        }
        let pid = running.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 1.5)
        let appLabel = running.localizedName ?? appName ?? "The app"
        return await Self.arrange(
            layout: layout,
            app: axApp,
            pid: pid,
            running: running,
            title: wantedTitle
        )
    }

    private static func window(in app: AXUIElement, title: String?) -> AXUIElement? {
        if let title, !title.isEmpty {
            if let match = WindowAX.windows(of: app).first(where: {
                WindowAX.title(of: $0).localizedCaseInsensitiveContains(title)
            }) { return match }
        }
        return WindowAX.focusedWindow(of: app)
    }

    @MainActor
    private static func waitFor(_ condition: @escaping @MainActor () -> Bool, seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return condition()
    }

    @MainActor
    private static func arrange(
        layout: WindowLayout,
        app: AXUIElement,
        pid: pid_t,
        running: NSRunningApplication,
        title: String?
    ) async -> ToolResult {
        let appName = running.localizedName ?? "The app"
        guard let window = window(in: app, title: title) else {
            return .failure(.badMessage, message: "\(appName) has no window to arrange")
        }
        let isMinimized = WindowAX.bool(window, kAXMinimizedAttribute) ?? false
        let isFullScreen = WindowAX.bool(window, "AXFullScreen") ?? false
        if isMinimized {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            _ = await waitFor({
                (WindowAX.bool(window, kAXMinimizedAttribute) ?? false) == false
            }, seconds: 1.5)
        }
        if layout == .minimize {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            let ok = await waitFor({ (WindowAX.bool(window, kAXMinimizedAttribute) ?? false) == true }, seconds: 1.0)
            return ok
                ? ToolResult(ok: true, output: .string("\(appName) window minimized (checked)."))
                : .failure(.badMessage, message: "\(appName) did not minimize its window")
        }
        if layout == .fullscreen {
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanTrue)
            let ok = await waitFor({ (WindowAX.bool(window, "AXFullScreen") ?? false) == true }, seconds: 2.5)
            return ok
                ? ToolResult(ok: true, output: .string("\(appName) is full screen (checked)."))
                : .failure(.badMessage, message: "\(appName) did not enter full screen")
        }
        if isFullScreen {
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
            let left = await waitFor({
                (WindowAX.bool(window, "AXFullScreen") ?? true) == false
            }, seconds: 4.0)
            guard left else {
                return .failure(.badMessage, message: "\(appName) did not leave full screen")
            }
        }
        running.activate(options: [.activateAllWindows])
        try? await Task.sleep(for: .milliseconds(140))
        guard let startFrame = WindowAX.frame(of: window),
              let area = WindowAX.visibleArea(for: startFrame)
        else {
            return .failure(.badMessage, message: "\(appName) has no visible window area")
        }
        let wanted: CGRect
        if layout == .center {
            let size = startFrame.size
            wanted = CGRect(
                x: area.midX - size.width / 2,
                y: area.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        } else if let frame = layout.frame(in: area) {
            wanted = frame
        } else {
            return .badArguments("layout is not supported")
        }
        // Set size and origin; some apps accept only an edge against the
        // screen or keep a minimum size, so verify the frame they produce.
        _ = WindowAX.setSize(wanted.size, on: window)
        _ = WindowAX.setPosition(wanted.origin, on: window)
        _ = await waitFor({
            guard let now = WindowAX.frame(of: window) else { return false }
            return abs(now.minX - wanted.minX) <= 24 && abs(now.minY - wanted.minY) <= 24
                && abs(now.width - wanted.width) <= 24 && abs(now.height - wanted.height) <= 24
        }, seconds: 1.2)
        var now = WindowAX.frame(of: window) ?? startFrame
        if abs(now.minX - wanted.minX) > 24 || abs(now.minY - wanted.minY) > 24
            || abs(now.width - wanted.width) > 24 || abs(now.height - wanted.height) > 24
        {
            _ = WindowAX.setPosition(wanted.origin, on: window)
            _ = WindowAX.setSize(wanted.size, on: window)
            try? await Task.sleep(for: .milliseconds(160))
            now = WindowAX.frame(of: window) ?? now
        }
        let placed = abs(now.minX - wanted.minX) <= 24 && abs(now.minY - wanted.minY) <= 24
            && abs(now.width - wanted.width) <= 24 && abs(now.height - wanted.height) <= 24
        if placed {
            return ToolResult(ok: true, output: .string("\(appName) is \(layout.label) now at \(Int(now.minX)),\(Int(now.minY)),\(Int(now.width))x\(Int(now.height)) (checked)."))
        }
        // A window that keeps its own size can still sit against the requested side.
        let zone = layout.frame(in: area) ?? area
        let isRight = layout == .right || layout == .topRight || layout == .bottomRight
        let isBottom = layout == .bottom || layout == .bottomLeft || layout == .bottomRight
        let onSide = isRight ? abs(now.maxX - area.maxX) <= 24 : abs(now.minX - area.minX) <= 24
        let onEnd = isBottom ? abs(now.maxY - area.maxY) <= 24 : abs(now.minY - area.minY) <= 24
        if onSide && onEnd && now.intersects(zone) {
            return ToolResult(ok: true, output: .string("\(appName) is \(layout.label) now at \(Int(now.minX)),\(Int(now.minY)),\(Int(now.width))x\(Int(now.height)) (checked; kept its own size)."))
        }
        return .failure(.badMessage, message: "\(appName)'s window did not move: still \(Int(now.minX)),\(Int(now.minY)),\(Int(now.width))x\(Int(now.height))")
    }
}


/// `window.focus`: bring an app or one of its windows to the front.
@MainActor
public final class WindowFocusTool: ToolHandling {
    public let name = "window.focus"
    private let permissions: any ToolPermissions
    private let sleeper: ToolSleeper

    public init(permissions: any ToolPermissions, sleeper: ToolSleeper = .live) {
        self.permissions = permissions
        self.sleeper = sleeper
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else { return .permissionMissing("accessibility") }
        let appName = args["app"]?.stringValue
        let wantedTitle = args["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let running = WindowAX.runningApp(named: appName) else {
            return .badArguments(appName == nil ? "no frontmost app" : "app is not running")
        }
        let pid = running.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        running.unhide()
        running.activate(options: [.activateAllWindows])
        let appLabel = running.localizedName ?? appName ?? "The app"
        var raised = false
        if let title = wantedTitle, !title.isEmpty {
            let windows = WindowAX.windows(of: axApp)
            if let window = windows.first(where: {
                WindowAX.title(of: $0).localizedCaseInsensitiveContains(title)
            }) {
                if WindowAX.bool(window, kAXMinimizedAttribute) == true {
                    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
            }
        }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
            await sleeper.sleep(.milliseconds(80))
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if front {
            let suffix = raised ? " with the matching window raised" : ""
            return ToolResult(ok: true, output: .string("\(appLabel) is in front\(suffix)."))
        }
        return ToolResult(ok: true, output: .string("\(appLabel) was activated, but another app is still in front."))
    }
}
