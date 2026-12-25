# Product

## What Flash is

Flash is an assistant that uses your computer the way you would. You talk to it, or type, and it opens apps, clicks, types, edits, fills in forms, browses and draws. Its own cursor glides to each target so you can see what it's doing, and it answers out loud, on screen, or both.

It lives in the notch and feels like part of macOS. It should look and move as if Apple made it.

## Who it's for

- **People who want things done** without clicking through ten screens.
- **People learning an app**, who want to be shown where things are.
- **People who can't easily use a mouse or keyboard**, for whom voice control has to be fast and dependable.
- **Developers**, who want any model, any key, and an open codebase they can change.

## Principles

1. **Instant first.** Every millisecond Flash adds is a bug. The model's thinking time is the only delay allowed, and Flash hides as much of it as it can. See [brains](brains.md#speed).
2. **Exact before guessing.** Flash reads apps through Accessibility, by name and role. It uses screenshots only when an app exposes nothing.
3. **You can always see it, and always stop it.** Its cursor flies before it acts. Esc twice stops everything, every time.
4. **It asks first for anything that can't be undone.** Sending, deleting, paying and passwords always wait for your click.
5. **Any brain.** No route is privileged. A new provider is an adapter, not a redesign.
6. **Native, not web.** Swift, AppKit and SwiftUI, system materials, SF Pro and SF Symbols, standard springs. No web views for its own UI.
7. **No hardcoded lists.** App names, model names, voices and commands all come from the system, the provider or the tool catalog. Nothing is a hand-kept list in the source.
8. **Private by default.** Keys live in the Keychain. Nothing leaves the Mac except what goes to the brain you chose. Flash has no servers of its own and no telemetry.

## Scope

**Version 1 (macOS):**
- the notch, its own cursor, and drawing on screen;
- continuous voice sessions and typed requests;
- every brain route in [brains](brains.md);
- background and takeover control;
- native onboarding and Settings.

**Later:**
- Windows and Linux apps around the same core;
- memory of your preferences;
- routines;
- connections to other services through MCP.

## What Flash will never do

- Click security prompts, login windows or Touch ID dialogs for you. macOS doesn't allow it, and Flash shouldn't either.
- Type or store your passwords.
- Run hidden. If Flash is acting, the notch shows it and its cursor is visible.
- Sell, collect or upload your data to anyone except the brain you picked.
- Copy another product's code, look, name or text. See [CONTRIBUTING](../CONTRIBUTING.md#originality).
