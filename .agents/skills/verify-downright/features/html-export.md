# Export HTML

Downright can export the text currently in the editor to a separate HTML file.

## Sub-features

- `html-save-panel` creates HTML at the destination chosen in the save panel.
- `html-buffer` exports the live Markdown buffer and leaves it editable.

## How to get to it (user POV)

- With a document open, choose **File → Export HTML…** or press **Control-Command-E**.

## Driving it with XCUITest

Use `app-acceptance` and read `testHTMLExportThroughSavePanelPreservesEditedMarkdown`
in [DownrightActivatedAppTests](../../../../Tests/DownrightUITests/DownrightActivatedAppTests.swift).
The case types new Markdown in Source mode, invokes the shortcut, selects a
disposable folder, and clicks the enabled Save button. Check that HTML contains
the edited heading and that the sibling link ends in `.html#details`. Check the
editor text and original Markdown file separately.

## Gotchas

- Switching focus to the save panel can autosave the user's Markdown edit.
  The case allows that generation and still checks that export-specific
  rewrites only appear in the HTML.
