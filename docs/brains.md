# Brains

A brain is the model Flash thinks with. Every route uses the same tools, safety gate, cursor and notch, so the rest of Flash doesn't care which one you pick.

## Two kinds of engine

| Kind | How it hears you | How it answers | Feel |
|---|---|---|---|
| **Live** | Audio straight from the mic | Speaks and calls tools while you're still talking | Acts mid-sentence |
| **Text** | Apple's on-device speech-to-text turns your words into text | Streams text and tool calls, which Flash speaks with a voice | A fast back-and-forth |

## Routes

| Route | `brain.kind` | Sign-in | Notes |
|---|---|---|---|
| OpenAI Realtime | `openai_realtime` | API key | Live. Billed per minute by OpenAI. |
| Gemini Live | `gemini_live` | API key | Live. Can also take a video feed of the screen. |
| ChatGPT plan through Codex | `codex` | Your installed `codex` CLI, signed in | Flash runs it in the background and keeps it warm. It's slower because Codex runs its own agent loop. |
| OpenAI API | `openai_compatible` | API key | — |
| Anthropic API | `anthropic` | API key | — |
| Gemini API | `gemini` | API key | — |
| OpenRouter, Groq, Cerebras, DeepSeek, Together, Fireworks… | `openai_compatible` | API key + base URL | One client covers every OpenAI-compatible provider. |
| Local: Ollama, LM Studio, MLX servers | `openai_compatible` | Base URL (localhost) | Speed depends on your Mac. |
| Cloud: Bedrock, Vertex, Azure OpenAI | adapters (phase 2) | Cloud credentials | — |

**Model lists come from the provider.** Flash asks each provider which models it offers and lists those. It never ships a hardcoded model list. You pick a **fast** model and an optional **smart** model, and Flash escalates to the smart one only when the fast one asks for help.

**Claude subscriptions (Pro/Max) are not a route.** Anthropic's terms don't allow third-party apps to use claude.ai sign-in without approval. Use an Anthropic API key. See [decision D11](decisions.md#d11-no-claude-subscription-route).

## Voice

| | Default | Options |
|---|---|---|
| Speech to text | Apple's on-device `SpeechAnalyzer` (free, private, streams) | A cloud speech key, or a local model (phase 2) |
| Speech out | Apple's system voices | A voice provider key (phase 2) |
| Live engines | Their own audio in and out | — |

The mic uses Apple's voice processing (echo cancellation), so Flash never hears itself and you can talk over it.

## Speed

These rules come before features. A change that breaks one needs a [decision](decisions.md).

1. **Skip the model when possible.** The instant matcher handles any request it can map directly to a tool from the catalog: "open Safari", "scroll down", "close that", "bigger". It takes microseconds.
2. **Start before the user finishes.** `user.partial` lets the core open the request early and send the stable part of the turn. If the final words differ, it cancels and resends.
3. **Act on each tool call the moment it's complete.** Never wait for the whole reply. The step parser streams.
4. **Keep everything warm.** The engine connection opens when a session starts. Codex is started when Flash launches, and the next conversation is prepared while idle.
5. **Small, cacheable prompts.** Fixed instructions and the tool catalog come first, so providers can cache them. The changing state (the screen as text, the last steps) comes last.
6. **Text before pixels.** Send the Accessibility text of the screen. Add an image only when the text isn't enough.
7. **Short replies.** Use the shortest tool-call format, low reasoning effort for the fast model, and speak the first sentence as soon as it exists.
8. **Safety in microseconds.** The safety gate is local rules, not a model. Flash's cursor starts flying while the gate checks.

## Target feel

These are estimates until phase 2's speed run measures them. Measured numbers go in [evidence](evidence.md), never here.

| Route | Your words → first action |
|---|---|
| Instant command | under 50 ms |
| Live engines | often before you finish speaking |
| Fast API models (Groq, Cerebras, small OpenAI/Gemini/Anthropic models) | about 0.5–1 s |
| Large API models | about 1–2 s |
| ChatGPT plan through Codex | about 1.5–3 s |
| Local models | depends on your Mac |
