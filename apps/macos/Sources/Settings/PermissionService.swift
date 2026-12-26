import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Shared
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

public extension PermissionState {
    /// Accessibility and Screen Recording only report allowed or not. Until
    /// Flash has prompted once, "not allowed" means "not asked yet", so the
    /// row asks (and macOS adds Flash to its list) instead of sending the user
    /// to a System Settings page where Flash isn't listed yet.
    init(trusted: Bool, prompted: Bool) {
        if trusted {
            self = .granted
        } else {
            self = prompted ? .denied : .notDetermined
        }
    }
}

@MainActor
public final class SystemPermissionService: PermissionService {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func current() -> PermissionSnapshot {
        let prompted = Set(SettingsKeys.permissionsPrompted.read(from: defaults))
        return PermissionSnapshot(
            accessibility: PermissionState(
                trusted: AXIsProcessTrusted(),
                prompted: prompted.contains(PermissionKind.accessibility.rawValue)
            ),
            // CGPreflight cannot tell "never asked" from "denied"; always offer
            // Allow so the ScreenCaptureKit request can register Flash in the
            // System Settings list.
            screenRecording: PermissionState(
                trusted: CGPreflightScreenCaptureAccess(),
                prompted: false
            ),
            microphone: PermissionState(avStatus: AVCaptureDevice.authorizationStatus(for: .audio)),
            speechRecognition: PermissionState(
                speechStatus: SFSpeechRecognizer.authorizationStatus()
            )
        )
    }

    public func request(_ kind: PermissionKind) async {
        FlashLog.permissions.info("request kind=\(kind.rawValue, privacy: .public)")
        markPrompted(kind)
        switch kind {
        case .accessibility:
            // kAXTrustedCheckOptionPrompt's documented value; the SDK imports
            // it as a mutable C global, which Swift 6 won't read from here.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            // A real capture attempt is what makes TCC list Flash in System
            // Settings and show its prompt. Listing shareable content alone
            // does not register the app, so ask for a tiny screenshot too.
            if let content = try? await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            ), let display = content.displays.first {
                let configuration = SCStreamConfiguration()
                configuration.width = 2
                configuration.height = 2
                let filter = SCContentFilter(display: display, excludingWindows: [])
                _ = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                )
            }
        case .microphone:
            // Both handlers run on system queues; see CallbackBridge.
            _ = await CallbackBridge.value { done in
                AVCaptureDevice.requestAccess(for: .audio, completionHandler: done)
            }
        case .speechRecognition:
            _ = await CallbackBridge.value { done in
                SFSpeechRecognizer.requestAuthorization(done)
            }
        }
    }

    private func markPrompted(_ kind: PermissionKind) {
        var prompted = SettingsKeys.permissionsPrompted.read(from: defaults)
        guard !prompted.contains(kind.rawValue) else { return }
        prompted.append(kind.rawValue)
        SettingsKeys.permissionsPrompted.write(prompted, to: defaults)
    }

    public func openSettings(for kind: PermissionKind) {
        FlashLog.permissions.info("open settings kind=\(kind.rawValue, privacy: .public)")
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
