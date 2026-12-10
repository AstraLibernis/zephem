// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! datasheet.zig — the map's datasheet: the index of every usable command in this Zig, for an
//! LLM first and a person second (the owner's purpose, 2026-12-10).
//!
//!   README.md       for an LLM: what the index is, how to read a line, and the file list
//!   <module>.tsv    one line per usable command (public, reachable from the root), in source
//!                   order: path · kind · signature · source · status · summary. A module too
//!                   big for one file is split into one file per sub-namespace.
//!   builtins.tsv    the `@` builtins, from the compiler's own table
//!   OVERVIEW.md     for a person: Zig's own module tree, each module's first doc sentence
//!                   and how many commands of each kind it holds
//!
//! A pointer, not a copy: `source` is the file and line in this Zig's `lib/std/`, where the
//! full signature and doc are; the line carries only the signature and the doc's first
//! sentence. Both are Zig's own text. `status` is what the compiler measured.
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const rel = @import("relation.zig");
const util = @import("util.zig");

pub const columns = [_][]const u8{ "path", "kind", "signature", "source", "status", "summary" };

/// A module file bigger than this is split into one file per sub-namespace,
pub const split_bytes: usize = 512 * 1024;
/// except a sub-namespace smaller than this, which stays in its parent's file.
pub const min_part_bytes: usize = 32 * 1024;

pub const File = struct { name: []const u8, body: []const u8 };

pub const Sheet = struct {
    /// README.md first, then OVERVIEW.md, builtins.tsv and the module files in source order
    files: []const File,
    /// usable commands written (builtins not included)
    commands: usize,
};

/// One usable command.
const Cmd = struct { path: []const u8, kind: []const u8, signature: []const u8, source: []const u8, status: []const u8, summary: []const u8 };

pub fn build(c: Ctx, dir: []const u8) !Sheet {
    const a = c.a;
    const nodes = try rel.load(a, c.io, try util.join(a, dir, "extracted/nodes.tsv"));
    const attrs = try rel.load(a, c.io, try util.join(a, dir, "extracted/attrs.tsv"));
    const edges = try loadOr(c, dir, "extracted/edges.tsv", &.{ "src", "type", "target", "scope" });
    const resolved = try loadOr(c, dir, "extracted/resolved.tsv", &.{ "path", "kind", "detail" });
    const status = try loadOr(c, dir, "extracted/status.tsv", &.{ "path", "status", "n_rows" });
    const builtins = try loadOr(c, dir, "extracted/builtins.tsv", &.{ "name", "params", "sig", "doc", "example" });
    const pinned = std.Io.Dir.cwd().readFileAlloc(c.io, try util.join(a, dir, "PINNED"), a, .unlimited) catch "";

    // the source facts, first value per path
    const attr_names = [_][]const u8{ "loc", "sig", "doc", "type", "value" };
    var facts: [attr_names.len]std.StringHashMap([]const u8) = undefined;
    for (&facts) |*m| m.* = .init(a);
    {
        const ap = attrs.col("path");
        const aa = attrs.col("attr");
        const av = attrs.col("value");
        for (attrs.rows) |r| for (attr_names, 0..) |n, k| if (std.mem.eql(u8, r[aa], n)) {
            const g = try facts[k].getOrPut(r[ap]);
            if (!g.found_existing) g.value_ptr.* = r[av];
        };
    }
    const loc, const sig, const doc, const typ, const val = facts;

    // an alias's or delegate's target, the first one per path
    var target = std.StringHashMap([]const u8).init(a);
    {
        const es = edges.col("src");
        const et = edges.col("type");
        const eg = edges.col("target");
        for (edges.rows) |r| if (std.mem.eql(u8, r[et], "alias") or std.mem.eql(u8, r[et], "delegates")) {
            const g = try target.getOrPut(r[es]);
            if (!g.found_existing) g.value_ptr.* = r[eg];
        };
    }
    // what the compiler reports, first per path
    var reported = std.StringHashMap([]const u8).init(a);
    {
        const rp = resolved.col("path");
        const rd = resolved.col("detail");
        for (resolved.rows) |r| {
            const g = try reported.getOrPut(r[rp]);
            if (!g.found_existing) g.value_ptr.* = r[rd];
        }
    }
    var swept = std.StringHashMap([]const u8).init(a);
    {
        const sp = status.col("path");
        const ss = status.col("status");
        for (status.rows) |r| try swept.put(r[sp], r[ss]);
    }

    const np = nodes.col("path");
    const nk = nodes.col("kind");
    const nv = nodes.col("vis");
    const root = if (nodes.rows.len > 0) nodes.rows[0][np] else "std";
    var vis = std.StringHashMap(bool).init(a);
    var kind_of = std.StringHashMap([]const u8).init(a);
    for (nodes.rows) |r| {
        try vis.put(r[np], std.mem.eql(u8, r[nv], "pub"));
        try kind_of.put(r[np], r[nk]);
    }

    // the top-level modules: a child of the root that is a file or struct, or a fn returning a
    // type (`std.Deque`, whose members are under `std.Deque()`)
    var modules: std.ArrayList([]const u8) = .empty;
    var is_module = std.StringHashMap(void).init(a);
    for (nodes.rows) |r| {
        if (!std.mem.eql(u8, util.parent(r[np]), root) or !std.mem.eql(u8, r[nv], "pub")) continue;
        const k = r[nk];
        const factory = std.mem.eql(u8, k, "fn") and kind_of.contains(try a.print("{s}()", .{r[np]}));
        if (std.mem.eql(u8, k, "ns") or std.mem.eql(u8, k, "struct") or factory) {
            try modules.append(a, r[np]);
            try is_module.put(r[np], {});
        }
    }

    // the usable commands, in source order, then the compiler-only paths
    var cmds: std.ArrayList(Cmd) = .empty;
    for (nodes.rows) |r| {
        const p = r[np];
        if (std.mem.eql(u8, p, root) or !reachable(&vis, p, root)) continue;
        const d = doc.get(p) orelse "";
        try cmds.append(a, .{
            .path = p,
            .kind = r[nk],
            .signature = try signatureOf(a, r[nk], sig.get(p), target.get(p), typ.get(p), reported.get(p), val.get(p)),
            .source = loc.get(p) orelse "",
            .status = statusOf(&swept, &reported, p, d),
            .summary = try firstSentence(a, d),
        });
    }
    {
        const rp = resolved.col("path");
        var seen = std.StringHashMap(void).init(a);
        for (resolved.rows) |r| {
            const p = r[rp];
            if (kind_of.contains(p) or (try seen.getOrPut(p)).found_existing) continue;
            if (!reachable(&vis, p, root)) continue;
            try cmds.append(a, .{ .path = p, .kind = "resolved", .signature = try oneLine(a, reported.get(p).?), .source = "", .status = "verified", .summary = "" });
        }
    }

    // group by module; the root's own members go to the root's file
    var groups = std.StringHashMap(std.ArrayList(Cmd)).init(a);
    var order: std.ArrayList([]const u8) = .empty;
    try order.append(a, root);
    try groups.put(root, .empty);
    for (modules.items) |m| {
        try order.append(a, m);
        try groups.put(m, .empty);
    }
    for (cmds.items) |cmd| {
        const m = moduleOf(cmd.path, root, &is_module);
        try groups.getPtr(m).?.append(a, cmd);
    }

    var files: std.ArrayList(File) = .empty;
    var index: std.ArrayList(u8) = .empty;
    for (order.items) |m| try emit(a, &files, &index, m, groups.get(m).?.items, &kind_of);

    // builtins, from the compiler's own table
    var bt: std.ArrayList(u8) = .empty;
    try bt.appendSlice(a, "name\tkind\tsignature\tsource\tstatus\tsummary\n");
    {
        const bn = builtins.col("name");
        const bs = builtins.col("sig");
        const bd = builtins.col("doc");
        for (builtins.rows) |r| try bt.print(a, "{s}\tbuiltin\t{s}\tlangref\tbuiltin\t{s}\n", .{ r[bn], r[bs], try firstSentence(a, r[bd]) });
    }

    const zig_version = firstLine(pinned);
    var out: std.ArrayList(File) = .empty;
    try out.append(a, .{ .name = "README.md", .body = try readme(a, zig_version, cmds.items.len, builtins.rows.len, index.items, try kindLegend(a, cmds.items)) });
    try out.append(a, .{ .name = "OVERVIEW.md", .body = try overview(a, zig_version, root, order.items, &groups, &doc) });
    try out.append(a, .{ .name = "builtins.tsv", .body = bt.items });
    try out.appendSlice(a, files.items);
    return .{ .files = out.items, .commands = cmds.items.len };
}

/// Write `items` (the commands under `key`) as `<key>.tsv`; when that is over `split_bytes`,
/// `key`'s own members (and its small sub-namespaces) stay in its file and each larger
/// sub-namespace gets its own, split again while it is too big. A part with no sub-namespace to
/// split by stays whole.
fn emit(a: std.mem.Allocator, files: *std.ArrayList(File), index: *std.ArrayList(u8), key: []const u8, items: []const Cmd, kind_of: *const std.StringHashMap([]const u8)) !void {
    const whole = try tsv(a, items);
    var parts = std.StringHashMap(std.ArrayList(Cmd)).init(a);
    var part_order: std.ArrayList([]const u8) = .empty;
    if (whole.len > split_bytes) {
        try parts.put(key, .empty);
        try part_order.append(a, key);
        for (items) |cmd| {
            const k = subKey(cmd.path, key, kind_of);
            const gp = try parts.getOrPut(k);
            if (!gp.found_existing) {
                gp.value_ptr.* = .empty;
                try part_order.append(a, k);
            }
            try gp.value_ptr.append(a, cmd);
        }
    }
    // a small sub-namespace stays with its parent, in source order
    var own: std.ArrayList([]const u8) = .empty;
    if (part_order.items.len > 1) {
        var small = std.StringHashMap(void).init(a);
        for (part_order.items[1..]) |k| if ((try tsv(a, parts.get(k).?.items)).len < min_part_bytes) try small.put(k, {});
        var kept: std.ArrayList(Cmd) = .empty;
        for (items) |cmd| {
            const k = subKey(cmd.path, key, kind_of);
            if (std.mem.eql(u8, k, key) or small.contains(k)) try kept.append(a, cmd);
        }
        parts.getPtr(key).?.* = kept;
        for (part_order.items) |k| if (!small.contains(k)) try own.append(a, k);
    }
    part_order = own;
    if (part_order.items.len <= 1) { // small enough, or nothing (big) to split by
        const name = try a.print("{s}.tsv", .{key});
        try files.append(a, .{ .name = name, .body = whole });
        try index.print(a, "| [{s}]({s}) | {d} |\n", .{ key, name, items.len });
        return;
    }
    for (part_order.items) |k| {
        const sub = parts.get(k).?.items;
        if (std.mem.eql(u8, k, key)) {
            const name = try a.print("{s}.tsv", .{key});
            try files.append(a, .{ .name = name, .body = try tsv(a, sub) });
            try index.print(a, "| [{s}]({s}) | {d} |\n", .{ key, name, sub.len });
        } else try emit(a, files, index, k, sub, kind_of);
    }
}

/// What each `kind` found means, for README: every kind present, most frequent first, with its
/// count. A kind zephem has no description for (a future Zig's) is still listed.
fn kindLegend(a: std.mem.Allocator, cmds: []const Cmd) ![]const u8 {
    const known = [_][2][]const u8{
        .{ "fn", "a function (a `fn` returning `type` is a generic type: call it with the type arguments)" },
        .{ "struct", "a struct type" },
        .{ "enum", "an enum type" },
        .{ "union", "a union type" },
        .{ "opaque", "an opaque type" },
        .{ "ns", "a namespace: a file imported as a struct" },
        .{ "nsref", "a namespace reached through another name" },
        .{ "const", "a constant" },
        .{ "field", "a field of a struct or union; the signature is its type" },
        .{ "tag", "a value of an enum (or a tagged union's tag)" },
        .{ "alias", "another name for something: the signature says `= target`" },
        .{ "resolved", "a value or type the compiler chose for this target (one arm of a per-platform choice); no source line" },
    };
    var counts: std.array_hash_map.String(usize) = .empty; // arena-backed: no deinit
    for (cmds) |x| {
        const g = try counts.getOrPut(a, x.kind);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }
    const Ctx2 = struct {
        vals: []const usize,
        pub fn lessThan(c: @This(), i: usize, j: usize) bool {
            return c.vals[i] > c.vals[j];
        }
    };
    counts.sort(Ctx2{ .vals = counts.values() });
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "\nThe kinds in this version:\n\n| kind | commands | meaning |\n|---|---|---|\n");
    for (counts.keys(), counts.values()) |k, n| {
        var meaning: []const u8 = "(a kind zephem has no description for yet: read the source)";
        for (known) |kv| if (std.mem.eql(u8, kv[0], k)) {
            meaning = kv[1];
        };
        try b.print(a, "| `{s}` | {d} | {s} |\n", .{ k, n, meaning });
    }
    return b.items;
}

/// The signature column: a fn's signature as written; `= target` for an alias; a field's or
/// const's type as written, else what the compiler reports, else its value as written.
fn signatureOf(a: std.mem.Allocator, kind: []const u8, sig: ?[]const u8, target: ?[]const u8, typ: ?[]const u8, reported: ?[]const u8, value: ?[]const u8) ![]const u8 {
    if (sig) |s| return s;
    if (std.mem.eql(u8, kind, "alias")) if (target) |t| return a.print("= {s}", .{t});
    if (typ) |t| return t;
    if (reported) |r| return oneLine(a, r);
    if (value) |v| return clip(a, v, 160);
    return "";
}

/// `deprecated` when Zig's own doc says so; `verified` when the compiler reported this path;
/// otherwise by its nearest swept container: `compiles here` when that compiled on this target
/// (the compiler does not report every member on its own, an enum's values for one), `fails
/// here` when it did not, `unchecked here` when it was not compiled (another target's code, a
/// container the sweep skipped).
fn statusOf(swept: *const std.StringHashMap([]const u8), reported: *const std.StringHashMap([]const u8), path: []const u8, doc: []const u8) []const u8 {
    if (std.mem.startsWith(u8, doc, "Deprecated")) return "deprecated";
    if (reported.contains(path)) return "verified";
    var p = path;
    while (p.len > 0) : (p = util.parent(p)) {
        if (swept.get(p)) |s| {
            if (std.mem.eql(u8, s, "resolved")) return "compiles here";
            if (std.mem.eql(u8, s, "poison")) return "fails here";
            return "unchecked here";
        }
    }
    return "unchecked here";
}

/// The doc's first sentence: up to the first `. ` (or the end), at most 200 bytes.
pub fn firstSentence(a: std.mem.Allocator, doc: []const u8) ![]const u8 {
    const end = if (std.mem.find(u8, doc, ". ")) |k| k + 1 else doc.len;
    return clip(a, doc[0..end], 200);
}

fn clip(a: std.mem.Allocator, s: []const u8, max: usize) ![]const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and (s[cut] & 0xC0) == 0x80) cut -= 1; // not inside a UTF-8 sequence
    return a.print("{s}…", .{s[0..cut]});
}

/// A compiler report on one line (tabs and newlines would break the TSV).
fn oneLine(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.findAny(u8, s, "\t\n") == null) return s;
    const out = try a.dupe(u8, s);
    for (out) |*ch| if (ch.* == '\t' or ch.* == '\n') {
        ch.* = ' ';
    };
    return out;
}

/// `path` and each ancestor below `root` are public (a path with no row, a `()` level, does not hide).
fn reachable(vis: *const std.StringHashMap(bool), path: []const u8, root: []const u8) bool {
    var p = path;
    while (p.len > 0 and !std.mem.eql(u8, p, root)) : (p = util.parent(p)) {
        if (!(vis.get(p) orelse true)) return false;
    }
    return true;
}

/// The top-level module `path` sits in, or `root` for the root's own members.
pub fn moduleOf(path: []const u8, root: []const u8, modules: *const std.StringHashMap(void)) []const u8 {
    var p = path;
    while (true) {
        const up = util.parent(p);
        if (up.len == 0) return root;
        if (std.mem.eql(u8, up, root)) return if (modules.contains(p)) p else root;
        p = up;
    }
}

/// Within a split module `m`: the sub-namespace (a child of `m` that is a container) that
/// `path` sits in, or `m` for its other members.
fn subKey(path: []const u8, m: []const u8, kind_of: *const std.StringHashMap([]const u8)) []const u8 {
    var p = path;
    while (true) {
        const up = util.parent(p);
        if (up.len == 0) return m;
        if (std.mem.eql(u8, up, m)) {
            const k = kind_of.get(p) orelse return m;
            const container = std.mem.eql(u8, k, "ns") or std.mem.eql(u8, k, "struct") or std.mem.eql(u8, k, "union") or std.mem.eql(u8, k, "enum") or std.mem.eql(u8, k, "opaque");
            return if (container and !std.mem.eql(u8, p, path)) p else m;
        }
        p = up;
    }
}

fn tsv(a: std.mem.Allocator, items: []const Cmd) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "path\tkind\tsignature\tsource\tstatus\tsummary\n");
    for (items) |x| try b.print(a, "{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{ x.path, x.kind, x.signature, x.source, x.status, x.summary });
    return b.items;
}

fn loadOr(c: Ctx, dir: []const u8, name: []const u8, cols: []const []const u8) !rel.Table {
    return rel.load(c.a, c.io, try util.join(c.a, dir, name)) catch |e| switch (e) {
        error.FileNotFound => .{ .columns = cols, .rows = &.{}, .a = c.a },
        else => e,
    };
}

fn firstLine(s: []const u8) []const u8 {
    const line = s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
    return if (std.mem.startsWith(u8, line, "zig ")) line[4..] else line;
}

fn readme(a: std.mem.Allocator, zig_version: []const u8, n_cmds: usize, n_builtins: usize, index: []const u8, kinds: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.print(a,
        \\# Everything you can use in Zig {s}
        \\
        \\This is the complete, compiler-measured index of every usable command in Zig {s}'s standard
        \\library ({d} commands) and its `@` builtins ({d}). **If a name is not here, it does not exist in
        \\this version**: do not write it. Generated by `zephem datasheet` from this map.
        \\
        \\## How to read a line
        \\
        \\Each `.tsv` file has one line per command, in source order, tab-separated:
        \\
        \\| column | meaning |
        \\|---|---|
        \\| `path` | the full name to write (`std.mem.copyForwards`) |
        \\| `kind` | what it is: see the kinds below |
        \\| `signature` | Zig's own text: a fn's signature as written, a field's or const's type, or what the compiler reports |
        \\| `source` | file:line in this Zig's `lib/std/`: **read it there for the full signature and doc** |
        \\| `status` | `verified` (the compiler reported it on this target), `compiles here` (its type or module compiled on this target; the compiler does not report this member on its own), `deprecated` (Zig's doc says so: avoid it), `unchecked here` (not compiled on this target, e.g. code for another OS), `fails here` (does not compile on this target) |
        \\| `summary` | the first sentence of Zig's own doc comment, empty when Zig has none |
        \\
        \\{s}
        \\`builtins.tsv` lists the `@` builtins the same way. For a person, [OVERVIEW.md](OVERVIEW.md) groups the modules.
        \\
        \\## Files
        \\
        \\| module | commands |
        \\|---|---|
        \\
    , .{ zig_version, zig_version, n_cmds, n_builtins, kinds });
    try b.print(a, "| [@builtins](builtins.tsv) | {d} |\n", .{n_builtins});

    try b.appendSlice(a, index);
    return b.items;
}

/// For a person: Zig's own module tree, each module's first doc sentence and its counts.
fn overview(a: std.mem.Allocator, zig_version: []const u8, root: []const u8, order: []const []const u8, groups: *const std.StringHashMap(std.ArrayList(Cmd)), doc: *const std.StringHashMap([]const u8)) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.print(a,
        \\# Zig {s} at a glance
        \\
        \\The standard library as Zig arranges it: each module, what it says it is for, and how much
        \\it holds. Every command is listed in the module files ([README.md](README.md)).
        \\
        \\| module | what it is for (Zig's own words) | functions | types | constants | fields & values | other names |
        \\|---|---|---|---|---|---|---|
        \\
    , .{zig_version});
    for (order) |m| {
        var n_fn: usize = 0;
        var n_type: usize = 0;
        var n_const: usize = 0;
        var n_field: usize = 0;
        var n_alias: usize = 0;
        for (groups.get(m).?.items) |x| {
            const k = x.kind;
            if (std.mem.eql(u8, k, "fn")) n_fn += 1 else if (std.mem.eql(u8, k, "struct") or std.mem.eql(u8, k, "enum") or std.mem.eql(u8, k, "union") or std.mem.eql(u8, k, "opaque") or std.mem.eql(u8, k, "ns")) n_type += 1 else if (std.mem.eql(u8, k, "const") or std.mem.eql(u8, k, "resolved")) n_const += 1 else if (std.mem.eql(u8, k, "field") or std.mem.eql(u8, k, "tag")) n_field += 1 else n_alias += 1;
        }
        const what = try util.replaceAll(a, try firstSentence(a, doc.get(m) orelse ""), "|", "\\|"); // a `|` would end the table cell
        const label = if (std.mem.eql(u8, m, root)) try a.print("`{s}` (its own members)", .{m}) else try a.print("`{s}`", .{m});
        try b.print(a, "| {s} | {s} | {d} | {d} | {d} | {d} | {d} |\n", .{ label, what, n_fn, n_type, n_const, n_field, n_alias });
    }
    return b.items;
}
