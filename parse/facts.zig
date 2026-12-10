// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/facts.zig — what a declaration says about itself, read off the Ast: its docs, signature,
//! modifiers, and the shape of a fn body (factory, returns, labelled-block result). Read-only.

const std = @import("std");
const Ast = std.zig.Ast;
const text = @import("text.zig");
const state = @import("state.zig");

const W = state.W;
const collapse = text.collapse;
const stripComments = text.stripComments;

pub fn typeText(w: *W, ast: *const Ast, n: Ast.Node.Index) ![]const u8 {
    return collapse(w.arena, ast.getNodeSource(n));
}

/// A decl's `///` doc-comment run, whitespace-collapsed; "" when undocumented.
pub fn docComment(w: *W, ast: *const Ast, node: Ast.Node.Index) ![]const u8 {
    var start = ast.firstToken(node);
    while (start > 0 and ast.tokenTag(start - 1) == .doc_comment) start -= 1;
    return docRun(w, ast, start, .doc_comment, "///");
}

/// A file's own `//!` doc: the container doc comments it opens with ("" if none).
pub fn fileDoc(w: *W, ast: *const Ast) ![]const u8 {
    return docRun(w, ast, 0, .container_doc_comment, "//!");
}

/// The run of `tag` comment tokens starting at `start`, markers stripped, whitespace-collapsed.
fn docRun(w: *W, ast: *const Ast, start: Ast.TokenIndex, tag: std.zig.Token.Tag, marker: []const u8) ![]const u8 {
    var end = start;
    while (end < ast.tokens.len and ast.tokenTag(end) == tag) end += 1;
    if (start == end) return "";
    var total: usize = 0;
    var t = start;
    while (t < end) : (t += 1) total += ast.tokenSlice(t).len + 1;
    const raw = try w.arena.alloc(u8, total);
    var n: usize = 0;
    t = start;
    while (t < end) : (t += 1) {
        var txt = ast.tokenSlice(t);
        if (std.mem.startsWith(u8, txt, marker)) txt = txt[marker.len..];
        @memcpy(raw[n..][0..txt.len], txt);
        n += txt.len;
        raw[n] = ' ';
        n += 1;
    }
    return collapse(w.arena, raw[0..n]);
}

/// A namespace's doc: the `///` on the line that imports it, then the file's own `//!`.
pub fn joinDocs(w: *W, decl_doc: []const u8, file_doc: []const u8) ![]const u8 {
    if (decl_doc.len == 0) return file_doc;
    if (file_doc.len == 0) return decl_doc;
    return w.arena.print("{s} {s}", .{ decl_doc, file_doc });
}

/// A fn's as-written signature: the `fn` keyword through the return type, whitespace-collapsed.
pub fn fnSig(w: *W, ast: *const Ast, proto: *const Ast.full.FnProto) !?[]const u8 {
    const ret = proto.ast.return_type.unwrap() orelse return null;
    const starts = ast.tokens.items(.start);
    const last = ast.lastToken(ret);
    const start = starts[proto.ast.fn_token];
    const end = starts[last] + @as(u32, @intCast(ast.tokenSlice(last).len)); // zsnag:ok — R007: a token is shorter than the source, and Ast offsets are u32
    // drop `//` and `///` comments first: collapsed onto one line, a comment would swallow the rest
    return try collapse(w.arena, try stripComments(w.arena, ast.source[start..end]));
}

/// The `///` comments written inside a fn's parameter list, as `paramdoc` attrs of `cp`, one
/// per documented parameter in order: `<name>: <doc>`, or `#<n>: <doc>` (counted from 1) for a
/// parameter without a name (`_`, a bare type). An undocumented parameter has none (G17).
pub fn paramDocs(w: *W, ast: *const Ast, proto: *const Ast.full.FnProto, cp: []const u8) !void {
    var it = proto.iterate(ast);
    var n: usize = 0;
    while (it.next()) |p| {
        n += 1;
        const first = p.first_doc_comment orelse continue;
        const doc = try docRun(w, ast, first, .doc_comment, "///");
        if (doc.len == 0) continue;
        const name = if (p.name_token) |t| ast.tokenSlice(t) else "_";
        const label = if (std.mem.eql(u8, name, "_")) try w.arena.print("#{d}", .{n}) else name;
        try w.attr(cp, "paramdoc", try w.arena.print("{s}: {s}", .{ label, doc }));
    }
}

/// Space-joined modifier keywords on a var/const decl — `extern`/`export` · `threadlocal` ·
/// `comptime` · `var` (const is the default, omitted). "" when none, so the `mod` attr stays sparse.
pub fn varMod(w: *W, ast: *const Ast, vd: Ast.full.VarDecl) ![]const u8 {
    var parts: [4][]const u8 = undefined;
    var n: usize = 0;
    if (vd.extern_export_token) |t| {
        parts[n] = ast.tokenSlice(t);
        n += 1;
    }
    if (vd.threadlocal_token != null) {
        parts[n] = "threadlocal";
        n += 1;
    }
    if (vd.comptime_token != null) {
        parts[n] = "comptime";
        n += 1;
    }
    if (std.mem.eql(u8, ast.tokenSlice(vd.ast.mut_token), "var")) {
        parts[n] = "var";
        n += 1;
    }
    return if (n == 0) "" else std.mem.join(w.arena, " ", parts[0..n]);
}

/// A fn's leading qualifier — `extern` / `export` / `inline`, an extern with its library
/// (`extern "kernel32"`) — or "" (the `sig` attr starts at the `fn` keyword, so these, which
/// precede it, would otherwise be lost).
pub fn fnMod(w: *W, ast: *const Ast, proto: *const Ast.full.FnProto) ![]const u8 {
    const t = proto.extern_export_inline_token orelse return "";
    const lib = proto.lib_name orelse return ast.tokenSlice(t);
    return w.arena.print("{s} {s}", .{ ast.tokenSlice(t), ast.tokenSlice(lib) });
}

pub fn containerKind(ast: *const Ast, n: Ast.Node.Index) ?[]const u8 {
    var buf: [2]Ast.Node.Index = undefined;
    const cd = ast.fullContainerDecl(&buf, n) orelse return null;
    return ast.tokenSlice(cd.ast.main_token);
}

const Factory = union(enum) { none, descend: Ast.Node.Index, delegate: []const u8 };

pub fn classifyFactory(ast: *const Ast, fn_decl: Ast.Node.Index, proto: *const Ast.full.FnProto) Factory {
    const body = ast.nodeData(fn_decl).node_and_node[1];
    var buf: [2]Ast.Node.Index = undefined;
    const stmts = ast.blockStatements(&buf, body) orelse return .none;
    var descend: ?Ast.Node.Index = null;
    var delegate: ?[]const u8 = null;
    var type_returns: usize = 0;
    for (stmts) |s| {
        if (ast.nodeTag(s) != .@"return") continue;
        const op = ast.nodeData(s).opt_node.unwrap() orelse continue;
        if (containerKind(ast, op) != null) {
            descend = op;
            type_returns += 1;
        } else {
            var cb: [1]Ast.Node.Index = undefined;
            if (ast.fullCall(&cb, op) != null) {
                delegate = ast.getNodeSource(op);
                type_returns += 1;
            }
        }
    }
    if (type_returns != 1) return .none;
    if (descend) |d| return .{ .descend = d };
    const rt = proto.ast.return_type.unwrap() orelse return .none;
    if (!std.mem.eql(u8, std.mem.trim(u8, ast.getNodeSource(rt), " \t\r\n"), "type")) return .none;
    return .{ .delegate = delegate.? };
}

/// Is the declaration a `var` (rather than a `const`)?
pub fn isVar(ast: *const Ast, vd: Ast.full.VarDecl) bool {
    return std.mem.eql(u8, ast.tokenSlice(vd.ast.mut_token), "var");
}

/// Every `return <container literal>` in a fn body, through blocks and `if`/`else` (not into
/// nested functions or containers, whose returns are their own), in source order.
pub fn containerReturns(w: *W, ast: *const Ast, n: Ast.Node.Index, out: *std.ArrayList(Ast.Node.Index)) !void {
    var buf: [2]Ast.Node.Index = undefined;
    if (ast.blockStatements(&buf, n)) |stmts| {
        for (stmts) |s| try containerReturns(w, ast, s, out);
    } else if (ast.fullIf(n)) |iff| {
        try containerReturns(w, ast, iff.ast.then_expr, out);
        if (iff.ast.else_expr.unwrap()) |e| try containerReturns(w, ast, e, out);
    } else if (ast.nodeTag(n) == .@"return") {
        const op = ast.nodeData(n).opt_node.unwrap() orelse return;
        if (containerKind(ast, op) != null) try out.append(w.arena, op);
    }
}

/// The value a labeled block yields when it ends in `break :label value` (`impl: { break :impl
/// @import("aes/soft.zig"); }`), or null for any other node.
pub fn blockResult(ast: *const Ast, n: Ast.Node.Index) ?Ast.Node.Index {
    var buf: [2]Ast.Node.Index = undefined;
    const stmts = ast.blockStatements(&buf, n) orelse return null;
    if (stmts.len == 0) return null;
    const last = stmts[stmts.len - 1];
    if (ast.nodeTag(last) != .@"break") return null;
    const label, const val = ast.nodeData(last).opt_token_and_opt_node;
    if (label.unwrap() == null) return null;
    return val.unwrap();
}

/// Is a container member declared `pub`?
pub fn isPubDecl(ast: *const Ast, m: Ast.Node.Index) bool {
    if (ast.fullVarDecl(m)) |vd| return vd.visib_token != null;
    var fb: [1]Ast.Node.Index = undefined;
    if (ast.fullFnProto(&fb, m)) |proto| return proto.visib_token != null;
    return false;
}

/// The name a container member declares (a var/const or a fn), or null.
pub fn declName(ast: *const Ast, m: Ast.Node.Index) ?[]const u8 {
    if (ast.fullVarDecl(m)) |vd| return ast.tokenSlice(vd.ast.mut_token + 1);
    var fb: [1]Ast.Node.Index = undefined;
    if (ast.fullFnProto(&fb, m)) |proto| if (proto.name_token) |nt| return ast.tokenSlice(nt);
    return null;
}

/// Find a pub `const`/`fn` named `sel` among a file's root decls.
pub fn findDecl(ast: *const Ast, members: []const Ast.Node.Index, sel: []const u8) ?Ast.Node.Index {
    for (members) |m| {
        if (ast.fullVarDecl(m)) |vd| {
            if (std.mem.eql(u8, ast.tokenSlice(vd.ast.mut_token + 1), sel)) return m;
        } else {
            var fb: [1]Ast.Node.Index = undefined;
            if (ast.fullFnProto(&fb, m)) |proto| {
                if (proto.name_token) |nt| if (std.mem.eql(u8, ast.tokenSlice(nt), sel)) return m;
            }
        }
    }
    return null;
}
