# Homebrew distribution

Use [TechSupportz/homebrew-tap](https://github.com/TechSupportz/homebrew-tap),
with `Casks/smpl-menubar.rb` copied from the release output. The template in
`packaging/smpl-menubar.rb.in` is a draft, not an installable cask: the release
script fills in a real version and SHA-256. Homebrew's macOS 27 name is
`:golden_gate`. Homebrew uses the ZIP; direct installs use the signed, notarized DMG.

## Why this route

A cask installs the prebuilt .app into /Applications. A source formula would
require a compatible Xcode toolchain and custom bundle installation/signing;
keep source builds available through build.sh instead.

Start in a personal tap. Official Homebrew submissions normally need a repository
at least 30 days old and 30 forks / 30 watchers / 75 stars; owner self-submissions
normally need 90 forks / 90 watchers / 225 stars (any one threshold). Exceptions
are discretionary. See the [acceptance policy](https://docs.brew.sh/Package-Acceptance-Policy).

Homebrew quarantines cask downloads by default. Developer ID Application signing
plus notarization and stapling is the supported public route; Full Disk Access
still needs the user's approval. Development/Distribution certificates do not
replace Developer ID for this purpose. Developer ID alone does not satisfy the
modern notarization requirement. See [Apple's distribution guidance](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

Unsigned builds do not identify a trusted developer, and native Apple Silicon
code needs at least an ad-hoc signature. Ad-hoc signing supplies code integrity,
not developer identity or notarization; permission grants may need renewal across
updates. These builds can be blocked under quarantine. Users who trust them may
need System Settings → Privacy & Security → Open Anyway, where macOS permits it.
Do not remove quarantine in the cask or recommend disabling Gatekeeper. Official
macOS casks must pass Gatekeeper; a personal tap does not bypass it. See the
[Homebrew FAQ](https://docs.brew.sh/FAQ) and [Apple's override instructions](https://support.apple.com/en-gb/102445).

## One-time signing setup

Create a **Developer ID Application** certificate in the Apple developer account
and install it with its private key in the build Mac's keychain. Apple Development
and Apple Distribution are not substitutes for direct public distribution.
A full Xcode installation supporting the macOS 27 SDK and Icon Composer assets is
required; select it with `xcode-select`. The pipeline builds both arm64 and x86_64.

Store notarization credentials locally (not in Git):

```sh
xcrun notarytool store-credentials smpl-notary \
  --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
```

Enter an app-specific password when prompted. Alternatively, configure a
notarytool keychain profile using an App Store Connect API key. Do not put private
keys, exported certificates or passwords in this repository.

## Build and verify

```sh
SIGN_ID='Developer ID Application: Your Name (TEAMID)' \
NOTARY_PROFILE=smpl-notary ./scripts/release.sh 1.0.0 1
```

The script builds in an isolated temporary directory, creates a universal bundle,
sets its version, compiles its icon, signs with hardened runtime and secure
timestamp, submits it to Apple, checks acceptance, staples the ticket, checks
Gatekeeper, and generates the final ZIP, drag-to-Applications DMG, SHA256SUMS and cask in `dist/1.0.0/`.
It does not touch /Applications or run the app. Output directories must be new;
choose a new version/build or move a failed output aside before retrying.

Without SIGN_ID / NOTARY_PROFILE it produces an ad-hoc-signed **preview only**.
Developer ID without NOTARY_PROFILE is also a preview, not a supported release.

Before publishing, extract the final ZIP on a clean macOS 27 machine, verify
`codesign --verify --deep --strict`, `xcrun stapler validate`, and
`spctl --assess --type execute --verbose=2`, then install in /Applications, launch,
grant Full Disk Access, arrange/hide/restore icons, quit and relaunch. Save the
command output and a screen recording as release QA evidence. Repeat on Intel
hardware if available; a universal Mach-O check alone does not prove Intel runtime
behavior. Never zap real settings merely to test packaging.

## Publish from this Mac

GitHub Actions supports macOS runners, but a hosted runner would also need an
Xcode/macOS SDK compatible with this project, an imported signing private key,
and notarization credentials. Local publishing keeps those in your Keychain.

Install the GitHub CLI (`brew install gh`) and sign in with `gh auth login` once.
First set the version the app shows:

```sh
./scripts/publish.sh bump        # next patch after the latest GitHub release
./scripts/publish.sh bump 1.1.0  # or a specific, newer version
```

This writes it to `Resources/Info.plist`, which the Arrange window reads.
After reviewing, committing and pushing the intended changes (including that bump), run:

```sh
SIGN_ID='Developer ID Application: Nitish Thiyagarajan (Q5UAL6TUVS)' \
  ./scripts/publish.sh draft 1.0.1
```

Optional third argument is a positive build number (default 1).
`NOTARY_PROFILE` defaults to `smpl-notary`. This command requires a clean checkout and
`Resources/Info.plist` set to VERSION (newer than the latest release), checks that HEAD is on GitHub, refuses existing releases/tags/output directories,
builds and notarizes from source, rechecks the archived bundle, records the source
commit and checksums, then uploads the ZIP, DMG, SHA256SUMS and generated cask to a
**draft** release targeting that exact commit. Release notes are generated by
GitHub; edit them in the draft and smoke-test the app before continuing.

```sh
./scripts/publish.sh publish 1.0.1
```

This verifies the recorded candidate, draft target, any existing remote tag,
and downloaded asset hashes, then checks the downloaded app's signature,
notarization ticket and Gatekeeper acceptance before publishing. GitHub creates
the version tag at the draft target as part of its release flow if absent. The
script never creates commits, pushes branches, moves tags or overwrites assets.
Publishing the release triggers the tap update below.

Keep `dist/VERSION/`, including `publish-manifest.json`, between the two commands.
Published v1.0.0 was extended with a DMG made from its exact published ZIP app;
its original assets, provenance manifest, tag and Homebrew checksum remain unchanged.
The additive DMG has separate DMG-SHA256SUMS and dmg-provenance.json evidence.
If a build fails, move its output aside before retrying. If uploading fails, a
partial draft may remain: inspect it on GitHub and finish or remove that draft
manually before retrying. Never replace public ZIPs in place; use a new version.

Publishing a release (not a pre-release) runs the **Update Homebrew tap** workflow
(`.github/workflows/homebrew-tap.yml`). It downloads the release's ZIP and
`smpl-menubar.rb`, checks the cask's version and SHA-256 against that ZIP, refuses
to move the tap to an older version, then commits `🍺 Update smpl.menubar to VERSION`
to `Casks/smpl-menubar.rb` in the tap and pushes. If the tap is already current it
does nothing. To retry or backfill, run it from the Actions tab with a tag
(`gh workflow run homebrew-tap.yml -f tag=v1.0.1`).

It pushes with the `TAP_DEPLOY_KEY` secret: the private half of a deploy key with
write access to the tap repository only. To rotate it, generate a new ed25519 key,
add the public key with `gh repo deploy-key add --allow-write --repo
TechSupportz/homebrew-tap`, set the private key with `gh secret set TAP_DEPLOY_KEY`,
and delete the old deploy key. The public tap is `TechSupportz/homebrew-tap`;
Homebrew names it `TechSupportz/tap`.

For a deeper check afterwards (on Homebrew 6+, run
`brew trust --cask TechSupportz/tap/smpl-menubar` first):
`brew style` on the tap's cask and
`brew audit --cask --online TechSupportz/tap/smpl-menubar`.

## README Install snippet

Needs **macOS 27 or later**.

```sh
brew install --cask TechSupportz/tap/smpl-menubar
open /Applications/smpl.menubar.app
```

Grant **Full Disk Access** in System Settings → Privacy & Security when prompted.
The app updates itself (the cask says `auto_updates true`, so a plain `brew upgrade` may skip it);
`brew upgrade --cask smpl-menubar` also works.

Normal uninstall preserves settings and recovery backups. `brew uninstall --cask
--zap smpl-menubar` removes both: quit the app and restore any desired menu bar
state first. The cask never deletes Apple's shared preference files.

## DMG packaging and verification

`scripts/dmg.sh /absolute/path/smpl.menubar.app VERSION /absolute/output` packages
an existing signed, stapled app with a custom background, Finder icon positions and
an Applications shortcut. Set SIGN_ID and NOTARY_PROFILE as above. Finder automation
must be permitted on the build Mac. It never launches or installs the app.
The image is Developer ID signed, separately notarized and stapled. Verification
checks the mounted app against the input app, both signatures and tickets,
Gatekeeper, disk integrity and layout resources. Run it again with:

```sh
scripts/verify-dmg.sh /absolute/release.dmg /absolute/reference/smpl.menubar.app
```

See [DMG verification](dmg-validation.md) for failure cases and E2E evidence.
