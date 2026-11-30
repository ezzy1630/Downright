# Read and edit Markdown

Downright opens a Markdown file as a rendered document and lets the user edit
the same source, undo changes, or use two panes.

## Sub-features

- `editor-modes` switches between Document and Source and keeps editing live.
- `editor-bytes` preserves mixed line endings when showing source.
- `editor-split` provides two interactive panes for one document.

## How to get to it (user POV)

- Open a Markdown file. Use the **Document** and **Source** toolbar controls.
- Use **Window → Split View** with a document open.

## Driving it with XCUITest

Use `app-acceptance` and its disposable Markdown fixtures. Read these cases in
[DownrightActivatedAppTests](../../../../Tests/DownrightUITests/DownrightActivatedAppTests.swift).

- `testActivatedBundleRendersAndKeepsSourceEditingLive` checks visible prose, then clicks Source, types, undoes, and returns to selected Document mode.
- `testSourceRendersMixedLineEndingsWithoutChangingTheFile` checks visible source and exact fixture bytes after switching modes.
- `testSplitViewCreatesTwoInteractiveDocumentPanes` uses the Window menu, exercises the panes, and closes Split View.

## Gotchas

- The activated mode-switch smoke and the byte-preservation case prove
  different outcomes. Use the byte comparison for a source-preservation claim.
- For selection, caret, and scroll regressions, use the real input and
  assertions provided by [NativeUIDriverTests](../../../../Tests/DownrightAppTests/NativeUIDriverTests.swift).
