// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The depth sweep's bookkeeping, checked without compiling anything (a sweep of no
//! containers runs no compiler).
const std = @import("std");
const testing = std.testing;
const depth = @import("zephem").depth;
const Ctx = @import("zephem").ctx.Ctx;

test "a sweep reports only its own compiles, not an earlier sweep's (C3)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = io, .env = &env };

    // what an earlier sweep in the same process (`--check` runs two) leaves behind
    depth.solo.compiles_probe.store(7, .monotonic);
    depth.solo.compiles_run.store(5, .monotonic);
    depth.solo.compiles_solo.store(3, .monotonic);
    depth.solo.compiles_rescue.store(2, .monotonic);

    const scratch = try std.Io.Dir.path.join(a, &.{ base, "scratch" });
    const out = try std.Io.Dir.path.join(a, &.{ base, "out" });
    const counts = try depth.sweep(c, &.{}, &.{}, &.{}, "zig", "", "", scratch, out, 90, 1, .batched);
    try testing.expectEqual(@as(usize, 0), counts.probe_compiles);
    try testing.expectEqual(@as(usize, 0), counts.run_compiles);
    try testing.expectEqual(@as(usize, 0), counts.solo_compiles);
    try testing.expectEqual(@as(usize, 0), counts.rescue_compiles);
    try testing.expectEqual(@as(usize, 0), counts.attempted);
}

test "a skipped container is listed but not attempted (C6)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = io, .env = &env };

    // a value its parent reflects is skipped structurally: no compile runs
    const targets = [_][]const u8{"std.Build.Cache.Manifest.InputPath.contents"};
    const skips = [_][]const []const u8{&.{}};
    const values = [_]bool{true};
    const scratch = try std.Io.Dir.path.join(a, &.{ base, "scratch" });
    const out = try std.Io.Dir.path.join(a, &.{ base, "out" });
    const counts = try depth.sweep(c, &targets, &skips, &values, "zig", "", "", scratch, out, 90, 1, .batched);
    try testing.expectEqual(@as(usize, 1), counts.listed);
    try testing.expectEqual(@as(usize, 1), counts.skipped);
    try testing.expectEqual(@as(usize, 0), counts.attempted);
    try testing.expectEqual(@as(usize, 0), counts.probe_compiles + counts.run_compiles + counts.solo_compiles + counts.rescue_compiles);
}
