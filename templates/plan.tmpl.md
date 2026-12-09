# zephem — Plan

**What it is.** A complete, self-checking map of the Zig standard library you actually have
installed (and, via `zephem deps`, your project's packages), regenerated from the toolchain's
own source. Its purpose is to let an LLM (or a person) **look std APIs up instead of
recalling them**: `zephem look` / `zephem map` answer from the map, and zcanon checks every
std call against it. Underneath, the map is built as pristine, queryable **datasets**, starting
with the namespace tree and layering on signatures, doc-comments, references and resolved
types, each regenerated and self-checked by the pipeline. The datasets are the foundation,
never prose; the map built on them is the product. Every fact is something the compiler
or source states or computes, nothing authored.

**Two guarantees, both proven, both orthogonal.**
- **True** — every fact is extracted/computed, and the data checks itself (conservation,
  referential integrity). *Is what it says correct?*
- **Reproducible** — the same Zig version rebuilds the byte-identical snapshot, every time.
  *Will building it again give the same thing?*

**The base map is a literal, source-order mirror of Zig** — no sorting, no clustering, no
invented links. That faithfulness is the contract; see [`parse/README.md`](parse/README.md).
Anything we *make up* (purpose groupings, semantic links) is a separate, optional overlay,
never folded into the base.

---

## Direction — how we got here

1. **zcrypto** (retired) — began pointed only at `std.crypto`, via **reflection**, to learn
   crypto. A reflection walk dies on the first platform-gated decl, so it couldn't generalize.
   Whole pipeline retired & deleted (provenance: `docs/archive/README.md`).
2. **zephem** (2026-06-17) — reframed as a general extractor built on **AST parsing**
   (parse-don't-reflect): it reads source as syntax, never evaluates comptime, so it maps
   **all** of std including poison decls. The tool is the extractor, not the crypto.
3. **engine split** (2026-06-21) — split by *what each reads* into three engines: **`parse/`**
   (read source as text), **`reflect/`** (run the compiler → resolved depth), **`derive/`**
   (transform the datasets, read no Zig → index, canon). Docs cut to three (this file,
   `README.md`, `parse/README.md`); the rest retired to the archive tombstone `docs/archive/README.md`.
4. **parser stripped to one file** (2026-06-21) — the parser emitted *only* the structural
   map (`nodes.tsv`); signatures/docs and references were pulled out as "organize later" layers.
   Preserved in git history at commit `933f4a0`.
5. **the shape model** (2026-07) — the parser was rebuilt around the insight that every node has
   exactly three kinds of fact: the **Tree** (where it sits), its **Attributes** (facts it carries),
   and its **Edges** (typed references it makes). The old side-files (`sigs`/`docs`/`fields`/
   `delegates`/`examples`) collapsed into two streams — `attrs.tsv` (@@N_ATTRS@@ facts) and
   `edges.tsv` (@@N_EDGES@@ resolved references) — keyed to `nodes.tsv` by `path`. The parser now
   **follows `@import`** (one organism), **includes private decls** (`vis`), and **resolves each
   edge's reach** in a second pass. The `n_children` conservation law is retired; integrity is now
   referential (connected tree · attrs key on nodes · edges resolve to nodes).
6. **pure-Zig toolchain** (2026-07-16, v0.2.0) — the orchestration/query/doc-gen glue, previously
   Nushell, was ported to Zig and the 22 `.nu` deleted. A real `build.zig` + single `zephem` binary
   (subcommands `std`/`depth`/`overlays`/`docs`/`lookup`/`look`/`map`/`test`) now builds everything;
   the three engines stay in place (`parse/walk.zig`, `reflect/resolve.zig`, `derive/index.zig`).
   The port fixed a latent Nushell bug: `open` CSV-strips quotes from real values (`"test"` → `test`),
   so the Zig reader is *more* faithful. No behaviour change to the datasets otherwise.
7. **depth trim + batch experiment** (2026-07-17, v0.3.0) — `zephem depth` now **skips** the 207
   uninstantiated `<fn>()` factory containers (a new `skipped` status; poison deflated 1134→927,
   resolved unchanged). Also *tried and reverted* batching many containers per `zig run` — measured
   SLOWER at the time; superseded by item 9. See "Performance" below.
8. **three quick-win facts** (2026-07-17, v0.4.0) — added the `mod` attribute (extern/export/inline/
   noinline/threadlocal/comptime + `var`-vs-`const` — a mutable global was previously indistinguishable
   from a const), the `errmember` attribute (named `error{…}` set members), and the **host triple** in
   `PINNED`. All additive attrs / a PINNED line → nodes/edges/index + the reflect layer unchanged.
9. **batched sweep** (2026-09-28, v0.6.0) — `zephem depth` probes containers ~50 per object file
   (analysis only) to find the ones that fail, then reflects the clean ones ~50 per binary. Output
   is byte-identical to the one-container-per-process sweep (kept as `--solo`), and a full sweep
   went from 146–241 s to 16.5 s ± 0.1 s cold. The same work found that zephem's own generated source
   broke on quoted identifiers (`@"PE32+"`), so 4 containers had been recorded as compiler poison;
   they now resolve.
10. **dependency maps** (2026-09-28, v0.6.0) — `zephem deps <project>` maps the modules a project's
   packages export (read from `build.zig.zon` / `build.zig`, never run), each self-checked into
   `data/deps/`; `look`/`map` search them next to std. Also: deprecated aliases are marked on the
   `≡` line, and the README leads with what zephem is for.
11. **the map is the product** (2026-09-26 → 09-29, v0.6.0) — the bundled skill is removed (zcanon
   owns agent usage); the lookup table lives inside the repo and `map` searches it in place,
   rebaking a stale index; builtins are mapped; queries follow alias/delegates edges and suggest
   the nearest name on a miss; Windows builds; ReleaseSafe by default; code relicensed to
   GPL-3.0-or-later (the datasets stay MIT).
12. **every Zig, every reachable name** (2026-10-17 → 10-22, v0.7.0) — ported to Zig 0.17.0, with
   one frozen map per version in `data/versions/<v>/` and `zephem diff <old> <new>`, re-computed
   independently by `verify-diff.py` (Python, in the separate `zchecks` repository). The extractor is built by the Zig whose std it maps,
   so every version folder is made by one extractor; a run that loses data stops instead of
   passing. Checked against two outside witnesses: the compiler (every path it resolves now
   answers a lookup; 4,883 did not) and autodoc (`tools/autodoc-witness/`). The map no longer cuts
   aliases to bare `std` (~1,240 per version), records per-platform switch arms as `[…]` variants,
   follows imports inside switch arms, labeled blocks and call arguments (55 files never read),
   walks multi-return factories and field-type containers, gives each declaration one home (its
   best placement: public, its own name, shortest), maps the factory-body consts the product's
   surface names, and resolves through aliases part-way along a path and through comptime
   params. Reflection no longer blanks a container one bad decl breaks (+4,500 resolved rows).
   `map doc` shows field types and const values; concurrent runs no longer collide.
13. **Zig 0.17.1, the same map on every host** (2026-11-04 → 11-09, v0.8.0) — the map is
   regenerated on Zig 0.17.1 and frozen as `data/versions/0.17.1/` (0.17.0 → 0.17.1: 1 removed,
   14 changed, 20 added public decls). Windows now maps the same rows as Linux: three host-OS
   leaks (ZON-escaped `zig env` paths, `\` in relative locs and in depth error reasons) are
   normalised with no OS branches, Linux output byte-identical. `map` caches the `zig env`
   answer behind its staleness warning in `data/toolchain.cache`, keyed on the zig binary and
   host triple (Windows: 30.1–31.8 ms → 12.7–14.3 ms per query); regeneration still probes every
   time. `lookup.tsv` is baked to a temp file and renamed into place, so a reader that maps it
   is never truncated. `verify-diff` counts an omitted report section as 0 (a patch-release
   diff has no moves or deprecations). zephem's own source uses the 0.17 successors of the
   deprecated std APIs; the extractor still builds on 0.16.

---

## Current status

The datasets live in [`data/std/`](data/std/) (the foundation the map is built from), pinned to **@@ZIG@@**.
Everything below is self-verifying and byte-identical on rerun.

> This table is **status** — what's built and how much. The canonical per-dataset docs (columns,
> purpose, self-check) live once, in the folder READMEs: [`extracted/`](data/std/extracted/) (facts
> from Zig) and [`derived/`](data/std/derived/) (computed). Engine internals: [`parse/`](parse/) ·
> [`reflect/`](reflect/). Don't re-describe datasets here — link to those.

| piece | built by | status |
|---|---|---|
| **the Tree** — `nodes.tsv` | `parse/walk.zig` | ✅ the spine: full std, @@N_NODES@@ nodes (@@N_PUB@@ pub / @@N_PRIV@@ priv) / @@N_FILES@@ files, depth @@MAXDEPTH@@; connectivity-checked |
| **Attributes** — `attrs.tsv` | `parse/walk.zig` | ✅ @@N_ATTRS@@ facts keyed by `path`: @@N_SIGS@@ sigs · @@N_DOCS@@ `///` docs · @@N_VALUES@@ field/const values · @@N_LOC@@ locations · @@N_EXAMPLES@@ test bodies · @@N_MOD@@ modifiers · @@N_ERRMEMBER@@ error members; each keys onto a real node |
| **Edges** — `edges.tsv` | `parse/walk.zig` | ✅ @@N_EDGES@@ typed refs (@@N_HASTYPE@@ has_type · @@N_ALIASEDGE@@ alias · @@N_ERRSET@@ error_set · @@N_IMPORTS@@ imports · @@N_DELEGATES@@ delegates), resolved to a scope; @@E_RESOLVED_PCT@@% of resolvable ones land on a node/primitive; local/cross verified to resolve |
| **factory descent** — `nodes.tsv` | `parse/walk.zig` | ✅ `fn(…) type` factories descended (members under `<fn>()`, e.g. `std.hash_map.HashMap().get`; earlier conditional returns as `<fn>().[return<k>]`; body consts the product's public members name, private under `<fn>()`); delegators record their target as a `delegates` edge |
| **examples** — `attrs.tsv` (`example`) | `parse/walk.zig` | ✅ @@N_EXAMPLES@@ `test {}` bodies, escaped to one row, anchored to the enclosing node |
| **table of contents** — `index.tsv` | `derive/index.zig` | ✅ contiguous-block index, @@N_INDEX@@ containers, self-checked both ways |
| **L5 resolved depth** — `resolved.tsv` | `reflect/resolve.zig` | ✅ @@N_RES_CONT@@ resolved + @@N_PARTIAL@@ partial / @@N_POISON_CONT@@ poison containers + @@N_DECL_POISON@@ failing decls / @@N_PRIVATE@@ private, zero dups |
| **consensus census** — `consensus.tsv` | `zephem overlays` | ✅ compares the two readers; every path tagged read+run @@CON_RR@@ / run-only @@CON_RUNONLY@@ / read-only @@CON_READONLY@@; 0 blanks |
| **canon dedup/dealias** — `canon.tsv` | `zephem overlays` | ✅ @@N_CANON@@ paths in @@CANON_FAMILIES@@ alias/dup families (shared resolved `@typeName`); self-checked |
| **doc coverage** — `doccov.tsv` | `zephem overlays` | ✅ @@DOC_PCT@@% of nodes documented (@@DOC_DOCUMENTED@@ carry `///` docs); per-kind, self-checked vs map + docs overlay |
| **signature shapes** — `sigshape.tsv` | `zephem overlays` | ✅ @@N_SIGSHAPE@@ signatures classed by first-param / Io / generic; self-checked vs the `sig` attrs |
| **call-card** — `callcard.tsv` | `zephem overlays` | ✅ sigs ⋈ resolved merge, @@N_CALLCARD@@ callables: @@CC_BOTH@@ both / @@CC_REFLECT@@ reflect-only / @@CC_PARSER@@ parser-only |
| **doc regeneration** | `zephem docs` | ✅ every markdown doc regenerated from `templates/` with live numbers from `data/std/`; byte-identical on `--check` |
| **reproducibility** | `--check` + `SHA256SUMS` | ✅ map/index instant; L5 in its own `zephem depth --check` (full sweep, machine-dependent) |

We can say *where* anything in std is, *how* it's shaped, and its resolved depth — completely
and provably. That is the faithful skeleton, the compiler's resolved view, a consensus census
that compares the two, and a canon overlay that dedups/de-aliases. Added detail and links come
next, as separate layers.

## Remaining work

**Guiding constraint — map, don't author.** Every fact is extracted from Zig or computed from what
was extracted; zephem never *writes* content. Usage examples come from the std authors' own `test {}`
blocks — we harvest them, never generate them. Where an API has no demonstration in std, that gap is
reported *as data* (an example-coverage overlay), never filled: writing a missing example is the
developer's job, and a fabricated row would carry false authority and break the "if a row is wrong,
Zig said so" contract.

1. **L4 — usage examples, harvested + cross-linked.** The @@N_EXAMPLES@@ `test {}` bodies are already
   captured (`attrs`, `example`), each anchored to its enclosing node. Two steps make them a real
   usage layer, no authoring:
   - **run them** (executing verification — a captured test that no longer compiles is stale signal);
   - **cross-link** each test to *every* public decl it exercises (needs the body-level edges below),
     so one `test sha256` documents `init`/`update`/`final` at once — multiplying coverage far past the
     raw test count over the ~10.6k public-fn+type API surface.
2. **Example-coverage overlay** (derive) — which of the public API surface has a demonstrated usage
   and which doesn't. `doccov` for *examples*. Surfaces the honest gap; does not fill it.
3. ~~**L6 — version diff**~~ — shipped in v0.7.0: `zephem diff <old> <new>` over the frozen
   `data/versions/` folders ([docs/release-diff.md](docs/release-diff.md)).

Each new dataset registers with a harness and ships its own backward check.

## Bench plan: tune or rebuild the code, part by part (opened 2026-12-09)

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

### Part A — found in the 2026-12-09 review (noted, not fixed)

None of these changes the current std map (checked against `data/std-windows/`); each is a case
the code would get wrong on other input.

- **Re-exported namespace loses its file doc.** `emitImport` gives a whole-file namespace the
  importing line's `///` plus the file's `//!`; the same import reached through `emitReexport`
  (`pub const X = @import("f.zig").Sel` where `Sel = @import("g.zig")`) gets only the `///`.
  Today: 0 of 148 documented namespaces affected.
- **Re-exported module import becomes a value.** Through `emitReexport`, `Sel = @import("builtin")`
  (a module, not a `.zig` file) falls through to `emitInit` and is recorded as a `const` with a
  value; `emitImport` records the same thing as a `modref`. Today: no such row.
- **`emitErrMembers` splits raw text on commas.** A trailing comment holding a comma after the
  last member (`Foo // a, b` before `}`) yields a fake member `b`. The parser's tokens already
  give the members exactly. Today: every `errmember` is a valid identifier.
- **`sweepImports` walks found files at depth 1**, not the importing file's depth + 1, so the
  `MAX_DEPTH` bound is applied inconsistently to them.
- **`classifyFactory` runs twice per fn** (`fnEdges` and `emitFn`): same answer, wasted work.
- **`Stats.passes` (phase-1 walks until the homes settle) is counted but never reported**, so the
  multi-pass cost is invisible when measuring.
- **Only Zig 0.17.1 is installed on the tablet**, so the "compiles on every supported release"
  rule (0.16.0, 0.17.x) is not checked here after a change to `parse/`. (Deferred by decision
  2026-12-09: old-Zig compatibility is a later, separate effort; the focus is an accurate map
  from the current Zig.)

### Part B — status

**Reorganised 2026-12-09, proven identical.** `fieldtype.zig` moved beside the checks it serves
(`src/verify/`); the ✓/✗ reporting both verifiers repeated is one helper (`verify/report.zig`);
`verify/std.zig` and `verify/depth.zig` are one function per check instead of one long one.
`derive/index.zig` (133 lines, one job) is unchanged. Proof: a throwaway harness ran both
verifiers on the live map and on a damaged copy with one defect per check (every ✗ message
fires, including a wrong field type), before and after; both reports are byte-identical, and
`zig build test` / `zig build verify` pass.

### Part B — found in the 2026-12-09 review (noted, not fixed)

Checked against `data/std-windows/` unless marked otherwise.

- **Subtrees are not contiguous in `nodes.tsv` — the index's blocks are wrong for some
  containers.** The private file nodes `<owner>.@"f.zig"` that `scopeFiles` / `sweepImports`
  add after the main walk (45 of them, with their subtrees 2,092 rows, 2.4% of the map) are
  written at the end of the file, not inside their parent's block. So `index.tsv`'s promise —
  a container's subtree is the rows `[line, line + span)` — fails: 44 containers' blocks miss
  children (`std.math` misses 2), and 18 blocks hold rows of another container
  (`std.@"treap.zig"`'s block holds `std.crypto.aead.aes_gcm.@"aes_gcm.zig"`). The index
  derives spans from depth alone, so its own self-check (span = 1 + Σ children) still passes,
  and neither verifier tests it. The fault is part A's emit order; the gap is part B's.
- **`local` is lexical, not positional.** 11 `local` edges point outside their source's
  container in the tree (`std.crypto.stream.chacha.ChaCha20IETF` →
  `std.crypto.aead.chacha_poly.@"chacha20.zig".ChaChaIETF`): a re-exported declaration
  resolves inside its file's private node, which `placed` counts as its container. The walker's
  header defines `local` as "inside src's own container"; the definition or the label is wrong.
  EDGES only checks that the target exists.
- **Not independent where it matters most.** CONNECTED and depth's PARTITION use the writer's
  own `parse.parent`, so a bug there is invisible to them. `derive/index.zig` has its own
  `depthOf`, which agrees with `parent` only by convention (both treat every `"` as a quote
  toggle, so an escaped quote in a `@"…"` name would mislead both the same way).
- **Never checked** (all clean today): duplicate node paths, a single-valued attr (`loc`, `doc`,
  `sig`, `type`, `value`, `mod`, `when`) given twice, unknown edge types, unknown scope values.
- **`derive/index.zig` panics** (`std.debug.panic`) on a failed self-check or an empty
  `nodes.tsv` instead of returning an error, so `zephem deps` on an unusual package crashes.
- **Unreadable numbers count as 0** (`catch 0`): the index `span` in INDEX and `n_rows` in
  CONSERVATION, where a malformed cell should fail the check.
- **Stale pass line:** "every attr a known kind (doc/sig/value/loc/example)" names 5 of the 9
  kinds (kept as is so the report stays byte-identical).
- **No unit tests** for `verify/std`, `verify/depth` or `derive/index`: they run only inside
  `zephem std` / `depth` / `deps`. The damaged-copy harness used for the proof is the shape such
  a test could take.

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

### Part D — found in the 2026-12-09 review (noted, not fixed)

- **`sigshape.io` is "the signature contains `Io`".** 116 of 953 `io = yes` rows (12%) have no
  `std.Io` at all: `StdIo.Check`, `CapturedStdIo.Options`, … A word-bounded match on the type
  would fix it.
- **`canon` groups structural types as one identity.** 10 of 174 families are keyed on a
  structural type, 41 rows: 16 unrelated paths share the family `*anyopaque`, 7 `[32]u8`.
  `nominal` excludes primitives and anonymous containers, not pointers, slices and arrays.
- **`consensus` read-only is inflated by construction.** 8,258 of its 20,509 `read-only` rows
  are per-platform / factory variant nodes (`X.[linux]`, `F().[return1]`), which reflection can
  never reach, so they say nothing about parse/run disagreement.
- **Four of five overlays feed only README counts**, while each rebuild loads `attrs.tsv`
  (190k rows) twice, `resolved.tsv` three times and `nodes.tsv` twice, across overlays.
- **`relation.Table.col`'s panic lists only the first column name** (`joinNames` returns
  `cols[0]`), so the message hides the header it means to show.
- **`consensus` drops every path containing `(`** to skip factory members, which also drops a
  quoted name that holds a parenthesis (`@"…(…)"`).

### Part E — status

**Reorganised 2026-12-09, proven byte-identical.** `lookup_row.zig` is the one home of the
`lookup.tsv` row contract (20 named column numbers, the header, `field`, `parse`), used by the
baker (`lookup.zig`) and both readers (`zlook.zig`, `zmap.zig`) instead of three separate
copies. The text helpers both readers repeated (`lower`, the marked cut `truncMarked`, the
case-insensitive search) live once in `query.zig`; `map` now uses the SIMD search `look`
always had. Proof: a 33-query battery (`look` / `map find|show|doc`, hits, misses, usage
errors, redirects; stdout, stderr and exit code) is identical before and after, `lookup.tsv`
re-bakes byte-identical, `zig build test` and `zig build verify` pass.

### Part E — found in the 2026-12-09 review (noted, not fixed)

- **`sig.zig`'s `///` splitter has nothing to split.** The walker strips comments from every
  signature (part A, `fnSig`), so 0 of 12,832 signatures carry `///` today. The "68 signatures
  carry prose" contract in `lookup.zig` and `sig.zig` is stale, and the 39 docs it says exist
  only there are gone from the map.
- **`lookup.tsv`'s `depth` column disagrees with `index.tsv` on 275 containers**:
  `depthStr` counts every `.`, including those inside a quoted name (`std.@"buf_map.zig"` is 2
  in lookup, 1 in the index).
- **`look` and `map find` duplicate each other**: two copies of the lowercase / truncate /
  field-split / sort helpers, the lookup.tsv column numbers in three places (named constants
  in `zlook`, bare numbers in `zmap.parse`, `ncols` in `zmap` and `lookup`), and `zmap` has a
  scalar `ciContains` beside `query`'s SIMD one. Their exact-name rank also differs: `look`
  ignores a builtin's `@` (`exactName`), `map find` does not.
- **Every query reads the whole 17.7 MB `lookup.tsv`**, and `map doc` / `map show` search it
  again per redirect hop (`Map.line` is a scan for `\n<path>\t`). `ensure` also re-reads seven
  manifests per query.
- **Stale comments in `zlook.zig`**: "the ~2 MB table", `query/build_lookup.nu`, and a column
  list that stops at 16 of 20.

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

### Part C — found in the 2026-12-09 review (noted, not fixed)

- **On Windows the probe never attributes an error to its probe, so every failing probe batch is
  halved to solo runs.** `probeSet` compares the error's location with the scratch path it
  wrote, `.zig-cache/zephem-depth\scratch/p-….zig` (`path.join` gives `\`, the print adds `/`).
  The compiler prints the path with every separator as `\` (checked: a file passed as
  `sub\x/p.zig` is reported as `sub\x\p.zig`), so `startsWith(loc, file)` always fails and the
  batch splits down to one-container `zig run`s. Correct results, much slower: very likely most
  of the "probe phase halving batches" cost on this tablet. `normReason` already slashes both
  sides; the probe comparison does not.
- **Rescue compiles are counted as `solo`**, and the rescue phase has no timer (`probe_ms` and
  `run_ms` only), so its cost is invisible in the `[L5]` report.
- **The compile counters are process globals never reset**, so `--check`'s second sweep counts
  the first one's compiles too (the counts are discarded there today).
- **`soloReflect` formats the status twice** (the first, with 0 rows, is only an OOM fallback).
- **A probe or run batch that hits an error (OOM, scratch write) panics the whole sweep**
  (`probeGroup`/`runGroup` → `std.debug.panic`) instead of falling back to solo.
- **`Counts.attempted` includes the skipped containers.**
- **`buildKids` splits paths on every `.`**, quoted names included (same fault as `lookup.tsv`'s
  depth column, part E), so a container under a quoted name with a dot gets a wrong SKIP key.
- **Stale comments**: `reflect/resolve.zig` names `scripts/build_depth.nu` as orchestrator (three
  places); `proc.zig`'s header describes a "Phase 0" plan. Left alone: changing the template
  moves every `<gen>` line (dropped by `normReason`, but the proof is cleaner without it).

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

### Part F — found in the 2026-12-09 review (noted, not fixed)

- **On Windows, `diff` cannot name the Linux snapshots.** Versions resolve under
  `data/versions-windows/`, which holds only 0.17.1; 0.16.0 and 0.17.0 exist only in
  `data/versions/`. They are reachable only as `../versions/0.16.0`, because a version name is
  joined onto the folder unchecked (so any relative path works, which the usage does not say).
- **`deprecations` ignores `--private`.** It always skips a declaration private on both sides,
  but its "removed while deprecated" rows come from `changes`, which `--private` widens: the two
  halves of one list follow different rules.
- **`valueChanges`' private filter only looks at the new side** (`new.decls.get(p)`): a value
  whose path is not a declaration there passes even with `--private` off.
- **`loadExtrasBytes` keeps the first `resolved.tsv` row of a repeated path** and drops the rest
  silently ("resolved.tsv repeats some fn/type paths"); if the repeats disagree, the diff never
  sees it.
- **An out-of-memory in `normalizeSig` reads as "signatures differ"** (`sigEqlNormalized` returns
  false on error), so it would report a spurious change instead of failing.
- **`snapshot --check` misses extra files** in the frozen folder (it compares the live list
  only), and **`snapshot` never removes files** a previous freeze left that the map no longer
  has: a stale file can sit in a version folder, unchecked.
- **`snapshot.Error.SnapshotMissing` and `SnapshotDrift` are never used** (the code exits instead).
- **Docs say `data/versions/`** in `snapshot.zig`'s header and `versionDir`'s comment; on Windows
  it is `data/versions-windows/` (the usage text has it right).
- **0.16.0 and 0.17.0 carry no field rows** (already listed: regenerate them, deferred).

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

### Part G — found in the 2026-12-09 review (noted, not fixed)

- **`zephem std --depth N` does nothing.** It is parsed, validated and printed ("depth 24"),
  but never reaches the extractor (`parse/main.zig` takes exactly four paths). A Nushell-port
  leftover; the usage still offers it.
- **Nushell names in the output:** `std` reports as `build_std:`, `docs` as `arch:` (after
  `build_std.nu` / `build_arch.nu`).
- **`$ZEPHEM_DATA` pointing nowhere gives `docs --check` a bare `error: FileNotFound`**, with no
  file named. Also, with that override the docs read one map but are still written under
  `data/std/`.
- **`deps` hides unparsable manifests:** a dependency's `build.zig.zon` that does not parse is
  skipped silently (`catch &.{}`), so its own dependencies vanish; a `build.zig` that does not
  parse is reported as "exports no module", which is the wrong reason.
- **Two local packages with the same name collide in `deps`:** both are keyed `local-<name>`,
  so the second overwrites the first's map.
- **`std --check` with a dataset file missing fails with a raw error** (it hashes the committed
  files before it looks for `SHA256SUMS`), not the "run `zephem std` first" message.
- **`std` installs file by file, then writes the manifest:** an interruption in between leaves
  a map whose `SHA256SUMS` describes the previous files.
- **`main`'s usage says `snapshot` freezes into `data/versions/`**; on Windows it is
  `data/versions-windows/` (the Part F docs finding, in the top-level help too).
- **An unknown command prints the usage with no "unknown command" line** (unlike an unknown
  flag, which names it).
- **`args.value` accepts a flag as a value:** `depth --only --commit` takes `--commit` as the
  `--only` argument.
- **`src/diff.zig` and `src/zmap.zig` are not `zig fmt` clean** (already so at 17cdbfe).

## The parser (shape model) vs organisation (derive)

The dividing line: **raw source facts → the parser; interpretation → derive.** A node's Tree,
its Attributes, and the declaration-level Edges it makes are all things the source text states
directly, so they belong in the parser. What stays *out* is genuinely editorial: the *resolved*
reference graph (following an edge to its canonical home across the whole program) and
purpose-groupings.

**In the parser now:** the Tree (`nodes.tsv`, public + private), the Attributes (`attrs.tsv` —
`loc`, `value`, `doc`, `sig`, `example`, `mod`, `errmember`), and declaration-level Edges (`edges.tsv` — `has_type`,
`alias`, `error_set`, `imports`, `delegates`), each resolved to a `scope`. Type-factory members
are descended under `<fn>()`; `@import` is followed into one organism.

**Still to add to the parser (raw source facts):**
1. **Opaque factories** — a `fn(…) type` built via `@Type` is invisible to text; resolving its
   members needs instantiated reflection (Phase D). (A factory that returns different
   `struct {…}` literals under conditions is walked since v0.7.0: each earlier return is a
   `<fn>().[return<k>]` variant.)
2. **Facts still captured only as opaque text** — parameter names ⋈ types ⋈ defaults, and pointer
   decorations (sentinel/const/volatile/align, optionality) sit inside the raw `sig` string or are
   stripped by `extractBase` to a base identifier; decomposing them into queryable facts is the
   next parse-side depth (see the audit's extraction-depth findings).

(Shipped in v0.4.0: **modifiers** → the `mod` attr; **error-set members** → the `errmember` attr.)

**Body-level edges — the parser's next layer (deferred) — the *usage graph*:**
- **`calls` / `references`** — who calls or reads what *inside* a function body. A heavier walk
  than the declaration-level edges above; the same shape (`src · type · target · scope`), added
  once the declaration base is settled. This is the piece that answers **"how is X used, and with
  what?"** — composition across decls, which per-decl reflection (isolated, one container per
  process) structurally cannot see. It's also what lets L4 cross-link each test to the APIs it
  exercises.

**True organize-later (derive — never in the parser):**
- **The resolved reference graph** — chase each edge to a single canonical path across the program.
  A relationship layer / "direction" the parser must not bake in.
- **Grouping by purpose** (clustering) — bucket the tree into themes. The most editorial; last.

## Standing items

- [x] **Point the parser at non-std roots** — ✅ **done (2026-09-28): `zephem deps`.** The target
  list is read from the project: `build.zig.zon` dependencies (transitive, local paths included),
  located in `zig-pkg/<hash>/`, and each package's `build.zig` `addModule` calls. Parse layer only;
  the reflect layer stays std-only.
- [ ] Decide: keep snapshots git-tracked, or gitignore them with regeneration as the contract.
- [ ] **Older snapshots lack `field` rows** (noted 2026-11-30; rebuilding deferred by the owner).
  `data/versions/0.16.0/` and `0.17.0/` were frozen before 335843e added one `field` row per
  struct/union field to `resolved.tsv`; only 0.17.1 (Linux and Windows) has them. So `zephem diff`
  across those versions sees no field types. Fix when wanted: regenerate each with its own Zig.
- [x] **Trim reflect waste on `()` factory containers** — ✅ **done** (2026-07-17). An
  uninstantiated `<fn>()` factory can't reflect standalone, so all 207 of them
  used to land in poison; `zephem depth` now **skips them structurally** (a new `skipped` status),
  deflating poison to genuine compile-failures only. Provably safe — no `()` container ever
  resolves. Their real members are Phase D (instantiate the generic, then reflect).

## Performance — what makes the L5 sweep faster, and what doesn't

The sweep reflects **@@N_INDEX_RAW@@ containers**. Measured cold (benchfence, release build, one
pinned core, the compiler cache wiped before every sample): a `zig run` of one container costs
**169 ms**, and **~140 ms of that is analysing std's startup code** (`start.zig`,
`std.process.Init`, `Io`) before it reaches the container; a container that fails to compile still
costs 144 ms. The per-container reflection itself is small: **5.0 ms per container** when 50 share
one binary, with byte-identical rows. So the old one-process-per-container sweep was paying that
fixed cost 4,000 times — and adding lanes did not help (8, 16 and 24 lanes all measured the same:
the CPU was already full).

- ✅ **Probe-then-run batching** (2026-09-28, `src/depth.zig`) — ~50 containers per object file,
  analysis only (`build-obj -fno-emit-bin`), finds the failing ones: an error inside the generated
  file is attributed to its container by line range; an error inside std (which can be shared and
  reported once) makes the batch split in half. The clean containers are then reflected ~50 per
  binary, each introduced by a marker line. Any batch that still fails (a link-only error, a
  timeout) splits in half down to the solo path, so the solo path is the base case of both.
  Proven byte-identical to `--solo` over the full sweep (all three files), and `--check` passes.
  **about 16.5 s ± 0.1 s cold for the full sweep on a Ryzen 7 9800X3D (16 threads; hyperfine, 10 runs, compiler cache wiped before each)**; the solo sweep took 146–241 s on the same machine (2 runs).
  Of the batched time, ~⅔ is the probe phase — mostly batches split because of std-located errors.
- ✅ **The `()` skip** (above) removes the guaranteed-fail compiles. Small, correct.
- ◐ **Peel std-error culprits instead of halving** — the probe phase's remaining cost. Tried
  2026-09-28 and backed out untested: the first version lost the reference trace when a `note:`
  line sat between an error and its trace, and re-probed the same batch forever.
- ✗ **Batching blindly** (2026-07-17) — every batch held a failing container (~23% fail), so every
  batch bisected and paid solo cost plus the failed recompiles. Probing first is what fixed it.
- ✗ **Reporting the rows through `@compileError`** (no binary at all) — slower: comptime string
  formatting in the interpreter (992 ms vs 351 ms on the largest container).
- ✗ **`-fstrip` / `-fsingle-threaded`** — ~40% cheaper, but they change `builtin` values and so
  change the reflected data (`std.debug` reflects differently). Rejected: the map describes a
  normal build.
- ◐ **Incremental dev mode** (reuse prior verdicts, re-reflect only changed containers) — a large
  win for iteration, but *not* the reproducible build, which must ask the compiler cold. Not built.

## Known hardening (from the 2026-06-19 adversarial audit)

- **Generated source broke on quoted identifiers** — ✅ **fixed (2026-09-28).** A path like
  `std.coff.OptionalHeader.@"PE32+"` was pasted raw into a string literal and the SKIP list, a syntax
  error recorded as compiler poison for 4 containers. Paths are now escaped Zig strings and SKIP
  entries bare names (what `@typeInfo` compares against).
- **Poison reasons carried the generated file's line numbers** — ✅ **fixed (2026-09-28).**
  `<gen>:29:55` became `<gen>:32:55` when a licence header was added to the template, breaking
  `depth --check` with no change in what was poisoned. They now read `<gen>: error: …`.
- **Timeouts can masquerade as poison** — ✅ **fixed.** The per-container reflect timeout exits
  124; `zephem depth` now branches on that exit code and records a distinct
  `timeout after Ns` reason, so a speed-gated container can never be mislabelled as a real
  compile-error poison.
- **Snapshot target triple is implicit** — ✅ **fixed (v0.4.0).** `PINNED` now records the host
  triple (`zig <ver>` + `target <triple>`); `staleness` warns on a host mismatch, not just a
  version one. Some poison/resolved rows are x86_64-linux-specific, and the stamp now says so.
  Corroborated externally by the [autodoc coverage comparison](docs/archive/comparison/autodoc-vs-zephem.md):
  the decls autodoc reaches but this snapshot omits are dominated by target-conditional
  `std.os`/`std.c` bindings for non-native platforms (uefi/windows/darwin/bsd) — the same target
  scoping, seen from coverage.

## External validation

- **vs. Zig autodoc** — [`docs/archive/comparison/autodoc-vs-zephem.md`](docs/archive/comparison/autodoc-vs-zephem.md)
  compares this snapshot to Zig's own autodoc extraction, obtained by driving autodoc's own
  `Walk.zig`/`Decl.zig` natively (only the allocator patched). On the shared public-declaration
  surface the two reach a near-identical set; on top of that zephem adds fields and enum tags as
  first-class rows plus the resolved/callcard layer autodoc has no analogue for. The note is a
  **dated** snapshot, not regenerated with the data: it records its inputs and ships the commands
  to re-derive every figure, so drift is detectable by re-running — but, per scope, autodoc's own
  numbers are not rebuilt as part of zephem.
