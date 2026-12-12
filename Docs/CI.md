# CI and test evidence

Merging or pushing to `main` does not publish or start full validation.
Explicit dispatch of `release.yml` on `main` selects that ref's commit for
publication. A lightweight request gate rejects automatic events, other refs,
and an existing release for that commit before production validation. API
failures block publication rather than being treated as an absent release.
The lookup includes drafts and repeats immediately before publication.
The request job rejects invalid dispatches with a read-only token before the
main-only release lookup can run. That lookup's token needs `contents: write`
for GitHub to expose drafts; neither checkout persists credentials.
Exact publication inputs and their checksums are retained for seven days so
an interrupted upload can be recovered without rebuilding app artifacts.
Its `validation` job calls the same-commit
`ci.yml` reusable workflow with production acceptance enabled. Source tests and
release performance budgets, development native acceptance, and production
updater acceptance run on separate macOS runners. The archive job depends on
the entire reusable workflow succeeding. The `swift` check combines both the
source and performance results for PR readback. Publication requires both
and every applicable native lane. Release runs
are never cancelled halfway through signing or publication.

`ci.yml` also supports manual branch dispatch. It runs source and development
native checks without publishing or requesting production secrets. Pull
requests have no automatic CI or required approval. There is no scheduled UI
performance workflow.

## Review and validation cadence

Open unfinished work as a draft. `cubic.yaml` enables a low-sensitivity initial
review for non-draft PRs and disables automatic incremental reviews, automatic
fixes and generated descriptions. Mark a draft ready when the implementation
is ready for review. Assess findings against reachable code paths and invariants;
batch confirmed fixes. Request another review only to answer a specific unresolved
concern or assess material new risk, rather than stacking reviewers after a pass.
Cubic configuration is read from the default branch, so a feature-branch edit
does not change live reviewer settings.

Use focused checks during implementation, then dispatch full branch CI after
review fixes settle. Superseded manual runs are cancelled deliberately. Run
the affected checks again after subsequent changes. Pure prose changes need
content, link and command review; executable scripts and workflow changes
still need their relevant checks. Release dispatch always runs all source,
budget, development native and production native checks on its selected SHA.

Dependabot checks version updates monthly. GitHub Actions version updates are
grouped into one maintenance PR. This version-update group and schedule do not
delay security updates when those are enabled in repository settings.

Before reporting a PR ready, run `python3 Scripts/check-pr-ci.py --pr NUMBER`.
It resolves the current head and reads its actual `swift` and `app-acceptance`
check runs. Manual workflow checks can be absent from the PR review rollup;
a reviewer pass alone is not validation. The helper exits nonzero for failed,
cancelled, missing, or unfinished required checks and reports their exact state.

## Local entry points

For agent-driven verification, use the repository’s
[`verify-downright` skill](../.agents/skills/verify-downright/SKILL.md).
Its `Scripts/verify-downright.sh OWNER/REPO BRANCH EXPECTED_SHA` command starts
and waits for hosted CI. Use `--fast` for local lint only.

- `Scripts/check-fast.sh`: version consistency, contrast, shell/Python syntax,
  test honesty, source patterns that have shipped the same bug twice
  (`Scripts/lint-sources.py`), and pinned Actionlint validation.
- `Scripts/test.sh [--filter REGEX]`: serial Swift tests with CLT framework
  flags when needed and a fresh Application Support sandbox each run. A filter
  that matches zero executed tests fails. Use the same `SCRATCH` as the source
  gate to reuse build products.
- `Scripts/check.sh`: complete source gate and informational debug benchmark.
  `--source-only` and `--bench-only` run the independent CI gates. The latter
  always enforces the release performance budgets.
- `Scripts/install-hooks.sh`: install the tracked pre-push hook while preserving
  an existing custom hook. Each proposed commit is archived into a disposable
  directory and checked there, including pushes from a dirty checkout. A commit
  that changes compiled code must also build with its tests, in an incremental
  cache at `.git/push-build` shared by every worktree. A branch that changes
  `Sources/` must also change `CHANGELOG.md`, or say `changelog: none` in a
  commit message. Deleted
  refs have no tree to check. Snapshot initialization and checks clear Git's
  repository-local hook environment so linked worktrees cannot redirect them
  into the real repository. The hook never pushes or modifies the proposed
  commit, and never substitutes for full integration checks.
- `RUN_DRBENCH=1 Scripts/check.sh`: authoritative complete source gate and
  unchanged release performance budgets.
- `Scripts/check-app.sh`: build, verify, and drive an exact native bundle. It
  takes over the screen, so it runs on hosted CI and refuses
  locally unless `DOWNRIGHT_SHOW_ON_SCREEN=1` is set for a run the owner asked for.
  `--build-only` builds and verifies the bundle without driving it.
  Debug and Release both embed and sign the shared engine before verifying
  the host. When packaging an app in Xcode's products directory, move the
  engine into the app. Otherwise XCTest and the local loader can pick up a
  second copy in `PackageFrameworks` that has no themes or math fonts.
  Archive builds copy the engine from a separate build directory.
  The verifier checks Xcode's debug libraries as well as the main
  executables for the app and Quick Look preview.
  Main native acceptance runs the complete existing suite.

## Writing tests

Test source, storage, and rendering logic with Swift Testing. Drive document
interaction (pointer, keyboard, hover, scrolling, Settings) with the in-process
UI driver described in [Native UI testing](UI-TESTING.md); it runs in this
source gate. Use an XCUITest against the packaged host for behavior that needs
a foreground packaged app, system dialogs, another process, or composited
output. Use a manual check where a required surface has
no automated input or observable result, and record exactly what it proved.

Start with the report's document and action, reproduce the failure, and assert
what a user or caller can observe. Keep the assertion sensitive to the original
fault. Use disposable fixtures and verify exact saved bytes for storage and
editing regressions.

Wait for real completion or notification. AppKit state without a completion
can use the test target's bounded condition helper with a diagnostic message.
Exercise the real subject and use recorders to observe it. A fixture can stand
in for an external process or service while the actual client handles its
input, output, and failure. The stdlib linter checks Swift and Python for
fixed waits, common assertion retries, time-limit overrides, undocumented
`withKnownIssue` calls, and common behavior-replacing test types. The
`Scripts/test-lint-allowlist.json` counts are exact for each file and rule, and
each entry gives its reason, who approved it, and an expiry date, after which
it fails.
Remove or lower the entry when resolving violations. The linter covers
recognizable source patterns, so review still needs to assess test behavior.

## Evidence and caches

The reporting wrapper preserves a check's exit status:

```bash
python3 Scripts/ci-report.py --name source --output .build-ci-evidence/source \
  --require-tests -- Scripts/check.sh
```

It retains full logs, and writes `results.json` and `summary.md`. The report binds
the result to HEAD and a content digest of tracked and unignored source files.
Source drift or missing required execution evidence fails validation. Phase
wall times, Swift execution time, skipped coverage, slowest suites, build-log
compilation units, and requested/restored cache keys remain distinct fields.
CI uploads source evidence and native `.xcresult` bundles even on failure.
Artifacts are retained for seven days.

### Acceptance record

For a numbered audit or broad implementation plan, keep one task-local record
alongside the evidence, for example `.build-ci-evidence/acceptance.md`. Keep it
out of tracked product documentation. Start with the original requirements and
reproductions; add later user corrections rather than replacing the original
acceptance criteria with what the implementation happens to do.

Record the checkout path, HEAD, source digest from `ci-report.py`, and the
acceptance surfaces in scope. Use one row per requirement or correction:

| Requirement | Original reproduction | Changed behavior | Exact artifact | Evidence | State and remaining limitation |
|---|---|---|---|---|---|
| Original item or later correction | Input, preconditions, action, and observed failure | Expected result and observed result | Relevant bundle/file identity or hosted commit | Log, test case, recording, or workflow/artifact reference | Proved, approved as changed, or blocked; name missing evidence |

Populate the record from the existing mechanisms:

- `Scripts/ci-report.py` supplies source identity, command exit status, executed
  coverage, and retained logs. Passing source checks proves only their coverage.
- `Scripts/check-pr-ci.py` reads hosted source/native checks for the current PR
  head, including manual workflow checks missing from the review rollup.
- `Scripts/check-app.sh` builds and exercises an exact host and retains its
  `.xcresult`; `Scripts/verify-bundle.sh` checks packaged components. For native
  interaction claims, also record the actual bundle path, version/build,
  executable identity, running PID/process path, and relevant real-input evidence.
  A structural bundle pass does not prove a pointer or visual journey.
- `Scripts/verify-public-update.sh` checks the public release/update surface;
  follow [RELEASE.md](RELEASE.md) for signed artifact and publication evidence.
  Public availability does not prove a local installation updated.

Link the original failing journey to its regression coverage and affected real
path. A user rejection reopens that item's acceptance even when other tests pass.
Invalidate affected evidence when the source or artifact changes. A copied result,
reviewer opinion, or absence of errors cannot fill an unverified cell.

### Scratch and process ownership

Concurrent checks use distinct `SCRATCH`, `TEST_SCRATCH`,
`APP_ACCEPTANCE_SCRATCH`, and `SPOTLIGHT_SCRATCH` locations. Under Xcode,
the source gate builds products and tests together in `SCRATCH` by default.
It checks that the build produced the Spotlight importer before running tests.
CLT tests use `${SCRATCH}-test` for their distinct framework flags.
`TEST_SCRATCH` overrides either default. Release benchmarks use `${SCRATCH}-bench` unless
`BENCH_SCRATCH` overrides it.

Record task-created scratch paths, fixtures, profiles, downloaded assets,
preferences to restore, and process identities with the acceptance evidence;
carry that ownership into handoffs. Use `ci-report.py` to retain per-invocation
logs and forward termination to its command's process group. Its reporting
directory is evidence, not automatic cleanup of every build or app it launches.

Before removing owned temporary material, stop owned workloads and verify the
exact paths/processes are idle. Preserve shared compiler/dependency caches,
installed apps, other owners' resources, and minimal acceptance evidence.
Record deferred cleanup and its active owner instead of using a global process
kill or broad cache deletion. Extend the existing runner/cleanup mechanisms
when they miss an owned resource; avoid a parallel ad hoc cleanup path.

### Build caches

Build caches include the runner OS/architecture, compiler/SDK identity and build
inputs. SwiftPM can restore intermediates after edits to the scripts that run
its gates. Native cache keys separate Debug, Release, development, and
production configuration. Native fallback restores can cross version bumps:
the key omits the version file and the project settings that the Xcode command
sets for every build. Both caches keep the previous key format as a migration
fallback. Each job still builds the selected commit and runs its full gate.
An exact match, a fallback restore and a cold run are reported separately.
Only successful validation saves new build graphs; signing keychains and
shipping archives never enter those caches.

GitHub restores caches from the current branch or the default branch, not from
unrelated feature branches. A new cache generation populated only on a feature
branch therefore starts cold on its first main run. Configuration-specific
Release caches also require a successful production run to populate. Inspect
the requested/restored keys and branch scope before changing cache boundaries;
a cold first run alone is not a reason to remove coverage or broaden keys.

`Scripts/audit-ci.py --workflow ci.yml --limit 30 --output .build-ci-audit.json`
reads historical jobs and step durations through `gh`. For release runs, use
`--workflow release.yml`. It reports successful-job median and p95 separately
from failed/cancelled runs. Start delay includes dependencies and scheduling;
it is not labelled pure runner queue time. Hosted before/after improvements
require comparable runs on the published workflow. Local cold/warm results
cannot establish hosted cache savings.

## Coverage boundaries

Disabled real-window tests use Swift Testing's enabled trait and appear as
skipped coverage. Setting `RUN_REAL_WINDOW_PERF=1` and `DOWNRIGHT_SHOW_ON_SCREEN=1`
enables the bounded display cycle tests; missing window-server support then fails instead of returning
success. The exhaustive case additionally requires `RUN_REAL_WINDOW_50K=1`.
These synchronous layout/display checks do not establish compositor frame rate.

Native-session peak memory, the precise first-pixel deadline, compositor frame
delivery, Finder Spacebar preview, fresh Finder thumbnails and oldest-supported-
OS/Intel runtime acceptance remain separate release evidence. No new local UI
workload or scheduled UI performance job is part of this change. Universal
Mach-O structure does not prove Intel execution.

Fixed-seed document sequences exercise Unicode edits, source/display mapping,
shared panes, selection, undo/redo, exact source preservation and dirty/conflict
state. A failure reports its seed and operation index so it can become a focused
regression. The source gate remains serial. To measure isolated core tests after
a full build, run:

```bash
python3 Scripts/compare-test-parallelism.py --scratch-path .build-main \
  --output .build-core-parallelism
```

It alternates serial/parallel ordering,
requires equal nonzero execution counts, and does not change default parallelism.
