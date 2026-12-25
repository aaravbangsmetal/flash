import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Speech

/// The four system permissions Flash needs before a session can run.
public enum PermissionKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case accessibility
    case screenRecording
    case microphone
    case speechRecognition

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        case .microphone: "Microphone"
        case .speechRecognition: "Speech Recognition"
        }
    }

    public var purpose: String {
        switch self {
        case .accessibility: "Press buttons, set text and read windows."
        case .screenRecording: "See the screen when its text isn't enough."
        case .microphone: "Hear you when a session starts."
        case .speechRecognition: "Turn your speech into text on this Mac."
        }
    }

    public var systemImage: String {
        switch self {
        case .accessibility: "accessibility"
        case .screenRecording: "rectangle.dashed"
        case .microphone: "mic.fill"
        case .speechRecognition: "waveform"
        }
    }
}

public enum PermissionState: String, Sendable, Equatable, CaseIterable {
    case granted
    case denied
    case notDetermined

    public var isGranted: Bool { self == .granted }

    public var label: String {
        switch self {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        }
    }

    public var systemImage: String {
        switch self {
        case .granted: "checkmark.circle.fill"
        case .denied: "exclamationmark.circle.fill"
        case .notDetermined: "questionmark.circle.fill"
        }
    }

    public init(avStatus: AVAuthorizationStatus) {
        switch avStatus {
        case .authorized: self = .granted
        case .denied, .restricted: self = .denied
        case .notDetermined: self = .notDetermined
        @unknown default: self = .denied
        }
    }

    public init(speechStatus: SFSpeechRecognizerAuthorizationStatus) {
        switch speechStatus {
        case .authorized: self = .granted
        case .denied, .restricted: self = .denied
        case .notDetermined: self = .notDetermined
        @unknown default: self = .denied
        }
    }
}

public struct PermissionSnapshot: Equatable, Sendable {
    public var accessibility: PermissionState
    public var screenRecording: PermissionState
    public var microphone: PermissionState
    public var speechRecognition: PermissionState

    public init(
        accessibility: PermissionState,
        screenRecording: PermissionState,
        microphone: PermissionState,
        speechRecognition: PermissionState
    ) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.microphone = microphone
        self.speechRecognition = speechRecognition
    }

    public func state(for kind: PermissionKind) -> PermissionState {
        switch kind {
        case .accessibility: accessibility
        case .screenRecording: screenRecording
        case .microphone: microphone
        case .speechRecognition: speechRecognition
        }
    }

    public static let allGranted = PermissionSnapshot(
        accessibility: .granted,
        screenRecording: .granted,
        microphone: .granted,
        speechRecognition: .granted
    )
}

/// Reads and requests the system permissions. The app uses the system
/// implementation; tests and renders inject a scripted one.
@MainActor
public protocol PermissionService: AnyObject {
    func current() -> PermissionSnapshot
    func request(_ kind: PermissionKind) async
    func openSettings(for kind: PermissionKind)
}

@MainActor
public final class SystemPermissionService: PermissionService {
    public init() {}

    public func current() -> PermissionSnapshot {
        PermissionSnapshot(
            accessibility: AXIsProcessTrusted() ? .granted : .denied,
            screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .denied,
            microphone: PermissionState(avStatus: AVCaptureDevice.authorizationStatus(for: .audio)),
            speechRecognition: PermissionState(
                speechStatus: SFSpeechRecognizer.authorizationStatus()
            )
        )
    }

    public func request(_ kind: PermissionKind) async {
        switch kind {
        case .accessibility:
            // kAXTrustedCheckOptionPrompt's documented value; the SDK imports
            // it as a mutable C global, which Swift 6 won't read from here.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .microphone:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    continuation.resume()
                }
            }
        case .speechRecognition:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in
                    continuation.resume()
                }
            }
        }
    }

    public func openSettings(for kind: PermissionKind) {
        if let url = Self.settingsURL(for: kind) {
            NSWorkspace.shared.open(url)
        }
    }

    /// The Privacy & Security pane for each permission.
    public static func settingsURL(for kind: PermissionKind) -> URL? {
        let anchor: String
        switch kind {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .speechRecognition: anchor = "Privacy_SpeechRecognition"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }
}
