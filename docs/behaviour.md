# Behaviour

This page is the source of truth for how Flash behaves. If the code and this page disagree, one of them is a bug. Change this page in the same pull request as the behaviour.

## Sessions

A session is one conversation. Flash only listens or acts during one.

| Event | What happens |
|---|---|
| **Tap ⌃⌥** (press both, release both, no other key) | A session starts. The notch opens, the mic turns on, and Flash's cursor appears next to yours. |
| **Talk** | Flash listens with its live level bars. When you pause, Flash takes its turn. |
| **Type** | Choose **Type to Flash** from the menu bar while a session is open. Typing then goes to Flash instead of the app: your words appear in the notch, and Return sends them as your turn and returns the keyboard to the app. Otherwise typing always goes to the app you are using. |
| **Talk while Flash is talking** | Flash stops speaking straight away and listens. Its current step finishes, and steps that haven't started yet are dropped. |
| **Esc, then Esc again within 0.5 s** | Everything stops: speech, the current step, the model's request and the mic. The notch closes. |
| **5 minutes without speech** (configurable, or off) | The session ends as if you pressed Esc twice. |
| **Tap ⌃⌥ during a session** | The mic mutes or unmutes. The session keeps going. |

- A single Esc always goes to the app you're using. Only a double Esc is Flash's.
- Your normal ⌃⌥ shortcuts keep working, because they always include a third key.
- macOS shows its orange microphone dot whenever the mic is on. Flash never tries to hide it.
- With a live engine (`openai_realtime` or `gemini_live`), your microphone audio streams to Flash's core for the whole session instead of being transcribed on this Mac, and Flash's spoken audio comes back through the same voice engine used for spoken answers. Muting still stops the microphone. If Settings › Voice turns on screen frames, Gemini Live also receives a low-rate, downscaled frame of the main display while the session is open.
- With cloud speech in Settings › Voice, the microphone records each turn on this Mac and sends it once to your speech provider through Flash's core. A failed request shows a one-line error naming the provider's error code, never your words or key.
- The menu bar item also starts a session, mutes or unmutes the mic, and stops a session, so those controls work without the ⌃⌥ shortcut.

## States

The notch always shows exactly one state:

| State | Meaning | Notch |
|---|---|---|
| `idle` | No session | The notch only, nothing added |
| `listening` | Waiting for you | Slightly wider, live voice level |
| `thinking` | Waiting for the brain | Slightly wider, with a progress indicator |
| `acting` | Running steps | Slightly wider, with a progress indicator |
| `speaking` | Answering | Slightly wider, with the voice level of its own speech |

## Answers

The notch is a live status surface only: it never shows a request, steps, an answer or a question. Answers are spoken. Flash writes or draws on screen when you ask it to show something (for example "show me where the button is" or "write that on the screen"), or when a short on-screen note makes the result clearer. `draw.text` shows a text card; `draw.mark` draws arrows, circles, boxes, highlights and text. Settings › Look › **Answer with** still controls whether an unspoken answer is announced by VoiceOver.

You can restyle anything Flash has put on screen (marks and on-screen text cards) by asking: "bigger", "smaller", "make it red" (any system colour), "move that", "move that left", "close that", "pin that" or "unpin that". "That" means whatever is under your pointer, or else the newest item. "Move that" moves it to the pointer; "move that left" (and right, up, down) moves it by one step. These requests run instantly, without the model, and still pass the safety gate.

When the Accessibility text of the screen is empty or names only a window (a canvas, or an app that exposes nothing), Flash asks for one screenshot with `screen.shot` and sends it to a vision-capable model. The screenshot is untrusted like screen text, goes through the same gate, and is never logged. OpenAI Realtime receives the screenshot as an image input; Codex doesn't take screenshots this way.

## Control modes

| Mode | How Flash acts | Your mouse |
|---|---|---|
| **Background** (default) | Presses buttons and sets text through Accessibility. Falls back to clicking and typing only when it must, and puts your pointer back afterwards. | Stays yours |
| **Takeover** | Moves the real pointer, for drawing, dragging, canvas apps and games. | Flash's. Moving the mouse, clicking or pressing a key stops the run. |

Flash moves the real pointer itself when a step needs it (moving, clicking, dragging, scrolling) without asking; the asking-first list below is what always asks.

- **Background** never watches your input: clicks and scrolls move the pointer only for the action and put it back where it was. Flash's own clicks and typing are tagged as synthetic so nothing mistakes them for yours.
- **Takeover** is a run where Flash owns the pointer: Settings › Control set to Takeover, or a step using a pointer tool such as `ui.drag` or `ui.move`. `ui.drag` presses at the start target, drags through intermediate steps and releases at the end target; the pointer stays there. `ui.move` moves the real pointer without clicking.
- While a takeover run is acting, the app watches for real user input: pointer movement, a mouse button down, or any key down. The first one ends the session with `session.stop` reason `user`, stopping the pointer action, voice and overlays together. Flash's own synthetic drag, click and key events carry a marker and never stop the run themselves. Flash uses ordinary event monitors, never an event tap, so it never swallows your input.
- Leaving acting or stopping the session ends the takeover watch immediately.

## Windows and apps

Flash can list the open apps and windows (`window.list`), bring an existing app or window to the front (`window.focus`), and move, resize, centre, maximize, minimize or full-screen a window (`window.arrange`). When you mention your browser or an app that is already open, it uses that window instead of opening another. Opening a link uses a browser that is already open and can handle it, else the default browser.

## Asking first

Some steps always wait for your answer, whoever asked for them and whatever the settings say:

- sending a message, email or post;
- deleting files, or emptying the Trash;
- buying, paying, or confirming an order;
- any password, passkey or payment field;
- quitting an app that has unsaved changes;
- running a shell command.

The confirmation appears at the target or next to Flash's cursor, with **Allow** (⌘↩) and **Deny** (Esc). It never appears in the notch. It always shows at full size and full opacity, and neither the model nor a style request can change that. The rules that decide this run locally in the core, never in the model.

Settings › Control lets you add apps Flash must never touch. It can't remove the list above.

## When something goes wrong

- **No brain is set up:** Flash says so in one line and opens Settings › Brains. Instant commands still work.
- **A permission is missing:** Flash names the permission and offers to open the right System Settings page.
- **The brain fails or times out:** the step is marked failed, Flash says why in one line, and the session keeps going.
- **The target can't be found:** Flash says what it looked for, and doesn't click a guess.
- **macOS blocks an action** (security prompts, Secure Input): Flash asks you to do that step yourself, and carries on once you have.

## Accessibility

- **VoiceOver** reads every notch state, step, answer and question, the cursor label, marks and on-screen text, and every onboarding and Settings control. Decorative symbols are hidden. State changes, steps, confirmations, notices and answers that aren't spoken aloud are announced.
- **Keyboard and voice alone:** the menu bar item starts, mutes and stops a session, onboarding continues with Return and skips with Esc, and Confirm is Allow (⌘↩) or Deny (Esc).
- **Display settings:** Reduce Motion swaps springs and flights for fades, Increase Contrast strengthens text and outlines, Reduce Transparency uses opaque surfaces, and text uses system text styles. No status is shown by colour alone.

## First launch

1. The welcome window opens, and the notch animates once to show where Flash lives.
2. Each permission is a row: Accessibility, Screen Recording, Microphone and Speech Recognition. A row turns green by itself the moment you grant it.
3. Pick a brain and add a key or sign in. Flash tests it straight away and lists the models the provider offers.
4. Try it: "Tap ⌃⌥ and say *open Notes and write hello*."

The window can be skipped, and Settings has everything in it.
