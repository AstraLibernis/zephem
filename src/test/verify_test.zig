// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The map's self-checks on a small valid map, then on damaged copies of it (B8): each damage
//! must be caught by the check written for it (B4, B6, B1 part B), and the index builder must
//! return an error, not panic (B5).

const std = @import("std");
const testing = std.testing;
const z = @import("zephem");
const Ctx = z.ctx.Ctx;

/// A valid map: r { a { x, f }, b { y } }, its index, attrs, edges, and a depth overlay.
const Files = struct {
    nodes: []const u8 =
        "path\tkind\tname\tvis\n" ++
        "r\tns\tr\tpub\n" ++
        "r.a\tstruct\ta\tpub\n" ++
        "r.a.x\tfn\tx\tpub\n" ++
        "r.a.f\tfield\tf\tpub\n" ++
        "r.b\tns\tb\tpub\n" ++
        "r.b.y\tconst\ty\tpub\n",
    index: []const u8 =
        "path\tline\tspan\tdepth\tkind\tn_children\n" ++
        "r\t2\t6\t0\tns\t2\n" ++
        "r.a\t3\t3\t1\tstruct\t2\n" ++
        "r.b\t6\t2\t1\tns\t1\n",
    attrs: []const u8 =
        "path\tattr\tvalue\n" ++
        "r.a.x\tsig\tfn x() void\n" ++
        "r.a.x\tloc\tf.zig:3\n" ++
        "r.a.x\texample\ttest x {}\n" ++
        "r.a.x\texample\ttest x again {}\n" ++
        "r.a.f\ttype\tu8\n" ++
        "r.b.y\tvalue\t1\n",
    edges: []const u8 =
        "src\ttype\ttarget\tscope\n" ++
        "r.b.y\talias\tr.a\tcross\n" ++
        "r.a.x\thas_type\tvoid\tprimitive\n",
    status: []const u8 =
        "path\tstatus\tn_rows\n" ++
        "r\tresolved\t2\n" ++
        "r.a\tresolved\t2\n" ++
        "r.b\tresolved\t0\n",
    resolved: []const u8 =
        "path\tkind\tdetail\n" ++
        "r.a\ttype\tr.a\n" ++
        "r.b\ttype\tr.b\n" ++
        "r.a.x\tfn\tfn () void\n" ++
        "r.a.f\tfield\tu8\n",
    poison: []const u8 = "path\treason\n",
};

const Map = struct { a: std.mem.Allocator, c: Ctx, dir: []const u8 };

fn writeMap(m: Map, tmp: std.testing.TmpDir, f: Files) !void {
    const io = testing.io;
    try tmp.dir.createDirPath(io, "map/extracted");
    try tmp.dir.createDirPath(io, "map/derived");
    const put = [_][2][]const u8{
        .{ "map/extracted/nodes.tsv", f.nodes },       .{ "map/derived/index.tsv", f.index },
        .{ "map/extracted/attrs.tsv", f.attrs },       .{ "map/extracted/edges.tsv", f.edges },
        .{ "map/extracted/status.tsv", f.status },     .{ "map/extracted/resolved.tsv", f.resolved },
        .{ "map/extracted/poison.tsv", f.poison },
    };
    for (put) |p| try tmp.dir.writeFile(io, .{ .sub_path = p[0], .data = p[1] });
    _ = m;
}

fn setup(ar: *std.heap.ArenaAllocator, tmp: std.testing.TmpDir, env: *std.process.Environ.Map) !Map {
    const a = ar.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    return .{ .a = a, .c = .{ .a = a, .io = testing.io, .env = env }, .dir = try std.Io.Dir.path.join(a, &.{ base, "map" }) };
}

/// Run the std checks on `f`; return the report and whether it passed.
fn checkStd(f: Files) !struct { ok: bool, report: []const u8, ar: std.heap.ArenaAllocator } {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer ar.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(ar.allocator());
    const m = try setup(&ar, tmp, &env);
    try writeMap(m, tmp, f);
    var out: std.Io.Writer.Allocating = .init(m.a);
    const ok = try z.verify_std.runTo(m.c, m.dir, false, &out.writer);
    return .{ .ok = ok, .report = out.written(), .ar = ar };
}

fn expectCaught(f: Files, line: []const u8) !void {
    var r = try checkStd(f);
    defer r.ar.deinit();
    if (r.ok or std.mem.find(u8, r.report, line) == null) {
        std.debug.print("expected a failure naming \"{s}\"; report:\n{s}\n", .{ line, r.report });
        return error.TestDamageNotCaught;
    }
}

test "the valid map passes every std check" {
    var r = try checkStd(.{});
    defer r.ar.deinit();
    if (!r.ok) std.debug.print("{s}\n", .{r.report});
    try testing.expect(r.ok);
    try testing.expect(std.mem.find(u8, r.report, "✗") == null);
}

test "a repeated node path is caught (B4)" {
    try expectCaught(.{ .nodes = "path\tkind\tname\tvis\nr\tns\tr\tpub\nr.a\tstruct\ta\tpub\nr.a.x\tfn\tx\tpub\nr.a.x\tfn\tx\tpub\nr.b\tns\tb\tpub\n" }, "repeat a path");
}

test "a single-valued attr given twice is caught; a second example is not (B4)" {
    try expectCaught(.{ .attrs = "path\tattr\tvalue\nr.a.x\tsig\tfn x() void\nr.a.x\tsig\tfn x() u8\n" }, "given twice");
}

test "an unknown edge type or scope is caught (B4)" {
    try expectCaught(.{ .edges = "src\ttype\ttarget\tscope\nr.b.y\taliass\tr.a\tcross\n" }, "unknown type or scope");
    try expectCaught(.{ .edges = "src\ttype\ttarget\tscope\nr.b.y\talias\tr.a\tnearby\n" }, "unknown type or scope");
}

test "an unreadable index number fails instead of reading as 0 (B6)" {
    try expectCaught(.{ .index = "path\tline\tspan\tdepth\tkind\tn_children\nr\t2\t6\t0\tns\t2\nr.a\t3\tx\t1\tstruct\t2\nr.b\t6\t2\t1\tns\t1\n" }, "unreadable line or span");
}

test "an index block that is not its container's subtree is caught (B1 part B, B3)" {
    // r.b's block starts one row early, on r.a.f: the right size, the wrong rows
    try expectCaught(.{ .index = "path\tline\tspan\tdepth\tkind\tn_children\nr\t2\t6\t0\tns\t2\nr.a\t3\t3\t1\tstruct\t2\nr.b\t5\t2\t1\tns\t1\n" }, "not exactly their container's subtree");
}

test "the index builder returns errors, never panics (B5)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const in = try std.Io.Dir.path.join(a, &.{ base, "nodes.tsv" });
    const out = try std.Io.Dir.path.join(a, &.{ base, "index.tsv" });

    try tmp.dir.writeFile(io, .{ .sub_path = "nodes.tsv", .data = "path\tkind\tname\tvis\n" });
    try testing.expectError(error.NoNodes, z.derive_index.run(a, io, in, out));

    // r.a.x written after r.b's block opened: its parent's block has closed
    try tmp.dir.writeFile(io, .{ .sub_path = "nodes.tsv", .data = "path\tkind\tname\tvis\nr\tns\tr\tpub\nr.a\tstruct\ta\tpub\nr.b\tns\tb\tpub\nr.a.x\tfn\tx\tpub\n" });
    try testing.expectError(error.SubtreeNotContiguous, z.derive_index.run(a, io, in, out));

    try tmp.dir.writeFile(io, .{ .sub_path = "nodes.tsv", .data = (Files{}).nodes });
    const st = try z.derive_index.run(a, io, in, out);
    try testing.expectEqual(@as(usize, 3), st.containers);
    try testing.expectEqualStrings((Files{}).index, try tmp.dir.readFileAlloc(io, "index.tsv", a, .unlimited));
}

test "the depth checks pass the valid overlay and catch an unreadable n_rows (B6, B8)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(ar.allocator());
    const m = try setup(&ar, tmp, &env);
    const index = try std.Io.Dir.path.join(m.a, &.{ m.dir, "derived", "index.tsv" });

    try writeMap(m, tmp, .{});
    var good: std.Io.Writer.Allocating = .init(m.a);
    const ok = try z.verify_depth.runTo(m.c, m.dir, m.dir, index, true, &good.writer);
    if (!ok) std.debug.print("{s}\n", .{good.written()});
    try testing.expect(ok);

    try writeMap(m, tmp, .{ .status = "path\tstatus\tn_rows\nr\tresolved\t2\nr.a\tresolved\ttwo\nr.b\tresolved\t0\n" });
    var bad: std.Io.Writer.Allocating = .init(m.a);
    try testing.expect(!try z.verify_depth.runTo(m.c, m.dir, m.dir, index, true, &bad.writer));
    try testing.expect(std.mem.find(u8, bad.written(), "unreadable n_rows") != null);
}
