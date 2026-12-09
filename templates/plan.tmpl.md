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
   the full depth sweep is an hour of all-core work, so it is proven on the fixed 500-container
   sample unless the owner asks for the full run.

### Phase 0 — baseline and instruments (before any fix)

Phase 0 is done: `zig build battery` (the proof batteries) and `zig build bench` (the timings,
lab book E50 and E51) are the instruments for every change below.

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
     quote-aware splitter in `parse/text.zig` (`dottedParent`, `lastSeg`, `pathDepth`,
     `nthDot`), used by the walker, the index, `util`, `lookup`, the overlays, the depth sweep
     and `diff`; tested in `src/test/path_test.zig`. The frozen 0.16.0 and 0.17.0 snapshots keep
     their old `consensus` owners (frozen history; nothing reads that column across versions).
  2. **Collapsing whitespace**: `sig.collapse` (spaces and tabs) and `parse.text.collapse` (also
     `\r` `\n`) differ. **G16**.
  3. **The lookup table's columns**: defined once in `lookup_row.col`, but the writer
     (`lookup.zig`) fills rows by literal number (`row[14] = …`). Part of **E3**.
  4. **Exact-name rank**: `look` drops a builtin's `@`, `map find` does not (**E3**).
  5. **The private filter in `diff`** (**F2**, **F3**); everywhere else privacy is consistent
     (`diff`'s `isPub`, and `look`/`map`, which find decls at their public home).
  6. `escapeTsv` is copied into `parse/langref.zig` on purpose (a file belongs to one module);
     same behaviour, left as is.
- **P1.3 Work done twice or done slowly: done** (2026-12-09, lab book E54), ranked by what
  phase 0 measured (medians; the floor, starting zephem and printing help, is 21 ms):
  1. **C1** the depth probe: 81 s warm / 198 s cold of the 500-container sample (an hour of
     all-core work for the full sweep).
  2. **G12** the extractor rebuild: 14.5 s of every `std`, about 29 s of every `std --check`.
  3. What is left of `std` (about 2 s) and `std --check` (about 3 s): loading `nodes`, `attrs`
     (190k rows) and `builtins` twice, once for the report and once for the self-check;
     `classifyFactory` twice per fn (**A5**); `manifest.hexFor` a linear scan. Split into stages
     once G12 is fixed, before changing any of it.
  4. `diff` 284 ms (`Table.cell` looks each column up by name on every row, ~280k rows per
     side), `lookup` 254 ms, the overlays 220 ms (`attrs` loaded twice, `resolved` three times,
     **D4**), `snapshot --check` 146 ms, `docs` 113 ms.
  5. Queries 37-39 ms, so 16-18 ms above the floor: the whole 17.7 MB `lookup.tsv` read and
     scanned per query, rescanned per redirect hop, seven manifests re-read by `ensure` (**E4**).
     Small per call, but zcanon's hook and agents run many.
  6. `soloReflect` formats the status twice (**C4**): negligible beside a compile.

Phase 1 is done (P1.1-P1.3). Phase 2 is under way: the dotted-path family (E2, C7, D7) is
fixed.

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
| R1 | Remove version history, `snapshot` and `diff` | closes F1-F8, G8, F9 | `snapshot.zig`, `src/diff/`, `data/versions*/` |
| R2 | Remove the four unused overlays | closes D1, D3, D4, D6 | `src/overlays/`, `derived/`, manifests |
| R3 | Current Zig only | closes A7 | `parse/compat.zig`, allowances |
| W1 | The index and the map's self-checks | B1, B3, B4, B5, B6, B8 | parse emit order, `derive/index.zig`, `verify/` |
| W9 | The depth sweep | C4, C5, C9 (C1 fixed, E56) | `src/depth/` |
| W2 | The walker's latent cases and `local` edges | A1, A2, A3, A4, B2 | `parse/` |
| W5 | Signatures | E1, G16 | `sig.zig`, `parse/text.zig` |
| W6 | One error path and one exit-code table | E6, E7, G13, G14, G3, G6, G9, G10, G15, D5 | `main.zig`, `args.zig`, every command's exits |
| W7 | Installing a map | G7 | `std` install |
| W8 | `deps` | G4, G5 | `pkg.zig` |
| R4 | The datasheet: table, module pages, `canon` column | D2 | `lookup.zig`, a page writer, `docs.zig` |
| W10 | `std`'s speed | G12, A5, the repeated loads (P1.3 item 3) | `std` command, extractor build |
| W11 | Queries | E3, E5, then E4 | `zlook.zig`, `zmap.zig`, `lookup.zig` |
| R5 | Documents: README, PLAN, data guide | B7, G1, G2, C8, G11 (W12) | `templates/`, `docs.zig` |

R1-R3 go first: they delete code other packages would otherwise fix. W1's B1 changes the index, so
the depth overlay must be re-swept with it; C1 is fixed (E56: the 500-container sample went from
229 s to 33 s cold), so that sweep takes minutes, not an hour. W6 comes before W7-W11: with one error handler in place, their fixes return errors
to it instead of each choosing an exit code.

### Phase 2 — wrong answers (the map, a query or a report says something false)

- **B1 Subtrees are not contiguous in `nodes.tsv`, so `index.tsv` blocks are wrong.** The private
  file nodes `<owner>.@"f.zig"` added after the main walk (45, with 2,092 rows) are written at the
  end, not inside their parent's block: 44 containers' blocks miss children (`std.math` misses 2)
  and 18 hold rows of another container. The index's own check passes because it derives spans
  from depth alone. Fix the emit order (part A) and add the contiguity check (part B).
- **D1 `sigshape.io` is "the signature contains `Io`".** 116 of 953 `io = yes` rows have no
  `std.Io` (`StdIo.Check`, …). Match the type as a word.
- **D2 `canon` groups unrelated paths by a structural type.** 10 of 174 families, 41 rows
  (16 paths share `*anyopaque`, 7 `[32]u8`). Exclude pointers, slices and arrays from identity.
- **B2 `local` edges that leave their container.** 11 edges labelled `local` point outside the
  source's container (a re-exported decl resolves inside its file's private node). Fix the label
  or the definition in the walker's header.
- **D6 `consensus` drops every path containing `(`**, which also drops a quoted name holding a
  parenthesis.
- **D3 `consensus` `read-only` is inflated by construction**: 8,258 of 20,509 rows are platform or
  factory variant nodes reflection can never reach. Separate them (a decision on the column's
  meaning; see "Decisions" below).
- **F2 `deprecations` ignores `--private`** while its "removed while deprecated" rows come from
  `changes`, which `--private` widens. **F3 `valueChanges`' private filter looks only at the new
  side.** One private filter for `diff` (P1.2).
- **F4 `loadExtrasBytes` keeps the first `resolved.tsv` row of a repeated path** and drops the rest
  silently; if they disagree, the diff never sees it.
- **F1 On Windows `diff` cannot name the 0.16.0 / 0.17.0 snapshots** (only as `../versions/<v>`,
  because a version name is joined onto the folder unchecked). Look in both folders, and reject a
  name that is a path.
- **F6 `snapshot --check` misses extra files** in a version folder, and `snapshot` never removes
  files an earlier freeze left.
- **E1 `sig.zig`'s `///` splitter has nothing to split**: the walker strips comments from
  signatures, so 0 of 12,832 carry `///`; the "68 signatures carry prose" contract is stale.
  Remove the dead path or restore the docs it promised.
- **G1 `zephem std --depth N` does nothing**: parsed, validated and printed, never passed to the
  extractor. Remove the flag (and the "depth 24" in the output) or wire it.
- **G5 Two local packages with the same name collide in `deps`** (both keyed `local-<name>`).
- **Latent (no wrong row today; fix with a test that builds the case):** **A1** a re-exported
  namespace loses its file doc; **A2** a re-exported module import becomes a `const` value;
  **A3** `emitErrMembers` splits raw text on commas (a comment holding a comma makes a fake
  member); **A4** `sweepImports` walks found files at depth 1, not the importer's depth + 1.

### Phase 3 — failures that are silent, misleading or crash

- **B5** `derive/index.zig` panics on a failed self-check or an empty `nodes.tsv` (so `deps` on an
  unusual package crashes); **C5** a probe or run batch that hits OOM or a scratch-write error
  panics the whole sweep instead of falling back to solo. Return errors.
- **B6** unreadable numbers count as 0 (`catch 0`) in INDEX's span, CONSERVATION's row count and
  the docs' `maxInt` (a README figure),
  where a malformed cell should fail the check.
- **F5** an out-of-memory in `normalizeSig` reads as "signatures differ" and reports a spurious
  change.
- **G4** `deps` skips an unparsable dependency manifest silently (its dependencies vanish) and
  reports an unparsable `build.zig` as "exports no module".
- **G3** `$ZEPHEM_DATA` pointing nowhere gives `docs --check` a bare `error: FileNotFound`; with the
  override the docs read one map and are written under `data/std/`.
- **G6** `std --check` with a dataset missing fails with a raw error instead of "run `zephem std`
  first"; **G7** `std` installs file by file and then writes the manifest, so an interruption
  leaves a `SHA256SUMS` describing the previous files (stage, then rename).
- **G9** an unknown command prints the usage with no "unknown command" line; **G10**
  `args.value` takes a flag as a value (`depth --only --commit`).
- **D5** `relation.Table.col`'s panic lists only the first column name.
- **F7** `snapshot.Error.SnapshotMissing` / `SnapshotDrift` are never used (the code exits).
- **E6 `look` answers from a stale lookup table when its rebuild fails**: `zlook.zig` drops
  `lookup.ensure`'s error (`else |_| {}`), so the query runs on the old table with exit 0 and no
  word, against its own comment. Reproduced: a stale stamp and a directory where the rebuild
  writes `examples.tsv`. `map` does the same step with `try` (see E7).
- **E7 / G13 An error that escapes a command exits 1 with a bare Zig error.** `main` returns the
  error, so the runtime prints `error: IsDir` and exits 1, which for `look`/`map` means "nothing
  matched" (reproduced with `map` in the E6 setup). One handler in `main`: a message naming
  what failed, exit 3. G3 and G6 are instances.
- **G14 "The map is unavailable" has two exit codes**: 3 for the queries and `diff`, 1 for
  `std --check`, `depth --check`, `snapshot` and `docs`. Use 3 everywhere (table in P1.1).
- **C9 A local failure is recorded as a poison container**: in `soloReflect` a failed scratch
  write, a spawn failure or out of memory becomes a poison row (`spawn failed`), as if std had
  failed to compile. HONEST POISON rejects it afterwards, but the report then blames a poison
  reason, not the local cause. Fail the sweep with the cause instead.
- **G15** a PINNED file that cannot be read for any reason (access denied, a directory) is
  reported as "no PINNED stamp" (`toolchain.pinnedWarning`).

### Phase 4 — runtime (only what phase 0 measured)

- **G12 `std` compiles its extractor on every run**: `zig build-exe -OReleaseSafe parse/main.zig`
  takes 14.5 s each time (no cache hit with the same output path or the default one), so it is
  ~88% of `std` (16.5 s) and about 29 s of `std --check`'s 32 s (two rebuilds). Keep the built
  extractor per Zig version, keyed by a hash of the parser's sources, and rebuild only when that
  changes. The largest measured cost outside the depth sweep.
- **E4** queries: a compact index or a memory-mapped `lookup.tsv`, and one lookup per redirect
  hop. `lookup.tsv` is a contract with zcanon, which reads it directly: its bytes stay identical.
- The repeated loads in P1.3 (`std`, overlays, `diff`), each proven byte-identical and faster.
- The depth sweep's remaining ideas (see "Performance" below): peeling std-error culprits instead
  of halving, and the incremental dev mode.

### Phase 5 — checks, tests and cleanup

- **B3** make the self-checks independent of the writer (CONNECTED and PARTITION use the writer's
  own `parse.parent`); **B4** check what is never checked: duplicate node paths, a single-valued
  attr given twice, unknown edge types and scopes (all clean today); **B8** unit tests for
  `verify/std`, `verify/depth`, `derive/index` (the damaged-copy harness from part B is the shape).
- **E3** `look` and `map find` share their helpers, column numbers and exact-name rank (they
  differ today: `look` ignores a builtin's `@`, `map find` does not).
- Report text (each a stated output change): **B7** the "every attr a known kind" line names 5 of
  9 kinds; **G2** `std` reports as `build_std:`, `docs` as `arch:`, a rejected depth overlay as
  `build_depth:` (Nushell script names); **G8** /
  **F8** the usage, `snapshot.zig` and `versionDir` say `data/versions/`, which on Windows is
  `data/versions-windows/`.
- Stale comments: **E5** `zlook.zig` ("~2 MB table", `query/build_lookup.nu`, a 16-of-20 column
  list); **C8** `reflect/resolve.zig` names `scripts/build_depth.nu` (three places; changing the
  template moves every `<gen>` line, which `normReason` drops). The `proc.zig` half of C8 was
  fixed in part G.
- **G16** two whitespace collapsers with different rules (`sig.collapse`, `parse.text.collapse`;
  P1.2 family 2): one function.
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
