import Foundation

/// What a session start does next about permissions.
public enum SessionPermissionStep: Equatable, Sendable {
    /// Show the system prompt for this permission, then check again.
    case request(PermissionKind)
    /// This permission is still missing: name it in the notch and wait.
    case missing(PermissionKind)
    case ready
}

/// The permissions a voice session needs, in the order Flash asks for them.
///
/// Microphone and Speech Recognition come first: their prompts appear in
/// place, and without them there is no turn at all. Accessibility comes last
/// because granting it means a trip to System Settings; asking for it after
/// the in-place prompts means the user comes back to a session that is ready.
/// Screen Recording isn't required: only `screen.shot` needs it, and that tool
/// reports `permission_missing` itself.
public enum SessionPermissions {
    public static let requestOrder: [PermissionKind] = [
        .microphone,
        .speechRecognition,
        .accessibility,
    ]

    /// Each permission is asked at most once per session start; after that,
    /// a missing one is reported instead of prompting again.
    public static func next(
        in snapshot: PermissionSnapshot,
        requested: Set<PermissionKind>
    ) -> SessionPermissionStep {
        for kind in requestOrder {
            switch snapshot.state(for: kind) {
            case .granted:
                continue
            case .notDetermined where !requested.contains(kind):
                return .request(kind)
            case .notDetermined, .denied:
                return .missing(kind)
            }
        }
        return .ready
    }

    /// The notch's line for a missing permission: which one, and where to
    /// allow it (docs/behaviour.md › When something goes wrong).
    public static func notice(for kind: PermissionKind) -> String {
        switch kind {
        case .microphone:
            "Flash needs the Microphone to hear you. Allow it in System Settings › Privacy & Security › Microphone."
        case .speechRecognition:
            "Flash needs Speech Recognition to understand you. Allow it in System Settings › Privacy & Security › Speech Recognition."
        case .accessibility:
            "Flash needs Accessibility to use your apps. Allow it in System Settings › Privacy & Security › Accessibility."
        case .screenRecording:
            "Flash needs Screen Recording to see the screen. Allow it in System Settings › Privacy & Security › Screen & System Audio Recording."
        }
    }
}
