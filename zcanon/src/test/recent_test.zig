// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const testing = std.testing;
const recent = @import("zcanon").recent;

const day: i96 = std.time.ns_per_day;

fn arena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "Z14: the recent list keeps the files just checked, newest first" {
    var a = arena();
    defer a.deinit();
    const gpa = a.allocator();
    const old = [_]recent.Entry{ .{ .path = "/p/a.zig", .when = 100 * day }, .{ .path = "/p/b.zig", .when = 101 * day } };
    const got = try recent.update(gpa, &old, &.{"/p/a.zig"}, 102 * day);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("/p/a.zig", got[0].path); // touched again: now the newest
    try testing.expectEqual(102 * day, got[0].when);
    try testing.expectEqualStrings("/p/b.zig", got[1].path);
}

test "Z14: at most 15 files, and none older than 10 days" {
    var a = arena();
    defer a.deinit();
    const gpa = a.allocator();
    var old: [20]recent.Entry = undefined;
    for (&old, 0..) |*e, i| e.* = .{ .path = try gpa.print("/p/f{d}.zig", .{i}), .when = 100 * day + @as(i96, @intCast(i)) };
    const capped = try recent.update(gpa, &old, &.{}, 100 * day + 20);
    try testing.expectEqual(@as(usize, recent.max_files), capped.len);
    try testing.expectEqualStrings("/p/f19.zig", capped[0].path);
    try testing.expectEqualStrings("/p/f5.zig", capped[capped.len - 1].path);

    const aged = [_]recent.Entry{ .{ .path = "/p/old.zig", .when = 100 * day }, .{ .path = "/p/new.zig", .when = 105 * day } };
    const kept = try recent.update(gpa, &aged, &.{}, 110 * day + 1);
    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expectEqualStrings("/p/new.zig", kept[0].path);
}

test "Z14: the recent list reads back what it writes, and skips a damaged line" {
    var a = arena();
    defer a.deinit();
    const gpa = a.allocator();
    const list = [_]recent.Entry{ .{ .path = "/p/a b.zig", .when = 7 }, .{ .path = "/q/c.zig", .when = 5 } };
    const text = try recent.render(gpa, &list);
    const back = try recent.parse(gpa, try std.mem.concat(gpa, u8, &.{ text, "garbage\n\tno-time.zig\n" }));
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqualStrings("/p/a b.zig", back[0].path);
    try testing.expectEqual(@as(i96, 5), back[1].when);
}
