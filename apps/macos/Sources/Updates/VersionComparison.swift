import Foundation

/// Compares dotted version strings and numeric build numbers without Sparkle,
/// so feed selection and channel rules can be tested on their own.
public enum VersionComparison {
    /// Compares two marketing versions with SemVer rules: dotted numbers are
    /// compared numerically (`0.10.0` is newer than `0.9.0`), missing
    /// components count as zero, and a pre-release (`1.0.0-beta.2`) is older
    /// than its release (`1.0.0`).
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = parse(lhs)
        let right = parse(rhs)
        let core = compareCore(left.core, right.core)
        if core != .orderedSame {
            return core
        }
        return comparePreRelease(left.preRelease, right.preRelease)
    }

    /// Compares `CFBundleVersion` values, which Flash numbers with the run number.
    public static func compareBuilds(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = Int(left), let b = Int(right) {
            if a == b { return .orderedSame }
            return a < b ? .orderedAscending : .orderedDescending
        }
        return compare(left, right)
    }

    static func components(_ version: String) -> [Int] {
        parse(version).core
    }

    static func buildNumber(_ value: String) -> Int {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(trimmed) ?? 0
    }

    private static func parse(_ version: String) -> (core: [Int], preRelease: [String]) {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        // Build metadata (`+abc`) never changes precedence.
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreText = parts.first.map(String.init) ?? ""
        let preReleaseText = parts.count > 1 ? String(parts[1]) : ""
        let core = coreText
            .split(separator: ".", omittingEmptySubsequences: false)
            .map { part -> Int in
                let digits = part.prefix { $0.isNumber }
                return Int(digits) ?? 0
            }
        let preRelease = preReleaseText.isEmpty
            ? []
            : preReleaseText.split(separator: ".").map(String.init)
        return (core, preRelease)
    }

    private static func compareCore(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b {
                return a < b ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }

    private static func comparePreRelease(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        if lhs.isEmpty || rhs.isEmpty {
            if lhs.isEmpty && rhs.isEmpty { return .orderedSame }
            // A release is newer than any pre-release of the same version.
            return lhs.isEmpty ? .orderedDescending : .orderedAscending
        }
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            guard index < lhs.count else { return .orderedAscending }
            guard index < rhs.count else { return .orderedDescending }
            let a = lhs[index]
            let b = rhs[index]
            if a == b { continue }
            switch (Int(a), Int(b)) {
            case let (x?, y?):
                return x < y ? .orderedAscending : .orderedDescending
            case (_?, nil):
                // Numeric identifiers have lower precedence than alphanumeric ones.
                return .orderedAscending
            case (nil, _?):
                return .orderedDescending
            default:
                return a < b ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }
}
