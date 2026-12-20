<!-- GENERATED from templates/root.tmpl.md by `zephem docs` — edit the template, not this file. -->
# zephem

> **ARCHIVED 2026-12-20.** Zig work has ended; new work moves to Rust. This repository is kept read-only as it
> stood (tag `pre-archive-20261220`). Nothing here is maintained.

**A complete, self-checking map of the Zig standard library you actually have installed**, for
the AI (or person) writing Zig against it. Zig's std changes fast, so a model's memory of it is
usually a release or two out of date: `std.io.getStdOut`, `GeneralPurposeAllocator` and
`std.fs.File` are all gone in zig 0.17.1. zephem answers from the source of the toolchain on your
`PATH`, never from memory. `zephem deps` does the same for your project's packages
([below](#your-projects-dependencies)).

## For an LLM: start here

**Before writing Zig against std, read the datasheet** for the OS you target. It is the complete,
compiler-measured list of everything you can use in this Zig, one line per command: the name to
write, its kind, its signature as Zig writes it, a status (`verified`, `deprecated`, `fails here`
…), Zig's own one-sentence description, and the `file:line` in Zig's `lib/std/` where its full
signature and docs live. **If a name is not in it, it does not exist in this version: do not
write it.**

- Windows: [`data/std-windows/datasheet/README.md`](data/std-windows/datasheet/README.md), then
  the module's file, named by its path (`std.mem.tsv`, `std.Io.tsv`, …; a large module's big
  sub-namespaces get files of their own, such as `std.os.linux.BPF.tsv`, all listed in that
  README), and `builtins.tsv` for the `@` builtins.
- Linux: `data/std/datasheet/`, written on the next Linux regeneration (each OS's map is made on
  that OS).
- A person wanting the shape of std first: `OVERVIEW.md` in the same folder (Zig's own module
  tree, each module's first doc sentence and its counts).

The datasheet is an index into Zig, not a copy of it: for anything more than the line gives, open
the `file:line` it names. With zephem built, `zephem look` and `zephem map` answer the same
questions from the command line (below).

## Try it

```sh
zig build                             # → zig-out/bin/zephem
zephem look read file                 # keyword search: what reads a file?
zephem map doc std.ArrayList.append   # one declaration: signature, docs, a real usage
zephem map doc std.io.Writer          # a name from an older Zig
```

```
$ zephem look read file
  std.Io.Dir.readFile  (fn)
      fn readFile(dir: Dir, io: Io, file_path: []const u8, buffer: []u8) ReadFileError![]u8
      → fn (Io.Dir, Io, []const u8, []u8) error{…30 members}![]u8
      ⌁ Read all of file contents using a preallocated buffer. …

$ zephem map doc std.ArrayList.append
# std.ArrayList.append is std.array_list.Aligned().append
  fn append(self: *Self, gpa: Allocator, item: T) Allocator.Error!void
  Extend the list by 1 element. Allocates more memory as necessary. …
  usage (a std test in std.array_list that calls append(; 8 more): …

$ zephem map doc std.io.Writer            # exit code 1: not in this Zig
std.io.Writer not in the map
  did you mean: std.Io.Writer
```

## Why the answers can be trusted

- **Generated, never written.** Every row comes from the toolchain's own files: std's source
  (88,479 declarations across 533 files, public and private), the compiler's
  resolved types, and its builtin table plus language reference (128 builtins).
  Usage examples are std's own tests.
- **It checks itself.** Each dataset is read back a second way and must reconcile: every node
  hangs off a real parent, every reference resolves to a real node. If the check fails, nothing
  is written.
- **It is reproducible.** Regenerating on the same Zig gives byte-identical files (`--check`).
- **It says when it doesn't know.** Exit codes separate a hit (0), a miss (1), a usage error
  (2) and a missing map (3); a map pinned to another Zig version warns instead of guessing.
- **Regenerating is cheap except for the compiler-reflection sweep**, which compiles every
  container and runs only when asked (`zephem regen --sweep`). Measurements, with the machine
  they were taken on, are in the lab book, not here: timing depends on the machine.

## Two parts: the map and the guard

This repository holds two programs, each with its own build:

| part | folder | build | what it is |
|---|---|---|---|
| **zephem** | the root | `zig build` → `zig-out/bin/zephem` | the map: extracts std, checks it, answers `look` / `map` / `deps` |
| **zcanon** | [`zcanon/`](zcanon/README.md) | `cd zcanon && zig build` → `zcanon/zig-out/bin/zcanon` | the guard for an AI writing Zig: the Claude Code skill and post-edit hook, the mistake rules, the book of real mistakes |

They connect in one direction: zcanon reads this map (`data/lookup.tsv`, the `PINNED` stamp,
the `zephem` binary) to check std names in freshly written code, and finds it as the checkout
its own folder sits in. zephem never calls zcanon. zcanon moved in from its own repository on
2026-12-15 with its history (its tags are `zcanon-v*`); its install and commands are in
[`zcanon/README.md`](zcanon/README.md).

## How it works

Point it at a Zig source root and it walks the whole namespace tree as text (it never runs the
compiler, so a platform-gated declaration is just text) and writes three plain TSV streams keyed
by the same dotted `path`: the tree, each node's own facts, and the typed references it makes.
A second engine compiles every container and records what the compiler resolves. Every file,
every column, how each engine works, the self-checks and the reproducibility contract are in
one place: **[the data guide](data/README.md)**.

## Commands

```sh
zig build                        # → zig-out/bin/zephem (ReleaseSafe by default; -Doptimize=Debug to debug)
zephem std                       # map the active toolchain's std → data/std/extracted/
zephem map doc std.fmt.parseInt  # query the map (builds its lookup table on first use)
zig build battery                # every command on fixed cases: stdout, stderr and exit vs tools/battery/golden
```

Every subcommand takes `-h`/`--help` and rejects unknown arguments. The query commands
(`look`, `map`) signal their outcome in the **exit code**, so a script or agent can tell an
answer from the absence of one:

| exit | meaning |
|---|---|
| 0 | found — results on stdout |
| 1 | ran correctly, nothing matched (stdout empty, like `grep`) |
| 2 | usage error — bad flag, missing operand, unknown subcommand |
| 3 | the map or lookup table is **unavailable** — not the same as a miss; regenerate it |

Misses and errors go to stderr; stdout carries only results. `look` keeps results short: an
error set longer than a line folds to its true member count (`error{…30 members}`); `map doc`
prints it whole. Hits from platform bindings (`std.c.*`, `std.os.*`) rank after the portable
API and are counted in the header, unless the query names the platform (`look linux mmap`).
`map doc` also shows usage taken from std's own tests: the declaration's doctest
(`test parseInt {…}`) when it has one, otherwise the shortest test in its namespace that calls
it with an argument count matching its signature, labelled with where it came from. When no single declaration matches every term (`look print stdout`), the miss
names the best hits for each term alone on stderr (`std.debug.print`, `std.Io.Writer.print` ·
`std.Io.File.stdout`). A `map doc`/`map show` miss also
names the closest real paths on stderr (`std.fmt.parseint` → `std.fmt.parseInt`); the exit code
is still 1.

**Thin names are followed to their members.** Many everyday std names are an alias or a one-line
wrapper around something else: `std.ArrayList` is `fn ArrayList(T) type`, returning
`array_list.Aligned(T, null)`, so its members live under `std.array_list.Aligned().…`. The queries
follow the `alias` and `delegates` edges the parser recorded, and print each hop:

```sh
zephem map show std.ArrayList          # std.ArrayList ─delegates→ std.array_list.Aligned, then its members
zephem map doc std.ArrayList.append    # resolves to std.array_list.Aligned().append
zephem look StringHashMap get          # alias → delegates → std.hash_map.HashMap().get
```

Each hit that is reachable under other public names lists them on a `≡` line; the lookup table
carries them in its `aka` column. Nothing is inferred: every hop is an edge from `edges.tsv`.

Needs Zig **zig 0.17.1** on `PATH` (the snapshot tracks whatever `zig` resolves to). The full
command surface is `zephem <std|depth|overlays|deps|lookup|look|map|docs>` — details
below and in each engine's README.

**One map per OS, of the Zig on `PATH`.** `data/std/` (made on Linux) and `data/std-windows/`
(made on Windows) are each regenerated only on their own OS, and a regenerate overwrites the
map; there is no version history. The gate is `zig build verify`, not `check`, on purpose: tools
such as zcanon's background compiler and editors take a `check` step to mean "type-check only,
fast", and run it after every edit; this gate runs zephem. The regenerate sequence for a new Zig
is `std → depth --commit → overlays → lookup → docs`.

**Everything zephem writes stays inside the checkout.** Both query commands (and zcanon) read
`data/lookup.tsv`, one pre-joined row per declaration (plus, kind `resolved`, each path the
compiler resolved for the map's target that the source map does not reach — a member of a
per-platform const, whose arms the map lists as `[…]` variants), with `data/examples.tsv` and
`data/lookup.stamp` beside it. All three are derived from the map and git-ignored. `look` and
`map` rebuild them automatically when they are missing or older than the datasets,
checked against the datasets' manifests, so a query never answers from a stale index; `zephem
lookup` rebuilds them by hand. `map` also keeps `data/toolchain.cache`: the version and target
`zig env` reported, keyed on the exact `zig` binary and the host, so its staleness warning does
not start `zig` on every query (the regeneration commands always ask `zig` itself). Scratch work
goes to `.zig-cache/`. Deleting the zephem folder
removes all of it. (Before 2026-09-28 the index was written to `~/.config/zephem/lookup.tsv`;
that old copy is no longer read and can be deleted.) zephem finds its checkout from the
directory you run it in or, failing that, from where its binary lives, so it works from anywhere.

## Your project's dependencies

std is not the only code a project calls. `zephem deps` maps a project's packages the same way:

```sh
cd myproject && zig build --fetch      # Zig unpacks every package into ./zig-pkg/<hash>/ (0.16 and 0.17 alike)
zephem deps myproject                  # map each module those packages export
zephem look clap parse                 # → clap.parse, clap.parseEx, …  (next to std's answers)
zephem map doc clap.parse
```

It reads, and never runs: the project's `build.zig.zon` for its dependencies (including their own
dependencies, and local `.path` packages), and each package's `build.zig` for the modules it
exports (`b.addModule("name", .{ .root_source_file = b.path("…") })`). Nothing is fetched; an
unfetched package is reported, with the command to fetch it. Each module is walked by the same
parser, root named after the module (`clap.parse`), and must pass the same self-check as std's
tree, attributes, references and index, or it is not kept. The maps go to `data/deps/` (git-ignored,
third-party code); one version per package is kept, a newer fetch replacing the older map; `rm -rf
data/deps` forgets them all. Dependency rows carry the source-level facts — signatures, docs,
fields, references, the package's own tests as examples — but not the compiler-resolved layer,
which is std-only (reflecting a package needs its build). The next query after mapping rebakes the
lookup table once.

## Documents

| document | holds |
|---|---|
| **README.md** (this) | what zephem is and how to use it |
| **[data/README.md](data/README.md)** | the data guide: every file and column, how the engines work, reproducibility |
| **`plans/zephem/PLAN.md`** | status and what is next |
| `data/<map>/datasheet/` | the generated index of every usable command (start at its `README.md`) |
| **[zcanon/README.md](zcanon/README.md)** | the zcanon part: install, the hook, the rules, the book |

`zephem docs` regenerates the three documents from [`templates/`](templates/) with every number
read from `data/std/`, and `zephem docs --check` proves each one rebuilds byte-identical.

## License

GPL-3.0-or-later · Copyright (C) 2026 AstraLibernis

zephem is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. See `LICENSE`.

**Exception: the datasets.** Everything under `data/std/` is extracted from the Zig standard library, which is MIT-licensed (Expat, Copyright (c) Zig contributors; see [`data/ZIG-LICENSE`](data/ZIG-LICENSE)). The datasets are released under the same MIT terms, so they can be used anywhere the Zig source can.

Versions up to and including commit `95e1ed8` were released under the MIT License; copies obtained under those terms keep them.

Contributions are welcome under the [Developer Certificate of Origin](https://developercertificate.org/): sign off each commit with `git commit -s`. You keep the copyright on your contribution.
