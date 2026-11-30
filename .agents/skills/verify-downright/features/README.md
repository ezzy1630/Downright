# Downright verification map

Use the [verification skill](../SKILL.md) to select the checkout, runner, and
evidence directory. Start with a disposable document and the exact build under
test. The native CI job supplies its own fixtures and app state. Consult the
[native UI testing contract](../../../../Docs/UI-TESTING.md) when a journey
needs a new AppKit or XCUITest case.

- [Read and edit Markdown](editor.md) covers mode switching, undo, byte preservation, and Split View.
- [Review external edits](external-edits.md) covers dirty-buffer conflicts and saving the visible text.
- [Open a review from the CLI](cli-review.md) covers line navigation and running-app handoff.
- [Export HTML](html-export.md) covers the save panel and export of the live editor buffer.
- [Preview and thumbnail in Finder](finder.md) covers both installed extensions.

Record which entry point actually ran. Keep component tests, packaged-host
tests, and Finder acceptance distinct.
