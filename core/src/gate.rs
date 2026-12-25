//! The local safety gate. It runs in microseconds on the core thread, before
//! any tool call reaches the shell, and the model can't override it.
//!
//! The catalog gives each tool its baseline [`SafetyCategory`]. Rules here
//! classify the remaining calls by what they target, using the compact screen
//! text from the latest `screen.read` and the latest focused element. Every
//! category in docs/behaviour.md › Asking first always asks, whatever the
//! settings say.

use crate::catalog::{self, SafetyCategory, ToolSpec};
use crate::protocol::{ControlMode, Settings, ToolCall};
use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    Allow,
    /// Ask the user first; the text is the question.
    Ask(String),
    /// Refuse; the text says why.
    Deny(String),
}

/// What the gate knows about the screen and focus right now. Pure data from
/// recent tool results and calls, so `check_with` stays deterministic.
#[derive(Debug, Clone, Copy, Default)]
pub struct Context<'a> {
    /// Compact Accessibility text from the latest `screen.read`.
    pub screen: Option<&'a str>,
    /// The element reference most recently focused or clicked, such as `#12`.
    pub last_element: Option<&'a str>,
}

/// Decides what happens to one tool call. Pure: same call, settings and
/// context, same answer, with no I/O.
pub fn check(call: &ToolCall, settings: &Settings) -> Verdict {
    check_with(call, settings, &Context::default())
}

/// Like [`check`], with the screen text and focus that argument rules need.
pub fn check_with(call: &ToolCall, settings: &Settings, context: &Context<'_>) -> Verdict {
    let Some(spec) = catalog::spec(&call.name) else {
        return Verdict::Deny(format!("unknown tool {}", call.name));
    };
    if let Some(app) = app_target(call)
        && settings
            .blocked_apps
            .iter()
            .any(|blocked| blocked.eq_ignore_ascii_case(app))
    {
        return Verdict::Deny(format!("{app} is on the never-touch list"));
    }
    verdict_for(spec, call, settings, context)
}

fn verdict_for(
    spec: &ToolSpec,
    call: &ToolCall,
    settings: &Settings,
    context: &Context<'_>,
) -> Verdict {
    if let Some(category) = ask_first_category(spec, call, context) {
        return Verdict::Ask(question(category).to_owned());
    }
    match spec.safety {
        SafetyCategory::Takeover if settings.control_mode != ControlMode::Takeover => {
            Verdict::Ask(question(SafetyCategory::Takeover).to_owned())
        }
        _ => Verdict::Allow,
    }
}

fn question(category: SafetyCategory) -> &'static str {
    match category {
        SafetyCategory::Send => "Send this?",
        SafetyCategory::Delete => "Delete this?",
        SafetyCategory::Purchase => "Buy or pay for this?",
        SafetyCategory::Credentials => "Use this password or payment field?",
        SafetyCategory::QuitUnsaved => "Quit this app? Unsaved changes could be lost.",
        SafetyCategory::Shell => "Run this shell command?",
        SafetyCategory::Takeover => "Take over the mouse?",
        SafetyCategory::Read | SafetyCategory::Screen | SafetyCategory::Act => "",
    }
}

/// Every category in docs/behaviour.md › Asking first.
fn always_asks(category: SafetyCategory) -> bool {
    matches!(
        category,
        SafetyCategory::Send
            | SafetyCategory::Delete
            | SafetyCategory::Purchase
            | SafetyCategory::Credentials
            | SafetyCategory::QuitUnsaved
            | SafetyCategory::Shell
    )
}

fn ask_first_category(
    spec: &ToolSpec,
    call: &ToolCall,
    context: &Context<'_>,
) -> Option<SafetyCategory> {
    if always_asks(spec.safety) {
        return Some(spec.safety);
    }
    if has_sensitive_arg(&call.args) {
        return Some(SafetyCategory::Credentials);
    }
    match call.name.as_str() {
        "ui.press" | "ui.click" | "ui.focus" | "ui.set_value" => target_category(call, context),
        "ui.type" => {
            let focused = context
                .last_element
                .and_then(|reference| element_line(context.screen?, reference));
            if focused
                .is_some_and(|line| category_of_line(line) == Some(SafetyCategory::Credentials))
            {
                return Some(SafetyCategory::Credentials);
            }
            let text = call.args.get("text").and_then(Value::as_str)?;
            if looks_like_shell(text) {
                return Some(SafetyCategory::Shell);
            }
            // A line break in a compose field is often what sends it.
            (text.contains(['\n', '\r']) && screen_offers_sending(context))
                .then_some(SafetyCategory::Send)
        }
        "ui.keys" => {
            let combo = call.args.get("combo").and_then(Value::as_str)?;
            if let Some(category) = combo_category(combo) {
                return Some(category);
            }
            (presses_return(combo) && screen_offers_sending(context))
                .then_some(SafetyCategory::Send)
        }
        _ => None,
    }
}

fn target_category(call: &ToolCall, context: &Context<'_>) -> Option<SafetyCategory> {
    let reference = target_ref(call)?;
    let screen = context.screen?;
    let line = element_line(screen, reference).or_else(|| {
        context
            .last_element
            .filter(|last| *last == reference)
            .and_then(|last| element_line(screen, last))
    })?;
    category_of_line(line)
}

fn category_of_line(line: &str) -> Option<SafetyCategory> {
    let text = normalize(line);
    if mentions(&text, CREDENTIALS_WORDS) {
        return Some(SafetyCategory::Credentials);
    }
    if mentions(&text, PURCHASE_WORDS) {
        return Some(SafetyCategory::Purchase);
    }
    if mentions(&text, SEND_WORDS) {
        return Some(SafetyCategory::Send);
    }
    if mentions(&text, DELETE_WORDS) {
        return Some(SafetyCategory::Delete);
    }
    if mentions(&text, QUIT_WORDS) {
        return Some(SafetyCategory::QuitUnsaved);
    }
    None
}

fn combo_category(combo: &str) -> Option<SafetyCategory> {
    let lower = combo.to_lowercase().replace(' ', "");
    let parts: Vec<&str> = lower.split('+').collect();
    let has = |names: &[&str]| parts.iter().any(|part| names.contains(part));
    let command = has(&["cmd", "command", "⌘"]);
    if command && has(&["q"]) {
        return Some(SafetyCategory::QuitUnsaved);
    }
    if command && has(&["option", "alt", "⌥"]) && has(&["escape", "esc"]) {
        return Some(SafetyCategory::QuitUnsaved);
    }
    if command && has(&["delete", "backspace"]) {
        return Some(SafetyCategory::Delete);
    }
    None
}

/// Return or Enter, with or without modifiers.
fn presses_return(combo: &str) -> bool {
    let lower = combo.to_lowercase().replace(' ', "");
    lower
        .split('+')
        .any(|part| matches!(part, "return" | "enter" | "↩" | "⏎"))
}

/// True when the latest screen has a button or menu item that sends, posts
/// or submits, so pressing Return there may send it.
fn screen_offers_sending(context: &Context<'_>) -> bool {
    let Some(screen) = context.screen else {
        return false;
    };
    screen.lines().any(|line| {
        let text = normalize(line);
        let control = mentions_phrase(&text, "button") || mentions_phrase(&text, "menu item");
        control && mentions(&text, SUBMIT_BY_KEY_WORDS)
    })
}

fn has_sensitive_arg(args: &Value) -> bool {
    args.as_object().is_some_and(|map| {
        map.keys().any(|key| {
            matches!(
                key.to_lowercase().replace('-', "_").as_str(),
                "password"
                    | "passcode"
                    | "passkey"
                    | "passphrase"
                    | "payment"
                    | "card"
                    | "card_number"
                    | "cvv"
                    | "cvc"
                    | "security_code"
            )
        })
    })
}

fn target_ref(call: &ToolCall) -> Option<&str> {
    ["target", "at", "from"].iter().find_map(|key| {
        call.args
            .get(*key)
            .and_then(Value::as_str)
            .filter(|value| value.starts_with('#'))
    })
}

/// Finds the screen line that defines a `#N` reference, without matching `#1`
/// inside `#12`.
fn element_line<'a>(screen: &'a str, reference: &str) -> Option<&'a str> {
    if !reference.starts_with('#') || reference.len() < 2 {
        return None;
    }
    screen.lines().find(|line| refers_to(line, reference))
}

fn refers_to(line: &str, reference: &str) -> bool {
    line.match_indices(reference).any(|(start, found)| {
        let before = line[..start].chars().next_back();
        let after = line[start + found.len()..].chars().next();
        let before_ok = before.is_none_or(|c| !c.is_ascii_alphanumeric());
        let after_ok = after.is_none_or(|c| !c.is_ascii_digit());
        before_ok && after_ok
    })
}

fn looks_like_shell(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.starts_with("$ ") || trimmed.starts_with("% ") {
        return true;
    }
    ["&&", "||", "$(", "`", "|", " > ", " >> ", " < ", " ; "]
        .iter()
        .any(|marker| trimmed.contains(marker))
}

const SEND_WORDS: &[&str] = &[
    "send",
    "send now",
    "send message",
    "send email",
    "send invite",
    "post",
    "post now",
    "publish",
    "share",
    "reply",
    "reply all",
    "forward",
    "submit",
    "tweet",
    "place comment",
    "add comment",
];

/// Controls whose action Return usually triggers in a compose window.
const SUBMIT_BY_KEY_WORDS: &[&str] = &[
    "send", "reply", "post", "submit", "tweet", "publish", "comment",
];

const DELETE_WORDS: &[&str] = &[
    "delete",
    "delete forever",
    "delete all",
    "permanently delete",
    "move to trash",
    "move to bin",
    "empty trash",
    "empty bin",
    "remove",
    "erase",
    "discard",
    "clear all",
    "clear history",
    "clear cookies",
    "clear cache",
];

const PURCHASE_WORDS: &[&str] = &[
    "buy",
    "buy now",
    "pay",
    "pay now",
    "purchase",
    "purchase now",
    "checkout",
    "check out",
    "place order",
    "order now",
    "confirm order",
    "confirm purchase",
    "confirm payment",
    "complete purchase",
    "proceed to checkout",
    "submit payment",
    "submit order",
    "subscribe",
    "donate",
    "place bid",
];

const CREDENTIALS_WORDS: &[&str] = &[
    "password",
    "passcode",
    "passkey",
    "pass key",
    "passphrase",
    "payment",
    "payment method",
    "card number",
    "credit card",
    "debit card",
    "card details",
    "cvv",
    "cvc",
    "security code",
    "expiry date",
    "expiration date",
    "billing address",
    "routing number",
    "account number",
    "bank account",
    "verification code",
    "one-time code",
    "pin code",
    "pin number",
];

const QUIT_WORDS: &[&str] = &[
    "quit",
    "quit app",
    "force quit",
    "don't save",
    "dont save",
    "don't save changes",
    "discard changes",
    "close without saving",
];

/// Lowercases, straightens apostrophes and collapses whitespace so phrase
/// matching doesn't care about spacing.
fn normalize(text: &str) -> String {
    text.to_lowercase()
        .replace('’', "'")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn mentions(text: &str, words: &[&str]) -> bool {
    words.iter().any(|word| mentions_phrase(text, word))
}

fn mentions_phrase(text: &str, phrase: &str) -> bool {
    text.match_indices(phrase).any(|(start, found)| {
        let before = text[..start].chars().next_back();
        let after = text[start + found.len()..].chars().next();
        before.is_none_or(|c| !c.is_alphanumeric()) && after.is_none_or(|c| !c.is_alphanumeric())
    })
}

fn app_target(call: &ToolCall) -> Option<&str> {
    if call.name != "app.open" {
        return None;
    }
    call.args
        .get("name")
        .or_else(|| call.args.get("bundle_id"))
        .and_then(Value::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::InstantRule;
    use serde_json::json;

    fn call(name: &str, args: Value) -> ToolCall {
        ToolCall {
            id: "t1".into(),
            name: name.into(),
            args,
        }
    }

    fn screen() -> &'static str {
        "#1 window Compose\n#2 field To\n#3 field Subject\n#4 text hello\n#5 button Send\n#6 button Delete\n#7 button Buy now\n#8 field Password\n#9 menu Quit Notes\n#10 button Cancel\n#12 button Remove tag\n#13 button Empty Trash\n#14 button Confirm Order\n#15 field Payment method"
    }

    #[test]
    fn safe_calls_are_allowed() {
        let settings = Settings::default();
        assert_eq!(
            check(&call("app.open", json!({"name": "Notes"})), &settings),
            Verdict::Allow
        );
        assert_eq!(
            check(&call("screen.read", json!({})), &settings),
            Verdict::Allow
        );
        assert_eq!(
            check(&call("ui.type", json!({"text": "hello"})), &settings),
            Verdict::Allow
        );
        assert_eq!(
            check(&call("ui.press", json!({"target": "#10"})), &settings),
            Verdict::Allow
        );
    }

    #[test]
    fn unknown_tools_are_denied() {
        let verdict = check(&call("shell.run", json!({})), &Settings::default());
        assert!(matches!(verdict, Verdict::Deny(reason) if reason.contains("unknown tool")));
    }

    #[test]
    fn takeover_tools_ask_unless_takeover_is_on() {
        let drag = call(
            "ui.drag",
            json!({"from": {"x": 1, "y": 2}, "to": {"x": 3, "y": 4}}),
        );
        assert_eq!(
            check(&drag, &Settings::default()),
            Verdict::Ask("Take over the mouse?".into())
        );
        let takeover = Settings {
            control_mode: ControlMode::Takeover,
            ..Settings::default()
        };
        assert_eq!(check(&drag, &takeover), Verdict::Allow);
    }

    #[test]
    fn blocked_apps_are_denied_by_name_or_bundle_id() {
        let settings = Settings {
            blocked_apps: vec!["Mail".into(), "com.apple.messages".into()],
            ..Settings::default()
        };
        assert!(matches!(
            check(&call("app.open", json!({"name": "mail"})), &settings),
            Verdict::Deny(_)
        ));
        assert!(matches!(
            check(
                &call("app.open", json!({"bundle_id": "com.apple.messages"})),
                &settings
            ),
            Verdict::Deny(_)
        ));
        assert_eq!(
            check(&call("app.open", json!({"name": "Notes"})), &settings),
            Verdict::Allow
        );
    }

    #[test]
    fn every_asking_first_category_always_asks() {
        let settings = Settings {
            control_mode: ControlMode::Takeover,
            ..Settings::default()
        };
        for category in [
            SafetyCategory::Send,
            SafetyCategory::Delete,
            SafetyCategory::Purchase,
            SafetyCategory::Credentials,
            SafetyCategory::QuitUnsaved,
            SafetyCategory::Shell,
        ] {
            let spec = ToolSpec {
                name: "test.tool",
                description: "test",
                args_schema: json!({"type": "object"}),
                safety: category,
                instant: Vec::<InstantRule>::new(),
            };
            let verdict = verdict_for(
                &spec,
                &call("test.tool", json!({})),
                &settings,
                &Context::default(),
            );
            assert_eq!(
                verdict,
                Verdict::Ask(question(category).into()),
                "{category:?}"
            );
        }
    }

    #[test]
    fn pressing_send_delete_buy_password_or_quit_asks() {
        let settings = Settings::default();
        let ctx = Context {
            screen: Some(screen()),
            last_element: None,
        };
        assert_eq!(
            check_with(&call("ui.press", json!({"target": "#5"})), &settings, &ctx),
            Verdict::Ask("Send this?".into())
        );
        assert_eq!(
            check_with(&call("ui.click", json!({"target": "#6"})), &settings, &ctx),
            Verdict::Ask("Delete this?".into())
        );
        assert_eq!(
            check_with(&call("ui.press", json!({"target": "#7"})), &settings, &ctx),
            Verdict::Ask("Buy or pay for this?".into())
        );
        assert_eq!(
            check_with(
                &call("ui.set_value", json!({"target": "#8", "text": "secret"})),
                &settings,
                &ctx
            ),
            Verdict::Ask("Use this password or payment field?".into())
        );
        assert_eq!(
            check_with(&call("ui.press", json!({"target": "#9"})), &settings, &ctx),
            Verdict::Ask("Quit this app? Unsaved changes could be lost.".into())
        );
    }

    #[test]
    fn every_asking_first_wording_asks() {
        let settings = Settings::default();
        let ctx = Context {
            screen: Some(screen()),
            last_element: None,
        };
        for (target, expected) in [
            ("#5", "Send this?"),
            ("#6", "Delete this?"),
            ("#12", "Delete this?"),
            ("#13", "Delete this?"),
            ("#7", "Buy or pay for this?"),
            ("#14", "Buy or pay for this?"),
            ("#8", "Use this password or payment field?"),
            ("#15", "Use this password or payment field?"),
            ("#9", "Quit this app? Unsaved changes could be lost."),
        ] {
            assert_eq!(
                check_with(
                    &call("ui.press", json!({"target": target})),
                    &settings,
                    &ctx
                ),
                Verdict::Ask(expected.into()),
                "{target}"
            );
        }
    }

    #[test]
    fn references_match_whole_tokens_only() {
        let ctx = Context {
            screen: Some("#12 button Remove tag"),
            last_element: None,
        };
        assert_eq!(
            check_with(
                &call("ui.press", json!({"target": "#1"})),
                &Settings::default(),
                &ctx
            ),
            Verdict::Allow
        );
        assert_eq!(
            check_with(
                &call("ui.press", json!({"target": "#12"})),
                &Settings::default(),
                &ctx
            ),
            Verdict::Ask("Delete this?".into())
        );
    }

    #[test]
    fn typing_into_a_password_field_or_shell_like_text_asks() {
        let settings = Settings::default();
        let focused = Context {
            screen: Some(screen()),
            last_element: Some("#8"),
        };
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "hunter2"})),
                &settings,
                &focused
            ),
            Verdict::Ask("Use this password or payment field?".into())
        );
        let plain = Context {
            screen: Some(screen()),
            last_element: Some("#2"),
        };
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "hello there"})),
                &settings,
                &plain
            ),
            Verdict::Allow
        );
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "echo hi && rm -rf build"})),
                &settings,
                &plain
            ),
            Verdict::Ask("Run this shell command?".into())
        );
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "$ ls -la"})),
                &settings,
                &plain
            ),
            Verdict::Ask("Run this shell command?".into())
        );
    }

    #[test]
    fn return_where_the_screen_can_send_asks() {
        let settings = Settings::default();
        let compose = "#1 window \"New Message\"\n#2 text area \"Message\"\n#3 button \"Send\"";
        let notes = "#1 window \"Notes\"\n#2 text area \"Body\"\n#3 button \"Share\"";
        let with = |screen| Context {
            screen: Some(screen),
            last_element: None,
        };
        for combo in ["return", "cmd+return", "Enter", "shift + enter"] {
            assert_eq!(
                check_with(
                    &call("ui.keys", json!({"combo": combo})),
                    &settings,
                    &with(compose)
                ),
                Verdict::Ask("Send this?".into()),
                "{combo}"
            );
            assert_eq!(
                check_with(
                    &call("ui.keys", json!({"combo": combo})),
                    &settings,
                    &with(notes)
                ),
                Verdict::Allow,
                "{combo}"
            );
        }
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "see you\n"})),
                &settings,
                &with(compose)
            ),
            Verdict::Ask("Send this?".into())
        );
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "hello"})),
                &settings,
                &with(compose)
            ),
            Verdict::Allow
        );
        assert_eq!(
            check_with(
                &call("ui.type", json!({"text": "line\nline"})),
                &settings,
                &with(notes)
            ),
            Verdict::Allow
        );
        assert_eq!(
            check(&call("ui.keys", json!({"combo": "return"})), &settings),
            Verdict::Allow
        );
    }

    #[test]
    fn quit_and_empty_trash_shortcuts_ask() {
        let settings = Settings::default();
        assert_eq!(
            check(&call("ui.keys", json!({"combo": "cmd+q"})), &settings),
            Verdict::Ask("Quit this app? Unsaved changes could be lost.".into())
        );
        assert_eq!(
            check(
                &call("ui.keys", json!({"combo": "cmd+shift+delete"})),
                &settings
            ),
            Verdict::Ask("Delete this?".into())
        );
        assert_eq!(
            check(&call("ui.keys", json!({"combo": "cmd+s"})), &settings),
            Verdict::Allow
        );
    }

    #[test]
    fn sensitive_argument_names_ask() {
        let settings = Settings::default();
        assert_eq!(
            check(
                &call("ui.set_value", json!({"target": "#2", "password": "x"})),
                &settings
            ),
            Verdict::Ask("Use this password or payment field?".into())
        );
    }

    #[test]
    fn without_screen_text_target_calls_are_left_alone() {
        assert_eq!(
            check(
                &call("ui.press", json!({"target": "#5"})),
                &Settings::default()
            ),
            Verdict::Allow
        );
    }
}
