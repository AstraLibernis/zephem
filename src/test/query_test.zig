// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const testing = std.testing;
const query = @import("zephem").query;

test "std.c and std.os paths are demoted; everything else is not" {
    try testing.expect(query.platformDemoted("std.os.linux.mmap", &.{"mmap"}));
    try testing.expect(query.platformDemoted("std.c.darwin.mach_task_self", &.{"task"}));
    try testing.expect(query.platformDemoted("std.c.COPYFILE", &.{"copy"}));
    try testing.expect(!query.platformDemoted("std.Io.Dir.copyFile", &.{"copy"}));
    try testing.expect(!query.platformDemoted("std.crypto.aes", &.{"aes"})); // `std.c` prefix is not `std.crypto`
    try testing.expect(!query.platformDemoted("std.compress", &.{}));
}

test "a term equal to the platform segment opts back in; a substring does not" {
    try testing.expect(!query.platformDemoted("std.os.linux.mmap", &.{ "linux", "mmap" }));
    try testing.expect(!query.platformDemoted("std.c.darwin.mach_task_self", &.{"darwin"}));
    try testing.expect(!query.platformDemoted("std.os.linux", &.{"linux"}));
    try testing.expect(query.platformDemoted("std.os.linux.mmap", &.{"lin"}));
    // in std.c.COPYFILE the segment is the decl itself — `copy` must not match it, `copyfile` does
    try testing.expect(!query.platformDemoted("std.c.COPYFILE", &.{"copyfile"}));
}

test "an alternative name ranks only if one writable name holds every term" {
    const aka = "std.Io.Threaded.linux_copy_file_range_sys.[then].mmap, std.posix.system.[then].mmap";
    try testing.expect(!query.akaContains(aka, &.{ "linux", "mmap" })); // only through a platform arm
    try testing.expect(query.akaContains("std.ArrayList.append, std.array_list.Aligned().append", &.{ "arraylist", "append" }));
    // terms spread over two names are not one name the caller would write
    try testing.expect(!query.akaContains("std.foo.alpha, std.bar.beta", &.{ "alpha", "beta" }));
    try testing.expect(!query.akaContains("", &.{"x"}));
}

test "one rank for look and map find: a builtin's exact name ignores its `@`" {
    // E3: `look memcpy` put `@memcpy` first, `map find memcpy` fifth; both now call `query.rank`.
    try testing.expectEqual(@as(u8, 0), query.rank("@memcpy", "@memcpy", "", &.{"memcpy"}));
    try testing.expectEqual(@as(u8, 0), query.rank("@memcpy", "@memcpy", "", &.{"@memcpy"}));
    try testing.expectEqual(@as(u8, 0), query.rank("Args", "std.process.Args", "", &.{"args"}));
    // a term that names the `@` does not match a plain decl of that name
    try testing.expectEqual(@as(u8, 3), query.rank("memcpy", "std.zig.BuiltinFn.Tag.memcpy", "", &.{"@memcpy"}));
    try testing.expectEqual(@as(u8, 1), query.rank("memcpyAlias", "std.debug.no_panic.memcpyAlias", "", &.{"memcpy"}));
    try testing.expectEqual(@as(u8, 1), query.rank("parseInt", "std.fmt.parseInt", "", &.{ "parse", "int" }));
    try testing.expectEqual(@as(u8, 2), query.rank("append", "std.array_list.Aligned().append", "", &.{ "aligned", "append" }));
    try testing.expectEqual(@as(u8, 2), query.rank("append", "std.array_list.Aligned().append", "std.ArrayList.append", &.{ "arraylist", "append" }));
    try testing.expectEqual(@as(u8, 3), query.rank("modify", "std.heap.SafeAllocator.AllocFooter.modify", "", &.{"memcpy"}));
}

test "one order for look and map find: public, portable, rank, then the shorter path" {
    const S = query.Score;
    try testing.expect(S.before(.{ .rank = 3, .priv = false, .plat = false, .plen = 90 }, .{ .rank = 0, .priv = true, .plat = false, .plen = 5 }));
    try testing.expect(S.before(.{ .rank = 3, .priv = false, .plat = false, .plen = 90 }, .{ .rank = 0, .priv = false, .plat = true, .plen = 5 }));
    try testing.expect(S.before(.{ .rank = 0, .priv = false, .plat = false, .plen = 90 }, .{ .rank = 1, .priv = false, .plat = false, .plen = 5 }));
    try testing.expect(S.before(.{ .rank = 1, .priv = false, .plat = false, .plen = 5 }, .{ .rank = 1, .priv = false, .plat = false, .plen = 6 }));
}
