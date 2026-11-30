# Preview and thumbnail in Finder

Finder displays a rendered Quick Look preview of Markdown and generates a
separate thumbnail for the file.

## Sub-features

- `finder-preview` shows a rendered document on Spacebar.
- `finder-thumbnail` produces a fresh Markdown thumbnail in Finder.

## How to get to it (user POV)

- In Finder, select a Markdown file and press Space.
- In Finder icon view, enable icon previews and inspect a fresh Markdown file.

## Driving it with Finder

Use a permitted native session with the exact installed Xcode bundle. Follow
the [Quick Look contract](../../../../Docs/QUICKLOOK.md) and run the skill’s
Doctor against that bundle. Confirm both extensions are registered to its path.
Use a fresh Markdown copy with a distinctive heading and body.

- **Preview.** After startup settles, select the file and press Space. Capture
  the rendered heading and body in the Finder preview, then close it.
- **Thumbnail.** Use a fresh filename, enable icon previews, and use a size
  large enough for real text (at least 72 pt). Capture the generated thumbnail
  in Finder and compare it with the fixture content.

## Gotchas

- A cache hit can display an older thumbnail. Use a fresh file.
- `qlmanage` output and passing extension component tests are supporting
  evidence. Record the installed Finder preview and thumbnail independently.
