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
   became roughly ten times faster (lab book E71). The same work found that zephem's own generated source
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
   host triple (it no longer starts `zig` per query); regeneration still probes every
   time. `lookup.tsv` is baked to a temp file and renamed into place, so a reader that maps it
   is never truncated. `verify-diff` counts an omitted report section as 0 (a patch-release
   diff has no moves or deprecations). zephem's own source uses the 0.17 successors of the
   deprecated std APIs; the extractor still builds on 0.16.
14. **fixes, the datasheet, and a faster sweep** (2026-12-09 → 12-10) — the bench
   reorganisation's findings fixed a package at a time (below), with the owner's decisions: no
   version history, current Zig only, four unused overlays gone, what Zig reports is the fact.
   The datasheet became an index that points into Zig's source (one file per module, the
   command, its signature, status and Zig's own first doc sentence). `zephem regen` rebuilds the
   map and every output in one run and starts a depth sweep only with `--sweep`. The sweep was
   taken apart in the lab (E72-E80) and rebuilt: kept-running compilers, 200 containers per run
   binary, an adaptive rescue search with checks written as one function per decl; a full
   Windows sweep is several times faster (timings in the lab book, E77-E80) and byte-identical to
   the committed map.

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
| **canon dedup/dealias** — `canon.tsv` | `zephem overlays` | ✅ @@N_CANON@@ paths in @@CANON_FAMILIES@@ alias/dup families (shared resolved `@typeName`); self-checked |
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
3. ~~**L6 — version diff**~~ — shipped in v0.7.0, removed 2026-12-09 with the version history
   (owner decision: no history; see "The owner's configuration decisions").

Each new dataset registers with a harness and ships its own backward check.

## Fixes and tuning plan (opened 2026-12-09)

**Where this comes from.** The bench reorganisation (parts A-G, finished 2026-12-09, archived in
[docs/archive/2026-12-bench-reorganisation.md](docs/archive/2026-12-bench-reorganisation.md))
split the code into session-sized files and proved each step byte-identical. It changed nothing
the map says. Every problem it found was written down, not fixed: they are all below, with IDs
(part letter + number), and this section is now the one place they live.

**The rules for every change.**
1. **One finding (or one shared root cause) per commit.** The commit names the IDs it closes.
2. **A known-answer test first**: it fails before the change and passes after (a unit test under
   `src/test/`, or a battery case). No fix lands on "it looks right".
3. **The output difference is stated and bounded**: exactly which files and rows change and why.
   Every other output stays byte-identical, proven by `zig build battery -- all` (whose goldens
   the commit updates with exactly the stated lines) and `zig build verify` + `zig build test`.
4. **A tuning change must not change any output at all**, and must be measured faster under the
   lab's benchmark protocol (preflight, warm-up, median of 4, every run verified). A speed-up
   that cannot be measured is not claimed.
5. **Each change is recorded** as an experiment in the provenance lab book; the finding's line
   here is deleted when it is fixed (the record keeps the history).
6. **Load limits.** Heavy jobs on the tablet use 2-4 lanes (three hard stops under all-core load);
   `zephem depth` defaults to the CPUs but at most one lane per 2 GB of RAM (3 here). A sweep
   runs only when the owner asks; a sweep change is proven on the fixed 500-container sample or
   the 33 containers that need a rescue, and becomes a default only after a full sweep is
   byte-identical to the committed map.
7. **What Zig says under a default compile is the fact.** A speed-up that changes the code
   generator, linker or `builtin` values changes the facts (F43: `-fno-llvm` changed 140 rows) and
   is not used.

### Phase 0 — baseline and instruments (before any fix)

Phase 0 is done: `zig build battery` (the proof batteries) and `zig build bench` (the timings,
lab book E50 and E51) are the instruments for every change below. The battery keeps one set of goldens per OS
(`tools/battery/golden/<os>/`, since 2026-12-11): each OS has its own map, path separators and
compiler facts. The cases are the same on every OS. The depth suite sweeps one list of eleven containers:
three that end the same everywhere and all eight whose status differs between the committed
Linux and Windows maps. `tools/battery/cases/depth-expect.tsv` holds each one's status and row
count per OS; a container that is poison or partial on an OS is a known failure there, and the
suite fails when the sweep says otherwise (a known failure that stops failing included). The
Linux goldens were recorded on 2026-12-11. Owed on Windows: `zig build battery -- --update depth`
(the list grew, so its golden was removed; the expectations check that run), and one
`zig build battery -- all` to confirm the `maps` golden, whose `hash` header line was edited by
hand for the `$MAP` case variable.

### Phase 1 — audit (findings are added here as they are found)

- **P1.1 Error paths: done** (2026-12-09, lab book E52). All 148 `catch` sites and 29 exits in
  src/, parse/ and derive/ read. Most are deliberate with a stated reason (best-effort caches,
  "cannot probe, so no warning", analysis-only probes, unreadable files recorded as `nserr`
  nodes, a fallback to a slower correct path). The wrong ones are B5, B6, C5, F5, G3, G4, G6,
  G7 (known) and C9, E6, E7, G13, G14, G15 (new, phase 3). The exit-code table to apply
  everywhere: 0 ok · 1 a check failed or nothing matched · 2 usage · 3 the map or table is
  unavailable or the command could not run.
- **P1.2 The same fact computed in more than one place: done** (2026-12-09, lab book E53).
  Functions defined in several files and every hand-written split were compared. Families, each
  to become one function with a test when its finding is fixed:
  1. **Splitting a dotted path: done** (2026-12-09, lab book E55; E2, C7, D7 closed). One
     quote-aware splitter in `parse/text.zig` (`dottedParent`, `lastSeg`, `pathDepth`), used by
     the walker, the index, `util`, `lookup`, the overlays and the depth sweep; tested in
     `src/test/path_test.zig`.
  2. **Collapsing whitespace: done** (E61, G16): `sig.collapse` went with the dead `sig.zig`;
     `parse.text.collapse` is the one left.
  3. **The lookup table's columns**: defined once in `lookup_row.col`, but the writer
     (`lookup.zig`) fills rows by literal number (`row[14] = …`). Part of **E3**.
  4. **Exact-name rank**: `look` drops a builtin's `@`, `map find` does not (**E3**).
  5. **The private filter in `diff`** (**F2**, **F3**); everywhere else privacy is consistent
     (`diff`'s `isPub`, and `look`/`map`, which find decls at their public home).
  6. `escapeTsv` is copied into `parse/langref.zig` on purpose (a file belongs to one module);
     same behaviour, left as is.
- **P1.3 Work done twice or done slowly: done** (2026-12-09), ranked by what phase 0 measured
  (the measurements are in lab book E54; timings depend on the machine and are not kept here):
  1. **C1** the depth probe: by far the largest (fixed, E56).
  2. **G12** the extractor rebuilt on every `std` (fixed, E70).
  3. What is left of `std` and `std --check`: loading `nodes`, `attrs`
     (190k rows) and `builtins` twice, once for the report and once for the self-check;
     `classifyFactory` twice per fn (**A5**); `manifest.hexFor` a linear scan. Split into stages
     once G12 is fixed, before changing any of it.
  4. `diff` (`Table.cell` looks each column up by name on every row, ~280k rows per side),
     `lookup`, the overlays (`attrs` loaded twice, `resolved` three times, **D4**),
     `snapshot --check`, `docs`.
  5. Queries, a little above the floor of starting zephem: the whole 17.7 MB `lookup.tsv` read and
     scanned per query, rescanned per redirect hop, seven manifests re-read by `ensure` (**E4**).
     Small per call, but zcanon's hook and agents run many.
  6. `soloReflect` formatted the status twice (**C4**, fixed, E82).

Phase 1 is done (P1.1-P1.3). Phase 2 is under way: the dotted-path family (E2, C7, D7) is
fixed.

### What zephem is for, and the datasheet (owner, 2026-12-10)

**Purpose.** A true-to-the-language, compiler-measured index of every usable command in Zig, for
an LLM first (so it never writes a removed or changed API) and, secondarily, a grouped overview
for a person. Usable = public and reachable from `std`, plus the `@` builtins.

**The datasheet is a pointer, not a copy** (R4 done, E68/E69). `zephem datasheet` writes
`<map>/datasheet/`: `README.md` (for an LLM: what the index is, how to read a line, the kinds
found, the file list), one `<module>.tsv` per module (one line per usable command: path · kind ·
signature · source file:line in `lib/std/` · status · the first sentence of Zig's own doc),
`builtins.tsv`, and `OVERVIEW.md` (Zig's own module tree with each module's first doc sentence
and counts). A module over 512 KB is split by sub-namespace, a sub-namespace under 32 KB staying
with its parent. Everything is found in the map on each run: modules, kinds, counts, the version
from `PINNED`; nothing about a Zig version is written into zephem. The joined table of every
column and the per-declaration pages were dropped: they copied the map. `canon.tsv` stays as the
small labels file (`same as`, `match`).

### The owner's rule for the map (2026-12-10)

**What Zig reports is the fact.** A declaration's own path and the type the compiler reports are
never dropped or rewritten because we judge them misleading; our groupings are added beside them
as labelled columns. D2 first removed the 41 `canon` rows whose shared type is a shape
(`*anyopaque`, `[32]u8`; E65), but those paths ARE one type to Zig: they are kept and labelled
`match = shape` (`named` otherwise; E66).

### The owner's configuration decisions (2026-12-09)

**The goal.** Read the whole of Zig, let it express itself (what the compiler reports), and write
datasheets that any person or LLM can read to know what is literally inside it. What does not
serve that goes.

1. **One datasheet per map**: a committed row-per-declaration table (everything in Zig, private
   declarations marked) plus one generated page per public top-level module (~69, public
   declarations only), both committed so they can be read on GitHub without running zephem.
2. **Overlays**: `consensus`, `callcard`, `doccov` and `sigshape` are deleted outright (they fed
   only README counts). `canon` stays only as the datasheet's "same as" column, with D2 fixed;
   `canon.tsv` as a file goes.
3. **No version history**: `data/versions*/`, `snapshot` and `diff` are removed.
4. **Each install owns its own OS's map**: both `data/std/` (Linux) and `data/std-windows/` stay
   committed, each regenerated and depth-swept only on its own OS; docs and pages are generated
   from the map of the machine running zephem.
5. **Current Zig only**: the compatibility code for older Zig (`compat.zig`, the
   deprecated-name allowances) goes.
6. **Documents**: README (what zephem is and how to use it), PLAN, and one data guide (every file
   and column). The other generated READMEs and `docs/*.md` fold into the guide or into code
   comments.

These settle D3, D4, A7 and F9, and make D1, D6 and F1-F8, G8 moot: they close when the code
they are about is deleted.

### Work packages — the open findings grouped by the code they touch (2026-12-09)

Fixed a package at a time: one pass through the code, still one commit per finding or shared
cause (rule 1). The details stay in the phase lists below; this list groups and orders them. A
finding's line is deleted from its phase when it is fixed or its code is deleted.

| # | Package | Findings | Where |
|---|---|---|---|
| W9 | The depth sweep | done (C1, E56; C5, C9, E81; C4, E82) | `src/depth/` |
| W10 | `std`'s speed | A5, the repeated loads (P1.3 item 3); G12 done (E70) | `std` command |
| W11 | Queries | E3, E5, then E4 | `zlook.zig`, `zmap.zig`, `lookup.zig` |
| R5 | Documents: README, PLAN, data guide | G1, G2, G3, C8, G11 (W12) | `templates/`, `docs.zig` |

R1 (version history, `snapshot`, `diff`; closed F1-F9, G8), R2 (the four unused overlays; closed D1, D3, D4, D6) and R3 (current Zig only; closed A7) are done. C1 (E56), B1 (E58) and the rest of W1 (E59: B4-B8; B3 closed by decision, since the
self-checks share the one tested splitter on purpose: a second copy is what P1.2 removed) are fixed;
W2 (E60) is done: B2 was 37 edges (11 `local` that leave their container and 26 `cross` that do
not; the label followed the file a name resolved in, not the map), and A3 was not latent: 14
fake error members from commas in doc comments. A1, A2 and A4 change no row of std and are held
by fixture tests. B1 changed the index, so the Windows depth overlay was re-swept with it (E58). A sweep is needed only when what it reads changes: `PINNED`, `nodes.tsv` or
`index.tsv` (its manifest records them; `zephem std` says whether one is needed, E61). W5 is
done: `sig.zig`'s display splitter was dead (no map signature carries `///`) and is gone, with
its second whitespace collapser (E1, G16). W6 is done (E62): one handler in `main` (an escaping
error names the command and the cause, exit 3), every "could not run" exit is 3, and the exit
table is written once in `args.zig`: 0 done · 1 a check failed or nothing matched · 2 usage ·
3 could not run. The
Linux map (`data/std/`) caught up on 2026-12-11 (regenerated and swept on Linux). W6 comes
before W7-W11: with one error handler in place, their fixes return errors
to it instead of each choosing an exit code. W7 is done (E63): `manifest.install` hashes the
staged files, deletes the old `SHA256SUMS`, replaces each file whole and writes the manifest
last, so an interrupted install leaves no manifest (which `std --check` reports) instead of one
describing the previous files (G7). W8 is done (E64): `deps` reports an unparsable
`build.zig.zon` or `build.zig` (or one it cannot read) as a problem, exit 1, instead of dropping
the package's dependencies or calling it "exports no module" (G4); a local package is keyed
`local-<name>-<8 hex of its project-relative path>`, so two local packages with one name are
both kept, with a warning, and older versions are pruned only after the whole graph is mapped
(G5). C5 and C9 are fixed (E81): a failure of this machine during a sweep (out of memory, a
scratch file that cannot be written, a compiler that cannot be started) is recorded once by
whichever lane meets it, the other lanes stop taking work, and `zephem depth` exits 3 naming the
cause with nothing written. Before, a batch panicked the process, the solo path wrote `spawn
failed` as a container's poison reason (the new test shows the old code even counting such a
container as resolved with no rows), and the rescue silently left its container poison. C4 is
fixed (E82): `soloReflect` formats its status once; beside it, out of memory while building a
verdict used to fall back to the bare path (a status line with no status, a poison line with no
reason) or to a different reason (`timeout` for `timeout after 90s`); it is now a local failure
like the rest, and W9 is done.

### Phase 2 — wrong answers (the map, a query or a report says something false)

- **G1 `zephem std --depth N` does nothing**: parsed, validated and printed, never passed to the
  extractor. Remove the flag (and the "depth 24" in the output) or wire it.
### Phase 3 — failures that are silent, misleading or crash

- **G3** (the rest; the bare error is fixed, E62) with `$ZEPHEM_DATA` set, the docs read one map
  and are written under `data/std/`. Part of R5 (docs from the host's map).

### Phase 4 — runtime (only what phase 0 measured)

- **E4** queries: a compact index or a memory-mapped `lookup.tsv`, and one lookup per redirect
  hop. `lookup.tsv` is a contract with zcanon, which reads it directly: its bytes stay identical.
- The repeated loads in P1.3 (`std`, overlays, `diff`), each proven byte-identical and faster.
- The depth sweep: done for now (2026-12-10, see "Performance" below). Open in the lab: the best
  lane count against memory (H-2026-12-10-4) and the first-launch scan of each new binary
  (H-2026-12-10-5, needs the owner's approval for any Defender setting). Run on Linux on 2026-12-11:
  `resolved.tsv` came back byte-identical to the committed Linux map; `status.tsv`, `poison.tsv`
  and the rest changed only by the rows the fixes of 2026-12-09/10 state.

### Phase 5 — checks, tests and cleanup

- **E3** `look` and `map find` share their helpers, column numbers and exact-name rank (they
  differ today: `look` ignores a builtin's `@`, `map find` does not).
- Report text (each a stated output change): **G2** `std` reports as `build_std:`, `docs` as `arch:`, a rejected depth overlay as
  `build_depth:` (Nushell script names).
- Stale comments: **E5** `zlook.zig` ("~2 MB table", `query/build_lookup.nu`, a 16-of-20 column
  list); **C8** `reflect/resolve.zig` names `scripts/build_depth.nu` (three places; changing the
  template moves every `<gen>` line, which `normReason` drops). The `proc.zig` half of C8 was
  fixed in part G.
- **G11** `src/diff.zig`, `src/zmap.zig`, `tools/autodoc-witness/autodoc_dump.zig` and
  `srcdecls.zig` are not `zig fmt` clean (the battery fixture's `f.zig` is left as it is: it is
  test input).

### Decisions for the owner

None open: D3, D4, A7 and F9 were settled on 2026-12-09 (see "The owner's configuration
decisions" above).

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
- [x] **Trim reflect waste on `()` factory containers** — ✅ **done** (2026-07-17). An
  uninstantiated `<fn>()` factory can't reflect standalone, so all 207 of them
  used to land in poison; `zephem depth` now **skips them structurally** (a new `skipped` status),
  deflating poison to genuine compile-failures only. Provably safe — no `()` container ever
  resolves. Their real members are Phase D (instantiate the generic, then reflect).

## Performance — what makes the L5 sweep faster, and what doesn't

The sweep reflects **@@N_INDEX_RAW@@ containers**. Measured on the Linux desktop (lab book E71):
most of a `zig run` of one container is **analysing std's startup code** (`start.zig`,
`std.process.Init`, `Io`) before it reaches the container, and a container that fails to compile
costs nearly as much; the per-container reflection itself is a small fraction of that when 50
containers share one binary, with byte-identical rows. So the old one-process-per-container sweep
paid that fixed cost once per container, and adding lanes did not help there (the CPU was already
full). The sweep study of 2026-12-10 (lab book E72-E80) measured the same on the Windows tablet
(most of each fresh compile is a fixed start-up paid before it reaches the container, E73) and
rebuilt the engine
around it; the items marked 2026-12-10 below are its result.

- ✅ **Kept-running compilers** (2026-12-10, `src/depth/warm.zig`, E74-E77) — every analyse-only
  check (probes, rescue) goes to one `zig build-obj -fincremental --listen=-` compiler per lane,
  which re-checks a rewritten file without that start-up (E74, E75). It slows as it
  accumulates, so it restarts when it moves to another job (the probe, or one rescued
  container). The error text is the CLI's, byte for byte. `--cold` keeps one fresh compiler per
  check to re-prove the same bytes.
- ✅ **200 containers per run binary** (2026-12-10, E76-E77) — a run binary costs a build and, on
  Windows, a scan on its first launch (a relaunch is far cheaper): fewer, larger binaries.
- ✅ **The adaptive rescue search, checks as one function per decl** (2026-12-10, E78-E80) — a
  failing container's bad decls are found in groups sized from the failure rate seen (one at a
  time where most fail, up to 64 where few do), a failing group split in quarters, not halves;
  each check is written as one function per decl with a direct `@field`, cheaper per decl than
  the old filter that scanned every decl of the container. On the 33 Windows containers that
  need a rescue: 2,194 checks to 1,612, about half the lane time (E79, E80). `--rescue adaptive`
  (the old filter) and `--rescue halves` (the old search) are kept to re-prove the same bytes.
- ✗ **Zig's own code generator for run binaries** (`-fno-llvm`, 2026-12-10, E76-E77) — builds
  quicker but changes facts: `std.lang.VaList` is disabled only under LLVM, and `std.os.wasi`
  links only without LLD (140 rows). The map records a default compile (F43).
- ✗ **Naming every failing decl from one compile** (2026-12-10, E80; the "peel" idea below, with
  structured reference traces instead of text matching) — it names WHICH decls fail with no
  false blame, but an error two decls share is reported once, so the other can be given its
  second error (`std.heap.brk_allocator`); exact reasons would need a check per named decl,
  slower than the adaptive search. What it taught (checks as one function per decl) was kept.

- ✅ **Probe-then-run batching** (2026-09-28, `src/depth.zig`) — ~50 containers per object file,
  analysis only (`build-obj -fno-emit-bin`), finds the failing ones: an error inside the generated
  file is attributed to its container by line range; an error inside std (which can be shared and
  reported once) makes the batch split in half. The clean containers are then reflected ~50 per
  binary, each introduced by a marker line. Any batch that still fails (a link-only error, a
  timeout) splits in half down to the solo path, so the solo path is the base case of both.
  Proven byte-identical to `--solo` over the full sweep (all three files), and `--check` passes.
  Roughly ten times faster than the solo sweep on the same machine (lab book E71). Until
  2026-12-10 most of the batched time was the probe and the rescue, mostly compiles split because
  of std-located errors (now the items above).
- ✅ **The `()` skip** (above) removes the guaranteed-fail compiles. Small, correct.
- ✗ **Peel std-error culprits instead of halving** — tried 2026-09-28 and backed out untested
  (the text matching lost the reference trace when a `note:` line sat between an error and its
  trace). Re-tried 2026-12-10 with structured traces: see "Naming every failing decl" above.
- ✗ **Batching blindly** (2026-07-17) — every batch held a failing container (~23% fail), so every
  batch bisected and paid solo cost plus the failed recompiles. Probing first is what fixed it.
- ✗ **Reporting the rows through `@compileError`** (no binary at all) — slower: comptime string
  formatting in the interpreter is about three times slower than running the binary on the
  largest container.
- ✗ **`-fstrip` / `-fsingle-threaded`** — cheaper, but they change `builtin` values and so
  change the reflected data (`std.debug` reflects differently). Rejected: the map describes a
  normal build.
- ◐ **Incremental dev mode** (reuse prior verdicts, re-reflect only changed containers) — a large
  win for iteration, but *not* the reproducible build, which must ask the compiler. Not built.
  (Not the kept-running compilers above: those still ask the compiler about every container.)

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
