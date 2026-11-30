# zephem — Reproducibility

"Build it again, prove you got the same thing." This is enforced machinery, not an aspiration.
Index: [PLAN.md](../PLAN.md) · engines: [parse](../parse/) · [reflect](../reflect/).

> Hand-maintained (not generated from `templates/`) — edit this file directly.

Datasets are **ephemeral by design** — derived, regenerable, never hand-authored. A committed
snapshot is a *pinned cache* of compiler/source truth for one Zig version. So a snapshot you
cannot provably rebuild is just hand-authored data with extra steps: reproducibility is a
**co-equal goal**, asserted mechanically on every run.

---

## Determinism contract — the variance we design out

Output is reproducible only because every non-deterministic input is eliminated by construction:

| source of churn | how it's killed |
|---|---|
| hashmap / dir iteration order | rows emitted in **source order** (pre-order DFS), never map order |
| absolute toolchain paths | rendered **relative to the module root** (`relOf`); in L5 poison reasons, `/usr/lib/zig/std/…` → `std/…` and the scratch `r-<i>.zig` → `<gen>` |
| timestamps / PIDs / RNG | none ever written into a dataset |
| anonymous comptime IDs (`__struct_NNNNN`) | the parse-based layers (L0–L2) never touch them; **L5 reflection does** — the digits drift between identical compiles, so `normRow` strips them while keeping the stable `__struct`/`__enum`/`__union`/`__opaque` marker (this same churn killed the old crypto pipeline) |

---

## Idempotency guard — the proof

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
layer will render — see [PLAN.md](../PLAN.md)).

---

## Two harnesses — fast parses, slow depth (kept separate on purpose)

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

## The L5 reproducibility story (the hard case)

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

### Timings — Zig 0.17.0 (2026-10-16)

*(same desktop: Ryzen 7 9800X3D, 8 cores / 16 threads, 24 GiB cgroup; Zig 0.17.0; release build;
std grew to 68,845 nodes / 4,332 containers)*

| step | wall time | how measured |
|---|---|---|
| `zephem std` (parse + index + verify + manifest) | 0.21 s | 1 run |
| full L5 sweep, batched, `--jobs 12`, warm compiler cache | 17.8 s (2 m 39 s CPU) | 1 run: 341 probe compiles + 72 run compiles + 85 solo |
| `zephem depth --check` (two batched sweeps) | 34.8 s | 1 run |
| `zig build verify` (std, overlays, docs, snapshot `--check`; called `check` until 2026-11-25) | 0.54 s | 1 run |
| `verify-diff.py 0.16.0 0.17.0` (zchecks repository) | 0.86 s | 1 run |

Outcome on 0.17.0: 4,332 containers attempted = 3,158 resolved (16,997 rows) + 957 poison + 217
skipped, every partition check ✓, and both `depth --check` sweeps byte-identical to the manifest.

### Timings — the sweep at v0.7.0 (2026-10-22)

*(same desktop; Zig 0.17.0; release build; the zcanon daemon stopped)*

| sweep | wall time | how measured |
|---|---|---|
| full L5 sweep, batched, rescue included, **cold** | **59.0 s ± 0.3 s** | hyperfine, 5 runs, `.zig-cache/zephem-depth` + `~/.cache/zig` wiped before each |

6,434 containers = 3,157 resolved + 18 partial (21,429 rows) + 15 poison + 913 private + 2,331
skipped. More files are walked than on 2026-10-21 (532 vs 483), and the extra containers are
mostly `[…]` arms and `()` factories, which are skipped without a compile.

### Timings — the sweep with the rescue (2026-10-21)

*(same desktop; Zig 0.17.0; release build)*

| sweep | wall time | how measured |
|---|---|---|
| full L5 sweep, batched, rescue included, **cold** | **60.7 s ± 0.3 s** | hyperfine, 5 runs, compiler cache + scratch wiped before each |
| `zephem depth --check` (two sweeps) | 137 s | 1 run |

The rescue finds, inside each container that fails to compile, the decls that fail on their own
(analysing the decls in chunks of 16, halving a failing chunk), then reflects the rest: on 0.17.0
about 2,600 extra compiles, +4,530 resolved rows (16,997 → 21,527). Most of its time is `std.c`,
whose libc externs (~550 of 893 failing decls) cannot be analysed without linking libc. Outcome:
4,332 containers = 3,162 resolved + 18 partial (21,527 rows) + 15 poison + 920 private + 217
skipped, with 893 failing decls; both `depth --check` sweeps byte-identical to the manifest.

### Timings — the batched sweep (2026-09-28)

*(desktop: Ryzen 7 9800X3D, 8 cores / 16 threads, 24 GiB cgroup; Zig 0.16.0; release build)*

| sweep | wall time | how measured |
|---|---|---|
| full L5 sweep, batched, **cold** | **16.5 s ± 0.1 s** | hyperfine, 10 runs, compiler cache + scratch wiped before each |
| `zephem depth --check` (two batched sweeps) | ≈ 33 s | 1 run |
| full L5 sweep, one process per container (`--solo`) | 146–241 s | 2 plain wall-clock runs |

Batching removed the fixed cost that dominated: ~140 ms of analysing std's startup code in every
`zig run`, paid once per container before, once per ~50 containers now. Per container, cold
(benchfence, one pinned core): 169 ms solo, 5.0 ms in a batch of 50. The Zig cache now matters
little — a warm batched sweep measured about 4 s faster than a cold one, all of it in the run
phase (failing probes are never cached).

### Timings — the one-process-per-container sweep (before 2026-09-28)

These numbers scale with the host's core count and single-thread speed — read them as
ballpark, not a contract. The cold sweep that takes ~13 min on a small VM finishes in well
under a minute on a fast many-core desktop; what stays constant is the *shape* (cold ≫ warm,
cache is the big lever).

*(VM: fedora-KDE Hyper-V, 6 vCPU = 3 physical + SMT, no GPU; Zig 0.16.0, full std sweep; 2026-06-19)*

| sweep | wall time |
|---|---|
| full L5 sweep, **cold** (empty cache) | ≈ **782 s** (~13 min) |
| full L5 sweep, **warm** (cache populated) | ≈ **76 s** (~1.3 min) |

*(desktop: Ryzen 7 9800X3D, 16 lanes; same Zig/std)* — the full `--check` (two sweeps) ran in
**≈ 54 s** total, illustrating how far this varies with the machine.

The **cache is the ~10× lever, not parallelism.** Each `zig run` is already internally
multithreaded and saturates the 3 physical cores, so the data-parallel lanes (one per CPU via
`std.Thread.getCpuCount`) measured only ≈1.3× on cold and ~nothing warm. Lanes are kept because they're free and
byte-identical (proven across `--jobs` 1/3/6), and they shave the genuinely-cold builds. The
practical consequence: `--check`'s second sweep hits the cache the first populated, so it is far
cheaper than two cold sweeps.
