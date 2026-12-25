import AppKit
import Foundation

/// Finds a running app's process for `screen.read`. Only running apps can be
/// read through Accessibility; names are matched against what the system
/// reports, never a built-in list.
@MainActor
public enum SystemAppLookup {
    public static func pid(forApp name: String?) -> Int32? {
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let bent = trimmed.hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
            if let app = NSWorkspace.shared.runningApplications.first(where: { matches($0, name: trimmed, bare: bent) }) {
                return app.processIdentifier
            }
            return nil
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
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

    nonisolated static func urlInApplicationDirectories(name: String) -> URL? {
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
