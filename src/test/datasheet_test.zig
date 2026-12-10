// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The datasheet on a tiny map: the usable commands only (public, reachable), each a pointer
//! into the source with Zig's own signature and first doc sentence; statuses from the compiler;
//! modules, kinds and counts found in the map, nothing hard-coded.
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

fn file(sheet: zephem.datasheet.Sheet, name: []const u8) ![]const u8 {
    for (sheet.files) |f| if (std.mem.eql(u8, f.name, name)) return f.body;
    std.debug.print("no file: {s}\n", .{name});
    return error.TestExpectedFile;
}

fn expectLine(body: []const u8, line: []const u8) !void {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, line)) return;
    std.debug.print("missing line: {s}\n", .{line});
    return error.TestExpectedLine;
}

test "datasheet: usable commands as pointers, statuses, and nothing hard-coded" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "extracted");
    try put(&tmp, "PINNED", "zig 9.9.9\ntarget x\n");
    try put(&tmp, "extracted/nodes.tsv",
        \\path|kind|name|vis
        \\std|ns|std|pub
        \\std.mem|ns|mem|pub
        \\std.mem.copy|fn|copy|pub
        \\std.mem.old|fn|old|pub
        \\std.mem.Secret|struct|Secret|priv
        \\std.mem.Secret.x|field|x|pub
        \\std.mem.Mode|enum|Mode|pub
        \\std.mem.Mode.fast|tag|fast|pub
        \\std.os|ns|os|pub
        \\std.os.thing|const|thing|pub
        \\std.Deque|fn|Deque|pub
        \\std.Deque()|struct|Deque|pub
        \\std.Deque().push|fn|push|pub
        \\std.List|alias|List|pub
        \\
    );
    try put(&tmp, "extracted/attrs.tsv",
        \\path|attr|value
        \\std.mem|doc|Memory helpers. Lots of them.
        \\std.mem.copy|sig|fn copy(dest: []u8, src: []const u8) void
        \\std.mem.copy|doc|Copy bytes. They must not overlap.
        \\std.mem.copy|loc|mem.zig:3
        \\std.mem.old|doc|Deprecated: use copy.
        \\
    );
    try put(&tmp, "extracted/edges.tsv",
        \\src|type|target|scope
        \\std.List|alias|std.Deque|local
        \\
    );
    try put(&tmp, "extracted/resolved.tsv",
        \\path|kind|detail
        \\std.mem.copy|fn|fn ([]u8, []const u8) void
        \\std.posix.SO.REUSEADDR|const_int|4
        \\
    );
    try put(&tmp, "extracted/status.tsv",
        \\path|status|n_rows
        \\std.mem|resolved|3
        \\std.os|poison|0
        \\
    );
    try put(&tmp, "extracted/builtins.tsv",
        \\name|params|sig|doc|example
        \\@intCast|1|@intCast(int: anytype) anytype|Converts an integer. More text.|
        \\
    );
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const c: Ctx = .{ .a = a, .io = io, .env = &env };

    const sheet = try zephem.datasheet.build(c, dir);
    try testing.expectEqual(@as(usize, 12), sheet.commands); // 11 usable declarations (modules included) + 1 compiler-only path

    // the files: README, OVERVIEW, builtins, then a file per module found, in source order
    var names: std.ArrayList([]const u8) = .empty;
    for (sheet.files) |f| try names.append(a, f.name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "README.md", "OVERVIEW.md", "builtins.tsv", "std.tsv", "std.mem.tsv", "std.os.tsv", "std.Deque.tsv" }), names.items);

    const mem = try file(sheet, "std.mem.tsv");
    try expectLine(mem, "std.mem.copy\tfn\tfn copy(dest: []u8, src: []const u8) void\tmem.zig:3\tverified\tCopy bytes.");
    try expectLine(mem, "std.mem.old\tfn\t\t\tdeprecated\tDeprecated: use copy.");
    try expectLine(mem, "std.mem.Mode.fast\ttag\t\t\tcompiles here\t"); // its module compiled
    try testing.expect(std.mem.find(u8, mem, "Secret") == null); // private: not usable
    try expectLine(try file(sheet, "std.os.tsv"), "std.os.thing\tconst\t\t\tfails here\t");
    try expectLine(try file(sheet, "std.tsv"), "std.List\talias\t= std.Deque\t\tunchecked here\t");
    try expectLine(try file(sheet, "std.tsv"), "std.posix.SO.REUSEADDR\tresolved\t4\t\tverified\t");
    try expectLine(try file(sheet, "std.Deque.tsv"), "std.Deque().push\tfn\t\t\tunchecked here\t");
    try expectLine(try file(sheet, "builtins.tsv"), "@intCast\tbuiltin\t@intCast(int: anytype) anytype\tlangref\tbuiltin\tConverts an integer.");

    // counts, version and kinds come from the map
    const readme = try file(sheet, "README.md");
    try testing.expect(std.mem.find(u8, readme, "Zig 9.9.9") != null);
    try testing.expect(std.mem.find(u8, readme, "(12 commands)") != null);
    try testing.expect(std.mem.find(u8, readme, "| `tag` | 1 |") != null);
    // std.mem: 2 fns, 2 types (the module itself and Mode), 1 enum value
    try expectLine(try file(sheet, "OVERVIEW.md"), "| `std.mem` | Memory helpers. | 2 | 2 | 0 | 1 | 0 |");
}
