<!-- GENERATED from templates/derived.tmpl.md by `zephem docs` — edit the template, not this file. -->
# derived/ — computed from the extracted data

Everything here is **produced by zephem** from the literal facts in
[`../extracted/`](../extracted/) — joins, comparisons, and reshapes. The rule is
strict: **derive never invents a fact.** Every row here traces back to one or more
`extracted/` rows, and each derivative is self-checking against its inputs. Delete this
whole folder and it rebuilds from `extracted/` alone.

Pinned to **zig 0.17.1** (`../PINNED`).

---

### `index.tsv` — the table of contents (where to look)
Built by `derive/index.zig` from `extracted/nodes.tsv`. One row per container, recording
where its block lives in the map. Columns: `path · line · span · depth · kind · n_children`.
Because `nodes.tsv` is pre-order DFS, every subtree is a *contiguous* run of rows — so
`line` (1-based, header-aware) + `span` (subtree size) pin the exact block, letting a
consumer read one module in a single ranged read instead of scanning 88479 rows.
**6,441 containers.**

```sh
zephem map show std.crypto.aead   # exactly that subtree, via the table of contents
```

Self-checked both ways: `index.zig` asserts root span == total rows and every span ==
1 + Σ child spans before writing; the backward check in `zephem std` re-derives each block's boundary from
`nodes.tsv` depths and confirms `line`+`span` land on each subtree.

### `canon.tsv` — dedup / dealias families
`path · canon`, from `zephem overlays` over `resolved.tsv` alone. The compiler resolves
every type to a canonical `@typeName`, so two paths that name the *same* underlying type
collide on it. This surfaces exactly those collisions — **674 paths in
265 families** (each `canon` shared by ≥ 2 paths). Verified by
`zephem overlays --check` (every family complete and backed by `resolved.tsv`).

---

Both are deterministic (same `extracted/` → byte-identical) with a `--check` mode
that rebuilds and compares against a committed `SHA256SUMS.<slice>` sidecar. See
[`../../README.md`](../../README.md) for the kind-policy table (who owns what, and which
derivative counts each kind).
