# Downright Repository Guide

This file contains Downright-specific context, invariants, and evidence gates. Follow any applicable higher-level instructions as well.

## Project Model and Live State

- Downright is a native macOS 14+ Markdown reader/editor built with AppKit and TextKit 2. It is local-first and source-preserving.
- Boundaries: `MarkdownCore` parses/edits source, `MarkdownRender` presents TextKit, `DownrightApp` owns windows/files/actions, `DownrightQL`/`DownrightThumb` serve Finder, Spotlight targets supply metadata, and `down` is the CLI.
- This checkout is the native app. `/Volumes/Neural/downright-website` is the Astro site; `/Volumes/Neural/product-downright` owns product/media work. Do not substitute these repositories.
- Source, SwiftPM bundles, Xcode bundles, `/Applications/Downright.app`, Finder extensions, mounted DMGs, and public releases are distinct surfaces. Name the surface in scope before changing or validating it.
- Keep durable policy here, not status snapshots, SHAs, counts, versions, or benchmark results. Resolve only state relevant to the task or claim:
  - checkout: `git status --short --branch`, `HEAD`, and refreshed upstream state when current upstream truth is required;
  - local version/build: `Config/version.env`;
  - current tests and budgets: the relevant scripts’ fresh output;
  - public release/update state: the live GitHub Release, DMG/checksum, and Sparkle appcast;
  - running app state: exact bundle path, `Info.plist` version/build, executable identity, and process path.
- If live verification is unavailable or intentionally skipped, label conclusions snapshot-only. If this or a nested instruction file changes during the task, reread the applicable instructions before continuing.
- Update the affected contract when behavior changes. Update this file only when an always-applicable invariant, evidence gate, or documentation route changes; keep feature specifications and procedures in the linked contracts.
- Consult the relevant contract: `PRODUCT.md`, `DESIGN.md`, `Docs/ARCHITECTURE.md`, `Docs/QUICKLOOK.md`, `Docs/PERFORMANCE.md`, or `Docs/RELEASE.md`. `project.yml` owns XcodeGen configuration; `Config/version.env` owns version/build. Report material conflicts; pause only dependent work.

## Product Invariants

- Raw Markdown bytes on disk are authoritative. Rendering, hidden syntax, reflow, attachments, Quick Look, and presentation state must not rewrite the document.
- Source UTF-16 positions are canonical. Route source/display conversions through `DisplayMap`; never reuse a TextKit/display offset as a source offset.
- Preserve selection, undo, revision convergence, and a semantic source/reading anchor for operations expected to preserve position. Explicit navigation may move to its target; verify both the target and post-navigation anchor.
- Keep the one-TextKit-2-surface architecture unless the task explicitly changes that contract. Incremental typing must not cause a whole-document rebuild; length-changing edits must invalidate all shifted ranges and fragments.
- Follow `Docs/ARCHITECTURE.md` for document replacement, shared-pane adoption, navigation history, the Objective-C enumeration bridge, lazy source-length fillers, and bounded native layout geometry. Preserve native viewport/drawing entry points; measure actual app peak memory with kernel lifetime counters.
- Make source mutations and undo boundaries explicit. Storage, autosave, watcher, and external-write changes need focused coverage for the relevant clean/dirty states and, when applicable, atomic replacement, deletion/rename, own-write suppression, conflict/review, failure, and recovery.
- Returning to the exact saved source by editing or undo clears local dirty state without saving; it must not erase a pending external conflict.
- Never translate an I/O failure into “no change,” recreate a deleted file silently, overwrite source after a rendering failure, or save after the user chose Discard.
- Image loading is opt-in: the Mac View > Load Remote Images command grants only the current document. The shared engine never makes network requests and Quick Look never installs a remote loader. Host requests use credential-free HTTPS with response limits while receiving. Mac animations require Play.
- Image-only physical Markdown lines use independent viewport-loaded fragments, including adjacent lines in one parsed paragraph. Prose images, linked badges and same-line rows remain inline; source bytes and UTF-16 positions stay unchanged.
- PlantUML rendering stays local, bounded, and isolated from filesystem and network loaders. Quick Look keeps these fences as code and never starts the worker. See `Docs/ARCHITECTURE.md` for worker limits and `Docs/RELEASE.md` for runtime/license packaging.
- No app telemetry or document uploads. The only autonomous recurring request is a conditional public-appcast `GET` without identifiers; it respects "check automatically" and may trigger Sparkle, but never parses the feed or installs. Acquisition counts GitHub Release `.dmg` requests across stable/versioned assets, excluding Sparkle ZIP/deltas; requests are not people or installs.
- The GitHub star suggestion uses only capped local counters and never queries GitHub identity or star status, sends engagement analytics, steals focus, or reflows the document. Eligibility, retirement, and presentation belong in `Docs/ARCHITECTURE.md`.
- Reuse semantic theme tokens and the shared `Motion` infrastructure. Keep transitions interruptible and idle animation drivers parked; follow `DESIGN.md` rather than adding parallel styling or animation systems.

## Validation by Surface

Procedures live in `Docs/CI.md` ("Evidence by surface"); the invariants:

- `Scripts/check.sh` is the only authoritative source gate. Zero executed
  tests or a masked failure fails it. Doc-only changes: inspect, don't rebuild.
- PRs have no required checks. Draft until ready; Cubic reviews non-draft
  once. Run `Scripts/check-pr-ci.py --pr NUMBER` before reporting ready.
- Bundles, the installed app, Finder extensions and releases are distinct
  surfaces. Each proves only itself.

## Plans and Release Evidence

- Broad plans keep an acceptance record per `Docs/CI.md`; reconcile every
  item as proved, approved-as-changed, or blocked.
- Push/merge to `main` and release dispatch each need explicit authorization
  for that action and commit. Merges do not publish.
- Changelog `[Unreleased]` entry lands with customer-facing changes.
  Release states and artifact immutability: `Docs/RELEASE.md`.
