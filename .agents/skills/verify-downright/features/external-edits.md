# Review external edits

When another process changes a file with unsaved local edits, the user can
compare versions and choose which content to keep.

## Sub-features

- `external-review` presents a conflict while preserving the local buffer.
- `external-keep` writes the visible editor contents, even after undo.
- `external-take` loads the external version and discards unsaved local edits.

## How to get to it (user POV)

- Edit a disposable open document. Atomically replace it from a second process
  before the local edit saves.
- Use **Review**, **Keep Mine**, or **Take Theirs** in the conflict banner.

## Driving it with XCUITest and a disposable file

- In `app-acceptance`, read `testKeepMineAfterUndoSavesTheVisibleVersion` in
  [DownrightActivatedAppTests](../../../../Tests/DownrightUITests/DownrightActivatedAppTests.swift).
  It types in Source mode, atomically rewrites the file, undoes the local
  change, clicks Keep Mine, and checks that the banner disappears and the disk
  bytes equal the visible text.
- For Review or Take Theirs, recreate the conflict on an isolated native
  session. Verify that Review compares the two versions while the local buffer
  remains intact. In a fresh conflict, click Take Theirs and check that the
  editor and disk match the external bytes. Record these results separately.

## Gotchas

- Undo to the last saved text can clear dirty state while a conflict is pending.
- For a second external generation, check the stale-choice case in
  [DocumentDirtyStateTests](../../../../Tests/DownrightAppTests/DocumentDirtyStateTests.swift).
