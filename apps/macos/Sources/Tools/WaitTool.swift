import Foundation
import Shared

/// `wait`: sleep up to five seconds, or poll until a target can be resolved.
@MainActor
public final class WaitTool: ToolHandling {
    public let name = "wait"
    private let permissions: any ToolPermissions
    private let sleeper: ToolSleeper
    private let probe: @MainActor (ScreenTarget) async -> Bool

    public init(
        permissions: any ToolPermissions,
        sleeper: ToolSleeper = .live,
        probe: @escaping @MainActor (ScreenTarget) async -> Bool
    ) {
        self.permissions = permissions
        self.sleeper = sleeper
        self.probe = probe
    }

    public convenience init(
        permissions: any ToolPermissions,
        store: ElementStore,
        sleeper: ToolSleeper = .live
    ) {
        self.init(permissions: permissions, sleeper: sleeper) { target in
            await AXTarget.probe(target, in: store)
        }
    }

    public func run(args: JSONObject) async -> ToolResult {
        let hasUntil = args["until"] != nil
        let hasMilliseconds = args["ms"] != nil
        if hasUntil && hasMilliseconds {
            return .badArguments("give ms or until, not both")
        }
        if !hasUntil && !hasMilliseconds {
            return .badArguments("give ms or until")
        }
        if let raw = args["ms"] {
            guard let ms = raw.intValue else {
                return .badArguments("ms must be an integer")
            }
            let clamped = min(max(ms, 0), ToolLimits.maxWaitMilliseconds)
            if clamped > 0 {
                await sleeper.sleep(.milliseconds(clamped))
            }
            return ToolResult(ok: true)
        }
        guard let until = args["until"]?.objectValue,
              let target = TargetParser.parse(until["target"])
        else {
            return .badArguments("until must be {target}")
        }
        guard permissions.hasAccessibility else {
            return .permissionMissing("accessibility")
        }
        for attempt in 0..<ToolLimits.maxWaitPolls {
            if await probe(target) {
                return ToolResult(ok: true)
            }
            if attempt + 1 < ToolLimits.maxWaitPolls {
                await sleeper.sleep(.milliseconds(ToolLimits.waitPollMilliseconds))
            }
        }
        return .failure(.badMessage, message: "timed out waiting for target")
    }
}
