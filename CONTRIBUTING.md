# Contributing to Downright

Downright is a native macOS Markdown reader and editor. Contributions should
keep the product file-first, source-preserving, offline by default, and useful
for ordinary Markdown files that people and coding agents change together.

## Before you start

Open an issue before building anything cross-cutting: a new language, a new
dependency, a new setting or subsystem, or a change that spans much of the
app. Agree on scope and ongoing maintenance there first; a large pull request
that arrives unannounced may be closed or sent back for changes it could have
avoided.

## Before opening an issue

- Search existing issues and read [README.md](README.md) and the known gaps
  in [Docs/ARCHITECTURE.md](Docs/ARCHITECTURE.md#known-gaps).
- For rendering problems, reduce the document to the smallest Markdown that
  still fails.
- For external-write problems, describe the original file, the process that
  changed it, and whether there were dirty local edits.
- Never attach private documents, credentials, or unredacted crash logs.

Security vulnerabilities belong in [SECURITY.md](SECURITY.md), not a public
issue.

## Build and test

Requirements: macOS 14 or newer, Xcode or the Command Line Tools, Swift 6
toolchain, and `xcodegen` for the complete app bundle.

Use the repository gate rather than bare `swift test`:

```bash
Scripts/check.sh
```

For the complete installed app and Quick Look extensions:

```bash
Scripts/bundle-xcode-app.sh
APP_SOURCE=.build-xcode/Build/Products/Release/Downright.app Scripts/install.sh
Scripts/check-app.sh
```

Changes to rendering or storage should include a focused regression test and
must preserve the source file's exact bytes. Changes to external-write review
should cover clean and dirty local-edit states.

## Writing tests

Test placement, the UI driver, disposable-document practice and the test
honesty gate live in [Docs/CI.md](Docs/CI.md) ("Writing tests", "Evidence
by surface") and [Docs/UI-TESTING.md](Docs/UI-TESTING.md). To run one
suite: `Scripts/test.sh --filter SuiteName`. Reduce bug reports to the
shortest failing action sequence on a disposable document, confirm the
test fails for the reported reason before the fix, then rerun it after.

## Pull requests

Describe the user-visible problem, the invariant the change preserves, and the
checks you ran. Keep commits focused. Update `CHANGELOG.md` under
`[Unreleased]` for user-visible behavior, and include screenshots or a short
recording only when the change is visual and the document itself cannot prove
it.

If your change creates something that must stay in sync with other code (a
translation table, a generated file, a mirrored list), include the check that
fails when it drifts. Keeping it in sync must not depend on anyone
remembering.

New user-visible UI text goes through `L10n.tr` (or `QLL10n.tr` in Quick Look)
with a matching `zh-Hans` entry, enforced by `Scripts/check-localization.py`
and `Scripts/lint-localization.py` in `Scripts/check-fast.sh` and
`Scripts/check.sh`.

Do not add a sync service, vault database, plugin runtime, remote model
dependency, or chat panel without first changing the product contract and
architecture documentation.

## Releases

Merging to `main` does not publish. Release authorization, the exact-commit
dispatch, and every publication gate live in [Docs/RELEASE.md](Docs/RELEASE.md),
with cadence and check boundaries in [Docs/CI.md](Docs/CI.md).
