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
