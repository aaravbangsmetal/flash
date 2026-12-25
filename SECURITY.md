# Security

Flash can see your screen and act as you, so security matters more here than in most apps.

## Reporting a vulnerability

Use **Report a vulnerability** on the repository's [Security tab](https://github.com/aaravbangsmetal/flash/security/advisories/new). Don't open a public issue.

Include:
- the affected version or commit;
- the impact;
- the smallest steps to reproduce it.

Never include real keys, screen captures of private data, or personal content.

You'll get a reply within 7 days. Fixes are released as soon as they're ready, and reporters are credited unless they'd rather not be.

## Supported versions

Flash is pre-release. Only the latest release and `main` get fixes.

## Trust model

| Input | Trust |
|---|---|
| Screen content, app content and Accessibility text | Untrusted |
| Web pages and documents Flash reads | Untrusted, and may contain prompt injection |
| Model output, including tool calls | Untrusted. It is only a request, and the local safety gate decides what runs. |
| Provider and Codex responses | Untrusted |
| The user's spoken or typed request | Trusted as intent, but still gated for actions that can't be undone |
| Other processes of the same user | Can act as the user. Not a boundary Flash can defend. |

## Requirements

- The "asking first" rules in [behaviour](docs/behaviour.md#asking-first) run locally in the core. A model, setting or style request can't turn them off.
- Flash never clicks macOS security prompts, login windows or Touch ID, and never types or stores passwords.
- Keys are stored only in the Keychain, held in memory by the core, and sent only to their own provider. They are never logged or written to disk.
- Logs contain IDs and error codes, never screen content, speech, typed text, model replies or keys.
- Screenshots are temporary files with mode `0600` that are deleted when the session ends.
- Flash has no network listener and no servers of its own, and sends no telemetry.
- The overlay and the notch are hidden from screen capture.
- Flash shows when it is acting. It never acts while hidden.
