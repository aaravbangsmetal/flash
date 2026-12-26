//! Live-provider run for P2.7. One route per invocation with real credentials
//! from the owner's environment. Console output carries timings, ids and the
//! model name only; keys are read into `BrainConfig` and never printed.

use flash_core::catalog;
use flash_core::engine;
use flash_core::protocol::{
    BrainConfig, BrainKind, CloudConfig, Inbound, Outbound, PROTOCOL_VERSION, SessionState,
    Settings, StopReason,
};
use flash_core::session::Session;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

const REQUEST: &str = "open Notes and write hello";
const SCREEN: &str = "app \"Notes\" com.apple.Notes\n#1 window \"Notes\" @0,0,800,600\n#2 text \"Draft\" @10,10,200,30";
const TIMEOUT: Duration = Duration::from_secs(90);

const ROUTES: &[(&str, &str)] = &[
    (
        "openai-compatible",
        "OPENAI_API_KEY (optional with OPENAI_BASE_URL), OPENAI_MODEL, OPENAI_BASE_URL (optional)",
    ),
    (
        "anthropic",
        "ANTHROPIC_API_KEY, ANTHROPIC_MODEL, ANTHROPIC_BASE_URL (optional)",
    ),
    ("gemini", "GEMINI_API_KEY, GEMINI_MODEL"),
    (
        "vertex",
        "VERTEX_ACCESS_TOKEN, VERTEX_PROJECT, VERTEX_REGION, VERTEX_MODEL",
    ),
    (
        "azure-openai",
        "AZURE_OPENAI_API_KEY, AZURE_OPENAI_ENDPOINT, AZURE_OPENAI_API_VERSION, AZURE_OPENAI_MODEL",
    ),
    (
        "bedrock",
        "AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGION, BEDROCK_MODEL, AWS_SESSION_TOKEN (optional)",
    ),
    ("openai-realtime", "OPENAI_API_KEY, OPENAI_REALTIME_MODEL"),
    ("gemini-live", "GEMINI_API_KEY, GEMINI_LIVE_MODEL"),
    (
        "codex",
        "the user's installed, signed-in codex CLI (FLASH_CODEX_BIN optional)",
    ),
];

fn env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

fn required(name: &str) -> Result<String, String> {
    env(name).ok_or_else(|| format!("set {name}"))
}

fn route_config(route: &str) -> Result<BrainConfig, String> {
    let config = match route {
        "openai-compatible" => {
            let base_url = env("OPENAI_BASE_URL");
            let api_key = env("OPENAI_API_KEY");
            if base_url.is_none() && api_key.is_none() {
                return Err("set OPENAI_API_KEY (or OPENAI_BASE_URL for a local server)".into());
            }
            BrainConfig {
                kind: BrainKind::OpenaiCompatible,
                base_url,
                model: required("OPENAI_MODEL")?,
                api_key,
                ..BrainConfig::default()
            }
        }
        "anthropic" => BrainConfig {
            kind: BrainKind::Anthropic,
            base_url: env("ANTHROPIC_BASE_URL"),
            model: required("ANTHROPIC_MODEL")?,
            api_key: Some(required("ANTHROPIC_API_KEY")?),
            ..BrainConfig::default()
        },
        "gemini" => BrainConfig {
            kind: BrainKind::Gemini,
            model: required("GEMINI_MODEL")?,
            api_key: Some(required("GEMINI_API_KEY")?),
            ..BrainConfig::default()
        },
        "vertex" => BrainConfig {
            kind: BrainKind::Vertex,
            model: required("VERTEX_MODEL")?,
            cloud: Box::new(CloudConfig {
                region: Some(required("VERTEX_REGION")?),
                project: Some(required("VERTEX_PROJECT")?),
                access_token: Some(required("VERTEX_ACCESS_TOKEN")?),
                ..CloudConfig::default()
            }),
            ..BrainConfig::default()
        },
        "azure-openai" => BrainConfig {
            kind: BrainKind::AzureOpenai,
            model: required("AZURE_OPENAI_MODEL")?,
            api_key: Some(required("AZURE_OPENAI_API_KEY")?),
            cloud: Box::new(CloudConfig {
                endpoint: Some(required("AZURE_OPENAI_ENDPOINT")?),
                api_version: Some(required("AZURE_OPENAI_API_VERSION")?),
                ..CloudConfig::default()
            }),
            ..BrainConfig::default()
        },
        "bedrock" => BrainConfig {
            kind: BrainKind::Bedrock,
            model: required("BEDROCK_MODEL")?,
            cloud: Box::new(CloudConfig {
                region: Some(required("AWS_REGION")?),
                access_key_id: Some(required("AWS_ACCESS_KEY_ID")?),
                secret_access_key: Some(required("AWS_SECRET_ACCESS_KEY")?),
                session_token: env("AWS_SESSION_TOKEN"),
                ..CloudConfig::default()
            }),
            ..BrainConfig::default()
        },
        "openai-realtime" => BrainConfig {
            kind: BrainKind::OpenaiRealtime,
            model: required("OPENAI_REALTIME_MODEL")?,
            api_key: Some(required("OPENAI_API_KEY")?),
            ..BrainConfig::default()
        },
        "gemini-live" => BrainConfig {
            kind: BrainKind::GeminiLive,
            model: required("GEMINI_LIVE_MODEL")?,
            api_key: Some(required("GEMINI_API_KEY")?),
            ..BrainConfig::default()
        },
        "codex" => BrainConfig {
            kind: BrainKind::Codex,
            model: String::new(),
            ..BrainConfig::default()
        },
        other => {
            return Err(format!(
                "unknown route {other:?}; run `scripts/speed routes`"
            ));
        }
    };
    Ok(config)
}

fn command_output(program: &str, args: &[&str]) -> String {
    std::process::Command::new(program)
        .args(args)
        .output()
        .ok()
        .filter(|output| output.status.success())
        .and_then(|output| String::from_utf8(output.stdout).ok())
        .map(|text| text.trim().to_owned())
        .filter(|text| !text.is_empty())
        .unwrap_or_else(|| "unknown".into())
}

pub fn print_routes() {
    println!(
        "Routes for `scripts/speed live <route>` (environment variables read, never printed):"
    );
    for (route, envs) in ROUTES {
        println!("  {route:<18} {envs}");
    }
    println!();
    println!(
        "Model ids and endpoints are always yours from the environment; the harness has no built-in model list."
    );
    println!(
        "The live run sends one typed turn `{REQUEST}` (user.final), replies to every tool.call, and waits for the turn to end. Run it once per route; put the printed rows in docs/evidence.md."
    );
}

fn hello() -> Inbound {
    Inbound::Hello {
        protocol: PROTOCOL_VERSION,
        shell: "speed".into(),
        tools: catalog::names().into_iter().map(str::to_owned).collect(),
    }
}

fn wait(wake: &Receiver<()>, left: Duration) {
    match wake.recv_timeout(left) {
        Ok(()) => {}
        Err(RecvTimeoutError::Timeout) => {}
        Err(RecvTimeoutError::Disconnected) => std::thread::sleep(Duration::from_millis(1)),
    }
    while wake.try_recv().is_ok() {}
}

fn first_listening(log: &[(Instant, Outbound)], from: usize) -> Option<Instant> {
    log.iter().skip(from).find_map(|(at, event)| match event {
        Outbound::State {
            state: SessionState::Listening,
        } => Some(*at),
        _ => None,
    })
}

pub fn run(route: &str) {
    let config = match route_config(route) {
        Ok(config) => config,
        Err(message) => {
            eprintln!("flash-speed live: {message}");
            std::process::exit(2);
        }
    };
    let route_name: &'static str = ROUTES
        .iter()
        .find(|(name, _)| *name == route)
        .map(|(name, _)| *name)
        .unwrap_or("unknown");
    let model = if config.model.is_empty() {
        "codex".to_owned()
    } else {
        config.model.clone()
    };
    let mut session = Session::new(engine::build);
    let (tx, wake) = mpsc::channel::<()>();
    session.set_waker(Arc::new(move || {
        let _ = tx.send(());
    }));
    let mut log: Vec<(Instant, Outbound)> = Vec::new();
    let record = |log: &mut Vec<(Instant, Outbound)>, out: Vec<Outbound>, at: Instant| {
        for event in out {
            log.push((at, event));
        }
    };
    record(&mut log, session.handle(hello()), Instant::now());
    let setup = Instant::now();
    record(
        &mut log,
        session.handle(Inbound::Config {
            brain: Some(config.clone()),
            settings: Settings::default(),
            speech: None,
        }),
        setup,
    );
    let t_start = Instant::now();
    let out = session.handle(Inbound::SessionStart);
    record(&mut log, out, Instant::now());
    let t_final = Instant::now();
    let out = session.handle(Inbound::UserFinal {
        text: REQUEST.into(),
    });
    record(&mut log, out, Instant::now());
    let from = 0usize;
    let deadline = Instant::now() + TIMEOUT;
    let mut replied: HashSet<String> = HashSet::new();
    let mut action: Option<Instant> = None;
    let mut done: Option<Instant> = None;
    let mut tool_names: Vec<String>;
    let mut errors: Vec<String> = Vec::new();
    loop {
        let out = session.pump();
        let at = Instant::now();
        record(&mut log, out, at);
        if action.is_none()
            && let Some((idx, at)) =
                log[from..]
                    .iter()
                    .enumerate()
                    .find_map(|(index, (at, event))| match event {
                        Outbound::ToolCall { .. } => Some((index + from, *at)),
                        _ => None,
                    })
        {
            action = Some(at);
            let _ = idx;
        }
        let calls: Vec<(String, String)> = log[from..]
            .iter()
            .filter_map(|(_, event)| match event {
                Outbound::ToolCall { id, name, .. } => Some((id.clone(), name.clone())),
                _ => None,
            })
            .collect();
        tool_names = calls.iter().map(|(_, name)| name.clone()).collect();
        let mut replied_now = false;
        for (id, name) in &calls {
            if replied.insert(id.clone()) {
                let output = if name == "screen.read" {
                    json!({"text": SCREEN})
                } else {
                    Value::Null
                };
                let before = Instant::now();
                let out = session.handle(Inbound::ToolResult {
                    id: id.clone(),
                    ok: true,
                    output,
                    error: None,
                });
                let at = before + (Instant::now() - before) / 2;
                record(&mut log, out, at);
                replied_now = true;
            }
        }
        for (_, event) in log[from..]
            .iter()
            .filter(|(_, event)| matches!(event, Outbound::Error { .. }))
        {
            if let Outbound::Error { code, message } = event {
                let line = format!("{code:?}: {message}");
                if !errors.contains(&line) {
                    errors.push(line);
                }
            }
        }
        if let Some(action_at) = action
            && let Some(done_at) = first_listening(
                &log,
                log.iter()
                    .position(|(_, event)| matches!(event, Outbound::ToolCall { .. }))
                    .unwrap_or(0)
                    + 1,
            )
        {
            done = Some(done_at.max(action_at));
            break;
        }
        if replied_now {
            continue;
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        wait(&wake, left);
    }
    let stop_at = Instant::now();
    record(
        &mut log,
        session.handle(Inbound::SessionStop {
            reason: StopReason::Menu,
        }),
        stop_at,
    );
    match (action, done) {
        (Some(action_at), Some(done_at)) => {
            let _ = t_start;
            let key_to_action = action_at.saturating_duration_since(t_final);
            let action_to_done = done_at.saturating_duration_since(action_at);
            let key_to_done = done_at.saturating_duration_since(t_final);
            let date = command_output("date", &["+%F"]);
            let commit = command_output("git", &["rev-parse", "--short", "HEAD"]);
            let mac = command_output("sysctl", &["-n", "hw.model"]);
            let macos = command_output("sw_vers", &["-productVersion"]);
            println!(
                "| Date | Commit | Mac model | macOS | Route | Model | Key-up → first action (ms) | First action → done (ms) | Key-up → done (ms) | Method |"
            );
            println!("|---|---|---|---|---|---|---|---|---|---|");
            println!(
                "| {date} | {commit} | {mac} | {macos} | `{route_name}` | `{model}` | {:.1} | {:.1} | {:.1} | live provider, harness `user.final` text turn `{REQUEST}`, tool results auto-replied, 1 run |",
                key_to_action.as_secs_f64() * 1000.0,
                action_to_done.as_secs_f64() * 1000.0,
                key_to_done.as_secs_f64() * 1000.0
            );
            println!();
            println!("Tools called: {}", tool_names.join(", "));
            if tool_names.iter().any(|name| name == "screen.shot") {
                println!(
                    "Note: the model asked for a screenshot; this run is not a text-only screen path."
                );
            }
        }
        (None, _) => {
            eprintln!(
                "flash-speed live {route_name}: no tool.call within {} s for `{REQUEST}`; tools seen: {:?}; errors: {:?}",
                TIMEOUT.as_secs(),
                tool_names,
                errors
            );
            std::process::exit(1);
        }
        (Some(_), None) => {
            eprintln!(
                "flash-speed live {route_name}: first tool.call arrived but the turn did not end within {} s; errors: {:?}",
                TIMEOUT.as_secs(),
                errors
            );
            std::process::exit(1);
        }
    }
}
