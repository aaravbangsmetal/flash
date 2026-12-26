import AppKit
import Foundation
import Shared

/// `app.open`: open an app by name or bundle identifier through NSWorkspace,
/// then wait until it is frontmost. The model usually calls `screen.read`
/// next, and that reads whatever app is in front, so returning before the
/// new app arrives would describe the wrong window.
@MainActor
public final class AppOpenTool: ToolHandling {
    public let name = "app.open"

    /// Opens the app at a URL and returns its process.
    public typealias Launcher = @MainActor (URL) async throws -> Int32
    public typealias Resolver = @MainActor (_ name: String?, _ bundleID: String?) async -> URL?

    private let resolve: Resolver
    private let launch: Launcher
    private let frontmostPID: @MainActor () -> Int32?
    private let sleeper: ToolSleeper
    /// Apps from Settings › Control's never-touch list, by name or bundle id.
    private let blockedApps: @MainActor () -> [String]

    public init(
        resolve: Resolver? = nil,
        launch: Launcher? = nil,
        frontmostPID: (@MainActor () -> Int32?)? = nil,
        sleeper: ToolSleeper = .live,
        blockedApps: @escaping @MainActor () -> [String] = { [] }
    ) {
        self.resolve = resolve ?? { name, bundleID in
            if let bundleID {
                return AppLocator.url(forBundleID: bundleID)
            }
            if let name {
                return await AppLocator.url(forName: name)
            }
            return nil
        }
        self.launch = launch ?? { url in
            // An app that is already open is brought to the front rather than
            // opened again; this keeps a running browser's existing windows.
            let target = url.standardizedFileURL
            if let running = NSWorkspace.shared.runningApplications.first(where: { app in
                app.bundleURL?.standardizedFileURL == target
                    || app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == target.resolvingSymlinksInPath().standardizedFileURL
            }) {
                running.unhide()
                running.activate(options: [.activateAllWindows])
                return running.processIdentifier
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return app.processIdentifier
        }
        self.frontmostPID = frontmostPID ?? {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        self.sleeper = sleeper
        self.blockedApps = blockedApps
    }

    public func run(args: JSONObject) async -> ToolResult {
        let name = args["name"]?.stringValue
        let bundleID = args["bundle_id"]?.stringValue
        if args["name"] != nil, name == nil {
            return .badArguments("name must be a string")
        }
        if args["bundle_id"] != nil, bundleID == nil {
            return .badArguments("bundle_id must be a string")
        }
        guard (name != nil) != (bundleID != nil) else {
            return .badArguments("give exactly one of name or bundle_id")
        }
        guard let url = await resolve(name, bundleID) else {
            return .badArguments("app not found")
        }
        // The core matches blocked apps it can see; only the app can resolve a
        // display name to a bundle id, so check the resolved app here too.
        if Self.isBlocked(url: url, name: name, bundleID: bundleID, blocked: blockedApps()) {
            return .failure(.badMessage, message: "app is on the never-touch list")
        }
        let pid: Int32
        do {
            pid = try await launch(url)
        } catch {
            return .failure(.badMessage, message: "could not open app")
        }
        for _ in 0..<ToolLimits.maxActivationPolls {
            if frontmostPID() == pid {
                return ToolResult(ok: true)
            }
            await sleeper.sleep(.milliseconds(ToolLimits.activationPollMilliseconds))
        }
        if frontmostPID() == pid {
            return ToolResult(ok: true)
        }
        // It opened, but macOS kept another app in front. Say so, so the
        // model doesn't act on the wrong window.
        return ToolResult(ok: true, output: .string("opened, but another app is still in front"))
    }

    /// True when the app at `url` or the requested name matches the list, after
    /// dropping surrounding space and a trailing `.app` and ignoring case.
    static func isBlocked(
        url: URL,
        name: String?,
        bundleID: String?,
        blocked: [String]
    ) -> Bool {
        let blocked = blocked.map(normalize).filter { !$0.isEmpty }
        guard !blocked.isEmpty else { return false }
        var candidates: [String] = []
        if let name { candidates.append(name) }
        if let bundleID { candidates.append(bundleID) }
        let bundle = Bundle(url: url)
        if let id = bundle?.bundleIdentifier { candidates.append(id) }
        if let display = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String {
            candidates.append(display)
        }
        if let short = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String {
            candidates.append(short)
        }
        candidates.append(url.deletingPathExtension().lastPathComponent)
        return candidates.contains { blocked.contains(normalize($0)) }
    }

    static func normalize(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasSuffix(".app") {
            trimmed.removeLast(4)
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
