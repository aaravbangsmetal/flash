//! `flash-speed`: the repeatable speed harness for Flash's core.
//!
//! `fixture` (default) measures every route with recorded fixtures and local
//! fakes: session start → first `tool.call` → done, the instant matcher and
//! the streaming parse latency. `live <route>` measures one real provider
//! route with the owner's environment credentials. Numbers only; no keys are
//! printed. See `tests/e2e/speed/README.md`.

mod fixture;
mod live;
mod stats;

use std::process::ExitCode;

fn usage() {
    println!(
        "flash-speed — measured speed run for the Flash core\n\n\
         Usage:\n  \
           scripts/speed [fixture]            fixture and local timings for every route (default)\n  \
           scripts/speed live <route>         one live-provider run; see `scripts/speed routes`\n  \
           scripts/speed routes               list live routes and the environment they read\n\n\
         Fixture mode prints Markdown tables: route timings (N = {n} runs), early work,\n\
         instant matcher, gate, and speed-rule probes. The live mode prints one\n\
         evidence table row for docs/evidence.md. Live engine routes use a typed\n\
         `user.final` turn so the timing anchor is the same for every route.",
        n = 20
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        None | Some("fixture") | Some("--fixture") => {
            fixture::run();
            ExitCode::SUCCESS
        }
        Some("live") | Some("--live") => match args.get(1) {
            Some(route) if !route.starts_with('-') => {
                live::run(route);
                ExitCode::SUCCESS
            }
            _ => {
                eprintln!("flash-speed live: give one route; run `scripts/speed routes`");
                ExitCode::from(2)
            }
        },
        Some("routes") | Some("--routes") => {
            live::print_routes();
            ExitCode::SUCCESS
        }
        Some("help") | Some("--help") | Some("-h") => {
            usage();
            ExitCode::SUCCESS
        }
        Some(other) => {
            eprintln!("flash-speed: unknown command {other:?}");
            usage();
            ExitCode::from(2)
        }
    }
}
