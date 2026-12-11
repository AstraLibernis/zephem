// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cmd/depth.zig — the `zephem depth` subcommand: the L5 reflection sweep (it replaced the
//! Nushell script `build_depth.nu`). Deliberately separate from `zephem std --check` — an L5 rebuild is a
//! full reflection sweep and is slow/machine-dependent, so its reproducibility lives here.
const std = @import("std");
const stdio = @import("../stdio.zig");
const argv = @import("../args.zig");
const Ctx = @import("../ctx.zig").Ctx;
const vars = @import("../vars.zig");
const toolchain = @import("../toolchain.zig");
const manifest = @import("../manifest.zig");
const depth = @import("../depth.zig");
const verify = @import("../verify/depth.zig");
const rel = @import("../relation.zig");
const util = @import("../util.zig");
const solo = @import("../depth/solo.zig");
const warm = @import("../depth/warm.zig");
const batch = @import("../depth/batch.zig");
const rescue = @import("../depth/rescue.zig");

const names = [_][]const u8{ "extracted/status.tsv", "extracted/resolved.tsv", "extracted/poison.tsv" };
const scratch_root = ".zig-cache/zephem-depth";

pub fn run(c: Ctx, args: []const []const u8) !void {
    var only: ?[]const u8 = null;
    var filter: ?[]const u8 = null;
    var list: ?[]const u8 = null;
    var limit: usize = 0;
    var timeout_s: u32 = 90;
    var jobs: usize = 0;
    var out: ?[]const u8 = null;
    var log: ?[]const u8 = null;
    var rescue_dump: ?[]const u8 = null;
    var commit = false;
    var check = false;
    var mode: depth.Mode = .batched;
    const usage =
        \\usage: zephem depth [--commit] [--check] [--solo] [--only P] [--filter S]
        \\                    [--list FILE] [--limit N] [--timeout S] [--jobs N] [--out DIR]
        \\                    [--log FILE] [--cold] [--run-batch N] [--run-cache DIR]
        \\                    [--rescue halves|adaptive] [--rescue-dump FILE]
        \\
        \\  run the L5 reflection sweep: containers are probed ~50 per object file on one
        \\  kept-running compiler per lane, then the clean ones reflected ~200 per binary
        \\  (see src/depth.zig)
        \\
        \\  --jobs N   lanes (default: CPUs, at most one per 2 GB of RAM — each lane keeps a
        \\             compiler of ~0.5 GB)
        \\  --solo     the reference sweep: one `zig run` per container (minutes); produces
        \\             byte-identical datasets, kept to re-prove the batched one
        \\  --cold     a fresh compiler for every check instead of kept-running ones (the
        \\             previous engine, kept to re-prove the same bytes)
        \\  --log FILE one line per compile: phase, how, items, wall ms, exit, file (TSV)
        \\  --rescue S how a failing container's bad decls are found: direct (default: group
        \\             size follows the failure rate seen, each check one function per decl;
        \\             lab E79, E80); adaptive (the same search through the ONLY filter) or
        \\             halves (chunks of 16, halved) are kept to re-prove the same bytes
        \\  --rescue-dump FILE  one line per rescued decl: container, position, name, ok|fail
        \\  --run-batch N  containers per run binary (default 200)
        \\  --run-cache DIR  `zig run`'s cache dir (clear it to measure a cold run)
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--commit")) commit = true else if (std.mem.eql(u8, arg, "--check")) check = true else if (std.mem.eql(u8, arg, "--solo")) mode = .solo else if (std.mem.eql(u8, arg, "--only")) {
            only = argv.value(c, args, &i, "--only", usage);
        } else if (std.mem.eql(u8, arg, "--filter")) {
            filter = argv.value(c, args, &i, "--filter", usage);
        } else if (std.mem.eql(u8, arg, "--list")) {
            list = argv.value(c, args, &i, "--list", usage);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            limit = argv.intValue(c, usize, args, &i, "--limit", usage);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            timeout_s = argv.intValue(c, u32, args, &i, "--timeout", usage);
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            jobs = argv.intValue(c, usize, args, &i, "--jobs", usage);
        } else if (std.mem.eql(u8, arg, "--out")) {
            out = argv.value(c, args, &i, "--out", usage);
        } else if (std.mem.eql(u8, arg, "--rescue")) {
            const s = argv.value(c, args, &i, "--rescue", usage);
            rescue.strategy = std.meta.stringToEnum(rescue.Strategy, s) orelse argv.reject(c, s, usage);
        } else if (std.mem.eql(u8, arg, "--rescue-dump")) {
            rescue_dump = argv.value(c, args, &i, "--rescue-dump", usage);
        } else if (std.mem.eql(u8, arg, "--log")) {
            log = argv.value(c, args, &i, "--log", usage);
        } else if (std.mem.eql(u8, arg, "--cold")) {
            warm.enabled = false;
        } else if (std.mem.eql(u8, arg, "--run-batch")) {
            batch.run_batch = argv.intValue(c, usize, args, &i, "--run-batch", usage);
            if (batch.run_batch < 1) argv.reject(c, arg, usage);
        } else if (std.mem.eql(u8, arg, "--run-cache")) {
            solo.run_options.cache_dir = argv.value(c, args, &i, "--run-cache", usage);
        } else argv.reject(c, arg, usage);
    }

    if (commit and (only != null or filter != null or list != null or limit != 0)) {
        try argv.diag(c, "zephem depth: --commit replaces the whole overlay; it cannot be combined with --only, --filter, --list or --limit (use --out DIR for a partial sweep)\n", .{});
        std.process.exit(2);
    }

    const a = c.a;
    const data_dir = try vars.dataDir(c);
    const index_path = try std.Io.Dir.path.join(a, &.{ data_dir, "derived/index.tsv" });
    const index = try rel.load(a, c.io, index_path);
    const template = try std.Io.Dir.cwd().readFileAlloc(c.io, try vars.repoFile(c, "reflect/resolve.zig"), a, .unlimited);
    const env = try toolchain.probe(c);
    const jcount = if (jobs > 0) jobs else defaultLanes();

    var ow = stdio.stdout().writerStreaming(c.io, try a.alloc(u8, 4096));
    const w = &ow.interface;
    defer w.flush() catch {}; // zsnag:ok — progress report only (datasets are written with `try`); a defer cannot return the error

    // the direct-child names of each container, for the SKIP set (split by the one quote-aware
    // dotted-path splitter, so a private `@"f.zig"` file node is filed under its real parent).
    const kids = try buildKids(a, index);

    // The overlay is keyed onto the core map and reflected with the compiler: both must be the
    // same Zig, or every row describes a different std than the map it is attached to.
    if (commit or check) if (try toolchain.staleness(c, data_dir)) |msg| {
        argv.unavailable(c, "zephem depth: ✗ {s}\n  (the core map in {s} and the compiler doing the reflection must be the same Zig)\n", .{ msg, data_dir });
    };
    if (try depth.selfTest(c, env.zig_exe, template, try std.Io.Dir.path.join(a, &.{ scratch_root, "selftest" }), timeout_s)) |err| {
        argv.unavailable(c, "zephem depth: ✗ the reflection template (reflect/resolve.zig) does not work with zig {s} — port it before sweeping:\n{s}\n", .{ env.version, err });
    }

    if (check) {
        try proveReproducible(c, index, kids, env, template, data_dir, timeout_s, jcount, mode, w);
        return;
    }

    const all_targets = try selectTargets(a, c, index, only, filter, list, limit);
    const skips = try skipsFor(a, all_targets, kids);
    const values = try valuesFor(a, all_targets, index);
    // --commit sweeps into a staging dir and installs into data_dir only after verify passes, so a
    // rejected sweep leaves the committed overlay untouched.
    const outdir = if (commit) try std.Io.Dir.path.join(a, &.{ scratch_root, "commit" }) else (out orelse try std.Io.Dir.path.join(a, &.{ scratch_root, "out" }));

    const engine = if (mode == .solo) "solo" else if (warm.enabled) "batched, kept-running compilers" else "batched, cold";
    try w.print("[L5] reflecting {d} container(s) — {s}, {d} lanes, {d}s timeout per compile\n", .{ all_targets.len, engine, jcount, timeout_s });
    if (log != null) solo.compile_log.on = true;
    if (rescue_dump != null) rescue.dump_on = true;
    const counts = depth.sweep(c, all_targets, skips, values, env.zig_exe, template, env.std_dir, try std.Io.Dir.path.join(a, &.{ scratch_root, "scratch" }), outdir, timeout_s, jcount, mode) catch |e| return failedSweep(c, e);
    if (log) |path| {
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(a, "phase\thow\titems\twall_ms\texit\tfile\n");
        try body.appendSlice(a, solo.compile_log.lines.items);
        try util.writeFile(c.io, path, body.items);
        try w.print("[L5] compile log → {s}\n", .{path});
    }
    if (rescue_dump) |path| {
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(a, "container\tpos\tdecl\tverdict\n");
        try body.appendSlice(a, rescue.dump_lines.items);
        try util.writeFile(c.io, path, body.items);
        try w.print("[L5] rescue dump → {s}\n", .{path});
    }
    try w.print("[L5] resolved: {d} containers + {d} partial, {d} rows   poison: {d} containers + {d} decls   private: {d}   skipped: {d} (no expression reaches it, or a value its parent reflects)   attempted: {d} of {d} listed\n", .{ counts.resolved_containers, counts.partial, counts.resolved_rows, counts.poison, counts.decl_poison, counts.private, counts.skipped, counts.attempted, counts.listed });
    if (mode == .batched) try w.print("[L5] probe {d} ms ({d} compiles) · run {d} ms ({d} compiles) · {d} solo · rescue {d} ms ({d} compiles)\n", .{ counts.probe_ms, counts.probe_compiles, counts.run_ms, counts.run_compiles, counts.solo_compiles, counts.rescue_ms, counts.rescue_compiles });
    if (mode == .solo) try w.print("[L5] rescue {d} ms ({d} compiles)\n", .{ counts.rescue_ms, counts.rescue_compiles });
    try w.flush();

    if (!try verify.run(c, outdir, data_dir, index_path, commit)) {
        try w.writeAll("depth: ✗ the overlay was rejected by its own checks\n");
        try w.flush();
        std.process.exit(1);
    }

    if (commit) {
        const cwd = std.Io.Dir.cwd();
        for (names) |name| {
            try cwd.copyFile(try std.Io.Dir.path.join(a, &.{ outdir, name }), cwd, try std.Io.Dir.path.join(a, &.{ data_dir, name }), c.io, .{});
        }
        try writeManifest(c, data_dir, try std.Io.Dir.path.join(a, &.{ data_dir, "SHA256SUMS.depth" }));
        try w.writeAll("[L5] manifest → SHA256SUMS.depth  (run --check to prove it rebuilds — SLOW)\n");
    }
}

/// A sweep that stopped on a failure of this machine (`solo.local`, C5/C9) says so, with the
/// cause, and exits 3 ("could not run"): it is not a compile error in std, and nothing was
/// written. Any other error goes on to the one handler in `main`.
fn failedSweep(c: Ctx, e: anyerror) anyerror {
    if (e == error.LocalFailure) argv.unavailable(c, "zephem depth: ✗ the sweep stopped: {s} for {s} failed on this machine ({t}); nothing was written. This is not a compile error in std.\n", .{ solo.local.what, solo.local.path, solo.local.err });
    return e;
}

/// Lanes when `--jobs` is not given: the CPUs, but at most one per 2 GB of RAM — each lane keeps
/// a compiler of ~0.5 GB (lab E75: four on an 8 GB tablet peaked at ~2 GB), and this tablet has
/// hard-stopped under all-core load before.
fn defaultLanes() usize {
    const cpus = @import("../proc.zig").ncpu();
    const ram = std.process.totalSystemMemory() catch return @min(cpus, 2);
    const by_ram: usize = @intCast(@max(1, ram / (2 << 30))); // zsnag:ok — R007: GB-count of RAM fits usize
    return @min(cpus, by_ram);
}

fn proveReproducible(c: Ctx, index: rel.Table, kids: Kids, env: toolchain.Env, template: []const u8, data_dir: []const u8, timeout_s: u32, jcount: usize, mode: depth.Mode, w: *std.Io.Writer) !void {
    const a = c.a;
    const man_path = try std.Io.Dir.path.join(a, &.{ data_dir, "SHA256SUMS.depth" });
    const man_bytes = std.Io.Dir.cwd().readFileAlloc(c.io, man_path, a, .unlimited) catch {
        try w.flush();
        argv.unavailable(c, "zephem depth: ✗ no SHA256SUMS.depth in {s} — run `zephem depth --commit` first\n", .{data_dir});
    };
    const recorded = try manifest.parse(a, man_bytes);
    try w.print("[L5 check] proving the depth overlay rebuilds — two full {s} sweeps, {d} lanes each\n", .{ @tagName(mode), jcount });

    var committed: [names.len][manifest.hex_len]u8 = undefined;
    for (names, 0..) |name, k| committed[k] = try manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ data_dir, name }));

    const targets = try allPaths(a, index);
    const skips = try skipsFor(a, targets, kids);
    const values = try valuesFor(a, targets, index);
    const dir_a = try std.Io.Dir.path.join(a, &.{ scratch_root, "check-a" });
    const dir_b = try std.Io.Dir.path.join(a, &.{ scratch_root, "check-b" });
    _ = depth.sweep(c, targets, skips, values, env.zig_exe, template, env.std_dir, try std.Io.Dir.path.join(a, &.{ scratch_root, "sa" }), dir_a, timeout_s, jcount, mode) catch |e| return failedSweep(c, e);
    _ = depth.sweep(c, targets, skips, values, env.zig_exe, template, env.std_dir, try std.Io.Dir.path.join(a, &.{ scratch_root, "sb" }), dir_b, timeout_s, jcount, mode) catch |e| return failedSweep(c, e);

    var ok = true;
    for (names, 0..) |name, k| {
        const ha = try manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ dir_a, name }));
        const hb = try manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ dir_b, name }));
        const want = manifest.hexFor(recorded, name);
        const intrinsic = std.mem.eql(u8, &ha, &hb);
        const regression = if (want) |x| std.mem.eql(u8, &ha, x) else false;
        const integrity = if (want) |x| std.mem.eql(u8, &committed[k], x) else false;
        if (!intrinsic or !regression or !integrity) ok = false;
        try w.print("  {s}: intrinsic {s}   reproduces-manifest {s}   on-disk-matches-manifest {s}\n", .{ name, mark(intrinsic), mark(regression), mark(integrity) });
    }
    if (ok) {
        try w.writeAll("L5 reproducible: ✓ two fresh rebuilds agree, reproduce the manifest, and the snapshot matches it\n");
    } else {
        try w.writeAll("L5 reproducible: ✗ DRIFT — the overlay is NOT provably rebuildable\n");
        try w.flush();
        std.process.exit(1);
    }
}

// ── target selection ────────────────────────────────────────────────────────

fn selectTargets(a: std.mem.Allocator, c: Ctx, index: rel.Table, only: ?[]const u8, filter: ?[]const u8, list: ?[]const u8, limit: usize) ![]const []const u8 {
    var targets: []const []const u8 = undefined;
    if (only) |o| {
        const t = try a.alloc([]const u8, 1);
        t[0] = o;
        targets = t;
    } else if (list) |lp| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(c.io, lp, a, .unlimited);
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |ln| {
            const t = std.mem.trim(u8, ln, " \t\r");
            if (t.len != 0) try out.append(a, t);
        }
        targets = try out.toOwnedSlice(a);
    } else if (filter) |f| {
        var out: std.ArrayList([]const u8) = .empty;
        const pi = index.col("path");
        for (index.rows) |r| {
            if (std.mem.find(u8, r[pi], f) != null) try out.append(a, r[pi]);
        }
        targets = try out.toOwnedSlice(a);
    } else {
        targets = try allPaths(a, index);
    }
    if (limit > 0 and targets.len > limit) targets = targets[0..limit];
    return targets;
}

fn allPaths(a: std.mem.Allocator, index: rel.Table) ![]const []const u8 {
    const pi = index.col("path");
    const out = try a.alloc([]const u8, index.rows.len);
    for (index.rows, 0..) |r, k| out[k] = r[pi];
    return out;
}

// ── the SKIP (direct-child) map ─────────────────────────────────────────────

const Kids = std.StringHashMap(std.ArrayList([]const u8));

/// Group each index path's last dotted segment under its dotted parent (all-but-last segment),
/// split quote-aware (`util.dottedParent` / `util.lastSeg`).
fn buildKids(a: std.mem.Allocator, index: rel.Table) !Kids {
    var kids = Kids.init(a);
    const pi = index.col("path");
    const ki = index.col("kind");
    for (index.rows) |r| {
        const path = r[pi];
        // A const/alias is a container only through its `[…]` variants and is not reflected on
        // its own turn (`valuesFor`), so its parent must descend into it as into any value.
        if (std.mem.eql(u8, r[ki], "const") or std.mem.eql(u8, r[ki], "alias") or std.mem.eql(u8, r[ki], "field")) continue;
        const par = util.dottedParent(path);
        const child = util.lastSeg(path);
        const gop = try kids.getOrPut(par);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, child);
    }
    return kids;
}

fn skipsFor(a: std.mem.Allocator, targets: []const []const u8, kids: Kids) ![]const []const []const u8 {
    const out = try a.alloc([]const []const u8, targets.len);
    for (targets, 0..) |t, k| {
        out[k] = if (kids.get(t)) |g| g.items else &.{};
    }
    return out;
}

// ── misc ────────────────────────────────────────────────────────────────────

/// What a sweep reads from the map, besides the toolchain: the target list and the SKIP lists
/// come from `nodes.tsv` and `index.tsv`, and `PINNED` names the Zig and target it reflects. A
/// change anywhere else in the map (attrs, edges, builtins) cannot change the sweep's output, so
/// it does not need a new sweep.
pub const inputs = [_][]const u8{ "PINNED", "extracted/nodes.tsv", "derived/index.tsv" };

/// The sweep's files, then its inputs as they were when it ran (`inputs`).
fn writeManifest(c: Ctx, data_dir: []const u8, out_path: []const u8) !void {
    var entries: [names.len + inputs.len]manifest.Entry = undefined;
    for (names ++ inputs, 0..) |name, k| entries[k] = .{ .path = name, .hex = try manifest.sha256File(c.io, c.a, try std.Io.Dir.path.join(c.a, &.{ data_dir, name })) };
    try manifest.writeManifest(c.io, &entries, out_path);
}

/// Is the committed depth overlay current for the map in `data_dir`? Null when it is (its
/// recorded inputs match the files now); otherwise why a sweep is needed. A manifest written
/// before the inputs were recorded holds the whole core manifest's hash instead, and is current
/// only while that still matches.
pub fn sweepNeeded(c: Ctx, data_dir: []const u8) !?[]const u8 {
    const a = c.a;
    const bytes = std.Io.Dir.cwd().readFileAlloc(c.io, try std.Io.Dir.path.join(a, &.{ data_dir, "SHA256SUMS.depth" }), a, .unlimited) catch
        return "there is no depth overlay yet";
    const recorded = try manifest.parse(a, bytes);
    var changed: std.ArrayList(u8) = .empty;
    var any_input = false;
    for (inputs) |name| {
        const want = manifest.hexFor(recorded, name) orelse continue;
        any_input = true;
        const now = try manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ data_dir, name }));
        if (!std.mem.eql(u8, &now, want)) try changed.print(a, "{s}{s}", .{ if (changed.items.len > 0) ", " else "", name });
    }
    if (any_input) return if (changed.items.len == 0) null else try a.print("{s} changed since the last sweep", .{changed.items});
    const legacy = manifest.hexFor(recorded, "SHA256SUMS") orelse return "the depth manifest records no inputs";
    const now = try manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ data_dir, "SHA256SUMS" }));
    return if (std.mem.eql(u8, &now, legacy)) null else "the map changed since the last sweep (an older manifest, which records the whole map)";
}

const mark = util.mark;

/// Per target: is it a `const` or `alias` in the index? Such a node is a container only because
/// it has `[…]` variants under it (a per-platform switch); its value is reflected as a decl of its
/// parent, so it is not reflected again on its own.
fn valuesFor(a: std.mem.Allocator, targets: []const []const u8, index: rel.Table) ![]const bool {
    var kind: std.StringHashMapUnmanaged([]const u8) = .empty;
    const pi = index.col("path");
    const ki = index.col("kind");
    for (index.rows) |r| try kind.put(a, r[pi], r[ki]);
    const out = try a.alloc(bool, targets.len);
    for (targets, out) |t, *o| {
        const k = kind.get(t) orelse "";
        o.* = std.mem.eql(u8, k, "const") or std.mem.eql(u8, k, "alias") or std.mem.eql(u8, k, "field");
        // under a field whose type is a container literal (`contents: union { pub const X … }`):
        // no expression reaches it either; its members are reflected through the field's type
        var p = util.dottedParent(t);
        while (!o.* and p.len > 0) : (p = util.dottedParent(p)) {
            if (std.mem.eql(u8, kind.get(p) orelse "", "field")) o.* = true;
            if (std.mem.findScalar(u8, p, '.') == null) break;
        }
    }
    return out;
}
