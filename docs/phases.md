# Phases

This is the build plan. Each task has an ID, the paths it owns, the tasks it needs first, and a **Done when** checklist. Tasks in the same phase whose owned paths don't overlap can run in parallel.

To take a task, comment on its issue, or open one with the Task template if it doesn't have one yet. Open a draft PR early. Tick the task's box here in the PR that completes it, and only once its **Done when** passes. See [CONTRIBUTING](../CONTRIBUTING.md).

## Phase 0: foundation

Builds the empty skeleton everything else plugs into. This phase is mostly sequential.

- [x] **P0.1 Core crate and C ABI**
  - **Owns:** `Cargo.toml`, `core/`, `include/flash_core.h`
  - **Needs:** none
  - **Done when:**
    - The `flash-core` crate builds as a static library.
    - `include/flash_core.h` matches [protocol › C ABI](protocol.md#c-abi).
    - Every message in [protocol](protocol.md) has a Rust type, with serde round-trip tests.
    - `BrainConfig`'s `Debug` output hides the key.
    - The session state machine handles `session.start`, `session.stop` and `user.final`, and its tests cover the stop and not-in-session cases.
    - `cargo fmt --check`, `cargo clippy -D warnings` and `cargo test` pass.
- [x] **P0.2 Mac app shell**
  - **Owns:** `apps/macos/` (`Package.swift`, `FlashApp/`, `CoreBridge/`, `Design/`), `scripts/dev`, `scripts/bundle`, `scripts/package`
  - **Needs:** P0.1
  - **Done when:**
    - `scripts/dev` builds the core and the app, bundles `Flash.app` (menu bar only, no Dock icon, with the Info.plist usage strings for the mic and speech), and launches it.
    - The app sends `hello` and shows the core's version in its menu.
    - Events reach the main actor as typed Swift values.
    - `Design/Tokens.swift` contains every token in [design › tokens](design.md#tokens).
    - `scripts/package <version> <build>` builds a universal `Flash.app` into `dist/`, as `release.yml` expects.
- [x] **P0.3 CI for real code**
  - **Owns:** `scripts/check`, `.github/workflows/check.yml`, `.github/dependabot.yml`
  - **Needs:** P0.1, P0.2
  - **Done when:**
    - `scripts/check` runs `cargo fmt --check`, clippy, `cargo test`, `swift build` and the app's tests, and fails on any error.
    - CI runs it on macOS, plus a fast core-only job on Linux.
    - `.github/dependabot.yml` has a `cargo` entry.

## Phase 1: first working version

After this phase, Flash works end to end on a Mac: you tap ⌃⌥, ask, and it does it, with one text model. Every task needs Phase 0.

- [x] **P1.1 Notch**
  - **Owns:** `apps/macos/Sources/Notch/`
  - **Done when:**
    - The panel sits over the notch on every Space and over full-screen apps, and screen captures can't see it.
    - Every state in [design › the notch](design.md#the-notch) works, with matched-geometry springs.
    - Macs without a notch, and external displays, get the pill.
    - The step card streams `step` and `say` events.
    - Light and dark captures and a recording are attached to the PR.
- [x] **P1.2 Cursor and drawing**
  - **Owns:** `apps/macos/Sources/Overlay/`
  - **Done when:**
    - There is one click-through overlay per display.
    - The cursor glides to a target, shows its label and plays the click ripple.
    - `cursor.point`, `draw.mark`, `draw.edit` and `draw.erase` work across displays.
    - Reduce Motion turns flights into fades.
- [x] **P1.3 Session keys and voice**
  - **Owns:** `apps/macos/Sources/Session/`, `apps/macos/Sources/Voice/`
  - **Done when:**
    - A ⌃⌥ tap starts a session, Esc Esc ends it, and a single Esc still reaches the app you're in.
    - The timeout and mute work.
    - Streaming `SpeechAnalyzer` sends `user.partial` and `user.final`.
    - Answers are spoken with a system voice.
    - With echo cancellation on, talking over Flash sends `user.interrupt` and stops its speech within 150 ms.
- [x] **P1.4 Eyes and hands**
  - **Owns:** `apps/macos/Sources/Tools/`
  - **Done when:**
    - Every tool in [protocol › tools](protocol.md#tools) except `ui.drag` is implemented.
    - `screen.read` returns compact text with `#N` references, in under 50 ms for a typical window.
    - Accessibility actions are preferred over synthetic input.
    - A missing permission returns `permission_missing`.
- [x] **P1.5 Core brain loop**
  - **Owns:** `core/`
  - **Done when:**
    - The tool catalog drives the instant matcher, the model's tool list and the safety gate.
    - A streaming client covers `openai_compatible` (OpenAI, OpenRouter, local) and one covers `anthropic`.
    - Each tool call is sent the moment it's parsed.
    - `user.partial` warms the request early.
    - The safety gate asks before every category in [behaviour › asking first](behaviour.md#asking-first).
    - Model lists are fetched from the provider.
    - Tests use recorded fixture streams, with no network.
- [x] **P1.6 Settings and onboarding**
  - **Owns:** `apps/macos/Sources/Settings/`, `apps/macos/Sources/Onboarding/`
  - **Done when:**
    - Every section in [design › settings](design.md#settings) exists, using native controls.
    - Keys are stored in the Keychain.
    - "Test connection" checks the key and lists the provider's models.
    - Permission rows turn green live.
    - The first-launch flow matches [behaviour › first launch](behaviour.md#first-launch).
    - Light and dark captures are attached to the PR.
- [ ] **P1.7 End-to-end check**
  - **Owns:** `tests/e2e/`, `docs/evidence.md`
  - **Needs:** P1.1 to P1.6
  - **Done when:** a scripted run works on a real Mac. It does three tasks: open an app, write text into a document, and point at a button. The timings are recorded in `docs/evidence.md`.

## Phase 2: real time and every route

Audited against the merged code and [evidence](evidence.md) on 2026-12-26 (G11, #53). A box is ticked only when its Done when is met in `main` and covered by checks. A box that still needs live credentials, signing secrets or a manual live run stays unticked, with the owner step under it.

- [x] **P2.1 OpenAI Realtime engine.** Audio in and out (`user.audio`, `audio`), tools mid-speech, the same gate and cursor.
- [x] **P2.2 Gemini Live engine**, including an optional low-rate screen frame feed.
- [x] **P2.3 Codex route.** Start and keep the user's installed `codex` warm, and map its events to steps and tool calls.
- [x] **P2.4 Gemini API and cloud adapters** (Bedrock, Vertex, Azure OpenAI).
  - P2.1 to P2.4 are merged (#61, #67) and covered by recorded-fixture and fake-process tests. Live sessions with real keys are tracked in #65, #66 and #68.
- [x] **P2.5 Vision fallback and takeover mode.** `screen.shot` targeting, `ui.drag`, and stopping on any user input.
- [x] **P2.6 Restyle by voice.** Instant "bigger", "make it red", "move that" and "pin that" for marks and cards.
  - P2.5 and P2.6 are merged (#64, #69) and covered by fixtures; the live pointer and screenshot pass is #70.
- [ ] **P2.7 Speed run.** Time every route from key-up to first action to done, and record the results in `docs/evidence.md`.
  - Fixture, local and loopback timings are recorded (#74, [evidence](evidence.md#p27-speed-run)); the live-provider table is empty because it needs real keys and a signed-in `codex`.
  - **Owner step:** run `scripts/speed live <route>` once per route and fill the table (#86). Unticked until then.
- [x] **P2.8 More voices.** A cloud or local speech-to-text option and a voice provider option.
  - Merged in #60 (Settings › Voice, cloud turn recording, provider voice playback) and #67 (core `speech.transcribe`/`speech.synthesize`, [D31](decisions.md)); Apple's on-device speech stays the default. Live provider calls are part of #68; the permission and turn-text follow-ups are #62 and #63.
- [ ] **P2.9 Auto-update** (requires a decision on the dependency) and signed, notarised releases.
  - Sparkle, the "Check for Updates…" control, the signed/notarised `scripts/package` path, the appcast and the feed branch are merged (#71, [D19](decisions.md)) and covered by pure checks. No signed, notarised release or live update exists yet.
  - **Owner step:** set the signing and Sparkle secrets, tag `v1.0.0`, publish the draft and confirm a live update (#87). Unticked until then.

## Phase 3: Windows and Linux

- [ ] **P3.1 Core portability.** CI builds and tests the core on Windows and Linux.
- [ ] **P3.2 Windows app:**
  - **Look:** a top-centre pill and an overlay cursor.
  - **Tools:** UI Automation, `SendInput` and Windows.Graphics.Capture.
- [ ] **P3.3 Linux app:**
  - **Look:** a pill and an overlay.
  - **Tools:** AT-SPI, libei/uinput and the PipeWire portal.

## Phase 4: 1.0

- [x] **P4.1 Security review** of the gate, the tools and key handling.
  - Merged (#77). The review, its fixes and its residual risks are in [SECURITY](../SECURITY.md#security-review-p41); each fix has a test, and the remaining risks are linked to follow-up issues.
- [ ] **P4.2 Accessibility review:**
  - VoiceOver throughout;
  - every flow usable by keyboard and voice alone.
  - Automated checks cover labels, values, hints, shortcuts and announcements (#76). The live VoiceOver, keyboard-only and Voice Control passes are manual and have not been run.
  - **Owner step:** do the passes in #85 and record the result; unticked until then.
- [ ] **P4.3 1.0 release** following [release](release.md).
  - The code, scripts, docs and release notes are ready ([release › Release checklist](release.md#release-checklist-100), [CHANGELOG](../CHANGELOG.md)).
  - **Owner step:** set the signing secrets, run the live checks, tag `v1.0.0` and publish the signed, notarised release (#87). Unticked until a signed public release exists.
