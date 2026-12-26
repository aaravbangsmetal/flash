//! One tool catalog for everything: the instant matcher, the model's tool list
//! and the safety gate all read it (docs/architecture.md › Rules 5).
//!
//! Phase 0 lists every tool in docs/protocol.md with its argument schema,
//! safety category and instant phrasings. F5 fills in the matcher and prompt
//! use; the list itself is complete.

use crate::protocol::ToolCall;
use serde_json::{Value, json};
use std::sync::OnceLock;

/// How dangerous a tool is before the gate looks at its arguments.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SafetyCategory {
    /// Reads only, such as `screen.read`.
    Read,
    /// Captures the screen, such as `screen.shot`.
    Screen,
    /// Changes an app or the system through Accessibility or input.
    Act,
    /// Moves the real pointer; needs takeover mode.
    Takeover,
    /// Sends a message, email or post.
    Send,
    /// Deletes files or empties the Trash.
    Delete,
    /// Buys, pays or confirms an order.
    Purchase,
    /// A password, passkey or payment field.
    Credentials,
    /// Quits an app that has unsaved changes.
    QuitUnsaved,
    /// Runs a shell command.
    Shell,
}

/// One way the instant matcher turns a request into this tool without a model.
#[derive(Debug, Clone, PartialEq)]
pub enum InstantRule {
    /// The words after the phrase name the value of one argument, such as
    /// `open Safari` → `name: "Safari"`.
    Prefix {
        phrase: &'static str,
        arg: &'static str,
    },
    /// The words after the phrase must be one of `choices` (case-insensitive)
    /// and fill `arg`, merged into `base`, such as `make it red` →
    /// `{id: "that", color: "red"}`.
    Choice {
        phrase: &'static str,
        arg: &'static str,
        choices: &'static [&'static str],
        base: Value,
    },
    /// The whole request matches the phrase and maps to these arguments.
    Exact { phrase: &'static str, args: Value },
}

/// The system colour names a spoken restyle may pick. They match the style
/// names in docs/protocol.md › Tools and docs/design.md › Rules 4.
pub const SYSTEM_COLORS: &[&str] = &[
    "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "pink",
    "brown", "gray",
];

/// One tool the app can run.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolSpec {
    pub name: &'static str,
    pub description: &'static str,
    /// JSON schema for the tool's arguments.
    pub args_schema: Value,
    pub safety: SafetyCategory,
    /// The phrasings the instant matcher may map to this tool.
    pub instant: Vec<InstantRule>,
}

fn target() -> Value {
    json!({
        "oneOf": [
            {"type": "string", "pattern": "^#[0-9]+$"},
            {
                "type": "object",
                "properties": {"x": {"type": "number"}, "y": {"type": "number"}},
                "required": ["x", "y"],
                "additionalProperties": false
            }
        ]
    })
}

fn style() -> Value {
    json!({
        "type": "object",
        "properties": {
            "size": {"type": "string", "enum": ["s", "m", "l", "xl"]},
            "color": {"type": "string"}
        },
        "additionalProperties": false
    })
}

fn specs() -> Vec<ToolSpec> {
    vec![
        ToolSpec {
            name: "screen.read",
            description: "Read the front window, or a named running app, as compact Accessibility text. Call window_list first if unsure which app is open.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "app": {"type": "string"},
                    "depth": {"type": "integer", "minimum": 1}
                }
            }),
            safety: SafetyCategory::Read,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "screen.shot",
            description: "Capture one display or region to a temporary image file.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "display": {"type": "integer", "minimum": 1},
                    "region": {"type": "object", "properties": {
                        "x": {"type": "number"}, "y": {"type": "number"},
                        "width": {"type": "number"}, "height": {"type": "number"}
                    }, "required": ["x", "y", "width", "height"]}
                }
            }),
            safety: SafetyCategory::Screen,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.press",
            description: "Press an element through Accessibility.",
            args_schema: json!({
                "type": "object",
                "properties": {"target": target()},
                "required": ["target"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.set_value",
            description: "Set the value of a text field or similar element directly.",
            args_schema: json!({
                "type": "object",
                "properties": {"target": target(), "text": {"type": "string"}},
                "required": ["target", "text"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.focus",
            description: "Give an element keyboard focus.",
            args_schema: json!({
                "type": "object",
                "properties": {"target": target()},
                "required": ["target"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.click",
            description: "Click an element with the real pointer when Accessibility can't press it.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "target": target(),
                    "button": {"type": "string", "enum": ["left", "right", "middle"]},
                    "count": {"type": "integer", "minimum": 1}
                },
                "required": ["target"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.type",
            description: "Type text as keyboard input.",
            args_schema: json!({
                "type": "object",
                "properties": {"text": {"type": "string"}},
                "required": ["text"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.keys",
            description: "Press a key combination, such as cmd+shift+t.",
            args_schema: json!({
                "type": "object",
                "properties": {"combo": {"type": "string"}},
                "required": ["combo"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.scroll",
            description: "Scroll an element or the pointer's window.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "target": target(),
                    "dx": {"type": "number"},
                    "dy": {"type": "number"}
                },
                "required": ["dx", "dy"]
            }),
            safety: SafetyCategory::Act,
            instant: vec![
                InstantRule::Exact {
                    phrase: "scroll down",
                    args: json!({ "dx": 0, "dy": 500 }),
                },
                InstantRule::Exact {
                    phrase: "scroll up",
                    args: json!({ "dx": 0, "dy": -500 }),
                },
            ],
        },
        ToolSpec {
            name: "ui.drag",
            description: "Drag from one point to another with the real pointer.",
            args_schema: json!({
                "type": "object",
                "properties": {"from": target(), "to": target()},
                "required": ["from", "to"]
            }),
            safety: SafetyCategory::Takeover,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "ui.move",
            description: "Move the real pointer to a target without clicking.",
            args_schema: json!({
                "type": "object",
                "properties": {"target": target()},
                "required": ["target"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "window.list",
            description: "List the open apps and windows with titles, frames and state. Call this first when the user mentions a window, app, browser or current screen.",
            args_schema: json!({"type": "object", "properties": {}}),
            safety: SafetyCategory::Read,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "window.arrange",
            description: "Move or resize a window: left, right, top, bottom, centre, a corner, maximize, minimize or fullscreen. Give the app name (or omit for the frontmost app) and the layout.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "app": {"type": "string", "description": "App name from window_list; omit for the frontmost app."},
                    "title": {"type": "string", "description": "Part of the window title when the app has several windows."},
                    "layout": {"type": "string", "enum": ["left", "right", "top", "bottom", "center", "top_left", "top_right", "bottom_left", "bottom_right", "maximize", "minimize", "fullscreen"]}
                },
                "required": ["layout"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "window.focus",
            description: "Bring an app or one of its windows to the front. Give the app name (or omit for the frontmost app) and optionally part of a window title.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "app": {"type": "string", "description": "App name from window_list; omit for the frontmost app."},
                    "title": {"type": "string", "description": "Part of the window title when the app has several windows."}
                }
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "app.open",
            description: "Open an app and bring it to the front. An app that is already open is brought forward instead of opened again. Give name or bundle_id, not both.",
            // Exactly one of the two is required. Providers reject `oneOf` at
            // the top of a tool schema, so the description says it instead
            // and the app checks it.
            args_schema: json!({
                "type": "object",
                "properties": {
                    "name": {"type": "string", "description": "The app's name, such as the one in the Dock."},
                    "bundle_id": {"type": "string", "description": "Use instead of name when known."}
                }
            }),
            safety: SafetyCategory::Act,
            instant: vec![
                InstantRule::Prefix {
                    phrase: "open ",
                    arg: "name",
                },
                InstantRule::Prefix {
                    phrase: "launch ",
                    arg: "name",
                },
                InstantRule::Prefix {
                    phrase: "start ",
                    arg: "name",
                },
            ],
        },
        ToolSpec {
            name: "url.open",
            description: "Open a URL in the running browser that can handle it, else the default browser.",
            args_schema: json!({
                "type": "object",
                "properties": {"url": {"type": "string"}},
                "required": ["url"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "cursor.point",
            description: "Glide Flash's cursor to a target without acting.",
            args_schema: json!({
                "type": "object",
                "properties": {"target": target(), "label": {"type": "string"}},
                "required": ["target"]
            }),
            safety: SafetyCategory::Read,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "draw.mark",
            description: "Draw an arrow, circle, box, highlight or text on screen.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "id": {"type": "string"},
                    "kind": {"type": "string", "enum": ["arrow", "circle", "box", "highlight", "text"]},
                    "at": target(),
                    "to": target(),
                    "text": {"type": "string"},
                    "style": style()
                },
                "required": ["id", "kind", "at"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "draw.text",
            description: "Show a text card on screen near a target or Flash's cursor. Use it to write a note, answer or label the user should read.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "text": {"type": "string"},
                    "at": target(),
                    "size": {"type": "string", "enum": ["s", "m", "l", "xl"]},
                    "pinned": {"type": "boolean"}
                },
                "required": ["text"]
            }),
            safety: SafetyCategory::Act,
            instant: Vec::new(),
        },
        ToolSpec {
            name: "draw.edit",
            description: "Restyle, move, pin or unpin an existing mark or on-screen card. \"that\" means the item under the pointer, else the newest.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "id": {"type": "string", "description": "The mark or card id, or \"that\" for the item under the pointer, else the newest."},
                    "style": style(),
                    "at": target(),
                    "color": {"type": "string", "description": "A system colour name, keeping the current size."},
                    "sizeStep": {"type": "integer", "enum": [-1, 1], "description": "Grow (1) or shrink (-1) one size step."},
                    "move": {"type": "string", "enum": ["left", "right", "up", "down", "pointer"], "description": "Move relative to the current position, or to the pointer."},
                    "pinned": {"type": "boolean", "description": "Pin (true) so it stays until erased, or unpin (false)."}
                },
                "required": ["id"]
            }),
            safety: SafetyCategory::Act,
            instant: vec![
                InstantRule::Exact {
                    phrase: "bigger",
                    args: json!({ "id": "that", "sizeStep": 1 }),
                },
                InstantRule::Exact {
                    phrase: "make it bigger",
                    args: json!({ "id": "that", "sizeStep": 1 }),
                },
                InstantRule::Exact {
                    phrase: "make that bigger",
                    args: json!({ "id": "that", "sizeStep": 1 }),
                },
                InstantRule::Exact {
                    phrase: "smaller",
                    args: json!({ "id": "that", "sizeStep": -1 }),
                },
                InstantRule::Exact {
                    phrase: "make it smaller",
                    args: json!({ "id": "that", "sizeStep": -1 }),
                },
                InstantRule::Exact {
                    phrase: "make that smaller",
                    args: json!({ "id": "that", "sizeStep": -1 }),
                },
                InstantRule::Choice {
                    phrase: "make it ",
                    arg: "color",
                    choices: SYSTEM_COLORS,
                    base: json!({ "id": "that" }),
                },
                InstantRule::Choice {
                    phrase: "make that ",
                    arg: "color",
                    choices: SYSTEM_COLORS,
                    base: json!({ "id": "that" }),
                },
                InstantRule::Choice {
                    phrase: "turn it ",
                    arg: "color",
                    choices: SYSTEM_COLORS,
                    base: json!({ "id": "that" }),
                },
                InstantRule::Choice {
                    phrase: "turn that ",
                    arg: "color",
                    choices: SYSTEM_COLORS,
                    base: json!({ "id": "that" }),
                },
                InstantRule::Exact {
                    phrase: "move that",
                    args: json!({ "id": "that", "move": "pointer" }),
                },
                InstantRule::Exact {
                    phrase: "move it",
                    args: json!({ "id": "that", "move": "pointer" }),
                },
                InstantRule::Exact {
                    phrase: "move that here",
                    args: json!({ "id": "that", "move": "pointer" }),
                },
                InstantRule::Exact {
                    phrase: "move it here",
                    args: json!({ "id": "that", "move": "pointer" }),
                },
                InstantRule::Exact {
                    phrase: "move that left",
                    args: json!({ "id": "that", "move": "left" }),
                },
                InstantRule::Exact {
                    phrase: "move it left",
                    args: json!({ "id": "that", "move": "left" }),
                },
                InstantRule::Exact {
                    phrase: "move that right",
                    args: json!({ "id": "that", "move": "right" }),
                },
                InstantRule::Exact {
                    phrase: "move it right",
                    args: json!({ "id": "that", "move": "right" }),
                },
                InstantRule::Exact {
                    phrase: "move that up",
                    args: json!({ "id": "that", "move": "up" }),
                },
                InstantRule::Exact {
                    phrase: "move it up",
                    args: json!({ "id": "that", "move": "up" }),
                },
                InstantRule::Exact {
                    phrase: "move that down",
                    args: json!({ "id": "that", "move": "down" }),
                },
                InstantRule::Exact {
                    phrase: "move it down",
                    args: json!({ "id": "that", "move": "down" }),
                },
                InstantRule::Exact {
                    phrase: "pin that",
                    args: json!({ "id": "that", "pinned": true }),
                },
                InstantRule::Exact {
                    phrase: "pin it",
                    args: json!({ "id": "that", "pinned": true }),
                },
                InstantRule::Exact {
                    phrase: "unpin that",
                    args: json!({ "id": "that", "pinned": false }),
                },
                InstantRule::Exact {
                    phrase: "unpin it",
                    args: json!({ "id": "that", "pinned": false }),
                },
            ],
        },
        ToolSpec {
            name: "draw.erase",
            description: "Erase one mark or card, everything with \"all\", or the item under the pointer with \"that\".",
            args_schema: json!({
                "type": "object",
                "properties": {"id": {"type": "string", "description": "A mark or card id, \"all\", or \"that\" for the item under the pointer, else the newest."}},
                "required": ["id"]
            }),
            safety: SafetyCategory::Act,
            instant: vec![
                InstantRule::Exact {
                    phrase: "close that",
                    args: json!({ "id": "that" }),
                },
                InstantRule::Exact {
                    phrase: "close it",
                    args: json!({ "id": "that" }),
                },
                InstantRule::Exact {
                    phrase: "erase that",
                    args: json!({ "id": "that" }),
                },
                InstantRule::Exact {
                    phrase: "delete that",
                    args: json!({ "id": "that" }),
                },
            ],
        },
        ToolSpec {
            name: "wait",
            description: "Wait a short time or until an element appears.",
            args_schema: json!({
                "type": "object",
                "properties": {
                    "ms": {"type": "integer", "minimum": 0, "maximum": 5000},
                    "until": {"type": "object", "properties": {"target": target()}, "required": ["target"]}
                }
            }),
            safety: SafetyCategory::Read,
            instant: Vec::new(),
        },
    ]
}

/// Every tool in the catalog, in protocol order.
pub fn catalog() -> &'static [ToolSpec] {
    static CATALOG: OnceLock<Vec<ToolSpec>> = OnceLock::new();
    CATALOG.get_or_init(specs)
}

pub fn spec(name: &str) -> Option<&'static ToolSpec> {
    catalog().iter().find(|spec| spec.name == name)
}

pub fn names() -> Vec<&'static str> {
    catalog().iter().map(|spec| spec.name).collect()
}

/// The name a provider sees for a tool. OpenAI-compatible and Anthropic tool
/// names only allow letters, digits, `_` and `-`, so `app.open` goes out as
/// `app_open`.
pub fn wire_name(name: &str) -> String {
    name.replace('.', "_")
}

/// Maps a tool name a provider sent back to the catalog name. The catalog
/// name itself is accepted too; anything else is returned unchanged so the
/// gate can deny it as unknown.
pub fn from_wire(name: &str) -> String {
    catalog()
        .iter()
        .find(|spec| spec.name == name || wire_name(spec.name) == name)
        .map_or_else(|| name.to_owned(), |spec| spec.name.to_owned())
}

/// A natural label for a restyle call.
fn edit_label(call: &ToolCall) -> String {
    let id = call.args.get("id").and_then(Value::as_str);
    let target = match id {
        Some("that") | None => "that".to_owned(),
        Some(id) => id.to_owned(),
    };
    let it = target == "that";
    if let Some(pinned) = call.args.get("pinned").and_then(Value::as_bool) {
        return match (pinned, it) {
            (true, true) => "Pin that".to_owned(),
            (false, true) => "Unpin that".to_owned(),
            (true, false) => format!("Pin {target}"),
            (false, false) => format!("Unpin {target}"),
        };
    }
    if let Some(step) = call.args.get("sizeStep").and_then(Value::as_i64) {
        let direction = if step >= 0 { "bigger" } else { "smaller" };
        return if it {
            format!("Make it {direction}")
        } else {
            format!("Make {target} {direction}")
        };
    }
    if let Some(color) = call.args.get("color").and_then(Value::as_str) {
        return if it {
            format!("Make it {color}")
        } else {
            format!("Make {target} {color}")
        };
    }
    if let Some(direction) = call.args.get("move").and_then(Value::as_str) {
        return match (it, direction) {
            (true, "pointer") => "Move that".to_owned(),
            (true, direction) => format!("Move that {direction}"),
            (false, "pointer") => format!("Move {target}"),
            (false, direction) => format!("Move {target} {direction}"),
        };
    }
    "Edit the mark".to_owned()
}

/// A short human label for a call, shown in a notch step.
pub fn label(call: &ToolCall) -> String {
    let arg = |key: &str| call.args.get(key).and_then(Value::as_str);
    match call.name.as_str() {
        "app.open" => match (arg("name"), arg("bundle_id")) {
            (Some(name), _) => format!("Open {name}"),
            (None, Some(id)) => format!("Open {id}"),
            _ => "Open an app".to_owned(),
        },
        "url.open" => match arg("url") {
            Some(url) => format!("Open {url}"),
            None => "Open a link".to_owned(),
        },
        "screen.read" => "Read the screen".to_owned(),
        "screen.shot" => "Look at the screen".to_owned(),
        "window.list" => "Check open windows".to_owned(),
        "window.arrange" => match (arg("app"), arg("layout")) {
            (Some(app), Some(layout)) => format!("Arrange {app} ({layout})"),
            (None, Some(layout)) => format!("Arrange the window ({layout})"),
            _ => "Arrange the window".to_owned(),
        },
        "window.focus" => match arg("app") {
            Some(app) => format!("Focus {app}"),
            None => "Focus the window".to_owned(),
        },
        "ui.move" => "Move the pointer".to_owned(),
        "ui.click" => "Click".to_owned(),
        "ui.press" => "Press".to_owned(),
        "ui.type" => "Type".to_owned(),
        "ui.keys" => "Press keys".to_owned(),
        "ui.set_value" => "Set text".to_owned(),
        "ui.focus" => "Focus".to_owned(),
        "ui.drag" => "Drag".to_owned(),
        "cursor.point" => "Point".to_owned(),
        "draw.mark" => "Draw".to_owned(),
        "draw.text" => "Write on screen".to_owned(),
        "draw.edit" => edit_label(call),
        "draw.erase" => match arg("id") {
            Some("that") => "Close that".to_owned(),
            Some(id) => format!("Erase {id}"),
            None => "Erase the marks".to_owned(),
        },
        "ui.scroll" => match call.args.get("dy").and_then(Value::as_f64) {
            Some(dy) if dy < 0.0 => "Scroll up".to_owned(),
            Some(dy) if dy > 0.0 => "Scroll down".to_owned(),
            _ => "Scroll".to_owned(),
        },
        other => match spec(other) {
            Some(spec) => {
                let mut chars = spec.description.chars();
                match chars.next() {
                    Some(first) => first.to_uppercase().chain(chars).collect(),
                    None => other.to_owned(),
                }
            }
            None => other.to_owned(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::ToolCall;
    use std::collections::BTreeSet;

    #[test]
    fn catalog_lists_every_protocol_tool_once() {
        let names: Vec<&str> = names();
        let expected = [
            "screen.read",
            "screen.shot",
            "ui.press",
            "ui.set_value",
            "ui.focus",
            "ui.click",
            "ui.type",
            "ui.keys",
            "ui.scroll",
            "ui.drag",
            "ui.move",
            "window.list",
            "window.arrange",
            "window.focus",
            "app.open",
            "url.open",
            "cursor.point",
            "draw.mark",
            "draw.text",
            "draw.edit",
            "draw.erase",
            "wait",
        ];
        assert_eq!(names, expected);
        let unique: BTreeSet<&str> = names.iter().copied().collect();
        assert_eq!(unique.len(), expected.len());
    }

    #[test]
    fn every_spec_has_a_valid_object_schema() {
        for spec in catalog() {
            assert_eq!(
                spec.args_schema.get("type").and_then(Value::as_str),
                Some("object"),
                "{}",
                spec.name
            );
            assert!(!spec.description.is_empty(), "{}", spec.name);
        }
    }

    #[test]
    fn wire_names_fit_provider_rules_and_map_back() {
        for spec in catalog() {
            let wire = wire_name(spec.name);
            assert!(!wire.is_empty() && wire.len() <= 64, "{wire}");
            assert!(
                wire.chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'),
                "{wire}"
            );
            assert_eq!(from_wire(&wire), spec.name);
            assert_eq!(from_wire(spec.name), spec.name);
        }
        let unique: BTreeSet<String> = catalog().iter().map(|s| wire_name(s.name)).collect();
        assert_eq!(unique.len(), catalog().len());
        assert_eq!(wire_name("ui.set_value"), "ui_set_value");
        assert_eq!(from_wire("made_up"), "made_up");
    }

    #[test]
    fn schemas_have_no_top_level_combinators() {
        // Anthropic rejects oneOf, anyOf and allOf at the top of input_schema.
        for spec in catalog() {
            for key in ["oneOf", "anyOf", "allOf"] {
                assert!(
                    spec.args_schema.get(key).is_none(),
                    "{} has {key}",
                    spec.name
                );
            }
        }
    }

    #[test]
    fn the_catalog_carries_the_instant_phrasings() {
        let with_instant: Vec<&str> = catalog()
            .iter()
            .filter(|spec| !spec.instant.is_empty())
            .map(|spec| spec.name)
            .collect();
        assert!(with_instant.contains(&"app.open"));
        assert!(with_instant.contains(&"ui.scroll"));
        for spec in catalog() {
            for rule in &spec.instant {
                match rule {
                    InstantRule::Prefix { phrase, arg } => {
                        assert!(!phrase.is_empty(), "{}", spec.name);
                        assert!(spec.args_schema["properties"].get(*arg).is_some());
                    }
                    InstantRule::Choice {
                        phrase,
                        arg,
                        choices,
                        base,
                    } => {
                        assert!(!phrase.is_empty(), "{}", spec.name);
                        assert!(!choices.is_empty(), "{}", spec.name);
                        assert!(
                            spec.args_schema["properties"].get(*arg).is_some(),
                            "{}",
                            spec.name
                        );
                        for key in base.as_object().expect("base object").keys() {
                            assert!(spec.args_schema["properties"].get(key).is_some(), "{key}");
                        }
                    }
                    InstantRule::Exact { phrase, args } => {
                        assert!(!phrase.is_empty(), "{}", spec.name);
                        assert!(args.is_object(), "{}", spec.name);
                        for key in args.as_object().expect("args object").keys() {
                            assert!(spec.args_schema["properties"].get(key).is_some(), "{key}");
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn labels_read_naturally() {
        let call = ToolCall {
            id: "i1".into(),
            name: "app.open".into(),
            args: json!({"name": "Notes"}),
        };
        assert_eq!(label(&call), "Open Notes");
        let read = ToolCall {
            id: "i2".into(),
            name: "screen.read".into(),
            args: json!({}),
        };
        assert_eq!(label(&read), "Read the screen");
        let down = ToolCall {
            id: "i3".into(),
            name: "ui.scroll".into(),
            args: json!({"dx": 0, "dy": 500}),
        };
        assert_eq!(label(&down), "Scroll down");
    }
}
