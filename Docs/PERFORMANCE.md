# Downright Performance

Performance is a product promise. Use release builds and measure the real
pipeline. Do not replace a failed measurement with a claim.

## Budgets

| Metric | Target | Method | Pass condition |
|---|---:|---|---|
| Cold launch to first rendered pixel, 100 KB | <250 ms | App launch capture | p95 below target · *manual release gate* |
| Keystroke response, 5,000-line file | <8 ms | Source edit, paragraph map, dirty decoration (`drbench`, release) | p95 below target |
| Scroll | 120 fps on ProMotion | Long-document scroll trace | No sustained frame drop · *manual release gate* |
| Structural zoom | <300 ms | Level 1–5 transition trace | Anchor stays fixed; no dropped frames · *manual release gate* |
| Document↔Source swipe, engage and abandon (give path) | <8 ms | `PresentationSwipeBudgetTests`, 2,000-line file | Below target; nothing rendered inside the gesture |
| Document↔Source swipe, engage (drag path) | <50 ms | `PresentationSwitchBudget`, documents under its line budget | Below target; measured 6 ms at 240 lines, 26 ms at 950 |
| Document↔Source swipe, per tracking frame | <1 ms | `PresentationSwipeBudgetTests` | Below target |
| Quick Look preview | <400 ms | Preview extension render | p95 below target · *no automated measurement yet — manual* |
| Quick Look peak memory | <60 MB | Resident memory polling | Never exceeds target |
| 1 MB document memory | <150 MB | Fresh native session; kernel lifetime physical-footprint counter | Peak below 150,000,000 bytes · *manual release gate* |
| Quick Look safety fallback | 60 MB | Memory guard | Plain text fallback above guard |
| Large Quick Look file | 2 MB | Preview policy | Initial blocks plus Open in App |

Rows marked *manual release gate* have no automated enforcement vehicle in
the repository today. They are claims to re-measure at release time, not
gates a CI run proves; do not cite them as enforced. The memory-guard and
policy rows are asserted by unit tests, the swipe rows by dedicated budget
suites, and the keystroke/convergence rows by `drbench` with
`RUN_DRBENCH=1`.

The swipe budgets exist because the obvious implementation misses them by an
order of magnitude. Dragging the Source presentation in under the fingers
requires rendering it first, which is a whole-document TextKit rebuild. The
gesture therefore measures before it promises: `PresentationSwitchBudget` holds
a per-line cost, seeded from a release sweep and recalibrated from every switch
the app performs, and the swipe takes the drag only where the estimate fits
inside the engagement budget. Above it the gesture translates one layer instead
and switches on release through the same path the toolbar rail uses, for the
same cost and no more.

Two things make the drag affordable at all. The outgoing page is captured by
`CALayer.render` at half resolution — 3 ms, against 30 ms for a full-resolution
`cacheDisplay`, because it composites what is already rasterised rather than
re-running TextKit — and the incoming side is not captured at all, since it is
the live text view with the mode change already applied behind the still.

The 8 ms keystroke target is the P0 architecture gate. Semantic parsing runs
outside this synchronous path. Its result is revision checked before the app
applies dirty decoration.

## Recorded comparisons

Dated comparison narratives (2026-10-25 and 2026-10-27 runs, later
input-fix validation, native-memory certification status and the historical
pipeline baseline) live with their raw outputs in
[Benchmarks/2026-10-27/narrative.md](Benchmarks/2026-10-27/narrative.md).
Each recorded result belongs to its measured checkout and machine; rerun
`RUN_DRBENCH=1 Scripts/check.sh` for current numbers.

## Measurement procedure

CI runs on manual branch dispatch and during release validation. See
[CI and test evidence](CI.md) for the full workflow.

On Xcode, `Scripts/check.sh` builds products and tests together by default.
CLT uses a separate test graph because its framework flags differ.
`TEST_SCRATCH` can override either default. With `RUN_DRBENCH=1`, the gate
runs the release performance budgets in place of the informational debug benchmark.

CI caches source and native build intermediates by OS, architecture, compiler,
SDK, and build inputs. A cache hit still rebuilds changed sources and executes
every test and benchmark. Native acceptance always rebuilds/verifies its exact
bundle and runs the activated-app suite; cached test results are not accepted.

Run from the repository root:

```bash
Scripts/check.sh
swift run -c release drbench
```

For a render capture:

```bash
swift run -c release drbench render Docs/sample.md /tmp/downright.png read 1000 1400
```

The benchmark warms each case, then reports p50, p95, the maximum, and the
sample count. Keep the corpus shape, build mode, and budget labels stable, and
add a focused case when a new pipeline or document type can change the cost.

The Unicode inline-heavy case uses one 16,800-byte line containing accented
text, CJK, emoji, and repeated formatting/link spans. Keep it alongside the
ASCII corpus: repeatedly converting cmark's UTF-8 columns by copying and
rescanning the entire line makes this shape quadratic. Source positions use
sparse, parse-local checkpoints on long Unicode lines and read the existing
UTF-16 buffer between checkpoints. ASCII and short lines allocate no
checkpoints; no per-byte conversion table is retained in the document.

Outline search has a separate regression case in
`OptimizationRegressionTests.fuzzyMatcherHandlesLongRepeatedHeadings`: a
12-character query against a 1,500-character heading. Its printed duration is
informational and depends on build configuration. The matcher keeps the same
scoring and highlight positions while using a running prefix maximum for gap
scores, bounding matching work to query length times heading length. Alignment
tests cover consecutive, separated, boundary, and case-sensitive bonuses.

Large-document opening must keep offscreen elements lazy while preserving
AppKit's viewport lifecycle and native top-aligned geometry. A shared pane is
attached to its scroll surface while empty, then adopts the shared storage and
parsed presentation in one content-storage editing transaction. During an open,
the controller defers selection-driven geometry until the new display map is
installed, so AppKit's transient storage-repair selection cannot force layout to
EOF. Small documents use the native origin getter. Above the eager-layout
budget, or while the paragraph index and storage lengths differ, the origin
returns the top-aligned inset without asking AppKit to resolve used bounds
through EOF. Native viewport and drawing entry points remain intact. Width
repairs keep the text view at least as wide as its container plus insets;
geometry regressions compare the bounded origin with native layout.
`EditingKeyReproTests.openingLargeDocumentDoesNotMaterializeEveryParagraph`
checks the existing element cache after displaying the viewport. Do not count
fragments by enumerating the document: that enumeration creates fragments and
invalidates the measurement.

Hidden-marker substitutions retain descriptors rather than attributed word-joiner
strings for every marker in the document. A requested paragraph resolves the
fillers against current storage attributes; speech and rich-copy projection use
the same resolver so source coordinates remain intact. The decorator drains
Foundation temporaries per block and per pass, and its reported elapsed time
includes that cleanup. Measure session peaks with the kernel's lifetime maximum
physical-footprint counter as well as periodic samples: polling alone can miss
a short allocation spike during a presentation change.

Percentiles are nearest-rank, which makes the sample count part of the gate's
meaning: the nearest-rank p95 of fewer than 20 samples **is** the maximum
sample (the index is `ceil(0.95n) - 1`, which reaches `n - 1` for every
`n` below 20). A budgeted case measured over 15 runs is really asserting "the worst of
15 runs passes", so on a shared CI runner a single scheduler stall fails a
signed release on unchanged code. Budgeted cases therefore take enough runs for
the 95th percentile to be a percentile; do not lower the run count of a case
that gates a release.

The convergence case always prints its parse, diff, and decoration phases, so a
miss is diagnosable from the log the failing run already wrote rather than
needing a rerun on a machine that is no longer stalling. Full release benchmark
output is retained in gate failure logs, and the benchmark's scratch directory
follows `SCRATCH` (or an explicit `BENCH_SCRATCH`) to isolate concurrent checks.

The cold-open corpus is truncated to exactly 100 KB, the size §12 states the
budget for; generate past the target before truncating, because `prefix` on a
shorter document silently measures the shorter document.

## Phase gates

- P0: record baseline; decide whether the 8 ms target is attainable.
- P1: keep parse and first-pixel budgets below target on representative files.
- P2: test Quick Look time, resident memory, and fallback behavior.
- P3: test typing, IME, mode switch, and marker reveal under the keystroke gate.
- P4–P6: test watcher, diff, zoom, search, and task actions on large files.
- P7–P8: repeat with themes, accessibility settings, bundled app, and release
  signing.

## Engineering rules

Keep parser, diff, and policy helpers pure. Reparse the full document when that
is simpler, but restyle only dirty blocks. Cancel stale asynchronous work.
Measure layout and decoration separately from parsing. Keep Quick Look on the
same render path, with lazy fragments and a hard memory guard.

## Image budgets

Animated pictures decode at the displayed size, bounded to 2048 pixels per
axis, and retain only the displayed and pending frame rather than every frame.
Mac playback is explicit and schedules one frame timer at a time; invisible,
occluded, detached, or inactive views stop scheduling work. Inline animation
placement must inspect the visible TextKit range rather than force layout from
the document start to every image. Remote responses are capped while receiving
before image decode, with a separate bounded image cache.

Keep the existing source and release benchmark budgets when changing image
presentation. Verify large documents on the native Mac surface; decoder unit
tests alone do not prove visible scroll stability or peak memory.
