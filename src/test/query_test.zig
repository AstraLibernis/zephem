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

test "Rows gives exactly the rows a per-row search gives, in order" {
    // E4: one pass over the table for the first term must find what splitting into rows and
    // searching each row found.
    const table = "path\tname\n" ++
        "std.fmt.parseInt\tparseInt\tfn (buf: []const u8) !T\n" ++
        "\n" ++
        "std.mem.Allocator\tAllocator\tinterface\n" ++
        "std.fmt.parseFloat\tparseFloat\tPARSE a float\n" ++
        "std.x\tintparse\tthe terms in the other order: int then parse\n" ++
        "std.y\ty\tpar\n" ++
        "std.tail\ttail\tparse int with no newline at the end";
    const cases = [_][]const []const u8{ &.{"parse"}, &.{ "parse", "int" }, &.{ "int", "parse" }, &.{"allocator"}, &.{"zzz"}, &.{ "parse", "zzz" }, &.{"e"}, &.{"path"}, &.{"end"} };
    for (cases) |terms| {
        var want: std.ArrayList([]const u8) = .empty;
        defer want.deinit(testing.allocator);
        var lines = std.mem.splitScalar(u8, table, '\n');
        _ = lines.next(); // header
        while (lines.next()) |line| {
            if (line.len == 0 or !query.allContain(line, terms)) continue;
            try want.append(testing.allocator, line);
        }
        var it = query.Rows.init(table, terms);
        var n: usize = 0;
        while (it.next()) |row| : (n += 1) {
            try testing.expect(n < want.items.len);
            try testing.expectEqualStrings(want.items[n], row);
        }
        try testing.expectEqual(want.items.len, n);
    }
    // no terms: every non-empty data row
    var all = query.Rows.init(table, &.{});
    var count: usize = 0;
    while (all.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 6), count);
}

test "ciFind gives the first position, in either case, across the 32-byte blocks" {
    try testing.expectEqual(@as(?usize, 0), query.ciFind("Parse", "parse"));
    try testing.expectEqual(@as(?usize, 40), query.ciFind(&(rep(40) ++ "NeEdLe".*), "needle"));
    try testing.expectEqual(@as(?usize, 30), query.ciFind(&(rep(30) ++ "needle".* ++ rep(10)), "needle")); // spans a block edge
    try testing.expectEqual(@as(?usize, null), query.ciFind(&rep(70), "needle"));
    try testing.expectEqual(@as(?usize, null), query.ciFind("nee", "needle"));
    try testing.expectEqual(@as(?usize, 0), query.ciFind("anything", ""));
}

fn rep(comptime n: usize) [n]u8 {
    return @splat('a');
}

test "ciFind agrees with a byte-by-byte search for every term of 1 to 6 bytes" {
    // E4: the SIMD compare tests the first and the last byte of the term together.
    const text = "std.fmt.parseInt\tparseInt\tfn (comptime T: type, buf: []const u8, base: u8) ParseIntError!T\n" ++
        "std.mem.Allocator.alloc\talloc\tINT int Int iNT tni nit in i n t\n" ++
        "@intCast\tintCast\t@intCast(int: anytype) anytype — xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx int";
    var start: usize = 0;
    while (start < text.len) : (start += 1) {
        var len: usize = 1;
        while (len <= 6 and start + len <= text.len) : (len += 1) {
            var term_buf: [6]u8 = undefined;
            const term = std.ascii.lowerString(term_buf[0..len], text[start..][0..len]);
            // every suffix of the text as the haystack moves the term across the 32-byte blocks
            var from: usize = 0;
            while (from <= start) : (from += 7) {
                const hay = text[from..];
                var want: ?usize = null;
                var p: usize = 0;
                while (p + len <= hay.len) : (p += 1) {
                    if (std.ascii.eqlIgnoreCase(hay[p..][0..len], term)) {
                        want = p;
                        break;
                    }
                }
                try testing.expectEqual(want, query.ciFind(hay, term));
            }
        }
    }
}

test "rowByKey finds a row by its exact first column, wherever it sits" {
    // header, a first row, a key that is a prefix of another, a key that also occurs in a later
    // column, and a last row with no newline after it; padded so rows cross the 32-byte blocks
    const t = "path\tname\tdoc\n" ++
        "std.a\ta\tfirst\n" ++
        "std.mem.find\tfind\tsee std.mem.findPos\tand std.zzz\n" ++
        "std.mem.findPos\tfindPos\t" ++ rep(70) ++ "\n" ++
        "std.mem\tmem\t\n" ++
        "std.last\tlast\tend";
    try testing.expectEqualStrings("std.a\ta\tfirst", query.rowByKey(t, "std.a").?);
    try testing.expectEqualStrings("std.mem.find\tfind\tsee std.mem.findPos\tand std.zzz", query.rowByKey(t, "std.mem.find").?);
    try testing.expect(std.mem.startsWith(u8, query.rowByKey(t, "std.mem.findPos").?, "std.mem.findPos\tfindPos\taaa"));
    try testing.expectEqualStrings("std.mem\tmem\t", query.rowByKey(t, "std.mem").?);
    try testing.expectEqualStrings("std.last\tlast\tend", query.rowByKey(t, "std.last").?);
    // not a row: the header's own key, a key seen only in another column, a prefix, the empty key
    try testing.expectEqual(null, query.rowByKey(t, "path"));
    try testing.expectEqual(null, query.rowByKey(t, "std.zzz"));
    try testing.expectEqual(null, query.rowByKey(t, "std.me"));
    try testing.expectEqual(null, query.rowByKey(t, ""));
    try testing.expectEqual(null, query.rowByKey("", "std.a"));
}

test "rowByKey agrees with the plain search for every row of a generated table" {
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    for ("head\tx\n") |c| {
        buf[n] = c;
        n += 1;
    }
    var keys: [60][]const u8 = undefined;
    for (&keys, 0..) |*k, i| {
        const start = n;
        const w = try std.mem.print(buf[n..], "k{d}", .{i * 37});
        n += w.len;
        k.* = buf[start..n];
        const rest = try std.mem.print(buf[n..], "\t{s}\tk{d}\n", .{ rep(40)[0 .. i % 40], i });
        n += rest.len;
    }
    const t = buf[0..n];
    for (keys) |k| {
        var nb: [16]u8 = undefined;
        const needle = try std.mem.print(&nb, "\n{s}\t", .{k});
        const at = std.mem.find(u8, t, needle).? + 1;
        try testing.expectEqual(at, @intFromPtr(query.rowByKey(t, k).?.ptr) - @intFromPtr(t.ptr));
    }
}

test "RowsFrom gives the rows that start with a prefix, in table order, as a row-by-row scan does" {
    const t = "std\thead\n" ++
        "std.a\tx\n" ++
        "std.mem\tm\tstd.mem.zzz\n" ++
        "std.mem.find\tf\t" ++ rep(50) ++ "\n" ++
        "std.memory\tno\n" ++
        "other\tstd.mem.x\n" ++
        "std.mem.eql\te\t" ++ rep(33) ++ "\n" ++
        "std.mem.last\tend";
    for ([_][]const u8{ "std.mem", "std.mem.", "std", "s", "std.mem.last", "other", "zzz", "std.mem.find\tf\t" ++ rep(50) }) |p| {
        var want = std.mem.splitScalar(u8, t, '\n');
        _ = want.next(); // header
        var got = query.RowsFrom.init(t, p);
        while (want.next()) |row| {
            if (!std.mem.startsWith(u8, row, p)) continue;
            const g = got.next() orelse return error.TestExpectedEqual;
            try testing.expectEqualStrings(row, g);
            try testing.expectEqual(@intFromPtr(row.ptr), @intFromPtr(g.ptr));
        }
        try testing.expectEqual(null, got.next());
    }
    var none = query.RowsFrom.init(t, "");
    try testing.expectEqual(null, none.next());
}
