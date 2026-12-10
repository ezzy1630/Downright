# Integration contracts

## Current stable entry points

- `down FILE` opens a file in Downright.
- `down open --line N FILE` opens at a one-based line.
- `down open --reveal FILE` opens Finder and does not require Downright.app.
- `down open --review FILE` opens Live mode with the local Review panel.
- `down link FILE [--line N]` prints a `downright://` link without starting the app.
- `down doctor [--json]` reports installation and integration state without
  changing it.

## `downright://` handoff

Use a Downright link from another app to open a saved Markdown file on this Mac:

```text
downright://open?path=%2Fabsolute%2Fpath%2Fto%2Ffile.md&line=42&review=1
```

Choose **File → Copy Link to Document** or run the same command in the Command
Palette to copy a link. It includes the caret’s one-based source line when the
caret is past line 1. Already-open files go to their existing tab or window.
`line` uses the same navigation as `down open --line`. `review=1` opens Live
mode with the local Review panel.

Downright opens valid links directly after macOS delivers them. Browsers
provide their own external-app confirmation. Downright adds no confirmation
for a local open, including calls from native apps and launchers. The sender
is untrusted regardless of how the link was delivered.

- The authority must be exactly `downright://open`. URL paths, fragments,
  credentials, ports, duplicate keys, and unknown keys are rejected. The
  supported query keys are `path`, optional positive decimal `line`, and
  optional `review=1`.
- Query values are percent-decoded once. Encode reserved path characters
  such as spaces, `#`, `&`, `+`, and `%`. Downright treats the path literally
  without shell expansion or command execution. It must be absolute and may
  contain neither control characters nor a network-style `//` prefix.
- The resolved target must be a readable, regular Markdown file on a
  mounted local filesystem. Symlinks and `..` resolve before the final file
  type check. Downright skips network volumes, automounts, and cloud
  placeholders. A link opened with Review uses the same local-file checks
  for its review sidecar.
- URL size is capped at 4 KiB. Downright keeps one public link per delivery
  and one during startup. It tries at most one every two seconds. Rejected
  links get no dialog.
- The link can only open and navigate. It cannot grant file or folder trust,
  enable remote images, save a document, export, install, change settings,
  or send data. The private `downright-cli:` handoff used by `down open`
  still requires its one-time request file.
