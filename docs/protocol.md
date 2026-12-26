# Protocol

This is the contract between the core and every app. It's a shared contract: change it in its own pull request, before the code that depends on it. See [changing the protocol](#changing-the-protocol).

## C ABI

`include/flash_core.h` declares four functions:

```c
typedef struct FlashCore FlashCore;

/* One UTF-8 JSON event, valid only during the call. Any thread. */
typedef void (*flash_event_fn)(void *context, const char *json, size_t length);

FlashCore  *flash_core_new(flash_event_fn on_event, void *context);
int32_t     flash_core_send(const FlashCore *core, const char *json, size_t length); /* 0 ok, -1 rejected */
void        flash_core_free(FlashCore *core);  /* no callback runs after this returns */
const char *flash_core_version(void);           /* static, NUL-terminated */
```

- `flash_core_send` never blocks on the network or a model.
- A rejected message produces an `error` event explaining why.
- The app may call `flash_core_send` from inside its callback.

## Messages

Every message is a JSON object with a `type`. Unknown fields are ignored, so new optional fields don't need a version bump.

### App → core

| `type` | Fields | Meaning |
|---|---|---|
| `hello` | `protocol` (int), `shell` (`"macos"`…), `tools` (names the app implements) | Sent first. The core replies with `hello` or `error: protocol_mismatch`. |
| `config` | `brain`: [brain config](#brain-config), `settings`: object, `speech?`: [speech config](#speech) | The current brain, behaviour and cloud speech settings. Send it again whenever they change. |
| `brain.models` | `id`, `brain` (a brain config, with `model` possibly empty) | List the provider's models and test the connection. Works outside a session. Reply: `brain.models.result` with the same `id`. |
| `session.start` | — | ⌃⌥ was tapped. |
| `session.stop` | `reason`: `escape`, `timeout`, `menu`, `quit` or `user` | End everything now. `user` is takeover stopped by real user input (a key press or mouse move). |
| `user.partial` | `text` | Live, unfinished words. The core may start work early. |
| `user.final` | `text` | The user's finished turn, spoken or typed. |
| `user.interrupt` | — | The user started talking over Flash. |
| `user.audio` | `pcm16` (base64), `rate` | Live engines only: microphone audio chunks. |
| `user.frame` | `jpeg` (base64), `width`, `height` | Gemini Live only: an optional low-rate screen frame. See [screen frames](#screen-frames). |
| `speech.transcribe` | `id`, `pcm16` (base64), `rate`, `language?` | Cloud speech-to-text. Reply: `speech.transcript` with the same `id`. See [speech](#speech). |
| `speech.synthesize` | `id`, `text`, `voice?` | A provider voice. Reply: `speech.audio` with the same `id`. See [speech](#speech). |
| `tool.result` | `id`, `ok`, `output`, `error?` | The result of a `tool.call`. |
| `confirm.result` | `id`, `allow` | The user's answer to a `confirm`. |

### Core → app

| `type` | Fields | Meaning |
|---|---|---|
| `hello` | `protocol`, `core` (version) | Handshake reply. |
| `state` | `state`: `idle`, `listening`, `thinking`, `acting` or `speaking` | Show this state. |
| `step` | `id`, `label`, `status`: `running`, `done` or `failed` | A line in the notch card. |
| `tool.call` | `id`, `name`, `args` | Do this, then reply with `tool.result`. |
| `say` | `text`, `done` | Answer text, streamed in chunks. `done` marks the last chunk. |
| `audio` | `pcm16` (base64), `rate` | Live engines only: speech to play. |
| `brain.models.result` | `id`, `ok`, `models?`, `error?` | Answer to `brain.models`. `models` is sorted and unique when `ok`; otherwise `error` is a [provider error](#provider-errors). |
| `speech.transcript` | `id`, `ok`, `text?`, `error?` | Answer to `speech.transcribe`, once per `id`. |
| `speech.audio` | `id`, `ok`, `pcm16?` (base64), `rate?`, `error?` | Answer to `speech.synthesize`: 16-bit little-endian mono PCM, or a provider error. |
| `confirm` | `id`, `text`, `target?` | Ask the user. Reply with `confirm.result`. |
| `error` | `code`, `message` | See the codes below. `message` is for logs and never contains user content. |

Error codes: `bad_message`, `protocol_mismatch`, `no_brain`, `not_in_session`, `unknown_tool`, `brain_failed`, `brain_timeout`, `permission_missing`, `blocked_by_os`.

### Brain config

`brain.kind` is one of `openai_compatible`, `anthropic`, `gemini`, `codex`, `openai_realtime`, `gemini_live`, `bedrock`, `vertex` or `azure_openai`.

| Field | Routes | Meaning |
|---|---|---|
| `kind` | all | The route. |
| `model` | all but `codex` | The model id, or the deployment name for `azure_openai`. Empty while `brain.models` tests a connection before a model is picked. |
| `api_key` | all but `codex`, `bedrock`, `vertex` | The provider's API key. Optional for a local `openai_compatible` server. |
| `base_url` | `openai_compatible`, `anthropic` | A custom API base. Plain `http` is accepted only for localhost. |
| `region` | `bedrock`, `vertex` | The Bedrock region, or the Vertex location (for example `us-central1`). |
| `project` | `vertex` | The Google Cloud project id. |
| `access_key_id`, `secret_access_key`, `session_token` | `bedrock` | AWS credentials. `session_token` is optional. |
| `access_token` | `vertex` | A short-lived Google OAuth access token. |
| `endpoint`, `api_version` | `azure_openai` | The resource endpoint (for example `https://name.openai.azure.com`) and API version. |

Secrets travel in `config`/`brain.models` only, stay in core memory, are never logged, and never appear in an error or a URL. `Debug` output redacts them. Keys live in the Keychain on the app side.

### Provider errors

`brain.models.result`, `speech.transcript` and `speech.audio` report failure as `{code, status?}`. `status` is the HTTP status when the provider answered. Provider text, the key and the URL never travel.

| `code` | Meaning |
|---|---|
| `missing_key` | The route needs a key and none was sent. |
| `invalid_key` | The key has characters a header can't carry. |
| `invalid_url` | The base URL or endpoint isn't a valid `http(s)` address. |
| `insecure_url` | Plain `http` to anything but a local server. |
| `no_provider` | No cloud provider is configured for that speech direction. |
| `unsupported` | The route or provider adapter isn't available in this core. |
| `bad_request` | Missing or invalid fields, such as empty audio or a bad rate. |
| `too_large` | Over a documented size, length or duration limit. |
| `unauthorized` | The provider rejected the credentials (401/403). |
| `provider_error` | The provider returned another HTTP error. |
| `unreachable` | The provider couldn't be reached. |
| `timeout` | The provider took too long. |
| `bad_response` | The provider's answer didn't match its documented shape. |
| `failed` | Anything else. |

### Speech

Cloud speech-to-text and provider voices go through the core so keys stay in core memory. Apple's on-device speech and system voices stay in the app and never use these messages.

`config.speech` holds at most two providers:

```json
{"transcribe": {"kind": "openai_compatible", "base_url": "https://api.openai.com/v1", "model": "whisper-1", "api_key": "…"},
 "synthesize": {"kind": "openai_compatible", "model": "tts-1", "voice": "alloy", "api_key": "…"}}
```

`kind` is `openai_compatible` for now; unknown kinds decode as `bad_message`. `voice` in the config is the default; `speech.synthesize.voice` overrides it for one request.

- **`speech.transcribe`** takes mono 16-bit little-endian PCM at `rate` Hz. `rate` is 8,000–48,000; the audio is at most 60 seconds and 8 MiB decoded. Missing audio or a bad rate answers `bad_request`; anything longer answers `too_large`. One `speech.transcript` is sent per `id`, with the final `text` or an `error`.
- **`speech.synthesize`** takes non-empty `text` of at most 4,096 characters. Empty text answers `bad_request`; longer text answers `too_large`. The answer is `speech.audio` with mono 16-bit PCM at the provider's `rate`, at most 8 MiB decoded, or an `error`.

Cloud providers can be tested outside a session.

## Tools

The app implements these and lists their names in `hello`. The core only calls tools the app listed.

Coordinates are global screen points, with the origin at the top-left of the main display. Targets are either an element reference from `screen.read` (`"#12"`) or `{x, y}`.

| Tool | Args | Output |
|---|---|---|
| `screen.read` | `app?`, `depth?` | Compact Accessibility text of the front window, or of `app`. See [screen frames](#screen-frames). |
| `screen.shot` | `display?`, `region?` | `{path, width, height, scale}`. A temporary file, mode 0600, deleted when the session ends. |
| `ui.press` | `target` | — |
| `ui.set_value` | `target`, `text` | — |
| `ui.focus` | `target` | — |
| `ui.click` | `target`, `button?`, `count?` | — |
| `ui.type` | `text` | — |
| `ui.keys` | `combo` (e.g. `"cmd+shift+t"`) | — |
| `ui.scroll` | `target?`, `dx`, `dy` | — |
| `ui.drag` | `from`, `to` | Drags with the real pointer; no confirmation needed |
| `ui.move` | `target` | Moves the real pointer without clicking |
| `window.list` | — | Compact text: open apps and their windows with titles, frames and state |
| `window.arrange` | `layout`, `app?`, `title?` | Moves, resizes, centres, maximizes, minimizes or full-screens a window |
| `window.focus` | `app?`, `title?` | Brings an app or one of its windows to the front |
| `app.open` | `name` or `bundle_id` | Opens the app, or brings it forward if it is already open |
| `url.open` | `url` | Opens in a running browser that can handle it, else the default browser |
| `cursor.point` | `target`, `label?` | Glides Flash's cursor there without acting |
| `draw.mark` | `id`, `kind`: `arrow`, `circle`, `box`, `highlight` or `text`; `at`, `to?`, `text?`, `style?` | — |
| `draw.text` | `text`, `at?`, `size?`, `pinned?` | Shows a text card near a target or Flash's cursor |
| `draw.edit` | `id`, `style?`, `at?`, `color?`, `sizeStep?`, `move?`, `pinned?` | — |
| `draw.erase` | `id`, `"all"` or `"that"` | — |
| `wait` | `ms` (at most 5000) or `until`: `{target}` | — |

`style` is `{size: "s"|"m"|"l"|"xl", color: <system colour name>}`. Raw values are never accepted; see [design](design.md).

For `draw.edit`, `id` (and `draw.erase`'s `id`) may be `"that"`: the app resolves it to the mark or on-screen card under the user's pointer, else the newest item. `color` is a system colour name and keeps the current size; `sizeStep` is `1` (grow) or `-1` (shrink); `move` is `left`, `right`, `up` or `down` (one step) or `pointer` (to the user's pointer); `pinned` pins (`true`) or unpins (`false`) the item. These optional fields are how the instant restyle commands reach the app without a model, and the safety gate still checks the call.

### Screen frames

`screen.read` returns compact text in this shape:

```
app "Mail" com.apple.mail
#1 window "Inbox" @0,25,1440,875
#2 button "Send" @1200,700,80,32
#3 text "Draft" @200,160,800,300
```

- **The first line is the app header:** `app "<localized name>" <bundle id>`. The name is the app's display name; the bundle id has no spaces. A result without a well-formed header has an **unknown app**.
- **Every element line carries its frame as `@x,y,w,h`**, the last token on the line. `x` and `y` are the top-left corner in global screen points (the origin is the main display's top-left); `w` and `h` are its width and height. Decimals are allowed. A line without a frame can still be targeted by `#N`, but not by point.

The safety gate uses both:

- While the latest read's app is on Settings › Control's blocked list (matched by localized name or bundle id), `ui.*`, `cursor.*` and `draw.*` are denied. Reading the screen is always allowed.
- When the latest read has no app header, those same tools ask before running, unless an [asking first](behaviour.md#asking-first) rule already asks its own question.
- A `{x, y}` point target maps to the smallest element whose frame contains the point, and gets the same rules as its `#N` reference. A point in empty space has no element's rules.

### Screen frames for live engines

`user.frame` is Gemini Live's optional low-rate screen feed. It carries `jpeg` (base64), `width` and `height` in pixels. Frames are sent at most once a second, with no side longer than 1,024 pixels and a JPEG no larger than 512 KiB. The core answers a frame outside those limits with `bad_message`, drops frames that arrive faster than once a second, and ignores frames for engines that don't take video. Text engines never need `user.frame`.

## Changing the protocol

1. Open an issue that describes the change and why it's needed.
2. In one pull request, update this page, `include/flash_core.h` if it changes, the core's message types and every app's decoder.
3. Adding an optional field or a new tool doesn't bump the version. Removing or renaming anything, or changing a meaning, bumps `protocol`.
4. Add a [decision](decisions.md) if the change affects safety, privacy or threading.
