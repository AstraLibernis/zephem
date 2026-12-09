// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/files.zig — reading files, and settling the files the declaration walk reached only
//! partly or not at all: re-exported files (`scopeFiles`), files imported where no declaration
//! names them (`sweepImports`), and repeat imports linked to their home (`linkNsrefs`).

const std = @import("std");
const Ast = std.zig.Ast;
const compat = @import("compat.zig");
const state = @import("state.zig");
const facts = @import("facts.zig");
const emit = @import("emit.zig");
// zsnag:allow R011 — compiled by every supported Zig (see compat.zig); it keeps std names that exist in all of them, even where the newest deprecates them.

const walk = emit.walk;
const declName = facts.declName;
const fileDoc = facts.fileDoc;
const W = state.W;
const relOf = state.relOf;

/// Read + parse a child file, arena-storing the Ast so it outlives the recursive walk. null on
/// read/parse failure (the caller emits an `nserr` leaf).
pub fn parseChild(w: *W, abs: []const u8) ?*Ast {
    if (w.ast_cache.get(abs)) |a| return a; // already parsed this build — reuse (Asts are arena-persistent)
    const src = std.Io.Dir.cwd().readFileAllocOptions(w.io, abs, w.arena, .unlimited, .of(u8), 0) catch return null;
    const a = w.arena.create(Ast) catch return null;
    a.* = compat.parseZig(w.arena, src) catch return null;
    if (a.errors.len != 0) return null;
    w.ast_cache.put(abs, a) catch {}; // zsnag:ok — a failed cache insert only means this file is re-parsed later, same output
    return a;
}

/// The private node of a file with no declaration naming it: `<owner>.@"f.zig"`.
fn fileNodePath(w: *W, owner: []const u8, abs: []const u8) ![]const u8 {
    return std.fmt.allocPrint(w.arena, "{s}.@\"{s}\"", .{ owner, std.fs.path.basename(abs) });
}

/// Walk `members` of the file `abs` under its private node `fp` (`fileNodePath`), which becomes
/// the file's home: loc `<rel>:1`, the file's `//!` as its doc.
fn fileNode(w: *W, ast: *const Ast, abs: []const u8, fp: []const u8, members: []const Ast.Node.Index, depth: u32) !void {
    try w.visited.put(abs, {});
    try w.file_home.put(abs, fp);
    const rel = try relOf(w, abs);
    try w.attr(fp, "loc", try std.fmt.allocPrint(w.arena, "{s}:1", .{rel}));
    try w.attr(fp, "doc", try fileDoc(w, ast));
    try w.node(fp, "ns", try std.fmt.allocPrint(w.arena, "@\"{s}\"", .{std.fs.path.basename(abs)}), "priv");
    try walk(w, ast, members, fp, "struct", std.fs.path.dirname(abs) orelse ".", depth, rel);
}

/// Settle the files reached only through `@import("f.zig").Sel` (queued by `emitReexport`), after
/// the walk so a whole-file import anywhere wins: such a file's declarations already have a home,
/// and Sel's names resolve there. Otherwise the file gets a private node beside Sel —
/// `<owner>.@"f.zig"` — holding its other declarations and tests, and Sel's names resolve in it
/// (then, past it, in the owner, where Sel itself is). Settling a file can queue more.
pub fn scopeFiles(w: *W) !void {
    var k: usize = 0;
    while (k < w.deferred.items.len) : (k += 1) {
        const d = w.deferred.items[k];
        if (w.file_home.get(d.abs)) |home| {
            try w.lexical.put(d.sel_path, home);
            continue;
        }
        const ast = parseChild(w, d.abs) orelse continue;
        const fp = try fileNodePath(w, d.owner, d.abs);
        if (w.node_set.contains(fp)) continue; // a declaration really named so: leave it
        // Sel itself already lives at its re-export path (a sibling of `fp`), where a lookup of
        // its name from inside the file lands; only the rest of the file is walked here.
        // So does every other declaration of this file selected somewhere (`chacha20.zig`'s
        // `ChaCha20IETF`, `XChaCha20IETF`, …): each has its home, not a copy here.
        var rest: std.ArrayList(Ast.Node.Index) = .empty;
        for (ast.rootDecls()) |m| {
            const dn = declName(ast, m) orelse "";
            // (a home seeded from an earlier pass may be right here, under `fp`: that one is walked)
            const here = try std.fmt.allocPrint(w.arena, "{s}.{s}", .{ fp, dn });
            if (w.selected.get(try std.fmt.allocPrint(w.arena, "{s}\x00{s}", .{ try relOf(w, d.abs), dn }))) |home| if (!std.mem.eql(u8, home, here)) {
                try w.lexical_names.put(here, home);
                continue;
            };
            try rest.append(w.arena, m);
        }
        try fileNode(w, ast, d.abs, fp, rest.items, d.depth + 1);
        try w.lexical.put(d.sel_path, fp);
    }
}

/// Files std imports where no declaration names them — inside a call argument
/// (`Field(.{ .fiat = @import("p256_64.zig"), … })`), a function body, a struct literal — were
/// never walked, so their declarations had no node. After the walk, every walked file's `@import`s
/// of `.zig` files outside `test` blocks are checked; a file not walked yet gets a private node
/// `<home>.@"f.zig"` under the file importing it (as `scopeFiles` does), and is checked in turn.
/// Files are taken in path order, so the map does not depend on hash order.
pub fn sweepImports(w: *W) !void {
    var todo: std.ArrayList([2][]const u8) = .empty; // (abs, home)
    var it = w.file_home.iterator();
    while (it.next()) |e| try todo.append(w.arena, .{ e.key_ptr.*, e.value_ptr.* });
    std.mem.sort([2][]const u8, todo.items, {}, struct {
        fn lt(_: void, x: [2][]const u8, y: [2][]const u8) bool {
            return std.mem.order(u8, x[1], y[1]) == .lt;
        }
    }.lt);
    var k: usize = 0;
    while (k < todo.items.len) : (k += 1) {
        const abs, const home = todo.items[k];
        const ast = parseChild(w, abs) orelse continue;
        const dir = std.fs.path.dirname(abs) orelse ".";
        // token ranges of `test` blocks: imports there are test-only
        var tests: std.ArrayList([2]Ast.TokenIndex) = .empty;
        for (0..ast.nodes.len) |ni| {
            const n: Ast.Node.Index = @enumFromInt(ni); // zsnag:ok — R007: ni < nodes.len, a valid node index. Not `@fromBackingInt`: 0.16 lacks it (and 0.17's `zig fmt` rewrites to it — re-check after formatting)
            if (ast.nodeTag(n) == .test_decl) try tests.append(w.arena, .{ ast.firstToken(n), ast.lastToken(n) });
        }
        const tags = ast.tokens.items(.tag);
        var t: usize = 0;
        while (t + 2 < tags.len) : (t += 1) {
            if (tags[t] != .builtin or tags[t + 1] != .l_paren or tags[t + 2] != .string_literal) continue;
            const ti: Ast.TokenIndex = @intCast(t); // zsnag:ok — R007: t < tokens.len, which fits a TokenIndex
            if (!std.mem.eql(u8, ast.tokenSlice(ti), "@import")) continue;
            const in_test = for (tests.items) |r| {
                if (ti >= r[0] and ti <= r[1]) break true;
            } else false;
            if (in_test) continue;
            const lit = ast.tokenSlice(ti + 2);
            const target = lit[1 .. lit.len - 1];
            if (!std.mem.endsWith(u8, target, ".zig")) continue;
            const abs2 = std.fs.path.resolve(w.arena, &.{ dir, target }) catch continue;
            if (w.visited.contains(abs2)) continue;
            const child = parseChild(w, abs2) orelse continue;
            const fp = try fileNodePath(w, home, abs2);
            if (w.node_set.contains(fp)) continue;
            try fileNode(w, child, abs2, fp, child.rootDecls(), 1); // depth 1, not the importer's + 1: PLAN, "Part A — found in the review"
            try todo.append(w.arena, .{ abs2, fp });
        }
    }
}

/// An `nsref` is a file imported again where it was already walked: link it to that walk (its
/// home) with an alias edge, so a name through it (`common.Field`, where `common` is an nsref of
/// common.zig) resolves like through any alias. After the walk and `scopeFiles`, when every file
/// has its home. A file with no home (never walked: a parse failure) stays unlinked.
pub fn linkNsrefs(w: *W) !void {
    for (w.nsrefs.items) |r| {
        const home = w.file_home.get(r[1]) orelse continue;
        if (std.mem.eql(u8, home, r[0])) continue;
        try w.edge(r[0], "alias", home);
        try w.aliases.put(r[0], home);
    }
}
