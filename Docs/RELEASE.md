# Releasing Downright

Downright is distributed **outside the Mac App Store**, signed and notarised,
updated via Sparkle 2.10.1 with a fully custom user interface (spec §3.4 and the
custom-updater spec). No standard Sparkle window ever appears; `UpdateCoordinator`
owns every visible interaction.

## What SwiftPM can and cannot do here

`Scripts/bundle-app.sh` assembles a complete, runnable `Downright.app` from
SwiftPM build products — including embedding and ad-hoc-signing Sparkle — with
no Xcode project involved. What it cannot do:

| Needs Xcode | Why |
|---|---|
| Quick Look `.appex` bundles | Use `Scripts/bundle-xcode-app.sh`. It generates the Xcode project and embeds both signed extension targets. See [QUICKLOOK.md](QUICKLOOK.md). |
| Production Sparkle and Spotlight packaging | Release builds sign every nested helper, the classic Spotlight importer, and the framework separately, then notarise and staple. |
| Developer ID signing and notarisation | Requires a certificate in the login keychain and an App Store Connect API key. |

Everything else — the app, the render packages, the CLI, the tests, and the
Spotlight importer — builds with the Command Line Tools alone. `swift build` fetches the Sparkle 2.10.1 binary
XCFramework (pinned exactly in `Package.swift`), so building the app needs
network access the first time.

`Scripts/embed-engine.sh` puts `DownrightEngine.framework` in
`Contents/Frameworks` and moves the renderer's themes and fonts inside it, so
the app and Quick Look share one copy. The release workflow signs it and keeps
its dSYM. `verify-bundle.sh` fails if either loader cannot find it.

The Mac host must also carry the generated PlantUML runtime, stored compressed
as `runtime.js.lzfse`, and its two upstream licenses. Xcode copies `Sources/PlantUMLRuntime/Resources/PlantUML`
into `Contents/Resources/PlantUML`; SwiftPM bundles carry it inside
`Downright_PlantUMLRuntime.bundle`. `verify-bundle.sh` checks both layouts.
The embedded CLI remains universal with its host and runs diagram work in
a bounded local JavaScriptCore worker, never in a WebView or remote service.
Hosted acceptance exercises a hardened copy of the packaged worker, and the
release workflow repeats that check on the Developer ID signed worker before
notarization. Both use the host's five-second deadline without adding JIT
entitlements.

## The one version source

`Config/version.env` is the single source of truth for `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION`. `Scripts/sync-versions.sh` verifies that `project.yml`,
the `down` CLI version, and the Info.plist templates all agree; `check.sh` runs
it, so a drift fails CI. **`CFBundleVersion` must increase monotonically** —
Sparkle orders updates by it. Never release with a build number ≤ the last
release's.

```bash
Scripts/sync-versions.sh        # verify
Scripts/sync-versions.sh fix    # rewrite the consumers from version.env
```

## Release notes

Every pull request that changes customer-facing behavior adds a plain-language
entry under `## [Unreleased]` in `CHANGELOG.md` and updates the documentation
it affects. Before publishing, move those entries into the matching
`## [X.Y.Z]` section. The release workflow does not publish the `[Unreleased]`
section. `Scripts/release-notes.py` combines the matching version section with
the actual version/build identity for both the GitHub Release and the signed
Sparkle appcast's embedded notes, which the app shows before someone installs
the update. Write them for that reader: what changed for them, not how.
Use absolute URLs in that section so links work in GitHub and the app as well
as in the repository. A missing, empty, or duplicate matching section fails
the release request before any build.

The GitHub Release carries only that version. The appcast also carries the ten
versions before it (`--history 10`), under `## X.Y.Z` headings, and the app
shows the ones newer than the installed version. Someone who skipped up to ten
releases sees everything they missed.

## Updater architecture

- `Sources/DownrightApp/Updater/UpdateCoordinator.swift` — `@MainActor`
  singleton owning the `SPUUpdater`, its own complete `SPUUserDriver` and
  `SPUUpdaterDelegate` conformance, the state machine, the one-shot reply
  capabilities, and the panel/pills. There is no engine or driver
  pass-through layer: Sparkle owns download, validation, extraction,
  authorization, atomic replacement, and relaunch, and Downright owns every
  visible interaction.
- `UpdateEngine` — the small internal protocol behind the test seam only.
  Production has no engine object (the coordinator owns `SPUUpdater`
  directly); tests inject a deterministic fake defined in the test target.
- The state machine (`UpdateStateMachine.swift`) is a pure value type: every
  transition is unit-tested without Sparkle.
- Pills live in document titlebars and the start window; the update panel is a
  single nonmodal window that lists the release notes with `UpdateNotes`.
- The pill acts rather than opens: one press installs and relaunches, and
  resting on it unfurls `UpdateNotesPopover` with the notes the appcast already
  embedded. Unsaved work is *not* handled in the updater — Sparkle's install
  asks the app to terminate, which runs `applicationShouldTerminate` and the
  app's one policy for dirty buffers. The "Restart to Update" pill retries the
  quit while Sparkle is waiting for the app to exit. The retry remains available
  after the user cancels the quit or closes the panel. For background updates,
  the pill waits for Sparkle to stage the update and allow a new check.

## Update timing

An explicit release dispatch publishes a signed appcast; merging to `main`
does not publish. Once a release is requested, how long an already-running
copy takes to notice is Sparkle's automatic schedule and nothing else:
`SUScheduledCheckInterval` is 1 hour (Sparkle enforces a one-hour floor on
scheduled checks), so a build published while the app is open is offered at
the next scheduled check — or immediately when the reader chooses **Check
for Updates**. There is no Downright-owned polling of the feed: the only
autonomous request the app makes is Sparkle's scheduled appcast check,
and every signature check, ordering decision, and download stays inside
Sparkle.

To work on the update surface without waiting out a release, launch a **debug**
build with `--downright-demo-update`. It fills in synthetic metadata so the
pill, its arrival, and the hover notes can be exercised directly; it touches
neither Sparkle nor the feed, and `#if DEBUG` keeps it out of the Release
configuration the notarised archive is built with.

```bash
CONFIGURATION=debug SCRATCH=.build-demo Scripts/bundle-app.sh
open .build-demo/bundle/Downright.app --args --downright-demo-update
```

Dev/ad-hoc bundles omit the Sparkle Info.plist block, which disables the
updater entirely (`UpdateCoordinator.start()` refuses to run). Production keys
live in `Config/Downright-Info.plist` with a placeholder public key; the
release workflow injects the real key via `Scripts/prepare-release-info-plist.sh`.

## Signing and notarising

First, generate the Sparkle Ed25519 key pair **offline**:

```bash
Scripts/generate-sparkle-keys.sh --to-file ~/offline-backup
```

Follow its printed instructions: store the public key in the `release`
environment secret `SPARKLE_ED25519_PUBLIC_KEY`, the private key in
`SPARKLE_ED25519_PRIVATE_KEY`, and keep the encrypted backup. Losing the
private key is an explicit recovery event — never weaken feed validation to
work around it.

For a manual (non-workflow) release build:

```bash
export SPARKLE_ED25519_PUBLIC_KEY=...          # real public key
export PRODUCTION=1
Scripts/bundle-xcode-app.sh                     # Xcode path: extensions + Sparkle

IDENTITY="Developer ID Application: Your Name (TEAMID)" \
KEYCHAIN_PROFILE=AC_PASSWORD \
MAKE_DMG=1 \
Scripts/sign-and-notarize.sh                     # sign, notarise, staple (+ DMG)
```

`Scripts/sign-and-notarize.sh` is the manual twin of the workflow's signing
steps: it signs every nested executable individually (Sparkle framework and its
XPC helpers, DownrightEngine when present, the Spotlight importer, both Quick Look extensions,
the `down` CLI, then the host — never
`codesign --deep`), verifies each, notarises with `notarytool`, staples, and
runs the `codesign`/`spctl`/`stapler validate` battery. Set `NO_NOTARIZE=1` to
sign and verify only the app. For a full manual release, set `MAKE_DMG=1` to
also build, sign, notarise, staple, and verify the DMG. Credentials come from
either a stored `notarytool` keychain profile or the App Store Connect API key
variables.

The GitHub Actions pipeline (`.github/workflows/release.yml`) is the supported
path for the production channel: explicitly dispatch `release.yml` on `main`.
The dispatch selects the exact `main` commit to validate and publish; later
merges do not change that run's SHA. Other refs and automatic events are
rejected before production validation. The workflow first calls same-commit
reusable CI. Source tests/release budgets, development native
acceptance and production updater acceptance run concurrently. The archive job
requires the whole validation workflow to pass; source validation is not repeated
inside the signing job. Production updater intermediates have a separate
configuration-specific cache. Only then can the reviewed commit become the
newest customer-facing build. See [CI.md](CI.md) for logs, cache provenance and coverage boundaries. Feature branches can run
CI manually with `workflow_dispatch` and do not publish. The pipeline signs every nested executable
individually (no `codesign --deep`), notarises with the App Store Connect API key, staples, runs
`codesign --verify --deep --strict` / `spctl` / `stapler validate` on the app,
and signs and notarises the DMG before publishing the GitHub Release and deploying
the appcast to GitHub Pages.

## One-line release installers

The production website serves the same release installer used by the npm
launcher:

```bash
curl -fsSL https://downright.cc/install | bash
npx --yes downright-installer
```

Both commands install the latest signed main-channel DMG into `/Applications`, verify the
published DMG checksum and mounted app signature, register the Finder
integrations, and leave Sparkle updates enabled. The npm launcher requires
Node.js 18 or newer; the curl installer has no Node.js dependency.

For acceptance of an exact local artifact, use
`APP_SOURCE=/path/to/Downright.app Scripts/install.sh`. The installer verifies
the candidate against its own kind (a build with an update feed gets
`verify-bundle.sh --production`, so a downloaded release DMG installs; a
development build gets the development checks) and rejects a missing explicit
path. It stages it on the destination filesystem, and keeps the previous
app as a rollback copy until the swap succeeds. Staged-signature or swap failures
must report failure and preserve the installed app. A running installed app must
be closed before replacement.

Each successful invocation downloads `Downright.dmg`, so GitHub records it in
the rolling DMG asset count. The installer itself is not a separate unique-user
metric; GitHub counts asset requests, not completed installs or people.

## Download counts

GitHub records a `download_count` for every release asset. Run:

```bash
Scripts/report-download-counts.sh
Scripts/report-download-counts.sh --release 1.0.16-8-abcdef0 --json
Scripts/report-download-counts.sh --all --json
```

Use the sum of all stable and versioned `.dmg` counts as the acquisition metric;
this includes direct downloads, Homebrew cask installs, curl script installs,
and the npm launcher. Do not add the Sparkle ZIP count to it: those archives are
update downloads from existing installations. GitHub's counter is an
asset-request count, not a unique-person or completed-install count.

The README's total-downloads and release badges are backed by
`.github/workflows/download-count.yml`. It refreshes daily, after each push to
`main`, after a successful release, or on manual dispatch. It attaches the
`downloads.svg` badge and Shields-compatible `downloads.json` data to the latest
production release, and force-pushes those files plus `release.json` (the
latest release's version) as a single commit on the orphan `metrics` branch.
`Scripts/download-count-badge.sh` renders the SVG from the same count.

The README reads the badges from `raw.githubusercontent.com/.../metrics/`.
GitHub serves release assets as `application/octet-stream` attachments, which
the README image proxy refuses to render, and Shields' custom endpoint blocks
the `github.com` domain; the raw host serves SVG as an image and is an allowed
Shields endpoint. The `metrics` branch holds only these files and never
touches `main`. Only these metrics files are mutable; signed app archives and
appcasts remain immutable.

## DMG packaging

`Scripts/make-dmg.sh` packages a built app into a drag-install DMG (app + an
`/Applications` symlink), using plain `hdiutil` — no external tools:

```bash
Scripts/make-dmg.sh                       # finds the latest built app
OUT_DIR=~/Desktop Scripts/make-dmg.sh /path/to/Downright.app
```

It writes `dist/Downright-<MARKETING_VERSION>.dmg` and verifies the image. The
Finder window uses the hand-drawn `Scripts/dmg-background.svg`, rasterised at
the exact 720×450 Finder canvas so the cute lettering and drag gesture stay
aligned with the icons, and persists the icon positions plus `/Applications`
alias when Finder is available. The layout opens a Finder window, so it is on by
default only on CI or with `DOWNRIGHT_SHOW_ON_SCREEN=1`. Set `DMG_LAYOUT=0` for a headless/default-window
package; the image remains a valid drag installer either way.
For distribution, run it on the signed and notarised app. Both release paths
sign the finished read-only DMG with the same Developer ID Application identity,
a secure timestamp, and the identifier `com.ezzy.downright.dmg`. After notarising
and stapling the image, both paths verify its signature against the app's team
and validate the stapled ticket. Sparkle uses the zip for updates.

### How the appcast is built

The workflow uses `generate_appcast` natively (no XML rewriting): it reads the
archive's `SUPublicEDKey` to produce per-archive EdDSA signatures, embeds
the update notes as signed CDATA release notes, builds delta updates from the
previous release zips, and points every enclosure URL at this tag's GitHub
Release assets. Delta archives are uploaded as assets of the same release.

Delta archives are named `<AppName><build>-<fromBuild>.delta` (e.g.
`Downright42-41.delta` — Sparkle's own convention, keyed on `CFBundleVersion`)
and are uploaded and checksum-verified as assets of the same release.
`--maximum-versions 1` keeps the feed a single item while deltas from the
previous archives still ship.

**Feed signing is the final step**: `sign_update appcast.xml` appends a
`sparkle-signatures` comment covering the first `length` bytes of the file, so
nothing may rewrite the XML afterwards — the `SURequireSignedFeed=YES`
contract. The private key is passed to both tools through standard input from
the `SPARKLE_ED25519_PRIVATE_KEY` secret and is never written to disk or logged.
`sign_update --verify` (also via stdin) is the workflow's post-sign validation;
Sparkle 2.10.1 ships no `appcast_validate` binary.

## Bundle verification

Both build paths run `Scripts/verify-bundle.sh` against the same contract:

```bash
Scripts/verify-bundle.sh Downright.app                 # structural checks
Scripts/verify-bundle.sh Downright.app --production    # + feed URL & key checks
```

It checks Sparkle and its nested XPC helpers, bundle-relative runtime paths,
the Quick Look extensions, the `down` CLI, host/extension version equality,
matching CPU architectures for every nested Mach-O binary,
the privacy manifest, and (in production mode) the exact feed URL and a
non-placeholder public key.

## Release checklist (workflow path)

The task owner remains responsible through every publication stage requested by
the user. A failed validation, archive, upload, or Pages job is unfinished work,
not a completed release with a warning. Inspect the exact run and failure,
repair defects within the authorized scope, and continue preparation that is
independent of a blocker. Preserve the existing gates and immutable artifacts.
If approval, credentials, or an owner-only action blocks progress, report the
exact stage, target, evidence, and next action. A replacement release commit
still requires explicit authorization for its own SHA.

1. Bump `Config/version.env`; run `Scripts/sync-versions.sh fix`. Move the
   `[Unreleased]` changelog entries into `## [X.Y.Z]` and confirm the README,
   contracts, and help text describe the shipped behavior.
2. `Scripts/check.sh` — all suites, version gates, and the Sparkle link-scope
   check pass.
3. Merge or push the reviewed commit to `main` with authorization. This does
   not publish a release.
4. Obtain release authorization for the exact `main` SHA. Dispatch **Release**
   from GitHub Actions with branch **main**, or use
   `gh workflow run release.yml --ref main`. Confirm the run's head SHA matches
   the approved commit; do not dispatch while another change is moving `main`.
   `release.yml` runs all gates → universal signed/notarized build → zip + DMG
   → appcast → GitHub Release → GitHub Pages. If Pages deployment fails after the Release
   is public, the previous appcast stays active and re-running the deployment
   is safe.
5. Set Pages → Source: **GitHub Actions** in the repository settings (one-time).

6. After the release is public, refresh the website's app payload from the
   released commit and deploy it, so its changelog and version facts match
   what users are offered:
   `DOWNRIGHT_APP_REF=<released main SHA> npm run generate:release` in
   `/Volumes/Neural/downright-website`, then push its `main` (Vercel deploys
   production from it). Confirm https://downright.cc/changelog/ shows the
   new version.

Before reporting publication complete, reconcile the task's
[acceptance record](CI.md#acceptance-record) with the selected main SHA,
successful workflow, version/build, public GitHub Release, signed/notarized/
stapled DMG and checksum, stable download URL, and signed appcast/enclosure.
Use `Scripts/verify-public-update.sh` for the public-update checks. Verify the
installed `/Applications` bundle separately only when installation is in scope.
Issue replies and closure, when requested, follow verification of the release
containing the fix; read back the posted replies and final issue states.

An existing public or draft `auto-<sha>` release blocks a new release dispatch
before production validation and is checked again immediately before
publication. API or network failures also block publication; only a successful
lookup with no matching release may proceed. The publish action additionally
refuses to overwrite existing assets. If
publication succeeded but deployment failed, re-run only the failed deployment
jobs to reuse the original Pages artifact. Do not rebuild and republish the
same commit; a replacement app requires a new, higher-build commit.

Request validation runs with a read-only token and fails non-`main` dispatches
explicitly. The following release lookup runs only for manual `main` dispatches
and uses `contents: write` because GitHub hides drafts from read-only identities.
It only performs release lookups, and neither checkout persists credentials.

Before uploading release assets, the workflow retains the exact publication
inputs as `release-publication-<sha>-<attempt>` for seven days, including
`publication-inputs.sha256` and the signed appcast under `artifacts/pages`.
If an upload fails, obtain authorization to recover that exact run, then:

1. Download its retained publication inputs and verify every local file with
   `shasum -a 256 -c publication-inputs.sha256` from the extracted directory.
2. Inspect the existing draft or release and download each existing app
   artifact. Require its SHA-256 to match the retained file of the same name;
   stop on a mismatch. The mutable download-counter files are excluded from
   this app-artifact comparison.
3. Upload only missing assets from that verified directory, without
   `--clobber`. Verify that all expected app artifacts are present and match
   before publishing an existing draft. Stable releases are initially drafted
   by the pinned publish action and become public after all uploads succeed.

This recovery reuses already signed bytes and never runs archive or signing
again. Retain the original signed Pages inputs for deployment recovery as
well. If the original files are unavailable or disagree with uploaded app
artifacts, stop and release a new, higher-build commit instead.

Each main-channel build receives an immutable `auto-<full-commit-sha>` release
tag and unique versioned asset names. The `latest` GitHub Release alias and
`Downright.dmg` asset move to the newest verified main build; named `vX.Y.Z`
tags remain available for milestone references but are not required for routine
publishing.

For a manual release, run `bundle-xcode-app.sh` and then
`MAKE_DMG=1 Scripts/sign-and-notarize.sh` with the credentials above. Run
`Scripts/verify-bundle.sh Downright.app --production` before distributing.

## Update failure policy

- Bad release not yet broadly installed: remove it from the appcast; keep the
  GitHub artifact for audit. Never move or replace an existing tag or ZIP.
- Installed bad release: ship a higher-build hotfix. Sparkle never downgrades.
- Suspected key compromise: stop publishing, rotate via Sparkle's key-rotation
  path, ship an anchored recovery release, then replace the CI secrets.
