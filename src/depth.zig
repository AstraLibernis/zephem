// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth.zig — the L5 reflection sweep engine (it replaced the Nushell script `build_depth.nu`). Reflection
//! evaluates decls, so one platform-gated / @compileError container makes a reflecting program
//! fail to compile. The defense is isolation, established cheaply: containers are probed in
//! batches (analysis only) to find the ones that fail, and only the clean ones are reflected
//! together; anything a batch cannot settle falls back to ONE container per subprocess
//! (`reflect/resolve.zig`, its TARGET lines rewritten, run with `zig run`) — the reference path,
//! also available whole as `--solo`.
//!
//! Batches are data-parallel → one lane per CPU via `proc.parMap`; each lane owns its scratch
//! files + subprocesses, so lanes never collide, and results land in target order. Volatile bytes
//! are normalized out so a rebuild is stable (`depth/norm.zig`).
//!
//! The steps, one file each under `depth/`:
//!   solo.zig    the reference path (one container per `zig run`) and the state all paths share
//!   batch.zig   the batched sweep: probe ~50 per object file, then run the clean ones ~50 per binary
//!   rescue.zig  a container failed by some of its decls: find them, reflect the rest
//!   gen.zig     every Zig file the sweep writes, built from the template
//!   norm.zig    volatile bytes out of rows and poison reasons
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const proc = @import("proc.zig");
const util = @import("util.zig");
/// Public for the tests, which preset its compile counters.
pub const solo = @import("depth/solo.zig");
const batch = @import("depth/batch.zig");
const rescue = @import("depth/rescue.zig");
const warm = @import("depth/warm.zig");
const gen = @import("depth/gen.zig");
const norm = @import("depth/norm.zig");

pub const One = solo.One;
pub const normReason = norm.normReason;
pub const genLine = norm.genLine;

/// `.batched` (the default) and `.solo` produce byte-identical datasets; `.solo` is the
/// one-container-per-process reference the batched sweep was proven against, kept for re-proving.
pub const Mode = enum { batched, solo };

pub const Counts = struct {
    /// every container the sweep was given; `attempted` + `skipped` (skipped ones compile nothing)
    listed: usize,
    attempted: usize,
    resolved_containers: usize,
    resolved_rows: usize,
    poison: usize,
    skipped: usize,
    /// reached only through a private decl
    private: usize = 0,
    /// rescued: some decls resolved, `decl_poison` of them failed on their own
    partial: usize = 0,
    decl_poison: usize = 0,
    /// batched only: wall time of each phase, and how many compiles each ran (batches, the
    /// halves of split batches, and solo runs)
    probe_ms: u64 = 0,
    run_ms: u64 = 0,
    probe_compiles: usize = 0,
    run_compiles: usize = 0,
    solo_compiles: usize = 0,
    /// both modes: the rescue of containers a compile error failed (per-decl compiles)
    rescue_ms: u64 = 0,
    rescue_compiles: usize = 0,
};

/// Reflect the whole target set into `outdir` (writes extracted/{status,resolved,poison}.tsv),
/// running up to `jobs` lanes. Deterministic: results are assembled in target order.
pub fn sweep(
    c: Ctx,
    targets: []const []const u8,
    skips: []const []const []const u8,
    values: []const bool,
    zig_exe: []const u8,
    template: []const u8,
    std_dir: []const u8,
    scratch_dir: []const u8,
    outdir: []const u8,
    timeout_s: u32,
    jobs: usize,
    mode: Mode,
) !Counts {
    solo.resetCompiles();
    try std.Io.Dir.cwd().createDirPath(c.io, scratch_dir);
    try std.Io.Dir.cwd().createDirPath(c.io, try std.Io.Dir.path.join(c.a, &.{ outdir, "extracted" }));

    const sctx = solo.SweepCtx{
        .io = c.io,
        .zig_exe = zig_exe,
        .template = template,
        .std_dir = std_dir,
        .scratch_dir = scratch_dir,
        .timeout_s = timeout_s,
        .targets = targets,
        .skips = skips,
        .values = values,
    };
    // analyse-only checks go to one kept-running compiler per lane (lab E75-E77), unless the
    // sweep was asked for the cold engine (`--cold`) or is the solo reference
    if (warm.enabled and mode == .batched) warm.pool = try warm.Pool.init(c.a, jobs, scratch_dir);
    defer if (warm.pool) |p| {
        p.deinit(c.io);
        warm.pool = null;
    };

    solo.local.reset();
    var phases: batch.Phases = .{};
    const results = switch (mode) {
        // the reference path: one `zig run` per container
        .solo => try proc.parMap(One, c.a, jobs, targets.len, sctx, solo.reflectOne),
        .batched => try batch.sweepBatched(c.a, c.io, sctx, jobs, &phases),
    };
    // a failure of this machine (out of memory, a scratch write, a compiler that cannot start)
    // stops the sweep before anything is written; `zephem depth` reports its cause (C5, C9)
    if (solo.local.failed()) return error.LocalFailure;

    // rescue the containers a compile error failed (not a timeout): one bad decl must not
    // blank the rest. Results replace the poison in place.
    const rescue_start = std.Io.Clock.awake.now(c.io);
    try rescue.rescueAll(c.a, sctx, jobs, results);
    const rescue_ms = batch.msSince(c.io, rescue_start);

    // assemble in target order
    var status: std.Io.Writer.Allocating = .init(c.a);
    var resolved: std.Io.Writer.Allocating = .init(c.a);
    var poison: std.Io.Writer.Allocating = .init(c.a);
    try status.writer.writeAll("path\tstatus\tn_rows\n");
    try resolved.writer.writeAll("path\tkind\tdetail\n");
    try poison.writer.writeAll("path\treason\n");

    var counts = Counts{
        .listed = targets.len,
        .attempted = 0, // listed minus skipped, set after the tally
        .resolved_containers = 0,
        .resolved_rows = 0,
        .poison = 0,
        .skipped = 0,
        .probe_ms = phases.probe_ms,
        .run_ms = phases.run_ms,
        .probe_compiles = solo.compiles_probe.load(.monotonic),
        .run_compiles = solo.compiles_run.load(.monotonic),
        .solo_compiles = solo.compiles_solo.load(.monotonic),
        .rescue_ms = rescue_ms,
        .rescue_compiles = solo.compiles_rescue.load(.monotonic),
    };
    for (results) |one| {
        try status.writer.print("{s}\n", .{one.status});
        if (one.skipped) {
            counts.skipped += 1;
        } else if (one.private) {
            counts.private += 1;
        } else if (one.poison) |p| {
            try poison.writer.print("{s}\n", .{p});
            counts.poison += 1;
        } else {
            if (one.decl_poison.len > 0) counts.partial += 1 else counts.resolved_containers += 1;
            for (one.resolved) |row| {
                try resolved.writer.print("{s}\n", .{row});
                counts.resolved_rows += 1;
            }
            for (one.decl_poison) |p| {
                try poison.writer.print("{s}\n", .{p});
                counts.decl_poison += 1;
            }
        }
    }
    counts.attempted = counts.listed - counts.skipped;

    try util.writeFile(c.io, try std.Io.Dir.path.join(c.a, &.{ outdir, "extracted/status.tsv" }), status.writer.buffered());
    try util.writeFile(c.io, try std.Io.Dir.path.join(c.a, &.{ outdir, "extracted/resolved.tsv" }), resolved.writer.buffered());
    try util.writeFile(c.io, try std.Io.Dir.path.join(c.a, &.{ outdir, "extracted/poison.tsv" }), poison.writer.buffered());
    return counts;
}

/// Run the template once on a struct defined in the generated file itself, before a sweep. The
/// template is compiled by the Zig whose std is reflected; if it does not build or run with that
/// Zig (a release changed `@typeInfo`, `std.Io.Writer`, `std.process.Init`, …), every container
/// would come back as poison and the sweep would still reconcile. Returns null when the template
/// works, else what went wrong.
pub fn selfTest(c: Ctx, zig_exe: []const u8, template: []const u8, scratch_dir: []const u8, timeout_s: u32) !?[]const u8 {
    try std.Io.Dir.cwd().createDirPath(c.io, scratch_dir);
    var w: std.Io.Writer.Allocating = .init(c.a);
    _ = try gen.writeHelpers(&w.writer, template);
    try w.writer.writeAll(gen.selftest_main);
    const file = try std.Io.Dir.path.join(c.a, &.{ scratch_dir, "selftest.zig" });
    try util.writeFile(c.io, file, w.written());
    const res = try solo.compile(c.a, c.io, zig_exe, .run, file, timeout_s);
    if (res.exit_code != 0) return if (res.stderr.len > 0) res.stderr else try c.a.print("exit {d}", .{res.exit_code});
    for (gen.selftest_want) |row| if (std.mem.find(u8, res.stdout, row) == null) {
        return try c.a.print("the template ran but did not emit `{s}`; it printed:\n{s}", .{ std.mem.trimEnd(u8, row, "\n"), res.stdout });
    };
    return roundOneSelfTest(c, zig_exe, template, scratch_dir, timeout_s);
}

/// The `direct` rescue checks decls through `gen.perDeclProbe`'s generated functions; a bug in
/// them would fail every check and blame every decl (it did once, lab E80). So before a sweep: a
/// struct of four clean decls and one `@compileError`, through `gen.perDeclProbe`, must name
/// exactly that one.
fn roundOneSelfTest(c: Ctx, zig_exe: []const u8, template: []const u8, scratch_dir: []const u8, timeout_s: u32) !?[]const u8 {
    const names = [_][]const u8{ "n", "flag", "T", "f", "bad" };
    const base = try gen.rescueSource(c.a, template, "std", &.{}, null);
    const retargeted = try util.replaceAll(c.a, base, "const TARGET = @import(\"std\");", "const TARGET = ZephemRoundOne;");
    if (std.mem.eql(u8, retargeted, base)) return "round-1 self-test: the template's TARGET line was not found";
    const src = try c.a.print("{s}\n{s}", .{
        retargeted,
        \\const ZephemRoundOne = struct {
        \\    pub const n: u32 = 7;
        \\    pub const flag = true;
        \\    pub const T = u8;
        \\    pub fn f() void {}
        \\    pub const bad = @compileError("zephem round-1 self-test");
        \\};
        \\
    });
    var ranges: [names.len][2]usize = undefined;
    const body = try gen.perDeclProbe(c.a, src, &names, &ranges);
    const file = try std.Io.Dir.path.join(c.a, &.{ scratch_dir, "selftest-round1.zig" });
    try util.writeFile(c.io, file, body);
    const res = try solo.compile(c.a, c.io, zig_exe, .analyse, file, timeout_s);
    const first = try rescue.attribute(c.a, res.stderr, file, &ranges);
    for (first, names) |e, n| if ((e != null) != std.mem.eql(u8, n, "bad")) {
        return try c.a.print("round-1 self-test: decl `{s}` {s}; the compile said:\n{s}", .{ n, if (e != null) "was blamed but is clean" else "fails but was not named", res.stderr });
    };
    return null;
}
