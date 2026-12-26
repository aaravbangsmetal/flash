# Speed harness (P2.7)

`scripts/speed` measures the core from the session's start to the first
`tool.call` and to the turn ending, for every route. Numbers go in
[`docs/evidence.md`](../../../docs/evidence.md#p27-speed-run). It is a
standalone Rust crate (`flash-speed`) that links `flash-core` directly, so it
never launches the app, touches the mic, installs a monitor or posts input.

## Commands

```sh
scripts/speed                 # fixture/local tables for every route (default)
scripts/speed live <route>    # one live-provider run, prints one evidence row
scripts/speed routes          # live routes and the environment each reads
```

`scripts/speed` builds the harness with the release profile into the repo's
gitignored `target/` and runs it. Fixture mode takes about a minute (N = 20
runs per cell and 150 ms per warmed request); live mode allows up to 90 s per
turn.

## Fixture mode

Fixture mode is repeatable without keys or network. It prints Markdown tables:

- **Fixture routes:** `session.start` → first `tool.call`, `user.final` → first
  `tool.call` cold and warmed by `user.partial`, `user.final` → done, and
  `session.start` → done. N = 20 per cell, median and p95 in ms.
- **Early work:** `user.partial` → warm request sent; first bytes that complete
  the first tool call → first `tool.call`; and whether the first `tool.call`
  arrived while the rest of the response stream was still held.
- **Instant matcher and gate:** `instant::match_request` alone and through
  `Session` (no model engine is built), plus pure `gate::check_with`.
- **Speed-rule probes:** the `docs/brains.md › Speed` checks the harness can
  observe from recorded request bodies and event order.

Request: `open Notes and write hello`. The recorded tool streams open Notes,
read the screen, then answer `Done.`; the `screen.read` result is a readable
fixture (`app "Notes" …` with an element line) so the vision fallback never
fires. The task is always the same, and `user.final` is the key-up anchor.

How each route is driven:

| Route kind | Engine | Transport |
|---|---|---|
| Text (OpenAI-compatible, Anthropic, Gemini, Vertex, Azure OpenAI, Bedrock) | production engine with `EngineOptions::default()` (150 ms `warm_delay`) | in-process fake `Transport` feeding `core/tests/fixtures/`; bytes are chunked at the event that completes the first tool call, and the rest is held until that call has reached the session |
| Codex | production `Codex` engine | scripted `fake_codex` binary (same JSON-RPC script as `core/tests/routes.rs`), spawned by the real child-process code |
| OpenAI Realtime, Gemini Live | production engines with `LiveOptions::default()` | in-process fake `Connector`/`Socket` feeding the recorded `.jsonl` fixtures; the engine connects at `session.start`, the harness acknowledges setup, sends a typed `user.final` turn, pushes the tool stream, answers the tool result and pushes the follow-up |

This means fixture timings measure the core's own work — JSON, worker thread
handoff, streaming parse, safety gate, dispatch and event encoding — and not
provider network time. The live tables are filled by the live command.

`user.final` is used for the live engines too, so every route has the same
key-up anchor. Real microphone audio through a live engine is not part of this
harness; it is the P1.7 runbook's live session.

## Live mode

```sh
scripts/speed live openai-compatible
scripts/speed live anthropic
scripts/speed live gemini
scripts/speed live vertex
scripts/speed live azure-openai
scripts/speed live bedrock
scripts/speed live openai-realtime
scripts/speed live gemini-live
scripts/speed live codex
```

Each run uses the real `engine::build`, sends one `user.final` turn (`open
Notes and write hello`), auto-replies to every `tool.call`, and waits for the
turn to end. It prints one row for the live table in `docs/evidence.md`:
date, short commit, Mac model, macOS, route, model, key-up → first action,
first action → done, key-up → done, and the method. Keys, URLs and the typed
turn are never printed. The turn is typed text for every route, including the
live engines (they take a text turn over the WebSocket); it is not a
microphone measurement.

Environment (`scripts/speed routes` prints this too):

| Route | Environment |
|---|---|
| `openai-compatible` | `OPENAI_API_KEY` (optional with `OPENAI_BASE_URL`), `OPENAI_MODEL`, `OPENAI_BASE_URL` (optional; set it to a local server, OpenRouter, Groq, …) |
| `anthropic` | `ANTHROPIC_API_KEY`, `ANTHROPIC_MODEL`, `ANTHROPIC_BASE_URL` (optional) |
| `gemini` | `GEMINI_API_KEY`, `GEMINI_MODEL` |
| `vertex` | `VERTEX_ACCESS_TOKEN`, `VERTEX_PROJECT`, `VERTEX_REGION`, `VERTEX_MODEL` |
| `azure-openai` | `AZURE_OPENAI_API_KEY`, `AZURE_OPENAI_ENDPOINT`, `AZURE_OPENAI_API_VERSION`, `AZURE_OPENAI_MODEL` |
| `bedrock` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`, `BEDROCK_MODEL`, `AWS_SESSION_TOKEN` (optional) |
| `openai-realtime` | `OPENAI_API_KEY`, `OPENAI_REALTIME_MODEL` |
| `gemini-live` | `GEMINI_API_KEY`, `GEMINI_LIVE_MODEL` |
| `codex` | the user's installed, signed-in `codex` CLI; `FLASH_CODEX_BIN` (optional) |

Model ids always come from the environment. The harness has no built-in model
list, and a missing environment variable exits with a message naming it.

The live command's transport path is covered without a provider key by
pointing `OPENAI_BASE_URL` at a localhost mock OpenAI-compatible server; that
row is recorded in `docs/evidence.md` under the local loopback check, not in
the live-provider table.

## Not run by this harness

- Real providers: need the owner's keys (or a signed-in `codex`), so the
  live-provider table starts empty.
- Microphone and speech audio on the live engines, barge-in, and the app's
  notch/cursor/voice UI: these need a live session and are in the
  [P1.7 runbook](../README.md#the-automated-half).
- Anything in the app: the harness links `flash-core` only.
