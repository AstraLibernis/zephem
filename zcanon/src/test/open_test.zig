// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const testing = std.testing;
const open = @import("zcanon").open;

test "open: shard names are FNV-1a 64 of the recorded path, by kind" {
    var buf: [22]u8 = undefined;
    // FNV-1a 64 of "" is the offset basis.
    try testing.expectEqualStrings("f-cbf29ce484222325.tsv", open.shardName(&buf, .{ .file = "" }));
    var a: [22]u8 = undefined;
    var b: [22]u8 = undefined;
    const f = open.shardName(&a, .{ .file = "/p/a.zig" });
    const r = open.shardName(&b, .{ .under = "/p/a.zig" });
    try testing.expectEqual(@as(u8, 'f'), f[0]);
    try testing.expectEqual(@as(u8, 'r'), r[0]);
    try testing.expectEqualStrings(f[1..], r[1..]); // same key, same hash: the kind tells them apart
}
