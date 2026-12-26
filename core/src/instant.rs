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
                InstantRule::Choice {
                    phrase,
                    arg,
                    choices,
                    base,
                } => {
                    let Some(head) = trimmed.get(..phrase.len()) else {
                        continue;
                    };
                    if !head.eq_ignore_ascii_case(phrase) {
                        continue;
                    }
                    let rest = trimmed.get(phrase.len()..)?.trim();
                    let Some(choice) = choices
                        .iter()
                        .find(|choice| choice.eq_ignore_ascii_case(rest))
                    else {
                        continue;
                    };
                    let mut args = base.as_object().cloned().unwrap_or_default();
                    args.insert((*arg).to_owned(), Value::String((*choice).to_owned()));
                    return Some(call(spec.name, Value::Object(args)));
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
        spec.instant.iter().any(|rule| match rule {
            InstantRule::Prefix { phrase, .. } | InstantRule::Exact { phrase, .. } => {
                phrase.starts_with(&lower)
            }
            InstantRule::Choice {
                phrase, choices, ..
            } => {
                phrase.starts_with(&lower)
                    || lower.strip_prefix(*phrase).is_some_and(|rest| {
                        let rest = rest.trim_start();
                        rest.is_empty() || choices.iter().any(|choice| choice.starts_with(rest))
                    })
            }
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
    fn restyle_phrases_map_to_edit_and_erase_with_that() {
        let bigger = match_request("bigger").expect("bigger");
        assert_eq!(bigger.name, "draw.edit");
        assert_eq!(bigger.args, json!({ "id": "that", "sizeStep": 1 }));
        assert_eq!(bigger.label, "Make it bigger");

        let smaller = match_request("Make it smaller.").expect("smaller");
        assert_eq!(smaller.args, json!({ "id": "that", "sizeStep": -1 }));
        assert_eq!(smaller.label, "Make it smaller");

        let red = match_request("make it red").expect("red");
        assert_eq!(red.name, "draw.edit");
        assert_eq!(red.args, json!({ "id": "that", "color": "red" }));
        assert_eq!(red.label, "Make it red");

        let blue = match_request("Make that Blue!").expect("blue");
        assert_eq!(blue.args, json!({ "id": "that", "color": "blue" }));

        let moved = match_request("move that").expect("move that");
        assert_eq!(moved.args, json!({ "id": "that", "move": "pointer" }));
        assert_eq!(moved.label, "Move that");
        let left = match_request("move that left").expect("move left");
        assert_eq!(left.args, json!({ "id": "that", "move": "left" }));
        assert_eq!(left.label, "Move that left");
        let right = match_request("move it right").expect("move right");
        assert_eq!(right.args, json!({ "id": "that", "move": "right" }));

        let close = match_request("close that").expect("close that");
        assert_eq!(close.name, "draw.erase");
        assert_eq!(close.args, json!({ "id": "that" }));
        assert_eq!(close.label, "Close that");

        let pin = match_request("pin that").expect("pin that");
        assert_eq!(pin.name, "draw.edit");
        assert_eq!(pin.args, json!({ "id": "that", "pinned": true }));
        assert_eq!(pin.label, "Pin that");
        let unpin = match_request("unpin it").expect("unpin it");
        assert_eq!(unpin.args, json!({ "id": "that", "pinned": false }));
        assert_eq!(unpin.label, "Unpin that");
    }

    #[test]
    fn restyle_needs_a_known_colour_or_phrase() {
        assert_eq!(match_request("make it chartreuse"), None);
        assert_eq!(match_request("make it"), None);
        assert_eq!(match_request("big"), None);
    }

    #[test]
    fn restyle_partials_still_count_as_possible_instant_requests() {
        assert!(could_be_instant("big"));
        assert!(could_be_instant("make it r"));
        assert!(could_be_instant("make it "));
        assert!(could_be_instant("move that l"));
        assert!(!could_be_instant("make it chartreuse"));
        assert!(!could_be_instant("move that quickly away"));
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
