//! Requests the core answers without a model. They run in microseconds, so
//! they never wait on the network. Every phrasing comes from the tool
//! catalog's `instant` rules; it must never become a hand-kept list of app or
//! site names.

use crate::catalog::{self, InstantRule};
use crate::protocol::ToolCall;
use serde_json::{Value, json};

/// A tool call the core can make straight from the user's words.
#[derive(Debug, PartialEq)]
pub struct InstantCall {
    pub name: &'static str,
    pub args: Value,
    pub label: String,
}

fn normalize(text: &str) -> &str {
    text.trim().trim_end_matches(['.', '!', '?']).trim()
}

/// Maps a spoken request to a tool call, or `None` when the model is needed.
/// The phrasings come from the tool catalog's `instant` rules.
pub fn match_request(text: &str) -> Option<InstantCall> {
    let trimmed = normalize(text);
    if trimmed.is_empty() {
        return None;
    }
    for spec in catalog::catalog() {
        for rule in &spec.instant {
            match rule {
                InstantRule::Prefix { phrase, arg } => {
                    let Some(head) = trimmed.get(..phrase.len()) else {
                        continue;
                    };
                    if !head.eq_ignore_ascii_case(phrase) {
                        continue;
                    }
                    let name = trimmed.get(phrase.len()..)?.trim();
                    if name.is_empty() || contains_and(name) {
                        continue;
                    }
                    let args = json!({ *arg: name });
                    return Some(call(spec.name, args));
                }
                InstantRule::Exact { phrase, args } => {
                    if trimmed.eq_ignore_ascii_case(phrase) {
                        return Some(call(spec.name, args.clone()));
                    }
                }
            }
        }
    }
    None
}

/// True when a partial utterance could still become an instant request, so
/// the core shouldn't spend a model request warming it.
pub fn could_be_instant(text: &str) -> bool {
    let trimmed = normalize(text);
    if trimmed.is_empty() || match_request(trimmed).is_some() {
        return true;
    }
    let lower = trimmed.to_lowercase();
    catalog::catalog().iter().any(|spec| {
        spec.instant.iter().any(|rule| {
            let phrase = match rule {
                InstantRule::Prefix { phrase, .. } | InstantRule::Exact { phrase, .. } => *phrase,
            };
            phrase.starts_with(&lower)
        })
    })
}

fn contains_and(rest: &str) -> bool {
    let lower = rest.to_lowercase();
    lower.contains(" and ")
}

fn call(name: &'static str, args: Value) -> InstantCall {
    let label = catalog::label(&ToolCall {
        id: String::new(),
        name: name.to_owned(),
        args: args.clone(),
    });
    InstantCall { name, args, label }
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
    fn uses_every_instant_prefix_from_the_catalog() {
        for spec in catalog::catalog() {
            for rule in &spec.instant {
                let InstantRule::Prefix { phrase, .. } = rule else {
                    continue;
                };
                let text = format!("{} Safari", phrase.trim());
                let call = match_request(&text).expect("match");
                assert_eq!(call.name, spec.name, "{text}");
                assert_eq!(call.args, json!({ "name": "Safari" }), "{text}");
            }
        }
    }

    #[test]
    fn exact_phrases_map_to_the_catalog_arguments() {
        let down = match_request("scroll down").expect("scroll down");
        assert_eq!(down.name, "ui.scroll");
        assert_eq!(down.args, json!({ "dx": 0, "dy": 500 }));
        assert_eq!(down.label, "Scroll down");
        let up = match_request("Scroll up!").expect("scroll up");
        assert_eq!(up.args, json!({ "dx": 0, "dy": -500 }));
        assert_eq!(up.label, "Scroll up");
    }

    #[test]
    fn leaves_compound_requests_to_the_model() {
        assert_eq!(match_request("open Notes and write hello"), None);
    }

    #[test]
    fn ignores_bare_verbs_and_other_speech() {
        assert_eq!(match_request("open"), None);
        assert_eq!(match_request("open "), None);
        assert_eq!(match_request("what's the weather"), None);
    }

    #[test]
    fn partials_that_could_still_be_instant_are_flagged() {
        assert!(could_be_instant(""));
        assert!(could_be_instant("open"));
        assert!(could_be_instant("open Notes"));
        assert!(could_be_instant("scroll do"));
        assert!(!could_be_instant("open Notes and write hello"));
        assert!(!could_be_instant("what's the weather"));
    }
}
