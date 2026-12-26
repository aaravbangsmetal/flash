import Foundation

/// Which non-default Sparkle channels an app version may see. The default
/// channel is always visible to Sparkle, so this returns only extras.
public enum UpdateChannelPolicy {
    /// 0.x previews and dotted pre-releases also get the `beta` channel.
    /// Stable releases (`1.0.0` and later) only get the default channel.
    /// `scripts/package` writes the same rule into the generated appcast.
    public static func allowedChannels(forVersion version: String) -> Set<String> {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let major = VersionComparison.components(trimmed).first ?? 0
        let isPrerelease = trimmed.contains("-")
        if major == 0 || isPrerelease {
            return ["beta"]
        }
        return []
    }

    /// The appcast channel a release is published to: `beta` for previews,
    /// `nil` (the default channel) for stable releases.
    public static func channel(forVersion version: String) -> String? {
        allowedChannels(forVersion: version).contains("beta") ? "beta" : nil
    }
}

/// Picks the newest appcast item that this build can install, mirroring the
/// rules Sparkle applies to channel, OS, architecture and build number.
public enum UpdateSelector {
    public static func bestItem(
        in appcast: Appcast,
        currentBuild: String,
        currentSystemVersion: String,
        architecture: String = "arm64",
        allowedChannels: Set<String>
    ) -> AppcastItem? {
        appcast.items
            .filter { item in
                item.isInstallable
                    && isChannelAllowed(item.channel, allowedChannels: allowedChannels)
                    && isSystemAllowed(item.minimumSystemVersion, current: currentSystemVersion)
                    && isArchitectureAllowed(item.hardwareRequirements, architecture: architecture)
                    && VersionComparison.compareBuilds(item.version, currentBuild) == .orderedDescending
            }
            .max { lhs, rhs in
                let build = VersionComparison.compareBuilds(lhs.version, rhs.version)
                if build != .orderedSame {
                    return build == .orderedAscending
                }
                return VersionComparison.compare(lhs.shortVersion, rhs.shortVersion) == .orderedAscending
            }
    }

    static func isChannelAllowed(_ channel: String?, allowedChannels: Set<String>) -> Bool {
        guard let channel, !channel.isEmpty, channel != "default" else { return true }
        return allowedChannels.contains(channel)
    }

    static func isSystemAllowed(_ minimum: String?, current: String) -> Bool {
        guard let minimum, !minimum.isEmpty else { return true }
        return VersionComparison.compare(current, minimum) != .orderedAscending
    }

    static func isArchitectureAllowed(_ requirements: String?, architecture: String) -> Bool {
        guard let requirements, !requirements.isEmpty else { return true }
        let required = requirements
            .lowercased()
            .split { $0 == "," || $0 == " " }
            .map(String.init)
        return required.contains(architecture.lowercased())
    }
}
