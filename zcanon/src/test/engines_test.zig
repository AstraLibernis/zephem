// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const testing = std.testing;
const engines = @import("zcanon").engines;

/// A fixture path in this OS's form: on Windows `/p/a` is `C:\\p\\a` and `a/b` is `a\\b`; elsewhere as written.
inline fn native(comptime path: []const u8) []const u8 {
    if (@import("builtin").os.tag != .windows) return path;
    comptime {
        var out: []const u8 = if (path.len > 0 and path[0] == '/') "C:" else "";
        for (path) |ch| out = out ++ &[_]u8{if (ch == '/') '\\' else ch};
        const done = out;
        return done;
    }
}

test "M3: a merged test compiler is read as its test root plus its program corners" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    // Abridged from a real merged compile of the corners fixture (zig 0.17.1).
    const argv = [_][]const u8{
        "/opt/zig/zig",                                                 "test",
        "-fno-emit-bin",                                                "--dep",
        "build_options",                                                "-Mroot=" ++ native("/p/src/tests2/all.zig"),
        "-Mbuild_options=" ++ native("/p/.zig-cache/o/a7/options.zig"), "-Mzcanon_corner_0=" ++ native("../../../p/src/rooty.zig"),
        "-Mzcanon_corner_1=" ++ native("/p/src/shape.zig"),             "--test-runner",
        native("/p/.zig-cache/o/b1/zcanon_runner.zig"),                 "--name",
        "second",
    };
    // Paths a compiler names relative to its own working folder (the generated build's) are
    // resolved from there.
    const e = engines.describe(a.allocator(), &argv, native("/cfg/wrap/h"), native("/p")).?;
    try testing.expectEqual(engines.Kind.tests, e.kind);
    try testing.expectEqualStrings("second", e.name);
    try testing.expectEqualStrings(native("src/tests2/all.zig"), e.root);
    try testing.expectEqual(@as(usize, 2), e.corners.len);
    try testing.expectEqualStrings(native("src/rooty.zig"), e.corners[0]);
    try testing.expectEqualStrings(native("src/shape.zig"), e.corners[1]);
}

test "M3: a program compiler on its own has no corners, and anything else is not an engine" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const prog = [_][]const u8{ "/opt/zig/zig", "build-exe", "-Mroot=" ++ native("/p/src/tool.zig"), "--name", "tool" };
    const e = engines.describe(a.allocator(), &prog, native("/"), native("/p")).?;
    try testing.expectEqual(engines.Kind.program, e.kind);
    try testing.expectEqual(@as(usize, 0), e.corners.len);
    try testing.expectEqualStrings(native("src/tool.zig"), e.root);
    const other = [_][]const u8{ "/opt/zig/zig", "build", "check", "--watch" };
    try testing.expectEqual(@as(?engines.Engine, null), engines.describe(a.allocator(), &other, "/", "/p"));
}

test "M3: the listing names each engine and the programs inside it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const list = [_]engines.Engine{
        .{ .kind = .tests, .name = "unit", .root = "src/tests/all.zig", .corners = &.{"src/app.zig"} },
        .{ .kind = .program, .name = "tool", .root = "src/tool.zig", .corners = &.{} },
    };
    var w: std.Io.Writer.Allocating = .init(a.allocator());
    try engines.render(&w.writer, &list);
    try testing.expectEqualStrings(
        "  2 engines (one Zig compiler each):\n" ++
            "    tests \"unit\" (src/tests/all.zig), with programs: src/app.zig\n" ++
            "    program \"tool\" (src/tool.zig)\n",
        w.written(),
    );
}
