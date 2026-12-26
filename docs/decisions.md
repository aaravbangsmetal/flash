# Decisions

Each entry records a choice that would be expensive to reverse. Add one before you change any of these:
- process model or the protocol;
- a dependency;
- a security or privacy boundary;
- a speed rule in [brains](brains.md#speed).

New entries go at the end, with the next number.

Format: **context**, **decision**, **consequences**.

## D1. Rust core, native apps

- **Context:** Flash ships on macOS first, then Windows and Linux. About 60% of the logic is the same on every platform: sessions, engines, streaming, tools and safety.
- **Decision:** The shared logic is a Rust crate, `flash-core`. Each platform gets a native app: Swift with SwiftUI and AppKit on the Mac.
- **Consequences:**
  - Rust's libraries cover the hard network work: streaming HTTP, WebSockets and TLS.
  - The core can be built and tested on any OS.
  - Each app is still written natively, so it feels at home.

## D2. One process, C ABI, JSON messages

- **Context:** Helper daemons and local servers add latency, startup cost and failure modes.
- **Decision:** The core is a static library inside the app. They talk through four C functions that pass JSON messages ([protocol](protocol.md)).
- **Consequences:**
  - Calls take microseconds.
  - The same contract works from Swift, C# or C on Windows and Linux.
  - JSON costs a little CPU, but it's easy to log, test and evolve, and the messages are small.

## D3. macOS 26 or later

- **Context:** macOS 26 brings `SpeechAnalyzer` (fast, streaming, on-device speech) and Liquid Glass.
- **Decision:** The minimum is macOS 26.
- **Consequences:** less fallback code, and the best speech and look. Older Macs aren't supported.

## D4. Accessibility before pixels

- **Context:** Screenshots and vision models are slow and approximate.
- **Decision:**
  - Flash reads apps through the Accessibility tree and acts on elements by reference.
  - Screenshots are a fallback.
  - Synthetic mouse and keyboard input are the last resort.
- **Consequences:**
  - It's fast and exact in native apps.
  - Canvas apps and games are slower and less precise.

## D5. Two engine kinds, one tool set

- **Context:** Only live models can act while you're still talking, but most users have text-model keys or subscriptions.
- **Decision:** Live engines and text engines (with Apple's speech-to-text and voices) share the same tools, safety gate, cursor and notch.
- **Consequences:** a new route is one adapter. The live feel needs a live-capable key.

## D6. The notch is home

- **Context:** Flash should feel built into the Mac.
- **Decision:**
  - Flash's surface grows out of the notch as a solid black shape that joins the hardware.
  - Without a notch, it's a glass pill at the top centre.
- **Consequences:** this is the one custom-drawn surface allowed by [design](design.md#rules). Its geometry is read from the screen.

## D7. Keys in the Keychain, memory only in the core

- **Decision:**
  - The app stores keys in the Keychain and passes them to the core in `config`.
  - The core never writes or logs them, and `Debug` output redacts them.
- **Consequences:** a key never appears on disk outside the Keychain.

## D8. Open contribution

- **Context:** Flash is open source and wants contributors.
- **Decision:**
  - Anyone can open issues and pull requests; there's no vouching step.
  - GitHub asks a maintainer to approve CI for a first-time contributor's pull request.
  - Maintainers review and merge.
- **Consequences:** low friction for newcomers, while maintainers still gate what runs in CI and what merges.

## D9. Direct download, not the Mac App Store

- **Context:** The App Store sandbox doesn't allow controlling other apps.
- **Decision:** Flash ships as a direct download from GitHub Releases, signed and notarised once signing is set up.
- **Consequences:**
  - No App Store distribution.
  - Updates come through GitHub Releases, plus auto-update later (P2.9).

## D10. Dependencies

- **Decision:**
  - Each dependency is justified here, in the same PR that adds it, together with its license.
  - The core starts with `serde` and `serde_json` (MIT/Apache-2.0).
  - Networking crates (`tokio`, `reqwest`, `tokio-tungstenite`) are added with P1.5 and get an entry then.
  - The Mac app uses only Apple frameworks unless an entry says otherwise.

## D11. No Claude subscription route

- **Context:** Anthropic's terms don't allow third-party apps to use claude.ai sign-in without approval.
- **Decision:** Anthropic models are supported through API keys only.
- **Consequences:** revisit this if Anthropic offers an approved way.

## D12. Codex route through the user's own install

- **Context:** ChatGPT-plan users want to use their plan.
- **Decision:** Flash runs the user's installed, signed-in `codex` CLI in the background. It never handles their ChatGPT credentials itself.
- **Consequences:**
  - It's slower than direct APIs because of Codex's own agent loop.
  - It depends on Codex's interface staying stable.

## D13. Streaming HTTP dependencies for the core

- **Context:** P1.5 adds the streaming `openai_compatible` and `anthropic` clients. They need an async runtime, TLS and a streaming HTTP body, while the core stays a single Rust library with no platform networking code.
- **Decision:** Add three crates to `flash-core`, with default features off:
  - `tokio` 1 (`rt`, `time`, `sync`, `macros`, `net`, `io-util`), MIT;
  - `reqwest` 0.13 (`rustls`, `json`, `stream`, `http2`), MIT OR Apache-2.0;
  - `futures-util` 0.3 (`std`), MIT OR Apache-2.0.
  `reqwest`'s `rustls` feature brings the rustls stack: `rustls` (Apache-2.0 OR ISC OR MIT), `aws-lc-rs` (ISC AND (Apache-2.0 OR ISC)), `aws-lc-sys` (ISC AND (Apache-2.0 OR ISC) AND Apache-2.0 AND MIT AND BSD-3-Clause AND (Apache-2.0 OR ISC OR MIT) AND (Apache-2.0 OR ISC OR MIT-0)), `rustls-webpki` (ISC), `rustls-platform-verifier` (MIT OR Apache-2.0), `webpki-root-certs` (CDLA-Permissive-2.0) and `ring` (Apache-2.0 AND ISC). The remaining transitive crates are permissively licensed (MIT, Apache-2.0, ISC, BSD-3-Clause, Zlib, Unicode-3.0, Unlicense, CC0-1.0/MIT-0; `r-efi` is MIT OR Apache-2.0 OR LGPL-2.1-or-later). No Swift package is added.
- **Consequences:**
  - The same core builds on macOS, Linux and Windows with rustls and no system TLS library.
  - The keys still live only in memory; requests carry them in headers and `Debug` redacts them.
  - Compile time and binary size grow with the TLS stack, and the Mac app links it through the static library.

## D14. Settings lists models directly from the provider (superseded by D19)

- **Context:** P1.6's Test connection needs the provider's model list. P1.5's core now has `engine::models` and provider clients, but the protocol, `include/flash_core.h` and the C ABI expose no model-list message, and protocol changes must land in a separate PR first (AGENTS.md rule 3).
- **Decision:** For now, Settings › Brains asks the selected provider's model endpoint directly with `URLSession` (OpenAI-compatible `/models`, Anthropic `/v1/models`, Gemini `/v1beta/models` with its key in `x-goog-api-key`). The key goes only to that provider, is never logged, and never appears in a URL; requests over plain HTTP are allowed only for localhost. The request builder and response parsers are pure and tested on recorded fixtures.
- **Consequences:**
  - Test connection works now, without changing the protocol or C ABI.
  - During a connection test the key passes through the app's Settings code instead of only the core. It is still stored only in the Keychain and never sent anywhere except that provider.
  - A follow-up protocol PR should expose the core's model list, after which the app-side probe and this decision can be deleted.

## D15. Provider-safe tool names on the wire

- **Context:** The tool catalog names tools with dots (`app.open`, `screen.read`). OpenAI-compatible and Anthropic tool names must match `^[a-zA-Z0-9_-]{1,64}$`, so every request that listed tools was rejected. Anthropic also rejects `oneOf`, `anyOf` and `allOf` at the top level of a tool's `input_schema`.
- **Decision:** The protocol and the app keep the dotted names. Only the engines translate: requests and history use the wire name (dots become underscores, `app_open`), and streamed tool calls are mapped back through the catalog before they reach the session, the gate or the app. `app.open`'s schema says "name or bundle_id" in its description instead of a top-level `oneOf`; the app's handler still rejects both or neither.
- **Consequences:**
  - The C ABI, `docs/protocol.md` and the app's tool registry are unchanged.
  - Catalog names must stay unique after the mapping; a catalog test checks every name fits the provider rule and maps back.
  - A model that answers with a dotted name is still accepted.

## D16. Turn limits and fallbacks in the session

- **Context:** The logic audit (#29) found turns that never ended or ended silently: a model that kept calling tools, an instant request whose tool failed ("start a timer" read as `app.open`), and interrupts that left a confirmation able to run later.
- **Decision:**
  - A turn may make at most 40 tool calls. Past that the session fails the turn like any other brain failure (`brain_failed`, one line said) and goes back to listening.
  - When an instant request's tool fails, and macOS or a permission didn't block it, the request goes to the model if a brain is set up. Without a brain, Flash says what it couldn't do.
  - `permission_missing` and `blocked_by_os` results are said once per turn and raised as `error` events, as [behaviour](behaviour.md#when-something-goes-wrong) asks.
  - An interrupt cancels the engine's turn but keeps its conversation. Confirmations and tool calls from a replaced turn are dropped; their late results are ignored without an error.
- **Consequences:**
  - The cap is a constant in the core, not a setting, so it can't be raised by a model or a style request.
  - A rare long task could hit 40 calls. The failed turn drops the engine, so the next request starts a fresh conversation.

## D17. Dev builds name their designated requirement

- **Context:** The owner's first live run showed the dev build losing its Accessibility grant after every rebuild (`tccd`: "Failed to match existing code requirement"), and the Microphone prompt refused outright because the hardened runtime had no `com.apple.security.device.audio-input` entitlement. There is no signing certificate on that Mac, and the project must not create one or touch a keychain.
- **Decision:**
  - Every build is signed with `apps/macos/Flash.entitlements`, which holds only `com.apple.security.device.audio-input`. Flash sends no Apple Events, so it has no Apple Events entitlement or usage string.
  - `scripts/dev` signs ad hoc with an explicit designated requirement, `identifier "io.github.aaravbangsmetal.flash.dev"`, through `FLASH_DEV_SIGNING=1`. Release builds keep the default requirement: Developer ID when the secrets are set, otherwise the ad hoc build's own cdhash.
- **Consequences:**
  - Grants made to a dev build survive rebuilds. The first build with the new requirement still needs one fresh grant, because the old grant was stored against an old cdhash ([runbook](../tests/e2e/README.md#2-grant-the-permissions)).
  - Any ad hoc build that claims the dev identifier satisfies the dev requirement. That's acceptable only because it's the developer's own dev bundle, which is why release builds never use it. See [release › designated requirements](release.md#designated-requirements).

## D18. Flash's voice plays through the mic's engine

- **Context:** Answers were spoken with `AVSpeechSynthesizer` straight to the output device. Voice processing on the mic's engine can only cancel audio that engine plays, so on speakers Flash could hear itself and interrupt its own answer (#32). The notch's level also had no measurement of Flash's own speech.
- **Decision:** Answers are rendered sentence by sentence with `AVSpeechSynthesizer.write`, converted to one 48 kHz mono format, and scheduled on an `AVAudioPlayerNode` attached to the voice-processing `AVAudioEngine` that owns the mic tap. A tap on that player measures Flash's level from the samples actually played. An answer stays on the engine it started on; while the mic is off it uses an output-only engine instead.
- **Consequences:**
  - Echo cancellation has Flash's voice as its reference. An interrupt stops the player and drops every scheduled buffer at once.
  - Muting in the middle of an answer cuts the rest of the sentence that was playing on the mic's engine; the next sentence plays on the output-only engine.
  - The barge-in threshold still needs measuring live on speakers and headphones (#32).

## D19. Model lists and connection tests go through the core

- **Context:** D14 sent Test connection's model-list request from the app with `URLSession`, so the key passed through Settings memory for that request and the app carried provider HTTP code. The protocol now has a request/response pair, and the core already has the provider clients and pagination.
- **Decision:** `brain.models` asks the core for a provider's models and `brain.models.result` returns sorted, unique ids or a safe provider error. `openai_compatible`, `openai_realtime` (OpenAI's own list) and `anthropic` use the existing clients and pagination; other routes answer `unsupported` until their adapters land. The core runs the blocking request on a worker thread and wakes the core thread with the result, so `flash_core_send` and sessions never wait on the network. Settings › Brains uses a core-backed probe; the app has no provider HTTP code and D14 is gone.
- **Consequences:**
  - The key goes only from the Keychain to the core to the provider, and errors carry a safe code and HTTP status only.
  - `brain.models` works outside a session, so Settings and onboarding can test a connection at any time.
  - Model lists for Gemini, Bedrock, Vertex and Azure OpenAI appear when their engines do (P2.4).

## D20. The safety gate trusts the screen header and element frames

- **Context:** The gate judged steps from screen text alone, so a point click could miss a Send button's rule and a step inside a blocked app was not refused. `screen.read` now starts with `app "<name>" <bundle id>` and gives each element its `@x,y,w,h` frame.
- **Decision:**
  - The gate denies `ui.*`, `cursor.*` and `draw.*` while the latest read's app matches Settings › Control's blocked list by name or bundle id.
  - A read without a usable header means the app is unknown, so those tools ask unless an asking-first category already asks.
  - A `{x, y}` target maps to the smallest element whose frame contains it and then follows the same category rules as its `#N` reference.
  - With no read since the session started, the old rules apply: targets by reference are checked when a read exists, and blind calls stay allowed.
- **Consequences:**
  - A click by point and the same click by reference get the same verdict, and no step runs inside a blocked app.
  - Until every shell emits the header, acting steps after `screen.read` ask first. That is the safe default.

## D21. Cloud speech goes through the core with bounded audio

- **Context:** P2.8 adds cloud speech-to-text and provider voices. Keys must stay in core memory and never pass through app HTTP code or logs.
- **Decision:**
  - `config.speech` carries the optional transcribe and synthesize providers (kind, base URL, model, voice, key); `Debug` redacts the key.
  - `speech.transcribe`/`speech.transcript` and `speech.synthesize`/`speech.audio` are one-request, one-result pairs with safe provider error codes.
  - Audio limits are part of the contract: mono 16-bit PCM at 8–48 kHz, at most 60 seconds and 8 MiB decoded in; synthesis text at most 4,096 characters and at most 8 MiB decoded out.
  - Apple's on-device speech and system voices stay in the app and never use these messages.
- **Consequences:**
  - Cloud speech and voice keys never leave the core.
  - Oversized requests fail fast with `too_large`; no audio, text or key is logged.
  - The app half (P2.8) and the core provider handlers build on these messages; until the handlers land a configured provider answers `unsupported`.

## D22. Cloud route fields and live frames stay small and in memory

- **Context:** The phase 2 routes need region, project, endpoint and credential fields on the brain config, and Gemini Live can take a low-rate screen feed. Both touch secrets and screen content.
- **Decision:**
  - `BrainConfig` gains a boxed `CloudConfig` with `region`, `project`, `endpoint`, `api_version`, `access_key_id`, `secret_access_key`, `session_token` and `access_token`, serialized flat inside `brain`. Every secret is redacted in `Debug`; the box keeps the common config small on the core channel.
  - `user.frame` is at most one frame a second, 1,024 pixels on its longest side and 512 KiB of JPEG. The core rejects frames outside the limits with `bad_message` and drops faster ones.
  - Frames are only for live engines that take video; other engines ignore them.
- **Consequences:**
  - Cloud credentials follow the same Keychain → core-memory rule as API keys.
  - A runaway frame feed can't grow memory or spend a live session's bandwidth.
  - The app side of the frame feed (P2.2) captures and sends within these limits.

## D23. Voice owns cloud speech routing and the live media bridge

- **Context:** P2.8's app half adds cloud speech-to-text and provider voices on top of the speech messages, and the live engines exchange `user.audio`, `audio` and optional `user.frame`. The Settings module can't import CoreBridge or Voice (`Package.swift` isn't its to change), and Voice must not call models or provider HTTP.
- **Decision:**
  - Settings › Voice owns the cloud fields and the Keychain keys under fixed accounts (`speech.transcribe`, `speech.synthesize`). `SpeechSelection` is a pure function from those settings and keys to the providers sent in `config.speech`; on-device Apple speech and system voices send neither. Model and voice ids are typed by the user, never a built-in list.
  - `CoreSpeechRouter` in Voice matches one reply per request ID, drops late or unknown replies, and answers `unavailable` or `timedOut` safely. The coordinator builds it over `CoreClient` and routes `speech.transcript`/`speech.audio` back to it.
  - Cloud speech-to-text records 16 kHz mono PCM16 per turn and sends one `speech.transcribe` when the pause detector ends the turn or at the protocol's 60-second limit. Provider voices split `say` into sentences and play `speech.audio` through the same `AVAudioPlayerNode` as system speech, so echo cancellation and the level tap cover them.
  - Live engines (`openai_realtime`, `gemini_live`) stream microphone PCM16 at 24 kHz and 16 kHz as `user.audio` and turn local speech recognition off. `audio` events play through the same voice engine, `say` captions are not read twice, and returning to listening stops queued audio at once. Gemini Live's optional screen feed (off by default in Settings › Voice) captures the main display through ScreenCaptureKit at most once a second within the protocol's 1,024 px and 512 KiB limits.
- **Consequences:**
  - Keys travel only from the Keychain to the core in `config`; no provider HTTP code enters the app.
  - Live-engine and provider-voice audio share Flash's echo-cancelled path and level bar (#32, #21).
  - Live barge-in tuning, live engine audio quality and provider voice behaviour need a live session and are recorded as not run.
  - No new dependencies.

## D24. Takeover stops only on real user input

- **Context:** P2.5 lets `ui.drag` move the real pointer. Moving the mouse or pressing a key during a takeover run must stop it with `session.stop` reason `user`, but Flash's own synthetic events look like input to a monitor, and an event tap could swallow the user's click or key.
- **Decision:**
  - Every synthetic `CGEvent` Flash builds carries `InputEventFactory.syntheticMarker` in `eventSourceUserData`; `UserActivityMonitor` ignores events with that marker.
  - The monitor installs ordinary `NSEvent` global and local monitors (never an event tap) only while a session is acting in Takeover settings mode or after a takeover-only tool (`ui.drag`) was allowed for this run. Background mode never starts it.
  - Real pointer movement, a mouse button down or a key down marks the pure `UserActivityState` stopped once and asks `AppCoordinator` to stop the session with reason `user`. Leaving acting or stopping the session removes the monitors.
- **Consequences:**
  - Background mode leaves the pointer and input alone, and takeover never swallows an event.
  - Stamps are not a security boundary: another process could forge the marker, so it only filters Flash's own events.
  - The pure filter, state machine and policy are tested; live event-monitor delivery needs a real session and is recorded as not run.

## D25. Screenshots exclude Flash and follow the display mode

- **Context:** #35 found `screen.shot` included Flash's own notch, cursor and drawings, and sized the image from `CGDisplayPixelsWide`, which differs from the display mode's backing pixel size on scaled modes.
- **Decision:**
  - The ScreenCaptureKit filter excludes every running application whose bundle id matches Flash's own (or whose process is this process), so Flash's windows never appear.
  - `ScreenCapturePlanner` clips a region to the chosen display, converts it to display-local points, and computes the image pixels from `SCDisplay` points times the current `CGDisplayMode`'s `pixelWidth / width`. The live capture uses that plan and reports `scale` from the returned image width over the point width.
  - The planner and application matching are pure and tested; the live capture takes one screenshot with the planned filter and configuration.
- **Consequences:**
  - Screenshots show only the user's apps at the mode's real pixel size.
  - Live verification on a scaled display mode with the notch card open needs a real session and is recorded as not run.
  - No new dependencies.

## D26. WebSocket dependencies for the live engines

- **Context:** P2.1 and P2.2 add OpenAI Realtime and Gemini Live. Both providers stream JSON over a WebSocket, and the core must stay one Rust library with its own TLS stack (D2, D13).
- **Decision:** Add to `flash-core`:
  - `tokio-tungstenite` 0.30 (`connect`, `rustls-tls-native-roots`), MIT;
  - `base64` 0.23, MIT OR Apache-2.0 (already in the lock through `reqwest`; now a direct dependency for PCM chunks).
  The new transitive crates are `tungstenite` 0.30 (MIT OR Apache-2.0), `sha1` 0.11 and `digest` 0.11 (MIT OR Apache-2.0), `block-buffer` 0.12, `crypto-common` 0.2, `hybrid-array` 0.4 and `typenum` 1.20 (MIT OR Apache-2.0), `const-oid` 0.10 (Apache-2.0 OR MIT) and `data-encoding` 2.11 (MIT). `tokio-rustls` 0.26 (MIT OR Apache-2.0), `rustls` 0.23 (Apache-2.0 OR ISC OR MIT) and `rustls-native-certs` 0.8 (Apache-2.0 OR ISC OR MIT) were already in the lock through `reqwest`. No Swift package is added.
- **Consequences:**
  - The live engines use the same rustls stack and system roots as the text engines, with no system TLS library.
  - Binary size and compile time grow slightly with `sha1` and `tungstenite`; `Debug` for WebSocket requests redacts header keys.

## D27. Live engines share one worker, one catalog and one gate

- **Context:** P2.1 and P2.2 add two live routes over the protocol's `user.audio`, `user.frame` and `audio` messages. Both must act mid-speech through the same tools, safety gate, cursor and steps, keep keys out of URLs and logs, and never block `flash_core_send`.
- **Decision:**
  - Both live engines share `engine::live::LiveWorker`; provider wire shapes sit behind a `LiveProtocol` trait. `EngineEvent` gains `Audio { pcm16, rate }`, and `Engine` gains default `audio`, `frame`, `takes_audio` and `takes_video` methods so text engines ignore live input. Text routes keep `takes_audio() == false` and `takes_video() == false`.
  - A live connection opens at `session.start` (or when a live brain is configured during a session), not on the first turn. Input waits until the provider acknowledges setup (`session.created` for OpenAI Realtime, `setupComplete` for Gemini Live).
  - Keys travel only in handshake headers: `Authorization: Bearer` for `wss://api.openai.com/v1/realtime?model=…`, and `x-goog-api-key` for Gemini Live. No key appears in a URL, an error or a log.
  - `user.audio` is validated in the session (base64, whole 16-bit samples, 8–48 kHz). The worker resamples mono PCM16 linearly to the provider's documented input rate (24 kHz OpenAI Realtime, 16 kHz Gemini Live); same-rate chunks pass through byte-for-byte. Output audio is streamed as provider base64 PCM16 at 24 kHz.
  - Accepted `user.frame` JPEGs (D22 limits and rate) are forwarded to Gemini Live as `realtimeInput.video`; OpenAI Realtime ignores frames. Gemini function schemas are normalized to its OpenAPI subset (`oneOf` → `anyOf`, unsupported keywords dropped).
  - Tool calls use the catalog's wire names and are emitted as soon as their arguments complete. The worker holds the turn's `Finished` until every tool result has been returned and the follow-up response ends, so the session's gate, cursor and step code is unchanged.
  - `user.interrupt` cancels the response in progress and drops pending calls and audio: OpenAI Realtime sends `response.cancel`; Gemini Live has no client cancel, so the core discards the turn until its boundary. `session.stop` sends a WebSocket close frame and joins the worker; writes are bounded by a send timeout.
- **Consequences:**
  - A live route behaves like a text route after the first `ToolCall`; no second tool or safety path exists.
  - Gemini Live's model list still depends on P2.4's Gemini adapter; the live engine never hardcodes a model or voice.
  - Live network runs need real keys; tests use recorded fixture streams over a fake socket. Linear resampling is adequate for speech and avoids an audio codec dependency.

## D28. Signing crates for Bedrock

- **Context:** Bedrock's Converse stream is signed with AWS Signature Version 4, which needs SHA-256 and HMAC-SHA256. The core already has TLS through rustls (D13, D26) and had no general-purpose hashing crate as a direct dependency.
- **Decision:** Add `sha2` 0.10 (MIT OR Apache-2.0) and `hmac` 0.12 (MIT OR Apache-2.0) to `flash-core`. They bring `digest` 0.10, `block-buffer` 0.10 and `crypto-common` 0.1, which the lock already holds through rustls and tungstenite. No Swift package is added.
- **Consequences:**
  - Bedrock requests are signed in `engine::cloud` with a fixed clock seam for tests; a reference signature from an independent implementation pins the canonical request.
  - The secret access key and session token stay in memory, sign the request, and never enter a URL, an error, a log or `Debug` output.
  - Compile time grows slightly; the hashing crates are small compared with rustls.

## D29. Codex runs as one warm `codex app-server` child

- **Context:** P2.3 needs the user's installed `codex` CLI, warm before the first turn, with its streaming output mapped to steps and tool calls and its errors mapped to safe protocol codes.
- **Decision:**
  - The core starts `codex app-server` (the CLI's JSON-RPC server over stdio) when the `codex` brain config arrives, keeps the child and thread warm between turns and sessions, and shuts it down when the route changes or the core drops.
  - The thread carries the fixed prompt prefix and exposes Flash's catalog as dynamic tools (`thread/start` with `approvalPolicy: never` and `sandbox: read-only`). Codex asks for a tool with `item/tool/call`; the engine emits an ordinary `EngineEvent::ToolCall` through the same catalog, gate, steps and cursor as every other route, and returns the shell's result as the dynamic tool response.
  - Agent message deltas stream as `say`; Codex's own command, file, search and MCP items become `EngineEvent::Step` lines in the notch, never shell tool calls. `turn/interrupt` cancels a turn without dropping the process.
  - The child is behind `CodexProcess` and `CodexLauncher`; tests script a fake child and never launch a real `codex` or touch the network. Missing binary, signed-out and rejected-request failures are safe `brain_failed` messages ("codex is not installed", "codex is not signed in", …) that never echo Codex's text.
  - `EngineEvent` gains `Step { id, label, status }` so engines can report steps they ran themselves without the shell dispatching a tool.
- **Consequences:**
  - The first turn pays no process-start or handshake cost, and the conversation thread survives across turns.
  - Codex and its dynamic-tool protocol are experimental; if the CLI changes, only `engine::codex` changes. The adapter is pinned by the schema generated from the installed CLI (`codex app-server generate-json-schema`) and by fixtures, not by a live run.
  - A live Codex run still needs a signed-in CLI and is recorded as not run.

## D30. Gemini API, Vertex, Bedrock and Azure OpenAI adapters

- **Context:** P2.4 completes the remaining text routes on `BrainConfig`'s cloud fields (D22). Each provider has a different endpoint, credential scheme and stream framing, while history, prompt and tool semantics stay the same.
- **Decision:**
  - `engine::gemini` implements Gemini API `streamGenerateContent` with the key in `x-goog-api-key`, `systemInstruction` for the fixed prefix and `functionDeclarations` in Gemini's schema subset (shared with Gemini Live). Its request body and SSE parser are reused by the Vertex adapter, which sends the OAuth token as `Authorization: Bearer`.
  - `engine::cloud` adds Vertex (`projects/{project}/locations/{region}/publishers/google/models/{model}:streamGenerateContent`), Azure OpenAI (`/openai/deployments/{deployment}/chat/completions?api-version=…` with `api-key`, reusing the OpenAI SSE parser) and Bedrock (`converse-stream`, SigV4 signed, AWS event-stream framed). `StreamParser` gains a raw-bytes path and `Provider` a `StreamFraming` for Bedrock's binary framing; the shared worker is otherwise unchanged.
  - Regions, projects, endpoints and versions are validated; endpoints are https or plain http only to localhost. Credentials travel only in headers and `Debug` for `HttpRequest` redacts `api-key`, `x-goog-api-key` and `x-amz-security-token` too.
  - Each adapter has recorded fixtures; no live provider call runs in tests. Model lists for these routes remain #59.
- **Consequences:**
  - All nine `brain.kind` values build an engine; cloud routes report missing fields, bad URLs and provider statuses as safe `brain_failed` messages.
  - Bedrock's event-stream decoder skips CRC validation and accepts messages split at any byte boundary; tool inputs stream as partial JSON and are emitted as soon as they parse.
  - Live calls still need real credentials and are recorded as not run.

## D31. Core cloud speech providers

- **Context:** P2.8's protocol pairs `speech.transcribe`/`speech.transcript` and `speech.synthesize`/`speech.audio` are in place (D21) and the app half (D23) sends 16 kHz PCM16 and plays 24 kHz PCM16. The core handlers were still answering `unsupported`.
- **Decision:**
  - `engine::speech` implements `openai_compatible` providers: transcription is a multipart request with a WAV-wrapped PCM16 file to `/audio/transcriptions` (`model`, optional `language`, `response_format=json`), and synthesis is JSON to `/audio/speech` (`model`, `input`, effective `voice`, `response_format=pcm`) returning raw PCM16 at the documented 24 kHz.
  - Validation stays on the core thread (`no_provider`, `bad_request`, `too_large`); the provider call runs on the session's existing worker thread and wakes the core with one reply. Keys are required except on a local server and travel only in `Authorization`.
  - Failures use the protocol's safe `ProviderError` codes with the HTTP status when there was one; audio, text and keys are never logged or echoed. Output larger than 8 MiB is `too_large`; malformed or empty provider bodies are `bad_response`.
  - `Session::set_speech_runner` is the test seam; fixtures cover the multipart request, WAV header, synthesis body, response parsing and safe error codes.
- **Consequences:**
  - Cloud speech-to-text and provider voices work end to end in the core; the app half (G3) and P2.8's audit remain.
  - Only OpenAI-compatible audio endpoints are supported for now; other provider kinds answer `unsupported`/`bad_request` through validation.
  - Live provider calls need keys and are recorded as not run.

## D32. Restyle by voice resolves "that" in the app

- **Context:** P2.6 requires spoken restyling of marks and on-screen cards to run from the catalog without a model, for both `draw.edit` and `draw.erase`, while the safety gate stays in charge. The core cannot see the pointer or the overlay items.
- **Decision:**
  - `InstantRule` gains `Choice` so phrases such as `make it <system colour>` match from the catalog's colour list, and `draw.edit` / `draw.erase` carry the restyle phrasings (`bigger`, `make it red`, `move that`, `move that left`, `close that`, `pin that`, and their `it`/`that` forms).
  - Those rules emit the existing tools with `id: "that"` and optional `draw.edit` fields: `color`, `sizeStep` (±1), `move` (`left`/`right`/`up`/`down`/`pointer`) and `pinned`. `OverlayEdit` in the shared interfaces carries the same fields; `OverlayPresenting` gains `edit(_:)` with a default that forwards plain style edits.
  - The app resolves `"that"` to the mark or card whose hit bounds contain the user's pointer, else the newest active item, using pure `OverlayContents.targetID` / `edit` / `eraseTarget` logic that tests drive directly. Relative moves use the new `marks.moveStep` token (48 pt); size steps follow `TextSize.allCases`.
  - The instant calls still go through `Session::dispatch_next` and `gate::check_with`, so a blocked app denies them like any other `draw.*` step.
- **Consequences:**
  - "bigger", "make it red", "move that left", "close that" and "pin that" run in microseconds with no model build, for marks and on-screen cards.
  - The pointer hit test for text uses the token-based card box and mark geometry, not a separate measured layer; a live pointer check is part of the P1.7 runbook.
  - `docs/protocol.md` documents the optional `draw.edit` fields; the C ABI and message types are unchanged.

## D33. Vision fallback sends one screenshot through the gate

- **Context:** P2.5's core half: when `screen.read` returns no elements or only a window, or the app exposes nothing (canvases), the model needs pixels; the core cannot see the screen, and screenshots must remain untrusted and gated.
- **Decision:**
  - After a `screen.read` result that is insufficient (`ok` with no non-window element lines, or `bad_message` for no window), and only on routes whose text engine can carry an image (`OpenAI-compatible`, `Anthropic`, `Gemini`, `Bedrock`, `Vertex`, `Azure OpenAI`; not Codex or live engines), the session queues one `screen.shot` call with `{}` through the normal queue, step card and safety gate. The model's `screen.read` result is held while the shot runs.
  - The automatic shot runs at most once per turn and only when the screen changed since the last shot (any non-read tool call dirties it). The `screen.shot` result's temp file is read through an injectable loader capped at 5 MiB; its base64 is attached under the tool result output's `screenshot` key (`media_type`, `data`) and stripped from the text the model reads. Providers render it natively: OpenAI-compatible and Azure as an `image_url` user message, Anthropic as an `image` block, Gemini and Vertex as `inlineData`, Bedrock inside the `toolResult` content.
  - A model-requested `screen.shot` keeps its `display`/`region` args, gets the same image attachment on vision routes, and never logs the image. `prompt::tool_image` / `without_screenshot` keep base64 out of text and `Debug`.
- **Consequences:**
  - Recorded-fixture tests cover empty vs readable screens, non-vision routes, targeted shots, a failed file read, and each provider's request body with fake image bytes; no network or display is touched.
  - Screenshotting is skipped when the shell doesn't implement `screen.shot`, when the route can't carry images, and on unchanged screens after one shot in a session.
  - Screenshots still need the app's Screen Recording permission; a missing permission surfaces through the existing `permission_missing` explanation.

## D19. Sparkle for auto-update

- **Context:** P2.9 needs Flash to check for, verify and install new releases without a manual download. Updates can run executable code, so the feed and each archive must be authenticated, and the app must stay native. Nothing else in the app needs a third-party Swift package.
- **Decision:** Add [Sparkle](https://sparkle-project.org) 2.11.1 as a Swift package (`apps/macos/Package.resolved` pins the revision) and wrap it in a new `Updates` target. Sparkle is MIT licensed; its bundle also carries permissive third-party notices (bsdiff/bspatch BSD-2-Clause, sais-lite MIT, portable Ed25519 zlib, SUSignatureVerifier BSD-3-Clause). Only `Updates` imports it; `Settings` and `FlashApp` see the small `UpdateChecking` protocol and `Updater`.
  - A release app is built with `SUFeedURL` (an HTTPS appcast on the repository's `appcast` branch) and `SUPublicEDKey`, and signs each appcast enclosure with an EdDSA key that exists only as a repository secret and in the release runner.
  - The updater starts at launch only when both keys are present. Local dev builds and ad-hoc releases have neither and never start Sparkle.
  - Channel and selection logic (version order, `beta` for `0.x` and pre-releases, OS/architecture/build checks, Ed25519 verification) is pure and tested in `UpdaterChecks`; `scripts/package` generates the appcast.
  - Private keys are never committed or put in the bundle; `docs/release.md` lists the secrets and how to generate them.
- **Consequences:**
  - Flash updates itself with Sparkle's standard, localised update UI and EdDSA verification; the app bundle grows by the framework and its helpers (signed with the app).
  - Automatic updates are meaningful only for Developer ID signed releases: Sparkle refuses to install an update signed by a different team, so ad-hoc builds leave the updater off.
  - This is the only Swift package allowed without a new decision. Any other dependency still needs its own entry.

## D20. Arm64-only releases

- **Context:** #11: `scripts/package 0.0.0 1` built a universal `x86_64 arm64` app, but Xcode 27 warns that `x86_64` is deprecated for the macOS 26+ deployment target and future Xcode versions may make it an error. macOS 26 is the last macOS release that supports Intel Macs, and Flash already requires macOS 26.
- **Decision:** Releases are arm64-only. `scripts/package` builds `flash-core` for `aarch64-apple-darwin` only and `FlashApp` with `swift build --arch arm64`, asserts `lipo -archs` reports `arm64`, and no longer installs the `x86_64-apple-darwin` Rust target or runs `lipo` over the core. The appcast item declares `sparkle:hardwareRequirements` `arm64`. Sparkle's own framework stays universal. `apps/macos/Package.swift` needs no architecture setting because the slice is chosen by the build command.
- **Consequences:**
  - The Xcode 27 deprecation warning is gone, release builds are faster and the host-side toolchain is simpler.
  - Intel Macs running macOS 26 get no release build or update; Sparkle doesn't offer the arm64 item. Supporting them again means restoring the second slice in `scripts/package` and the workflow and adding an `x86_64` appcast item.
  - Resolves #11.

## D34. Security review hardening (P4.1)

- **Context:** P4.1 reviewed the safety gate, untrusted input, keys, logs, temporary files, transports, the Codex child, cloud speech, auto-update, CI and entitlements. Several real bypasses were found: `app.open` names like `" Mail.app "` skipped the blocked list, `url.open` could open `file://` or `shortcuts://` links, a point click or focus on a password field wasn't remembered for the next `ui.type`, `ui.drag` never checked its endpoints, a `screen.read` for a named background app made frontmost actions look known, and an untrusted Accessibility role could inject a new line into the compact screen text. Release scripts also interpolated tag expressions into shell scripts and accepted any version string.
- **Decision:**
  - The core gate normalises blocked-app entries (trim, case-insensitive, trailing `.app`) for `app.open` and the latest `screen.read`; `url.open` allows only `http`/`https`; `ui.drag` checks both endpoints for the asking-first categories; point targets feed the focused-element memory; and a named `screen.read` makes `ui.*` calls that can reach the frontmost app ask the unknown-app question.
  - `AppOpenTool` re-checks the resolved bundle id, display name, bundle name and file name against the same `SettingsKeys.blockedApps` list, because only the app can resolve a display name to a bundle id. `AppLocator` accepts plain app names only, so path syntax can't resolve outside the application folders.
  - `AXCompactor.roleLabel` keeps only ASCII letters and digits. `FlashTools.cleanUpTemporaryFiles()` also clears registered `ElementStore`s at session end.
  - `scripts/bundle` requires an HTTPS feed with a 32-byte base64 EdDSA public key; `scripts/package` rejects unsafe version and build strings; `release.yml` grants write permission per job and passes tag, version and build values through environment variables.
  - Findings that need a protocol change or another module (TOCTOU and frontmost-app signal, protocol wording for named reads, Codex sandbox verification, Keychain accessibility class, notary keychain profile, history) are listed in [SECURITY](../SECURITY.md) and tracked as follow-up issues.
- **Consequences:**
  - Every fix has a pure test in `core/src/gate.rs`, `core/src/session.rs` or `ToolsChecks`; no live input, app launch or network is used.
  - Blocked apps are enforced twice for `app.open` (core and app) and `url.open` no longer opens apps, so the never-touch list holds for name and bundle-id entries.
  - A model that reads a background app by name and then types or clicks at a point gets one confirmation first; element-reference actions in that app are unchanged.
  - Accessibility role labels are plainer (punctuation stripped) but the gate sees the same role words.
