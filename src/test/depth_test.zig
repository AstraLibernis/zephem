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

test "a probe error is attributed to the generated file whatever its separators (C1)" {
    // Windows: the compiler prints backslashes for the file zephem wrote with a mixed path.
    try testing.expectEqual(@as(?usize, 12), depth.genLine("C:\\t\\scratch\\p-0-1-3.zig:12:5", "C:\\t/scratch/p-0-1-3.zig"));
    try testing.expectEqual(@as(?usize, 12), depth.genLine("/tmp/scratch/p-0-1-3.zig:12:5", "/tmp/scratch/p-0-1-3.zig"));
    // an error inside std, a different scratch file, or no line number: not this file's
    try testing.expectEqual(@as(?usize, null), depth.genLine("C:\\zig\\lib\\std\\mem.zig:40:1", "C:\\t/scratch/p-0-1-3.zig"));
    try testing.expectEqual(@as(?usize, null), depth.genLine("C:\\t\\scratch\\p-0-1-30.zig:12:5", "C:\\t/scratch/p-0-1-3.zig"));
    try testing.expectEqual(@as(?usize, null), depth.genLine("C:\\t\\scratch\\p-0-1-3.zig:x:5", "C:\\t/scratch/p-0-1-3.zig"));
}
