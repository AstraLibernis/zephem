// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! `zcanon fix`: each case is a shape a local model wrote in the zllm agent trial (2026-12-11),
//! with the compiler's real error line for it.
const std = @import("std");
const testing = std.testing;
const fix = @import("zcanon").fix;

fn fixed(src: [:0]const u8, errors: []const u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const edits = try fix.plan(testing.allocator, a, src, "sol.zig", errors);
    return testing.allocator.dupe(u8, try fix.apply(a, src, edits));
}

fn expectFix(src: [:0]const u8, errors: []const u8, want: []const u8) !void {
    const got = try fixed(src, errors);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "signed % becomes @rem" {
    try expectFix(
        "fn f(x: i64) bool {\n    return x % 2 == 0;\n}\n",
        "/w/sol.zig:2:12: error: remainder division with 'i64' and 'comptime_int': signed integers and floats must use @rem or @mod",
        "fn f(x: i64) bool {\n    return @rem(x, 2) == 0;\n}\n",
    );
}

test "signed / becomes @divTrunc; the innermost division first" {
    try expectFix(
        "fn f(a: i64, b: i64, c: i64) i64 {\n    return a / b / c;\n}\n",
        "/w/sol.zig:2:12: error: division with 'i64' and 'i64': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact",
        "fn f(a: i64, b: i64, c: i64) i64 {\n    return @divTrunc(a, b) / c;\n}\n",
    );
}

test "signed %= becomes an assignment of @rem" {
    try expectFix(
        "fn f(x: *i64) void {\n    x.* %= 7;\n}\n",
        "/w/sol.zig:2:5: error: remainder division with 'i64' and 'comptime_int': signed integers and floats must use @rem or @mod",
        "fn f(x: *i64) void {\n    x.* = @rem(x.*, 7);\n}\n",
    );
}

// zig 0.17.1's own lines (W6 P1a, 2026-12-15): `/` and `/=` are reported at the operator, `%=`
// at the `.*`, `%` at its left operand's first token. Each column lies inside the node to fix.
test "the compiler's real columns: / at the operator, innermost first" {
    try expectFix(
        "fn f(a: i64, b: i64, c: i64) i64 {\n    return a / b / c;\n}\n",
        "sol.zig:2:14: error: division with 'i64' and 'i64': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact",
        "fn f(a: i64, b: i64, c: i64) i64 {\n    return @divTrunc(a, b) / c;\n}\n",
    );
}

test "the compiler's real columns: / after a grouped left side" {
    try expectFix(
        "fn f(a: i64, b: i64) i64 {\n    return (a + b) / 3;\n}\n",
        "sol.zig:2:20: error: division with 'i64' and 'comptime_int': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact",
        "fn f(a: i64, b: i64) i64 {\n    return @divTrunc((a + b), 3);\n}\n",
    );
}

test "the compiler's real columns: /= at the operator" {
    try expectFix(
        "fn f(x: *i64) void {\n    x.* /= 7;\n}\n",
        "sol.zig:2:9: error: division with 'i64' and 'i64': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact",
        "fn f(x: *i64) void {\n    x.* = @divTrunc(x.*, 7);\n}\n",
    );
}

test "the compiler's real columns: %= at the .*" {
    try expectFix(
        "fn f(x: *i64) void {\n    x.* %= 7;\n}\n",
        "sol.zig:2:6: error: remainder division with 'i64' and 'i64': signed integers and floats must use @rem or @mod",
        "fn f(x: *i64) void {\n    x.* = @rem(x.*, 7);\n}\n",
    );
}

test "the compiler's real columns: % after a grouped left side" {
    try expectFix(
        "fn f(a: i64, b: i64) i64 {\n    return (a + b) % 3;\n}\n",
        "sol.zig:2:12: error: remainder division with 'i64' and 'comptime_int': signed integers and floats must use @rem or @mod",
        "fn f(a: i64, b: i64) i64 {\n    return @rem((a + b), 3);\n}\n",
    );
}

test "a column outside every division changes nothing" {
    const src = "fn f(a: i64, b: i64) i64 {\n    const s = a + b;\n    return s / 2;\n}\n";
    try expectFix(src, "sol.zig:2:15: error: division with 'i64' and 'comptime_int': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact", src);
}

test "var never mutated becomes const" {
    try expectFix(
        "fn f(i: usize) usize {\n    var start: usize = i;\n    return start;\n}\n",
        "/w/sol.zig:2:9: error: local variable is never mutated",
        "fn f(i: usize) usize {\n    const start: usize = i;\n    return start;\n}\n",
    );
}

test "two-argument cast, type first or second" {
    try expectFix(
        "fn f(s: u8, m: u32) void {\n    _ = @intCast(i64, s - '0');\n    _ = @intCast(m, usize);\n}\n",
        "/w/sol.zig:2:9: error: expected 1 argument, found 2\n/w/sol.zig:3:9: error: expected 1 argument, found 2",
        "fn f(s: u8, m: u32) void {\n    _ = @as(i64, @intCast(s - '0'));\n    _ = @as(usize, @intCast(m));\n}\n",
    );
}

test "two-argument cast left alone when the type is not plain" {
    const src = "fn f(T: type, m: u32) void {\n    _ = @intCast(T, m);\n}\n";
    try expectFix(src, "/w/sol.zig:2:9: error: expected 1 argument, found 2", src);
}

test "a for loop's index capture gets a 0.. input" {
    try expectFix(
        "fn f(xs: []const i64, out: []i64) void {\n    for (xs) |v, i| out[i] = v;\n}\n",
        "/w/sol.zig:2:18: error: extra capture in for loop",
        "fn f(xs: []const i64, out: []i64) void {\n    for (xs, 0..) |v, i| out[i] = v;\n}\n",
    );
}

test "errors in other files and unknown errors change nothing" {
    const src = "fn f(x: i64) bool {\n    return x % 2 == 0;\n}\n";
    try expectFix(src, "/w/test.zig:2:12: error: remainder division with 'i64' and 'comptime_int': signed integers and floats must use @rem or @mod\n" ++
        "/w/sol.zig:2:12: error: switch must handle all possibilities", src);
}

test "primitive type names" {
    try testing.expect(fix.isPrimitiveType("i64"));
    try testing.expect(fix.isPrimitiveType("u8"));
    try testing.expect(fix.isPrimitiveType("usize"));
    try testing.expect(!fix.isPrimitiveType("i"));
    try testing.expect(!fix.isPrimitiveType("index"));
    try testing.expect(!fix.isPrimitiveType("T"));
}
