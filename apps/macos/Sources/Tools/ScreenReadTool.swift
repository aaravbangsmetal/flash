import Foundation
import Shared

/// `screen.read`: the app header, then compact text of the front window (or a
/// named running app) with `#N` references and element frames kept consistent
/// with the store used by later actions.
@MainActor
public final class ScreenReadTool: ToolHandling {
    public let name = "screen.read"
    private let permissions: any ToolPermissions
    private let store: ElementStore
    private let reader: any AXTreeReading
    private let appPID: @MainActor (String?) -> Int32?
    private let appInfo: @MainActor (Int32) -> ScreenAppInfo?
    private let sleeper: ToolSleeper

    public init(
        permissions: any ToolPermissions,
        store: ElementStore,
        reader: any AXTreeReading = LiveAXTreeReader(),
        appPID: @escaping @MainActor (String?) -> Int32? = { SystemAppLookup.pid(forApp: $0) },
        appInfo: @escaping @MainActor (Int32) -> ScreenAppInfo? = {
            SystemAppLookup.info(forPID: $0)
        },
        sleeper: ToolSleeper = .live
    ) {
        self.permissions = permissions
        self.store = store
        self.reader = reader
        self.appPID = appPID
        self.appInfo = appInfo
        self.sleeper = sleeper
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else {
            return .permissionMissing("accessibility")
        }
        var appName: String?
        if let raw = args["app"] {
            guard let name = raw.stringValue else {
                return .badArguments("app must be a string")
            }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .badArguments("app must not be empty")
            }
            appName = trimmed
        }
        let depth: Int
        if let raw = args["depth"] {
            guard let value = raw.intValue else {
                return .badArguments("depth must be an integer")
            }
            depth = min(max(value, 1), ToolLimits.maxScreenDepth)
        } else {
            depth = ToolLimits.defaultScreenDepth
        }
        guard let pid = appPID(appName) else {
            if let appName {
                return .badArguments("app \"\(appName)\" is not running; call window_list to see open apps")
            }
            return .badArguments("no frontmost app; call window_list to see open apps")
        }
        // A just-opened app may not have its window yet; give it a moment
        // rather than telling the model there is nothing to read.
        var read = await reader.read(pid: pid, maxDepth: depth, maxNodes: ToolLimits.maxObservedNodes)
        var polls = 0
        while read == nil, polls < ToolLimits.maxWindowPolls {
            polls += 1
            await sleeper.sleep(.milliseconds(ToolLimits.windowPollMilliseconds))
            read = await reader.read(pid: pid, maxDepth: depth, maxNodes: ToolLimits.maxObservedNodes)
        }
        guard let read else {
            // The previous read's references must not survive a failed read.
            store.removeAll()
            let name = appName ?? "the frontmost app"
            return .badArguments("\(name) has no window to read")
        }
        let compacted = AXCompactor.compact(
            read.tree,
            limits: AXCompactLimits(maxDepth: depth, maxNodes: ToolLimits.maxScreenNodes)
        )
        var references: [String: AXElementBox] = [:]
        var frames: [Int: CGPoint] = [:]
        collectCenters(read.tree, into: &frames)
        var centers: [String: CGPoint] = [:]
        var pids: [String: Int32] = [:]
        for (reference, nodeID) in compacted.references {
            if let box = read.elements[nodeID] {
                references["#\(reference)"] = box
                pids["#\(reference)"] = pid
            }
            if let center = frames[nodeID] {
                centers["#\(reference)"] = center
            }
        }
        store.replace(references, centers: centers, pids: pids)
        var lines: [String] = []
        if let app = appInfo(pid), let header = ScreenReadHeader.line(name: app.name, bundleID: app.bundleID) {
            lines.append(header)
        }
        if !compacted.text.isEmpty {
            lines.append(compacted.text)
        }
        return ToolResult(ok: true, output: .string(lines.joined(separator: "\n")))
    }

    private func collectCenters(_ node: AXNode, into frames: inout [Int: CGPoint]) {
        if let frame = node.frame {
            frames[node.id] = frame.center
        }
        for child in node.children {
            collectCenters(child, into: &frames)
        }
    }
}
