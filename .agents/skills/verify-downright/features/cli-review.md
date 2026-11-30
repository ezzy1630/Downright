# Open a review from the CLI

The bundled `down` command can open a document in the running app, jump to a
specific line, and open its Review panel.

## Sub-features

- `cli-review-reopen` reuses the document already open in Downright.
- `cli-review-new` opens another file in the running app.

## How to get to it (user POV)

- With Downright running, invoke the bundled binary on a disposable document
  with a target near the end of the file. For the acceptance fixture, use
  `"$app/Contents/MacOS/down" open --line 100 --review "$fixture"`.

## Driving it with XCUITest

Use `app-acceptance`. In
[DownrightActivatedAppTests](../../../../Tests/DownrightUITests/DownrightActivatedAppTests.swift),
read `testBundledCLIReopensRunningDocumentAtRequestedLineInReview` and
`testBundledCLIOpensNewDocumentInRunningInstanceAtRequestedLineInReview`.
They run the bundled CLI, require exit zero, and check the destination window,
its Review status and scroll position near the line-100 heading. The tests
retain a screenshot and check the expected window or tab count.

## Gotchas

- CLI exit zero establishes handoff. Use the app assertions for the destination.
- Use the absolute path to the binary in the intended app bundle. A PATH alias
  can resolve to the installed build.
