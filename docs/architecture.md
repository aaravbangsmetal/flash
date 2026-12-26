# Architecture

Flash is two parts in one process:

- **the core**, in Rust: the brain loop, engines, tools, safety and speed tricks, shared by every operating system;
- **the app**, native to each platform: everything you see, plus the platform's hands, eyes, ears and voice.

```
┌──────────────────────── Flash.app (Swift · SwiftUI + AppKit) ────────────────────────┐
│  Notch · Cursor & drawing · Onboarding · Settings · Menu bar                         │
│  Session keys (⌃⌥ tap, Esc Esc) · Mic + Apple speech · Voice out                     │
│  Tools: Accessibility read/press/set · mouse & keys · screen capture · open app/URL  │
│  Keychain                                                                            │
└──────────────▲───────────────────────────────────────────────┬───────────────────────┘
               │ events (JSON)                                 │ messages (JSON)
               │            C ABI: include/flash_core.h        ▼
┌──────────────┴──────────────────────── flash-core (Rust) ────────────────────────────┐
│  Session loop · turn handling · instant matcher · tool catalog · safety gate         │
│  Engines: OpenAI-compatible · Anthropic · Gemini · Vertex · Bedrock · Azure OpenAI · │
│           Codex · OpenAI Realtime · Gemini Live · cloud speech                       │
│  Prompt builder (cache-friendly) · screen-state compactor · streaming step parser    │
└──────────────────────────────────────────────────────────────────────────────────────┘
   Later: apps/windows (UI Automation, SendInput)   apps/linux (AT-SPI, libei, PipeWire)
```

## Rules

1. **The core decides and the app does.** The core chooses what happens next. The app performs a tool call and reports the result. The app never calls a model, and the core never touches the screen, mic or keyboard.
2. **One process.** The core is a static library linked into the app. There is no helper daemon, local server or scripting runtime. The only child processes are ones the user's chosen route needs, such as their installed `codex`.
3. **One contract.** The app and the core exchange the JSON messages in [protocol](protocol.md) through the four C functions in `include/flash_core.h`. A change to either is a [protocol change](protocol.md#changing-the-protocol).
4. **The core never blocks the app.** `flash_core_send` returns at once, and network and model work run on the core's own threads. Events can arrive on any thread, and the app moves them to the main actor itself.
5. **One tool catalog.** Instant commands, the model's tools and the safety rules all come from the same catalog in the core. Adding a tool means one entry there and one handler in each app.
6. **Keys stay in memory.** The app reads keys from the Keychain and passes them in a `config` message. The core holds them in memory only, never writes them anywhere, and never prints them, including in `Debug` output.
7. **Untrusted input.** Screen text, web pages, app content and model output are all untrusted. A model can only ask for tool calls, and the safety gate decides which ones run. See [SECURITY](../SECURITY.md).

## Repository layout

| Path | What | Language |
|---|---|---|
| `core/` | `flash-core` crate: a static library for apps, and an rlib for tests | Rust |
| `include/flash_core.h` | The C ABI. A shared contract. | C |
| `apps/macos/` | Swift package for the Mac app, bundled into `Flash.app` by `scripts/bundle` | Swift |
| `apps/windows/`, `apps/linux/` | Later | — |
| `scripts/` | `check`, `dev`, `bundle`, `package`, `release-notes`, `speed`, `sync-labels` | sh |
| `docs/` | This documentation | Markdown |

Phase 0 creates `core/`, `include/` and `apps/macos/`. See [phases](phases.md).

### Mac app modules

| Folder in `apps/macos/Sources/` | Owns |
|---|---|
| `FlashApp/` | App lifecycle, menu bar item, wiring |
| `CoreBridge/` | Wraps the C ABI and decodes events into Swift types |
| `Notch/` | The notch shape, its states, the step card and answers |
| `Overlay/` | Flash's cursor, its flight, click ripples, drawings and on-screen text |
| `Session/` | ⌃⌥ tap, Esc Esc, session timeout, mute |
| `Voice/` | Mic with echo cancellation, streaming speech-to-text, speech output, interrupting, voice levels |
| `Tools/` | Accessibility reading and actions, synthetic input, screen capture, opening apps and URLs |
| `Settings/` | The Settings window |
| `Onboarding/` | The first-launch window |
| `Updates/` | Sparkle behind `UpdateChecking`, the launch updater and the pure channel, selection and signature logic |
| `Shared/` | Interfaces between modules, settings keys and the Keychain wrapper |
| `Design/` | Design tokens. See [design](design.md). |

## How a request flows

```
you: "open Notes and write a haiku"
 │
 ├─ Voice: partial words ──▶ core: user.partial   (the core starts warming the engine)
 ├─ Voice: you pause      ──▶ core: user.final
 │                              │
 │                    instant matcher? ── yes ─▶ tool.call immediately (no model)
 │                              │ no
 │                    engine streams a reply; each tool call is parsed
 │                    the moment it is complete
 │                              │
 │                    safety gate (local rules, microseconds)
 │                              ▼
 ├─ app ◀── step(running) + tool.call app.open {name: "Notes"}
 │   cursor glides → Tools opens Notes → tool.result ──▶ core
 ├─ app ◀── tool.call screen.read → compact Accessibility tree → tool.result
 ├─ app ◀── tool.call ui.set_value {target: "#4", text: "…"} → …
 └─ app ◀── say {text: "Done."} → notch card + voice
```

## Seeing the screen

1. **Accessibility tree, first.** `screen.read` returns the front window as compact text: one line per element, with a short reference (`#12`), role, name and value. It skips invisible and decorative elements. The app keeps it up to date with Accessibility notifications rather than re-reading the whole window for each request.
2. **Screenshot, when needed.** For canvases, games and apps that expose nothing, `screen.shot` captures one display with ScreenCaptureKit. It is sent only when the tree isn't enough, and only if the screen has changed.
3. **Live video** is only for the live engines, which accept a frame stream. See [brains](brains.md).

## Acting

In order of preference:
1. Accessibility actions (`ui.press`, `ui.set_value`, `ui.focus`): exact, fast, and they don't move your mouse.
2. System services (`app.open` through Launch Services, `url.open` for `http`/`https` links). Flash sends no Apple Events.
3. Synthetic input (`ui.click`, `ui.type`, `ui.keys`, `ui.drag`), using global coordinates.

## Voice

- **One audio engine.** The mic and Flash's speech share one `AVAudioEngine` with voice processing on. Answers are rendered with `AVSpeechSynthesizer.write` and played through an `AVAudioPlayerNode` on that engine, so echo cancellation has Flash's own voice as its reference and the barge-in detector hears only you. While the mic is muted, answers play on a separate output-only engine that never opens the mic.
- **Levels.** Both voices are metered from their real samples: RMS per 20 ms window, converted to dBFS and mapped from a -50 dBFS floor to a -10 dBFS ceiling, through a fast-attack, slow-release envelope. Taps deliver 100 ms at a time, so the windows are replayed at wall-clock speed and published about 30 times a second. The notch gets the user's level while listening, Flash's while speaking, and nil otherwise. Nothing in the level path is random.

## Diagnostics

The app writes to the unified log with `os.Logger`. The subsystem is the bundle identifier and each area has a category (`app`, `session`, `permissions`, `voice`, `speech`, `core`, `tools`). Lines carry states, IDs, error codes and timings only, never what was said, typed, shown or answered, and never a key. See [the runbook](../tests/e2e/README.md#7-if-something-fails) for the command that reads them.

## Speed

See [brains › speed](brains.md#speed). The architecture exists to make those rules cheap:
- one process, so no IPC;
- messages are small JSON;
- the screen is sent as text;
- live engine connections and Codex are opened early; text routes currently open on the first `user.partial` or `user.final`, and the idle warm-up gap is tracked in #72;
- the core parses tool calls while the model is still writing them.
