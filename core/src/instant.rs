//! Requests the core answers without a model. They run in microseconds, so
//! they never wait on the network. Phase 1 (P1.5) grows this from the tool
//! catalog; it must never become a hand-kept list of app or site names.

use crate::catalog;
use serde_json::{Value, json};

/// A tool call the core can make straight from the user's words.
#[derive(Debug, PartialEq)]
pub struct InstantCall {
    pub name: &'static str,
    pub args: Value,
    pub label: String,
}

/// Maps a spoken request to a tool call, or `None` when the model is needed.
/// The phrasings come from the tool catalog's `instant` list.
pub fn match_request(text: &str) -> Option<InstantCall> {
    let trimmed = text.trim().trim_end_matches(['.', '!', '?']);
    let lower = trimmed.to_lowercase();
    let app_open = catalog::spec("app.open")?;
    for verb in app_open.instant {
        let Some(rest) = lower.strip_prefix(verb) else {
            continue;
        };
        // Keep the user's own casing for the app name.
        let name = trimmed.get(verb.len()..)?.trim();
        if name.is_empty() || rest.contains(" and ") {
            return None;
        }
        return Some(InstantCall {
            name: app_open.name,
            args: json!({ "name": name }),
            label: format!("Open {name}"),
        });
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opens_an_app_by_name_keeping_its_case() {
        let call = match_request("Open TextEdit.").expect("match");
        assert_eq!(call.name, "app.open");
        assert_eq!(call.args, json!({ "name": "TextEdit" }));
        assert_eq!(call.label, "Open TextEdit");
    }

    #[test]
    fn uses_every_instant_verb_from_the_catalog() {
        for verb in catalog::spec("app.open").expect("app.open").instant {
            let text = format!("{} Safari", verb.trim());
            let call = match_request(&text).expect("match");
            assert_eq!(call.args, json!({ "name": "Safari" }), "{text}");
        }
    }

    #[test]
    fn leaves_compound_requests_to_the_model() {
        assert_eq!(match_request("open Notes and write hello"), None);
    }

    #[test]
    fn ignores_bare_verbs_and_other_speech() {
        assert_eq!(match_request("open"), None);
        assert_eq!(match_request("what's the weather"), None);
    }
}
