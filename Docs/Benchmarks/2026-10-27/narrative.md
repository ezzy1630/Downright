# Recorded benchmark runs — narrative (moved from PERFORMANCE.md)

Dated run narratives extracted verbatim from `Docs/PERFORMANCE.md` so the
budget contract stays free of run history. Raw outputs sit beside this file.

## Release pipeline comparison (2026-10-27)

In the initial recorded snapshot, all ten unchanged pipeline cases exceeded
the requested 25% improvement. Later repeats below did not consistently
reproduce that threshold. These
are Apple M4 / macOS 27.0 release measurements against a fresh same-machine
baseline at `ce2cad6deb287fa34d3561615c6655e3eb29a17e`. The candidate is the
clean integration snapshot at `8c0b6f340d95fd0110946a17e3bf44779813e551`,
identified in [the evidence manifest](Benchmarks/2026-10-27/landing/snapshot.json).
Each candidate value below is the worst p95 from three isolated runs, with the
original sample counts. The comparison checks conservative bounds for the
benchmark's 0.001 ms rounding.

| Measurement | Baseline p95 | Candidate p95 | Faster |
|---|---:|---:|---:|
| cmark conversion | 13.947 ms | 9.007 ms | 35.4% |
| Full parse | 30.876 ms | 19.636 ms | 36.4% |
| AST diff | 0.031 ms | 0.018 ms | 41.9% |
| Text diff | 1.617 ms | 0.454 ms | 71.9% |
| Incremental decoration | 0.117 ms | 0.063 ms | 46.2% |
| Wholesale decoration | 162.957 ms | 69.677 ms | 57.2% |
| Typing/storage | 0.159 ms | 0.090 ms | 43.4% |
| Semantic convergence | 28.521 ms | 19.792 ms | 30.6% |
| Parse 100 KB | 23.512 ms | 16.367 ms | 30.4% |
| Syntax highlighting | 0.115 ms | 0.059 ms | 48.7% |

The pipeline corpus remains 120,825 characters / 4,885 lines, and the cold-parse
corpus is exactly 100,000 characters. The historical 100 KB row below used an
older corpus; it is not the baseline for these percentages. These measurements
cover parsing, diffing, storage and decoration; they do not establish first-pixel
time, visible scroll frames, or complete native transition latency.

[Raw runs and machine/artifact identity](Benchmarks/2026-10-27/landing/snapshot.json) ·
[Machine-readable comparison](Benchmarks/2026-10-27/landing/timings.json) ·
[Source gate](Benchmarks/2026-10-27/landing/final-clean-source-gate.txt)

### Later input-fix validation and timing variability

The final input fix at `cbef8ff2db62ea46b78425b03db6b62a319012bb` passed
1,462 Swift tests, 52 script checks, and [hosted native acceptance](https://github.com/ezzy1630/Downright/actions/runs/40539739996).
It repairs link hit testing across hidden marker boundaries and paragraph-local
coordinates. The animation acceptance fixture now explicitly loops so its Pause
control remains observable; finite playback coverage remains in the unit suite.

Three fresh release runs against the original overnight baseline met the 25%
goal in **8 of 10** cases. Three interleaved old/new pairs were then run under
the current desktop conditions. Comparing the fastest baseline p95 with the
worst candidate p95 across those pairs gives the conservative results below.
All trials, including failed comparisons, are [retained](Benchmarks/2026-10-27/final-input-checks/snapshot.json).
The corpus and sample counts were unchanged.

| Measurement | Baseline p95 (fastest) | Candidate p95 (worst) | Faster | ≥25% |
|---|---:|---:|---:|:---:|
| cmark conversion | 13.076 ms | 10.605 ms | 18.9% | No |
| Full parse | 27.477 ms | 20.807 ms | 24.3% | No |
| AST diff | 0.030 ms | 0.018 ms | 40.0% | Yes |
| Text diff | 1.605 ms | 0.503 ms | 68.7% | Yes |
| Incremental decoration | 0.104 ms | 0.102 ms | 1.9% | No |
| Wholesale decoration | 157.616 ms | 73.180 ms | 53.6% | Yes |
| Typing/storage | 0.149 ms | 0.099 ms | 33.6% | Yes |
| Semantic convergence | 28.090 ms | 20.483 ms | 27.1% | Yes |
| Parse 100 KB | 23.020 ms | 16.489 ms | 28.4% | Yes |
| Syntax highlighting | 0.090 ms | 0.065 ms | 27.8% | Yes |

These later runs do **not** certify a consistent 25% improvement in every case.
The initial table remains a dated observation. Desktop load differed, but its
contribution to the variation was not isolated. The unchanged 8 ms typing,
100 ms semantic convergence, and 250 ms parse budgets passed; those product
budgets are separate from the requested percentage improvement.

### Native memory certification is incomplete

The latest measured isolated native release host opened the unchanged 1,032,709-byte
stress document with a **126.2 MB lifetime peak**. That is an open-only
observation, not an interactive-session certificate. The latest executable and
source digest are recorded in [the native observation](Benchmarks/2026-10-27/native-open-only.json).

Earlier interactive trials still exceeded 150 MB. The last change releases the
previous parsed tree before fresh decoration/layout during synchronous undo;
an actual document-class regression failed before the change and passes after
it. Three complete fresh native sessions on that final snapshot remain required.
Native control then returned `cgWindowNotFound`, preventing those repeats.
The separately built Xcode UI runner also [timed out enabling automation mode](Benchmarks/2026-10-27/ui-automation-blocker.txt).
The packaged app, CLI, Spotlight importer and both Finder extensions passed
[structural bundle verification](Benchmarks/2026-10-27/packaged-verification.txt).

The 150 MB session target remains uncertified. The owner approved landing with
that evidence gap and unavailable visual testing on 2026-10-27; this approval
does not turn the open-only observation into a session result. The later input-fix
source gate passed 1,462 Swift tests and 52 script checks, with the two existing
headless known-issue sites. The open-only observation predates the final image
permission fixes; it is not a measurement of the signed release. Finder
Spacebar preview, thumbnail registration, native frame delivery and production
updater behavior remain separate acceptance surfaces.

## Local optimization check (2026-10-25)

Release builds on Apple M4, macOS 27.0 (26A5406e), based on checkout
`9be0680ec7131dffb8af9a64b6cdbcdb274d3292` plus the local performance changes.
These are same-machine observations, not cross-machine promises.

| Measurement | Before | After |
|---|---:|---:|
| Unicode inline-heavy parse, p95 | 48.811 ms | 11.212 ms |
| Fuzzy match, 12-character query / 1,500-character heading, single invocation | 11.036 ms | 0.912 ms |
| Fresh-open live heap allocations | 402.0 MiB | 132.3 MiB |
| Fresh-open settled physical footprint | 423.6 MiB | 224.6 MiB |
| Fresh-open peak physical footprint | 637.9 MiB | 369.6 MiB |

The native stress document is 1,032,709 UTF-8 bytes, 57,043 lines, and 16,298
tasks. Memory compares fresh isolated host apps before and after the layout
fixes; both already include the parser and search changes. `heap` measures live
allocations, while `vmmap -summary` measures footprint including allocator
overhead and compressed memory. These are different from resident memory.
The first post-change resident sample was 184,736 KiB, so this stress case
still does **not** satisfy the 150 MB peak memory target. Idle CPU sampled at
0%; that observation is not an enforced energy budget. After the editing,
mode-switching, and scrolling exercise, footprint sampled at 350 MiB. The
fresh-open improvement does not establish a bounded interactive-session peak.

The gate run accompanying this first measurement, `RUN_DRBENCH=1 Scripts/check.sh`, passed 1,386 tests (with the two
existing headless known-issue sites) and the automated release
budgets (typing/storage p95 0.16 ms; semantic convergence p95 29.02 ms).
The native host exercised editing, undo, save, source/rendered presentation,
scrolling, and window resizing; undo/save restored the fixture's exact bytes.
Finder extensions, cold-launch first-pixel timing, and 120 Hz frame delivery
were not validated by this pass.

### Session-memory continuation

On the same machine and stress document, the subsequent lazy-marker and
autorelease-lifetime changes were measured against the first pass's code:

| Native session measurement | Before | After |
|---|---:|---:|
| Lifetime peak physical footprint | 449.2 MiB | 204.1–252.2 MiB |
| Post-workload physical footprint | 394.8 MiB | 113.8–155.7 MiB |
| Post-workload live heap, first optimized run | 146.7 MiB | 116.1 MiB |

The workload starts with a fresh isolated release host and the same file, enters
Source, inserts seven characters, saves, undoes seven times, saves again, scrolls
down and up two pages, and performs three further Source/Document cycles. The
fixture's 1,032,709 bytes were restored exactly. Kernel lifetime peak counters
(`rusage_info_v4.ri_lifetime_max_phys_footprint`, cross-checked with `heap`) include
brief spikes beyond the periodic sampler's window. Live heap and physical
footprint remain distinct metrics; shared-library RSS is not either of them.
The optimized range covers two fresh-process runs. It is an observed range,
not a percentile or a guaranteed ceiling. The source gate accompanying those continuation measurements passed 1,389
tests with the two existing headless known-issue sites, and release p95 was
0.15 ms for typing/storage and 28.35 ms for semantic convergence.

The memory regression initially failed because every hidden marker retained an
attributed string. Maps now retain source-styled range descriptors and resolve
text only for requested paragraphs. Per-block and per-pass autorelease pools
bound decoration temporaries. Speech, clipboard, theme, projected-edit, and
caret checks cover the dependent paths. An additional per-marker pool experiment
did not improve the fresh-open peak and was removed.

At that snapshot, the 150 MB **peak** target was unmet by this stress case. Those session
numbers do not establish a universal memory ceiling or a 120 Hz scroll budget.

## Historical pipeline baseline

Measured with the release executable from `Sources/drbench/main.swift` on
2026-08-06. Corpus: 120,825 characters and 4,885 lines of generated agent-like
Markdown. The host machine is not recorded here, so use these numbers as a
baseline, not a cross-machine claim.

| Measurement | p50 | p95 | Result |
|---|---:|---:|---|
| cmark parse | 12.827 ms | 13.309 ms | Informational |
| Full MarkdownParser.parse | 29.463 ms | 30.372 ms | Runs outside typing path |
| AST dirty set, one-character edit | 0.030 ms | 0.031 ms | Runs outside typing path |
| Text diff, external rewrite | 2.099 ms | 2.164 ms | Informational |
| Incremental decoration | 0.097 ms | 0.104 ms | Under 8 ms budget |
| Wholesale decoration | 103.722 ms | 171.493 ms | Informational |
| Source edit and paragraph map | 0.146 ms | 0.153 ms | Under 8 ms budget |
| End-to-end semantic convergence | 30.583 ms | 31.445 ms | Under 100 ms budget |
| Parse 100 KB | 12.078 ms | 12.395 ms | Under 250 ms parse gate |
| Syntax highlight, 10 KB Swift | 0.093 ms | 0.094 ms | Informational |

The synchronous typing work and incremental decoration now fit the 8 ms
budget. The benchmark does not yet measure TextKit layout, scroll-frame
delivery, IME input, or live window frame time. Those checks remain release
gates. The end-to-end convergence row measures the full parse, diff, and
decoration work. Production performs parse and diff away from the main actor,
then applies the newest result on the main actor.

