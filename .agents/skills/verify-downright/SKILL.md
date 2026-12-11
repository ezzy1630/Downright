---
name: verify-downright
description: Run Downright's full hosted checks with /verify-downright, check lint on request, or verify a specific editor, CLI, or Finder journey.
---

# Verify Downright

Work from the root of the native Downright checkout. Identify the Git revision,
local changes, and requested surface. Use the [feature map](features/README.md)
for behavior and [CI and test evidence](../../../Docs/CI.md) for gate coverage.

## Checks

An unqualified `/verify-downright` starts a fresh full hosted run on the
intended published branch and commit. Confirm both before starting.

```bash
Scripts/verify-downright.sh "$repo" "$branch" "$expected_sha"
```

The command waits for `ci.yml`, which runs the source build and tests, release
performance budgets, and packaged development app acceptance. It reports the
run URL and verifies the executed SHA. To resume watching a run, append its
numeric run ID to the command. Review the failed job logs, fix confirmed
defects at their source, and rerun on the fixed SHA.
Follow the repository’s authorization rules for dispatch and publishing a branch.

Use `Scripts/verify-downright.sh --fast` for an explicit lint-only request.
It checks versions, contrast, script syntax, test lint, and workflows without
building or opening the app. Use `Scripts/test.sh --filter REGEX` for focused
source tests; agents may run those on Ezzy’s Mac, where test windows stay
invisible. Run the full suite on hosted CI.

## Launch

The hosted workflow checks out the selected published commit. If the desired
changes exist only in the working tree, get approval for how to make that
snapshot available before claiming hosted coverage for it. Use an existing
run when the request is to inspect prior evidence.

The native job builds a development `Downright.app` and runs XCUITest against
that bundle. The suite launches a disposable Markdown fixture with its own
support directory. The relevant case establishes readiness by waiting for
the document window and its editor or toolbar controls.

## Doctor

The native gate verifies the bundle with `Scripts/verify-bundle.sh "$app"` before
driving it. For an exact bundle with an embedded CLI, inspect integration
state with `"$app/Contents/MacOS/down" doctor --app "$app" --json`. Check the
bundle path and version/build against the intended artifact. Use the report to
diagnose signing and registration separately from app behavior.

## Drive

Choose the matching feature recipe. Read the named test’s result and
assertions to confirm the user action and outcome. Use native input for
pointer or keyboard behavior. Finder journeys require the intended installed
extensions and a real Finder session. Follow the repository’s authorization
rules for installs, hosted dispatches, and other external changes.

## Evidence

For a hosted run, check its SHA and job results with
`gh run view "$run_id" --repo "$repo" --json headSha,status,conclusion,jobs`.
For a PR, use `python3 Scripts/check-pr-ci.py --pr "$pr"` to check source and
packaged acceptance on its current head. Set
`evidence="$(mktemp -d .build-verify-downright.XXXXXX)"` before retrieving hosted artifacts. Use
`gh run download "$run_id" --repo "$repo" --pattern 'native-acceptance-*' --dir "$evidence"`
for native acceptance, or select the source/performance artifact as appropriate.
Record the exact revision or bundle, feature, action, observed result, and
any skipped coverage. Keep the relevant log, `results.json`, and native
`.xcresult` or manual evidence. Compare saved bytes when the journey edits
or should preserve the document.

## Cleanup

XCTest terminates its owned host and removes its fixture. For manual checks,
close the owned document and stop only processes started for the run. Once
those paths are idle, remove owned build and fixture files and restore any
test preferences. Keep the minimal proof in the evidence directory or hosted
run. See the CI contract for scratch paths and concurrent runs.

## Helpers

Use the [verification command](../../../Scripts/verify-downright.sh) and the
[CI entry points](../../../Docs/CI.md#local-entry-points).
