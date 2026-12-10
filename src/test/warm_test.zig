// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The kept-running compilers of the depth sweep (`zephem depth --warm`): a check must say what
//! a fresh `zig build-obj -fno-emit-bin` says, survive a compiler that hangs, and leave nothing
//! running. Needs `zig` on PATH (the same one a sweep uses).
const std = @import("std");
const testing = std.testing;
const warm = @import("zephem").warm;
const proc = @import("zephem").proc;

const clean = "const std = @import(\"std\");\nexport fn a() usize { return @sizeOf(std.Io.Timestamp); }\n";
const broken =
    \\const std = @import("std");
    \\export fn a() usize { return @sizeOf(std.Io.no_such_one); }
    \\export fn b() usize { return @sizeOf(std.Io.Timestamp); }
    \\export fn c() usize { return @sizeOf(std.Io.no_such_two); }
    \\
;
const hangs =
    \\comptime {
    \\    @setEvalBranchQuota(0xffff_ffff);
    \\    var i: u64 = 0;
    \\    while (i < 0xffff_ffff_ffff) i += 1;
    \\}
    \\
;

test "a warm check reports what a fresh compile reports, survives a hang, and restarts" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    var pool = try warm.Pool.init(a, 1, dir);
    defer pool.deinit(io);
    var file: []const u8 = "";

    const ok = try pool.check(a, io, "zig", "job-a", clean, 60, &file);
    try testing.expectEqual(@as(u8, 0), ok.exit_code);
    const first = pool.slots[0].child.id;

    // every failing function is reported, as the CLI renders it
    const bad = try pool.check(a, io, "zig", "job-a", broken, 60, &file);
    try testing.expectEqual(first, pool.slots[0].child.id); // same job: the same compiler
    try testing.expectEqual(@as(u8, 1), bad.exit_code);
    try testing.expect(std.mem.find(u8, bad.stderr, "no_such_one") != null);
    try testing.expect(std.mem.find(u8, bad.stderr, "no_such_two") != null);
    const cold = try proc.runTimed(a, io, &.{ "zig", "build-obj", "-fno-emit-bin", warm.proc_ref_trace, file }, 60);
    try testing.expect(cold.exit_code != 0);
    try testing.expectEqualStrings(cold.stderr, bad.stderr);

    // another job gets a fresh compiler (a kept one slows as it accumulates, lab E77)
    const other = try pool.check(a, io, "zig", "job-b", clean, 60, &file);
    try testing.expectEqual(@as(u8, 0), other.exit_code);
    try testing.expect(first != pool.slots[0].child.id);

    // a compiler that hangs is killed: a timeout, then the next check runs on a new one
    const hung = try pool.check(a, io, "zig", "job-b", hangs, 2, &file);
    try testing.expectEqual(@as(u8, 124), hung.exit_code);
    const again = try pool.check(a, io, "zig", "job-b", clean, 60, &file);
    try testing.expectEqual(@as(u8, 0), again.exit_code);
}
