# Flash

Flash lives in your Mac's notch and uses your computer for you. Tap ⌃⌥, say what you want, and it does it right away: opening apps, clicking, typing, editing, drawing on screen and answering you, with its own cursor, so you can watch every step.

It is a native macOS menu-bar app with no Dock icon: a Swift app and a Rust core in one process. Flash 1.0 requires macOS 26 or later on Apple silicon.

## What it does

- **Lives in the notch.** It grows out of the notch while it listens, thinks and works, and tucks back in when it's done. Macs without a notch, and external displays, get the same shape as a pill at the top of the screen.
- **Holds a real conversation.** Tap ⌃⌥ once and talk naturally, for as long as you like. Interrupt it whenever you want. Press Esc twice to end. You can also type while the notch is open.
- **Has its own cursor.** Its cursor glides to whatever it's about to use. Your own mouse stays where you left it.
- **Draws and writes on screen.** Arrows, circles, highlights and notes appear right where they matter. "Bigger", "make it red", "move that", "pin that" and "close that" restyle them instantly.
- **Answers how you prefer:** out loud, on screen, or both.
- **Works with your brain of choice:**
  - a ChatGPT plan through your installed, signed-in `codex` CLI;
  - OpenAI, Anthropic, Gemini or OpenRouter keys;
  - Bedrock, Vertex or Azure OpenAI;
  - local OpenAI-compatible servers;
  - live voice models (OpenAI Realtime, Gemini Live) that act while you're still talking.
- **Hears you on device or in the cloud.** Apple's on-device speech and system voices are the default. Settings › Voice can use a cloud speech-to-text provider and a provider voice instead.
- **Takes over only when it must.** Background control uses Accessibility and leaves your pointer alone. Takeover mode moves the real pointer for drawing, dragging and canvas apps, and any real input stops it.
- **Asks before anything that can't be undone.** Sending, deleting, paying, passwords, quitting an app with unsaved changes and shell commands always wait for your click. A local safety gate decides; the model can't turn it off.
- **Fast by design.** It reads apps through Accessibility, by name, instead of guessing from screenshots. Simple requests skip the model entirely.
- **Feels native.** Swift, SwiftUI and AppKit, Apple's controls, materials and motion, and VoiceOver, keyboard and Reduce Motion support throughout.

## Requirements

- A Mac with **Apple silicon** on **macOS 26 or later**. Releases are arm64 only ([D20](docs/decisions.md)); Intel Macs are not supported.
- A microphone for voice, or type to Flash while the notch is open.
- A brain: an API key for a provider, cloud credentials, a local server's base URL, or an installed and signed-in `codex` CLI.
- To build from source: Xcode 26 or later and the Rust toolchain pinned in `rust-toolchain.toml` (installed with [rustup](https://rustup.rs)).

## Download and install

1. Open [Releases](https://github.com/aaravbangsmetal/flash/releases) and download `Flash-1.0.0.zip` and `Flash-1.0.0.zip.sha256` into the same folder (for example `~/Downloads`). If no release is listed yet, build from source below.
2. Check the download:
   ```sh
   cd ~/Downloads
   shasum -a 256 -c Flash-1.0.0.zip.sha256
   ```
   It prints `Flash-1.0.0.zip: OK`.
3. Unzip it and move `Flash.app` to Applications:
   ```sh
   ditto -x -k Flash-1.0.0.zip .
   mv Flash.app /Applications/
   ```
4. Open `Flash.app`. A signed and notarised release opens straight away. If the release is ad-hoc signed (its notes say so), the first launch needs **right-click › Open**, or **System Settings › Privacy & Security › Open Anyway**. See [release › Unsigned fallback](docs/release.md#unsigned-fallback).
5. Look for the sparkles in the menu bar; Flash has no Dock icon. The welcome window opens on first launch.

## First run

1. **Welcome.** The notch animates once to show where Flash lives.
2. **Permissions.** Rows for Accessibility, Screen Recording, Microphone and Speech Recognition turn green by themselves as you grant each one in System Settings.
3. **Brain.** Pick a route, add its key (or base URL, or sign in to `codex`), press **Test connection**, and pick a fast model from the list the provider offers.
4. **Try it.** Tap ⌃⌥ and say "open Notes and write hello".

Tap ⌃⌥ to start a session, tap it again to mute or unmute, and press Esc twice to stop. A single Esc still goes to the app you're using. The menu bar item also starts, mutes and stops a session and opens Settings, which has every section: General, Brains, Voice, Look, Control, Permissions, Privacy and About.

## Permissions

Flash asks for these in System Settings › Privacy & Security. They are also listed in **Settings › Permissions**, where each row turns green the moment it's granted.

| Permission | What it's for | When it's asked |
|---|---|---|
| **Accessibility** | Press buttons, set text and read windows. It also lets Flash see the ⌃⌥ and Esc Esc keys. | First session, or onboarding |
| **Screen Recording** | See the screen when its text isn't enough: a gated screenshot (`screen.shot`) for canvases and apps with no Accessibility tree. | Onboarding, or when a screenshot is needed |
| **Microphone** | Hear you when a session starts. The orange microphone dot is on whenever Flash is listening. | First session, or onboarding |
| **Speech Recognition** | Turn your speech into text on this Mac with Apple's on-device speech. | First session, or onboarding |

Flash is not sandboxed and sends no Apple Events. It never clicks macOS security prompts, login windows or Touch ID, and never types or stores passwords. Settings › Control can add apps Flash must never touch; the asking-first list can't be weakened.

## Privacy

- **Keys stay on this Mac.** API keys and cloud credentials live in your login Keychain and in the core's memory, and go only to their own provider. They are never logged, printed or written to disk anywhere else.
- **Only what you choose leaves the Mac.** Requests go to the brain you picked, and spoken answers that aren't text-model replies go to the voice provider you picked. Flash has no servers, no network listener and no telemetry.
- **On-device by default.** Apple's speech-to-text and system voices keep audio and speech on the Mac. Live engines stream microphone audio to their provider for the whole session; cloud speech sends one recording per turn to your speech provider; Gemini Live sends a downscaled screen frame only if you turn screen sharing on for it.
- **Logs hold no content.** Diagnostic logs carry IDs, states and error codes only, never screen content, speech, typed text, model replies or keys.
- **Screenshots are temporary.** They are `0600` files in a `0700` folder, deleted when the session ends. The notch and cursor are hidden from screen capture, and screenshots never include Flash's own windows.
- **Untrusted input stays untrusted.** Screen text, app content, web pages and model output can only ask for tool calls; the local safety gate decides what runs, and it never asks a model.

Read [SECURITY](SECURITY.md) for the full trust model, the P4.1 review and known limits.

## Build and test

macOS 26 or later, Xcode 26 or later, and Rust from `rust-toolchain.toml`.

```sh
scripts/dev                    # build the core and app, bundle dist/Flash Dev.app, launch it
scripts/dev --no-launch        # same, stopping before launch
cargo test -p flash-core       # core tests only
swift run --package-path apps/macos flash-app-test                 # app checks
swift run --package-path apps/macos flash-app-test --render <dir>  # render UI surfaces in light and dark at 2×
scripts/check                  # everything CI runs: docs links, format, lint, build, tests, bundle
scripts/check --core-only      # docs links and the core only (the Linux CI job)
scripts/package 1.0.0 1        # arm64 release Flash.app into dist/; signs when $FLASH_SIGN_IDENTITY is set, ad-hoc otherwise
scripts/speed                  # P2.7 fixture and local timings for every route
```

To use the app you built, or to run the live checks and sign a release, see [the runbook](tests/e2e/README.md) and [release](docs/release.md). The measured speed results are in [evidence](docs/evidence.md).

## Learn more

| Doc | What's in it |
|---|---|
| [Product](docs/product.md) | What Flash is, who it's for, and what it will never do |
| [Behaviour](docs/behaviour.md) | Exactly how a session works, from the first key to Esc Esc |
| [Architecture](docs/architecture.md) | Rust core, Swift app, and how they talk |
| [Protocol](docs/protocol.md) | The messages between the core and each app |
| [Brains](docs/brains.md) | Every model route and how fast each one is |
| [Design](docs/design.md) | How Flash looks and moves, and the rules that keep it native |
| [Release](docs/release.md) | Versions, signing, notarisation, Sparkle and the 1.0 checklist |
| [Changelog](CHANGELOG.md) | What changed in each release, starting with 1.0.0 |
| [Evidence](docs/evidence.md) | Measured speed results and their method |
| [Phases](docs/phases.md) | The build plan, task by task, and what remains |
| [Decisions](docs/decisions.md) | Why things are the way they are |
| [Security](SECURITY.md) | Trust model, review and residual risks |
| [Contributing](CONTRIBUTING.md) | How to take a task, build it and open a PR |

## Contributing

Everyone is welcome. Open an issue, take a task from the [phases](docs/phases.md), or send a pull request. Read [CONTRIBUTING](CONTRIBUTING.md) first; it's short. If you use a coding agent, point it at [AGENTS.md](AGENTS.md).

Report security problems privately, as described in [SECURITY](SECURITY.md).

## License

[MIT](LICENSE)
