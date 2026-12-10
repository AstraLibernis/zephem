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

test "a sweep is needed only when its inputs change: PINNED, nodes.tsv, index.tsv" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = io, .env = &env };
    const manifest = @import("zephem").manifest;
    const sweepNeeded = @import("zephem").depth_cmd.sweepNeeded;

    try tmp.dir.createDirPath(io, "extracted");
    try tmp.dir.createDirPath(io, "derived");
    try tmp.dir.writeFile(io, .{ .sub_path = "PINNED", .data = "zig 0.17.1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "extracted/nodes.tsv", .data = "path\tkind\tname\tvis\nr\tns\tr\tpub\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "derived/index.tsv", .data = "path\tline\tspan\tdepth\tkind\tn_children\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "extracted/attrs.tsv", .data = "path\tattr\tvalue\n" });
    const hash = struct {
        fn of(al: std.mem.Allocator, d: []const u8, name: []const u8) ![manifest.hex_len]u8 {
            return manifest.sha256File(testing.io, al, try std.Io.Dir.path.join(al, &.{ d, name }));
        }
    }.of;
    const man = try std.Io.Dir.path.join(a, &.{ dir, "SHA256SUMS.depth" });

    try testing.expect((try sweepNeeded(c, dir)) != null); // no overlay yet

    // the manifest records its inputs: current until one of them changes
    var entries: [3]manifest.Entry = undefined;
    for (&entries, [_][]const u8{ "PINNED", "extracted/nodes.tsv", "derived/index.tsv" }) |*e, n| e.* = .{ .path = n, .hex = try hash(a, dir, n) };
    try manifest.writeManifest(io, &entries, man);
    try testing.expectEqual(@as(?[]const u8, null), try sweepNeeded(c, dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "extracted/attrs.tsv", .data = "path\tattr\tvalue\nr\tdoc\tx\n" });
    try testing.expectEqual(@as(?[]const u8, null), try sweepNeeded(c, dir)); // attrs are not an input
    try tmp.dir.writeFile(io, .{ .sub_path = "extracted/nodes.tsv", .data = "path\tkind\tname\tvis\nr\tns\tr\tpub\nr.a\tfn\ta\tpub\n" });
    const why = (try sweepNeeded(c, dir)) orelse return error.TestExpectedSweep;
    try testing.expect(std.mem.find(u8, why, "extracted/nodes.tsv") != null);

    // an older manifest records the whole core manifest: current while that still matches
    try tmp.dir.writeFile(io, .{ .sub_path = "SHA256SUMS", .data = "core v1\n" });
    const legacy = [_]manifest.Entry{.{ .path = "SHA256SUMS", .hex = try hash(a, dir, "SHA256SUMS") }};
    try manifest.writeManifest(io, &legacy, man);
    try testing.expectEqual(@as(?[]const u8, null), try sweepNeeded(c, dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "SHA256SUMS", .data = "core v2\n" });
    try testing.expect((try sweepNeeded(c, dir)) != null);
}

test "out of memory while building a verdict is a local failure, not a row missing its status (C4)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator); // a sweep's lanes allocate like this
    defer ar.deinit();
    for (0..2) |fail_at| {
        // each allocation in turn: the status line, then the poison line
        var failing = std.testing.FailingAllocator.init(ar.allocator(), .{ .fail_index = fail_at });
        depth.solo.local.reset();
        const one = depth.solo.poisonOne(failing.allocator(), "std.x", "std/x.zig:1:1: error: no");
        try testing.expect(depth.solo.local.failed());
        try testing.expectEqual(error.OutOfMemory, depth.solo.local.err);
        try testing.expectEqual(@as(?[]const u8, null), one.poison); // nothing to write
    }
    var failing = std.testing.FailingAllocator.init(ar.allocator(), .{ .fail_index = 0 });
    depth.solo.local.reset();
    _ = depth.solo.skippedOne(failing.allocator(), "std.y");
    try testing.expect(depth.solo.local.failed());
    depth.solo.local.reset();
}

test "a failure of this machine stops the sweep with its cause; it is never a poison row (C5, C9)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = io, .env = &env };
    // a compiler that cannot be started: before C9 the solo path recorded `spawn failed` as the
    // container's poison reason and the sweep wrote it out as a fact about std
    const no_zig = try std.Io.Dir.path.join(a, &.{ base, "no-such-zig.exe" });
    const targets = [_][]const u8{"std.mem"};
    const skips = [_][]const []const u8{&.{}};
    const values = [_]bool{false};
    for ([_]depth.Mode{ .solo, .batched }) |mode| {
        const out = try std.Io.Dir.path.join(a, &.{ base, @tagName(mode) });
        const got = depth.sweep(c, &targets, &skips, &values, no_zig, "", "", try std.Io.Dir.path.join(a, &.{ base, "scratch" }), out, 90, 1, mode);
        try testing.expectError(error.LocalFailure, got);
        try testing.expect(depth.solo.local.failed());
        try testing.expect(depth.solo.local.err != error.Unexpected); // the real cause is kept
        // nothing was written
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, try std.Io.Dir.path.join(a, &.{ out, "extracted/poison.tsv" }), .{}));
    }
}
