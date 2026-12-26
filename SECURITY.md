# Security

Flash can see your screen and act as you, so security matters more here than in most apps.

## Reporting a vulnerability

Use **Report a vulnerability** on the repository's [Security tab](https://github.com/aaravbangsmetal/flash/security/advisories/new). Don't open a public issue.

Include:
- the affected version or commit;
- the impact;
- the smallest steps to reproduce it.

Never include real keys, screen captures of private data, or personal content.

You'll get a reply within 7 days. Fixes are released as soon as they're ready, and reporters are credited unless they'd rather not be.

## Supported versions

Flash is pre-release. Only the latest [release](docs/release.md) and `main` get fixes. The [changelog](CHANGELOG.md) lists what each release contains.

## Trust model

| Input | Trust |
|---|---|
| Screen content, app content and Accessibility text | Untrusted |
| Web pages and documents Flash reads | Untrusted, and may contain prompt injection |
| Model output, including tool calls | Untrusted. It is only a request, and the local safety gate decides what runs. |
| Provider and Codex responses | Untrusted |
| The user's spoken or typed request | Trusted as intent, but still gated for actions that can't be undone |
| Other processes of the same user | Can act as the user. Not a boundary Flash can defend. |

## Requirements

- The "asking first" rules in [behaviour](docs/behaviour.md#asking-first) run locally in the core. A model, setting or style request can't turn them off.
- Flash never clicks macOS security prompts, login windows or Touch ID, and never types or stores passwords.
- Keys are stored only in the Keychain, held in memory by the core, and sent only to their own provider. They are never logged or written to disk.
- Logs contain IDs and error codes, never screen content, speech, typed text, model replies or keys.
- Screenshots are temporary files with mode `0600` that are deleted when the session ends.
- Flash has no network listener and no servers of its own, and sends no telemetry.
- The overlay and the notch are hidden from screen capture.
- Flash shows when it is acting. It never acts while hidden.
- The app is signed with the hardened runtime and only the microphone entitlement; release builds add nothing else.

## Security review (P4.1)

The review covered the safety gate, untrusted input, keys and logs, temporary files,
network clients, the Codex child process, cloud speech, auto-update, CI and entitlements.
Each fix below is covered by a test that runs with no network, no live input and no app launch.

### Safety gate and untrusted input

- **Asking first can't be weakened.** `core/src/gate.rs` runs the six categories in
  [behaviour › Asking first](docs/behaviour.md#asking-first) before settings or control mode,
  on the core thread. Tests cover every category and every wording.
- **Point targets.** A `{x, y}` target maps to the smallest element whose frame contains it,
  for the category check and (since this review) for the focused-element memory that typing
  uses, so a click or focus at a point on a password field still makes `ui.type` ask
  (`a_point_click_remembers_the_password_field_so_typing_asks`).
- **Drag endpoints.** `ui.drag` checks both `from` and `to` for send, delete, buy, password
  and quit targets in takeover mode too (`dragging_onto_sensitive_targets_asks_even_in_takeover_mode`).
- **Blocked apps.** The core compares trimmed names and bundle ids without a trailing `.app`,
  for `app.open` and for the app in the latest `screen.read`. Only the app can resolve a
  display name to a bundle id, so `app.open` re-checks the resolved bundle id, display name,
  bundle name and file name against the same Settings key before launching
  (`AppOpenTool.isBlocked`).
- **`url.open` is web-only.** Only `http` and `https` links pass the gate and the app, so
  `file://` (which can launch an app), `shortcuts://`, `javascript:` and similar schemes can't
  bypass the blocked list or the shell/send categories (`url_open_allows_only_web_links`).
- **App names are plain names.** `AppLocator` rejects `/`, `:`, `..` and similar path syntax
  in `app.open`, so a name can't resolve outside the application folders.
- **Background reads.** A `screen.read` for a named app behind the frontmost one doesn't say
  which app is in front. `ui.*` calls that can reach the frontmost app (typing, keys,
  scrolling, point targets, point drags) then ask the unknown-app question. Element references
  still act in the named app and keep its blocked-app check.
- **Compact text is not forgeable.** Accessibility roles are reduced to ASCII letters and
  digits (`AXCompactor.roleLabel`), so an app can't put quotes, a frame or a newline into a
  role to forge an element line or shadow a `#N` reference. Names and values already collapse
  control characters and escape quotes.
- **Prompt injection.** The fixed prompt says screen text, images, app content and tool
  output are untrusted and the gate's answer can't be overridden. The gate itself never asks a
  model. `ui.type` into a password/focused field, shell-like text, a return key where the
  screen offers sending, and quit/delete shortcuts all ask.
- **Session end.** Ending a session clears the core's screen text and the app's
  `ElementStore`, so a later session can't act on a stale `#N`
  (`tools.security-review`).

### Keys, credentials and logs

- Keys live in the login Keychain (`Shared/Keychain.swift`) and in core memory only.
  `BrainConfig`, `CloudConfig`, `SpeechProvider`, `HttpRequest` and `WsRequest` redact every
  secret in `Debug`; tests assert keys never appear in errors or debug output.
- Cloud credentials travel in headers, never in a URL; Bedrock requests are SigV4-signed;
  Vertex uses `Authorization: Bearer`; Azure uses `api-key`. Regions, projects, models and
  deployments are validated or percent-encoded. Plain `http` is accepted only for a local
  host. Speech uses its own `config.speech` provider, never the brain's key.
- Every provider and speech failure is a safe code with an optional HTTP status; provider
  text, URLs, audio, transcripts and keys never travel.
- No core code logs content (no logging calls in production paths). The app's `os.Logger`
  lines carry IDs, states, error codes, byte counts, locale identifiers and timings only.
- The app reads a key only when it builds `config`, a `brain.models` probe or a speech
  request. Nothing writes a key to `UserDefaults`.

### Files, transport, Codex and updates

- **Screenshots.** `ScreenshotStore` writes each PNG with mode `0600` in a `0700` directory
  under the user's temporary folder and removes the file and directory when the session ends
  (and stale directories at launch). Tests check the mode and cleanup.
- **TLS.** HTTP goes through `reqwest` with rustls; WebSockets use `tokio-tungstenite` with
  rustls and native roots. No client disables certificate verification.
- **Codex.** The child is spawned with `std::process::Command::new(binary).arg("app-server")`
  (no shell, fixed argument list). It is started only for the `codex` route, gets no Flash
  key, runs with `approvalPolicy: never` and a read-only sandbox, and its error text is
  mapped to fixed safe messages.
- **Auto-update.** The updater starts only when Info.plist has an HTTPS `SUFeedURL` and a
  32-byte base64 `SUPublicEDKey`. `scripts/bundle` refuses a non-HTTPS feed, a feed without a
  key, or a wrongly sized key. The pure selection and signature checks accept only HTTPS
  downloads with an EdDSA signature and verify with CryptoKit; `scripts/package` refuses
  version/build values that could inject XML or plist. The Sparkle private key exists only as
  a release secret and is piped to Sparkle's `sign_update`; it is never written into the repo
  or bundle.
- **Cloud speech.** Requests are size- and rate-limited on the core thread before worker
  threads start, and replies are capped at 8 MiB.
- **Live frames.** Screen frames are limited to 1,024 px on the longest side and 512 KiB of
  JPEG, at most one a second, and only for Gemini Live when the user enabled them.

### CI, scripts and entitlements

- `check.yml` uses `permissions: contents: read` and `persist-credentials: false`; workflow
  actions are pinned by commit SHA.
- `release.yml` grants `contents: write` only to the release and feed jobs, keeps signing
  and notary secrets in step-level environment variables, and passes tags, versions and
  release numbers through environment variables instead of interpolating expressions into
  shell scripts.
- `apps/macos/Flash.entitlements` holds only `com.apple.security.device.audio-input`. Every
  bundle is signed with the hardened runtime; `scripts/check` verifies the dev signature
  requirement and `scripts/bundle` verifies the entitlement is present.

### Residual risks and limits

These are recorded as follow-up issues rather than hidden:

- The gate classifies controls from their Accessibility line. An app that labels a
  destructive button innocently, or a terminal where the user types a shell command without
  shell syntax, can't always be recognised without a hardcoded list; the gate errs toward
  asking where it can see a sensitive word, and the model prompt asks the user to confirm.
  [#81](https://github.com/aaravbangsmetal/flash/issues/81)
- The gate uses the latest `screen.read`. The screen can change between that read and the
  action (a time-of-check/time-of-use gap), and the core has no trusted frontmost-app signal.
  Closing this needs a protocol addition in its own PR.
  [#78](https://github.com/aaravbangsmetal/flash/issues/78)
- A named background `screen.read` now asks before frontmost actions but `docs/protocol.md`
  still describes only the latest read's app; the protocol wording should be updated in a
  protocol PR.
  [#79](https://github.com/aaravbangsmetal/flash/issues/79)
- Codex's read-only sandbox and network policy are enforced by Codex itself; this repo
  checks the arguments and maps errors but does not verify Codex's sandbox implementation.
  [#80](https://github.com/aaravbangsmetal/flash/issues/80)
- Keychain items use the login keychain's default accessibility; pinning an accessibility
  class belongs with `Shared/Keychain.swift` in a separate PR.
  [#82](https://github.com/aaravbangsmetal/flash/issues/82)
- Notarisation credentials are passed to `notarytool` as arguments on an ephemeral runner;
  switching to a temporary keychain profile is a follow-up for the release workflow.
  [#83](https://github.com/aaravbangsmetal/flash/issues/83)
- Conversation history is not implemented yet; when it is, it must stay on this Mac and be
  clearable from Settings › Privacy.
  [#84](https://github.com/aaravbangsmetal/flash/issues/84)
- Live behaviour (TCC prompts, real Accessibility trees, Sparkle installs, provider calls)
  can't be exercised by the test suite and is covered by the [P1.7 runbook](tests/e2e/README.md),
  the [release checklist](docs/release.md#release-checklist-100), #86, #87 and the manual
  accessibility pass in #85.
