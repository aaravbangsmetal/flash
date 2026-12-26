import AppKit
import CoreGraphics
import Foundation

/// The app identity `screen.read` writes in its first line.
public struct ScreenAppInfo: Equatable, Sendable {
    public let name: String
    public let bundleID: String

    public init(name: String, bundleID: String) {
        self.name = name
        self.bundleID = bundleID
    }
}

/// Finds a running app's process for `screen.read`. Only running apps can be
/// read through Accessibility; names are matched against what the system
/// reports, never a built-in list.
@MainActor
public enum SystemAppLookup {
    public static func pid(forApp name: String?) -> Int32? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if isBrowserRole(trimmed), let app = browser() {
                return app.processIdentifier == ownPID ? nil : app.processIdentifier
            }
            let bent = trimmed.hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
            if let app = NSWorkspace.shared.runningApplications.first(where: { matches($0, name: trimmed, bare: bent) }) {
                let pid = app.processIdentifier
                return pid == ownPID ? nil : pid
            }
            return nil
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let front, front != ownPID { return front }
        // Flash is an accessory app; its Settings window can be frontmost
        // while the user is working in another app. Read the topmost other
        // app instead of Flash's own SwiftUI windows (which must never be
        // traversed from the Accessibility background queue).
        return topmostOtherAppPID(excluding: ownPID) ?? front
    }

    /// A generic word for the user's web browser, not an app name. Resolved
    /// from the system's own list of apps that can open an http link, so no
    /// browser is named here.
    public static func isBrowserRole(_ name: String) -> Bool {
        let words = name.lowercased().split { !$0.isLetter }.map(String.init)
        return words == ["browser"]
            || words == ["my", "browser"]
            || words == ["the", "browser"]
            || words == ["web", "browser"]
            || words == ["default", "browser"]
    }

    /// A running browser that can open an http link, preferring the frontmost.
    public static func browser() -> NSRunningApplication? {
        guard let probe = URL(string: "https://example.com") else { return nil }
        let handlers = Set(
            NSWorkspace.shared.urlsForApplications(toOpen: probe).map { $0.standardizedFileURL }
        )
        let own = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular
                && app.processIdentifier != own
                && !app.isTerminated
                && app.bundleURL.map { handlers.contains($0.standardizedFileURL) } == true
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           running.contains(where: { $0.processIdentifier == front.processIdentifier }) {
            return front
        }
        return running.first
    }

    private static func topmostOtherAppPID(excluding ownPID: Int32) -> Int32? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        for window in list {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let owner = window[kCGWindowOwnerPID as String] as? Int32,
                  owner != ownPID,
                  let app = NSRunningApplication(processIdentifier: owner),
                  app.activationPolicy == .regular
            else { continue }
            return owner
        }
        return nil
    }

    /// The localized name and bundle id the system reports for a process, or
    /// nil when either is missing so `screen.read` omits the header.
    public static func info(forPID pid: Int32) -> ScreenAppInfo? {
        guard let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              !bundleID.isEmpty
        else { return nil }
        let name = app.localizedName
            ?? app.bundleURL?.deletingPathExtension().lastPathComponent
            ?? ""
        guard !name.isEmpty else { return nil }
        return ScreenAppInfo(name: name, bundleID: bundleID)
    }

    static func matches(_ app: NSRunningApplication, name: String, bare: String) -> Bool {
        if let bundleID = app.bundleIdentifier,
           bundleID.caseInsensitiveCompare(name) == .orderedSame
        {
            return true
        }
        if let localized = app.localizedName,
           localized.caseInsensitiveCompare(bare) == .orderedSame
        {
            return true
        }
        if let url = app.bundleURL {
            let file = url.deletingPathExtension().lastPathComponent
            if file.caseInsensitiveCompare(bare) == .orderedSame { return true }
        }
        return false
    }
}

/// Resolves an app name or bundle identifier to an application URL through
/// AppKit and the system's application folders.
@MainActor
public enum AppLocator {
    public static func url(forBundleID id: String) -> URL? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)
    }

    public static func url(forName name: String) async -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bare = trimmed.hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
        guard isPlainAppName(bare) else { return nil }
        if SystemAppLookup.isBrowserRole(trimmed), let url = SystemAppLookup.browser()?.bundleURL {
            return url
        }
        if let running = NSWorkspace.shared.runningApplications.first(where: { app in
            SystemAppLookup.matches(app, name: trimmed, bare: bare)
        }), let url = running.bundleURL {
            return url
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            return url
        }
        return await Task.detached(priority: .userInitiated) {
            Self.urlInApplicationDirectories(name: bare)
        }.value
    }

    nonisolated static func applicationDirectories() -> [URL] {
        let fileManager = FileManager.default
        var directories: [URL] = []
        let domains: [FileManager.SearchPathDomainMask] = [
            .localDomainMask,
            .userDomainMask,
            .systemDomainMask,
        ]
        func add(_ url: URL) {
            if !directories.contains(url) { directories.append(url) }
        }
        for domain in domains {
            if let url = try? fileManager.url(
                for: .applicationDirectory,
                in: domain,
                appropriateFor: nil,
                create: false
            ) {
                add(url)
            }
        }
        for url in directories {
            add(url.appendingPathComponent("Utilities", isDirectory: true))
        }
        return directories
    }

    /// A plain app name only: path syntax could escape the application folders.
    nonisolated static func isPlainAppName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return false }
        return !trimmed.contains { character in
            character == "/" || character == "\\" || character == ":" || character == "\0"
        }
    }

    nonisolated static func urlInApplicationDirectories(name: String) -> URL? {
        guard Self.isPlainAppName(name) else { return nil }
        let fileManager = FileManager.default
        let directories = applicationDirectories()
        for directory in directories {
            let direct = directory.appendingPathComponent("\(name).app", isDirectory: true)
            if fileManager.fileExists(atPath: direct.path) { return direct }
        }
        for directory in directories {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) else { continue }
            if let match = entries.first(where: { entry in
                entry.pathExtension == "app"
                    && entry.deletingPathExtension().lastPathComponent
                        .caseInsensitiveCompare(name) == .orderedSame
            }) {
                return match
            }
        }
        return nil
    }
}
