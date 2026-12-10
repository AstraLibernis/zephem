// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/emit.zig — phase 1's declaration walk: each container member becomes a node with its
//! facts and raw (unresolved) edges — fns and type factories, fields, consts, aliases, imports,
//! per-platform variants, and selective re-exports followed to their definition.

const std = @import("std");
const Ast = std.zig.Ast;
const text = @import("text.zig");
const state = @import("state.zig");
const facts = @import("facts.zig");
const files = @import("files.zig");

const blockResult = facts.blockResult;
const classifyFactory = facts.classifyFactory;
const containerKind = facts.containerKind;
const containerReturns = facts.containerReturns;
const declName = facts.declName;
const docComment = facts.docComment;
const fileDoc = facts.fileDoc;
const findDecl = facts.findDecl;
const fnMod = facts.fnMod;
const fnSig = facts.fnSig;
const isPubDecl = facts.isPubDecl;
const isVar = facts.isVar;
const joinDocs = facts.joinDocs;
const typeText = facts.typeText;
const varMod = facts.varMod;
const parseChild = files.parseChild;
const MAX_DEPTH = state.MAX_DEPTH;
const W = state.W;
const homeOf = state.homeOf;
const lineOf = state.lineOf;
const locOf = state.locOf;
const relOf = state.relOf;
const collapse = text.collapse;
const escapeTsv = text.escapeTsv;
const extractBase = text.extractBase;
const importTarget = text.importTarget;
const isAliasChain = text.isAliasChain;
const isValueWord = text.isValueWord;
const leadingIdent = text.leadingIdent;
const parent = text.parent;
const selectorOf = text.selectorOf;

/// One `error_set` edge per set in `n`: `A || B || C` names three sets, not one.
fn errorSetEdges(w: *W, ast: *const Ast, cp: []const u8, n: Ast.Node.Index) !void {
    if (ast.nodeTag(n) == .merge_error_sets) {
        const d = ast.nodeData(n).node_and_node;
        try errorSetEdges(w, ast, cp, d[0]);
        try errorSetEdges(w, ast, cp, d[1]);
    } else try w.edge(cp, "error_set", try typeText(w, ast, n));
}

fn fnEdges(w: *W, ast: *const Ast, cp: []const u8, m: Ast.Node.Index, proto: *const Ast.full.FnProto) !void {
    if (proto.ast.return_type.unwrap()) |rt| {
        if (ast.nodeTag(rt) == .error_union) {
            const d = ast.nodeData(rt).node_and_node;
            try errorSetEdges(w, ast, cp, d[0]);
            try w.edge(cp, "has_type", try typeText(w, ast, d[1]));
        } else try w.edge(cp, "has_type", try typeText(w, ast, rt));
    }
    var it = proto.iterate(ast);
    while (it.next()) |p| {
        if (p.type_expr) |te| try w.edge(cp, "has_type", try typeText(w, ast, te));
    }
    if (ast.nodeTag(m) == .fn_decl) switch (classifyFactory(ast, m, proto)) {
        .delegate => |tgt| {
            const t = try collapse(w.arena, tgt);
            try w.edge(cp, "delegates", t);
            try w.forwards.put(cp, t);
        },
        else => {},
    };
}

/// Record a fn's compile-time params under `owner` — a type (`T: type`), `anytype`, or any
/// `comptime` one (`comptime flag: @EnumLiteral()`) — so a reference to one from `owner` or below
/// (`T`, `T.Index`, `flags = flag`) resolves to a `generic` scope: fixed per instance, no node.
fn registerTypeParams(w: *W, ast: *const Ast, proto: *const Ast.full.FnProto, owner: []const u8) !void {
    var pit = proto.iterate(ast);
    while (pit.next()) |p| {
        const is_comptime = if (p.comptime_noalias) |t| ast.tokenTag(t) == .keyword_comptime else false;
        const is_type_param = is_comptime or p.anytype_ellipsis3 != null or
            (p.type_expr != null and std.mem.eql(u8, std.mem.trim(u8, ast.getNodeSource(p.type_expr.?), " \t\r\n"), "type"));
        if (is_type_param) if (p.name_token) |nt| {
            const key = try w.arena.print("{s}#{s}", .{ owner, ast.tokenSlice(nt) });
            try w.generics.put(key, {});
        };
    }
}

/// A node's own declaration-site facts — its source location and `///` doc. One place so the
/// two callers (in-place walk · re-export follower) can never emit a differing shape.
fn declFacts(w: *W, cp: []const u8, loc: []const u8, doc: []const u8) !void {
    try w.attr(cp, "loc", loc);
    try w.attr(cp, "doc", doc);
}

/// An `alias` node at `cp` pointing at `target` as written (resolved in phase 2), chased by name.
fn aliasNode(w: *W, cp: []const u8, name: []const u8, vis: []const u8, target: []const u8) !void {
    try w.node(cp, "alias", name, vis);
    try w.edge(cp, "alias", target);
    try w.aliases.put(cp, target);
}

/// A declaration that is only an alias, with its own site facts: met again at its home's file
/// (`homeOf`), or a re-export that cannot be followed.
fn aliasDecl(w: *W, cp: []const u8, name: []const u8, vis: []const u8, target: []const u8, loc: []const u8, doc: []const u8) !void {
    try declFacts(w, cp, loc, doc);
    try aliasNode(w, cp, name, vis, target);
}

/// A container literal (`struct {…}`, kind `ck`) as the node `cp`, its members walked under it.
fn containerNode(w: *W, ast: *const Ast, n: Ast.Node.Index, ck: []const u8, cp: []const u8, name: []const u8, vis: []const u8, base_dir: []const u8, depth: u32, rel: []const u8) anyerror!void {
    try w.node(cp, ck, name, vis);
    var cbuf: [2]Ast.Node.Index = undefined;
    const cd = ast.fullContainerDecl(&cbuf, n).?;
    try walk(w, ast, cd.ast.members, cp, ck, base_dir, depth + 1, rel);
}

/// A whole `.zig` file imported at `cp` (`abs`, written `tgt`): walked once, under the first
/// node that imports it (`ns`), its doc the import line's `///` then the file's `//!` (directly
/// imported or re-exported alike: A1); met again or too deep, an `nsref` linked to that home
/// after the walk (`linkNsrefs`); unreadable, an `nserr`.
fn followFile(w: *W, cp: []const u8, name: []const u8, vis: []const u8, abs: []const u8, tgt: []const u8, loc: []const u8, doc: []const u8, depth: u32) anyerror!void {
    try w.edge(cp, "imports", tgt);
    if (w.visited.contains(abs) or depth >= MAX_DEPTH) {
        try declFacts(w, cp, loc, doc);
        try w.node(cp, "nsref", name, vis); // already expanded elsewhere (its canonical home)
        try w.nsrefs.append(w.arena, .{ cp, abs });
        return;
    }
    const child = parseChild(w, abs) orelse {
        try declFacts(w, cp, loc, doc);
        return w.node(cp, "nserr", name, vis);
    };
    try declFacts(w, cp, loc, try joinDocs(w, doc, try fileDoc(w, child)));
    try w.visited.put(abs, {}); // mark visited only on a successful parse — a failed read stays
    try w.file_home.put(abs, cp); // `nserr` and can be retried elsewhere
    try w.node(cp, "ns", name, vis);
    try walk(w, child, child.rootDecls(), cp, "struct", std.Io.Dir.path.dirname(abs) orelse ".", depth + 1, try relOf(w, abs));
}

/// Emit each member of a named `error{A, B, C}` literal as an `errmember` attr on the decl. Members
/// can carry `///` doc-comments and span lines, so within each comma-separated chunk we take the
/// last non-comment line and pull its leading identifier (or `@"…"`) — never raw text (a value with
/// an embedded newline would corrupt the TSV).
fn emitErrMembers(w: *W, cp: []const u8, src: []const u8) !void {
    const lb = std.mem.findScalar(u8, src, '{') orelse return;
    const rb = std.mem.findScalarLast(u8, src, '}') orelse return;
    if (rb <= lb + 1) return; // empty `error{}`
    // One scan: a `//` comment runs to the end of its line, and inside a `@"…"` name neither a
    // comma nor `//` means anything (A3: a comma in a comment used to make a fake member).
    const body = src[lb + 1 .. rb];
    var i: usize = 0;
    var code: std.ArrayList(u8) = .empty; // the current member's text, comments removed
    while (i <= body.len) {
        if (i == body.len or body[i] == ',') {
            const t = std.mem.trim(u8, code.items, " \t\r\n");
            if (t.len != 0) {
                const member = leadingIdent(t);
                if (member.len != 0) try w.attr(cp, "errmember", try w.arena.dupe(u8, member));
            }
            code.clearRetainingCapacity();
            i += 1;
            continue;
        }
        if (body[i] == '@' and i + 1 < body.len and body[i + 1] == '"') {
            const close = std.mem.findScalarPos(u8, body, i + 2, '"') orelse body.len - 1;
            try code.appendSlice(w.arena, body[i .. close + 1]);
            i = close + 1;
            continue;
        }
        if (body[i] == '/' and i + 1 < body.len and body[i + 1] == '/') {
            i = std.mem.findScalarPos(u8, body, i, '\n') orelse body.len;
            continue;
        }
        try code.append(w.arena, body[i]);
        i += 1;
    }
}

/// Emit a fn node with its facts (loc · doc · sig · edges) and, when it's a single-return type
/// factory, descend the produced type under `<cp>()` — recording the factory's comptime type
/// params so `T`/`K`/`V` inside resolve to `generic`. Shared by `walk` (in-place decls) and
/// `emitReexport` (followed re-exports) so loc/doc/generics/factory-loc can't drift between them.
fn emitFn(w: *W, ast: *const Ast, cp: []const u8, name: []const u8, vis: []const u8, node: Ast.Node.Index, proto: *const Ast.full.FnProto, dir: []const u8, rel: []const u8, depth: u32, fallback_doc: []const u8) anyerror!void {
    try w.node(cp, "fn", name, vis);
    const own_doc = try docComment(w, ast, node);
    try declFacts(w, cp, try locOf(w, ast, node, rel), if (own_doc.len != 0) own_doc else fallback_doc);
    if (try fnSig(w, ast, proto)) |sg| try w.attr(cp, "sig", sg);
    try facts.paramDocs(w, ast, proto, cp); // `///` inside the parameter list (G17)
    try w.attr(cp, "mod", try fnMod(w, ast, proto)); // extern/export/inline (sparse; sig starts at `fn`)
    try registerTypeParams(w, ast, proto, cp); // `fn f(comptime T: type, x: T)`: T is the fn's own
    try fnEdges(w, ast, cp, node, proto);
    if (ast.nodeTag(node) != .fn_decl) return;
    switch (classifyFactory(ast, node, proto)) {
        .descend => |d| {
            const child = try w.arena.print("{s}()", .{cp});
            var cbuf: [2]Ast.Node.Index = undefined;
            const cd = ast.fullContainerDecl(&cbuf, d).?;
            const ck = ast.tokenSlice(cd.ast.main_token);
            try w.node(child, ck, name, vis);
            try w.attr(child, "loc", try locOf(w, ast, d, rel)); // the produced type's own location
            // the factory's type params are in scope for every member of `<fn>()`
            try registerTypeParams(w, ast, proto, child);
            const first_edge = w.edges.items.len;
            try walk(w, ast, cd.ast.members, child, ck, dir, depth + 1, rel);
            // A factory that returns a different type under some condition (`if (non-exhaustive)
            // return struct {…};` before the final `return struct {…}`): each earlier one is a
            // variant `<fn>().[return<k>]`, k-th in source order, as the arms of a per-platform
            // const are.
            var nested: std.ArrayList(Ast.Node.Index) = .empty;
            try containerReturns(w, ast, ast.nodeData(node).node_and_node[1], &nested);
            var ordinal: usize = 0;
            for (nested.items) |r| {
                if (r == d) continue;
                const line = try lineOf(w, ast.source, rel, ast.tokens.items(.start)[ast.firstToken(r)]);
                ordinal += 1; // by order, not line: a label must survive edits elsewhere in the file
                const vname = try w.arena.print("[return{d}]", .{ordinal});
                const vp = try w.arena.print("{s}.{s}", .{ child, vname });
                var rbuf: [2]Ast.Node.Index = undefined;
                const rd = ast.fullContainerDecl(&rbuf, r).?;
                const rk = ast.tokenSlice(rd.ast.main_token);
                try w.attr(vp, "loc", try locOf(w, ast, r, rel));
                try w.attr(vp, "when", try w.arena.print("the return at {s}:{d}, under the condition around it", .{ rel, line }));
                try w.node(vp, rk, vname, vis);
                try registerTypeParams(w, ast, proto, vp);
                try walk(w, ast, rd.ast.members, vp, rk, dir, depth + 1, rel);
            }
            // after the product and its variants, whose public members say which locals they name
            try factoryLocals(w, ast, node, child, first_edge, dir, depth, rel);
        },
        else => {},
    }
}

pub fn walk(w: *W, ast: *const Ast, members: []const Ast.Node.Index, path: []const u8, parent_kind: []const u8, base_dir: []const u8, depth: u32, rel: []const u8) !void {
    var tuple_idx: usize = 0; // names unnamed (positional) tuple fields per container
    // A file's top-level declarations have one home each: the first place the walk puts them,
    // whole (`@import("f.zig")`) or selected (`@import("f.zig").Name`). Met again, a declaration
    // is an alias of that home, not a second copy of its subtree.
    const at_file_root = members.len > 0 and std.mem.findScalar(Ast.Node.Index, ast.rootDecls(), members[0]) != null;
    for (members) |m| {
        if (at_file_root) if (declName(ast, m)) |dn| {
            const key = try w.arena.print("{s}\x00{s}", .{ rel, dn });
            const cp = try w.arena.print("{s}.{s}", .{ path, dn });
            if (try homeOf(w, key, cp, isPubDecl(ast, m), false)) |home| {
                try aliasDecl(w, cp, dn, if (isPubDecl(ast, m)) "pub" else "priv", home, try locOf(w, ast, m, rel), try docComment(w, ast, m));
                continue;
            }
        };
        // test / doctest → an `example` fact on the decl it documents (`test <ident>`) or on the
        // enclosing namespace (`test "…"`). Attached by owner path, in the shape's attrs stream.
        if (ast.nodeTag(m) == .test_decl) {
            var owner = path;
            const nt = ast.nodeData(m).opt_token_and_node[0];
            if (nt.unwrap()) |tok| if (ast.tokenTag(tok) == .identifier) {
                const nm = ast.tokenSlice(tok);
                const base = if (std.mem.findScalarLast(u8, path, '.')) |k| path[k + 1 ..] else path;
                owner = if (std.mem.eql(u8, nm, base)) path else try w.arena.print("{s}.{s}", .{ path, nm });
            };
            owner = w.lexical_names.get(owner) orelse owner; // `test Sel` in a re-exported file: Sel's real path
            try w.attr(owner, "example", try escapeTsv(w.arena, ast.getNodeSource(m)));
            continue;
        }
        // functions (incl. type factories)
        var fbuf: [1]Ast.Node.Index = undefined;
        if (ast.fullFnProto(&fbuf, m)) |proto| {
            const name = ast.tokenSlice(proto.name_token orelse continue);
            const vis = if (proto.visib_token != null) "pub" else "priv";
            const cp = try w.arena.print("{s}.{s}", .{ path, name });
            try emitFn(w, ast, cp, name, vis, m, &proto, base_dir, rel, depth, "");
            continue;
        }
        // container fields / enum tags
        if (ast.fullContainerField(m)) |cf| {
            var field = cf;
            if (std.mem.eql(u8, parent_kind, "enum") or std.mem.eql(u8, parent_kind, "union")) field.convertToNonTupleLike(ast);
            // positional (tuple) fields have no source name — name them `[N]` so they never collide
            // with a real named field and read as an index, not data.
            const name = if (field.ast.tuple_like) blk: {
                const s = try w.arena.print("[{d}]", .{tuple_idx});
                tuple_idx += 1;
                break :blk s;
            } else ast.tokenSlice(field.ast.main_token);
            const cp = try w.arena.print("{s}.{s}", .{ path, name });
            try w.node(cp, if (std.mem.eql(u8, parent_kind, "enum")) "tag" else "field", name, "pub");
            try w.attr(cp, "loc", try locOf(w, ast, m, rel));
            try w.attr(cp, "doc", try docComment(w, ast, m));
            if (field.ast.type_expr.unwrap()) |te| {
                // the edge names the referenced type (`?*Node` → Node); the attr keeps the type as written
                const tt = try typeText(w, ast, te);
                try w.edge(cp, "has_type", tt);
                try w.attr(cp, "type", tt);
                // a container written as the field's type (`relative: struct { … }`): its members
                // live under the field, as under any container
                if (containerKind(ast, te)) |fk| {
                    var tbuf: [2]Ast.Node.Index = undefined;
                    const fcd = ast.fullContainerDecl(&tbuf, te).?;
                    try walk(w, ast, fcd.ast.members, cp, fk, base_dir, depth + 1, rel);
                }
            }
            if (field.ast.value_expr.unwrap()) |ve| try w.attr(cp, "value", try typeText(w, ast, ve));
            continue;
        }
        // var/const decls
        const vd = ast.fullVarDecl(m) orelse continue;
        const name = ast.tokenSlice(vd.ast.mut_token + 1);
        const vis = if (vd.visib_token != null) "pub" else "priv";
        const cp = try w.arena.print("{s}.{s}", .{ path, name });
        try varFacts(w, ast, vd, cp);
        // Declaration-site facts. Used for every kind EXCEPT a followed selective re-export,
        // whose loc/doc come from the target it resolves to (emitReexport owns them, falling
        // back to these only when the target can't be reached).
        const decl_loc = try locOf(w, ast, m, rel);
        const decl_doc = try docComment(w, ast, m);
        const init = vd.ast.init_node.unwrap() orelse {
            try declFacts(w, cp, decl_loc, decl_doc);
            try w.node(cp, "const", name, vis);
            continue;
        };
        const init_src = ast.getNodeSource(init);
        if (ast.nodeTag(init) == .error_set_decl) try emitErrMembers(w, cp, init_src); // errmember attrs
        if (try emitImport(w, ast, init, init_src, cp, name, vis, isVar(ast, vd), decl_loc, decl_doc, path, base_dir, depth, rel)) continue;
        try declFacts(w, cp, decl_loc, decl_doc);
        try emitInit(w, ast, init, cp, name, vis, isVar(ast, vd), vd.ast.type_node.unwrap(), path, base_dir, depth, rel);
    }
}

/// A declaration whose initializer is an `@import` — a module reference, a whole file (walked
/// once, at its first import), or one declaration of a file (`emitReexport`). The one place for
/// this, shared by declarations (`walk`) and the arms of per-platform consts (`emitArm`), so an
/// `@import` in a switch arm (`arch_bits = switch (native_arch) { .x86_64 =>
/// @import("linux/x86_64.zig"), … }`) maps its file like any other. False when `init_src` is
/// not an import.
fn emitImport(w: *W, ast: *const Ast, init: Ast.Node.Index, init_src: []const u8, cp: []const u8, name: []const u8, vis: []const u8, mutable: bool, decl_loc: []const u8, decl_doc: []const u8, path: []const u8, base_dir: []const u8, depth: u32, rel: []const u8) anyerror!bool {
    const tgt = importTarget(init_src) orelse return false;
    const sel = selectorOf(init_src);
    // `@import("f").foo()` — a CALL selector yields a computed value/type we can't resolve by
    // parsing (it needs the compiler). Neither a namespace nor a plain re-export: a const.
    if (std.mem.findScalar(u8, sel, '(') != null) {
        try declFacts(w, cp, decl_loc, decl_doc);
        try emitInit(w, ast, init, cp, name, vis, mutable, null, path, base_dir, depth, rel);
        return true;
    }
    const bare = sel.len == 0; // `@import("x")` vs `@import("x").Sel`
    if (!std.mem.endsWith(u8, tgt, ".zig")) {
        try moduleRef(w, cp, name, vis, tgt, sel, init_src, decl_loc, decl_doc);
        return true;
    }
    if (!bare) { // `@import("x").Sel` — FOLLOW it, place Sel under cp (its single home).
        const rabs = std.Io.Dir.path.resolve(w.arena, &.{ base_dir, tgt }) catch {
            try aliasDecl(w, cp, name, vis, tgt, decl_loc, decl_doc);
            return true;
        };
        try emitReexport(w, rabs, sel, cp, name, vis, depth + 1, decl_loc, decl_doc);
        return true;
    }
    // an OWNED .zig file — FOLLOW it, once, building the full tree.
    const abs = std.Io.Dir.path.resolve(w.arena, &.{ base_dir, tgt }) catch {
        try declFacts(w, cp, decl_loc, decl_doc);
        try w.node(cp, "nserr", name, vis);
        return true;
    };
    try followFile(w, cp, name, vis, abs, tgt, decl_loc, decl_doc, depth);
    return true;
}

/// A var/const's own qualifiers (`mod`) and declared type (`const x: T`), shared by `walk` and
/// `emitReexport`.
fn varFacts(w: *W, ast: *const Ast, vd: Ast.full.VarDecl, cp: []const u8) !void {
    try w.attr(cp, "mod", try varMod(w, ast, vd)); // var/extern/export/threadlocal/comptime (sparse)
    if (vd.ast.type_node.unwrap()) |tn| { // `const x: T = …` — the declared type, as written
        const tt = try typeText(w, ast, tn);
        try w.attr(cp, "type", tt);
        try w.edge(cp, "has_type", tt);
    }
}

/// What a const's initializer makes it — a container (walked), an alias, `@This()` (an alias of
/// `container`), or a value: its text, and the error sets it merges, the factory it calls, or
/// the arms it chooses between. The one place for this, shared by declarations in place (`walk`)
/// and followed re-exports (`emitReexport`), so the two cannot record a const differently.
fn emitInit(w: *W, ast: *const Ast, init: Ast.Node.Index, cp: []const u8, name: []const u8, vis: []const u8, mutable: bool, declared: ?Ast.Node.Index, container: []const u8, base_dir: []const u8, depth: u32, rel: []const u8) anyerror!void {
    if (containerKind(ast, init)) |ck| return containerNode(w, ast, init, ck, cp, name, vis, base_dir, depth, rel);
    const trimmed = std.mem.trim(u8, ast.getNodeSource(init), " \t\r\n");
    // a `var` holds a value whatever it starts as; `null`/`undefined`/`true`/`false` are values
    if (!mutable and isAliasChain(trimmed) and !isValueWord(trimmed)) {
        try aliasNode(w, cp, name, vis, trimmed);
    } else if (std.mem.eql(u8, trimmed, "@This()")) {
        // `const Self = @This();` names its own container
        try w.node(cp, "alias", name, vis);
        try w.edge(cp, "alias", trimmed);
        try w.aliases.put(cp, container);
    } else {
        try w.node(cp, "const", name, vis);
        try w.attr(cp, "value", try collapse(w.arena, trimmed)); // the initializer as written
        try emitVariants(w, ast, init, cp, base_dir, depth, rel); // `switch (native_os) {…}`
        if (ast.nodeTag(init) == .merge_error_sets) {
            try errorSetEdges(w, ast, cp, init); // `Error = A || B`
        } else {
            // `Sha256 = Sha2x32(iv256, 256)`: the const is what that factory returns
            var cbuf: [1]Ast.Node.Index = undefined;
            if (ast.fullCall(&cbuf, init)) |call| {
                // a decl literal (`x: Allocator = .init(…)`) calls a member of the declared type
                const written = try typeText(w, ast, call.ast.fn_expr);
                const callee = if (std.mem.startsWith(u8, written, ".") and declared != null) try w.arena.print("{s}{s}", .{ try typeText(w, ast, declared.?), written }) else written;
                try w.edge(cp, "instantiates", callee);
                try w.instances.put(cp, callee);
            }
        }
    }
}

/// A const chosen per platform or option — `switch (native_os) { .linux => linux.IPPROTO,
/// .macos => struct {…}, else => void }`, or `if (cond) A else B` — has no single shape to map, so
/// each arm becomes a variant node under it, `<cp>.[<label>]` (bracketed like a tuple field's
/// `[0]`, so a path still splits on its dots): `std.c.IPPROTO.[macos].TCP`. The label is the
/// prong's tags (`[linux,emscripten]`, `[else]`) or `[then]`/`[else]` for an `if`; the arm's full
/// condition is its `when` attr. An arm is walked like any const: a container literal's members,
/// an alias, a nested switch/if, or a value. Not a switch/if: nothing.
fn emitVariants(w: *W, ast: *const Ast, n: Ast.Node.Index, cp: []const u8, base_dir: []const u8, depth: u32, rel: []const u8) anyerror!void {
    if (ast.fullSwitch(n)) |sw| {
        for (sw.ast.cases, 0..) |case_node, k| {
            const case = ast.fullSwitchCase(case_node).?;
            const vals = case.ast.values;
            const when = if (vals.len == 0) "else" else try collapse(w.arena, ast.source[ast.tokens.items(.start)[ast.firstToken(vals[0])]..ast.tokens.items(.start)[case.ast.arrow_token]]);
            const label = try armLabel(w, ast, vals, k);
            try emitArm(w, ast, case.ast.target_expr, cp, label, std.mem.trim(u8, when, " "), base_dir, depth, rel);
        }
    } else if (ast.fullIf(n)) |iff| {
        try emitArm(w, ast, iff.ast.then_expr, cp, "then", try typeText(w, ast, iff.ast.cond_expr), base_dir, depth, rel);
        if (iff.ast.else_expr.unwrap()) |e| try emitArm(w, ast, e, cp, "else", "else", base_dir, depth, rel);
    } else if (ast.nodeTag(n) == .@"orelse") {
        // `std.Options.FilePermissions orelse if (is_windows) enum {…} else …`: the option when
        // it is set, else the default (whose own arms are split under `[orelse]`)
        const lhs, const rhs = ast.nodeData(n).node_and_node;
        const opt = try typeText(w, ast, lhs);
        try emitArm(w, ast, lhs, cp, "given", try w.arena.print("{s} != null", .{opt}), base_dir, depth, rel);
        try emitArm(w, ast, rhs, cp, "orelse", try w.arena.print("{s} == null", .{opt}), base_dir, depth, rel);
    }
}

/// A prong's label: its enum tags without the dots, comma-joined (`.linux, .emscripten` →
/// `linux,emscripten`), `else` for the else prong; `arm<k>` when a value is anything else (a
/// range, an expression), whose text stays in the `when` attr.
fn armLabel(w: *W, ast: *const Ast, vals: []const Ast.Node.Index, k: usize) ![]const u8 {
    if (vals.len == 0) return "else";
    var out: std.ArrayList(u8) = .empty;
    for (vals, 0..) |v, i| {
        const src = std.mem.trim(u8, ast.getNodeSource(v), " \t\r\n");
        const tag = if (std.mem.startsWith(u8, src, ".")) src[1..] else src;
        if (tag.len == 0 or !isAliasChain(tag) or std.mem.findScalar(u8, tag, '.') != null) return w.arena.print("arm{d}", .{k});
        if (i > 0) try out.append(w.arena, ',');
        try out.appendSlice(w.arena, tag);
    }
    return out.items;
}

/// One variant: the node `<cp>.[<label>]`, its `when`, and what the arm evaluates to.
fn emitArm(w: *W, ast: *const Ast, expr: Ast.Node.Index, cp: []const u8, label: []const u8, when: []const u8, base_dir: []const u8, depth: u32, rel: []const u8) anyerror!void {
    const name = try w.arena.print("[{s}]", .{label});
    const vp = try w.arena.print("{s}.{s}", .{ cp, name });
    if (w.node_set.contains(vp)) return; // a repeated label (two `arm<k>` cannot collide; tags cannot repeat)
    const loc = try locOf(w, ast, expr, rel);
    try w.attr(vp, "when", when);
    // `impl: { break :impl @import("aes/aesni.zig"); }`: the arm is what its block breaks with
    const value = blockResult(ast, expr) orelse expr;
    if (try emitImport(w, ast, value, ast.getNodeSource(value), vp, name, "pub", false, loc, "", cp, base_dir, depth, rel)) return;
    try w.attr(vp, "loc", loc);
    if (containerKind(ast, value)) |ck| return containerNode(w, ast, value, ck, vp, name, "pub", base_dir, depth, rel);
    const src = std.mem.trim(u8, ast.getNodeSource(value), " \t\r\n");
    if (isAliasChain(src) and !isValueWord(src)) {
        try aliasNode(w, vp, name, "pub", src);
        return;
    }
    try w.node(vp, "const", name, "pub");
    try w.attr(vp, "value", try collapse(w.arena, src));
    try emitVariants(w, ast, value, vp, base_dir, depth + 1, rel);
}

/// The consts a factory's body declares around its `return struct {…}` (`const Block =
/// [BlockCipher.block.block_length]u8;`) are the factory's machinery and are not mapped — except
/// one a public member of the product names (`k1: Block`, `fn initComptime(…) ReturnType`): code
/// using the product reaches it, so it is mapped, private (no code outside the fn can write its
/// name), under `<fn>()` where the product's names resolve. A local mapped so is surface in turn:
/// one its public members name is mapped too (`ReturnType.enum_to_oid: EnumToOid`), until no more.
/// `first_edge` is where the product's own edges start.
fn factoryLocals(w: *W, ast: *const Ast, fn_node: Ast.Node.Index, child: []const u8, first_edge: usize, dir: []const u8, depth: u32, rel: []const u8) !void {
    var buf: [2]Ast.Node.Index = undefined;
    const stmts = ast.blockStatements(&buf, ast.nodeData(fn_node).node_and_node[1]) orelse return;
    var mapped = std.StringHashMap(void).init(w.arena);
    var added = true;
    while (added) {
        added = false;
        for (stmts) |s| {
            const vd = ast.fullVarDecl(s) orelse continue;
            if (ast.tokenTag(vd.ast.mut_token) != .keyword_const) continue;
            const init = vd.ast.init_node.unwrap() orelse continue;
            const name = ast.tokenSlice(vd.ast.mut_token + 1);
            const cp = try w.arena.print("{s}.{s}", .{ child, name });
            if (mapped.contains(cp)) continue;
            if (w.node_set.contains(cp)) continue; // a member of the product really named so
            if (!namedByPublicMember(w, child, first_edge, name, &mapped)) continue;
            try declFacts(w, cp, try locOf(w, ast, s, rel), try docComment(w, ast, s));
            try emitInit(w, ast, init, cp, name, "priv", false, vd.ast.type_node.unwrap(), child, dir, depth + 1, rel);
            try mapped.put(cp, {});
            added = true;
        }
    }
}

/// Does an edge of a public member of `child` (from `first_edge` on) name `name` — as the type,
/// alias target or error set it refers to, or the head of a path through it (`State.rate`)? A
/// local already `mapped` counts as public here: code using the product reaches it.
fn namedByPublicMember(w: *W, child: []const u8, first_edge: usize, name: []const u8, mapped: *const std.StringHashMap(void)) bool {
    for (w.edges.items[first_edge..]) |e| {
        if (!(e.src.len > child.len and std.mem.startsWith(u8, e.src, child) and e.src[child.len] == '.')) continue;
        var p = e.src;
        const public = while (p.len > child.len) : (p = parent(p)) {
            if (w.private_nodes.contains(p) and !mapped.contains(p)) break false;
        } else true;
        if (!public) continue;
        const base = extractBase(e.target);
        const head = base[0 .. std.mem.findScalar(u8, base, '.') orelse base.len];
        if (std.mem.eql(u8, head, name)) return true;
    }
    return false;
}

/// `@import("<module>")` or `@import("<module>").sel` at `cp`, the module not a `.zig` file.
/// An expression on a module (`@import("builtin").mode == .debug`) is a value, not a reference
/// to the module: a const with its initializer. Otherwise it is a MODULE we don't own (std /
/// builtin / root), external, never followed: a `modref`, keyed by this node's path so the name
/// resolves lexically like any other declaration (one file's `uefi = @import("std").os.uefi`
/// must not redefine `uefi` in another file), with the selector kept: `uefi.tables` is
/// `std.os.uefi.tables`.
fn moduleRef(w: *W, cp: []const u8, name: []const u8, vis: []const u8, tgt: []const u8, sel: []const u8, init_src: []const u8, loc: []const u8, doc: []const u8) !void {
    const bare = sel.len == 0;
    try declFacts(w, cp, loc, doc);
    if (!bare and !isAliasChain(sel)) {
        try w.node(cp, "const", name, vis);
        try w.attr(cp, "value", try collapse(w.arena, std.mem.trim(u8, init_src, " \t\r\n")));
        return;
    }
    try w.node(cp, "modref", name, vis);
    try w.imports.put(cp, if (bare) tgt else try w.arena.print("{s}.{s}", .{ tgt, sel }));
    try w.edge(cp, "imports", tgt);
}

/// A selective re-export `pub const X = @import("f").Sel` — follow into `f`, find `Sel`, and place
/// IT (its members, if a container) under `cp`. Selective-only files have no other home, so this is
/// option B's single canonical home, not duplication. The node takes the TARGET's loc/doc (that is
/// where the code lives); `decl_loc`/`decl_doc` are the re-export site, used only as a fallback when
/// the target can't be reached (unparsable file, missing decl, dotted/too-deep selector).
pub fn emitReexport(w: *W, abs: []const u8, sel: []const u8, cp: []const u8, name: []const u8, vis: []const u8, depth: u32, decl_loc: []const u8, decl_doc: []const u8) anyerror!void {
    if (std.mem.findScalar(u8, sel, '.') != null or depth >= MAX_DEPTH) return aliasDecl(w, cp, name, vis, sel, decl_loc, decl_doc);
    const ast = parseChild(w, abs) orelse {
        try declFacts(w, cp, decl_loc, decl_doc);
        return w.node(cp, "nserr", name, vis);
    };
    const found = findDecl(ast, ast.rootDecls(), sel) orelse return aliasDecl(w, cp, name, vis, sel, decl_loc, decl_doc);
    const dir = std.Io.Dir.path.dirname(abs) orelse ".";
    const rel = try relOf(w, abs);
    // `Sel` is defined in this file (not re-imported from another): its names are this file's
    // names, and the rest of the file has no other home yet. Settled after the walk (`scopeFiles`).
    // One home per declaration: selected again (`Ristretto255.Curve` and `Edwards25519` are the
    // same `Edwards25519` of edwards25519.zig), it is an alias of its home (`homeOf`).
    const key = try w.arena.print("{s}\x00{s}", .{ try relOf(w, abs), sel });
    if (try homeOf(w, key, cp, std.mem.eql(u8, vis, "pub"), !std.mem.eql(u8, name, sel))) |home| return aliasDecl(w, cp, name, vis, home, decl_loc, decl_doc);
    const via_import = if (ast.fullVarDecl(found)) |fvd| if (fvd.ast.init_node.unwrap()) |ini| importTarget(ast.getNodeSource(ini)) != null else false else false;
    if (!via_import) try w.deferred.append(w.arena, .{ .sel_path = cp, .abs = abs, .sel = sel, .owner = parent(cp), .depth = depth });

    var fb: [1]Ast.Node.Index = undefined;
    if (ast.fullFnProto(&fb, found)) |proto| {
        try emitFn(w, ast, cp, name, vis, found, &proto, dir, rel, depth, decl_doc);
        return;
    }
    // A followed non-fn target owns its facts from where it is actually declared. Its doc is the
    // target's, falling back to the re-export site's own `///` when the target is undocumented.
    const tgt_loc = try locOf(w, ast, found, rel);
    const found_doc = try docComment(w, ast, found);
    const tgt_doc = if (found_doc.len != 0) found_doc else decl_doc;
    const vd = ast.fullVarDecl(found).?;
    try varFacts(w, ast, vd, cp);
    const init = vd.ast.init_node.unwrap() orelse {
        try declFacts(w, cp, tgt_loc, tgt_doc);
        return w.node(cp, "const", name, vis);
    };
    const isrc = ast.getNodeSource(init);
    if (ast.nodeTag(init) == .error_set_decl) try emitErrMembers(w, cp, isrc); // errmember attrs
    if (importTarget(isrc)) |t2| {
        const isrc_sel = selectorOf(isrc);
        // `@import("f").foo()` — a CALL selector is a computed const, not a followable namespace.
        if (std.mem.findScalar(u8, isrc_sel, '(') != null) {
            try declFacts(w, cp, tgt_loc, tgt_doc);
            return emitInit(w, ast, init, cp, name, vis, isVar(ast, vd), vd.ast.type_node.unwrap(), parent(cp), dir, depth, rel);
        }
        if (std.mem.endsWith(u8, t2, ".zig")) {
            const abs2 = std.Io.Dir.path.resolve(w.arena, &.{ dir, t2 }) catch {
                try declFacts(w, cp, tgt_loc, tgt_doc);
                return w.node(cp, "nserr", name, vis);
            };
            const bare2 = isrc_sel.len == 0;
            if (!bare2) return emitReexport(w, abs2, isrc_sel, cp, name, vis, depth + 1, tgt_loc, tgt_doc);
            return followFile(w, cp, name, vis, abs2, t2, tgt_loc, tgt_doc, depth);
        }
        // A2: a module (`@import("builtin")`) re-exported through a file is what it is when
        // imported directly: a `modref` (or, for an expression on it, a const with its value).
        return moduleRef(w, cp, name, vis, t2, isrc_sel, isrc, tgt_loc, tgt_doc);
    }
    try declFacts(w, cp, tgt_loc, tgt_doc);
    try emitInit(w, ast, init, cp, name, vis, isVar(ast, vd), vd.ast.type_node.unwrap(), parent(cp), dir, depth, rel);
}
