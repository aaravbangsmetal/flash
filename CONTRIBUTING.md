# Contributing to Flash

Thanks for helping. Flash is built in the open, and anyone can open an issue or a pull request. There's no sign-up or approval step.

## Ways to help

- **Take a task.** Every unchecked task in [phases](docs/phases.md) is open. Look for [`good first issue`](https://github.com/aaravbangsmetal/flash/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22) and [`help wanted`](https://github.com/aaravbangsmetal/flash/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22).
- **Report a bug** with the bug template. Search first; if it's already reported, add a 👍 instead of a comment.
- **Suggest a feature** with the feature template, or start a [discussion](https://github.com/aaravbangsmetal/flash/discussions) if it's still a rough idea.
- **Ask a question** in [Discussions › Q&A](https://github.com/aaravbangsmetal/flash/discussions/categories/q-a).
- **Found a security problem?** Don't open an issue. Follow [SECURITY](SECURITY.md).

## Making a change

1. **Claim it.** Comment on the issue, or open one if it doesn't exist. If someone else has claimed it, pick another. A claim with no activity for 7 days lapses.
2. **Branch** from `main`, in your fork or here if you have access. Name it as in [names](#names).
3. **Open a draft PR early**, so others can see the work is taken.
4. **Build it**, following [AGENTS.md](AGENTS.md) and the docs for your area.
5. **Run `scripts/check`** once Phase 0 has added it, and fill in the [PR template](.github/pull_request_template.md), including what you ran.
6. **Mark it ready.** For your first PR, a maintainer approves CI to run. After that it runs on its own.
7. **A maintainer reviews it** and squash-merges it when it's green and every thread is resolved.

## A change is ready when

- It does what the issue or task asked, and no more.
- Tests cover success, failure and edge cases. Bug fixes include a test that fails without the fix.
- `scripts/check` passes.
- Docs changed in the same PR where behaviour changed.
- UI changes include light and dark captures at 2× and a recording for motion. See [design](docs/design.md).
- Speed claims include before and after numbers, the Mac model, and the method.

## Shared contracts

These need agreement on an issue first, and their own PR:
- `docs/protocol.md` and `include/flash_core.h`;
- build files (`Cargo.toml`, `apps/macos/Package.swift`);
- `.github/` and `scripts/check`;
- new dependencies, which also need an entry in [decisions](docs/decisions.md).

## Coding agents

Agents are welcome, and the person who opens the PR is its author.
- Point your agent at [AGENTS.md](AGENTS.md).
- Read the whole diff before opening the PR, and be ready to explain it.
- Name the agent and model in the PR template.
- One agent, one task, one PR.

## Names

Use [Conventional Commits](https://www.conventionalcommits.org): `type(scope): summary`, lowercase and imperative, with no full stop.

**Types:**

| Type | For |
|---|---|
| `feat` | New behaviour |
| `fix` | Bug fixes |
| `perf` | Speed |
| `refactor` | Restructuring with no behaviour change |
| `test` | Tests only |
| `docs` | Documentation only |
| `build` | Build files and dependencies |
| `ci` | CI configuration |
| `chore` | Anything else |

**Scopes:** `core`, `protocol`, `engine`, `tools`, `notch`, `cursor`, `voice`, `session`, `settings`, `onboarding`, `design`, `windows`, `linux`, `release`, `ci`.

- **Branch:** `<type>/<task-or-issue>-<slug>`, e.g. `feat/p1.1-notch-states` or `fix/issue-42-esc-timing`.
- **PR title** (it becomes the squash commit): e.g. `feat(notch): expand into the step card (P1.1)`.
- **Breaking change:** add `!` after the type, plus a `BREAKING CHANGE:` footer.

## Originality

Learning from how other products behave is fine. Copying them is not.

- Write code from our docs, Apple's and other platforms' documentation, and public library APIs.
- Don't paste or translate source from another assistant or computer-use app, even if its license allows it.
- Don't copy another product's names, icons, cursor, sounds, layouts or wording.
- Don't describe Flash as a clone or version of another product.
- Disclose the source and license of any third-party material you include.

By contributing, you agree that your contribution is licensed under the [MIT license](LICENSE).
