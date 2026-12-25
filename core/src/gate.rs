//! The local safety gate. It runs in microseconds on the core thread, before
//! any tool call reaches the shell, and the model can't override it.
//!
//! Phase 0 ships the shape and the rules the skeleton needs: unknown tools,
//! takeover-only tools, and the user's never-touch app list. F5 (P1.5) fills
//! in the "asking first" categories from docs/behaviour.md using the catalog.

use crate::catalog::{self, SafetyCategory};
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

/// Decides what happens to one tool call. Pure: same call and settings, same
/// answer, with no I/O.
pub fn check(call: &ToolCall, settings: &Settings) -> Verdict {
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
    match spec.safety {
        SafetyCategory::Takeover if settings.control_mode != ControlMode::Takeover => {
            Verdict::Ask("Take over the mouse?".to_owned())
        }
        _ => Verdict::Allow,
    }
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
    use serde_json::json;

    fn call(name: &str, args: Value) -> ToolCall {
        ToolCall {
            id: "t1".into(),
            name: name.into(),
            args,
        }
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
}
