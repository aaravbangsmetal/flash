import AppKit
import CoreGraphics
import Foundation
import Notch
import Onboarding
import Overlay
import Settings
import Shared
import SwiftUI

/// P4.2 accessibility review checks: every VoiceOver label, value, hint,
/// shortcut contract and announcement the notch, overlay, onboarding and
/// Settings depend on. Pure strings and decisions, so no window, VoiceOver or
/// input is ever touched.
@MainActor
enum AccessibilityChecks {
    static func register(in registry: CheckRegistry) {
        registry.add("a11y.notch.states") { try checkNotchStates() }
        registry.add("a11y.notch.steps") { try checkNotchSteps() }
        registry.add("a11y.notch.confirm") { try checkNotchConfirm() }
        registry.add("a11y.notch.announcements") { try checkNotchAnnouncements() }
        registry.add("a11y.overlay.labels") { try checkOverlayLabels() }
        registry.add("a11y.onboarding") { try checkOnboarding() }
        registry.add("a11y.settings.permissions") { try checkPermissionRows() }
        registry.add("a11y.settings.voice") { try checkVoiceLabels() }
        registry.add("a11y.settings.brains") { try checkBrainLabels() }
        registry.add("a11y.settings.controls") { try checkSettingsControls() }
    }

    // MARK: Notch

    private static func checkNotchStates() throws {
        let indicators = NotchIndicator.allCases
        let labels = indicators.map(\.accessibilityLabel)
        for label in labels {
            try expectAccessibility(!label.isEmpty, "empty indicator label")
            try expectAccessibility(label.hasPrefix("Flash is "), "indicator label \(label)")
        }
        try expectAccessibility(Set(labels).count == labels.count, "indicator labels are unique")
        for symbol in indicators.map(\.symbol) {
            try expectAccessibility(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil,
                "missing indicator symbol \(symbol)"
            )
        }

        for state in SessionState.allCases {
            let announcement = NotchAccessibility.stateAnnouncement(from: .idle, to: state)
            if state == .idle {
                try expectAccessibility(announcement == nil, "idle to idle says nothing")
            } else {
                try expectAccessibility(announcement != nil, "entering \(state.rawValue) announces")
            }
            try expectAccessibility(
                NotchAccessibility.stateAnnouncement(from: state, to: state) == nil,
                "same state \(state.rawValue) says nothing"
            )
        }
        try expectAccessibility(
            NotchAccessibility.stateAnnouncement(from: .acting, to: .idle) == "Flash stopped",
            "ending a session announces it stopped"
        )

        try expectAccessibility(!NotchAccessibility.stepsLabel.isEmpty, "steps container label")
        try expectAccessibility(!NotchAccessibility.stopLabel.isEmpty, "stop label")
        try expectAccessibility(
            NotchAccessibility.stopHint.contains("Escape twice"),
            "stop hint names Esc Esc"
        )
        try expectAccessibility(
            NotchAccessibility.titleLabel("Open Notes", placeholder: false).contains("Open Notes"),
            "request label keeps the request"
        )
        try expectAccessibility(
            NotchAccessibility.titleLabel("Open Notes", placeholder: false).hasPrefix("Request:"),
            "request label names the request"
        )
        try expectAccessibility(
            NotchAccessibility.titleLabel("Working on it", placeholder: true) == "Working on it",
            "placeholder title stays as written"
        )
        try expectAccessibility(
            NotchAccessibility.answerLabel("Done.") == "Answer: Done.",
            "answer label"
        )
    }

    private static func checkNotchSteps() throws {
        let statuses = StepStatus.allCases.map(NotchAccessibility.stepStatusLabel)
        try expectAccessibility(Set(statuses).count == statuses.count, "status labels are unique")
        try expectAccessibility(statuses.allSatisfy { !$0.isEmpty }, "status labels are not empty")

        let announcements = StepStatus.allCases.map {
            NotchAccessibility.stepAnnouncement(label: "Open Notes", status: $0)
        }
        try expectAccessibility(
            Set(announcements).count == announcements.count,
            "each step status sounds different"
        )
        for announcement in announcements {
            try expectAccessibility(announcement.contains("Open Notes"), "step name in \(announcement)")
        }
    }

    private static func checkNotchConfirm() throws {
        try expectAccessibility(
            NotchAccessibility.confirmDenyShortcut.key == .escape,
            "Deny uses Escape"
        )
        try expectAccessibility(
            NotchAccessibility.confirmDenyShortcut.modifiers.isEmpty,
            "Deny is plain Escape"
        )
        try expectAccessibility(
            NotchAccessibility.confirmAllowShortcut.key == .return,
            "Allow uses Return"
        )
        try expectAccessibility(
            NotchAccessibility.confirmAllowShortcut.modifiers == .command,
            "Allow is Command-Return"
        )
        try expectAccessibility(
            NotchAccessibility.denyHint.contains("Escape"),
            "Deny hint names Escape"
        )
        try expectAccessibility(
            NotchAccessibility.allowHint.contains("Command-Return"),
            "Allow hint names Command-Return"
        )
        try expectAccessibility(!NotchAccessibility.confirmCaption.isEmpty, "confirm caption")

        let question = NotchAccessibility.confirmAnnouncement("Send this message to Alex?")
        try expectAccessibility(question.contains("Send this message to Alex?"), "question is read")
        try expectAccessibility(question.contains("Allow") && question.contains("Deny"), "answers named")
        let empty = NotchAccessibility.confirmAnnouncement("   ")
        try expectAccessibility(!empty.isEmpty, "empty question still announces")
        try expectAccessibility(!empty.contains(": ."), "empty question prints no stray punctuation")
    }

    private static func checkNotchAnnouncements() throws {
        try expectAccessibility(
            NotchAccessibility.answerAnnouncement("Done.", speakAnswers: true, answerWith: .both) == nil,
            "a spoken answer is not announced twice"
        )
        try expectAccessibility(
            NotchAccessibility.answerAnnouncement("Done.", speakAnswers: true, answerWith: .voice) == nil,
            "a voice-only answer is not announced twice"
        )
        let screen = NotchAccessibility.answerAnnouncement(
            "Done.",
            speakAnswers: true,
            answerWith: .screen
        )
        try expectAccessibility(screen?.contains("Done.") == true, "a screen answer is announced")
        let silent = NotchAccessibility.answerAnnouncement(
            "Done.",
            speakAnswers: false,
            answerWith: .both
        )
        try expectAccessibility(silent?.contains("Done.") == true, "a silent answer is announced")
        try expectAccessibility(
            NotchAccessibility.answerAnnouncement("  ", speakAnswers: false, answerWith: .both) == nil,
            "empty answer says nothing"
        )
        try expectAccessibility(
            NotchAccessibility.muteAnnouncement(muted: true)
                != NotchAccessibility.muteAnnouncement(muted: false),
            "mute and unmute sound different"
        )
        try expectAccessibility(!NotchAccessibility.muteAnnouncement(muted: true).isEmpty, "mute text")
        try expectAccessibility(
            NotchAccessibility.noticeAnnouncement("Flash needs the Microphone.") == "Flash needs the Microphone.",
            "notice is announced"
        )
        try expectAccessibility(
            NotchAccessibility.noticeAnnouncement("  ") == nil,
            "an empty notice says nothing"
        )

        // The tracker announces each real change once and stays silent on
        // repeats, and a fresh turn or session resets the step memory.
        var tracker = NotchAnnouncementTracker()
        try expectAccessibility(
            tracker.stateChanged(to: .listening) == "Flash is listening",
            "first state announces"
        )
        try expectAccessibility(tracker.stateChanged(to: .listening) == nil, "same state is silent")
        try expectAccessibility(
            tracker.stepChanged(id: "s1", label: "Open Notes", status: .running)
                == "Working: Open Notes",
            "a new step announces"
        )
        try expectAccessibility(
            tracker.stepChanged(id: "s1", label: "Open Notes", status: .running) == nil,
            "a repeated running step is silent"
        )
        try expectAccessibility(
            tracker.stepChanged(id: "s1", label: "Open Notes", status: .done)
                == "Done: Open Notes",
            "a step finishing announces"
        )
        try expectAccessibility(
            tracker.stepChanged(id: "s1", label: "Rename", status: .done) == nil,
            "a label-only change keeps the status quiet"
        )
        try expectAccessibility(
            tracker.stateChanged(to: .idle) == "Flash stopped",
            "ending the session announces"
        )
        try expectAccessibility(
            tracker.stepChanged(id: "s1", label: "Open Notes", status: .done) == "Done: Open Notes",
            "idle forgets the last turn's steps"
        )
        tracker.resetSteps()
        try expectAccessibility(
            tracker.stepChanged(id: "s1", label: "Open Notes", status: .running)
                == "Working: Open Notes",
            "a new turn announces the same step ID again"
        )
    }

    // MARK: Overlay

    private static func checkOverlayLabels() throws {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let style = DrawStyle(size: .medium, color: "blue")
        func mark(_ kind: DrawKind, text: String? = nil) -> OverlayMark {
            OverlayMark(
                id: "m-\(kind.rawValue)",
                kind: kind,
                at: CGPoint(x: 10, y: 20),
                to: kind == .arrow || kind == .circle || kind == .box || kind == .highlight
                    ? CGPoint(x: 60, y: 70)
                    : nil,
                text: text,
                style: style,
                createdAt: date,
                expiresAt: nil
            )
        }

        var labels: [String] = []
        for kind in [DrawKind.arrow, .circle, .box, .highlight] {
            let label = OverlayAccessibility.markLabel(mark(kind))
            try expectAccessibility(label.hasPrefix("Flash "), "mark label names Flash: \(label)")
            labels.append(label)
        }
        try expectAccessibility(Set(labels).count == labels.count, "each mark kind sounds different")

        let textMark = OverlayAccessibility.markLabel(mark(.text, text: "Note this"))
        try expectAccessibility(textMark.contains("Note this"), "a text mark reads its text")
        let emptyMark = OverlayAccessibility.markLabel(mark(.text, text: "  "))
        try expectAccessibility(!emptyMark.isEmpty, "an empty text mark still has a label")
        try expectAccessibility(textMark != emptyMark, "empty and filled text marks differ")

        let marks = [mark(.arrow), mark(.box), mark(.text, text: "Hi")]
        let all = OverlayAccessibility.markLabels(marks)
        try expectAccessibility(all.count == marks.count, "every mark gets one label")

        try expectAccessibility(
            OverlayAccessibility.textCardLabel("Here's what I found.").contains("Here's what I found."),
            "text card reads its text"
        )
        try expectAccessibility(
            OverlayAccessibility.cursorLabel("Click Send").contains("Click Send"),
            "cursor label reads its text"
        )
        try expectAccessibility(
            OverlayAccessibility.cursorLabel("Typing…") != OverlayAccessibility.cursorLabel("Click Send"),
            "different cursor labels differ"
        )
    }

    // MARK: Onboarding

    private static func checkOnboarding() throws {
        let steps = OnboardingStep.allCases
        let headlines = steps.map(OnboardingAccessibility.headline(for:))
        try expectAccessibility(Set(headlines).count == headlines.count, "step headings are unique")
        try expectAccessibility(headlines.allSatisfy { !$0.isEmpty }, "step headings not empty")
        try expectAccessibility(
            OnboardingAccessibility.headline(for: .welcome) == "Welcome to Flash",
            "welcome heading"
        )
        try expectAccessibility(
            OnboardingAccessibility.progressValue(for: .permissions) == "Step 2 of 4",
            "progress value"
        )
        for step in steps {
            let announcement = OnboardingAccessibility.stepAnnouncement(for: step)
            try expectAccessibility(
                announcement.contains("Step \(step.number) of \(OnboardingStep.count)"),
                "announcement names the step: \(announcement)"
            )
            try expectAccessibility(
                announcement.contains(OnboardingAccessibility.headline(for: step)),
                "announcement names the heading: \(announcement)"
            )
        }
        try expectAccessibility(
            OnboardingAccessibility.skipHint.contains("Settings"),
            "skip hint says where everything is"
        )
        try expectAccessibility(!OnboardingAccessibility.progressLabel.isEmpty, "progress label")

        let spoken = OnboardingAccessibility.spoken("Tap ⌃⌥ any time to start.")
        try expectAccessibility(spoken.contains("Control and Option"), "shortcut is spoken in words")
        try expectAccessibility(!spoken.contains("⌃") && !spoken.contains("⌥"), "no glyphs left: \(spoken)")
        try expectAccessibility(
            OnboardingAccessibility.skipShortcut.key == .escape,
            "Skip answers Escape"
        )
        try expectAccessibility(
            OnboardingAccessibility.primaryShortcut.key == .return,
            "Continue and Done answer Return"
        )
    }

    // MARK: Settings

    private static func checkPermissionRows() throws {
        let kinds = PermissionKind.allCases
        let states = PermissionState.allCases

        for kind in kinds {
            let label = SettingsAccessibility.permissionLabel(kind)
            try expectAccessibility(label.contains(kind.title), "row label names \(kind.title)")
            try expectAccessibility(label.contains(kind.purpose), "row label explains \(kind.title)")
        }
        try expectAccessibility(
            Set(kinds.map(SettingsAccessibility.permissionLabel)).count == kinds.count,
            "row labels are unique"
        )

        // Status is always text, never colour alone.
        let statusTexts = states.map(SettingsAccessibility.permissionStatus)
        try expectAccessibility(Set(statusTexts).count == states.count, "status texts differ")
        try expectAccessibility(statusTexts.allSatisfy { !$0.isEmpty }, "status texts not empty")
        try expectAccessibility(statusTexts.contains("Allowed"), "granted reads Allowed")
        try expectAccessibility(statusTexts.contains("Not allowed"), "denied reads Not allowed")

        // Every row's action is unambiguous: it names its permission.
        var actions: [String] = []
        for kind in kinds {
            for state in states where state != .granted {
                let action = SettingsAccessibility.permissionActionLabel(kind: kind, state: state)
                try expectAccessibility(action.contains(kind.title), "action names \(kind.title): \(action)")
                actions.append(action)
                let hint = SettingsAccessibility.permissionActionHint(kind: kind, state: state)
                try expectAccessibility(!hint.isEmpty, "action hint for \(kind.title)")
                try expectAccessibility(hint.contains(kind.title), "hint names \(kind.title): \(hint)")
            }
        }
        try expectAccessibility(Set(actions).count == actions.count, "actions are unique: \(actions)")
        try expectAccessibility(
            SettingsAccessibility.permissionActionLabel(kind: .accessibility, state: .notDetermined)
                != SettingsAccessibility.permissionActionLabel(kind: .accessibility, state: .denied),
            "Ask and Open Settings differ"
        )
        for symbol in kinds.map(\.systemImage) + states.map(\.systemImage) {
            try expectAccessibility(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil,
                "missing symbol \(symbol)"
            )
        }
    }

    private static func checkVoiceLabels() throws {
        let labels = [
            SettingsAccessibility.speechToTextKey,
            SettingsAccessibility.saveSpeechToTextKey,
            SettingsAccessibility.removeSpeechToTextKey,
            SettingsAccessibility.speechToTextBaseURL,
            SettingsAccessibility.speechToTextModel,
            SettingsAccessibility.providerVoiceKey,
            SettingsAccessibility.saveProviderVoiceKey,
            SettingsAccessibility.removeProviderVoiceKey,
            SettingsAccessibility.providerVoiceBaseURL,
            SettingsAccessibility.providerVoiceModel,
            SettingsAccessibility.providerVoiceID,
        ]
        try expectAccessibility(labels.allSatisfy { !$0.isEmpty }, "voice labels not empty")
        try expectAccessibility(Set(labels).count == labels.count, "voice labels are unique")
        for speech in labels.prefix(5) {
            try expectAccessibility(
                speech.lowercased().contains("speech-to-text"),
                "listening label names speech-to-text: \(speech)"
            )
        }
        for voice in labels.dropFirst(5) {
            try expectAccessibility(
                voice.lowercased().contains("provider voice"),
                "speaking label names the provider voice: \(voice)"
            )
        }
        try expectAccessibility(
            SettingsAccessibility.saveSpeechToTextKey != SettingsAccessibility.saveProviderVoiceKey,
            "the two Save Key buttons differ"
        )
        try expectAccessibility(
            SettingsAccessibility.removeSpeechToTextKey != SettingsAccessibility.removeProviderVoiceKey,
            "the two Remove Key buttons differ"
        )
        try expectAccessibility(!SettingsAccessibility.keychainSaved.isEmpty, "keychain status text")
        try expectAccessibility(!SettingsAccessibility.saveKeyHint.isEmpty, "save hint")
        try expectAccessibility(!SettingsAccessibility.removeKeyHint.isEmpty, "remove hint")
    }

    private static func checkBrainLabels() throws {
        try expectAccessibility(!SettingsAccessibility.testConnectionHint.isEmpty, "test hint")
        try expectAccessibility(
            SettingsAccessibility.testConnectionLabel
                != SettingsAccessibility.testingConnectionLabel,
            "testing label differs"
        )

        let idle = SettingsAccessibility.connectionStatus(.idle)
        let testing = SettingsAccessibility.connectionStatus(.testing)
        let none = SettingsAccessibility.connectionStatus(.connected(count: 0))
        let one = SettingsAccessibility.connectionStatus(.connected(count: 1))
        let many = SettingsAccessibility.connectionStatus(.connected(count: 3))
        let failed = SettingsAccessibility.connectionStatus(.failed(message: "Bad key."))
        try expectAccessibility(idle.contains("Test the key"), "idle guidance: \(idle)")
        try expectAccessibility(!testing.isEmpty, "testing status")
        try expectAccessibility(none.contains("no models"), "zero models says so: \(none)")
        try expectAccessibility(one.contains("1 model available"), "singular model: \(one)")
        try expectAccessibility(many.contains("3 models available"), "plural models: \(many)")
        try expectAccessibility(failed.contains("Bad key."), "failure message shown: \(failed)")

        // Every status is text, and failures name the problem.
        try expectAccessibility(
            [idle, testing, none, one, many, failed].allSatisfy { !$0.isEmpty },
            "connection statuses are text"
        )

        try expectAccessibility(
            SettingsAccessibility.connectionAnnouncement(.idle) == nil,
            "idle is silent"
        )
        try expectAccessibility(
            SettingsAccessibility.connectionAnnouncement(.testing) == nil,
            "testing is silent"
        )
        try expectAccessibility(
            SettingsAccessibility.connectionAnnouncement(.connected(count: 2))?
                .contains("2 models available") == true,
            "connected announcement"
        )
        try expectAccessibility(
            SettingsAccessibility.connectionAnnouncement(.failed(message: "Timeout."))?
                .contains("Timeout.") == true,
            "failure announcement names the problem"
        )
        try expectAccessibility(!SettingsAccessibility.keychainSaved.isEmpty, "keychain status text")
    }

    private static func checkSettingsControls() throws {
        let options = TextSize.allCases.map(SettingsAccessibility.onScreenTextOption)
        try expectAccessibility(Set(options).count == options.count, "text size options are unique")
        try expectAccessibility(options.allSatisfy { !$0.isEmpty }, "text size options not empty")
        try expectAccessibility(
            SettingsAccessibility.onScreenTextOption(.small) == "Small",
            "S reads Small"
        )
        try expectAccessibility(
            SettingsAccessibility.onScreenTextOption(.extraLarge) == "Extra large",
            "XL reads Extra large"
        )
        for raw in TextSize.allCases.map(\.rawValue) {
            try expectAccessibility(!options.contains(raw), "raw size \(raw) is not read aloud")
        }

        try expectAccessibility(
            SettingsAccessibility.minutesValue(1) == "1 minute",
            "singular minute"
        )
        try expectAccessibility(
            SettingsAccessibility.minutesValue(5) == "5 minutes",
            "plural minutes"
        )
        try expectAccessibility(!SettingsAccessibility.sessionTimeoutLabel.isEmpty, "timeout label")
        try expectAccessibility(
            SettingsAccessibility.startKeyOption == "Control and Option",
            "start key is spoken in words"
        )
        try expectAccessibility(
            !SettingsAccessibility.startKeyOption.contains("⌃")
                && !SettingsAccessibility.startKeyOption.contains("⌥"),
            "no glyphs in the start key"
        )

        let mail = SettingsAccessibility.removeBlockedAppLabel("Mail")
        let notes = SettingsAccessibility.removeBlockedAppLabel("Notes")
        try expectAccessibility(mail.contains("Mail") && notes.contains("Notes"), "app names in labels")
        try expectAccessibility(mail != notes, "blocked app labels differ")
        try expectAccessibility(!SettingsAccessibility.addBlockedAppHint.isEmpty, "add app hint")

        try expectAccessibility(
            SettingsAccessibility.historyCleared == "History cleared.",
            "history cleared text"
        )
        try expectAccessibility(
            SettingsAccessibility.clearHistoryHint.contains("history"),
            "clear history hint"
        )
        try expectAccessibility(
            SettingsAccessibility.checkForUpdatesHint.lowercased().contains("update"),
            "update hint names updates"
        )
        try expectAccessibility(
            SettingsAccessibility.linkHint.lowercased().contains("browser"),
            "link hint says where it opens"
        )
        let failure = SettingsAccessibility.launchAtLoginFailure("Denied.")
        try expectAccessibility(
            failure.contains("Launch at login") && failure.contains("Denied."),
            "login item failure is announced: \(failure)"
        )
    }
}

private func expectAccessibility(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw CheckFailure(message())
    }
}
