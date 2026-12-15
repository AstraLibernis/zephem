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
invented links. That faithfulness is the contract; see [the data guide](data/README.md#the-parser).
Anything we *make up* (purpose groupings, semantic links) is a separate, optional overlay,
never folded into the base.

---

## Merge: zcanon into zephem (done 2026-12-15)

**Owner, 2026-12-15:** "Merge Zephem and Zcanon. Really they are designed for each other." The
repository that carries on is **zephem**; zcanon moves in as the folder `zcanon/`, with its
history, and keeps its command name `zcanon`. Both are GPL-3.0 and public. Afterwards the owner
deletes or archives github.com/AstraLibernis/zcanon (as with zneuro and zscour).

**Why it is delicate:** zcanon is the live Zig edit hook of the sandbox Claude. Its binary path
`~/workspace/zcanon/zig-out/bin/zcanon` is in `~/.claude/settings.json` (PostToolUse hook) and in
`~/.claude/skills/zcanon/SKILL.md` (about a dozen lines). The old clone stays in place, and its
binary keeps serving the hook, until M2 has switched both files and proved the new binary works.

**Facts found 2026-12-15 (before starting):** both repositories clean, single branch `main`;
zephem 349 tracked files (data/ 94 MB), zcanon 62. Paths that change: zcanon `build.zig:91`
`zephem_sibling_lookup` = `../zephem/data/lookup.tsv` (becomes `../data/lookup.tsv`, inside the
repository: the last sibling link between the two goes away); zephem `tools/bench/bench.zig:42`
`../zcanon/zig-out/bin/zcanon.exe` (becomes `zcanon/zig-out/...`); `zcanon/src/test/tier_test.zig:75`
uses `/home/u/workspace/zcanon/...` only as sample text (check whether it must change).
`git-filter-repo` is installed (`~/.local/bin`). zcanon finds zephem itself in `src/zephem.zig`
(read it in M1). zephem's own docs are generated: edit `templates/`, then `zephem docs`.

| # | What | Done when | Status |
|---|---|---|---|
| M0 | Baseline: zephem's tests and its `--check`s; zcanon `zig build test`; `zcanon doctor` green; note the hook's current behaviour on a planted mistake (a `std.io.getStdOut` line in a scratch file) | the numbers and the planted-mistake output saved in the notes | **done** 2026-12-15: zephem test 76/78 (2 skipped), verify green; zcanon test 246/249 (3 skipped), test-cli 55/55, doctor green; planted line: `[R013] 4:17 std.io.getStdOut is not in the zephem map`, exit 0 |
| M1 | Move: zcanon's history rewritten into `zcanon/` (git-filter-repo `--to-subdirectory-filter zcanon` on a fresh clone), merged into zephem with `--allow-unrelated-histories`; zcanon keeps its own `build.zig` in `zcanon/` (one repository, two build roots, no fetch); the two paths above changed; zcanon's PLAN.md open items listed in zephem's plan, its file archived in `zcanon/docs/archive/` | `git log -- zcanon/` shows zcanon's history; both test suites pass as in M0; no `../zephem` or `../zcanon` path left (`grep`) | **done** 2026-12-15: 138 commits under `zcanon/`, its tags as `zcanon-v*`; both suites as in M0; zcanon finds zephem as the checkout it is built in (the sibling lookup is gone; tested with no recorded location); planted line byte-identical |
| M2 | The hook moves: build `zephem/zcanon/zig-out/bin/zcanon`; `zcanon setup` (or a hand edit) points settings.json's hook and SKILL.md at it; `zcanon doctor` green; the planted mistake gives M0's output through the new binary | M0's output repeated, from the new path; only then is `~/workspace/zcanon` removed | **done** 2026-12-15: `zcanon setup` from the new binary switched settings.json and SKILL.md (backups `.bak`), doctor green; with the old clone moved aside the live hook gave M0's exact output, then the old clone (clean, in sync) was deleted; `zcanon prune`; zllm's hints path fixed (zllm 61f7ac7) |
| M3 | Docs and close: zephem's README (template) gains a map of the two parts and how they connect; zcanon/README.md stays the part's own; memories and notes that name `~/workspace/zcanon` updated; the owner deletes or archives the zcanon GitHub repository, then it is checked gone | every command reachable from the top README; GitHub shows no zcanon repository | **done** 2026-12-15: docs, memories and notes updated; the owner deleted the repository, `gh repo view AstraLibernis/zcanon` cannot resolve it. Old zcanon commit ids map to zephem's in `zcanon/docs/archive/commit-map.tsv` |

Not in this merge: zephem's bench ran zstrata's Windows runtimer from a sibling folder. The
bench was removed 2026-12-15 (owner, W2 below): zephem has no link to another folder.

### W2: the bench goes (owner 2026-12-15)

The owner dropped zephem's bench (loose-ends L1, 2026-12-15): `tools/bench/` and its build step
go, so zephem has no link to another folder.

| # | What | Done when | Status |
|---|---|---|---|
| P0 | Baseline: `zig build test`, `verify`; list the bench files (`tools/bench/` bench.zig, cases.txt, depth-sample.txt; `build.zig` bench step; README template line `zig build bench`; this plan's merge note); check nothing else uses `cases.txt` or `depth-sample.txt` | numbers in the day's notes | **done** 2026-12-15: test 76/78 (2 skipped), verify 5/5; only the bench reads its two data files |
| P1 | Remove `tools/bench/`, the build step, the README template line; the merge's "Not in this merge" note says the bench was removed | `zig build --help` has no `bench`; test and verify as P0; `grep -rn "runtimer\|../zstrata"` empty | **done** 2026-12-15: test 76/78 (2 skipped), verify 5/5 as P0; no `bench` in `zig build --help`; the grep hits only this plan's history text |

### W6: the hook suggests `zcanon fix` (owner 2026-12-15)

Owner (loose-ends L1, 2026-12-15): when a compiler error is one `zcanon fix` can fix, the hook
**suggests** the fix; it never applies it. Z20 (index hash per hook run) stays later.

| # | What | Done when | Status |
|---|---|---|---|
| P0 | Baseline: zcanon `test`, `test-cli`, `doctor`; the hook's output on a planted mistake (a never-mutated `var` and a signed `/`, in a scratch project); read how the hook reports compiler errors (`hook.zig` renderSemantic, `zcanon.zig` semanticBlocks) and `fix.plan` | numbers and the planted output in the day's notes | **done** 2026-12-15: test 247/250 (3 skipped), test-cli 55/55, doctor all ok; planted: `[syntax] 3:9 local variable is never mutated` on the first edit, the build check's `4:14 division with 'i32' ...` from the second. Found: `zcanon fix` misses signed `/`, `/=` and `%=` (P1a) |
| P1a | Found in P0, an older bug: `fix` matches only the node whose first token sits at the error's column, but zig 0.17.1 reports `/` and `/=` at the operator and `%=` at the `.*`, so those three are never fixed (fix_test used made-up columns). Fix: the smallest node of the kind whose span contains the column. Tests first, with the compiler's real lines | new tests fail before, pass after; old fix tests unchanged; `fix --dry` on real compiler output fixes all five kinds | **done** 2026-12-15: 6 tests from zig 0.17.1's real lines, 4 failed before (`/`, grouped `/`, `/=`, `%=`), all pass after; test 253/256 (3 skipped), test-cli 55/55; `fix --dry` on real `zig test` output fixes `/`, `%`, `/=`, `%=`, var, two-argument cast, for capture |
| P1b | Suggest: for the edited file's compiler errors (the syntax check's and the build check's), run `fix.plan`; each edit it finds adds one line: "zcanon fix would change line N: <before> -> <after> (run `zcanon fix <file> <errors>` to apply)". Never writes the file; runs only when there are compiler errors, only for the files this hook run checked. Skill text and README say the hook suggests, never applies | CLI test: a file with a never-mutated `var` and a signed `/` gives both suggestion lines and stays unchanged; an error `fix` cannot handle gives no suggestion line; `zcanon setup` here; the live hook shows the suggestion on a planted signed `/` | **done** 2026-12-15: CLI tests (hook with build check: both lines, file byte-identical; `expected type 'u32'` gives none; `zcanon check` with no build check: the `var` line) and 2 renderer tests; test 257/260 (3 skipped; 200 unit + 57 CLI), test-cli 57/57; `zcanon setup` updated the skill, doctor all ok; live hook on the planted file: `line 3: var -> const`, `line 4: b / 2 -> @divTrunc(b, 2)`, file unchanged. Skill + README document `zcanon fix` (they never had) |

Open, seen in P0 (not part of W6): the first edit in a project the background compiler had not
seen printed neither its errors nor the "first build" notice `semanticBlocks` has for that case.
Open, from the tablet (T4, 2026-12-15): on Windows, `zcanon doctor`/`setup` run outside Claude
Code (a scheduled task) fail the live test with a bare `FileNotFound` when bash is not on PATH;
it should find Git's bash as Claude Code does, or say "bash not on PATH". (The tablet's zsync now
puts Git\bin on PATH, zsync@e720e42.)

### zcanon: open items (carried over 2026-12-15)

zcanon's own plan (goal, flow, roadmap, the bug ledger B1-B43, every entry closed or dropped) is
archived as it was in `zcanon/docs/archive/PLAN-2026-12-15.md`. Its open roadmap items, in its
order of value:

1. **Measure whether the skill's mistakes list prevents anything.** The book counts mistakes,
   not edits, so it has no rate. Count hook runs on `.zig` edits beside the book; report
   mistakes per edit before/after. Shadowing is the line to watch.
2. **Gate std APIs before an edit lands**, only if item 1 shows the stale-memory row is not
   falling: a PreToolUse check running R011-R013 on the text about to be written.
3. **New zsnag rules for silent bugs** the compiler cannot see (unflushed buffered writer,
   `defer deinit` then returning the value, slice of a local array, ownership returned with no
   `errdefer`). Bar: every positive confirmed by the compiler or a test, zero hits on the
   known-good corpus.
4. **A smarter R007**: suppress casts that are visibly guarded (range check just before,
   `std.math.cast`, slice index).
5. **`zcanon fix`, the rest**: the R003/R011/R014 fixes. The hook suggests the fixes it has
   (owner 2026-12-15, W6 above); it never applies them.
6. **Harden the skill's wording**, measured by dogfooding.
7. **zsnag on the full AST** for the heuristic rules (R006/R008).
8. **One installer** for tools + hook + skill + book.
9. ~~**`book publish` after the merge**~~ (found in M0) — **fixed 2026-12-15**: into the
   checkout zcanon is built in, it writes `zcanon/history/` (its own folder, from `git rev-parse
   --show-prefix`); a repo named with `publish on <repo>` still gets `history/` at its top. Tested
   end to end into a throwaway clone with a local bare origin: the commit touched only
   `zcanon/history/` (386 rows merged into the existing record). Publishing stays off here.

---

## Direction — how we got here

1. **zcrypto** (retired) — began pointed only at `std.crypto`, via **reflection**, to learn
   crypto. A reflection walk dies on the first platform-gated decl, so it couldn't generalize.
   Whole pipeline retired & deleted (see "Archived" in the data guide).
2. **zephem** (2026-06-17) — reframed as a general extractor built on **AST parsing**
   (parse-don't-reflect): it reads source as syntax, never evaluates comptime, so it maps
   **all** of std including poison decls. The tool is the extractor, not the crypto.
3. **engine split** (2026-06-21) — split by *what each reads* into three engines: **`parse/`**
   (read source as text), **`reflect/`** (run the compiler → resolved depth), **`derive/`**
   (transform the datasets, read no Zig → index, canon). Docs cut to three (this file,
   `README.md`, `parse/README.md`); the rest retired. Since 2026-12-11 there are three again: `README.md`, this file and the data guide `data/README.md`.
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
> purpose, self-check) live once, in [the data guide](data/README.md), with the engine internals. Don't re-describe
> datasets here — link to it.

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
and provably. That is the faithful skeleton, the compiler's resolved view, and the canon labels
(`same as`, `match`) beside them. Added detail and links come next, as separate layers.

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
   *Owner to confirm before building (2026-12-15):* decision 2 below deleted `doccov` and three other
   overlays because they fed only README counts; this one would be the same kind.
3. ~~**L6 — version diff**~~ — shipped in v0.7.0, removed 2026-12-09 with the version history
   (owner decision: no history; see "The owner's configuration decisions").

Each new dataset registers with a harness and ships its own backward check.

## Fixes and tuning (on the bench 2026-12-09 to 2026-12-11)

zephem was on the provenance lab's bench: audited, fixed and tuned under the lab's rules. That plan
(the rules for every change, the audit, the findings, the work packages and their order) is lab
material and lives in the provenance repository, `studies/zephem/fixes-and-tuning-plan.md`
(github AstraLibernis/provenance). It was closed on 2026-12-11 with no finding open; what it left
for later is listed at its top. The fixes are commits here, each naming the finding IDs it
closes. What follows is what describes zephem itself.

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
   `canon.tsv` as a file goes. (Changed later: it stays as the small labels file, see "datasheet" above.)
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
  Corroborated externally by the autodoc coverage comparison (provenance `studies/zephem/archive/comparison/autodoc-vs-zephem.md`):
  the decls autodoc reaches but this snapshot omits are dominated by target-conditional
  `std.os`/`std.c` bindings for non-native platforms (uefi/windows/darwin/bsd) — the same target
  scoping, seen from coverage.

## External validation

- **vs. Zig autodoc** — provenance `studies/zephem/archive/comparison/autodoc-vs-zephem.md`
  compares this snapshot to Zig's own autodoc extraction, obtained by driving autodoc's own
  `Walk.zig`/`Decl.zig` natively (only the allocator patched). On the shared public-declaration
  surface the two reach a near-identical set; on top of that zephem adds fields and enum tags as
  first-class rows plus the resolved/callcard layer autodoc has no analogue for. The note is a
  **dated** snapshot, not regenerated with the data: it records its inputs and ships the commands
  to re-derive every figure, so drift is detectable by re-running — but, per scope, autodoc's own
  numbers are not rebuilt as part of zephem.
