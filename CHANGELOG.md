# Changelog

All notable changes to Flash. Versions follow [Semantic Versioning](https://semver.org); each `vX.Y.Z` tag is a release.

## v1.0.0 — first public release

Flash 1.0 is the first public release: a macOS assistant that lives in the notch, talks with you, and uses the computer through Accessibility, its own cursor and a local safety gate. Everything below is in `main`; the live checks that still need the owner's credentials or a real Mac are listed under [Known limits](#known-limits).

### Breaking changes

- **First public release.** There is no earlier public version, API or saved format to migrate from.
- **Requirements:** macOS 26 or later on Apple silicon. Releases are arm64 only (D20 in [docs/decisions.md](docs/decisions.md)); Intel Macs running macOS 26 get no build and no update.
- **`url.open` is web-only.** It accepts `http` and `https` links and refuses other schemes, which closes a way around the blocked-app and asking-first rules.
- **Only signed builds update themselves.** Auto-update is on for Developer ID-signed releases with a Sparkle key. Ad-hoc builds need a manual download for each version and keep Accessibility grants per build.

### Features

- **The notch is home.** The notch surface shows listening, thinking, acting and speaking states, a step card, answers and live voice levels, with native springs. Macs without a notch and external displays get a pill at the top of the screen. The overlay is hidden from screen capture.
- **Flash's own cursor and drawing.** `cursor.point` glides the cursor to a target with a label and click ripple. `draw.mark`, `draw.edit` and `draw.erase` draw arrows, circles, highlights, notes and text cards on any display. Reduce Motion swaps flights for fades.
- **Sessions.** Tap ⌃⌥ to start or mute, Esc Esc to stop, and talk or type. Answers are spoken with a system voice or shown on screen. A configurable timeout ends idle sessions, Apple's on-device `SpeechAnalyzer` streams partial and final words, echo cancellation stops Flash hearing itself, and talking over it interrupts its speech.
- **Eyes and hands.** `screen.read` returns the front window as compact Accessibility text with `#N` references and frames; `ui.press`, `ui.set_value`, `ui.focus`, `ui.click`, `ui.type`, `ui.keys`, `ui.scroll`, `ui.drag`, `app.open`, `url.open` and `screen.shot` act on it. Accessibility actions are preferred over synthetic input; a missing permission returns `permission_missing`.
- **Takeover mode.** Takeover moves the real pointer for drawing, dragging, canvas apps and games. The first real pointer move, click or key stops the run with `session.stop` reason `user`.
- **Vision fallback.** When the Accessibility text is empty or names only a window, the core asks for one gated `screen.shot` and sends it to a vision-capable text route.
- **Every brain route.** OpenAI-compatible (OpenAI, OpenRouter, local servers), Anthropic, Gemini, Codex through the user's installed signed-in CLI, OpenAI Realtime, Gemini Live with an optional low-rate screen frame feed, Vertex AI, Bedrock and Azure OpenAI. Model lists and "Test connection" come from the provider through the core.
- **Voice choices.** Settings › Voice keeps Apple's on-device speech and system voices as the default and adds a cloud speech-to-text provider and a provider voice through the core (`speech.transcribe`/`speech.transcript`, `speech.synthesize`/`speech.audio`). Keys stay in the Keychain and core memory.
- **Restyle by voice.** "bigger", "smaller", "make it red", "move that", "move that left", "pin that" and "close that" restyle marks and on-screen cards instantly, without a model, and still pass the safety gate.
- **Native onboarding and Settings.** Four first-launch steps (Welcome, Permissions, Brain, Try it) and eight Settings sections: General, Brains, Voice, Look, Control, Permissions, Privacy and About. Permission rows turn green live.
- **Updates.** Sparkle 2.11.1 behind the `Updates` target: "Check for Updates…" in Settings › About, a daily check in signed builds, a generated appcast and an `appcast` feed branch. `scripts/package` builds arm64-only, signs, notarises, staples, zips and writes the appcast.
- **Speed harness.** `scripts/speed` measures every route on recorded fixtures and local transports, and `scripts/speed live <route>` records one real-provider row.

### Fixes

- End-to-end logic audit: a turn stops after 40 tool calls, a failed instant request falls back to the model, missing permissions and OS blocks are said once per turn, and an interrupt drops confirmations and results from the replaced turn.
- Typed input goes to the notch while a session is open, onboarding reveals correctly, and the Permissions footer matches live grants.
- The app is signed with the hardened runtime and only the microphone entitlement; the mic prompt works, and a dev build names a stable designated requirement so grants survive rebuilds.
- Flash no longer hears its own spoken answer; its voice plays through the mic's echo-cancelled engine (#32).
- `screen.shot` leaves Flash's own windows out and sizes images from the display mode's real pixel size (#35).
- The notch's voice level bars come from measured audio samples, not random values (#21).
- Codex failures (not installed, not signed in, rejected request) show safe messages, never Codex's text.

### Speed

- The instant matcher skips the model for common requests: `open Notes` takes 0.83 µs from `user.final` to the first tool call and 1.21 µs to done; `match_request` is 0.21–0.40 µs, and the safety gate is 4.6 µs median.
- `user.partial` warms the request: the warm request fires about 150 ms after the last partial, and a warmed `user.final` reaches the first tool call in 0.046–0.061 ms against 0.133–0.269 ms cold on the six text routes.
- Tool calls stream as soon as they are complete: first bytes to first tool call is 0.020–0.040 ms on all six text routes, before the rest of the response arrives.
- The full fixture and local tables, the method and the speed-rule audit are in [docs/evidence.md](docs/evidence.md#p27-speed-run). Live-provider rows are not measured yet; see [Known limits](#known-limits).
- Two speed gaps found by the audit stay open for a follow-up: no idle next-turn preparation (#72) and no low reasoning-effort setting on text routes (#73).

### Security

- The P4.1 review covers the safety gate, untrusted input, keys and logs, temporary files, transports, the Codex child, cloud speech, auto-update, CI and entitlements. The summary and residual risks are in [SECURITY.md](SECURITY.md#security-review-p41).
- Blocked apps are matched after trimming and normalising, and re-checked by the app against the resolved bundle id and names.
- `url.open` allows only web links; path syntax in `app.open` is rejected; point targets, drag endpoints and background reads all reach the gate; Accessibility roles can't forge compact lines; ending a session clears stale `#N` references.
- Release scripts validate versions, feeds and Sparkle keys; workflow jobs have least privilege and never interpolate tag expressions into shell.
- Keys live only in the login Keychain and core memory, never in logs, `Debug` output, URLs or defaults. Screenshots are `0600` temporary files deleted when a session ends.

### Accessibility

- VoiceOver reads every notch state, step, answer, confirmation, cursor label and onboarding or Settings control; decorative symbols are hidden and state changes are announced.
- The menu bar item starts, mutes and stops a session; onboarding continues with Return and skips with Esc; Confirm is Allow (⌘↩) or Deny (Esc).
- Reduce Motion, Increase Contrast and Reduce Transparency are honoured, text uses system styles and wraps, and no status is shown by colour alone.

### Known limits

- **Live verification:** the phase 2 routes and engines are covered by recorded fixtures, fake sockets and scripted child processes. Real provider calls, the live Codex CLI and live cloud speech still need the owner's keys and are tracked in #68. The P2.7 live-provider speed rows are empty (#86).
- **Signed release and auto-update:** the signing, notarisation, appcast and Sparkle code is merged and tested by pure checks, but no signed, notarised release or live Sparkle update has been produced yet. That path needs the signing secrets and the `v1.0.0` tag (#87, [docs/release.md](docs/release.md#release-checklist-100)).
- **Manual accessibility pass:** VoiceOver, keyboard-only and Voice Control on a real Mac are manual and not run in CI (#85).
- **Still open:** Settings fields and "Test connection" for the Gemini and cloud routes (#58, #59); the Speech Recognition prompt for cloud speech and live engines (#62); keeping the user's speech spoken during a cloud transcription request (#63); interrupted-reply truncation on OpenAI Realtime (#65) and Gemini Live idle close (#66); no conversation history yet (#84); the Privacy page copy still assumes on-device speech (#90).
- **Docs:** `docs/decisions.md` has two pairs of duplicate D19/D20 numbers (#89); `scripts/release-notes` drops non-listed commit types (#88).
