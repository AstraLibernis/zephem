# The data guide — every file, every column, and how they are made

Toolchain: **Zig, end to end.** The three engines extract (parsing std source, reflecting it
through the compiler); the `src/` layer does the glue and the querying (the `zephem` binary).
No Nushell, no Python, no duckdb — the TSV files are the source of truth, queried by
`zephem look`/`map` (or any tool: they're plain TSV).

The snapshot lives in `std/`, pinned to **@@ZIG@@** (`std/PINNED`), split into two groups
by *where each fact comes from*:

| folder | what it holds | producer | trust |
|---|---|---|---|
| **`std/extracted/`** | literal facts read straight from Zig — the parser's shape model (tree, attributes, edges) and the compiler's resolved view | `parse/` + `reflect/` | if a row is wrong, **Zig** said so |
| **`std/derived/`** | computed from the extracted files — the table of contents and the canon families | `derive/` + `src/` | every row **traces back** to extracted rows; nothing invented |

Every dataset in both folders is documented below (columns, counts,
and the self-check that guards it). The clean line: **extracted/ is what Zig says;
derived/ is what zephem computes from it, and can be deleted and rebuilt from extracted/
alone.**

At a glance — the parser's shape model is **@@N_NODES@@ nodes across @@N_FILES@@ files**
(the tree), **@@N_ATTRS@@ attributes** (@@N_DOCS@@ docs, @@N_SIGS@@ sigs, @@N_VALUES@@ values,
@@N_LOC@@ locations, @@N_EXAMPLES@@ test bodies, @@N_MOD@@ modifiers, @@N_ERRMEMBER@@ error members),
and **@@N_EDGES@@ typed edges**; reflect adds
@@N_RES_CONT@@ containers resolved, and two derived files key back to the tree at the same `path`.

## How it works: the datasets

Point it at a Zig source root and it walks the whole logical namespace tree — following
`@import` edges between files and descending inline `struct`/`enum`/`union`/`opaque`
literals and type factories — emitting the **shape model**: three streams that together
describe every node, all keyed by the same dotted `path`.

```
nodes.tsv : path · kind · name · vis          the Tree     — where the node sits
attrs.tsv : path · attr · value               Attributes   — facts it carries about itself
edges.tsv : src · type · target · scope       Edges        — typed references it makes
```

- **the Tree** — the `path` and its kind encode the full containment spine, public **and**
  private (`vis`), in Zig's own source order. `kind` classifies every node: `ns` (an
  `@import`'d file) · `nsref` (a reference to a file expanded elsewhere) · `struct`/`enum`/
  `union`/`opaque` (container) · `fn` · `const` · `alias` (a re-export) · `modref` (a module
  import) · `field` · `tag`.
- **Attributes** — a node's own facts: `loc` (source location), `value` (a field/const's
  written type & default), `doc` (`///` comment), `sig` (a fn's as-written signature),
  `example` (a `test {}` body), `mod` (qualifiers — `extern`/`export`/`inline`/`noinline`/
  `threadlocal`/`comptime`, and `var` vs `const`), and `errmember` (the members of a named
  `error{…}` set).
- **Edges** — the typed references it makes (`has_type`, `alias`, `error_set`, `imports`,
  `delegates`), each **resolved** to a `scope` recording where its target landed — a node in
  its own container (`local`), one elsewhere (`cross`), a primitive, a module boundary, or
  unresolved.

Beside the tree, **`builtins.tsv`** covers the language's builtins (`@intCast`, `@memcpy`, …,
@@N_BUILTINS@@ in all), taken from the compiler's own builtin table and the language reference
that ship with the toolchain, and cross-checked against each other. `zephem look intCast` and
`zephem map doc @intCast` find them like any declaration.

### Why parsing, not reflection

zephem reads source with `std.zig.Ast` rather than `@typeInfo`. Parsing never evaluates
comptime, so platform-gated and "poison" decls (e.g. `std.c.darwin`'s `assert(isDarwin())`)
are just harmless text. This is what lets it map **all** of std — a reflection walk dies on
the first un-evaluatable decl.

## The headline dataset: the full std map

`zephem std` scans the active toolchain's `std` and writes the three streams to
`data/std/extracted/`. On @@ZIG@@ that is **@@N_NODES@@ nodes across @@N_FILES@@ files**
(@@N_PUB@@ public, @@N_PRIV@@ private), max nesting depth @@MAXDEPTH@@ — carrying @@N_ATTRS@@
attributes and @@N_EDGES@@ typed edges.

```sh
awk -F'\t' '$2=="ns"' data/std/extracted/nodes.tsv                        # every std source file
grep -P '^std\.crypto\.' data/std/extracted/nodes.tsv                      # the crypto subtree
awk -F'\t' '$2=="fn"' data/std/extracted/nodes.tsv | wc -l                # public+private fn count (@@N_FN@@)
awk -F'\t' '$2=="has_type" && $4=="cross"' data/std/extracted/edges.tsv   # cross-container type refs
```

### It proves itself — no external oracle

The build is **two passes that must agree**, bundled on purpose:

- **forward** (`parse/walk.zig`) reads the source into the three streams.
- **backward** (the backward check in `zephem std`) re-reads them *the other way* and checks the shapes
  reconcile.

There is no `n_children` count to conserve — depth and parent are read straight off each
`path`. The checks are **referential**: the Tree is **connected** (every non-root path's
parent is itself a node), the kinds **partition** (every row classified once), every
**attribute keys onto a real node**, and every **`local`/`cross` edge resolves to a real
node** — the one invariant that makes the reference graph trustworthy. If the two passes
disagree, `zephem std` exits non-zero and claims nothing.

```
$ zig build std
[forward]  scanning .../std.zig  (@@ZIG@@, depth @@MAXDEPTH@@)
           rows: @@N_NODES_RAW@@   files: @@N_FILES@@   private: @@N_PRIV_RAW@@
[index]    containers: @@N_INDEX_RAW@@   root span: @@N_NODES_RAW@@   max depth: @@MAXDEPTH@@
[attrs]    @@N_ATTRS_RAW@@ rows — doc @@A_DOC_RAW@@ · sig @@A_SIG_RAW@@ · value @@A_VAL_RAW@@ · example @@A_EX_RAW@@
[edges]    @@N_EDGES_RAW@@ rows — resolved @@E_RESOLVED_RAW@@ / unresolved @@E_UNRES_RAW@@
[backward] re-reading the datasets — must reconcile...
VERDICT: ✓ all integrity checks pass
std: ✓ true (forward == backward) and recorded.
```

`data/std/PINNED` records the exact Zig version the snapshot is from. Reruns on the same
Zig are byte-identical (`git diff --exit-code` clean).

The dataset proves itself without any external oracle (above). Separately — as a coverage
sanity-check, not a correctness proof — the provenance lab (`studies/zephem/archive/comparison/autodoc-vs-zephem.md`)
lines this snapshot up against Zig's own autodoc extraction: on the shared public surface the
two reach a near-identical set, and zephem additionally carries fields, enum tags, private
decls, the edge graph, and the resolved layer. See that note for the method and figures.
The check is kept re-runnable: `zig build autodoc-witness -- <out-dir>` drives autodoc's own
walker against the live map and an independent source lister. Re-run it after
regenerating for a new Zig.

### Reading it efficiently: the table of contents

The whole tree is large — too big to read linearly to answer a narrow question. But because
rows are emitted pre-order, **every subtree is a contiguous block**, so you never have to.
`data/std/derived/index.tsv` is a tiny map (@@N_INDEX@@ containers) of `path · line · span`:
look up a module, then read exactly its block.

```sh
zephem map show std.crypto                          # just the crypto subtree, via the table of contents
sed -n '@@CRYPTO_LINE@@,+@@CRYPTO_SPAN@@p' data/std/extracted/nodes.tsv   # or read the raw block (line @@CRYPTO_LINE@@, span @@CRYPTO_SPAN@@)
```

The index self-checks: the root's span equals the whole file, and the backward check in `zephem std` re-derives
every block from `nodes.tsv` so the map can't drift.


## How it's built

The extractor is **three engines**, split by *what each reads*:

- **[`parse/`](../parse/)** — the **read-it** engine (in full under [The parser](#the-parser)). `parse/walk.zig` follows `@import` from the root **once**
  and walks the whole organism in a single pass → the **shape model**: the Tree (`nodes.tsv`),
  the Attributes (`attrs.tsv` — @@N_SIGS@@ signatures, @@N_DOCS@@ `///` docs, @@N_VALUES@@ field/const
  values, @@N_LOC@@ locations, @@N_EXAMPLES@@ test bodies, @@N_MOD@@ modifiers, @@N_ERRMEMBER@@ error
  members), and the Edges (`edges.tsv` — @@N_EDGES@@
  typed references, resolved to a scope). It **descends type factories** (a `fn(…) type` with one
  `return struct {…}` gets its members under `<fn>()`, e.g. `std.hash_map.HashMap().get`) and gives each
  selective re-export a single canonical home. It reads source as text and never runs the compiler,
  which is what lets it map all of std without dying on poison decls.
- **[`reflect/`](../reflect/)** — the **run-it** engine. `reflect/resolve.zig` does the one job
  parsing can't — subprocess-isolated reflection for the L5 resolved-depth overlay
  (`resolved.tsv`). Resolves real values; dies on poison, by nature.
- **[`derive/`](../derive/)** — the **transform** layer. Reads no Zig at all, only the datasets
  above. The directory holds one engine, `derive/index.zig`, which builds the table of contents
  (`index.tsv`) over the Tree. The one other overlay is the `zephem overlays` subcommand (in `src/`):
  `canon.tsv` dedups/de-aliases resolved types into alias/dup families.

The backward checks, overlays, glue, and query are all Zig (in `src/`, driven by the `zephem`
binary). The dividing line:
**raw source facts go in the parser** (the tree, attributes, and declaration-level edges);
**organisation is deferred to derive** (resolved cross-link graphs, purpose-groupings), and
**body-level edges** (`calls`/`references`) are the parser's next layer. Phases and status:
**`plans/zephem/PLAN.md`**.


## The files in `std/extracted/` — literal facts from Zig

Everything here is a **fact read straight out of Zig** — either from the source text
(the `parse/` engine) or from the compiler's own resolution (the `reflect/` engine).
zephem does not interpret, join, or reshape any of it. If a row here is wrong, Zig
said so; nothing in this folder is zephem's opinion.

The transforms that combine or reshape these files live one level over in
`std/derived/` (below).

Pinned to **@@ZIG@@** (`std/PINNED`); a target-specific subset (see `resolved`/`poison`
below) is **@@TARGET@@** (the host recorded in `std/PINNED`).

---

### From the parser (`parse/`) — the shape model

One walk over the source (`std.zig.Ast`, so comptime is never evaluated — platform-gated
and "poison" decls are just harmless text, which is what lets the parser map **all** of
std) emits **three streams**, the three shapes every node has:

- **the Tree** — where a node sits (`nodes.tsv`)
- its **Attributes** — the facts a node carries about itself (`attrs.tsv`)
- its **Edges** — the typed references a node makes to other nodes (`edges.tsv`)

All three key on the same dotted `path`, so they re-join without a lookup table.

#### `nodes.tsv` — the Tree (the headline dataset)
The whole `std` namespace tree, one row per node. A node is a declaration (public **or**
private), a struct/union **field**, an enum **tag**, or a **type-factory member** (a member
of the type a `fn(…) type` returns, pathed under `<fn>()` — e.g. `std.MultiArrayList().append`;
the `()` marks "instantiate first"). Two more node shapes keep what has no access path of its
own: a **variant** — one arm of a const chosen per platform or option (`switch (native_os) {…}`,
`if (cond) A else B`), pathed `<const>.[<label>]` like a tuple field's `[0]` (e.g.
`std.c.IPPROTO.[macos].TCP`; the label is the prong's tags, its `when` attr the full condition)
— and a **file node** `<owner>.@"f.zig"` (private), holding the rest of a file that std reaches
only through `@import("f.zig").Sel` (its private helpers and tests; `Sel` itself is at its
re-export path, and resolves its names in this file). **@@N_NODES@@ rows** (@@N_PUB@@ pub / @@N_PRIV@@ priv)
across **@@N_FILES@@ files**, max depth **@@MAXDEPTH@@**.
Columns: `path · kind · name · vis`  (`vis ∈ pub · priv`).
`kind ∈ ns · nsref · nserr · modref · struct · enum · union · opaque · fn · const · alias · field · tag`.

Emitted pre-order, depth-first, in Zig's own source order — never sorted, never grouped.
Because it's pre-order, **every subtree is a contiguous block** (that's what `../derived/index.tsv`
indexes). The tree carries no `n_children` column: a node's depth and parent are read straight
off its `path`, and the verifier reconciles the tree by that — every non-root path's parent is
itself a node.

#### `attrs.tsv` — Attributes (a node's own facts)
`path · attr · value`. Sparse: a row exists only where the fact is present. **@@N_ATTRS@@ rows**
across nine attributes:

| attr | value | count |
|---|---|---|
| `loc` | source location `file:line` (root-relative, machine-independent) | @@N_LOC@@ |
| `value` | a `field`'s default, or a `const`'s initializer as written (whitespace-collapsed, never shortened) | @@N_VALUES@@ |
| `when` | a variant's condition: its switch prong's values (`.linux, .emscripten`, `else`) or its `if` condition | @@N_WHEN@@ |
| `type` | the type as written on a `field`, or on a `const`/`var` declared `: T` (the `has_type` edge keeps only the name it references: `?*Node` → `Node`) | @@N_TYPES@@ |
| `doc` | the decl's `///` doc-comment, whitespace-collapsed; a file's namespace adds the file's own `//!` doc | @@N_DOCS@@ |
| `sig` | a `fn`'s as-written signature (`fn` keyword through return type, body excluded) | @@N_SIGS@@ |
| `example` | a `test {}` body verbatim (tabs/newlines escaped so it stays one row) | @@N_EXAMPLES@@ |
| `mod` | a decl's qualifiers — `extern` (with its library: `extern "c"`)/`export`/`inline`/`noinline`/`threadlocal`/`comptime`/`var` (sparse; `var` distinguishes a mutable global from a `const`) | @@N_MOD@@ |
| `errmember` | a member of a named `error{…}` set (one row per member) | @@N_ERRMEMBER@@ |

#### `edges.tsv` — Edges (typed references, resolved)
`src · type · target · scope`. Every reference a declaration makes, **with its reach resolved**
in a second pass against the walked node set. **@@N_EDGES@@ edges**, six types:

| type | count | what it links |
|---|---|---|
| `has_type` | @@N_HASTYPE@@ | a fn param/return, a field, or a `const`/`var` declared `: T` → the type it names (an array → its element) |
| `alias` | @@N_ALIASEDGE@@ | a re-export (`pub const X = Y.Z`) → what it points at |
| `error_set` | @@N_ERRSET@@ | an `error{…}` / error-union → its members; `A || B` gives one edge per operand |
| `imports` | @@N_IMPORTS@@ | an `@import` alias → the file/module it names |
| `delegates` | @@N_DELEGATES@@ | a forwarding factory (`fn X() type { return Y(args); }`) → its target |
| `instantiates` | @@N_INSTANTIATES@@ | a `const` built by a call (`Sha256 = Sha2x32(…)`) → the fn it calls |

`scope` records **where the target landed** — the one invariant worth protecting is that a
`local`/`cross` edge always points at a real node:

| scope | count | meaning |
|---|---|---|
| `primitive` | @@E_PRIM@@ | a language builtin (`i32`, `usize`, `type`, …) |
| `local` | @@E_LOCAL@@ | a node inside `src`'s own container (incl. `@This()`) |
| `cross` | @@E_CROSS@@ | a node elsewhere in the tree |
| `module` | @@E_MODULE@@ | outside the tree: an `@import` itself, or a path into a module that is not walked, kept whole (`builtin.os.tag`) |
| `unresolved` | @@E_UNRES@@ | couldn't place it (comptime-built, exotic) |
| `inline` | @@E_INLINE@@ | an inline `struct{…}`/`enum{…}` literal target |
| `generic` | @@E_GENERIC@@ | a comptime type parameter in scope |

**@@E_RESOLVED@@ of @@N_EDGES@@ edges (@@E_RESOLVED_PCT@@% of the resolvable ones)** land on a
node, primitive, or generic param; @@E_UNRES@@ stay unresolved.

the backward check in `zephem std` proves the shapes reconcile: every non-root path's **parent is a node** (the tree
is connected), every **attr keys onto a real node**, and every **`local`/`cross` edge resolves to
a real node** — the links are valid.

#### `builtins.tsv` — the builtins (`@intCast`, `@memcpy`, …)
`name · params · sig · doc · example`. Builtins are not std declarations, so the walk never
sees them, yet they change between releases as much as std does. `parse/langref.zig` reads two
witnesses that ship with the active toolchain: the compiler's own table
(`std/zig/BuiltinFn.zig`, which decides what **exists** and each builtin's arity, `var` when
variadic) and the language reference (`doc/langref.html`, for the signature, prose and first
example). @@N_BUILTINS@@ builtins: @@N_BUILTINS_DOC@@ documented, @@N_BUILTINS_EX@@ with an example,
and @@N_BUILTINS_UNDOC@@ the compiler has but langref does not document (their `sig`/`doc` stay
empty; that absence is the fact).

**Self-check:** the extraction fails if langref documents a builtin the compiler lacks, or if a
documented signature's parameter count disagrees with the compiler's. The backward check re-reads
the file: every row `@`-named once, an arity, and each signature a call of its own builtin.

---

### From reflection (`reflect/`) — what the compiler resolves

`reflect/resolve.zig` reflects each container in its **own isolated subprocess**, so a
poison decl can't kill the sweep. This is the compiler's resolved view — real types,
expanded generics, evaluated const values — the one thing a pure parser cannot see.
These rows are **@@TARGET@@-specific**: a decl gated to another target resolves as
poison here.

#### `resolved.tsv` — resolved depth
`path · kind · detail`. Resolved const values, expanded generics, typed signatures.
On @@ZIG@@: **@@N_RES_CONT@@ containers resolved and @@N_PARTIAL@@ partly resolved (@@N_RESOLVED@@ rows).**

#### `poison.tsv` — what didn't resolve
`path · reason`, each with the compiler's exact first error line (platform / foreign lib /
libc / `@compileError` / timeout). Two kinds of row: a **container** that fails as a whole
(@@N_POISON_CONT@@), and a **decl** of a `partial` container (@@N_DECL_POISON@@) — reflecting
evaluates every decl of a container in one compile, so one bad decl used to blank the rest;
the sweep now finds the decls that fail on their own and reflects the others. Each is an
honest "the compiler couldn't build this here", not a miss.

#### `status.tsv` — the per-container ledger
`path · status · n_rows`. One row per container the sweep was given (skipped ones included), with one of five
statuses: `resolved` (@@N_RES_CONT@@), `partial` (@@N_PARTIAL@@ — some decls failed on their
own), `poison` (@@N_POISON_CONT@@), `private` (@@N_PRIVATE@@ — reachable only through a private
decl, so not reflectable from outside its file: a fact about the path, not a failure) and
`skipped` (@@N_SKIPPED@@ — no Zig expression reaches it: an uninstantiated `()` factory, a `[…]` variant, a private `@"f.zig"` file node; or a switch-built `const` that is a container only through its variants, reflected as a decl of its parent). The verifier re-derives the buckets
from this and reconciles them against `resolved`/`poison`.

Verified by the backward check in `zephem depth` (conservation, registration vs the map, no duplicates).
The reflect sweep compiles every container, the rescue included (see [Reproducibility](#reproducibility)), so its rebuild harness is
`zephem depth --check`, separate from `zephem std`'s `--check` (see `plans/zephem/PLAN.md`).

## The files in `std/derived/` — computed from the extracted data

Everything here is **produced by zephem** from the literal facts in
`std/extracted/` — joins, comparisons, and reshapes. The rule is
strict: **derive never invents a fact.** Every row here traces back to one or more
`extracted/` rows, and each derivative is self-checking against its inputs. Delete this
whole folder and it rebuilds from `extracted/` alone.

Pinned to **@@ZIG@@** (`std/PINNED`).

---

#### `index.tsv` — the table of contents (where to look)
Built by `derive/index.zig` from `extracted/nodes.tsv`. One row per container, recording
where its block lives in the map. Columns: `path · line · span · depth · kind · n_children`.
Because `nodes.tsv` is pre-order DFS, every subtree is a *contiguous* run of rows — so
`line` (1-based, header-aware) + `span` (subtree size) pin the exact block, letting a
consumer read one module in a single ranged read instead of scanning @@N_NODES_RAW@@ rows.
**@@N_INDEX@@ containers.**

```sh
zephem map show std.crypto.aead   # exactly that subtree, via the table of contents
```

Self-checked both ways: `index.zig` asserts root span == total rows and every span ==
1 + Σ child spans before writing; the backward check in `zephem std` re-derives each block's boundary from
`nodes.tsv` depths and confirms `line`+`span` land on each subtree.

#### `canon.tsv` — dedup / dealias families
`path · canon`, from `zephem overlays` over `resolved.tsv` alone. The compiler resolves
every type to a canonical `@typeName`, so two paths that name the *same* underlying type
collide on it. This surfaces exactly those collisions — **@@N_CANON@@ paths in
@@CANON_FAMILIES@@ families** (each `canon` shared by ≥ 2 paths). Verified by
`zephem overlays --check` (every family complete and backed by `resolved.tsv`).

---

Both are deterministic (same `extracted/` → byte-identical) with a `--check` mode
that rebuilds and compares against a committed `SHA256SUMS.<slice>` sidecar.

## The parser

**`parse/` reads Zig as *text* and emits the shape model — three streams keyed by `path`.**
One walk, parse all → output all. It is one of three engines; the other two are at the bottom.
The streams it produces are the product and live one level up in [`std/extracted/`](std/extracted/).

This is the **read-it** engine: it parses `std.zig.Ast` and **never runs the compiler**, so
platform-gated and "poison" decls are just harmless text. That is what lets it map **all** of
std — a reflection walk dies on the first un-evaluatable decl. (Running the compiler is the
job of the sibling [`../reflect/`](../reflect/) engine.)

---

### 1. The shape model — three streams, one walk

Every node in a Zig source tree has exactly three kinds of fact about it, so the parser emits
exactly three streams:

```
nodes.tsv : path · kind · name · vis          the Tree     — where the node sits
attrs.tsv : path · attr · value               Attributes   — facts the node carries about itself
edges.tsv : src · type · target · scope       Edges        — typed references it makes to other nodes
```

- **Tree** is fixed: one containment spine, one row per node, Zig's own source order (never
  sorted, never grouped). Public **and** private decls, tagged `vis`. Depth and parent are read
  off the dotted `path` — there is no `n_children` count to drift.
- **Attributes** are open-ended in kind but bounded per node: `loc`, `value`, `doc`, `sig`,
  `example`, `mod` (qualifiers), `errmember` (error-set members). Sparse — a row exists only
  where the fact is present.
- **Edges** are open-ended in count (a node may make many): `has_type`, `alias`, `error_set`,
  `imports`, `delegates` — each **resolved** to a `scope` recording where its target landed.

> The moment the Tree sorts or groups, it stops being Zig and starts being our reading of Zig.
> The Tree stays a pure mirror; interpretation lives in the derive layer on top.

The product is **ephemeral by design**: never hand-authored, always regenerable from source,
pinned to one Zig version (`std/PINNED` → @@ZIG@@). The product is the pipeline that
reproduces it, not the bytes.

### 2. What it produces (`std/extracted/`)

| stream | shape | what it is |
|---|---|---|
| `nodes.tsv` | Tree | @@N_NODES@@ nodes (@@N_PUB@@ pub / @@N_PRIV@@ priv), incl. fields, tags, and factory members (`<fn>()`) |
| `attrs.tsv` | Attributes | @@N_ATTRS@@ facts — @@N_DOCS@@ docs · @@N_SIGS@@ sigs · @@N_VALUES@@ values · @@N_LOC@@ locations · @@N_EXAMPLES@@ test bodies · @@N_MOD@@ modifiers · @@N_ERRMEMBER@@ error members |
| `edges.tsv` | Edges | @@N_EDGES@@ typed references, @@E_RESOLVED_PCT@@% of the resolvable ones landing on a node/primitive |
| `builtins.tsv` | — | @@N_BUILTINS@@ builtins (`@intCast`, …) from `parse/langref.zig`: the compiler's builtin table + the language reference, cross-checked |

(The `index.tsv` table of contents is built *from* the Tree by the [`../derive/`](../derive/)
engine, not by the parser. Per-column detail lives in the folder README:
[`extracted/`](std/extracted/).)

### 3. How it works

**① Parse, don't reflect.** Built from `std.zig.Ast` — reads source as syntax, never evaluates
comptime. Sees all of std; dies on nothing.

**② One organism walk.** `walk.zig` follows `@import` edges from the root, expanding each file
once, so the whole reachable namespace is one tree. It **descends type factories** — a `fn(…) type`
with one top-level `return struct {…}` gets its produced type's members mapped under `<fn>()` (so
`std.hash_map.HashMap().get` exists); the consts in the factory's body are its machinery and
are left out, except one a public member of the product names (`k1: Block`, `fn initComptime(…)
ReturnType`), mapped private under `<fn>()` since code using the product reaches it — and places each **selective re-export** (`pub const X = @import("f").Sel`)
at a single canonical home under the alias, so a member is never duplicated. When one declaration
is placed in several places (`std.crypto.ecc.Curve25519` and `std.crypto.dh.X25519.Curve` both
select `curve25519.zig`'s `Curve25519`), its home is the best of them, the others aliases of it: a
public path before one under a private node, the declaration's own name before a rename, the shorter
path, and only then the first met. Neither autodoc nor the compiler ranks re-exports (both name a
declaration after the file defining it); this picks the writable name closest to that. The best
placement is known only once the whole tree is walked, so phase 1 runs again with the chosen homes
until they settle (two or three walks), and fails rather than emit a map that did not.

**③ Two-phase edge resolution.** Phase 1 walks the whole tree, emitting nodes and recording every
raw edge. Phase 2 resolves each edge's target against the completed node set — chasing alias chains,
recognizing generic parameters and inline literals, and marking the reach as `local`, `cross`,
`primitive`, `module`, `generic`, `inline`, or `unresolved`. The invariant it upholds: **every
`local`/`cross` edge points at a real node** (one canonical home per member, aliases carry a
resolvable link rather than a copy).

**④ Source-order emission.** The Tree comes out in the exact order the files declare things —
`std`'s children emerge `…BufSet, StaticStringMap, StaticStringMapWithEql, Deque…`, the
non-alphabetical sequence in `std.zig`.

**⑤ It proves itself.** `walk.zig` emits forward; the backward check in `zephem std` re-reads the three
streams the other way and checks they reconcile: the Tree is **connected** (every non-root path's
parent is a node), the kinds **partition**, every **attr keys onto a real node**, and every
**`local`/`cross` edge resolves to a real node**. A dropped, doubled, or dangling row breaks a
check and the build claims nothing.

**⑥ Reproducible.** `--check` does a fresh rebuild and diffs it against the committed snapshot.

### 4. The file

```
parse/
  walk.zig       # entry point: phase 1 (walk, repeated until homes settle), phase 2 (resolve)
               #        → nodes.tsv (Tree) · attrs.tsv (Attributes) · edges.tsv (Edges)
  state.zig      # the shared walk state `W`, one home per declaration, source locations
  emit.zig       # phase 1: each declaration → node, facts, raw edges; imports followed
  files.zig      # reading files; settling re-exported and argument-imported files
  facts.zig      # what a declaration says about itself (docs, sig, modifiers), from the Ast
  text.zig       # pure helpers over source text
  resolve.zig    # phase 2: place each edge target (local · cross · … · unresolved)
  main.zig       # the program `zephem std` builds with the target Zig: walk <std.zig> <nodes> <edges> <attrs>
  langref.zig    # builtins.tsv from the compiler's builtin table + langref (run by zephem itself)
```

One walk, one two-phase resolver, three writers, split by step so each file fits in one reading.
Each step passes state to the next only through `W`. `zephem std` builds it into its
own program (`main.zig`) **with the Zig whose std it maps** and runs it, so each std is parsed by
its own release's parser. Only the current Zig is supported. A file that still fails to parse becomes an `nserr`
node, and for std the backward check rejects any. `zephem deps` imports `walk.zig` in-process as
the `parse` module.

### 5. Running it

```sh
zig build std        # or: zephem std [--check]  — rebuild the three streams (+ the TOC), verify, record
```

---


**Deferred edges** (preserved in git history, added back as their own layer once the base is
settled): **body-level `calls` and `references`** — who calls/reads what inside a function body,
a heavier walk than the declaration-level edges the parser emits today.

## Reflection

**`reflect/` asks the *compiler* what the parser can't see.** Where [`../parse/`](../parse/)
reads Zig as text (total coverage, never runs it), `reflect/` *evaluates* declarations to
capture their resolved truth — real constant values, expanded generics/aliases, fully-typed
signatures with error sets. It is one of three engines; its outputs live one level up in
[`std/extracted/`](std/extracted/), keyed to the map by the same `path`.

Reflecting evaluates decls, so a platform-gated or `@compileError` ("poison") decl makes a
reflecting program *fail to compile*. That single fact shapes the whole engine: **reflect one
container per subprocess**, so a poison decl kills only its own process and the sweep marches on.
This is the exact opposite trade-off from the parser — depth over totality, bought with isolation.

These rows are **@@TARGET@@-specific** (the host recorded in `std/PINNED`): a decl gated
to another target resolves as poison here. Pinned to **@@ZIG@@**.

---

### 1. Purpose — the facts parsing cannot compute

The parser records *what is declared and where*. Reflection records *what it resolves to*:

- **constant VALUES** — the real `Sha256.digest_length = 32`, not the source expression.
- **expanded types** — a generic/alias resolved to its canonical `@typeName`.
- **typed signatures** — a function's fully-resolved type, error set included.

One row per resolved public decl, keyed by the map's `path`:

```
path · kind · detail
```

### 2. What it produces (`std/extracted/`)

Every container in the map is swept, with one of five outcomes — it **resolved**; it is
**partial** (some of its decls fail on their own: they are found by analysing the decls in
groups sized from the failure rate seen so far, one at a time where most fail, and the rest are
reflected); it's **poison** (the container itself fails); it's
**private** (reachable only through a private decl, so not reflectable from outside its file);
or it's **skipped** (an uninstantiated `()` factory: no type args, so there is nothing to reflect
yet; a `[…]` switch/if variant: one platform's arm, while the const itself is reflected for this
target, as a decl of its parent; or a private `@"f.zig"` file node, which no expression reaches).

| dataset | purpose | shape |
|---|---|---|
| `resolved.tsv` | the resolved facts — const values, expanded generics, typed fn sigs. `kind ∈ type · const_int · const_bool · fn · const_other` | `path · kind · detail` |
| `poison.tsv` | what *didn't* resolve — a poison container, or a failing decl of a partial one — each with the compiler's own first error line (platform / foreign lib / libc / `@compileError` / timeout) | `path · reason` |
| `status.tsv` | the per-container ledger — one row per container the sweep was given; the verifier re-derives the five buckets from it | `path · status · n_rows` |

On @@ZIG@@: **@@N_INDEX@@ containers swept → @@N_RES_CONT@@ resolved + @@N_PARTIAL@@ partial (@@N_RESOLVED@@ rows) / @@N_POISON_CONT@@ poison + @@N_DECL_POISON@@ failing decls / @@N_PRIVATE@@ private / @@N_SKIPPED@@ skipped.**

#### Planned — the same sweep, more facts

The engine is being **expanded**. The costly part is the reflection sweep itself, so new facts
ride the *same* per-container pass (reflect once, emit more) rather than adding new sweeps:

| dataset | purpose | shape |
|---|---|---|
| `errors.tsv` *(planned)* | the error-set members of each fn — what it can fail with, expanded from inferred/merged sets a parser can't see | `path · error_name` |
| `layout.tsv` *(planned)* | ABI/memory layout: `@sizeOf` / `@alignOf` per type (field `@offsetOf` a later extension) | `path · size · align` |
| `typeinfo.tsv` *(planned)* | the structured `@typeInfo` bits a type name doesn't show — pointer size/const/sentinel, enum tag+exhaustiveness, struct/union layout, int signedness/bits | `path · type_kind · attrs` |

### 3. How it works — the extraction method

**① Batches, with a solo base case.** `resolve.zig` is a *template*. `zephem depth` reuses its
reflection helpers in generated files: first ~50 `export fn` probes per object file, analysis only,
to find the containers that fail (each failing probe reports its own error, attributed by line
range; a batch with an error inside std is split in half); then ~200 clean containers per binary,
each introduced by a `#zephem-target` line. Any batch that cannot be settled splits down to one
container, handled the original way: the template's `TARGET_PATH` / `TARGET` / `SKIP` lines
rewritten for it, compiled and run alone (`--solo` runs every container that way). Both paths
produce byte-identical datasets.

The analysis-only checks (the probes, and the rescue's per-decl checks) go to one kept-running
compiler per lane (`zig build-obj -fno-emit-bin -fincremental --listen=-`): it re-checks a
rewritten file without re-analysing std, and is restarted when it moves to another job, since it
slows as it accumulates. `--cold` uses a fresh compiler per check instead; both give the same
bytes. Binaries are always built with Zig's default code generator: another one changes what
some decls report (`std.lang.VaList` is disabled only under LLVM), and the map records what a
default compile says.

**② Read the type with `@typeInfo`.** For the target type it walks `@typeInfo(T).…decls`, and for
each public decl reads `@TypeOf`/`@field`/`@typeName` — emitting a resolved value (`const_int`,
`const_bool`), a resolved `@typeName` (`type`), or a typed `fn`. It descends **one** level into
non-container types (so `sha2` yields `Sha256` *and* `Sha256.digest_length = 32`), never into child
containers (they reflect on their own turn — `SKIP` prevents double-emission).

**③ Poison is contained, not hunted.** A subprocess that fails to compile is recorded as
`path · reason` with the compiler's first error line, and the sweep continues. Works-or-doesn't is
the whole verdict; a timeout gets its own honest reason (`timeout after Ns`) so it never
masquerades as a compile error.

**④ Data-parallel sweep.** The batches are independent, so they run one lane per CPU, each in its
own scratch file + subprocess; results are placed back in target order, so the bytes match a serial
sweep exactly.

**⑤ Reproducible — with two volatiles normalized out.** `--check` runs two fresh sweeps and diffs
them. Anonymous-type disambiguators (`__struct_NNNN`, a semantic-analysis counter that drifts
between identical compiles) drop their digits; absolute toolchain paths in poison reasons render
relative, and a location inside the generated file drops its line and column (`<gen>: error: …`,
which also makes a batched reason equal the solo one) — without this, byte-for-byte
reproducibility would false-fail.

**⑥ It proves itself.** the backward check in `zephem depth` re-reads the three files and reconciles them:
Σ status row-counts == resolved rows, every listed container is real in `index.tsv`, no path
resolves twice, every poison reason is a real compiler error or a timeout.

> Reproducibility is **separate from the commit on purpose** — a sweep compiles every container
> (the rescue included), so it is *never* wired into
> `zephem std`'s `--check`, which must stay fast. See [Reproducibility](#reproducibility).

### 4. The files

```
reflect/
  resolve.zig   # the per-container reflector (a template; TARGET rewritten per call)
```

One file — the reflector. The orchestration (per-container rewrite, the parallel sweep, poison
capture, the manifest) lives in `zephem depth`, because it drives Zig rather than
being Zig. (`resolve.zig` left at its default `TARGET` is a runnable self-test: `zig run reflect/resolve.zig`.)

### 5. Running it

```sh
zephem depth --only std.crypto.hash.sha2   # one container (depth on demand)
zephem depth --commit                       # full sweep → extracted/ + SHA256SUMS.depth
zephem depth --check                        # prove the committed overlay rebuilds
```

---


## Reproducibility

"Build it again, prove you got the same thing." This is enforced machinery, not an aspiration.
Index: `plans/zephem/PLAN.md` · engines: [parse](../parse/) · [reflect](../reflect/).

> Hand-maintained (not generated from `templates/`) — edit this file directly.

Datasets are **ephemeral by design** — derived, regenerable, never hand-authored. A committed
snapshot is a *pinned cache* of compiler/source truth for one Zig version. So a snapshot you
cannot provably rebuild is just hand-authored data with extra steps: reproducibility is a
**co-equal goal**, asserted mechanically on every run.

---

### Determinism contract — the variance we design out

Output is reproducible only because every non-deterministic input is eliminated by construction:

| source of churn | how it's killed |
|---|---|
| hashmap / dir iteration order | rows emitted in **source order** (pre-order DFS), never map order |
| absolute toolchain paths | rendered **relative to the module root** (`relOf`); in L5 poison reasons, `/usr/lib/zig/std/…` → `std/…` and the scratch `r-<i>.zig` → `<gen>` |
| timestamps / PIDs / RNG | none ever written into a dataset |
| anonymous comptime IDs (`__struct_NNNNN`) | the parse-based layers (L0–L2) never touch them; **L5 reflection does** — the digits drift between identical compiles, so `normRow` strips them while keeping the stable `__struct`/`__enum`/`__union`/`__opaque` marker (this same churn killed the old crypto pipeline) |

---

### Idempotency guard — the proof

A `--check` mode regenerates and asserts the result is **byte-identical**, three ways:

1. **Intrinsic** — two independent fresh rebuilds in one run are byte-identical. Proves the
   *process* is deterministic; needs no baseline.
2. **Regression** — a fresh rebuild reproduces the committed manifest (`SHA256SUMS`). Proves
   today's code + Zig still reproduces the **recorded** truth.
3. **Integrity** — the on-disk snapshot still matches its own manifest. Catches silent
   hand-edits.

A drift in any fails the build loudly. A shared single build path (`regen` in `zephem std`,
`sweep` in `zephem depth`) guarantees the normal build and `--check` cannot diverge.

**Robust regeneration.** Parsing-not-reflection means no input kills the parse layers: an
unreadable file becomes an `nserr` row, a moved file a different path — the snapshot is always
*valid*, and a Zig upgrade produces an additive, diffable delta (which the planned L6 version-diff
layer will render — see `plans/zephem/PLAN.md`).

---

### Two harnesses — fast parses, slow depth (kept separate on purpose)

- **Map + decls (parse): `zephem std --check`** — instant. Every build writes
  `data/std/SHA256SUMS` (a `sha256sum -c`-compatible manifest, hashed in Zig (`std.crypto.hash.sha2`)) over the
  parse-based datasets; `--check` proves the three guarantees per dataset and exits non-zero on
  any drift. New parse datasets register by adding their name to one `names` list.

- **Depth (reflection): `zephem depth --check`** — slow, and deliberately **not**
  wired into `zephem std`. `--commit` records `data/std/SHA256SUMS.depth` over the three L5
  files (`status/resolved/poison.tsv`); `--check` proves the same three ways. It lives
  apart because the map is a parse (instant) while an L5 rebuild is a full reflection sweep —
  mixing them would wreck the fast map check. See [reflect/](../reflect/) for the layer itself.

---

### The L5 reproducibility story (the hard case)

**Why L5 needed extra work.** The parse layers are deterministic for free (source order, no
comptime). Reflection is not: `@typeName` of an anonymous type carries a compiler-assigned
disambiguator (`E__enum_5797`) that is a *semantic-analysis sequence number*, and it **drifts
between otherwise-identical compiles**.

**Proven, then fixed (2026-06-19).** A control test — two sweeps of `std.Io` on identical
source — disagreed *only* on those counters (`E__enum_5797` vs `5796`,
`timespec__struct_14744` vs `14760`). Left raw, the intrinsic check would have false-failed on
day one. `normRow` strips the volatile digits (keeping `…timespec__struct`); the same pass
relativizes absolute toolchain/scratch paths in poison reasons. After normalization the same
two-sweep test is byte-identical. A full cold sweep then a warm sweep reproduced the committed
snapshot byte-for-byte across all three files, with zero duplicate rows (every distinct resolved
path accounted for).

**Follow-up — `__opaque` (2026-06-19).** The original `normRow` regex covered
`struct`/`union`/`enum` but not `opaque`; on the VM (warm cache) that gap stayed hidden because
the counter landed identically. Rebuilding on a *different machine* surfaced it: 112 `resolved.tsv`
lines drifted, all `…__opaque_NNNNN` (e.g. `Handle__opaque_34566` vs `__opaque_34608`) — exactly
the cross-machine cache-miss case this section describes. The regex now includes `opaque`, the
snapshot was regenerated, and `--check` is byte-identical across machines.

**The cache is part of the story, not cheating.** Zig's cache is content-addressed: a hit
returns exactly the bytes a fresh compile would. So a warm rebuild that *fails* to reproduce
the manifest is a **meaningful signal** — Zig version changed, source changed, or genuine
nondeterminism — not noise. And the disambiguator drift only surfaces on cache *misses* (cold
first build, post-upgrade, a different machine), which is precisely the case the normalization
protects: cache makes local re-runs fast and trivially identical; normalization makes the
snapshot reproducible when the cache can't save you.

## std-windows/ — the Windows map

The reflected layer is target-scoped: compiled on Windows, `std.c`, `std.posix`, `std.os` and
parts of `std.Io`, `std.fs` and `std.process` resolve differently than on Linux. So Windows keeps
its own map in `std-windows/`, shaped exactly like `std/`, and each is regenerated only on its
own OS. zephem picks the one for the OS it runs on (`$ZEPHEM_DATA` still overrides), so switching
machines needs no step. The parsed layer is the same on both, and git stores those identical
files once. The figures in this guide always describe `std/`.

## Dependency maps (`data/deps/`, git-ignored)

`zephem deps <project>` writes one map per module a project's packages export:
`deps/<package-hash>/<module>/` holds `extracted/{nodes,attrs,edges}.tsv`, `derived/index.tsv`, a
`SHA256SUMS`, and a `SOURCE` recording the package, its hash or path, the module's root file and
the Zig version. Same columns as std's files; no reflection layer. The lookup table includes every
map present, and rebakes itself when one is added, replaced or removed.

## Regenerate

```sh
zig build std                # parse → index → verify (extracted/{nodes,attrs,edges}, derived/index)
zephem depth --commit        # reflect sweep → extracted/{resolved,poison,status} (slow; separate)
zig build overlays           # canon → derived/
```

Every step is deterministic (same Zig → byte-identical) and idempotent
(`git diff --exit-code` clean), guarded by a `SHA256SUMS` manifest (main + per-slice
sidecars), each with its own `--check` rebuild proof.

## Query examples

```sh
# search or browse the map with the zephem binary
zephem map show std.crypto        # one subtree, straight from the table of contents
zephem look parse int             # keyword search over name/path/sig/doc/resolved type

# the datasets are plain TSV — query with any tool
awk -F'\t' '$2=="ns"' data/std/extracted/nodes.tsv                                          # every source file
awk -F'\t' '{c[$2]++} END{for (k in c) print c[k], k}' data/std/extracted/nodes.tsv | sort -rn   # kind breakdown
```


## Archived

zephem began life (as `zcrypto`) pointed only at `std.crypto`, via **reflection**, which
resolves real byte sizes and signatures but cannot generalise (a reflection walk dies on the
first platform-gated decl). That pipeline (tools, scripts, datasets, the hand-written crypto
guide pages, the old "layer" model and its plans) was retired on 2026-06-17 and its files
deleted: **no archived `.tsv` lingers to be mistaken for current data.** Recover any of it from
git history:

```sh
git log --all --oneline -- <path>      # find the commit
git show <sha>:<path>                   # print the old file
```

Two later records are kept in the provenance lab (github AstraLibernis/provenance,
`studies/zephem/archive/`), not here: the finished plan that reorganised the code part by part
(2026-12), and a dated coverage comparison with Zig's autodoc (re-runnable as
`zig build autodoc-witness -- <out-dir>`, [`../tools/autodoc-witness/`](../tools/autodoc-witness/)).

## License of the datasets

The datasets under `std/` are extracted from the Zig standard library and contain its
declarations, signatures and doc comments, which are MIT-licensed (Expat, Copyright (c) Zig
contributors; see [`ZIG-LICENSE`](ZIG-LICENSE)). The datasets, including the columns zephem derives,
are released under the same MIT terms. zephem's code is GPL-3.0-or-later; the datasets are not.
