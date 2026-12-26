# Release

## Versions

- **Scheme:** [Semantic Versioning](https://semver.org). `0.x` releases are previews and are marked as pre-releases on GitHub. `1.0.0` is the first stable release: it is not a pre-release and carries no Sparkle channel.
- **Tags:** `vX.Y.Z` on `main`. The tag is the version; there's no separate version file to edit.
- **Build number:** the workflow's run number, written into `CFBundleVersion`. A local candidate uses the build argument, for example `scripts/package 1.0.0 1`.

## Architectures

Releases are **arm64 only** ([D20](decisions.md#d20-arm64-only-releases), resolves #11).

Xcode 27 deprecates the `x86_64` slice for Flash's macOS 26 deployment target, and macOS 26 is the last release for Intel Macs. `scripts/package` builds `flash-core` for `aarch64-apple-darwin` and `FlashApp` with `swift build --arch arm64`, then checks that `lipo -archs` reports only `arm64`. There is no `lipo` step and no `x86_64-apple-darwin` Rust target to install.

Sparkle's own `Sparkle.framework` is still universal; only Flash's executable and static core are arm64. `dist/appcast.xml` carries `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`, so Sparkle will not offer a release to an Intel Mac. If Intel support returns, add the slice back in `scripts/package` and `.github/workflows/release.yml` and give the appcast an `x86_64` item.

## How a release is made

1. Make sure `main` is green (`scripts/check` passes locally and CI is green).
2. Set the [signing secrets](#signing-secrets) and [Sparkle keys](#sparkle-keys) when this is a real, signed release. Without them the workflow still builds an ad-hoc candidate and says so.
3. Create and push a tag:
   ```sh
   git tag -a v1.0.0 -m "Flash 1.0.0"
   git push origin v1.0.0
   ```
4. `.github/workflows/release.yml` then:
   - runs `scripts/check`;
   - **if the signing secrets are set,** imports the Developer ID certificate into a temporary keychain;
   - writes `notes.md` with `scripts/release-notes` (plus a note when the build won't be signed);
   - runs `scripts/package <version> <run number>`, which:
     - builds the arm64 core and app and bundles `Flash.app` with `scripts/bundle`;
     - **if the Developer ID and notary secrets are set,** signs with the hardened runtime, notarises with `notarytool --wait`, staples the ticket and validates it; otherwise ad-hoc signs and prints that it did;
     - zips the app with `ditto`, writes `Flash-<version>.zip.sha256`;
     - generates `dist/appcast.xml` from the version, build number, release notes and download URL, signed with the Sparkle EdDSA key when `SPARKLE_ED_PRIVATE_KEY` is set;
   - creates a **draft** GitHub release with `Flash-<version>.zip`, its `.sha256` and `appcast.xml` attached. `0.x` and `-` tags get `--prerelease`; `1.0.0` does not.
5. A maintainer reads the draft, replaces the generated notes with the release's section in [CHANGELOG](../CHANGELOG.md), and publishes it.
6. Publishing fires the workflow's `feed` job, which downloads `appcast.xml` from that release and commits it to the `appcast` branch. That branch is the stable feed URL baked into signed builds:
   `https://raw.githubusercontent.com/<owner>/<repo>/appcast/appcast.xml`.
   Drafts never reach the feed, so nobody is offered an unpublished build. The feed keeps one item; Sparkle downloads the full zip.

If GitHub's macOS runners aren't available, `scripts/package 1.0.0 1` produces the same files in `dist/` locally (ad-hoc unless the environment in [Signing secrets](#signing-secrets) is set). Upload them with `gh release create --draft`.

## Release checklist (1.0.0)

The exact owner path to the first public release. Nothing here is done on the owner's behalf by the 1.0 readiness PR: the tag, the secrets and the publish are yours. Tracked in #87.

### 1. Before the tag

- [ ] `git fetch origin && git switch main && git pull --ff-only`, then `scripts/check` prints `check: ok` on the latest `main`; CI is green.
- [ ] Generate or load the Sparkle EdDSA key pair ([Sparkle keys](#sparkle-keys)).
- [ ] Add every value in [Signing secrets](#signing-secrets); check with `gh secret list` and `gh variable list`.
- [ ] Build and inspect the local candidate. It is the same script the workflow runs. Without `FLASH_SIGN_IDENTITY` it is ad-hoc:
  ```sh
  scripts/package 1.0.0 1
  (cd dist && shasum -a 256 -c Flash-1.0.0.zip.sha256)
  xmllint --noout dist/appcast.xml
  lipo -archs dist/Flash.app/Contents/MacOS/Flash
  defaults read "$PWD/dist/Flash.app/Contents/Info.plist" CFBundleShortVersionString
  ```
  It prints `package: signed: no (ad-hoc)` and `package: notarised: no` without the secrets. With `FLASH_SIGN_IDENTITY` and the notary values exported it prints the identity and `notarised: yes`.
- [ ] Do the live checks that need credentials or a real Mac: the [P1.7 runbook](../tests/e2e/README.md), the P2.7 live rows (#86), the P4.2 manual pass (#85), and one session on each route you can test.

### 2. Tag and draft

```sh
git tag -a v1.0.0 -m "Flash 1.0.0"
git push origin v1.0.0
gh run list --workflow release.yml --limit 1
gh run watch <run-id>
```

When the run is green it has created a **draft** release. Inspect it:

```sh
gh release view v1.0.0 --json isDraft,assets,url
gh release download v1.0.0 --pattern 'Flash-1.0.0.zip*' --dir dist
(cd dist && shasum -a 256 -c Flash-1.0.0.zip.sha256)
```

- [ ] The draft has exactly `Flash-1.0.0.zip`, `Flash-1.0.0.zip.sha256` and `appcast.xml`, and is not marked as a pre-release.
- [ ] The zip's SHA-256 matches `Flash-1.0.0.zip.sha256`. The same file is also the release asset, so a user can run `shasum -a 256 -c` next to their download.
- [ ] On the signed build, all three pass and the updater keys are present:
  ```sh
  codesign --verify --deep --strict dist/Flash.app
  spctl -a -vvv -t install dist/Flash.app
  xcrun stapler validate dist/Flash.app
  defaults read "$PWD/dist/Flash.app/Contents/Info.plist" SUFeedURL
  defaults read "$PWD/dist/Flash.app/Contents/Info.plist" SUPublicEDKey
  ```
- [ ] The draft's notes are replaced (or led) with the `v1.0.0` section from [CHANGELOG](../CHANGELOG.md).

### 3. Publish and verify the feed

- [ ] Publish the draft: `gh release edit v1.0.0 --draft=false` (or **Publish** on the release page).
- [ ] The `release: published` event runs the `feed` job. Confirm it is green: `gh run list --workflow release.yml --limit 1`.
- [ ] The feed carries the release:
  ```sh
  curl -fsSL https://raw.githubusercontent.com/aaravbangsmetal/flash/appcast/appcast.xml
  ```
  It has `sparkle:shortVersionString` `1.0.0`, no `<sparkle:channel>` (stable), `sparkle:version` equal to the workflow run number, `sparkle:hardwareRequirements` `arm64`, and an `enclosure` with `sparkle:edSignature` and `length` for a signed build.
- [ ] A previous Developer ID-signed build with the same `SUFeedURL` and `SUPublicEDKey` offers the update and installs it.
- [ ] Record the date and the published release URL in the PR, tick P2.9 and P4.3 in [phases](phases.md), and close #87.

If the tag was wrong, delete the draft and the tag (`gh release delete v1.0.0`, `git push origin :v1.0.0`), fix `main`, and tag again. Never move a published tag or replace a published zip: the appcast's signature covers that exact file.

## Checksums

`scripts/package` writes `dist/Flash-<version>.zip.sha256` with `shasum -a 256`; the file holds the digest and the bare filename. The workflow attaches both to the draft, so users can check the download:

```sh
shasum -a 256 -c Flash-1.0.0.zip.sha256
```

Run it from the folder that holds the zip and the `.sha256` file. The file is not signed: it catches corruption, not tampering. Trust in the download comes from the Developer ID signature, notarisation and Sparkle's EdDSA signature.

## Unsigned fallback

Without the signing secrets, or for a local candidate, `scripts/package` ad-hoc signs the app. The workflow still makes a draft, adds a note that the build is not signed or notarised, and attaches an appcast without `sparkle:edSignature`. That build:

- does not start Sparkle (`SUFeedURL` and `SUPublicEDKey` are absent) and its **Check for Updates…** button is disabled, so users update by downloading the next zip;
- needs **right-click › Open** on first launch, or **System Settings › Privacy & Security › Open Anyway**, because Gatekeeper does not recognise an ad-hoc signature;
- loses its Accessibility and Screen Recording grants on every new build, because an ad-hoc grant is tied to that build's code hash (see [Designated requirements](#designated-requirements)).

Only publish an unsigned build when signing is impossible, and say so in the notes. A signed, notarised build is the normal 1.0 path.

## Auto-update

Flash updates through [Sparkle](https://sparkle-project.org) 2.11.1 (D19, MIT). It is the only Swift package and lives behind the `Updates` target.

- **Startup.** `FlashApp` calls `Updater.shared.start()` once. `Updater` owns `SPUStandardUpdaterController` and starts it only when `Info.plist` has an HTTPS `SUFeedURL` and a 32-byte `SUPublicEDKey`. Local dev builds and ad-hoc releases have neither, so Sparkle never starts and nothing prompts.
- **Settings.** Settings › About has a native **Check for Updates…** button. It is disabled on builds without a configured feed and calls Sparkle's standard check otherwise.
- **Info.plist keys.** `scripts/bundle` writes these:
  - `SUEnableAutomaticChecks` `true` and `SUScheduledCheckInterval` `86400`: a background check once a day; Sparkle shows its standard alert and the user chooses when to install.
  - `SUFeedURL` from `FLASH_FEED_URL` and `SUPublicEDKey` from `FLASH_PUBLIC_ED_KEY`, when set. The release workflow sets both only for Developer ID signed builds that have both Sparkle keys.
- **Channels.** `UpdateChannelPolicy` gives `0.x` previews and pre-release versions the `beta` channel; `1.0.0` and later stable releases see only Sparkle's default channel. `scripts/package` writes the same rule into the appcast: `0.*` and `*-*` items carry `<sparkle:channel>beta</sparkle:channel>`, stable items carry none.
- **Appcast.** One RSS item per release:

  ```xml
  <item>
    <title>Flash 0.1.0</title>
    <sparkle:version>1</sparkle:version>
    <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
    <sparkle:channel>beta</sparkle:channel>
    <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
    <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
    <description><![CDATA[<h3>Features</h3>…]]></description>
    <enclosure url="https://github.com/…/releases/download/v0.1.0/Flash-0.1.0.zip"
               sparkle:edSignature="…" length="1234567" type="application/octet-stream"/>
  </item>
  ```

  `sparkle:version` is `CFBundleVersion` (the run number), `sparkle:shortVersionString` is the tag's version, and the description is the release notes turned into simple HTML.
- **Signatures.** Sparkle verifies the enclosure's EdDSA signature with the app's `SUPublicEDKey` before extracting an update, and checks that the downloaded app is signed by the same team as the running app. That is why the updater is enabled only in Developer ID signed builds. The pure `Updates` code checks the key and signature shapes and verifies Ed25519 signatures with CryptoKit (`UpdateSignature`); `UpdaterChecks` covers a real keypair, tampered data, the wrong key and malformed values. The appcast's `edSignature` and `length` come from Sparkle's `sign_update`, which ships in the package's binary artifact (`.build/artifacts/sparkle/Sparkle/bin`).
- **Not run live.** A live update needs a published release, a Developer ID signed host app and its notarised zip behind the `appcast` branch. It has not been run here; `scripts/package` with the secrets set and a published release will be the first live test.

## Sparkle keys

Generate one EdDSA key pair with Sparkle's tool (it keeps the private key in your login Keychain):

```sh
swift package --package-path apps/macos resolve
apps/macos/.build/artifacts/sparkle/Sparkle/bin/generate_keys
# prints the public key; copy it into SPARKLE_PUBLIC_ED_KEY below
apps/macos/.build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle-private-key
# export the private key for the repository secret, then delete the file
```

Never commit the private key, put it in the app bundle or log it. The public key isn't secret.

## Signing secrets

Set these in the repository's Settings › Secrets and variables:

| Name | Kind | What |
|---|---|---|
| `DEVELOPER_ID_P12` | secret | Base64 Developer ID Application certificate (`.p12`) |
| `DEVELOPER_ID_P12_PASSWORD` | secret | Its password |
| `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD` | secrets | For `notarytool` |
| `SPARKLE_PUBLIC_ED_KEY` | **variable** | Public EdDSA key; written to `SUPublicEDKey` |
| `SPARKLE_ED_PRIVATE_KEY` | secret | Contents of the `generate_keys -x` file; signs the appcast's zip |

Until the signing secrets are set, every release is ad-hoc signed and not notarised, has no `SUFeedURL`/`SUPublicEDKey`, carries an unsigned appcast and says so in its notes. Users then need to right-click › Open the first time. The package log states `signed: no (ad-hoc)` and `notarised: no`; with secrets it prints the identity and `notarised: yes`.

For a local run, set the same values in the environment: `FLASH_SIGN_IDENTITY` (the identity name, not the p12), `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD`, `SPARKLE_ED_PRIVATE_KEY` (the key text) or `FLASH_ED_KEY_FILE` (a path to it), `FLASH_FEED_URL`, `FLASH_PUBLIC_ED_KEY`. `FLASH_RELEASE_NOTES` embeds notes in the appcast, and `FLASH_DOWNLOAD_URL_BASE` overrides the zip URL prefix.

## Signing and entitlements

`scripts/bundle` signs every build, dev and release, with the hardened runtime and [`apps/macos/Flash.entitlements`](../apps/macos/Flash.entitlements). The file holds exactly what the code uses:

| Entitlement | Why |
|---|---|
| `com.apple.security.device.audio-input` | Voice listens through `AVAudioEngine`'s input node. Under the hardened runtime macOS refuses even to show the Microphone prompt without it ("Policy disallows prompt"), so there is no audio and no turn. |

`scripts/bundle` also embeds `Sparkle.framework` in `Contents/Frameworks`, adds `@executable_path/../Frameworks` to the app's rpath (and removes the build directory SwiftPM records), and signs Sparkle's `Autoupdate`, `Updater.app`, `Downloader.xpc`, `Installer.xpc` and the framework before the app, so the app's seal covers them. Flash isn't sandboxed, so Sparkle needs no entitlement of its own.

Everything else Flash uses needs a usage string or a user grant, not an entitlement:
- **Speech Recognition:** `NSSpeechRecognitionUsageDescription` in `Info.plist`.
- **Microphone:** `NSMicrophoneUsageDescription`, alongside the entitlement.
- **Accessibility and Screen Recording:** granted by the user in System Settings; neither has an entitlement for apps outside the App Store.
- **Keychain:** generic passwords in the login keychain work without one, because Flash isn't sandboxed.

**No Apple Events.** Flash sends none: apps open through `NSWorkspace`, which goes through Launch Services, and controls are driven through Accessibility. The `kTCCServiceAppleEvents requires entitlement com.apple.security.automation.apple-events but it is missing` line that `tccd` logs at launch comes from `appleeventsd` checking every hardened-runtime app when it registers, and it appears for other apps too. So there's no `com.apple.security.automation.apple-events` entitlement and no `NSAppleEventsUsageDescription`. A tool that scripts an app with Apple Events adds both in its own pull request.

`scripts/bundle` checks the signed app has its entitlements and fails otherwise. `scripts/check` bundles `dist/Flash Dev.app` and checks its designated requirement, so CI catches a regression. To see them yourself:

```sh
codesign -d -r- --entitlements - "dist/Flash Dev.app"
codesign --verify --deep --strict "dist/Flash.app"
```

### Designated requirements

macOS stores each permission grant (TCC) against the app's **designated requirement**, and checks the running app against it.

| Build | Signed with | Designated requirement |
|---|---|---|
| Release with the secrets | Developer ID | The default: the bundle ID plus Apple's anchor and the team's certificate. Stable across releases, and the same team lets Sparkle install its updates. |
| Release without the secrets | Ad hoc | The default for ad hoc: `cdhash H"…"`, this exact build only. |
| `scripts/dev` | Ad hoc, `FLASH_DEV_SIGNING=1` | `identifier "io.github.aaravbangsmetal.flash.dev"`, stable across rebuilds. |

An ad hoc signature has no certificate, so its implied requirement is its code hash, which changes on every build. Grants made to one dev build then fail to match the next (`tccd`: "Failed to match existing code requirement"), and Accessibility stops working after each rebuild. `codesign --requirements` can embed an explicit requirement in an ad hoc signature, and two different builds signed with `designated => identifier "…flash.dev"` both satisfy it (`codesign -v -R='identifier "io.github.aaravbangsmetal.flash.dev"'`), so `scripts/dev` names one. TCC then stores that requirement with the grant and keeps honouring it after a rebuild.

That requirement is weak on purpose: any ad hoc build with the same identifier satisfies it. That's fine for a developer's own dev bundle, but it would let any lookalike inherit a user's grants, so release builds never use it. They keep the default requirement, and a published release should be Developer ID signed.

`FLASH_SIGN_IDENTITY` still wins when it's set, including for `scripts/dev`; a real certificate gives a stable requirement by itself. Nothing in this repo creates certificates or changes a keychain.

## Release notes

Grouped by commit type:
- **Features** (`feat`)
- **Fixes** (`fix`)
- **Speed** (`perf`)
- **Other**

Breaking changes are listed first. Contributors are credited by GitHub handle. The same notes are embedded in the appcast item, so Sparkle shows them in its update alert.

For a tagged release the workflow builds the notes with `scripts/release-notes <previous> <tag>`; for the first release, `previous` is empty and the range is everything up to the tag. The script only groups the types above, so it drops any other prefix (for example `security:`); check the draft covers every change (#88 tracks the fix).

[CHANGELOG](../CHANGELOG.md) holds the hand-written notes for `v1.0.0`: features, fixes, speed, breaking changes and known limits. The workflow does not read it; paste the `v1.0.0` section over the generated notes in the draft before publishing.
