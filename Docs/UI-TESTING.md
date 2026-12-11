# Native UI testing

Use the in-process driver for document interaction you can express as AppKit input and verify against the window or document. It opens real controllers and uses the same TextKit layout, source mapping, responder chain, and model as Downright. It runs in the source gate on macOS with a WindowServer session. Nothing a test opens reaches the screen: the test bundle makes every window transparent, deaf to the desktop pointer, and unable to activate, however the test shows it. `DOWNRIGHT_SHOW_ON_SCREEN=1` turns that off for a run the owner asked to watch. It doesn’t need Automation Mode or Accessibility permission.

Use the activated XCUITest suite on hosted CI for behavior that depends on a packaged, foreground app, system dialogs, or another process. Use manual QA for judgments like material legibility or animation quality, and for hardware and OS combinations the automated lanes can’t exercise. See [CI and test evidence](CI.md) for the supported gates.

## Run a focused test

```bash
Scripts/test.sh --filter 'Native(UIDriver|RenderInput|PreviewInput)Tests'
```

`Scripts/test.sh` uses the source gate's toolchain flags and a disposable
Application Support directory. It fails when no tests ran, and when a Swift
Testing run started but never printed its completion summary: AppKit event
posting can stop the SwiftPM runner early while it still exits 0
([Swift runtime issue](https://github.com/swiftlang/swift/issues/91716)).
Run `Scripts/check.sh` for the authoritative check.

## Driver API

In `DownrightAppTests`, use a main-actor test and the scoped fixture. Extra files sit alongside the document for relative links and images. The fixture closes the window and removes its files when the body finishes, including on a thrown error.

```swift
@Test @MainActor
func selectsRenderedHeadingExactly() async throws {
    try await UIDriver.withDocument("# Title\n\nBody\n") { ui in
        try ui.doubleClick(onText: "Title")
        ui.check(ui.selectedSourceRange == NSRange(location: 2, length: 5),
                 "Expected the five heading characters at source UTF-16 offset 2")
    }
}
```

| API | Behavior |
| --- | --- |
| `UIDriver.withDocument(_:mode:files:run:)` | Opens disposable Markdown in a real `DocumentWindowController`. |
| `click(onText:modifiers:)`, `doubleClick(onText:)`, `drag(fromText:toText:)` | Resolve explicit visible source text through TextKit. Drag presses inside the first match's first glyph (which resolves to the boundary before it, clear of the margin rail) and ends after the second. A drag that would start outside the editor fails and names the view under the point. |
| `point(atSourceOffset:in:)`, `point(onText:)` | Locate a UTF-16 insertion boundary or the interior of a glyph. A target must be in the visible viewport. An explicit pane can be selected in Split View. |
| `hover(onText:)`, `scroll(lines:)`, `resize(width:)` | Dispatch pointer movement or a pixel-wheel event (a phased trackpad gesture with `trackpad: true`) at the current document, or change the native window’s content size. |
| `type(_:)`, `press(_:modifiers:)` | Send key-down and key-up to the window. `type` sends graphemes as event text. Use a named key for Return, Delete, Escape, and arrows. |
| `source`, `selectedSourceRange`, `selectedSourceText`, `isDirty`, `window` | Observe the live document and window. Selection offsets are always UTF-16 source positions. |
| `wait(until:_:)` | Await an observed condition with a one-second deadline and a specific failure description. Use a completion or notification when one is available. |
| `snapshot()`, `check(_:_:)` | Read an AppKit content bitmap as PNG data or record a Swift Testing issue and retain the first failure bitmap. Errors thrown inside the fixture also trigger capture. Set `DOWNRIGHT_UI_TEST_ARTIFACTS` to collect images in a specific directory. Under `Scripts/ci-report.py` (as in CI) they go to `ui-failures` in the evidence directory, which CI uploads; otherwise to `downright-ui-failures` in the system temp directory. |

`WindowInput` is also available in renderer and Quick Look tests. Those tests install the view or view controller and own window and file teardown. Events use `NSWindow.sendEvent`. For selection and native control tracking, the bridge supplies drag and mouse-up events when AppKit asks that window for them. It also keeps AppKit’s repost of those same events in the fixture. For hover, AppKit’s ordinary synthetic mouse move goes through the registered tracking owner. WindowServer-generated entered/exited transitions, physical cursor changes, and cross-window pointer handoffs remain activated acceptance surfaces.

For multi-click selection, resolve the window point once and use `input.click(at:count:modifiers:)`. Each mouse-down keeps that point and has the next click count. The driver timestamps the sequence before dispatch so time spent in AppKit’s first tracking loop cannot lengthen the gap between clicks. Use count three for paragraph selection and Option in Document mode to select link text. `input.doubleClickAndDrag(from:to:)` drags during the second click’s native tracking loop.

Set `DOWNRIGHT_UI_TRACE_INPUT=1` on a hosted Mac to print wheel routing and centered-formula click details even on passing runs. The trace records delivery to the fixture’s editor and scroll view. The formula test also records the selection and fragment frame after the first click while preserving the original window target for the rest of the sequence.

Use `input.sendAction(_:to:)` for Undo, Redo, Copy, Cut, and Paste. These menu commands normally resolve against the system key window. Supplying the fixture window or its actual first responder runs AppKit’s action dispatch without requiring system focus. Use `input.withPrivatePasteboard` for clipboard tests. This scope supplies a real named pasteboard in place of the general pasteboard inside the test process. Settings tests exercise real controls, notifications, and support-directory persistence. The test-only bridge suppresses the mirrored global Quick Look writes while the source gate runs.

Typography tests choose an item and dispatch the real popup action. AppKit’s native popup menu tracking and keyboard menu targeting require activated coverage. A bitmap from `cacheDisplay` covers the view-tree drawing path. Desktop compositing, animation frames, and the accessibility tree of the packaged app have their own acceptance surface.

The editor race tests dispatch the wheel to the editor, move the non-key window’s
clip in the same turn, and measure the source line at its actual destination.
The activated suite exercises wheel displacement through WindowServer and types
at the new reading position. Table and Tidy transaction tests use native
controls in an unattached window. The activated suite exercises the real sheets.

## Turn a report into a driver test

1. Reduce the report to a short Markdown fixture, an actual gesture, and the expected source or visible state. Capture the exact UTF-16 range, dirty flag, disk bytes, or viewport anchor that identifies the bug.
2. Put the test in the lowest suite that can exercise the real boundary. Use the app driver for document, settings, and file interactions. Host the renderer or Quick Look view directly when the app shell is irrelevant.
3. Resolve targets from the actual text layout or a view’s bounds. Send input through the window. Check the expected state without setting selection, editing the storage, or calling the subject’s event handler as fixture setup.
4. Run the check on the buggy source and confirm the assertion fails. If the fix belongs to another lane, leave the regression disabled with the issue or owning change in the reason. Enable it when that change lands and run the full gate.

## Activated coverage kept in CI

The current activated suite remains intact. Its link and navigation, split-pane editing, dirty-state reversal, and inline image source-preservation journeys now have source-gate counterparts. Each activated case still exercises the extra packaged or foreground surface below.

| Activated coverage | What CI still exercises |
| --- | --- |
| Plain and encoded links, Back and Forward | Real cursor arrival, native menu targets, foreground window identity, and compositor readback of the destination heading. |
| Split View and clean-close cases in Document and Source modes | Window menu tracking, packaged accessibility state, and the presence or absence of a real save alert on close. |
| Unterminated prose and the activated render/edit smoke | First launch, toolbar controls and accessibility, composited prose, and real keyboard undo targeting. |
| Inline image animation, many images, and adjacent image rows | Play/Pause controls, restart behavior, and image pixels that remain visible during real pointer movement. |
| Last-document-close preferences | App lifecycle and actual switching, staying open, or termination. |
| HTML export | User interaction with the system save panel service and exported file readback. |
| Production updater | Packaged Sparkle, signed feed, release configuration, and foreground dismissal. |
| Star suggestion cases | Active-app sampling, idle timing, foreground focus, native dismissal and resize, and retirement across relaunch. |
