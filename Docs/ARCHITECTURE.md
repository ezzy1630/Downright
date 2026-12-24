# Downright Architecture

## Goals and invariants

Downright is a native macOS app. The architecture must keep these rules true:

1. Raw file text is the only source of truth.
2. Rendering adds attributes and fragments. It never changes source characters.
3. Read, Live, and Source use one TextKit 2 text surface.
4. AI is optional. Core reading and editing do not call a model or a network.
5. A failed parser or renderer must not destroy the source buffer.
6. File writes and external changes must be visible and recoverable.

## Package layout

```text
Sources/
  MarkdownCore/     parse, extensions, ranges, AST diff, text edits
  MarkdownRender/   TextKit 2 decoration, fragments, layout, themes
  MarkdownTextKitBridge/  native enumeration callback adapter
  PlantUMLRuntime/  pinned PlantUML engine for the disposable CLI worker
  DownrightApp/     windows, commands, panels, file and agent workflows
  DownrightQL/      Quick Look preview extension
  DownrightThumb/   Quick Look thumbnail extension
  DownrightSpotlightMetadata/  shared parser-backed metadata extraction
  DownrightSpotlightImporter/  classic macOS MDImporter plug-in
  down/             terminal launcher
```

The packaged app carries one copy of the parser and renderer, as
`DownrightEngine.framework` in `Contents/Frameworks`. The app and the Quick Look
preview both load it. The thumbnail extension links only `MarkdownCore`, which
is small enough to link directly.

`MarkdownCore` has no UI dependency. `MarkdownRender` owns AppKit rendering.
The app owns windows, file access, and user actions. Quick Look uses the same
core and render contracts as the app. The Spotlight targets share only the
parser-backed metadata contract and never start an AppKit surface.

Source-test hosts do not run `NSApplication.run()`. Document windows disable
native transform animations in that host so they cannot strand dispatch workers;
running applications keep the native animation policy. Activated-app acceptance
remains a separate gate from source tests.

## GitHub star suggestion

`StarPromptCoordinator` owns one offer across the Mac host's document windows.
`StarPromptUsage` retains only capped aggregate counters in local preferences:
five successful user document opens and ten minutes in a visible foreground
document make the offer eligible. Failed opens, raising an already-open file,
session restoration, and the bundled tour do not increment the open counter.
In-place document navigation counts after a successful open. Time in other apps,
Settings, sheets, or covered documents does not qualify. Counter-only preference
updates persist without broadcasting visual settings changes.

The offer waits for idle input and an unobstructed document, then appears as a
nonactivating child notice below the toolbar. It does not reflow TextKit or take
first responder. Displaying it retires this notice permanently across app updates;
the Help-menu star action also retires it. Dismissal, Escape, closing the host,
outside clicks, or leaving the app remove the notice. Its body and native
controls follow the host appearance and live theme changes. The repository opens
only on an explicit action. No engagement analytics, GitHub identity, or
star-status requests exist.

An update earns one popup, `StarPopupWindowController`, centered over the key
window. It opens when What's New closes, or after five idle seconds if the reader
skips the notes, under the same unobstructed-window rules as the update notice.
Unlike the notice it takes the keyboard, so it starts with nothing focused and
gives Return no action. `StarPromptUsage.awaitsUpdateAsk` survives a quit before
it appears. Either ask starts a 14-day wait before another update can earn one,
and opening the repository from any star action ends them.

## PlantUML diagrams

The Mac host installs `LocalPlantUMLRenderer` through the render package's
`PlantUMLRendering` boundary. `plantuml` and `puml` fences retain their original
code-block AST and source ranges; the decorator selects a diagram fragment
only when the host adapter is present. Source Focus remains editable code.

The adapter runs the bundled `down` worker off the main thread, with a
five-second deadline, 32 KiB source limit, 1 MiB SVG limit, and bounded raster
cache. The worker loads the official MIT-licensed PlantUML JavaScript build
in JavaScriptCore, uses native font measurements and Smetana layout, and
exposes no network or filesystem loaders. There is no WebView or Java runtime.
The generated runtime, pinned build inputs, licenses, and layout limitations
are documented in [Vendor/PlantUML](../Vendor/PlantUML/README.md).

Quick Look never installs the worker adapter and keeps these fences as code.
Mermaid uses the native renderer on both surfaces. The renderer lowers the
raster scale for diagrams that exceed the bitmap budget and preserves their
layout size in points.

## Math

`MathScanner` and math fences find formulas. `MathRenderer` is the only route
into the vendored SwiftMath typesetter; fragments, inline math, HTML/PDF export,
and Quick Look all go through it, so one formula is typeset once per cached
style.

In Live mode, a plain click on a rendered display formula places the caret at
its LaTeX source. Double-clicking the rendered formula selects its LaTeX, and
triple-clicking selects the first LaTeX source line inside the formula. A
selection inside a formula keeps its raw text visible. The
view invalidates all paragraphs of a display formula when it switches between
typeset and source, even when the `DisplayMap` is unchanged. Inline math uses
the paragraph-local map to keep the selected LaTeX visible.

Tables, Mermaid and PlantUML diagrams, image-only lines and front matter follow
the same rule through one tracked reveal in `FragmentContext`. The view
resolves the caret's object per paragraph, as `FragmentProvider` does, so an
inline payload inside it (math in a table cell) cannot hide it; it records the
object on every caret presentation and full rebuild, including the return
from Source Focus, and invalidates every paragraph of the object it enters or
leaves. Identity is the object's kind and start offset, so typing inside a
table does not re-render it. A selection made inside the revealed object keeps
it revealed but never reveals one. Programmatic selection (navigation, history,
document replacement) retires a reveal it moves away from without revealing
its destination. A plain click that opens an image keeps the caret on the
image's leading edge, so the image stays drawn behind the lightbox;
Option-click edits it.

`MarkdownRenderConfiguration.keepTablesRendered` (Settings → Editor) keeps the
table object when the caret enters it. Clicking and selecting are observation,
not edit intent: the block stays rendered until a local edit touches it, then
shows its source until the caret leaves the block. Source Focus and the table sheet are untouched, so the preference
changes what a click shows, never what the reader can do.

Table cells typeset inline math with the same attachment prose uses.
`TableCellPresentation` supplies it to both the column and stacked row
drawing, and `TableLayout` measures widths and heights from that content, so a
row grows to hold a tall formula instead of clipping it. Stacked-layout field
labels and numeric-column detection keep reading the LaTeX text. A table
without math or explicit line breaks uses the standard bounded cell height.
Recognized `<br>` tags in table cells produce line breaks, and column and
stacked layouts reserve the full wrapped height for those cells. HTML export
emits a fixed `<br>` for recognized inline break tags and escapes other inline HTML.

`SwiftMathDialect` converts the LaTeX people write for KaTeX, MathJax, Typora,
and Obsidian into the subset SwiftMath parses. Examples include `\dfrac`,
`\not=`, `\tag`, `\label`, `\big`, `align*`, `equation`, `gathered`, and
`array`. It changes only the string handed to SwiftMath, never the document.
A rule either respells a construct or drops presentation SwiftMath cannot draw,
such as delimiter sizes or a `\boxed` frame, while keeping every symbol. It
also registers missing symbols with their TeX classes, once, before the first
parse, because SwiftMath's symbol table is an unsynchronized static dictionary.
A construct with no faithful spelling is left unchanged, so the formula falls
back to dimmed source text rather than rendering something else. Current
examples are `\overset`, `\overbrace`, `\xrightarrow`, and `aligned` with more
than two columns. `\underbrace` is a vendored typesetter patch, not a dialect
rewrite (PATCHES.md, patch 7).

Non-ASCII characters are drawn, not dropped. A typed `α` or `≤` becomes its
command's atom, and other text, such as CJK inside `\text{}`, uses Core Text
font fallback. The vendored parser changes behind this are recorded in
[Vendor/SwiftMath/PATCHES.md](../Vendor/SwiftMath/PATCHES.md).

## Document pipeline

```text
file bytes
  -> encoding and line-ending detection
  -> NSTextStorage (exact text)
  -> full cmark parse, blockwise swift-markdown conversion
  -> extension pass
  -> AST subtree-hash diff
  -> dirty block set
  -> attribute and fragment decoration
  -> TextKit 2 layout
  -> one NSTextView surface
```

The pinned swift-markdown sources live in `Vendor/swift-markdown`. The core
consumes detached top-level Swift subtrees as cmark converts them, keeping only
Downright's document-wide tree. cmark still parses and resolves the entire
CommonMark source before conversion, so forward reference definitions and source
positions retain their normal semantics. The original Document API and upstream
tests are retained; `PATCHES.md` records the narrow changes. After advancing
the iterator, conversion frees each consumed top-level C subtree, bounding the
overlap between the C tree and Downright's tree.
Streaming parses isolate temporary cmark allocations in a synchronous,
thread-local macOS malloc zone. Destroying it after all C objects are freed
reclaims pages that progressive conversion would otherwise interleave with the
retained Swift model. Inline spans keep ordinary source-only ranges compact;
exceptional marker/content data and rare block annotations are boxed without
changing their public mutation semantics.

The extension pass adds math, YAML front matter, callouts, wikilinks, path
tokens, Mermaid fences, and language metadata. The parser uses disabled smart
punctuation so quotes and dashes are not rewritten in the AST.
Downright bounds block and inline conversion at 32 parsed levels each.
Deeper subtrees become literal text at their original source ranges. The
vendor's iterative conversion uses the original body so punctuation inside
code and indentation cannot consume the nesting budget.

The parser can reparse the full document. The expensive work is layout, so the
renderer diffs blocks and restyles only dirty blocks. A wholesale restyle is
used for mode or theme changes.
If storage has advanced beyond its parsed revision, presentation refreshes wait
for the matching parse. That commit restyles the whole presentation without
clearing the user's code-collapse choices or source selection.

Opening performs one full parse before the first decorated presentation.
The former structure-only first paint required the same CommonMark work and
an immediate second full parse/decorate, retaining overlapping trees and maps.
Subsequent source edits keep their serial, revision-checked asynchronous lane.
Synchronous undo finishes its old/new comparison before publishing the fresh
tree, so its caller does not retain the previous tree through decoration and
layout. Each parse commit drains presentation temporaries before the next
commit can begin.
Source decoration begins with its final uniform typography rather than rewriting
all attribute dictionaries a second time. Scoped source lenses retain their
local edge spacing. A swipe moves the live viewport without changing the text
presentation until release. Committed swipe and rail transitions capture
existing viewport layers at backing resolution and reveal the new presentation
in the same TextKit surface. An abandoned swipe returns the live viewport to
rest without a rebuild or any change in reading position.

## Text and editing

TextKit 2 stores the exact source. Marker hiding uses a source-to-display index
map and custom layout fragments. It does not use zero-width fonts, transparent
text, or shortened replacement strings.

Document-wide layout maps retain range descriptors for hidden markers, rather
than an attributed string per marker. Maps containing only hidden markers
share the logical map's immutable ranges; the layout view styles entries lazily
without retaining a second descriptor array. A requested paragraph resolves its
source-length word joiners against the current storage attributes through
`DisplaySubstitution.resolvedReplacement(in:)`. Source-edit projection moves
the descriptors along with the source ranges; it does not retain old styles
or create replacement text for offscreen elements.
List ornaments carry their unique fragment payload on paragraph prefixes,
rather than every character of a task label. The payload still addresses the
whole source item; drawing and interaction resolve the innermost paragraph
prefix, including nested items and continuations. Repeated label text can then
share attribute dictionaries. The Tasks panel adopts tasks and headings as one
snapshot, and its section bar creates layers only for segments intersecting
its bounds while retaining the full navigation model.
`MarkdownContentStorage` supplies a lazy paragraph enumerator to the small
Objective-C `MarkdownTextKitBridge` adapter. The adapter invokes AppKit's
native enumeration callback without rebridging it through a Swift override:
on macOS 26, even a Swift override forwarding directly to `super` leaves the
native viewport empty. Swift retains ownership of source ranges, element caches,
and display substitutions. The adapter consumes one element at a time and falls
back to native physical paragraphs while custom ranges are suspended.
Custom paragraph content and separator ranges partition the source element
without overlap, including empty paragraphs and two-unit CRLF separators.

Block markers live in the gutter. Inline markers reveal per span near the
primary caret. IME composition suspends hiding only in the composing paragraph.
AppKit owns candidate selection and Tab/Return while text is marked. Do not
redispatch document shortcuts, recenter the camera, cut or paste over a candidate.
Report the final selection when the input method commits or cancels.
An input method edits the storage itself, so every native edit made while text is
marked goes through `performInputMethodEdit`. It shifts the display map and
retires the fragments below, as `performSourceEdit` does for ordinary typing.
The host hears about the edit once, when the composition ends, so a cancelled
candidate leaves change marks alone. Text removed before its parse lands makes
`MarkdownDocument` republish the last parse for the touched paragraph.
Single clicks reveal nearby inline markers as soon as AppKit places the caret.
When AppKit reports another click in that sequence, the text view restores the
first mouse-down's caret reveal and viewport anchor before AppKit tracks the
word or paragraph selection. This also keeps native word dragging on the
original layout. In Document mode, Option-double-click selects link text.
When AppKit reports that the reader scrolled, retire the edit's captured
scroll target and any queued viewport restore. The parse and height update
still run at the new reading position. Typing can follow the caret again
when the next edit starts.
After a source edit, retain its exact source caret while its native projection
is unchanged: hidden markers make a source-to-display round trip lossy. A new
native selection retires that edit position and resolves against visible text.
Selections requested in source coordinates also retain their endpoints when
the native projection omits part or all of the selected syntax.
Multiline insertion at the opening boundary of a scoped source editor or at
its end at EOF keeps the inserted lines in that source scope.
A split pane adopts the existing parsed presentation during construction, before
any setter can decorate the shared storage. Each pane owns its layout caches;
opening a split must preserve source attributes and avoid a full decoration pass.
A file drag inspects advertised types on hover and reads the asset on release.
Edge scrolling never moves the selection. A successful drop focuses the
receiving pane and moves only its caret. A disabled target or a source that
no longer permits copying clears the indicator without inserting anything.
AppKit owns the viewport surface lifecycle and all text-view drawing entry
points. Small documents use its native text-container origin calculation.
Above the eager-layout paragraph/byte budget, the top-aligned surface reports
its inset as its origin: the native getter resolves used bounds through EOF,
materializing offscreen fragments even for a margin update. Tests compare this
bounded calculation with native geometry; activated-app memory and interaction
checks remain required.

The container supplies the opaque page behind a transparent native text view.
Clipped, viewport-sized background and foreground views draw page ornaments
below text and hover underlines/drop carets above fragment backgrounds. Neither
receives input or owns another text surface; fragments retain glyph/object drawing.
Keep large-file layout lazy by suppressing
synthetic selection work and bounding explicit layout requests.
Attach a shared pane's scroll surface while empty, then bind the shared storage
and adopt its presentation in one content-storage editing transaction. This
establishes native geometry without sizing an entire file during attachment.
Replacing a document discards the previous buffer's queued viewport/resize repairs
before sizing the new presentation. Its shrink must not capture a reading anchor
from the old camera; ordinary edits and mode changes continue preserving anchors.

Discarding local edits restores the saved source through the same range mapping
as an external write. Each pane captures its reading position and selection
before the shared storage changes. Discard clears the undo history and does
not write to disk.

Undo remains text undo. Copy as Markdown reads the source range. Rich-text copy
is a separate explicit command. AppKit's typing undo and redo mutate the shared
storage directly. The document projects surviving fragment payloads across those
edits. The synchronous parse commit invalidates shifted layout in every pane
while keeping decoration scoped to the edited and semantically changed ranges.
Standard Copy and Cut carry visible text for other apps and exact Markdown for
paste in Downright. Hidden delimiters at a selection edge travel with a
complete selected construct. Cut removes the same source that it puts on the
clipboard, and only after the pasteboard accepts the visible text and lossless
Markdown together. Copy Section updates the parse before finding the caret's section
and leaves the clipboard intact when there is no section. Copy Code reads the
parsed body, including any fence-like lines that belong to the example. The
rendered fence bands supply the hover and click
geometry for Copy Code at both ends of a block. The viewport overlay draws hover
and copy feedback independently of TextKit's cached fence surfaces.
Code fences can open on a list item's first line. Only actual opening and
closing fence rows redirect a click into the code body.

Source mode lays out physical lines without joining hard-wrapped prose. Its
gutter and Go to Line use the parser's UTF-16 line starts, including LF, lone
CR, and CRLF. The layout keeps the original separators in storage and on disk.
The Source rail draws numbers and wrap arrows at the centers of the visible
TextKit line fragments, including wraps in the last paragraph. It never
estimates a row by stepping through the page in body-font increments.

Document commands apply source edits, reparse, and decorate inside one undo
group. Return uses the current source to continue a list in one undo step. It
keeps the bullet, quote prefix, and nesting, increments the new ordered marker,
and starts a new task unchecked. On an empty item, Return exits the list or
outdents one level. AppKit handles Return during marked-text composition.
Return reuses the parsed list structure when current. With pending edits, it
plans from a bounded window of live source starting at an unchanged block
boundary. If the context falls outside that window, it inserts a plain newline.
List indentation and ordered-list repair use this sequence:

```text
apply edit -> reparse -> plan tidy rules -> apply tidy edit
```

Find refreshes visible matches after editing without revealing hidden syntax or
scrolling the document. Closing Find clears its marks and retains the query for
Find Next. When navigating to a distant match, resolve the document height
within the renderer’s existing layout budget. Changing the active highlight
redecorates the affected paragraphs. Clearing search highlights in the normal
unfolded view preserves the layout of the rest of the document. Find in Selection
captures the active pane's source selection before the field takes focus. An edit crossing a selection boundary invalidates the
scope until the user selects text again or turns off Find in Selection.
Single Replace uses the pending Find's starting position while it is still
searching the same source snapshot. If a regex search stops at its deadline
or with an internal error, Find marks the search incomplete, Replace All
applies no edits, and cross-file search skips that file.

Tidy binds its preview to the document revision. If the source changes, Apply
refreshes the preview and waits for a second Apply.

Document Health and Compatibility apply fixes only to the source used for the
displayed report. If the source changes, Apply refreshes the report. Apply the
new fixes after reviewing the refreshed report.

The table editor stages source edits in a private draft. Done commits the active
cell, validates the original revision and table source, and applies the draft as
one undo step. Cancel drops the draft. Edit Source asks before discarding a
changed draft and reveals the original table only while its revision is current.

## File watching and snapshots

History pruning commits the reduced version indexes before reclaiming any
objects, including objects shared by several documents. If an index cannot
be read or committed, leave the objects for another pass. A failed deletion
does not count as recovered space.

Watch the parent directory with FSEvents. Do not watch only the inode; atomic
writes replace the inode. On a local disk the watcher does nothing between
events. Network and other volumes, whose changes FSEvents can miss, are also
polled. Returning to the app rechecks the open file. On an external write:

1. Read and validate the new bytes.
2. Create a content-addressed snapshot.
3. Compute text and rendered changes.
4. Project each pane’s selection and visible source line through the external
   edit. Preserve the line’s screen position across reflow and when returning
   to one pane.
   Combine changed text ranges with the semantic parser’s invalidation,
   keeping wholesale changes and retiring layout from the earliest shifted
   UTF-16 position. A later replacement cannot reuse earlier coordinates.
5. If the new text exactly matches the buffer, adopt it as the saved generation
   and clear any conflict while keeping the existing undo history.
6. If the buffer is clean and has no pending conflict, apply the new text.
7. If the buffer is dirty or a conflict is pending, show Review, Keep Mine,
   and Take Theirs for a differing external edit.

A failed read or decode keeps the buffer, saved baseline, and pending conflict
in place. The title bar shows the read failure until a successful read or save.
Take Theirs waits for a readable external version. If the file goes missing
between the conflict and the decision, show the missing-file actions and keep
the local edits. In-place navigation also waits for a successful read and decode
before retiring the current model, undo history, selection and split panes.

Dirty state compares exact UTF-16 source with the last saved generation. Returning
to that text by deletion or undo clears the edited state without writing the
file; pending external conflicts remain independent and cannot be overwritten.
Keep Mine writes the visible buffer even after undo returns it to the last saved
text. If a different external edit arrives before that save, the app presents
the newer conflict. A successful save retires watcher preparation from before
that commit. Recreate File uses the state that triggered its recovery prompt.
It creates an absent path exclusively or replaces the exact undecodable bytes
inspected for that prompt. A changed path requires a fresh decision. If the
bytes could not be read, the buffer remains available for Save a Copy.

Autosave is opt-in. Recheck the setting at write time, including on occlusion.
While either pane has marked text, wait for composition to finish before
restarting the idle deadline. Actual local source edits reset its deadline even when
the buffer is already dirty. A checkbox toggle or Task panel edit saves
immediately from a clean file-backed buffer. In a dirty buffer it follows the
normal save policy with the other edits. Discard suppresses implicit saves until a fresh source edit;
parser and presentation updates cannot re-arm saving.

Snapshots deduplicate by content hash. Retention applies the configured age,
per-document, and global byte caps without rewriting unchanged indexes; a
half-hour maintenance interval bounds long-running sessions. The newest
snapshot for each document is retained even after the document moves or its
path disappears. Reading-position state is not deleted based on path presence;
broader cleanup requires an explicit user action.

Snapshot restore is a text edit, not a hidden file replacement. Persistence
tests inject temporary support roots, and the repository gate also refuses to
run them without an isolated Application Support directory.

## Reader profiles and window restoration

Opening or closing a split preserves editor focus without stealing it from
another control. Closing the document records the active pane’s selection.
An interrupted swipe hands the page back on window deactivation or a new
physical gesture. A change notice fades only on entry and dismissal; refresh
or hover cancels any older dismissal, and Reduce Motion skips both fades.

The active Reader Profile lives in per-document reading state. Each style-sheet
rebuild starts with the selected theme and Typography settings, then applies the
profile’s width, type scale, and motion preference to both panes. Revert in the
profile picker restores the profile or Typography settings in use when it opened.
Custom profile changes read the shared list from disk, apply the change by ID,
and refresh the picker from the saved list.

SIGTERM requests a normal AppKit quit on the main queue. The dirty-document
prompt can wait for the reader, and Cancel or a failed save leaves the app open.
The watchdog forces exit after 30 seconds if the app stalls before it can prompt
or accept the quit. The prompt disables the watchdog for the rest of that quit
attempt, including synchronous saves. Approved quits save the window session
through the same callback as Cmd-Q and Sparkle.

A saved frame larger than the screen its title bar is on comes back within that
screen, keeping its top edge where it can. A frame that fits keeps its
position, even partly off-screen, and a frame whose title bar is on no screen
is centred on the main screen.

Session restore gives every document a window in its tab group with the
document's name, folder, and path, and nothing else. The toolbar and interface
are built and the file is read when `DocumentTabs.select` picks the tab or the
window first becomes key or visible; the selected tab of each restored group is
built during restore. Until then the
controller handles window delegate calls only to build or to close, and
`documentURL` and `mode` keep the document in the saved session. A file that
can't be read when its tab is first shown is reported, and the tab closes.

## Vertical tabs

AppKit owns the tabs. With **Vertical tabs** on, each `DocumentWindow` hides the
tab bar AppKit mounts as a bottom titlebar accessory, and its
`DocumentWindowController` shows a `VerticalTabsView` of the window’s tab group.
Switching, reordering, moving between windows, full screen, and session restore
stay with AppKit. Turning the setting off unhides the same accessory.

`rootView.documentArea` is the part of the window the page, split view, status
bar, and Find use. The list changes only that guide’s leading or trailing
constant. `DocumentTabObserver` exists only while the setting is on and
coalesces title, edited-state, and tab-group changes into one reload per turn.
These settings post `Preferences.verticalTabsDidChange` instead of `didChange`,
which would restyle every open document.

A row's icon draws a `DocumentSketch`, the kinds and lengths of the first dozen
blocks in the parse the document already has. It is taken with the rest of the
row on those reloads, so typing does no icon work and an icon catches up on
save or when another tab comes forward. Dragging the list's edge saves its
width only when it is let go.

The collapse button is inside `ToolbarDocumentIdentityView`. Toolbars sharing an
identifier mirror inserts and removals by position, so a toolbar item for it
would drop other windows’ items.

The identity measures its title, folder, and state between 120 and 360 points,
plus the collapse button. A toolbar item measures a custom view only when it is
inserted, so each change also sets the item's minimum and maximum size.

Re-inserting a tab group’s selected window makes AppKit select and show another
one. `DocumentTabs.move` steps the neighbours over a selected tab instead.

## Workspace and path resolution

Local document links resolve URL encoding and heading fragments separately from
filesystem paths. The text surface routes native link activation through the app
so Launch Services cannot independently open the same click. In-place navigation
checks the same file-identity registry as ordinary opens. An already-open
destination selects its existing tab or window and resolves a linked heading
there. Discard in a navigation prompt drops the origin's unsaved edits and undo
history, including when the destination opens in another tab during the prompt.
Each tab keeps its own Back/Forward trail. In-place history hops commit
only after a successful open and restore semantic reading anchors across files.
Within a document, Back/Forward moves the active split pane only.
If a history destination is already open in a different tab, that tab receives
the saved anchor and both history cursors stay with their own documents.

The CLI delivers `--edit`, `--line`, and `--review` to the selected app bundle
through a `downright-cli:` URL, which Launch Services delivers on cold and warm
opens. Any app or web page can open such a URL, so it carries only a random
handoff ID. The request itself (local file paths and presentation options) is
written by the CLI to a one-shot, owner-only file in the per-user temporary
directory. The CLI fails before writing a request larger than 256 KiB after
encoding. The app consumes the file and uses the ordinary open registry for
valid requests up to the same limit. It accepts only private regular files
owned by the user and no more than two minutes old. A URL without a valid
handoff file does nothing. When `down` itself runs inside an App Sandbox
(spawned by a sandboxed app or agent), its temporary directory is its
container's `Data/tmp`. The URL then also names that container ID, and the app
looks only in `~/Library/Containers/<id>/Data/tmp`, with the same checks.
The public `downright://` handler validates the URL and opens the local file
through the same registry. The initial document read uses the validated
descriptor, and Review reads a sidecar only after the same local-file checks.
See [Integration contracts](INTEGRATIONS.md) for the public URL rules.
Go to Line and both handoff handlers use the parsed source's
one-based line index, which recognizes LF, CRLF, and lone CR even within the
same document.

The Workspace panel builds its Files tree from one index snapshot per scan.
Only folders with indexed Markdown files appear. Sibling folders come before
files and both use Finder sort order. The panel remembers expanded folders by
relative path and reveals each new current file in the tree.

The default workspace root follows the current document's folder when the
document moves outside the root. Containment compares the standardized,
symlink-resolved path components. Navigation inside the current root reuses
the index and refreshes the current file and its backlinks. A folder chosen
from the header stays the root until the reader chooses another or closes the
panel. An untitled document can browse a chosen folder.

The workspace index and search decode bounded file reads using the editor's
decoder. Result ranges use the editor's UTF-16 source offsets, and line numbers
count LF, CRLF, and lone CR in mixed-ending files.
Clearing the workspace query removes its results immediately and cancels the
active search without starting another scan.

Path tokens resolve relative to the document directory and then the git root.
Existing files open in the user's editor at the requested line. Missing paths
use a dotted red underline and do not run a command.

## AI boundary

The AI boundary is a small adapter owned by the app layer. The default adapter
is disabled. Optional on-device Apple Intelligence receives only user-selected
local text and returns text for review. It cannot block parser, renderer,
watcher, save, or navigation work.

No remote model, telemetry, or background prompt runs in the core path. A
future provider must be explicit, opt-in, and separately reviewed.

## Quick Look and Spotlight

The filesystem Spotlight importer lives at
`Downright.app/Contents/Library/Spotlight`. Its `schema.xml` declares only
title, text content, keywords, and kind. It extracts metadata from unopened
Markdown files, while `CoreSpotlight` remains the fast path for documents the
app has already opened. When the file fits the importer's 2 MiB input limit,
the app derives metadata from its current parsed snapshot and sends only the
metadata value to the indexing queue. Larger files retain the bounded importer
path; opening a document must not trigger a second full AST for indexing.

Quick Look and thumbnail targets share parser, theme, and render contracts but
have strict limits:

- Poll resident memory and fall back to plain text above 60 MB.
- For files above 2 MB, render an initial block set and show Open in App.
- Render math, Mermaid, and images only when in the viewport.
- Keep preview work below 400 ms and 60 MB peak.

The host app must be launched once before the extensions register. Xcode is
needed to bundle the `.appex` targets; the Spotlight importer is bundled by
both the SwiftPM and Xcode paths.

## Concurrency and effects

Keep parsing, AST diff, text diff, and policy helpers pure where possible.
Perform AppKit layout and text-storage mutation on the main actor. Give file
watch callbacks a clear lifecycle and stop them when the document closes.
Cancel stale parse and render work before applying newer results. Apply results
only when their document revision still matches the active revision.

## Failure handling and tests

Use plain text fallback when decoding or rendering fails. Never overwrite the
source because a decoration pass failed. Test byte identity, source ranges,
external writes, dirty-buffer conflicts, scroll anchoring, hidden markers,
zoom, folding, find, tasks, paths, Quick Look limits, and accessibility.

If a settings or reader profiles file can be neither read nor backed up, the
app holds writes until a fresh load reads or backs up the original. A settings
change can still take effect for the current session. The profile picker
updates its saved list only after the write succeeds. The themes watcher
reloads the folder after reattaching so existing theme files load without
another filesystem event.

Performance gates are defined in [PERFORMANCE.md](PERFORMANCE.md). The
implementation must pass `Scripts/check.sh` and the release benchmark before a
phase is complete.

CI streams source-test progress while retaining the complete scratch-specific
log. If the test phase remains running, a diagnostic helper captures its own
descendant process tree and test/compiler stacks. This distinguishes compilation
stalls from runtime waits without changing test deadlines, exit status, or budgets.

Shared-pane parse commits capture each pane's reading anchor before either pane
decorates their shared storage. Projected edit anchors and explicit pixel locks
take precedence. Anchor gaps are measured in document-view coordinates; convert
restored and navigated targets to clip coordinates before scrolling. Native
TextKit document views can have fractional frame origins, so those coordinate
spaces are not interchangeable. Navigation that moves the viewport replaces
the saved positions for both queued height repair and responsive reflow.
An animated jump carries its source destination through reflow. An already-visible
jump leaves queued repairs intact. Deferred chrome repairs expire when the reader
scrolls, navigates, or opens a different document.

The default capture is line-accurate: it names the first laid-out visible line,
falling back to the containing paragraph only before TextKit has laid the
viewport out. A restore that moves the clip interrupts any in-flight scroll
spring; a no-op restore does not. Semantic anchors are the only restore in
chrome repairs — no raw pixel Y is layered over them. Undo and redo capture
each pane's anchor before storage changes and project it through the inverse
edits. The undo lock suppresses caret re-anchoring and typewriter trips. It
restores the projected anchor when edits shift the reading offset, and uses
the previous pixel position when the offset stays fixed or a whole-buffer
replacement removes the anchor. Both get the same deferred repair as a local
edit. A typewriter spring in flight at a reparse commit is retargeted against
the new display map instead of keeping its pre-reparse pixel target. Theme
and text-size changes restore
synchronously like configuration changes. Zoom, fold, and search-unfold
capture and restore around the elision rebuild, and a fold settles the frame
height with that anchor. Above the eager-layout budget, a restore whose
target would clamp against the estimated frame height first measures the
laid-out document end (one bounded range at EOF) and extends the clamp to it.
A responsive measure change takes effect in the container immediately but
coalesces its wholesale rebuild to the end of the live resize (with a short
idle debounce for divider drags). The flush restores the anchor held for that
burst unless keyboard or pointer input moved the camera meanwhile. Scrolling,
navigation and edits re-target or retire that anchor themselves, so a point of
clip movement while layout settles never counts as the reader moving.
Inline image arrivals debounce into one rebuild per burst. Block-image arrivals coalesce into one height repair that can
shrink a placeholder's scroll range. Large documents retain viewport-scoped
layout. Explicit navigation and document replacement retire the scroll-settle
coalesce. Caret reveal invalidates only the old and new caret paragraphs.

Activated-app acceptance writes a per-run `.xcresult` under its scratch directory.
CI retains that result bundle so screenshots and native interaction evidence can
be reviewed against the exact tested host.
The native editor journeys inspect WindowServer screenshot pixels inside each
prose viewport, excluding chrome and margin controls, and read AppKit's native
scrollbar for link/history positions. Diagnostic `cacheDisplay` captures are
kept out of that user-path acceptance; a PNG's existence or size does not prove
that the document was visible.

The UI-test runner also hosts framework lifecycle windows covering initially
empty storage, mounting before load, and zero-sized viewports that later resize.
These inspect WindowServer pixels and record native observer/viewport state;
they isolate rendering lifecycle failures without adding alternate app paths.
The activated-app journeys remain required for the actual document host.

## Image presentation

Inline images and linked badges use source-addressed display substitutions.
Safe HTML paragraph joining and image dimensions affect only presentation;
source bytes and source UTF-16 coordinates remain authoritative. Async arrivals
coalesce a refresh that preserves selection and the semantic reading anchor.
Physical lines containing only direct Markdown images keep independent image
fragments even when adjacent lines form one Markdown paragraph. Those line
breaks are not reflowed; prose images, linked badges and same-line rows stay inline.
Block-image measurement never starts a load. Drawing requests pixels once per
pending fragment; compact local-image dimensions survive bitmap-cache eviction
so offscreen layout remains stable within the existing pixel budget. Once local
dimensions are known, decoding targets the fitted picture rather than the full
column width, including in wide documents. Offscreen TextKit rendering surfaces
do not request pixels until their picture intersects the view's viewport. Local
decode failures become missing-image presentations and can recover on a later
draw after the file is repaired.
Local raster images use their full orientation-corrected dimensions for layout.
If either source dimension is unavailable or invalid, layout uses both dimensions
of the transformed thumbnail. The explicit thumbnail bitmap representation keeps
cache admission based on decoded pixels.

The renderer never makes network requests. View > Load Remote Images installs
a host-owned loader for the current Mac document; opening another file revokes
that choice. Quick Look never installs a loader. HTTPS responses are limited
while receiving, requests carry no cookies or credentials, and SVG rasterization
uses native AppKit. Animated pictures begin as stills with native Play/Pause
controls and decode only the next frame at the displayed size. Hidden or
inactive views pause; Quick Look remains still.

Play applies to one image occurrence in a pane. Character edits move its
UTF-16 syntax range with the source, and each parse confirms the image still
exists at that range with the same destination. Untouched visible images keep
their player. Scrolling away or revealing the source parks playback until that
image is rendered again. Editing or removing the image syntax, changing its
destination, and opening another document clear the affected playback state.

## Localization

Localization lives strictly at the app (`DownrightApp`, via `L10n`) and Quick Look
(`DownrightQL`, via `QLL10n`) UI boundaries. `MarkdownCore`, `MarkdownRender`,
the `down` CLI, Spotlight importers, and exporters never localize.

- **Adding strings:** Wrap user-visible UI, menu, alert, tooltip, and
  accessibility copy in `L10n.tr(...)` (or `QLL10n.tr(...)`), using `context:`
  when the same English word has distinct meanings. English source text is both
  the key and fallback — keep `en.lproj/InfoPlist.strings`, never add a
  duplicate `en.lproj/Localizable.strings`. Add matching entries to
  `zh-Hans.lproj/Localizable.strings`. `Scripts/check-localization.py` (missing,
  unused, duplicate, or format-mismatched keys, allowing positional reordering
  such as `%1$@`) and `Scripts/lint-localization.py` (unwrapped UI literals with
  `Scripts/l10n-lint-allowlist.json`) enforce sync in `Scripts/check-fast.sh`
  and `Scripts/check.sh`. `DOWNRIGHT_LANGUAGE` is read once at launch and
  accepts `en`, `zh-Hans`, `system`, or `pseudo` (bracketed ~40% expansion for
  truncation audits).
- **Canonical values:** Document source, review sidecar defaults, generated and
  exported filenames (`Untitled.md`, `.html`, `.pdf`), HTML/PDF exports,
  clipboard content (including copied update diagnostics), CLI output,
  Spotlight metadata, and saved preference/theme/profile identifiers remain
  locale-neutral. All user-visible date, relative-time, number, byte-count, and
  list formatters, plus Command Palette and keybinding display sorting (Pinyin
  under `zh-Hans`), follow `L10n.locale` / `QLL10n.locale` rather than the
  system locale alone.
- **Language resolution:** `zh-Hans*`, `zh-CN`, and `zh-SG` resolve to
  `zh-Hans`; `zh-Hant`, `zh-TW`, `zh-HK`, and `zh-MO` resolve to `en` unless
  `zh-Hans` appears ahead of English in preferred languages. When the in-app
  setting is `System Default`, launch does not overwrite `AppleLanguages`, so
  macOS per-app language overrides stay intact. Quick Look reads
  `PreviewAppearanceStore.language` and falls back to `Locale.preferredLanguages`
  before the host app has ever launched.
- **Switching while running:** Menus, context menus, Settings, the Start
  window, and newly opened panels, alerts, or Quick Look previews update
  immediately. Already-open document windows and an already-open Quick Look
  preview update when reopened. macOS system panels (`NSOpenPanel`,
  `NSSavePanel`, Print, Share) and Sparkle dialogs follow `AppleLanguages` and
  update on the next launch.

## Reviewing individual external changes

The review inspector pairs the original UTF-16 hunk ranges with a generation
identifier. Highlights use display anchors only. Keep replaces one range of
the review baseline, while Restore edits the corresponding source range through
the document undo manager. Both require the current comparison, an unchanged
editor snapshot, no conflict and a matching disk inspection. A changed buffer
disables decisions. Existing save-time checks still protect the actual write.

A partially accepted comparison can differ from every real file version.
SnapshotStore retains one such object per document under its ordinary pruning
limits, excluding it from the visible version list. Keep waits for the object and index writes
before adopting a new hash, so an immediate close and reopen retains the comparison.
A failed write leaves the passage undecided. Comments recheck the same generation
and disk bytes when the sheet closes. Taking the disk version after a conflict
recomputes the remaining changes against the reader's review baseline.
