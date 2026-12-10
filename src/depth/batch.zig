// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth/batch.zig — the batched sweep.
//!
//! Why: every `zig run` pays ~140 ms of analysis for std's startup code (start.zig,
//! std.process.Init, Io) before it reaches the container, and then builds, links and runs a
//! debug executable. Measured cold (benchfence, one pinned core, release build): 169 ms per
//! container solo, 5.0 ms per container when 50 share one binary, with byte-identical rows.
//!
//! A container that fails to compile would fail a whole batch, which is what sank the first
//! batching attempt (every batch held one, and bisecting cost more than it saved). So the
//! failing containers are found first, cheaply, and never enter a run batch:
//!
//!   1. PROBE  ~50 containers per object file, analysis only (`build-obj -fno-emit-bin`), one
//!      `export fn` each. Zig keeps analysing after an error, so each failing container reports
//!      its own. An error located in the generated file is attributed by line range (zephem
//!      wrote the file, so it knows where every probe starts and ends). An error located in std
//!      could be shared by several containers and reported once, so a batch that has one is
//!      split in half and re-probed; a single container left failing runs the solo `zig run`
//!      for its exact reason.
//!   2. RUN    the containers that passed, ~50 per binary, each introduced by a
//!      `#zephem-target\t<i>` line so the rows split back out. A batch that fails anyway (a
//!      timeout, a codegen-only error) is split in half, down to the solo path.
//!
//! The solo path is the base case of both, so any container the batching cannot settle gets
//! exactly the reference treatment.
const std = @import("std");
const proc = @import("../proc.zig");
const gen = @import("gen.zig");
const norm = @import("norm.zig");
const solo = @import("solo.zig");
const util = @import("../util.zig");

const One = solo.One;
const SweepCtx = solo.SweepCtx;

const batch_size = 50;
/// Containers per run binary (`zephem depth --run-batch N`): each new binary pays a scan on its
/// first launch on Windows besides its build; 200 per binary ran the sample's run phase faster
/// than 50, byte-identical (timings in lab E76, E77).
pub var run_batch: usize = 200;

pub const Phases = struct { probe_ms: u64 = 0, run_ms: u64 = 0 };

pub fn msSince(io: std.Io, t: std.Io.Timestamp) u64 {
    return @intCast(@divTrunc(t.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms)); // zsnag:ok — R007: elapsed ms of one sweep, non-negative and far below u64 max
}

pub fn sweepBatched(a: std.mem.Allocator, io: std.Io, sctx: SweepCtx, jobs: usize, phases: *Phases) ![]One {
    const n = sctx.targets.len;
    const results = try a.alloc(One, n);
    const settled = try a.alloc(bool, n);
    @memset(settled, false);

    // `()` factories and `[…]` variants are skipped structurally, exactly as in the solo path
    var todo: std.ArrayList(usize) = .empty;
    for (sctx.targets, 0..) |path, i| {
        if (solo.notAnExpression(path) or sctx.values[i]) {
            results[i] = solo.skippedOne(a, path);
            settled[i] = true;
        } else try todo.append(a, i);
    }

    // 1. probe
    var t = std.Io.Clock.awake.now(io);
    const probe_groups = try chunk(a, todo.items, batch_size);
    const probed = try proc.parMap([]Verdict, a, jobs, probe_groups.len, BatchCtx{ .s = sctx, .groups = probe_groups }, probeGroup);
    var clean: std.ArrayList(usize) = .empty;
    for (probed) |vs| for (vs) |v| switch (v.what) {
        .clean => try clean.append(a, v.i),
        .settled => {
            results[v.i] = v.one;
            settled[v.i] = true;
        },
    };
    std.mem.sort(usize, clean.items, {}, std.sort.asc(usize)); // keep target order within run batches

    phases.probe_ms = msSince(io, t);
    if (solo.local.failed()) return error.LocalFailure;

    // 2. run
    t = std.Io.Clock.awake.now(io);
    const run_groups = try chunk(a, clean.items, run_batch);
    const ran = try proc.parMap([]Verdict, a, jobs, run_groups.len, BatchCtx{ .s = sctx, .groups = run_groups }, runGroup);
    for (ran) |vs| for (vs) |v| {
        results[v.i] = v.one;
        settled[v.i] = true;
    };

    phases.run_ms = msSince(io, t);
    if (solo.local.failed()) return error.LocalFailure;

    for (settled, 0..) |ok, i| if (!ok) std.debug.panic("depth: container {d} ({s}) was never settled", .{ i, sctx.targets[i] });
    return results;
}

const BatchCtx = struct { s: SweepCtx, groups: []const []const usize };

/// A container's outcome from one batch step: settled (resolved/poison, final), or clean
/// (passed the probe; its rows come from the run step).
const Verdict = struct { i: usize, what: enum { clean, settled }, one: One = undefined };

fn chunk(a: std.mem.Allocator, xs: []const usize, size: usize) ![]const []const usize {
    var out: std.ArrayList([]const usize) = .empty;
    var k: usize = 0;
    while (k < xs.len) : (k += size) try out.append(a, xs[k..@min(k + size, xs.len)]);
    return out.items;
}

/// A batch that cannot be built or written on this machine (out of memory, a scratch write) is a
/// local failure: the sweep stops with its cause (C5; it used to panic the whole process).
fn probeGroup(cx: BatchCtx, g: usize) []Verdict {
    const a = std.heap.page_allocator; // zsnag:ok — R009: thread-safe per-lane allocator (parMap worker)
    var out: std.ArrayList(Verdict) = .empty;
    if (solo.local.failed()) return out.items;
    probeSet(a, cx.s, cx.groups[g], g, 0, &out) catch |e| solo.local.note(cx.s.io, cx.s.targets[cx.groups[g][0]], "probing its batch", e);
    return out.items;
}

fn runGroup(cx: BatchCtx, g: usize) []Verdict {
    const a = std.heap.page_allocator; // zsnag:ok — R009: thread-safe per-lane allocator (parMap worker)
    var out: std.ArrayList(Verdict) = .empty;
    if (solo.local.failed()) return out.items;
    runSet(a, cx.s, cx.groups[g], g, 0, &out) catch |e| solo.local.note(cx.s.io, cx.s.targets[cx.groups[g][0]], "running its batch", e);
    return out.items;
}

/// Settle one container through the reference path.
fn soloVerdict(a: std.mem.Allocator, s: SweepCtx, i: usize, out: *std.ArrayList(Verdict)) !void {
    _ = solo.compiles_solo.fetchAdd(1, .monotonic);
    try out.append(a, .{ .i = i, .what = .settled, .one = solo.reflectOne(s, i) });
}

fn scratchName(a: std.mem.Allocator, s: SweepCtx, kind: []const u8, g: usize, depth: usize, first: usize) ![]const u8 {
    return a.print("{s}/{s}-{d}-{d}-{d}.zig", .{ s.scratch_dir, kind, g, depth, first });
}

fn probeSet(a: std.mem.Allocator, s: SweepCtx, set: []const usize, g: usize, depth: usize, out: *std.ArrayList(Verdict)) !void {
    if (set.len == 0) return;
    if (set.len == 1) {
        // one container: its outcome is decided exactly by the reference path
        return soloVerdict(a, s, set[0], out);
    }
    var w: std.Io.Writer.Allocating = .init(a);
    var line = try gen.writeHelpers(&w.writer, s.template);
    const ranges = try a.alloc([2]usize, set.len); // 1-based [first, last] line of each probe
    for (set, 0..) |i, k| {
        const body = try gen.probeFn(a, k, s.targets[i], s.skips[i]);
        const nl = std.mem.count(u8, body, "\n");
        ranges[k] = .{ line + 1, line + nl };
        line += nl;
        try w.writer.writeAll(body);
    }
    var file: []const u8 = undefined; // the file compiled: error locations name it
    _ = solo.compiles_probe.fetchAdd(1, .monotonic);
    const res = solo.analyse(a, s.io, s.zig_exe, "probe", try scratchName(a, s, "p", g, depth, set[0]), w.written(), s.timeout_s, &file) catch return split(a, s, set, g, depth, out, probeSet);
    if (res.exit_code == 0) {
        for (set) |i| try out.append(a, .{ .i = i, .what = .clean });
        return;
    }
    if (res.exit_code == 124) return split(a, s, set, g, depth, out, probeSet);

    // Attribute errors: one in the generated file belongs to the probe whose line range holds it.
    // Any error elsewhere (inside std) may be shared and reported once, so it cannot be
    // attributed safely: split and re-probe.
    const first_err = try a.alloc(?[]const u8, set.len);
    @memset(first_err, null);
    var lines = std.mem.splitScalar(u8, res.stderr, '\n');
    var any = false;
    while (lines.next()) |raw| {
        if (raw.len == 0 or raw[0] == ' ' or raw[0] == '\t') continue; // echoed source, carets, traces
        const at = std.mem.find(u8, raw, ": error: ") orelse continue;
        any = true;
        // an error outside the generated file, or no readable line: split
        const ln = norm.genLine(raw[0..at], file) orelse return split(a, s, set, g, depth, out, probeSet);
        const k = for (ranges, 0..) |r, k| {
            if (ln >= r[0] and ln <= r[1]) break k;
        } else return split(a, s, set, g, depth, out, probeSet); // an error in the shared helpers
        if (first_err[k] == null) first_err[k] = std.mem.trim(u8, raw, " \t\r");
    }
    if (!any) return split(a, s, set, g, depth, out, probeSet); // failed without a readable error
    for (set, 0..) |i, k| {
        if (first_err[k]) |e| {
            try out.append(a, .{ .i = i, .what = .settled, .one = solo.poisonOne(a, s.targets[i], norm.normReason(a, e, s.std_dir, file)) });
        } else try out.append(a, .{ .i = i, .what = .clean });
    }
}

fn runSet(a: std.mem.Allocator, s: SweepCtx, set: []const usize, g: usize, depth: usize, out: *std.ArrayList(Verdict)) !void {
    if (set.len == 0) return;
    if (set.len == 1) return soloVerdict(a, s, set[0], out);
    var w: std.Io.Writer.Allocating = .init(a);
    _ = try gen.writeHelpers(&w.writer, s.template);
    try w.writer.writeAll(gen.run_open);
    for (set, 0..) |i, k| try gen.runBlock(&w.writer, a, k, s.targets[i], s.skips[i]);
    try w.writer.writeAll(gen.run_close);
    const file = try scratchName(a, s, "r", g, depth, set[0]);
    try util.writeFile(s.io, file, w.written());
    _ = solo.compiles_run.fetchAdd(1, .monotonic);
    const res = solo.compile(a, s.io, s.zig_exe, .run, file, s.timeout_s) catch return split(a, s, set, g, depth, out, runSet);
    if (res.exit_code != 0) return split(a, s, set, g, depth, out, runSet);

    // split the rows back out by marker
    const rows = try a.alloc(std.ArrayList([]const u8), set.len);
    for (rows) |*r| r.* = .empty;
    var cur: ?usize = null;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |ln| {
        if (ln.len == 0) continue;
        if (std.mem.startsWith(u8, ln, "#zephem-target\t")) {
            cur = std.fmt.parseInt(usize, ln["#zephem-target\t".len..], 10) catch return split(a, s, set, g, depth, out, runSet);
            continue;
        }
        const k = cur orelse return split(a, s, set, g, depth, out, runSet);
        try rows[k].append(a, try norm.normRow(a, ln));
    }
    for (set, 0..) |i, k| {
        const status = try a.print("{s}\tresolved\t{d}", .{ s.targets[i], rows[k].items.len });
        try out.append(a, .{ .i = i, .what = .settled, .one = .{ .status = status, .resolved = rows[k].items, .poison = null } });
    }
}

/// Halve a batch and handle each half the same way; a single container is settled by the
/// reference path (in `probeSet`/`runSet`).
fn split(
    a: std.mem.Allocator,
    s: SweepCtx,
    set: []const usize,
    g: usize,
    depth: usize,
    out: *std.ArrayList(Verdict),
    comptime again: fn (std.mem.Allocator, SweepCtx, []const usize, usize, usize, *std.ArrayList(Verdict)) anyerror!void,
) anyerror!void {
    const mid = set.len / 2;
    try again(a, s, set[0..mid], g, depth + 1, out);
    try again(a, s, set[mid..], g, depth + 1, out);
}
