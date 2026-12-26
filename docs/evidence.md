# Evidence

Measured results only. Each entry gives the date, commit, Mac model, macOS version, route and model, the method, and the numbers. Estimates and targets belong in [brains](brains.md#target-feel), never here.

P1.7's live run fills the table below. P2.7's fixture and local measurements, the rule audit and the live-provider table follow it. The steps are in [the runbook](../tests/e2e/README.md).

## P1.7 live run — 2026-12-25

| Date | Commit | Mac model | macOS | Route and model | Task | Time (s) | Method |
|---|---|---|---|---|---|---|---|
| | | | | | Open an app | | |
| | | | | | Write text into a document | | |
| | | | | | Point at a button | | |

## P2.7 speed run

**2026-12-26, fixture and local measurements.** Live-provider numbers are not
measured yet; see [the live-provider table](#p27-live-provider-run) and why
P2.7 stays unchecked in [phases](phases.md#phase-2-real-time-and-every-route).

### Machine and build

| Item | Value |
|---|---|
| Date | 2026-12-26 |
| Commit | `51a09fe` (`feat/g8-speed`, harness commit; core code identical to `34e518c`) |
| Mac model | Mac14,2 |
| macOS | 27.2.1 (26B131) |
| Arch / Rust | arm64, rustc 1.100.0, cargo 1.100.0 |
| Build | `scripts/speed` builds `flash-speed` with Cargo's `release` profile (optimised `flash-core`) |
| Harness | `scripts/speed` (default fixture mode), N = 20 runs per cell, median [p95] |
| Anchor | `session.start` for session start, `user.final` for key-up, first `state: listening` after the first `tool.call` for done |
| Task | request `open Notes and write hello`; recorded tool streams open Notes, read the screen, then answer `Done.` |
| Source of numbers | `scripts/speed` run from the repo root on this Mac; output tables copied below |

**What is fixture and what is live.** Every number in this section is
fixture/local: recorded provider fixtures in `core/tests/fixtures/`, an
in-process fake HTTP transport for the text routes, an in-process fake
WebSocket peer for the live routes, and a scripted `codex app-server` child
(same JSON-RPC script as `core/tests/routes.rs`). No network, provider or key
is used. These timings measure the core's own work (JSON, worker handoff,
streaming parse, safety gate, dispatch, event encoding) with a zero-latency
server; they do **not** include provider think time, network time, a real
model or microphone audio. They are not live-provider numbers.

Live routes (`openai_realtime`, `gemini_live`) use the production engines and
`LiveOptions::default()` against the fake WebSocket. The harness lets the
engine connect at `session.start`, acknowledges setup, sends a typed
`user.final` turn, pushes the recorded tool stream, answers the tool result and
pushes the recorded follow-up. The typed turn gives every route the same
key-up anchor; real microphone audio and barge-in are the P1.7 runbook's live
session. Codex's child is scripted, so its numbers cover the core's process
handling, JSON-RPC, step mapping and tool bridge, not Codex's own model time.

### Fixture route timings

`scripts/speed` fixture mode, medians with p95 in brackets, milliseconds,
N = 20 runs per cell. `warmed` sends `user.partial` first and `user.final`
about 170 ms later (after the 150 ms warm request has fired).

| Route | Model | `session.start` → first `tool.call` | `user.final` → first `tool.call` (cold) | `user.final` → first `tool.call` (warmed by `user.partial`) | `user.final` → done | `session.start` → done |
|---|---|---|---|---|---|---|
| OpenAI-compatible (OpenAI / OpenRouter / local) | fast-model | 0.270 [0.414] | 0.269 [0.413] | 0.055 [0.076] | 0.454 [0.685] | 0.455 [0.686] |
| Anthropic API | claude-test | 0.133 [0.159] | 0.133 [0.159] | 0.046 [0.070] | 0.240 [0.291] | 0.240 [0.291] |
| Gemini API | gemini-test | 0.183 [0.215] | 0.183 [0.215] | 0.058 [0.078] | 0.340 [0.376] | 0.340 [0.377] |
| Vertex AI | gemini-test | 0.186 [0.216] | 0.186 [0.215] | 0.053 [0.060] | 0.340 [0.376] | 0.340 [0.377] |
| Azure OpenAI | deploy-1 | 0.148 [0.171] | 0.147 [0.171] | 0.059 [0.074] | 0.264 [0.293] | 0.265 [0.293] |
| Bedrock | amazon.nova-test | 0.202 [0.234] | 0.202 [0.233] | 0.061 [0.078] | 0.377 [0.421] | 0.377 [0.422] |
| Codex (scripted app-server child) | user's signed-in plan (scripted) | 0.605 [0.762] | 0.540 [0.691] | n/a (process warm from `config`) | 0.925 [1.09] | 0.990 [1.16] |
| OpenAI Realtime | realtime-test | 0.848 [1.09] | 0.141 [0.157] | n/a (live) | 0.772 [0.871] | 1.47 [1.82] |
| Gemini Live | gemini-live-test | 1.05 [1.37] | 0.109 [0.148] | n/a (live) | 0.727 [0.889] | 1.72 [2.10] |

For the live routes, `session.start` → first `tool.call` includes the fake
connect and setup exchange; `user.final` → first `tool.call` includes the
harness waiting for the engine's turn plus the fixture push, so it is close to
the streaming parse number below.

### Early work and streaming parse

`scripts/speed` fixture mode, medians with p95 in brackets, milliseconds,
N = 20 runs per cell. `first bytes` is when the first chunk that completes the
first tool call is handed to the engine worker (text routes: the rest of the
response stream is held until that call has reached the session) or when the
recorded server lines are pushed (live routes).

| Route | `user.partial` → warm request sent | first bytes → first `tool.call` | first `tool.call` before the rest of the stream |
|---|---|---|---|
| OpenAI-compatible | 153.2 [153.2] | 0.040 [0.060] | yes |
| Anthropic API | 153.1 [153.2] | 0.023 [0.028] | yes |
| Gemini API | 153.2 [153.3] | 0.021 [0.029] | yes |
| Vertex AI | 153.2 [153.2] | 0.021 [0.023] | yes |
| Azure OpenAI | 151.3 [153.2] | 0.024 [0.032] | yes |
| Bedrock | 153.3 [153.3] | 0.023 [0.029] | yes |
| Codex (scripted) | n/a | n/a | n/a |
| OpenAI Realtime | n/a | 0.077 [0.088] | n/a (whole fixture pushed) |
| Gemini Live | n/a | 0.050 [0.065] | n/a (whole fixture pushed) |

The warm request fires about 150 ms after the last partial because that is
`EngineOptions::default().warm_delay` (150 ms); the extra 1–3 ms is worker
handoff.

### Instant matcher and gate

`scripts/speed` fixture mode, medians with p95 in brackets, microseconds.
`Session` e2e sends `user.final` and takes the `tool.call` returned by
`Session::handle`; the model engine factory is called 0 times over 1,400
instant requests.

| Request | `instant::match_request` (µs) | `user.final` → first `tool.call` (µs) | `user.final` → done (µs) |
|---|---|---|---|
| `open Notes` | 0.36 [0.87] | 0.83 [0.88] | 1.21 [1.29] |
| `scroll down` | 0.21 [0.23] | 0.75 [0.79] | 1.04 [1.08] |
| `bigger` | 0.31 [0.32] | 0.88 [0.96] | 1.21 [1.33] |
| `make it red` | 0.40 [0.40] | 0.92 [1.00] | 1.25 [1.38] |
| `move that left` | 0.40 [0.40] | 0.96 [1.00] | 1.25 [1.33] |
| `pin that` | 0.31 [0.31] | 0.83 [0.88] | 1.12 [1.21] |
| `close that` | 0.24 [0.24] | 0.71 [0.75] | 1.04 [1.12] |

- `session.start` → first `tool.call` for `open Notes` on a fresh session:
  0.92 µs median, 1.00 µs p95, 1.8 µs max (50 runs).
- Safety gate `gate::check_with` on a fixture `ui.click #2` with a readable
  screen, 50,000 calls per batch × 9: median **4,556 ns**, p95 5,175 ns
  (verdict Allow).

### Speed-rule audit

Checked against [brains › Speed](brains.md#speed) with the fixture probes
above and the recorded first request bodies. Follow-ups were opened for gaps;
no rule was edited or relaxed.

| Rule | Result | Measured evidence |
|---|---|---|
| 1. Skip the model when possible | met | 7 instant phrases mapped to a `tool.call` with 0 engine builds; 0.71–0.96 µs `user.final` → first `tool.call`, 1.00–1.25 µs to done |
| 2. Start before the user finishes | met | on 6/6 text routes a warm request was sent after `user.partial` and before `user.final`; 0 speculative `tool.call` events leaked before the final words; warmed `user.final` → first `tool.call` 0.046–0.061 ms vs 0.133–0.269 ms cold |
| 3. Act on each tool call when complete | met | on 6/6 text routes the first `tool.call` arrived while the rest of the response body was still held; first bytes → first `tool.call` 0.020–0.040 ms |
| 4. Keep everything warm | **gap** | 300 ms after `session.start` a configured text route had sent 0 provider requests (engine/worker created at first `user.partial`/`user.final`); live routes connected at `session.start` and Codex started at `config`, but no idle next-turn preparation exists. Follow-up #72 |
| 5. Small, cacheable prompts | met | in 6/6 text routes' recorded first requests the fixed prefix ("You are Flash") comes first, the user words follow and the tool catalog is present in `tools`; the core prompt tests pin the changing screen and recent steps last |
| 6. Text before pixels | met | with a readable `screen.read` result, 6/6 text routes made 0 `screen.shot` calls and exactly 2 provider requests (tool stream + follow-up) |
| 7. Short replies | **gap** | streaming text and tool calls work, but a reasoning/thinking/effort tuning field appears in 0/6 text routes' recorded first request bodies and Codex sends no effort parameter. Follow-up #73 |
| 8. Safety in microseconds | met (gate) | pure `gate::check_with` median 4.6 µs; app-side cursor flight during the gate check is not measured here |

Not measured by this harness: app-side speech playback start (first sentence
spoken), cursor flight, cue animation and anything in the Mac app; those need
the app checks and the live run in [tests/e2e](../tests/e2e/README.md).

### Local loopback check of the live command

The live command's real-socket path was run once against a localhost mock
OpenAI-compatible server (two recorded SSE replies, no key, no provider). This
is a local measurement, not a live-provider row.

| Date | Commit | Mac model | macOS | Route | Model | Key-up → first action (ms) | First action → done (ms) | Key-up → done (ms) | Method |
|---|---|---|---|---|---|---|---|---|---|
| 2026-12-26 | `51a09fe` | Mac14,2 | 27.2.1 | `openai-compatible` | `local-test` | 3.9 | 0.5 | 4.4 | localhost mock server, live mode (`scripts/speed live openai-compatible`), typed turn, 1 run |

### P2.7 live-provider run

**Not measured yet.** P2.7's Done when asks for key-up → first action → done
on every route; the fixture numbers above do not include provider or network
time, and no live-provider call was made (no keys, signed-in Codex not used).
**P2.7 stays unchecked** in [phases](phases.md); the owner step is tracked in
[#86](https://github.com/aaravbangsmetal/flash/issues/86).

The owner fills this table by running the command once per route with their
own environment (keys are read from the environment, never printed; model ids
are always given by the environment). The command prints one row per run in
exactly this shape.

```sh
scripts/speed live openai-compatible    # OpenAI API; or any OpenAI-compatible provider with OPENAI_BASE_URL
scripts/speed live anthropic
scripts/speed live gemini
scripts/speed live vertex
scripts/speed live azure-openai
scripts/speed live bedrock
scripts/speed live openai-realtime
scripts/speed live gemini-live
scripts/speed live codex                # the installed, signed-in codex CLI
scripts/speed routes                    # prints the environment each route reads
```

| Date | Commit | Mac model | macOS | Route | Model | Key-up → first action (ms) | First action → done (ms) | Key-up → done (ms) | Method |
|---|---|---|---|---|---|---|---|---|---|
| | | | | OpenAI API (`openai-compatible`, `OPENAI_API_KEY`) | | | | | live provider, `scripts/speed live openai-compatible` |
| | | | | OpenAI-compatible provider (`OPENAI_BASE_URL`: OpenRouter, Groq, Cerebras, DeepSeek, Together, Fireworks, …) | | | | | live provider, `scripts/speed live openai-compatible` |
| | | | | Local server (`OPENAI_BASE_URL` on localhost: Ollama, LM Studio, MLX) | | | | | local server, `scripts/speed live openai-compatible` |
| | | | | Anthropic API (`anthropic`) | | | | | live provider, `scripts/speed live anthropic` |
| | | | | Gemini API (`gemini`) | | | | | live provider, `scripts/speed live gemini` |
| | | | | Vertex AI (`vertex`) | | | | | live provider, `scripts/speed live vertex` |
| | | | | Azure OpenAI (`azure-openai`) | | | | | live provider, `scripts/speed live azure-openai` |
| | | | | Bedrock (`bedrock`) | | | | | live provider, `scripts/speed live bedrock` |
| | | | | OpenAI Realtime (`openai-realtime`) | | | | | live provider, `scripts/speed live openai-realtime`, typed `user.final` turn over the live socket |
| | | | | Gemini Live (`gemini-live`) | | | | | live provider, `scripts/speed live gemini-live`, typed `user.final` turn over the live socket |
| | | | | Codex (`codex`, signed-in CLI) | | | | | live process, `scripts/speed live codex` |

**Live numbers still missing for every route:** OpenAI API and other
OpenAI-compatible providers (OpenRouter, Groq, Cerebras, DeepSeek, Together,
Fireworks, …), local servers (Ollama, LM Studio, MLX), Anthropic API, Gemini
API, Vertex AI, Azure OpenAI, Bedrock, OpenAI Realtime, Gemini Live and Codex.
The live engines' microphone-audio path (rather than the typed turn the live
command sends) and barge-in additionally need a live session and are recorded
as not run in the P1.7 runbook.
