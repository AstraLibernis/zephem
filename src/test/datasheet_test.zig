// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The datasheet on a tiny map: every row kept (private ones and compiler-only paths too), Zig's
//! columns as reported, our labels beside them, and pages for public modules only.
const std = @import("std");
const testing = std.testing;
const zephem = @import("zephem");
const Ctx = zephem.ctx.Ctx;

/// Write a fixture TSV written with `|` for its tabs (a `\\` string cannot hold a tab).
fn put(tmp: *std.testing.TmpDir, name: []const u8, data: []const u8) !void {
    const tsv = try testing.allocator.dupe(u8, data);
    defer testing.allocator.free(tsv);
    std.mem.replaceScalar(u8, tsv, '|', '\t');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = tsv });
}

fn rowOf(t: zephem.relation.Table, path: []const u8) ![]const []const u8 {
    for (t.rows) |r| if (std.mem.eql(u8, r[0], path)) return r;
    std.debug.print("no row: {s}\n", .{path});
    return error.TestExpectedRow;
}

test "datasheet: rows, Zig's report kept, labels beside it, public pages" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "extracted");
    try put(&tmp, "extracted/nodes.tsv",
        \\path|kind|name|vis
        \\std|ns|std|pub
        \\std.mem|ns|mem|pub
        \\std.mem.Handle|const|Handle|pub
        \\std.mem.copy|fn|copy|pub
        \\std.mem.Secret|struct|Secret|priv
        \\std.mem.Secret.x|field|x|pub
        \\std.fs|ns|fs|pub
        \\std.fs.Handle|const|Handle|pub
        \\std.Deque|fn|Deque|pub
        \\std.Deque()|struct|Deque|pub
        \\std.Deque().push|fn|push|pub
        \\std.ArrayList|alias|ArrayList|pub
        \\
    );
    try put(&tmp, "extracted/attrs.tsv",
        \\path|attr|value
        \\std.mem.copy|sig|fn copy(dest: []u8, src: []const u8) void
        \\std.mem.copy|doc|Copy bytes.
        \\std.mem.copy|paramdoc|dest: Where they go.
        \\std.mem.copy|paramdoc|src: Where from.
        \\std.mem.copy|loc|mem.zig:3
        \\
    );
    try put(&tmp, "extracted/resolved.tsv",
        \\path|kind|detail
        \\std.mem.Handle|type|*anyopaque
        \\std.fs.Handle|type|*anyopaque
        \\std.mem.Secret.x|field|u8
        \\std.posix.SO.REUSEADDR|const_int|4
        \\
    );
    try put(&tmp, "extracted/status.tsv",
        \\path|status|n_rows
        \\std.mem|resolved|3
        \\
    );
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = io, .env = &env };

    const sheet = try zephem.datasheet.build(c, dir);
    const t = sheet.table;
    try testing.expectEqual(@as(usize, 13), t.rows.len); // 12 declarations + 1 compiler-only path

    const h = try rowOf(t, "std.mem.Handle");
    try testing.expectEqualStrings("*anyopaque", h[t.col("zig_reports")]); // Zig's report, as is
    try testing.expectEqualStrings("std.fs.Handle", h[t.col("same_as")]);
    try testing.expectEqualStrings("shape", h[t.col("related")]);
    try testing.expectEqualStrings("resolved", h[t.col("compiler")]);
    try testing.expectEqualStrings("std.mem", h[t.col("module")]);

    const x = try rowOf(t, "std.mem.Secret.x"); // a private parent: still a row
    try testing.expectEqualStrings("u8", x[t.col("zig_reports")]);
    try testing.expectEqualStrings("primitive", x[t.col("related")]);
    try testing.expectEqualStrings("", x[t.col("same_as")]);

    const cp = try rowOf(t, "std.mem.copy");
    try testing.expectEqualStrings("dest: Where they go. ¶ src: Where from.", cp[t.col("paramdoc")]);

    try testing.expectEqualStrings("resolved", (try rowOf(t, "std.posix.SO.REUSEADDR"))[t.col("kind")]);
    try testing.expectEqualStrings("std", (try rowOf(t, "std.ArrayList"))[t.col("module")]); // not a module
    try testing.expectEqualStrings("std.Deque", (try rowOf(t, "std.Deque().push"))[t.col("module")]); // a factory is

    // pages: README, std, then the public modules in source order
    var names: std.ArrayList([]const u8) = .empty;
    for (sheet.pages) |p| try names.append(a, p.name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "README.md", "std.md", "std.mem.md", "std.fs.md", "std.Deque.md" }), names.items);
    const mem_page = sheet.pages[2].body;
    try testing.expect(std.mem.find(u8, mem_page, "### `std.mem.copy` · fn") != null);
    try testing.expect(std.mem.find(u8, mem_page, "- `dest`: Where they go.") != null);
    try testing.expect(std.mem.find(u8, mem_page, "Secret") == null); // private: table only
    try testing.expect(std.mem.find(u8, sheet.pages[1].body, "std.ArrayList") != null);
}
