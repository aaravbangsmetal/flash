# Brains

A brain is the model Flash thinks with. Every route uses the same tools, safety gate, cursor and notch, so the rest of Flash doesn't care which one you pick.

## Two kinds of engine

| Kind | How it hears you | How it answers | Feel |
|---|---|---|---|
| **Live** | Audio straight from the mic | Speaks and calls tools while you're still talking | Acts mid-sentence |
| **Text** | Apple's on-device speech-to-text turns your words into text | Streams text and tool calls, which Flash speaks with a voice | A fast back-and-forth |

## Live engines

- **OpenAI Realtime** (`openai_realtime`) opens `wss://api.openai.com/v1/realtime` at session start with the key in the `Authorization` header. Microphone audio goes in as 24 kHz mono PCM16 and speech comes back as 24 kHz PCM16. Server voice activity detects turns and barge-in; tool calls arrive mid-speech and run through the same catalog, gate and steps as text routes.
- **Gemini Live** (`gemini_live`) opens the Gemini Live WebSocket with the key in the `x-goog-api-key` header, so it never appears in a URL. It takes 16 kHz mono PCM16 and answers with 24 kHz PCM16; the core resamples `user.audio` when the mic's rate differs. Accepted `user.frame` JPEGs (at most one a second, within the protocol's limits) are forwarded as video, and the app sends them only when screen sharing is on for the live session.
- Both connections close cleanly on `session.stop`. `user.interrupt` cancels the response in progress and drops queued audio and steps; the connection and conversation stay open for the next turn.
- **Model lists come from the provider.** Live engines never hardcode a model or voice. Model lists for Gemini, Vertex and the other cloud routes follow in #59.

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

### Text route details

- **Codex** (`codex`, D29): the core runs the user's installed `codex` as one warm `codex app-server` child, started when the `codex` config arrives and kept warm across turns and sessions. The thread carries the fixed prompt prefix and Flash's tool catalog as dynamic tools, with `approvalPolicy: never` and a read-only sandbox. Codex's `item/tool/call` requests become ordinary tool calls through the same gate and steps; agent message deltas stream as answers; Codex's own command, file, search and MCP items appear as steps in the notch. A cancel sends `turn/interrupt` and keeps the process. Missing binary, signed-out and rejected requests surface as safe `brain_failed` messages. The child is abstracted so tests use a scripted fake process. `FLASH_CODEX_BIN` overrides the binary lookup.
- **Gemini API** (`gemini`, D30): `streamGenerateContent?alt=sse` with the key in `x-goog-api-key`, `systemInstruction` for the fixed prefix and `functionDeclarations` in Gemini's schema subset. Function calls stream as tool calls the moment their parts arrive.
- **Vertex AI** (`vertex`): the same Gemini body and parser on `{region}-aiplatform.googleapis.com` with the OAuth access token as `Authorization: Bearer`, the project and location from `BrainConfig`.
- **Bedrock** (`bedrock`): Converse stream (`/model/{model}/converse-stream`) signed with AWS Signature Version 4. Tool inputs stream as partial JSON; the binary AWS event-stream framing is decoded in the core.
- **Azure OpenAI** (`azure_openai`): chat completions on `/openai/deployments/{deployment}/chat/completions?api-version=…` with the `api-key` header and the OpenAI SSE parser. `model` is the deployment name.
- Cloud credentials stay in core memory, travel only in headers and `Debug` redacts them. Each adapter is tested on recorded fixtures; model lists for these routes follow in #59.

## Voice

| | Default | Options |
|---|---|---|
| Speech to text | Apple's on-device `SpeechAnalyzer` (free, private, streams) | A cloud speech provider through the core (`speech.transcribe` / `speech.transcript`) |
| Speech out | Apple's system voices | A provider voice through the core (`speech.synthesize` / `speech.audio`) |
| Live engines | Their own audio in and out | Gemini Live can also take a low-rate screen frame feed (`user.frame`) |

- **On-device stays the default.** Apple's speech and system voices never leave the Mac and never use the cloud speech messages.
- **Cloud speech goes through the core.** Settings › Voice picks on-device Apple speech or a cloud speech-to-text provider, and a system voice or a provider voice. Keys live in the Keychain under `speech.transcribe` and `speech.synthesize`, travel only in `config.speech`, and stay in core memory. Model and voice ids are the user's provider values; Flash ships no built-in list. A failed request shows one safe line with a provider error code (and HTTP status when there was one), never provider text, a URL or a key.
- **Cloud speech-to-text** records each turn as 16 kHz mono PCM16. The same pause detector ends the turn (or 60 seconds does), then the audio goes out as one `speech.transcribe` and the answer comes back as `speech.transcript`. The core's `openai_compatible` handler wraps the PCM16 in a WAV file and sends it as multipart form data to `/audio/transcriptions`.
- **Provider voices** split `say` into sentences, send each as `speech.synthesize`, and play the returned PCM16 through the same echo-cancelled voice engine as system speech, so echo cancellation and the level bars cover them too. The core's `openai_compatible` handler posts JSON to `/audio/speech` with `response_format: "pcm"` and returns 24 kHz mono PCM16.
- The core validates speech requests before any network work (`no_provider`, `bad_request`, `too_large`) and runs the provider call on a worker thread. Failures are a safe `{code, status?}`; audio, text and keys are never logged or echoed.
- **Live engines** stream microphone PCM16 straight to the core as `user.audio` (24 kHz for OpenAI Realtime, 16 kHz for Gemini Live); local speech recognition stays off. Their `audio` events play through the voice engine, and a live engine's `say` caption is never read aloud a second time. When the core goes back to listening, queued audio stops at once.
- **Screen frames** are optional in Settings › Voice, off by default, and only for Gemini Live: at most one frame a second, 1,024 pixels on the longest side and 512 KiB of JPEG, downscaled from the main display. Screen content is untrusted and never logged.

The mic uses Apple's voice processing (echo cancellation), so Flash never hears itself and you can talk over it.

## Speed

These rules come before features. A change that breaks one needs a [decision](decisions.md).

1. **Skip the model when possible.** The instant matcher handles any request it can map directly to a tool from the catalog: "open Safari", "scroll down", "close that", "bigger". It takes microseconds.
2. **Start before the user finishes.** `user.partial` lets the core open the request early and send the stable part of the turn. If the final words differ, it cancels and resends.
3. **Act on each tool call the moment it's complete.** Never wait for the whole reply. The step parser streams.
4. **Keep everything warm.** The engine connection opens when a session starts. Codex is started when its config arrives and kept warm until the route changes, and the next conversation is prepared while idle.
5. **Small, cacheable prompts.** Fixed instructions and the tool catalog come first, so providers can cache them. The changing state (the screen as text, the last steps) comes last.
6. **Text before pixels.** Send the Accessibility text of the screen. Add an image only when the text isn't enough: when `screen.read` returns no elements or only a window (as canvases do), the core requests `screen.shot` once through the gate and sends the image to a vision-capable text route (OpenAI-compatible, Anthropic, Gemini, Vertex, Bedrock, Azure OpenAI). Codex and the live engines don't take screenshots this way. Images are untrusted, capped at 5 MiB and never logged.
7. **Short replies.** Use the shortest tool-call format, low reasoning effort for the fast model, and speak the first sentence as soon as it exists.
8. **Safety in microseconds.** The safety gate is local rules, not a model. Flash's cursor starts flying while the gate checks.

Run `scripts/speed` for fixture and local measurements of these rules, and `scripts/speed live <route>` for one live-provider row. Measured results are in [evidence](evidence.md#p27-speed-run); the harness is in [tests/e2e/speed](../tests/e2e/speed/README.md).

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
