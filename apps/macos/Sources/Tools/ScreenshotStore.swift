import Foundation

/// Temporary files for `screen.shot`. Each file is created with mode 0600 in a
/// 0700 directory under the user's temporary folder; `cleanup()` removes them
/// when the session ends. Stale directories from older runs are removed at
/// launch.
@MainActor
public final class ScreenshotStore {
    public let directory: URL
    private var files: [URL] = []

    public init(directory: URL? = nil) {
        let target = directory ?? Self.defaultDirectory()
        self.directory = target
        let fileManager = FileManager.default
        try? fileManager.createDirectory(
            at: target,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if directory == nil {
            Self.removeStaleDirectories(keeping: target)
        }
    }

    public static func defaultDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Flash", isDirectory: true)
            .appendingPathComponent("shots-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    public func write(_ data: Data) throws -> URL {
        // Session-end cleanup removes the directory, so a later session puts it back.
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let url = directory.appendingPathComponent("shot-\(UUID().uuidString).png")
        let created = FileManager.default.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw CocoaError(.fileWriteUnknown)
        }
        let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        if permissions != 0o600 {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        }
        files.append(url)
        return url
    }

    public func cleanup() {
        for url in files {
            try? FileManager.default.removeItem(at: url)
        }
        files.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Files left by a previous process should not outlive it.
    private static func removeStaleDirectories(keeping current: URL) {
        let parent = current.deletingLastPathComponent()
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries {
            guard entry.lastPathComponent.hasPrefix("shots-"),
                  entry.lastPathComponent != current.lastPathComponent
            else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }
}
