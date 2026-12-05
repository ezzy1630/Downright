## What this changes


## Why this way


## Checks

- [ ] Relevant checks pass on the final revision, with the run linked below
      (see `Docs/CI.md`). Use `Scripts/check.sh` for the source gate; bare
      `swift test` can silently run zero tests on Command Line Tools machines.
- [ ] New behaviour has a test, or the reason it cannot have one is in the
      description.
- [ ] No new compiler warnings.
- [ ] Anything this change adds that must stay in sync with other code has a
      check that fails when it drifts (see `CONTRIBUTING.md`).
- [ ] Cross-cutting changes link the issue where scope was agreed.
- [ ] User-visible changes appear under `[Unreleased]` in `CHANGELOG.md`, or
      in the matching version section when preparing a release
      (see `Docs/RELEASE.md`).


## If it touches the render or storage path

- [ ] Round trips stay byte-identical — the text storage still holds the file's
      exact bytes and decoration mutates no characters.
- [ ] `RUN_DRBENCH=1 Scripts/check.sh` passes the automated budgets in
      `Docs/PERFORMANCE.md`; relevant native acceptance passes as well.
