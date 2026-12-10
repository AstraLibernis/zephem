// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cmd/regen.zig — the `zephem regen` subcommand: regenerate the map and every output from this
//! Zig in one run, in dependency order, and say what each step cost:
//!
//!   std → [depth sweep, with --sweep] → overlays → datasheet → docs → lookup
//!
//! The depth sweep runs only when asked (`--sweep`; the owner's decision, 2026-12-10): it takes
//! minutes and matters only when Zig or the platform changes. Without it the outputs are built
//! from the last sweep, and when that no longer matches the map (`sweepNeeded`: PINNED,
//! nodes.tsv or index.tsv changed) regen says so, at the start and in its summary.
const std = @import("std");
const stdio = @import("../stdio.zig");
const argv = @import("../args.zig");
const Ctx = @import("../ctx.zig").Ctx;
const vars = @import("../vars.zig");
const batch = @import("../depth/batch.zig");
const cmd_std = @import("std.zig");
const cmd_depth = @import("depth.zig");
const cmd_overlays = @import("overlays.zig");
const cmd_datasheet = @import("datasheet.zig");
const cmd_docs = @import("../docs.zig");
const cmd_lookup = @import("../lookup.zig");

pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem regen [--sweep [--jobs N]]
        \\
        \\  regenerate the map and every output from this Zig, in order:
        \\  std, overlays, datasheet, docs, lookup; each step's time is reported.
        \\  The compiler facts come from the last depth sweep; regen says when it is stale.
        \\
        \\  --sweep      run the depth sweep first (minutes)
        \\  --jobs N     lanes for the sweep (default: every core)
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;
    var sweep = false;
    var jobs: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sweep")) {
            sweep = true;
        } else if (std.mem.eql(u8, args[i], "--jobs")) {
            _ = argv.intValue(c, usize, args, &i, "--jobs", usage); // validated here, passed as text
            jobs = args[i];
        } else argv.reject(c, args[i], usage);
    }

    if (jobs != null and !sweep) argv.usageError(c, "zephem regen: --jobs is for the sweep; add --sweep\n\n", .{}, usage);
    const a = c.a;
    var ow = stdio.stdout().writerStreaming(c.io, try a.alloc(u8, 4096));
    const w = &ow.interface;
    var times: std.ArrayList([2][]const u8) = .empty;
    const t0 = std.Io.Clock.awake.now(c.io);

    try step(c, w, &times, "std", cmd_std.run, &.{});
    const dir = try vars.dataDir(c);
    var stale: ?[]const u8 = null;
    if (sweep) {
        const depth_args: []const []const u8 = if (jobs) |j| &.{ "--commit", "--jobs", j } else &.{"--commit"};
        try step(c, w, &times, "depth", cmd_depth.run, depth_args);
    } else if (try cmd_depth.sweepNeeded(c, dir)) |why| {
        stale = why;
        try w.print("regen: ⚠ the depth sweep is stale ({s}); the outputs use the last one. Run `zephem regen --sweep` to refresh it\n", .{why});
        try times.append(a, .{ "depth", "STALE, not run" });
    } else try times.append(a, .{ "depth", "current, not run" });
    try step(c, w, &times, "overlays", cmd_overlays.run, &.{});
    try step(c, w, &times, "datasheet", cmd_datasheet.run, &.{});
    try step(c, w, &times, "docs", cmd_docs.run, &.{});
    try step(c, w, &times, "lookup", cmd_lookup.run, &.{});

    if (stale) |why| {
        try w.print("\nregen: ✓ the map and its outputs are regenerated — ⚠ from a stale depth sweep ({s})\n", .{why});
    } else try w.writeAll("\nregen: ✓ the map and its outputs are regenerated\n");
    for (times.items) |t| try w.print("  {s:<10} {s}\n", .{ t[0], t[1] });
    try w.print("  {s:<10} {d} ms\n", .{ "total", batch.msSince(c.io, t0) });
    try w.flush();
}

/// Run one step (a command's own `run`, which prints its own report) and record its time.
fn step(c: Ctx, w: *std.Io.Writer, times: *std.ArrayList([2][]const u8), name: []const u8, comptime f: fn (Ctx, []const []const u8) anyerror!void, args: []const []const u8) !void {
    try w.print("── {s} ──\n", .{name});
    try w.flush();
    const t = std.Io.Clock.awake.now(c.io);
    try f(c, args);
    try times.append(c.a, .{ name, try c.a.print("{d} ms", .{batch.msSince(c.io, t)}) });
}
