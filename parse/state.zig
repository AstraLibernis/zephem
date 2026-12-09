// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/state.zig — the walk's working state `W` (the writers and every lookup table the
//! phases share), where each file's top-level declaration lives (`homeOf`), and source locations.

const std = @import("std");
const Ast = std.zig.Ast;
const text = @import("text.zig");
// zsnag:allow R011 — compiled by every supported Zig (see compat.zig); it keeps std names that exist in all of them, even where the newest deprecates them.

const parent = text.parent;
const segmentsOf = text.segmentsOf;

const Edge = struct { src: []const u8, etype: []const u8, target: []const u8 };

pub const MAX_DEPTH: u32 = 24;

pub const W = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    nodes: *std.Io.Writer,
    attrs: *std.Io.Writer, // path · attr · value — the node's own facts (doc / sig / value)
    node_set: std.StringHashMap(void), // every emitted path — the resolution target set
    imports: std.StringHashMap([]const u8), // modref node path → module path (`std`, `std.os.uefi`), for NON-followed imports only
    visited: std.StringHashMap(void), // abs file paths already expanded (walk each file once)
    aliases: std.StringHashMap([]const u8), // alias-node path → its RHS target text (for chasing)
    instances: std.StringHashMap([]const u8), // const built by a call → the callee as written (`StringHashMap`)
    forwards: std.StringHashMap([]const u8), // forwarding factory fn → the call it returns (`SipHash(u128, c, d)`)
    generics: std.StringHashMap(void), // "<factory()path>#<paramname>" — comptime type params in scope
    root_dir: []const u8, // std root dir, for machine-independent relative loc paths
    root_name: []const u8, // the root module's name (`std`): an import of it points back into the tree
    ast_cache: std.StringHashMap(*Ast), // abs file path → parsed Ast — parse each file once per build
    line_cache: std.StringHashMap([]usize), // rel file → sorted newline offsets (fast line lookup)
    edges: std.ArrayList(Edge), // raw edges, resolved in phase 2
    // A file reached only through `@import("f.zig").Sel`: Sel lives at its re-export path, the
    // rest of the file under a private node for the file, and names inside Sel resolve there.
    deferred: std.ArrayList(Deferred), // re-exported files to settle after the walk
    file_home: std.StringHashMap([]const u8), // abs file path → the node its declarations live under
    lexical: std.StringHashMap([]const u8), // node path → the scope its names resolve in, when that is not its parent
    lexical_names: std.StringHashMap([]const u8), // `<file node>.Sel` → Sel's re-export path (where its tests belong)
    nsrefs: std.ArrayList([2][]const u8), // (nsref path, abs file): linked to the file's home after the walk
    selected: std.StringHashMap([]const u8), // "rel\x00Name" → that file's top-level Name's one home (see `homeOf`)
    best: std.StringHashMap(Home), // "rel\x00Name" → the best placement this pass met (see `homeOf`)
    private_nodes: std.StringHashMap(void), // every path emitted with vis `priv` (see `Home.private`)

    pub fn node(w: *W, path: []const u8, kind: []const u8, name: []const u8, vis: []const u8) !void {
        try w.nodes.print("{s}\t{s}\t{s}\t{s}\n", .{ path, kind, name, vis });
        try w.node_set.put(path, {});
        if (std.mem.eql(u8, vis, "priv")) try w.private_nodes.put(path, {});
    }
    pub fn edge(w: *W, src: []const u8, etype: []const u8, target: []const u8) !void {
        try w.edges.append(w.arena, .{ .src = src, .etype = etype, .target = target });
    }
    pub fn attr(w: *W, path: []const u8, name: []const u8, value: []const u8) !void {
        if (value.len == 0) return; // sparse: only documented decls, real sigs, valued fields
        try w.attrs.print("{s}\t{s}\t{s}\n", .{ path, name, value });
    }
};

const Deferred = struct { sel_path: []const u8, abs: []const u8, sel: []const u8, owner: []const u8, depth: u32 };

/// A place the walk put a file's top-level declaration: whole-file (`x.Name`) or selected
/// (`X = @import("f.zig").Name`; `renamed` when X is not Name). `private` when the placement or
/// any node above it is private (`const variants = @import("ascon.zig")`, a `@"f.zig"` file node):
/// no code outside can write that name.
pub const Home = struct { path: []const u8, private: bool, renamed: bool, segments: usize };

/// The order of homes: a public path before a private one; the declaration's own name before a
/// rename (`std.crypto.ecc.Curve25519` over `std.crypto.dh.X25519.Curve`, both
/// `@import("curve25519.zig").Curve25519`); then the shorter path. Neither autodoc nor the
/// compiler ranks re-exports; both name a declaration after where it is defined, and of the
/// writable names this is the closest to that.
fn betterHome(a: Home, b: Home) bool {
    if (a.private != b.private) return !a.private;
    if (a.renamed != b.renamed) return !a.renamed;
    return a.segments < b.segments;
}

/// Is any node above `path` private? Parents are emitted before the walk descends into them.
fn underPrivate(w: *const W, path: []const u8) bool {
    var p = parent(path);
    while (p.len > 0) : (p = parent(p)) if (w.private_nodes.contains(p)) return true;
    return false;
}

/// One home per declaration: the walk meets `key` (`rel\x00Name`) at `cp`. Returns the home `cp`
/// is an alias of, or null when `cp` is the home. The best placement is not known until the whole
/// tree is walked, so `runNamed` walks again with the previous pass's best homes in `selected`,
/// until each home is the best placement and was reached; on the first pass the first placement
/// met is the home. Of equal placements the first met wins, in the final tree's walk order (not
/// whatever an earlier pass chose, which would carry over placements that no longer exist).
pub fn homeOf(w: *W, key: []const u8, cp: []const u8, is_pub: bool, renamed: bool) !?[]const u8 {
    const here: Home = .{ .path = cp, .private = !is_pub or underPrivate(w, cp), .renamed = renamed, .segments = segmentsOf(cp) };
    const gop = try w.best.getOrPut(key);
    if (!gop.found_existing or betterHome(here, gop.value_ptr.*)) gop.value_ptr.* = here;
    if (w.selected.get(key)) |home| return if (std.mem.eql(u8, home, cp)) null else home;
    try w.selected.put(key, cp);
    return null;
}

/// 1-based line of `off`, via a per-file newline-offset table (built once, then binary-searched) —
/// std.zig.findLineColumn rescans from byte 0 each call, which is O(file) per node.
/// Fallible: reserve once, then fill infallibly — so a low-memory condition surfaces here
/// instead of silently dropping offsets, which would skew every line number after the gap.
pub fn lineOf(w: *W, source: []const u8, rel: []const u8, off: usize) !usize {
    const table = w.line_cache.get(rel) orelse blk: {
        var count: usize = 0;
        for (source) |c| {
            if (c == '\n') count += 1;
        }
        var list: std.ArrayList(usize) = .empty;
        try list.ensureTotalCapacity(w.arena, count);
        for (source, 0..) |c, i| if (c == '\n') list.appendAssumeCapacity(i);
        try w.line_cache.put(rel, list.items);
        break :blk list.items;
    };
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) { // count of newlines strictly before off
        const mid = lo + (hi - lo) / 2;
        if (table[mid] < off) lo = mid + 1 else hi = mid;
    }
    return lo + 1;
}

/// `<relfile>:<line>` for a node's first token.
pub fn locOf(w: *W, ast: *const Ast, node: Ast.Node.Index, rel: []const u8) ![]const u8 {
    const off = ast.tokens.items(.start)[ast.firstToken(node)];
    return std.fmt.allocPrint(w.arena, "{s}:{d}", .{ rel, try lineOf(w, ast.source, rel, off) });
}

/// `abs` relative to the std root, always with `/` separators so the map is the same on every
/// host OS (Windows joins paths with `\`). Outside the root: `abs` unchanged.
pub fn relOf(w: *W, abs: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, abs, w.root_dir) and abs.len > w.root_dir.len) {
        var r = abs[w.root_dir.len..];
        if (r.len > 0 and (r[0] == '/' or r[0] == '\\')) r = r[1..];
        if (std.mem.findScalar(u8, r, '\\') == null) return r;
        const out = try w.arena.dupe(u8, r);
        std.mem.replaceScalar(u8, out, '\\', '/');
        return out;
    }
    return abs;
}
