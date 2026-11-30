// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The autodoc witness: checks the live map (data/std/) against Zig's own autodoc extractor
//! and an independent source lister, neither of which shares code with zephem.
//!
//!     zig build autodoc-witness -- <out-dir>      (ZIG=<zig binary> to pick the compiler)
//!
//! Outputs in <out-dir>:
//!   mapcheck.tsv    every map decl path looked up with autodoc's own Decl.find
//!   reachcheck.tsv  every decl autodoc's UI reaches, matched to a map node by file:line
//!   src.tsv         every member decl of every container in the source (srcdecls.zig)
//!   all.tsv reach.tsv find.tsv map.tsv  the raw inputs to the two classifiers
//!
//! Walk.zig and Decl.zig are copied from the compiler's lib/docs/wasm at run time (not
//! vendored) and patched twice: the wasm allocator becomes page_allocator, and a bare
//! `return;` in Decl.zig, which autodoc reads as `.node` and panics on in safe builds, is read
//! as `.opt_node.unwrap()`.
//!
//! This file is the driver and the two classifiers; autodoc_dump.zig and srcdecls.zig beside
//! it are the programs it builds and runs. Run it from the repository root.

const std = @import("std");

const here = "tools/autodoc-witness";
const extracted = "data/std/extracted";

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn readFile(io: std.Io, arena: std.mem.Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 30)) catch |e| fail("{s}: {t}", .{ path, e });
}

fn writeFile(io: std.Io, path: []const u8, data: []const u8) void {
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch |e| fail("{s}: {t}", .{ path, e });
}

/// The fields of one tab-separated line; missing ones read as "".
fn fields(comptime n: usize, line: []const u8) [n][]const u8 {
    var f: [n][]const u8 = @splat("");
    var it = std.mem.splitScalar(u8, line, '\t');
    for (&f) |*field| field.* = it.next() orelse break;
    return f;
}

/// Runs a program to its end; its exit code, 255 when it ended any other way.
fn run(io: std.Io, argv: []const []const u8, cwd: ?[]const u8, stdout: std.process.SpawnOptions.StdIo) u8 {
    var child = std.process.spawn(io, .{ .argv = argv, .cwd = if (cwd) |d| .{ .path = d } else .inherit, .stdout = stdout }) catch |e| fail("{s}: {t}", .{ argv[0], e });
    return switch (child.wait(io) catch |e| fail("{s}: {t}", .{ argv[0], e })) {
        .exited => |code| code,
        else => 255,
    };
}

/// The compiler's lib directory, from `zig env` (the line `.lib_dir = "..."`).
fn libDir(io: std.Io, arena: std.mem.Allocator, zig: []const u8, out_dir: []const u8) ![]const u8 {
    const path = try arena.print("{s}/zig-env.txt", .{out_dir});
    {
        const file = std.Io.Dir.cwd().createFile(io, path, .{}) catch |e| fail("{s}: {t}", .{ path, e });
        defer file.close(io);
        if (run(io, &.{ zig, "env" }, null, .{ .file = file }) != 0) fail("`{s} env` failed", .{zig});
    }
    const text = readFile(io, arena, path);
    std.Io.Dir.cwd().deleteFile(io, path) catch {}; // zsnag:ok a leftover file is harmless
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, ".lib_dir =") == null) continue;
        const open = std.mem.findScalar(u8, line, '"') orelse continue;
        const close = std.mem.findScalarPos(u8, line, open + 1, '"') orelse continue;
        return line[open + 1 .. close];
    }
    fail("no .lib_dir in `{s} env`", .{zig});
}

/// map.tsv: path kind name vis file:line, from the live map (nodes.tsv, with each node's `loc`
/// attribute from attrs.tsv, "-" when it has none). Also the decl paths (not fields or tags).
fn buildMap(arena: std.mem.Allocator, attrs: []const u8, nodes: []const u8, map: *std.ArrayList(u8), decl_paths: *std.ArrayList(u8)) !void {
    var loc: std.array_hash_map.String([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, attrs, "\n"), '\n');
    while (lines.next()) |line| {
        const f = fields(3, line);
        if (std.mem.eql(u8, f[1], "loc")) try loc.put(arena, f[0], f[2]);
    }
    lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, nodes, "\n"), '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        const f = fields(4, line);
        try map.print(arena, "{s}\t{s}\t{s}\t{s}\t{s}\n", .{ f[0], f[1], f[2], f[3], loc.get(f[0]) orelse "-" });
        if (!std.mem.eql(u8, f[1], "field") and !std.mem.eql(u8, f[1], "tag")) try decl_paths.print(arena, "{s}\n", .{f[0]});
    }
}

/// True when `p` has `.[`, then anything but `]`, then `]` (a generic's variant).
fn isVariant(p: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, p, at, ".[")) |i| : (at = i + 1) {
        if (std.mem.findScalarPos(u8, p, i + 2, ']') != null) return true;
    }
    return false;
}

/// True when `p` has `.@"`, then anything but `"`, ending in `.zig"` (a file's own node).
fn isFileNode(p: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, p, at, ".@\"")) |i| : (at = i + 1) {
        const close = std.mem.findScalarPos(u8, p, i + 3, '"') orelse continue;
        if (std.mem.endsWith(u8, p[i + 3 .. close], ".zig")) return true;
    }
    return false;
}

/// A number as awk reads the start of a string: its leading digits, 0 when there are none.
fn leadingNumber(s: []const u8) i64 {
    var end: usize = 0;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    return std.fmt.parseInt(i64, s[0..end], 10) catch 0;
}

const MapNode = struct { kind: []const u8 = "", vis: []const u8 = "", loc: []const u8 = "" };

/// mapcheck.tsv: for every path autodoc was asked to find (find.tsv), what the map says of it
/// (kind, visibility, whether every ancestor is public), its shape, and how autodoc's answer
/// compares with the map's location.
fn classifyMap(arena: std.mem.Allocator, map: []const u8, find: []const u8, out: *std.ArrayList(u8)) !void {
    var nodes: std.array_hash_map.String(MapNode) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, map, "\n"), '\n');
    while (lines.next()) |line| {
        const f = fields(5, line);
        try nodes.put(arena, f[0], .{ .kind = f[1], .vis = f[3], .loc = f[4] });
    }
    lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, find, "\n"), '\n');
    while (lines.next()) |line| {
        const f = fields(7, line);
        const p = f[0];
        const shape = if (isVariant(p)) "variant" else if (isFileNode(p)) "filenode" else "plain";
        // A path the map does not have counts from here on as a known, non-public node: later
        // rows see it among their ancestors (the classifier always worked this way).
        const gop = try nodes.getOrPut(arena, p);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const node = gop.value_ptr.*;
        var all_public = std.mem.eql(u8, node.vis, "pub");
        var q = p;
        while (all_public) {
            const dot = std.mem.findScalarLast(u8, q, '.') orelse break;
            q = q[0..dot];
            if (nodes.get(q)) |ancestor| {
                if (!std.mem.eql(u8, ancestor.vis, "pub")) all_public = false;
            }
        }
        const result = if (std.mem.eql(u8, f[1], "-"))
            "unresolved"
        else if (std.mem.eql(u8, f[2], node.loc))
            "same_loc"
        else if (std.mem.eql(u8, f[5], node.loc))
            "alias_target_loc"
        else blk: {
            // The same file, the map's line up to 12 below autodoc's, on a `()` path: the map
            // points at what a type function returns, autodoc at the function.
            var theirs = std.mem.splitScalar(u8, f[2], ':');
            var ours = std.mem.splitScalar(u8, node.loc, ':');
            const same_file = std.mem.eql(u8, theirs.first(), ours.first());
            const gap = leadingNumber(ours.next() orelse "") - leadingNumber(theirs.next() orelse "");
            break :blk if (same_file and gap >= 0 and gap <= 12 and std.mem.endsWith(u8, p, "()")) "factory_ret_loc" else "diff_loc";
        };
        try out.print(arena, "{s}\t{s}\t{s}\t{d}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{ p, node.kind, node.vis, @intFromBool(all_public), shape, result, node.loc, f[2], f[3], f[4], f[5], f[6] });
    }
}

/// reachcheck.tsv: for every decl autodoc's UI reaches (reach.tsv), the map node at the same
/// file:line (or at the line of what it aliases): `exact` when one has the same path once
/// `()` is dropped, `other_path` when the map knows that place under other paths, `missing`
/// when it has nothing there.
fn classifyReach(arena: std.mem.Allocator, all: []const u8, map: []const u8, reach: []const u8, out: *std.ArrayList(u8)) !void {
    var alias_loc: std.array_hash_map.String([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, all, "\n"), '\n');
    while (lines.next()) |line| {
        const f = fields(9, line);
        try alias_loc.put(arena, f[0], try arena.print("{s}:{s}", .{ f[7], f[8] }));
    }
    // The map's decl paths at each file:line, in map order.
    var at: std.array_hash_map.String(std.ArrayList([]const u8)) = .empty;
    lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, map, "\n"), '\n');
    while (lines.next()) |line| {
        const f = fields(5, line);
        if (std.mem.eql(u8, f[1], "field") or std.mem.eql(u8, f[1], "tag")) continue;
        const gop = try at.getOrPut(arena, f[4]);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, f[0]);
    }
    lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, reach, "\n"), '\n');
    while (lines.next()) |line| {
        const f = fields(7, line);
        const nav = f[0];
        const loc = f[5];
        const target = if (std.mem.eql(u8, f[6], "-")) loc else alias_loc.get(f[6]) orelse "";
        var candidates: std.ArrayList([]const u8) = .empty;
        if (at.get(loc)) |l| try candidates.appendSlice(arena, l.items);
        if (!std.mem.eql(u8, target, loc)) {
            if (at.get(target)) |l| try candidates.appendSlice(arena, l.items);
        }
        var result: []const u8 = "missing";
        var found: []const u8 = "";
        for (candidates.items) |path| {
            const plain = try std.mem.replaceOwned(u8, arena, path, "()", "");
            if (!std.mem.eql(u8, plain, nav)) continue;
            result = "exact";
            found = path;
            break;
        }
        if (std.mem.eql(u8, result, "missing") and candidates.items.len != 0) {
            result = "other_path";
            found = try std.mem.join(arena, " | ", candidates.items);
        }
        try out.print(arena, "{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{ nav, f[2], f[3], f[4], loc, target, result, found });
    }
}

const Count = struct { label: []const u8, n: usize };

/// How often each label occurs, most frequent first (ties: label, descending).
fn tally(arena: std.mem.Allocator, labels: []const []const u8) ![]Count {
    var counts: std.array_hash_map.String(usize) = .empty;
    for (labels) |l| {
        const gop = try counts.getOrPut(arena, l);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    const list = try arena.alloc(Count, counts.count());
    for (list, counts.keys(), counts.values()) |*c, k, v| c.* = .{ .label = k, .n = v };
    std.mem.sort(Count, list, {}, struct {
        fn f(_: void, a: Count, b: Count) bool {
            return if (a.n != b.n) a.n > b.n else std.mem.order(u8, a.label, b.label) == .gt;
        }
    }.f);
    return list;
}

fn printTally(arena: std.mem.Allocator, out: *std.Io.Writer, title: []const u8, labels: []const []const u8) !void {
    try out.print("{s}\n", .{title});
    for (try tally(arena, labels)) |c| try out.print("{d:>7} {s}\n", .{ c.n, c.label });
}

/// Every occurrence of `from` in the file becomes `to`; the file must then contain `to`.
fn patch(io: std.Io, arena: std.mem.Allocator, path: []const u8, from: []const u8, to: []const u8, must_apply: bool) !void {
    const text = try std.mem.replaceOwned(u8, arena, readFile(io, arena, path), from, to);
    if (must_apply and std.mem.find(u8, text, to) == null) fail("a patch did not apply to {s}: no `{s}` to replace", .{ path, from });
    writeFile(io, path, text);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) {
        std.debug.print("usage: zig build autodoc-witness -- <out-dir>\n", .{});
        std.process.exit(2);
    }
    const out_dir = argv[1];
    const zig = init.environ_map.get("ZIG") orelse "zig";
    std.Io.Dir.cwd().createDirPath(io, out_dir) catch |e| fail("{s}: {t}", .{ out_dir, e });
    const lib = try libDir(io, arena, zig, out_dir);
    const wasm = try arena.print("{s}/docs/wasm", .{lib});
    std.Io.Dir.cwd().access(io, wasm, .{}) catch fail("no autodoc sources under {s}", .{wasm});

    // The two programs, and autodoc's own sources next to them.
    inline for (.{ "autodoc_dump.zig", "srcdecls.zig" }) |name| writeFile(io, try arena.print("{s}/{s}", .{ out_dir, name }), readFile(io, arena, here ++ "/" ++ name));
    inline for (.{ "Walk.zig", "Decl.zig" }) |name| {
        const copy = try arena.print("{s}/{s}", .{ out_dir, name });
        writeFile(io, copy, readFile(io, arena, try arena.print("{s}/{s}", .{ wasm, name })));
        try patch(io, arena, copy, "const gpa = std.heap.wasm_allocator;", "const gpa = std.heap.page_allocator;", std.mem.eql(u8, name, "Walk.zig"));
    }
    try patch(io, arena, try arena.print("{s}/Decl.zig", .{out_dir}), "return ast.nodeData(stmt).node;", "return ast.nodeData(stmt).opt_node.unwrap();", true);
    inline for (.{ "autodoc_dump", "srcdecls" }) |name| {
        if (run(io, &.{ zig, "build-exe", "-OReleaseSafe", name ++ ".zig", "-femit-bin=" ++ name }, out_dir, .inherit) != 0) fail("building {s} failed", .{name});
    }

    var map: std.ArrayList(u8) = .empty;
    var decl_paths: std.ArrayList(u8) = .empty;
    try buildMap(arena, readFile(io, arena, extracted ++ "/attrs.tsv"), readFile(io, arena, extracted ++ "/nodes.tsv"), &map, &decl_paths);
    writeFile(io, try arena.print("{s}/map.tsv", .{out_dir}), map.items);
    writeFile(io, try arena.print("{s}/map_decl_paths.txt", .{out_dir}), decl_paths.items);

    const std_dir = try arena.print("{s}/std", .{lib});
    // Its warnings (decls it cannot walk) are expected; its exit code is not checked, as before.
    _ = run(io, &.{ "./autodoc_dump", std_dir, "all.tsv", "reach.tsv", "map_decl_paths.txt", "find.tsv" }, out_dir, .inherit);
    {
        const src_path = try arena.print("{s}/src.tsv", .{out_dir});
        const src = std.Io.Dir.cwd().createFile(io, src_path, .{}) catch |e| fail("{s}: {t}", .{ src_path, e });
        defer src.close(io);
        if (run(io, &.{ "./srcdecls", std_dir }, out_dir, .{ .file = src }) != 0) fail("srcdecls failed", .{});
    }

    var mapcheck: std.ArrayList(u8) = .empty;
    try classifyMap(arena, map.items, readFile(io, arena, try arena.print("{s}/find.tsv", .{out_dir})), &mapcheck);
    writeFile(io, try arena.print("{s}/mapcheck.tsv", .{out_dir}), mapcheck.items);
    var reachcheck: std.ArrayList(u8) = .empty;
    try classifyReach(arena, readFile(io, arena, try arena.print("{s}/all.tsv", .{out_dir})), map.items, readFile(io, arena, try arena.print("{s}/reach.tsv", .{out_dir})), &reachcheck);
    writeFile(io, try arena.print("{s}/reachcheck.tsv", .{out_dir}), reachcheck.items);

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;
    var labels: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, mapcheck.items, '\n');
    while (lines.next()) |line| {
        const f = fields(6, line);
        try labels.append(arena, try arena.print("{s} {s} {s}", .{ f[4], if (std.mem.eql(u8, f[3], "1")) "pubchain" else "privchain", f[5] }));
    }
    try printTally(arena, out, "mapcheck (shape, ancestry, result):", labels.items);
    labels.clearRetainingCapacity();
    lines = std.mem.tokenizeScalar(u8, reachcheck.items, '\n');
    while (lines.next()) |line| try labels.append(arena, fields(7, line)[6]);
    try printTally(arena, out, "reachcheck (result):", labels.items);
    try out.flush();
}

test "witness: shapes of a path" {
    try std.testing.expect(isVariant("std.ArrayList.[u8].append"));
    try std.testing.expect(!isVariant("std.mem.[oops"));
    try std.testing.expect(isFileNode("std.@\"Io.zig\".Reader"));
    try std.testing.expect(!isFileNode("std.@\"quoted name\".x"));
    try std.testing.expectEqual(@as(i64, 42), leadingNumber("42"));
    try std.testing.expectEqual(@as(i64, 0), leadingNumber(""));
}

test "witness: mapcheck results, and ancestry through a path the map lacks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const map = "std\tns\tstd\tpub\tstd.zig:1\n" ++ "std.a\tfn\ta\tpub\ta.zig:10\n" ++ "std.priv\tns\tpriv\tpriv\tp.zig:1\n" ++ "std.priv.b\tfn\tb\tpub\tp.zig:5\n" ++ "std.F()\tfn\tF\tpub\tf.zig:20\n" ++ "std.gone.c\tfn\tc\tpub\tg.zig:3\n";
    const find = "std.a\tx\ta.zig:10\t-\t-\t-\t-\n" ++ // same place
        "std.priv.b\tx\tp.zig:5\t-\t-\t-\t-\n" ++ // a private ancestor
        "std.F()\tx\tf.zig:12\t-\t-\t-\t-\n" ++ // the function, 8 lines above what it returns
        "std.a\t-\t-\t-\t-\t-\t-\n" ++ // autodoc could not resolve it
        "std.gone\tx\tz.zig:1\t-\t-\t-\t-\n" ++ // not in the map
        "std.gone.c\tx\tg.zig:3\t-\t-\t-\t-\n"; // its parent was just seen and is not public
    var out: std.ArrayList(u8) = .empty;
    try classifyMap(arena, map, find, &out);
    var lines = std.mem.tokenizeScalar(u8, out.items, '\n');
    const want = [_][2][]const u8{ .{ "1", "same_loc" }, .{ "0", "same_loc" }, .{ "1", "factory_ret_loc" }, .{ "1", "unresolved" }, .{ "0", "diff_loc" }, .{ "0", "same_loc" } };
    for (want) |w| {
        const f = fields(6, lines.next().?);
        try std.testing.expectEqualStrings(w[0], f[3]);
        try std.testing.expectEqualStrings(w[1], f[5]);
    }
}

test "witness: reachcheck finds the map node by place, also through an alias" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = "42\t-\t-\t-\t-\t-\t-\tt.zig\t7\n";
    const map = "std.T()\tfn\tT\tpub\tt.zig:7\n" ++ "std.other\tconst\tother\tpub\to.zig:1\n" ++ "std.S.f\tfield\tf\tpub\to.zig:1\n";
    const reach = "std.T\t-\tk\tv\tp\ta.zig:1\t42\n" ++ // an alias of the decl at t.zig:7
        "std.renamed\t-\tk\tv\tp\to.zig:1\t-\n" ++ // the map has that place under another path
        "std.nothing\t-\tk\tv\tp\tn.zig:9\t-\n";
    var out: std.ArrayList(u8) = .empty;
    try classifyReach(arena, all, map, reach, &out);
    var lines = std.mem.tokenizeScalar(u8, out.items, '\n');
    try std.testing.expectEqualStrings("exact", fields(7, lines.next().?)[6]);
    const other = fields(8, lines.next().?);
    try std.testing.expectEqualStrings("other_path", other[6]);
    try std.testing.expectEqualStrings("std.other", other[7]);
    try std.testing.expectEqualStrings("missing", fields(7, lines.next().?)[6]);
}
