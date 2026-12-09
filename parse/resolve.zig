// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/resolve.zig — phase 2: place each raw edge target against the walked node set (local ·
//! cross · primitive · module · generic · inline · unresolved), following aliases, factory
//! instances and forwarding factories, then write `edges.tsv`.

const std = @import("std");
const Ast = std.zig.Ast;
const text = @import("text.zig");
const state = @import("state.zig");

const W = state.W;
const extractBase = text.extractBase;
const isInlineContainer = text.isInlineContainer;
const lastDot = text.lastDot;
const parent = text.parent;

/// Hops one edge may take through aliases, factory instances and forwarding factories
/// (`BufSetHashMap` → `StringHashMap` → `std.StringHashMap` → `hash_map.StringHashMap` →
/// `HashMap()`, each lookup costing one); a bound against cycles, not a depth anything needs.
const resolve_fuel: u8 = 16;

const Scope = enum { local, cross, primitive, module, generic, @"inline", unresolved };
const Res = struct { scope: Scope, target: []const u8 };

/// Resolve a bare name in src's lexical scope: try container.name, then walk up the ancestors (from
/// a re-exported Sel, through the file it is declared in: `lexical`).
fn resolveBare(w: *W, container: []const u8, name: []const u8) ?[]const u8 {
    var scope = container;
    while (true) {
        const cand = if (scope.len == 0) name else w.arena.print("{s}.{s}", .{ scope, name }) catch return null;
        if (w.node_set.contains(cand)) return cand;
        // a name of a re-exported file whose home is elsewhere (`Config` in debug_allocator.zig
        // is `std.heap.DebugAllocatorConfig`): it resolves there
        if (w.lexical_names.get(cand)) |home| return home;
        if (scope.len == 0) return null;
        scope = w.lexical.get(scope) orelse parent(scope); // a re-exported Sel continues in its own file
    }
}

/// True if `base` is a comptime type param in scope at `src`: declared by `src` itself (a fn's
/// own `comptime T: type`) or by an ancestor (a factory, whose params cover all of `<fn>()`).
fn isGenericParam(w: *W, src: []const u8, base: []const u8) bool {
    var a = src;
    while (true) {
        const key = w.arena.print("{s}#{s}", .{ a, base }) catch return false;
        if (w.generics.contains(key)) return true;
        if (a.len == 0) return false;
        a = parent(a);
    }
}

/// Is `head`, the first segment of a dotted path written at `src`, a comptime param in scope, or
/// an alias (chain) ending at one?
fn genericHead(w: *W, src: []const u8, container: []const u8, head: []const u8, fuel: u8) bool {
    if (isGenericParam(w, src, head)) return true;
    var node = resolveBare(w, container, head) orelse return false;
    var f = fuel;
    while (f > 0) : (f -= 1) {
        const t = w.aliases.get(node) orelse return false;
        const r = resolve(w, node, t, f - 1);
        switch (r.scope) {
            .generic => return true,
            .local, .cross => node = r.target,
            else => return false,
        }
    }
    return false;
}

/// A resolved node, `local` when it lies inside `container`, else `cross`. `container` is the
/// source's container in the map (its parent), not the file its name was resolved in: a decl
/// re-exported elsewhere resolves names in its own file, but `local` means local on the map (B2).
fn placed(container: []const u8, p: []const u8) Res {
    const inside = std.mem.eql(u8, p, container) or
        (p.len > container.len and container.len > 0 and std.mem.startsWith(u8, p, container) and p[container.len] == '.');
    return Res{ .scope = if (inside) .local else .cross, .target = p };
}

/// `rest` (`.Error`, `.KeyIterator.next`) below the node `b`, following what `b` is defined as when
/// the member is not a node under `b` itself: an alias's target, the type a const built by a call
/// is (`BufSetHashMap = StringHashMap(void)` → `StringHashMap().KeyIterator`), each followed in its
/// own scope. Null when nothing is left to follow or `fuel` runs out.
fn memberOf(w: *W, b: []const u8, rest: []const u8, fuel: u8) ?[]const u8 {
    const direct = w.arena.print("{s}{s}", .{ b, rest }) catch return null;
    if (w.node_set.contains(direct)) return direct;
    if (fuel == 0) return null;
    if (w.aliases.get(b)) |t| {
        const r = resolve(w, b, t, fuel - 1);
        if (r.scope != .local and r.scope != .cross) return null;
        return memberOf(w, r.target, rest, fuel - 1);
    }
    if (w.instances.get(b)) |callee| {
        const r = resolve(w, b, callee, fuel - 1);
        if (r.scope != .local and r.scope != .cross) return null;
        const produced = instanceOf(w, r.target, fuel - 1) orelse return null;
        return memberOf(w, produced, rest, fuel - 1);
    }
    // A node part-way down `rest` defined as something else (`Edwards25519.scalar`, an alias of
    // `Curve25519.scalar`, in `.scalar.CompressedScalar`): continue from there. The deepest such
    // node first, as `resolveRooted` takes the longest prefix.
    var k = rest.len;
    while (lastDot(rest[0..k])) |d| {
        k = d;
        if (k == 0) break;
        const mid = w.arena.print("{s}{s}", .{ b, rest[0..k] }) catch return null;
        if (!w.node_set.contains(mid)) continue;
        if (w.aliases.get(mid) == null and w.instances.get(mid) == null) continue;
        return memberOf(w, mid, rest[k..], fuel - 1);
    }
    return null;
}

/// The node of the type a factory fn returns: `<f>()` when the walk descended it; through an
/// alias of the fn; or, for a factory that forwards (`fn SipHash128() type { return SipHash(…); }`),
/// the type of the one it forwards to.
fn instanceOf(w: *W, f: []const u8, fuel: u8) ?[]const u8 {
    const produced = w.arena.print("{s}()", .{f}) catch return null;
    if (w.node_set.contains(produced)) return produced;
    if (fuel == 0) return null;
    const next = w.aliases.get(f) orelse w.forwards.get(f) orelse return null;
    const r = resolve(w, f, next, fuel - 1);
    if (r.scope != .local and r.scope != .cross) return null;
    return instanceOf(w, r.target, fuel - 1);
}

/// `base` (`head.rest`, not a node itself) through its longest prefix that is: from there,
/// `memberOf`. Null when no prefix resolves or the member is not found that way.
fn resolvePrefixed(w: *W, container: []const u8, base: []const u8, fuel: u8) ?[]const u8 {
    var k = base.len;
    while (std.mem.findScalarLast(u8, base[0..k], '.')) |d| {
        k = d;
        const p = resolveBare(w, container, base[0..k]) orelse continue;
        return memberOf(w, p, base[k..], fuel);
    }
    return null;
}

/// Resolve `full`, a path written from the tree's root (`std.mem.Allocator.Error`). When the path
/// is not a node itself, its longest walked prefix is, and the rest is found from there
/// (`memberOf`: through aliases and factory instances, each in its own scope).
fn resolveRooted(w: *W, src: []const u8, full: []const u8, fuel: u8) ?Res {
    if (w.node_set.contains(full)) return placed(parent(src), full);
    var k = full.len;
    while (std.mem.findScalarLast(u8, full[0..k], '.')) |d| {
        k = d;
        const p = full[0..k];
        if (!w.node_set.contains(p)) continue;
        const t = memberOf(w, p, full[k..], fuel) orelse return null;
        return placed(parent(src), t);
    }
    return null;
}

/// Classify (and where possible canonicalize) one edge target. `fuel` bounds alias-chasing.
pub fn resolve(w: *W, src: []const u8, raw: []const u8, fuel: u8) Res {
    const container = w.lexical.get(src) orelse parent(src); // a re-exported fn resolves in its own file
    const home = parent(src); // where `src` sits in the map: what `local` / `cross` is measured against
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    // an inline/anonymous type in the signature (`error{…}`, `struct {…}`) — no node to point at.
    if (isInlineContainer(trimmed)) return Res{ .scope = .@"inline", .target = trimmed };
    const base = extractBase(raw);
    if (base.len == 0) return Res{ .scope = .unresolved, .target = raw };

    if (std.mem.eql(u8, base, "@This")) return placed(home, container);
    if (base[0] == '@') return Res{ .scope = .unresolved, .target = raw };

    const dotted = std.mem.findScalar(u8, base, '.') != null;
    if (!dotted and std.zig.primitives.isPrimitive(base)) return Res{ .scope = .primitive, .target = base };
    if (!dotted and (std.mem.eql(u8, base, "type") or std.mem.eql(u8, base, "anytype") or
        std.mem.eql(u8, base, "anyopaque") or std.mem.eql(u8, base, "anyerror") or std.mem.eql(u8, base, "noreturn")))
        return Res{ .scope = .primitive, .target = base };

    if (dotted) {
        const head = base[0..std.mem.findScalar(u8, base, '.').?];
        const head_node = resolveBare(w, container, head) orelse "";
        if (w.imports.get(head_node)) |tgt| {
            const full = w.arena.print("{s}{s}", .{ tgt, base[head.len..] }) catch return Res{ .scope = .unresolved, .target = raw };
            // The import is the tree being walked (`std`, or `std.os.uefi` inside std): the rest of
            // the path names a walked node, so resolve it from the root rather than stopping there.
            if (std.mem.eql(u8, tgt, w.root_name) or (std.mem.startsWith(u8, tgt, w.root_name) and tgt.len > w.root_name.len and tgt[w.root_name.len] == '.')) {
                if (resolveRooted(w, src, full, fuel)) |r| return r;
                return Res{ .scope = .unresolved, .target = full };
            }
            // A module outside the tree (`builtin`): keep the whole path, not just its name.
            return Res{ .scope = .module, .target = full };
        }
    }
    if (resolveBare(w, container, base)) |p| return placed(home, p);
    // A member through an alias or a factory instance: `Allocator.Error` (`Allocator` a private
    // alias of `mem.Allocator`), `BufSetHashMap.KeyIterator` (`BufSetHashMap = StringHashMap(void)`).
    if (dotted and fuel > 0) {
        if (resolvePrefixed(w, container, base, fuel - 1)) |p| return placed(home, p);
    }
    // GENERIC PARAM: a comptime param (T/K/V) declared by a factory ancestor — or a path through
    // one (`T.Index`, `Curve.scalar.Scalar` where `Curve` aliases the param): what it names is
    // fixed per instance, so it has no node either.
    if (!dotted and isGenericParam(w, src, base)) return Res{ .scope = .generic, .target = base };
    if (dotted and genericHead(w, src, container, base[0..std.mem.findScalar(u8, base, '.').?], fuel)) return Res{ .scope = .generic, .target = base };
    return Res{ .scope = .unresolved, .target = raw };
}

/// Scope tallies from edge resolution — returned so the caller can report without re-reading.
pub const Stats = struct {
    nodes: usize,
    edges: usize,
    scope: std.EnumArray(Scope, usize),
    passes: usize, // phase-1 walks it took to settle the homes (`runNamed`)
};

/// `passes`: the phase-1 walks it took to settle the homes, reported and returned in Stats.
pub fn resolveEdges(w: *W, root: []const u8, edges_out: []const u8, report: bool, passes: usize) !Stats {
    const io = w.io;
    const ef = try std.Io.Dir.cwd().createFile(io, edges_out, .{});
    defer ef.close(io);
    var ebuf: [1 << 16]u8 = undefined;
    var efw = ef.writer(io, &ebuf);
    const ew = &efw.interface;
    try ew.print("src\ttype\ttarget\tscope\n", .{});
    var counts: std.EnumArray(Scope, usize) = .initFill(0); // by Scope
    for (w.edges.items) |e| {
        // an `imports` edge always reaches out of the tree (a file/module we didn't walk) — its
        // target is a path, not a name to look up, so it never goes through scope resolution.
        const r = if (std.mem.eql(u8, e.etype, "imports"))
            Res{ .scope = Scope.module, .target = e.target }
        else
            resolve(w, e.src, e.target, resolve_fuel);
        counts.getPtr(r.scope).* += 1;
        try ew.print("{s}\t{s}\t{s}\t{s}\n", .{ e.src, e.etype, r.target, @tagName(r.scope) });
    }
    try ew.flush();

    const stats: Stats = .{ .nodes = w.node_set.count(), .edges = w.edges.items.len, .scope = counts, .passes = passes };
    if (!report) return stats;
    var sbuf: [512]u8 = undefined;
    var sfw = std.Io.File.stderr().writerStreaming(io, &sbuf);
    const s = &sfw.interface;
    try s.print("[parse] {s}\n  nodes: {d}   edges: {d}   passes: {d} (walks until every home settled)\n  scope: local {d} · cross {d} · primitive {d} · module {d} · generic {d} · inline {d} · unresolved {d}\n", .{
        root,                         w.node_set.count(),        w.edges.items.len,         passes,
        counts.get(Scope.local),      counts.get(Scope.cross),   counts.get(Scope.primitive),
        counts.get(Scope.module),     counts.get(Scope.generic), counts.get(Scope.@"inline"),
        counts.get(Scope.unresolved),
    });
    try s.flush();
    return stats;
}
