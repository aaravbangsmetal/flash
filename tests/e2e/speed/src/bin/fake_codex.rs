//! A scripted `codex app-server` child for the speed harness. It speaks the
//! same recorded script as `core/tests/routes.rs`'s fake Codex: one turn that
//! runs a command step, says "Opening.", asks for `app_open`, then finishes
//! after the tool result. It never touches the network or the real CLI.

use serde_json::{Value, json};
use std::io::{self, BufRead, Write};

const TURN_SCRIPT: &[&str] = &[
    r#"{"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"inProgress"}}}"#,
    r#"{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"commandExecution","id":"cmd-1","command":"ls","status":"inProgress"}}}"#,
    r#"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":"{{turn}}","itemId":"msg-1","delta":"Opening."}}"#,
    r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"commandExecution","id":"cmd-1","command":"ls","status":"completed"}}}"#,
    r#"{"jsonrpc":"2.0","id":900,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"{{turn}}","callId":"call_open","tool":"app_open","arguments":{"name":"Notes"}}}"#,
];

const AFTER_TOOL_SCRIPT: &[&str] = &[
    r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"agentMessage","id":"msg-1","text":"Opening."}}}"#,
    r#"{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thread-1","turnId":"{{turn}}","item":{"type":"dynamicToolCall","id":"dyn-1","tool":"app_open","status":"completed","arguments":{}}}}"#,
    r#"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"{{turn}}","status":"completed"}}}"#,
];

fn main() {
    let log = std::env::var_os("FLASH_SPEED_CODEX_LOG");
    let stdin = io::stdin();
    let mut stdout = io::stdout();
    let mut turn_counter = 0u64;
    let mut current_turn = String::new();
    let mut tool_responded = false;
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let text = line.trim();
        if text.is_empty() {
            continue;
        }
        log_line(log.as_deref(), text);
        let Ok(value) = serde_json::from_str::<Value>(text) else {
            continue;
        };
        if let Some(id) = value.get("id").and_then(Value::as_u64)
            && (value.get("result").is_some() || value.get("error").is_some())
            && id == 900
            && !tool_responded
        {
            tool_responded = true;
            for line in AFTER_TOOL_SCRIPT {
                send(&mut stdout, &expand(line, &current_turn));
            }
            continue;
        }
        let Some(method) = value.get("method").and_then(Value::as_str) else {
            continue;
        };
        let Some(id) = value.get("id").cloned() else {
            continue;
        };
        match method {
            "initialize" => send(
                &mut stdout,
                &json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "codexHome": "/tmp/codex-test",
                        "platformFamily": "unix",
                        "platformOs": "macos",
                        "userAgent": "codex-test",
                    },
                })
                .to_string(),
            ),
            "thread/start" => {
                send(
                    &mut stdout,
                    &json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "approvalPolicy": "never",
                            "approvalsReviewer": "user",
                            "cwd": "/tmp/codex-test",
                            "model": "test",
                            "modelProvider": "openai",
                            "sandbox": "read-only",
                            "thread": {"id": "thread-1"},
                        },
                    })
                    .to_string(),
                );
                log_line(log.as_deref(), r#"{"marker":"thread/start-replied"}"#);
            }
            "turn/start" => {
                turn_counter += 1;
                current_turn = format!("turn-{turn_counter}");
                send(
                    &mut stdout,
                    &json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {"turn": {"id": current_turn, "status": "inProgress"}},
                    })
                    .to_string(),
                );
                for line in TURN_SCRIPT {
                    send(&mut stdout, &expand(line, &current_turn));
                }
            }
            "turn/interrupt" => {
                send(
                    &mut stdout,
                    &json!({"jsonrpc": "2.0", "id": id, "result": {}}).to_string(),
                );
                send(
                    &mut stdout,
                    &json!({
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": {
                            "threadId": "thread-1",
                            "turn": {"id": current_turn, "status": "interrupted"},
                        },
                    })
                    .to_string(),
                );
            }
            _ => {}
        }
    }
}

fn send(stdout: &mut io::Stdout, text: &str) {
    let _ = writeln!(stdout, "{text}");
    let _ = stdout.flush();
}

fn expand(line: &str, turn: &str) -> String {
    line.replace("{{turn}}", turn)
        .replace("{{thread}}", "thread-1")
}

fn log_line(path: Option<&std::ffi::OsStr>, line: &str) {
    let Some(path) = path else { return };
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(file, "{line}");
    }
}
