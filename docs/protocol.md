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
| `config` | `brain`: `{kind, model, base_url?, api_key?}`, `settings`: object | The current brain and behaviour settings. Send it again whenever they change. |
| `session.start` | — | ⌃⌥ was tapped. |
| `session.stop` | `reason`: `escape`, `timeout`, `menu` or `quit` | End everything now. |
| `user.partial` | `text` | Live, unfinished words. The core may start work early. |
| `user.final` | `text` | The user's finished turn, spoken or typed. |
| `user.interrupt` | — | The user started talking over Flash. |
| `user.audio` | `pcm16` (base64), `rate` | Live engines only: microphone audio chunks. |
| `tool.result` | `id`, `ok`, `output`, `error?` | The result of a `tool.call`. |
| `confirm.result` | `id`, `allow` | The user's answer to a `confirm`. |

`brain.kind` is one of `openai_compatible`, `anthropic`, `gemini`, `codex`, `openai_realtime` or `gemini_live`.

### Core → app

| `type` | Fields | Meaning |
|---|---|---|
| `hello` | `protocol`, `core` (version) | Handshake reply. |
| `state` | `state`: `idle`, `listening`, `thinking`, `acting` or `speaking` | Show this state. |
| `step` | `id`, `label`, `status`: `running`, `done` or `failed` | A line in the notch card. |
| `tool.call` | `id`, `name`, `args` | Do this, then reply with `tool.result`. |
| `say` | `text`, `done` | Answer text, streamed in chunks. `done` marks the last chunk. |
| `audio` | `pcm16` (base64), `rate` | Live engines only: speech to play. |
| `confirm` | `id`, `text`, `target?` | Ask the user. Reply with `confirm.result`. |
| `error` | `code`, `message` | See the codes below. `message` is for logs and never contains user content. |

Error codes: `bad_message`, `protocol_mismatch`, `no_brain`, `not_in_session`, `unknown_tool`, `brain_failed`, `brain_timeout`, `permission_missing`, `blocked_by_os`.

## Tools

The app implements these and lists their names in `hello`. The core only calls tools the app listed.

Coordinates are global screen points, with the origin at the top-left of the main display. Targets are either an element reference from `screen.read` (`"#12"`) or `{x, y}`.

| Tool | Args | Output |
|---|---|---|
| `screen.read` | `app?`, `depth?` | Compact Accessibility text of the front window, or of `app` |
| `screen.shot` | `display?`, `region?` | `{path, width, height, scale}`. A temporary file, mode 0600, deleted when the session ends. |
| `ui.press` | `target` | — |
| `ui.set_value` | `target`, `text` | — |
| `ui.focus` | `target` | — |
| `ui.click` | `target`, `button?`, `count?` | — |
| `ui.type` | `text` | — |
| `ui.keys` | `combo` (e.g. `"cmd+shift+t"`) | — |
| `ui.scroll` | `target?`, `dx`, `dy` | — |
| `ui.drag` | `from`, `to` | Takeover mode only |
| `app.open` | `name` or `bundle_id` | — |
| `url.open` | `url` | — |
| `cursor.point` | `target`, `label?` | Glides Flash's cursor there without acting |
| `draw.mark` | `id`, `kind`: `arrow`, `circle`, `box`, `highlight` or `text`; `at`, `to?`, `text?`, `style?` | — |
| `draw.edit` | `id`, `style?`, `at?` | — |
| `draw.erase` | `id` or `"all"` | — |
| `wait` | `ms` (at most 5000) or `until`: `{target}` | — |

`style` is `{size: "s"|"m"|"l"|"xl", color: <system colour name>}`. Raw values are never accepted; see [design](design.md).

## Changing the protocol

1. Open an issue that describes the change and why it's needed.
2. In one pull request, update this page, `include/flash_core.h` if it changes, the core's message types and every app's decoder.
3. Adding an optional field or a new tool doesn't bump the version. Removing or renaming anything, or changing a meaning, bumps `protocol`.
4. Add a [decision](decisions.md) if the change affects safety, privacy or threading.
