<p align="center">
  <a href="https://downright.cc/">
    <img src="Resources/AppIcon.png" width="128" alt="Downright app icon">
  </a>
</p>

<h1 align="center">Downright</h1>

<p align="center"><strong>A beautiful native Markdown editor and reader for macOS.</strong></p>

<p align="center">
  Open ordinary Markdown files as polished Mac documents, edit their exact source,<br>
  and preview them throughout Finder. Fast, private, offline, and genuinely native.
</p>

<p align="center">
  <a href="https://downright.cc/download/"><img src="https://img.shields.io/badge/Download_for_macOS-007AFF?style=for-the-badge&amp;logo=apple&amp;logoColor=white" alt="Download Downright for macOS"></a>
  <a href="https://github.com/ezzy1630/Downright"><img src="https://img.shields.io/github/stars/ezzy1630/Downright?style=for-the-badge&amp;logo=github&amp;label=Star" alt="Star Downright on GitHub"></a>
  <a href="https://github.com/sponsors/ezzy1630"><img src="https://img.shields.io/badge/Sponsor-EA4AAA?style=for-the-badge&amp;logo=githubsponsors&amp;logoColor=white" alt="Sponsor Downright"></a>
</p>

<p align="center">
  <strong>Free and open source · macOS 14+ · Signed and notarized · Offline · No account · MIT</strong>
</p>

<p align="center">
  <a href="https://downright.cc/">Website</a> ·
  <a href="https://github.com/ezzy1630/Downright/releases">Releases</a> ·
  <a href="CHANGELOG.md">Changelog</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

<p align="center">
  <a href="https://github.com/ezzy1630/Downright/actions/workflows/ci.yml"><img src="https://github.com/ezzy1630/Downright/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="https://github.com/ezzy1630/Downright/releases/latest"><img src="https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fezzy1630%2FDownright%2Fmetrics%2Frelease.json" alt="Latest release"></a>
  <a href="https://downright.cc/download/"><img src="https://raw.githubusercontent.com/ezzy1630/Downright/metrics/downloads.svg" alt="Total downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-307afe" alt="MIT license"></a>
</p>

---

<p align="center">
  <a href="https://downright.cc/assets/downright-launch-film.mp4">
    <img src="Docs/downright-readme-demo.gif" alt="Downright on a MacBook switches a Markdown file from source to a rendered document, shows an agent's edit landing live, opens READMEs, agent guides, math, meeting notes, architecture diagrams and changelogs, and previews a file with Quick Look in Finder." width="800">
  </a>
</p>

<p align="center"><a href="https://downright.cc/assets/downright-launch-film.mp4">Watch the 33-second launch film (with sound)</a></p>

<p align="center">If Downright is useful to you, a ⭐ helps other people find it.</p>

## Markdown, treated like a Mac document

Downright opens the files you already have, wherever they already live. There
is no library to import, vault to maintain, account to create, or web view
pretending to be a desktop app.

The interface and renderer are built with AppKit and TextKit 2. That means
native selection, keyboard behavior, menus, typography, accessibility, and
performance, with the original Markdown remaining authoritative on disk.

| Read naturally | Edit precisely |
|---|---|
| Native CommonMark and GFM rendering | Exact source remains authoritative |
| Beautiful typography and six themes | Document and Source views share position and selection |
| LaTeX math, Mermaid, PlantUML, tables, tasks, callouts, images, and footnotes | Safe external-change tracking and conflict protection |
| Quick Look previews and Finder thumbnails | Local snapshots and a version timeline |
| Outline, structural zoom, and density navigation | Search sibling files without creating a vault |
| HTML/PDF export, Services, and Spotlight metadata | `down` and `md` terminal commands |

Supported files: `.md`, `.markdown`, `.mdown`, `.mkd`, `.mdx`, `.mdc`, `.qmd`,
and `.rmd`.

CommonMark is the portable baseline and GitHub-flavored Markdown is the default
interchange target. Downright also renders opt-in extensions without rewriting
them into a proprietary format. See [Markdown compatibility](Docs/MARKDOWN-COMPATIBILITY.md)
for the exact boundary, including supported math syntax and safe raw-HTML
behavior.

## Installation

### Download the app

Download the latest signed and notarized release from
[downright.cc/download](https://downright.cc/download/).

1. Open `Downright.dmg`.
2. Drag Downright into Applications.
3. Launch it once to configure Markdown file associations, Quick Look, and the
   CLI.

### Homebrew cask

The public tap installs the same production app into `/Applications`:

```bash
brew tap ezzy1630/downright && brew trust --cask ezzy1630/downright/downright && brew install --cask downright
```

The app keeps its Sparkle updater after a cask install. GitHub records the DMG
request in the release asset download count.

This is the developer tap. The tap-free `brew install --cask downright`
command is not advertised until an official Homebrew Cask is accepted.

### Command-line options

The first-party shell installer downloads the latest signed build, verifies its
published checksum and app signature, installs it into `/Applications`,
registers the Finder integrations, and links `down` and `md` when possible:

```bash
curl -fsSL https://downright.cc/install | bash
```

If Node.js 18 or newer is already installed, the npm launcher runs the same
first-party macOS installer:

```bash
npx --yes downright-installer
```

Every installation path leaves automatic Sparkle updates enabled. The curl
path needs no Node.js; the npm path is macOS-only and requires Node.js 18+.

Downright checks for updates automatically on Sparkle's hourly schedule;
choosing **Check for Updates** in the menu checks right away. When an update
is waiting, the titlebar shows **Update Now** — one press installs it and
relaunches, and resting on the button shows what changed before you commit
to it.

## Why Downright

- **Exact source.** Rendering decorates the original text storage; it does not
  rebuild or normalize the document.
- **Safe live updates.** External writes refresh in place while preserving the
  reading position. Dirty local edits are never silently replaced.
- **Native and file-first.** TextKit 2, Core Text, SwiftMath, and native Mermaid
  rendering keep the app and Quick Look extensions lean. There is no WebView,
  workspace requirement, sync service, plugin runtime, or chat panel.
- **Polished for everyday use.** Six themes, precise typography, native menus,
  configurable shortcuts, and Finder integration make Markdown feel at home on
  macOS.

### Browse a folder of Markdown files

Choose **View → Workspace** to browse the current document’s folder. Expand
folders in **Files**, or click the folder button to open **Choose Workspace
Folder…**. The chosen folder stays open as you switch documents, until you
choose another folder or close the panel. Use **Search** to find text across
the folder or **Backlinks** to see which files link to the current document.

### Review external edits when you need to

Choose **Navigate → Review Changes** after a file changes on disk. The inspector
shows the previous and current Markdown. The selected change is highlighted in
the document while the inspector is open. Choose a passage by heading or use
⌥⇧↑ and ⌥⇧↓ to step through changes. Adjacent edited lines form one passage.

**Keep** accepts that passage without writing the file. **Restore** puts its
previous wording into the editor as a normal edit, subject to your save settings.
Both decisions support Undo. **Comment** attaches feedback to the passage,
including the original wording of a deletion. **Copy Comments** copies open
feedback as Markdown. If the text changes during review, check the latest file
before making another decision.

If another app or coding agent rewrites an open file, Downright can show the
change in place, preserve dirty local edits, and let you review word-level
differences. **Keep Mine** saves your current text over the external version
shown in the conflict. A newer external edit prompts you to review it first.
If Downright can’t load an external change, it keeps your open text and shows
a warning in the title bar until it can read the file again.

## Reading and window preferences

Open **View → Tasks** to use the inspector. Switch directly between **Tasks**,
**History**, **Profiles**, and **Document**. **Document** starts with the
document outline and also hosts tools such as the Front Matter editor.

In **Settings → Typography**, the Reading preset sets the body in New York and
Working sets it in SF Pro Text. Font family replaces the preset's face with any
installed family for body text and headings; Preset Default keeps the preset's
face, and code keeps its own monospace family. If a chosen family is later
removed, documents fall back to the preset's face. HTML export names the chosen
family first, ahead of the preset's fonts; Quick Look previews keep the preset's
face.

Line width controls line length from 60–120 characters without changing the
font size, with a Full width option. The default is 70, and narrow windows fit
the column to the available space. HTML export and Quick Look use the saved
measure. A Reader Profile can set a different width, type scale, and motion
preference for a document. Its settings stay with that document when you change
themes or reopen it.

In **Settings → Editor**, **Keep tables rendered** leaves a table as a table
when you click into it or select text inside it; typing in the table still
shows the Markdown so in-place edits stay visible. **Keep single newlines as
line breaks** shows each line of a paragraph on its own line, on screen and in
exports, without changing the file.

In **Settings → General**, When the last document closes offers **Show start
window**, **Quit Downright**, and **Do nothing**. The default remains Show start
window; closing a document with unsaved changes still offers the normal save
choices.

**Restore windows from the last session** reopens file-backed windows after a
normal quit. A SIGTERM request uses the same quit flow, including the Save,
Discard, and Cancel choices for unsaved edits.

**Interface language** in **Settings → General → Language** follows macOS by
default (**System Default**) and supports **English** and **简体中文**
(Simplified Chinese) across both the host app and Quick Look previews. Changing
the setting updates menus, Settings, the start window, and newly opened windows
or previews right away; reopen already-open document windows, and relaunch
Downright so macOS system panels and updater dialogs refresh completely.

## What's new

Every release's changes are listed in the [changelog](CHANGELOG.md) and on the
[releases page](https://github.com/ezzy1630/Downright/releases). The app shows
the same notes before you install an update, so you can see what pressing
**Update Now** will change.

## Everyday commands

Use **Copy File Path** in the File menu, Command Palette, editor context menu,
or document title menu to copy the open file’s absolute path. The editor and
title menus also offer **Copy File Name**.

Use **Copy Link to Document** in the File menu or Command Palette to copy a
link to a saved local file and the current line. Paste it into a note or
launcher to open the same spot in Downright. See the
[integration contract](Docs/INTEGRATIONS.md) for the URL format.

```bash
down PLAN.md                              # open a file
down link PLAN.md --line 42               # print a link to a local file and line
down open --line 42 --review PLAN.md      # open an agent plan at a line for review
down open --reveal PLAN.md                # reveal a document in Finder
printf '# Draft\n' | down                 # open piped Markdown
down read --json README.md                # inspect without launching the app
down outline --json README.md             # emit document structure
down export --format html -o out.html README.md
down check --target github Docs/sample.md # validate a render target
down watch Docs Notes/plan.md            # watch a folder and one separate file
down doctor                               # diagnose app, CLI, Quick Look, and updater setup
```

Choose an output path separate from every input for HTML export. The CLI
refuses to overwrite an input, even through a link. `down check` reads one
file at a time, up to 10 MiB per file. An empty folder finishes without
reading the terminal; omit the paths or pass `-` to check standard input.

`md` is installed as an alias for `down`. `down doctor --json` emits a
machine-readable support report without modifying the machine; use
`down doctor --app path/to/Downright.app` to inspect a development bundle. Run
`down --help` for every command.
`--edit`, `--line`, and `--review` also apply when Downright is already running.
If a request using these options exceeds 256 KiB after encoding, `down` exits
with an error. Open fewer files at a time.
`down watch` includes Markdown descendants of a folder argument and only the
named file for each file argument.

## Keyboard essentials

All bindings are editable in **Settings → Keys**.

| Shortcut | Action | Shortcut | Action |
|---|---|---|---|
| `⌘F` | Find | `⌘E` | Find selected text |
| `⌘⇧F` | Search sibling files | `⌘⇧E` | Source Focus |
| `⌥⌘1`–`6` | Set heading level | `⌥⌘0` | Convert heading to body |
| `⌘[` / `⌘]` | Promote / demote heading | `⌘⇧K` | Command palette |
| `⌥⇧⌘3` | Task worklist | `⌥⌘V` | Version timeline |
| `⌃⌥⌘1`–`5` | Structural zoom | `⌥⇧↑` / `↓` | Previous / next change |
| `⌘\` | Split view | `⌘L` | Toggle task at caret |

Press Return to continue a list or leave an empty item. In a nested list, Return
on an empty item moves it up one level. Hover over a rendered code block to copy
its contents from either fence.

Two fingers sideways across the document switch between Document and Source.
The titlebar's mode rail travels with your fingers, so you can see how far is
far enough; release short of that and it returns having changed nothing. On
documents short enough to render the other presentation in time — most of them —
the pages themselves slide past each other under your fingers.

Hold ⇧ and swipe sideways to move back and forward through jump history.
Pinch to change text size, ⌘-scroll to do the same with a mouse, and ⌥-scroll to
step through the structural detail levels. Double-tap with two fingers toggles a
larger text size.

## Themes and appearance

Downright follows macOS Light and Dark appearances by default. Light and dark
palettes are chosen separately under **Settings → Appearance** or
**View → Theme**. Turning off **Follow macOS Appearance** deliberately keeps
the selected light palette active.

Six themes ship with the app. VS Code and Shiki themes can be imported, and
custom JSON themes hot-reload from:

```text
~/Library/Application Support/Downright/Themes/
```

## Privacy

Opening, reading, editing, searching, diffing, and exporting are local. No
account or telemetry is required. Optional Apple Intelligence actions are
on-device, off by default, and receive only text selected by the user.

See [Privacy](Docs/PRIVACY.md).

## Support Downright

Downright is built and maintained independently. It is free, MIT-licensed,
offline-first, and contains no advertising or app telemetry.

If Downright earns a place in your workflow, you can help sustain its
development by:

- [Starring the repository](https://github.com/ezzy1630/Downright)
- [Sponsoring the project](https://github.com/sponsors/ezzy1630)
- Sharing [downright.cc](https://downright.cc/) with someone who works in
  Markdown

Sponsorship helps cover signing, distribution, ongoing macOS compatibility,
and the time required to keep Downright polished. The
[sponsorship policy](Docs/SPONSORING.md) explains what support does and does not
change.

The first goal is 10 monthly sponsors to cover the Apple Developer membership
and the routine infrastructure behind signed, notarized releases.

## Development

Requirements: macOS 14 or newer, Xcode, xcodegen, and a Swift 6 toolchain.

Clone, build the complete app, and install it with Finder integration:

```bash
git clone https://github.com/ezzy1630/Downright.git
cd Downright
Scripts/bundle-xcode-app.sh
APP_SOURCE=.build-xcode/Build/Products/Release/Downright.app Scripts/install.sh
down README.md
```

`install.sh` links the `down` CLI into `/usr/local/bin`, which needs write
access on a default macOS setup. To link somewhere writable instead, set
`BIN_DEST` (and put that directory on your `PATH`):

```bash
BIN_DEST="$HOME/.local/bin" APP_SOURCE=.build-xcode/Build/Products/Release/Downright.app Scripts/install.sh
```

For a faster SwiftPM development build without Finder extensions:

```bash
Scripts/bundle-app.sh
open .build-main/bundle/Downright.app
```

The complete build requires Xcode and `xcodegen`; it embeds both the Quick Look
preview and Finder thumbnail extensions. Launch Downright once after
installation: the first-run setup offers default-app and CLI registration,
registers Quick Look, and can repeat every step later under **Settings →
General → System integration**. See [Quick Look](Docs/QUICKLOOK.md) and
[Release](Docs/RELEASE.md) for details.

## Architecture

```text
MarkdownCore     parsing, extensions, AST diff
MarkdownRender   native decoration and layout
DownrightApp     windows, commands, panels, file watching
DownrightQL      Quick Look preview
DownrightThumb   Finder thumbnails
DownrightSpotlightMetadata  shared unopened-file metadata extraction
DownrightSpotlightImporter  macOS filesystem Spotlight importer
drdownright      shared CLI and integration support
down             terminal entry point
```

The core rule is simple: raw text remains the source of truth. One `NSTextView`
moves between rendered editing, scoped source, and full Source Focus while
preserving selection, undo, and byte fidelity.

More detail: [Architecture](Docs/ARCHITECTURE.md) ·
[Feature matrix](Docs/FEATURE-MATRIX.md) · [Performance](Docs/PERFORMANCE.md)

## Measured performance

Apple M4, macOS 27.0, release builds; unchanged corpus. The conservative final
comparison uses the fastest baseline p95 and worst candidate p95 from three
interleaved old/new pairs:

| Pipeline stage | Before p95 | After p95 | Faster |
|---|---:|---:|---:|
| Full parse | 27.477 ms | 20.807 ms | 24.3% |
| Typing / paragraph map | 0.149 ms | 0.099 ms | 33.6% |
| Semantic convergence | 28.090 ms | 20.483 ms | 27.1% |
| Whole-document decoration | 157.616 ms | 73.180 ms | 53.6% |

Seven of ten cases exceeded 25% in this comparison. An earlier snapshot exceeded
25% in all ten, but later runs did not consistently reproduce that threshold.
[Complete results and raw evidence](Docs/PERFORMANCE.md#later-input-fix-validation-and-timing-variability)
include every stage and the measurement limits. The below-150-MB native session
memory target remains uncertified; the earlier fresh-open peak of 126.2 MB
covers opening only.

## Test and verify

Use the repository gate instead of bare `swift test`:

```bash
Scripts/check.sh
```

It builds every package target, verifies versions and dependencies, runs the
test suites, checks theme contrast, and exercises the benchmark. Release
performance budgets can be enforced with:

```bash
RUN_DRBENCH=1 Scripts/check.sh
```

Bundle verification:

```bash
Scripts/verify-bundle.sh .build-main/bundle/Downright.app
Scripts/check-app.sh --build-only
```

See [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## Project status

The current rolling release is tracked in
[GitHub Releases](https://github.com/ezzy1630/Downright/releases), and current
polish is tracked under [Unreleased](CHANGELOG.md). The repository contains
the app, CLI, Quick Look extensions, updater, signing, notarization, DMG, and
release automation. See [Status](Docs/STATUS.md) for known gaps and
implementation notes.

## License

Downright is available under the [MIT License](LICENSE). Vendored components
retain their own license files and notices.

### Image implementation credits

Image presentation adapts work by Brad Nicholas in
[Downright-patches](https://github.com/bradn/Downright-patches), at
`1872f990d12a21198e4667afca769be00de1153d`. Its
[MIT notice](Docs/Downright-patches-LICENSE.txt) is retained with derived code.
