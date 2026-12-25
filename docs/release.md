# Release

## Versions

- **Scheme:** [Semantic Versioning](https://semver.org). `0.x` releases are previews and are marked as pre-releases on GitHub.
- **Tags:** `vX.Y.Z` on `main`. The tag is the version; there's no separate version file to edit.
- **Build number:** the workflow's run number, written into `CFBundleVersion`.

## How a release is made

1. Make sure `main` is green.
2. Create and push a tag:
   ```sh
   git tag -a v0.1.0 -m "Flash 0.1.0"
   git push origin v0.1.0
   ```
3. `.github/workflows/release.yml` then:
   - builds the core for `aarch64-apple-darwin` and `x86_64-apple-darwin` and joins them with `lipo`;
   - builds and bundles `Flash.app`;
   - **if the signing secrets are set,** signs it with the Developer ID, notarises it and staples the ticket; otherwise it ad-hoc signs it and says so in the notes;
   - zips the app with `ditto` and writes a SHA-256 checksum;
   - writes release notes from the Conventional Commits since the last tag;
   - creates a **draft** GitHub release with the zip and checksum attached.
4. A maintainer reads the draft, edits the notes, and publishes it.

If GitHub's macOS runners aren't available, `scripts/package <version>` produces the same zip and checksum locally. Upload them with `gh release create --draft`.

## Signing and entitlements

`scripts/bundle` signs every build, dev and release, with the hardened runtime and [`apps/macos/Flash.entitlements`](../apps/macos/Flash.entitlements). The file holds exactly what the code uses:

| Entitlement | Why |
|---|---|
| `com.apple.security.device.audio-input` | Voice listens through `AVAudioEngine`'s input node. Under the hardened runtime macOS refuses even to show the Microphone prompt without it ("Policy disallows prompt"), so there is no audio and no turn. |

Everything else Flash uses needs a usage string or a user grant, not an entitlement:
- **Speech Recognition:** `NSSpeechRecognitionUsageDescription` in `Info.plist`.
- **Microphone:** `NSMicrophoneUsageDescription`, alongside the entitlement.
- **Accessibility and Screen Recording:** granted by the user in System Settings; neither has an entitlement for apps outside the App Store.
- **Keychain:** generic passwords in the login keychain work without one, because Flash isn't sandboxed.

**No Apple Events.** Flash sends none: apps open through `NSWorkspace`, which goes through Launch Services, and controls are driven through Accessibility. The `kTCCServiceAppleEvents requires entitlement com.apple.security.automation.apple-events but it is missing` line that `tccd` logs at launch comes from `appleeventsd` checking every hardened-runtime app when it registers, and it appears for other apps too. So there's no `com.apple.security.automation.apple-events` entitlement and no `NSAppleEventsUsageDescription`. A tool that scripts an app with Apple Events adds both in its own pull request.

`scripts/bundle` checks the signed app has its entitlements and fails otherwise. `scripts/check` bundles `dist/Flash Dev.app` and checks its designated requirement, so CI catches a regression. To see them yourself:

```sh
codesign -d -r- --entitlements - "dist/Flash Dev.app"
```

### Designated requirements

macOS stores each permission grant (TCC) against the app's **designated requirement**, and checks the running app against it.

| Build | Signed with | Designated requirement |
|---|---|---|
| Release with the secrets | Developer ID | The default: the bundle ID plus Apple's anchor and the team's certificate. Stable across releases. |
| Release without the secrets | Ad hoc | The default for ad hoc: `cdhash H"…"`, this exact build only. |
| `scripts/dev` | Ad hoc, `FLASH_DEV_SIGNING=1` | `identifier "io.github.aaravbangsmetal.flash.dev"`, stable across rebuilds. |

An ad hoc signature has no certificate, so its implied requirement is its code hash, which changes on every build. Grants made to one dev build then fail to match the next (`tccd`: "Failed to match existing code requirement"), and Accessibility stops working after each rebuild. `codesign --requirements` can embed an explicit requirement in an ad hoc signature, and two different builds signed with `designated => identifier "…flash.dev"` both satisfy it (`codesign -v -R='identifier "io.github.aaravbangsmetal.flash.dev"'`), so `scripts/dev` names one. TCC then stores that requirement with the grant and keeps honouring it after a rebuild.

That requirement is weak on purpose: any ad hoc build with the same identifier satisfies it. That's fine for a developer's own dev bundle, but it would let any lookalike inherit a user's grants, so release builds never use it. They keep the default requirement, and a published release should be Developer ID signed.

`FLASH_SIGN_IDENTITY` still wins when it's set, including for `scripts/dev`; a real certificate gives a stable requirement by itself. Nothing in this repo creates certificates or changes a keychain.

## Signing secrets

Set these as repository secrets when signing is ready:

| Secret | What |
|---|---|
| `DEVELOPER_ID_P12` | Base64 Developer ID Application certificate |
| `DEVELOPER_ID_P12_PASSWORD` | Its password |
| `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD` | For `notarytool` |

Until they're set, every release is an unsigned pre-release. Users then need to right-click › Open the first time, and the release notes explain how.

## Release notes

Grouped by commit type:
- **Features** (`feat`)
- **Fixes** (`fix`)
- **Speed** (`perf`)
- **Other**

Breaking changes are listed first. Contributors are credited by GitHub handle.
