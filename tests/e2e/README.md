# P1.7 live runbook

The owner's run on a real Mac. It checks the whole loop — ⌃⌥ → voice → core →
tools → notch, cursor and voice — with three tasks, and records how long each
takes in [docs/evidence.md](../../docs/evidence.md).

The automated `integration.scripted-run` check in `flash-app-test` covers the
same core flow with fake tools and a scripted engine. It never opens the mic,
posts input or launches the app. This page is the only place the live run
happens.

## What you need

- A Mac on macOS 26 or later, with a microphone and speakers (or headphones).
- Xcode 26 or later and the Rust toolchain from `rust-toolchain.toml`.
- A brain: an API key for one of the providers, or the base URL of a local
  OpenAI-compatible server. The key is stored in the Keychain.
- A quiet room. Speech recognition downloads its language asset the first time
  a session listens, so do one warm-up session before timing anything.

## 1. Build and launch

```sh
scripts/dev
```

This builds the core (debug) and the app, bundles `dist/Flash Dev.app` and
launches it. On a first launch the welcome window opens. You can also reach
everything from the sparkles in the menu bar: **Start Session** and
**Settings…**.

The dev app is signed ad hoc with a fixed designated requirement
(`identifier "io.github.aaravbangsmetal.flash.dev"`) and the microphone
entitlement, so a grant made to one build still applies after a rebuild. See
[release › signing and entitlements](../../docs/release.md#signing-and-entitlements).
Check a build with:

```sh
codesign -d -r- --entitlements - "dist/Flash Dev.app"
```

It must print `designated => identifier "io.github.aaravbangsmetal.flash.dev"`
and `com.apple.security.device.audio-input`.

## 2. Grant the permissions

**Once, on a Mac that ran a dev build from before #36:** those builds were
signed with a requirement that matched only that one build, so their grants
no longer match and macOS may show Flash Dev as allowed while refusing it.
Clear them once, before launching the new build:

1. Quit Flash Dev if it is running (menu bar sparkles › Quit Flash).
2. Run `tccutil reset All io.github.aaravbangsmetal.flash.dev`. This resets
   only Flash Dev's own decisions.
3. If Flash Dev is still listed in System Settings › Privacy & Security ›
   Accessibility (or Screen & System Audio Recording), select it and click
   **−** to remove it.
4. Run `scripts/dev`, then grant each permission once as below. Later
   rebuilds keep them.

When a session starts, Flash asks for what it is missing in this order:
Microphone, then Speech Recognition (both prompt in place), then
Accessibility, which shows macOS's alert with a button to System Settings. A
missing permission is named in the notch, and the session carries on by itself
within a second of the grant, without a relaunch: the ⌃⌥ and Esc Esc monitors
reinstall themselves the moment Accessibility is granted.

Onboarding's permissions step or **Settings › Permissions** lists four rows:

| Permission | Why the run needs it |
|---|---|
| Accessibility | Read the screen (`screen.read`) and press or set controls. |
| Screen Recording | Only if a task falls back to a screenshot. Not needed for the three tasks below, but grant it so the row is green. |
| Microphone | Hear the request when a session starts. |
| Speech Recognition | Turn speech into text on this Mac. |

Grant each one in System Settings when the row asks. A row turns green by
itself the moment the permission is granted; there is no reload button.

## 3. Pick a brain

In **Settings › Brains**, pick the provider, add the key (or the local base URL
and no key), press **Test connection**, and pick a fast model from the list.
The route and model you pick go in the evidence table.

## 4. How to time

Time from the **last word of your request** to the moment the task is visibly
done, in seconds.

1. Record the screen at 60 fps with QuickTime Player (File › New Screen
   Recording) or with macOS's screenshot toolbar (⌘⇧5 › Record Entire Screen).
2. Run the task while recording.
3. In the recording, step to the frame where your request ends and note the
   time; then step to the frame where the task is done and note the time. The
   difference is the task's time. At 60 fps, frames ÷ 60 = seconds.
4. One warm-up run per task is not timed. Put the timed run in the table; if
   you repeat it, put the median and say so under Method.

For every task: tap **⌃⌥** to start a session, wait for the notch to open and
the orange microphone dot to appear, then speak. Tap **⌃⌥** again to mute and
unmute, **Esc Esc** (or the card's **Stop** button) to end the session.

## 5. The three tasks

### Task 1 — open an app

1. Quit the app you will open (pick any installed app that is not running, for
   example TextEdit or Calculator) so the opening is visible.
2. Tap ⌃⌥ and say **"open TextEdit"** (or whichever app you chose).
3. Done when: the app's window comes to the front.
4. Time from the end of "TextEdit" to the window being frontmost.

This request should run without the model (the catalog's instant rule for
`app.open`). If it takes a model round trip, note that in Method.

### Task 2 — write text into a document

1. Open Notes and create a new note (or open a blank TextEdit document). Click
   in the body so the text caret is blinking there.
2. Tap ⌃⌥ and say **"write hello"**.
3. Done when: `hello` appears in the document.
4. Time from the end of "hello" to the text appearing.

If the model asks to confirm the step in the notch card, that is the safety
gate; Allow (⌘↩) and note it. Writing text into a plain text area should not
ask.

### Task 3 — point at a button

1. Open a window with a clearly labelled, visible button — for example a
   Finder window's toolbar, or Notes' **New Note** button. Keep the button
   where you can see it.
2. Tap ⌃⌥ and say **"point at the New Note button"** (name the button you can
   see).
3. Done when: Flash's cursor — a small accent-coloured arrow with a label
   capsule — has arrived at the button. It should not click it.
4. Time from the end of the button's name to the cursor arriving.

If Flash says it cannot find the target, make sure the window is frontmost and
the button's label is visible, then try again.

## 6. Record the results

Fill in the table in [docs/evidence.md](../../docs/evidence.md). Each row needs:

- the date;
- the short commit (`git rev-parse --short HEAD`);
- the Mac model (`sysctl -n hw.model`);
- the macOS version (`sw_vers -productVersion`);
- the route and model from Settings › Brains;
- the task and its time in seconds;
- the method (screen recording at 60 fps, one run or the median of N).

Never include keys, what was on screen, or the words you said in the table or
in an issue. Numbers and IDs only.

## 7. If something fails

- **Tapping ⌃⌥ does nothing:** check that Accessibility is green. ⌃⌥ is seen
  through a global key monitor, which macOS only feeds when Flash is trusted
  for Accessibility. If it is green but ⌃⌥ still does nothing, do the one-time
  reset in step 2. **Start Session** in the menu bar works without it.
- **The notch opens but no text arrives:** check the microphone input in
  System Settings › Sound and the Speech Recognition permission.
- **Flash says to connect a model:** finish Settings › Brains, then start a new
  session. Instant requests like "open Notes" still work without a model.
- **A step fails:** the notch card marks it failed. The session keeps going;
  **Esc Esc** ends it.
- **Read Flash's log.** The app logs states, permission status, error codes and
  timings, never your words, the screen, model replies or keys:

  ```sh
  /usr/bin/log show --last 10m --info --debug --style compact \
    --predicate 'subsystem == "io.github.aaravbangsmetal.flash.dev"'
  ```

  Use `/usr/bin/log`, because zsh has a `log` builtin. To watch live, use
  `/usr/bin/log stream --level debug --style compact` with the same
  `--predicate`. Categories: `app`, `session`,
  `permissions`, `voice`, `speech`, `core`, `tools`. A healthy turn shows
  `listening ms=…`, `turn ended by=pause peak_dbfs=…`, `user.final sent`, then
  `state` lines with `since_final_ms`. Failures carry a `code=`, such as
  `listening failed code=microphone_denied`.
- **macOS refused a permission:** `/usr/bin/log show --last 10m --predicate
  'process == "tccd"' | grep flash.dev` shows why. A line about
  `kTCCServiceAppleEvents` at launch is expected and harmless: Flash sends no
  Apple Events.
- Open an issue with the date, commit, task, what the notch showed, and any
  error code. Not the screen contents or your words.

When the three rows are filled in, tick **P1.7** in [docs/phases.md](../../docs/phases.md)
in a pull request. Until then P1.7 stays unchecked.

## The automated half

```sh
swift run --package-path apps/macos flash-app-test
```

`integration.scripted-run` drives the real `CoreClient` against the core's
deterministic scripted engine (`FLASH_CORE_SCRIPTED=open_notes_and_write_hello`,
set by the check) with fake tool handlers. It proves the event order
`state → step → tool.call → result → say` for "open Notes and write hello"
without a mic, a key, a network or live input.
`integration.scripted-tool-failure` checks a failed `ui.set_value` marks its
step failed while the turn still ends with the answer.
`integration.element-point` runs `screen.read` on a fixture Accessibility tree,
then `cursor.point` through the real overlay presenter, which covers the
"point at a button" task's app-side path.
`integration.runbook` runs all three tasks above plus "open Notes and write
hello" in one session, against the core's `runbook` script
(`FLASH_CORE_SCRIPTED=runbook`, debug builds only). The app's real tools run
`screen.read` on a fixture tree, `ui.type` into a recording input poster and
`cursor.point` into the real overlay presenter; only `app.open` and
`ui.set_value` are fakes. It checks each turn's event order, the arguments,
the typed text, where the cursor lands, and that the session ends idle.
Run these before the live run so a failure there can't be blamed on the Mac.

## Speed harness

`scripts/speed` is the repeatable P2.7 speed run: fixture and local timings for
every route (session start → first `tool.call` → done, instant matcher,
streaming parse), plus `scripts/speed live <route>` for one real-provider row.
It links the core directly and never launches the app, opens the mic or posts
input. See [speed/README.md](speed/README.md) and the measured results in
[docs/evidence.md](../../docs/evidence.md#p27-speed-run).
