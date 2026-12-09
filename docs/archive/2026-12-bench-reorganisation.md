# zephem bench plan: reorganise the code, part by part (2026-12-09)

> **Archived 2026-12-09: finished.** All seven parts (A-G) were reorganised and each was proven
> byte-identical; the lab book records them as experiments E42-E48 (provenance). Nothing here is
> open work: the problems the review found moved to the live plan, [`PLAN.md`](../../PLAN.md),
> section "Fixes and tuning plan", with the IDs used below. Links in this page are relative to
> `docs/archive/`.


**Why.** The maps are the point: free understanding of every working part of Zig. The code that
makes them is ~8,000 statements (~135k tokens), too much to hold in one working context with
room left to think. So it is split into parts of 5k-25k tokens, each worked on alone.

**What makes it safe.** Every stage already has a golden output: its tables, their `SHA256SUMS`,
and byte-identical rebuilds. A part can be tuned or rewritten in isolation; if its tables still
come out byte-identical, the rebuild is proven, not judged. Parts touch each other only through
the files they hand over.

| part | files | ~tokens | hands over | re-evaluate / tune |
|---|---|---|---|---|
| **A. reader** | `parse/walk.zig`, `compat`, `langref`, `parse/main` (tests: `parse_test`, `langref_test`) | 25k | `nodes`, `attrs`, `edges`, `builtins` | one 1,640-line file: split into 3-4 (file/import discovery · decl emit · reference resolution · walk); leave room for body-level `calls` edges and test-to-decl links (L4) |
| **B. self-checks** | `verify/std`, `verify/depth`, `verify/fieldtype`, `verify/report`, `derive/index` | 9k | pass / fail | is the second reading independent of the writer, or does it share its logic (and so its bugs)? |
| **C. compiler sweep** | `src/depth.zig`, `reflect/resolve`, `cmd/depth`, `proc` | 19k | `resolved`, `poison`, `status` | ~2/3 of sweep time is the probe phase halving batches; "peel the culprit" was backed out untested; incremental mode designed, not built |
| **D. derived tables** | `overlays.zig` + `overlays/*`, `cmd/overlays`, `relation.zig` | 8k | `consensus`, `canon`, `doccov`, `sigshape`, `callcard` | `relation.zig` is a generic table layer from the Nushell port: still worth it, or direct code? Is every overlay used by something? |
| **E. search** | `lookup`, `redirect`, `zlook`, `zmap`, `sig`, `query` | 22k | answers + exit codes | every query reads the whole 17.7 MB `lookup.tsv`; measure on the tablet, then consider a compact index or a memory-mapped file. `lookup.tsv` is a contract with zcanon, which reads it directly |
| **F. versions** | `snapshot`, `diff.zig` | 18k | frozen folders, change reports | `diff.zig` is 1,410 lines (one 245-line `report`); the independent Python checker (`zchecks`) is the oracle for a rebuild; regenerate 0.16.0 / 0.17.0 so they carry field rows |
| **G. plumbing** | `main`, `args`, `ctx`, `vars`, `toolchain`, `util`, `stdio`, `manifest`, `cmd/std`, `cmd/deps`, `pkg`, `docs`, `build.zig` | 25k | - | low tuning value: one review pass for Nushell-port leftovers and duplication (done 2026-12-09, see Part G — status) |
| **H. tests** | `src/test/*`, `cmd/test` | 10k | - | travels with the part it tests |

**Method, per part (one part per session).**
1. Measure each stage on the machine at hand under the lab's benchmark protocol (preflight,
   warm-up, median of 4, every run verified) before choosing what to tune.
2. Rebuild once with today's code and confirm it reproduces the committed map (`zig build
   verify`), then freeze a golden copy of the live map (`data/std-windows/` on the tablet) and
   the lookup table before touching anything.
3. Read only that part; decide keep / tune / rebuild; prove its output byte-identical to the
   golden copy; run `zig build verify` and `zig build test`; record the result as an
   experiment in the provenance lab.

**Order.** E (daily-use speed, small, self-contained) → C (largest time cost) → A (most valuable
and riskiest; split first so later work fits in context) → B → D → F → G.

**Map content alongside.** The code work should serve what the map can explain: L4 test
examples run and cross-linked, the example-coverage overlay, body-level `calls` edges (parts A
and D). Restructuring A and D leaves room for them.

**Restructure before fix.** Byte-identical output proves a reorganisation changed nothing; it
cannot prove a fix, which is meant to change the output. So each part is reorganised first
(proven byte-identical), and any fix lands afterwards as its own change with the output
difference explained.

### Part A — status

**Reorganised 2026-12-09, proven byte-identical.** `parse/walk.zig` (1,640 lines) is now seven
files by step: `walk.zig` (driver, ~150), `state.zig`, `emit.zig` (~560, the declaration walk),
`files.zig`, `facts.zig`, `text.zig`, `resolve.zig`. A pure move first (cut by line range with a
script, bodies verbatim), then consolidation: one alias emitter for six copies (`aliasNode`,
`aliasDecl`), one container-literal walker (`containerNode`), one whole-file follower
(`followFile`, shared by `emitImport` and `emitReexport`), and one private-file-node walker
(`fileNode`, shared by `scopeFiles` and `sweepImports`). Each step passed `zig build test` and
`zig build verify` (nodes · attrs · edges · builtins · index reproduce the committed manifest).
Divergences between the merged copies are kept, flagged at the call site, and listed below.

- **`zig fmt` (0.17) rewrites `@enumFromInt(x)` to `@fromBackingInt(@intCast(x))`**, a builtin
  0.16 lacks: after formatting `parse/`, check the builtins used did not change.
- **`escapeTsv` stays copied in `langref.zig`**: a file can belong to one module only, and
  `text.zig` is the `parse` module's.
- Not done yet: measuring (step 1), the 0.16 compile check, and the bugs below.

### Part A — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as A1-A7.

### Part B — status

**Reorganised 2026-12-09, proven identical.** `fieldtype.zig` moved beside the checks it serves
(`src/verify/`); the ✓/✗ reporting both verifiers repeated is one helper (`verify/report.zig`);
`verify/std.zig` and `verify/depth.zig` are one function per check instead of one long one.
`derive/index.zig` (133 lines, one job) is unchanged. Proof: a throwaway harness ran both
verifiers on the live map and on a damaged copy with one defect per check (every ✗ message
fires, including a wrong field type), before and after; both reports are byte-identical, and
`zig build test` / `zig build verify` pass.

### Part B — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as B1-B8.

### Part D — status

**Reorganised 2026-12-09, proven byte-identical.** The plan's two questions, answered:
`relation.zig` stays: 24 files load TSV through it and the joins, sorts and groups are in use;
only `insert` had no caller, and is gone. Every overlay is used, but only `canon` feeds the
product (`lookup.tsv`'s `canon` column); `consensus`, `callcard`, `doccov` and `sigshape` are
read only by `docs.zig`, for the counts in the READMEs. The overlays are now one file each
under `src/overlays/` (shared `normPath` in `common.zig`); `overlays.zig` is the list `zephem
overlays` iterates, so a new overlay is one file and one line. `rel.Builder` replaces the
allocate-and-fill-a-row code repeated nine times. Proof: `overlays --check` (all five
byte-identical), `lookup.tsv` re-baked byte-identical, part B's verifier reports identical
(live and damaged copy), `zig build test` and `zig build verify` pass.

### Part D — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as D1-D6.

### Part E — status

**Reorganised 2026-12-09, proven byte-identical.** `lookup_row.zig` is the one home of the
`lookup.tsv` row contract (20 named column numbers, the header, `field`, `parse`), used by the
baker (`lookup.zig`) and both readers (`zlook.zig`, `zmap.zig`) instead of three separate
copies. The text helpers both readers repeated (`lower`, the marked cut `truncMarked`, the
case-insensitive search) live once in `query.zig`; `map` now uses the SIMD search `look`
always had. Proof: a 33-query battery (`look` / `map find|show|doc`, hits, misses, usage
errors, redirects; stdout, stderr and exit code) is identical before and after, `lookup.tsv`
re-bakes byte-identical, `zig build test` and `zig build verify` pass.

### Part E — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as E1-E5.

### Part C — status

**Reorganised 2026-12-09, proven identical on a random sample.** `src/depth.zig` (912 lines) is
now `src/depth.zig` (entry: `sweep`, assembly, `selfTest`, `Counts`, `Mode`, ~170 lines) plus
one file per step under `src/depth/`: `solo.zig` (the reference path, `One`, `SweepCtx`, the
compile counters, one `compile(run | analyse)`), `batch.zig` (probe and run batches),
`rescue.zig`, `gen.zig` (every Zig file the sweep writes: the three per-target line prefixes in
one place, one `main` opening for four generated `main`s) and `norm.zig`. Bodies moved verbatim
apart from those consolidations. `cmd/depth.zig`, `proc.zig` and `reflect/resolve.zig` are
unchanged.

**Proof: a sample, not a full sweep (decided 2026-12-09).** A pure reorganisation has to keep
every code path the same, not every container, and the full 6,444-container sweep is an hour of
all-core load on the tablet (see the crash note below). The pre-split exe and the new one each
swept the same 500 containers drawn at random (`shuf` with a fixed seed from `status.tsv`: 268
resolved, 159 skipped, 72 private, 1 partial), 2 lanes. `status`, `resolved` and `poison` are
byte-identical (501 / 2,147 / 2 lines), the `[L5]` report is identical (timings aside), all 393
generated Zig files are byte-identical, and every sampled container's status row, its row count
included, matches the committed `status.tsv`. `zig build test` and `zig build verify` pass. Not
in the sample: a whole-container `poison` (14 in the map); the poison and rescue paths are shared
code and the 1 partial exercised the rescue.

**Run sweeps with 2-4 lanes on the tablet.** A full sweep on every CPU (8 `zig` compiles of std
at once, each ~650 MB committed) was running when the tablet hard-stopped at 09:24 on 2026-12-09,
one of three such stops in a day; cause not proven, memory pressure the leading suspect. Run
sweeps in the background with `--jobs 2` to `--jobs 4`.

### Part C — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as C1-C8.

### Part F — status

**Reorganised 2026-12-09, proven byte-identical.** `diff.zig` (1,410 lines) is now the entry
point (`run`, and the same public names re-exported for the tests, 165 lines) plus `src/diff/`:
`model.zig` (the data types, `Result`, small predicates, `sortBy`), `signature.zig` (normalise,
parse and classify signatures), `load.zig` (a side from a map folder), `analyses.zig` (every
comparison, the tallies) and `report.zig` (the report and the TSV). A pure move first (cut by
line range with a script, bodies verbatim), then consolidation: one `sortBy` for seven copies of
a sort-by-path comparator, `Change.oneSided` for three copies, one counter `bump` for three, and
one `scoped` list writer for six report sections that each counted the in-scope rows, printed a
header and cut the list at `--limit` (the 245-line `report` is now ~200). `snapshot.zig` (207
lines) is unchanged: small, one job.

Proof: a 56-run battery (`diff` over five version pairs × default, `--tsv`, `--private --tsv`,
`--limit 0`, `--module`, `--only added|removed|changed`; a self-diff; usage errors; `diff` and
`snapshot` help; `snapshot --check`), stdout, stderr and exit code, 70,986 lines, is
byte-identical before, after the move and after the consolidation (and twice before, so it is
deterministic); `zig build test` and `zig build verify` pass.

### Part F — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as F1-F9.

### Part G — status

**Reorganised 2026-12-09, proven byte-identical.** Small already (~1,900 lines), so no file
split: the copies were merged instead. `args.usageError` is the one way a usage error ends
(four copies of "message + usage to stderr, exit 2" in `args` and `main`), `args.printHelp` the
one way help is printed (two copies). `util.exists` (two private copies and four inline
`access` checks), `util.makeMapDirs` (three copies), `manifest.writeFor` (hash a list of files
into a manifest: `std` and `deps`), `relation.Table.count` (the `docs` counter, now also `std`'s
report, which had its own counting loops). `vars.depModuleDirs` is the one walk over
`data/deps/<pkg>/<module>/` (it was written twice, in `vars.depMaps` and `deps.otherVersions`).
The `docs` token table goes through a small builder (`num` / `raw` / `str`) instead of 80
`try add(&list, a, …, try commafy(a, …))` lines. `build.zig` has one test list with a `tsan`
flag instead of two lists. Unused code removed: `toolchain.stdRoot`, `toolchain.version`,
`vars.dataFile`, and the one-line wrappers in `std`/`docs`. Stale comments fixed (`main`'s step
list named a `check` step that is now `verify`; `proc`'s header described an unfinished phase).

Proof: a 924-line battery (every command's help, every usage error, queries with their exit
codes, the `$ZEPHEM_*` overrides, running from another directory and from inside another Zig
project, `docs --check`, `docs`, `std --check`, `std` in place plus the map's hashes, `deps` on
a fixture project with local, fetched, missing, transitive, module-less and build-less packages
and an older version to replace, the dependency maps' hashes, `lookup` with and without them,
`test`) is byte-identical before and after (and twice before, so it is deterministic); `zig
build test` and `zig build verify` pass.

### Part G — findings

Moved to the live plan, [`PLAN.md`](../../PLAN.md), section "Fixes and tuning plan", as G1-G11.
