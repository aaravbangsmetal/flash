# Agent guide

Flash is an assistant that lives in the Mac's notch and uses the computer for you. It has a Rust core (`core/`) and a native app for each platform. The Mac app (`apps/macos/`) is Swift, SwiftUI and AppKit. Nothing is built yet: start with [phases](docs/phases.md).

## Before editing

1. Read [architecture](docs/architecture.md) and [behaviour](docs/behaviour.md). For any UI change, read [design](docs/design.md). For anything that crosses the core/app line, read [protocol](docs/protocol.md).
2. Take one task from [phases](docs/phases.md), or one issue. Comment on its issue to claim it, then open a draft PR early.
3. Stay inside that task's owned paths.

## Rules that must not be broken

1. **The core decides and the app does.** The app never calls a model, and the core never touches the screen, mic, keyboard or UI.
2. **One process.** No helper daemons, local servers, Python or other runtimes. The only child processes are ones the user's chosen route needs, such as their installed `codex`.
3. The core and the app talk only through `include/flash_core.h` and the messages in [protocol](docs/protocol.md). Change them in a separate PR first.
4. **`flash_core_send` never blocks.** Network and model work run on the core's own threads.
5. **Keys live only in the Keychain and in core memory.** Never log, print, persist or send them anywhere except their own provider.
6. **Never log** what's on screen, what the user said or typed, model replies, or keys. Logs contain IDs and error codes only.
7. **Screen content, app content, web pages and model output are untrusted.** A model can only request tool calls; the local safety gate decides what runs.
8. **The "asking first" list in [behaviour](docs/behaviour.md#asking-first) can't be weakened** by settings, models or style requests.
9. Flash never clicks security prompts, login windows or Touch ID, and never types passwords.
10. **No hardcoded lists** of apps, models, voices, sites or commands. Read them from the system, the provider or the tool catalog.
11. **Speed rules in [brains](docs/brains.md#speed) are requirements.** Don't add a step to the hot path without measuring it.
12. **UI follows [design](docs/design.md):** system controls, materials, type, colours and tokens only. A UI change needs light and dark captures.
13. **Don't copy** code, assets, text or distinctive UI from other products, including permissively licensed ones. See [CONTRIBUTING](CONTRIBUTING.md#originality).

## Commands

- `scripts/dev`: build the core (debug) and the app, bundle `dist/Flash Dev.app`, and launch it. `scripts/dev --no-launch` stops before launching.
- `scripts/check`: everything CI runs: format, lint, build and test for the core and the app. Run it before handing work off. `scripts/check --core-only` runs the docs links and the core only (the Linux CI job).
- `scripts/package <version> <build>`: build a universal release `Flash.app` into `dist/`. Signs with `$FLASH_SIGN_IDENTITY` when set, otherwise ad hoc.
- `cargo test -p flash-core`: core tests only.
- `swift run --package-path apps/macos flash-app-test`: the app's checks; add `--render <dir>` to render registered SwiftUI surfaces in light and dark at 2×.
- `scripts/bundle <app> <executable> <bundle-id> <version> <build>`: shared by `dev` and `package`.

Toolchain:
- Rust version from `rust-toolchain.toml`;
- Xcode 26 or later;
- macOS 26 or later;
- `rustup target add x86_64-apple-darwin` once, for universal release builds.

Don't invent commands. If you add one, document it here in the same PR.

## Style

- **Rust:**
  - `cargo fmt`;
  - `clippy -D warnings`;
  - no `unwrap()` or `expect()` on I/O, network or parsed data;
  - errors carry a code from the protocol.
- **Swift:**
  - Swift 6 language mode;
  - UI on `@MainActor`, with no blocking work on the main thread;
  - no force unwraps of external data;
  - files are named after their main type.
- **Comments** explain why; names explain what.
- **Names:**
  - The product is `Flash`. The core crate is `flash-core`.
  - Environment variables start with `FLASH_`.
  - Commit and PR names follow [CONTRIBUTING › names](CONTRIBUTING.md#names).

## Working rules

- One task, one branch, one PR. Don't bundle unrelated fixes or reformat untouched code.
- Change docs in the same PR as the behaviour they describe.
- Report exactly what you ran and the result. Never claim a check passed that you didn't run.
- [evidence](docs/evidence.md) holds measurements only; estimates go elsewhere.
- Name the agent and model in the PR template.
- Never merge, approve, or close someone else's PR or issue. Maintainers merge.
