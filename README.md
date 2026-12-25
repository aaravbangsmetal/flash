# Flash

Flash lives in your Mac's notch and uses your computer for you. Tap ⌃⌥, say what you want, and it does it right away: opening apps, clicking, typing, editing, drawing on screen and answering you, with its own cursor, so you can watch every step.

> [!NOTE]
> Flash is at the very start. Nothing here is built yet. The [plan](docs/phases.md) says what comes first, and every task is open for anyone to take.

## What it will do

- **Lives in the notch.** It grows out of the notch while it listens, thinks and works, and tucks back in when it's done. Macs without a notch, and external displays, get the same shape as a pill at the top of the screen.
- **Holds a real conversation.** Tap ⌃⌥ once and talk naturally, for as long as you like. Interrupt it whenever you want. Press Esc twice to end.
- **Has its own cursor.** Its cursor glides to whatever it's about to use. Your own mouse stays where you left it.
- **Draws and writes on screen.** Arrows, circles, highlights and notes appear right where they matter.
- **Answers how you prefer:** out loud, on screen, or both.
- **Works with your brain of choice:**
  - a ChatGPT plan through Codex;
  - OpenAI, Anthropic, Gemini or OpenRouter keys;
  - Bedrock, Vertex or Azure;
  - local models;
  - live voice models that act while you're still talking.
- **Fast by design.** It reads apps through Accessibility, by name, instead of guessing from screenshots. Simple requests skip the model entirely.
- **Feels native.** It's built in Swift with Apple's own controls, materials and motion.

## Platforms

macOS 26 or later, first. The core is Rust so it can be shared, and Windows and Linux apps are planned around it. See [architecture](docs/architecture.md).

## Learn more

| Doc | What's in it |
|---|---|
| [Product](docs/product.md) | What Flash is, who it's for, and what it will never do |
| [Behaviour](docs/behaviour.md) | Exactly how a session works, from the first key to Esc Esc |
| [Architecture](docs/architecture.md) | Rust core, Swift app, and how they talk |
| [Protocol](docs/protocol.md) | The messages between the core and each app |
| [Brains](docs/brains.md) | Every model route and how fast each one is |
| [Design](docs/design.md) | How Flash looks and moves, and the rules that keep it native |
| [Phases](docs/phases.md) | The build plan, task by task |
| [Decisions](docs/decisions.md) | Why things are the way they are |
| [Release](docs/release.md) | How versions are built and shipped |

## Contributing

Everyone is welcome. Open an issue, take a task from the [phases](docs/phases.md), or send a pull request. Read [CONTRIBUTING](CONTRIBUTING.md) first; it's short. If you use a coding agent, point it at [AGENTS.md](AGENTS.md).

Report security problems privately, as described in [SECURITY](SECURITY.md).

## License

[MIT](LICENSE)
