// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! datasheet.zig — the map's datasheet: what is literally inside Zig's std, readable without
//! running zephem (the owner's decision 1, R4).
//!
//!   table.tsv    one row per declaration, private ones included, in source-tree order, then one
//!                row per path the compiler resolved that no declaration in the source reaches
//!   <module>.md  one page per public top-level module (and `std.md` for the root's own public
//!                members): its public declarations, in source order
//!   README.md    the index of the pages and what each column means
//!
//! The owner's rule: what Zig reports is the fact. Columns that come from Zig (the source or
//! the compiler) are never filtered or rewritten; our own grouping is a separate, labelled
//! column beside them (`same_as`, `related`).
//!
//! Columns of table.tsv:
//!   path · kind · name · vis      the declaration as the source names it (nodes.tsv)
//!   module                        the top-level module it sits in (`std` for the root's own)
//!   loc · sig · doc · paramdoc    from the source (attrs.tsv); paramdoc entries joined by ` ¶ `
//!   zig_kind · zig_reports        what the compiler reports for it (resolved.tsv)
//!   same_as                       OURS: the other paths the compiler reports as this very type
//!                                 (types with a name or a shape only; see `related`)
//!   related                       OURS: what kind of type the compiler reported — named, shape,
//!                                 primitive, error set or anonymous
//!   compiler                      the depth sweep's status for the nearest swept container
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const rel = @import("relation.zig");
const util = @import("util.zig");
const canon = @import("overlays/canon.zig");

pub const columns = [_][]const u8{ "path", "kind", "name", "vis", "module", "loc", "sig", "doc", "paramdoc", "zig_kind", "zig_reports", "same_as", "related", "compiler" };

/// The separator between several values in one cell (paramdoc entries).
pub const multi_sep = " ¶ ";

pub const Page = struct { name: []const u8, body: []const u8 };

pub const Sheet = struct {
    table: rel.Table,
    /// in page-name order; `README.md` first
    pages: []const Page,
};

/// Build the datasheet for the map in `dir`.
pub fn build(c: Ctx, dir: []const u8) !Sheet {
    const a = c.a;
    const nodes = try rel.load(a, c.io, try util.join(a, dir, "extracted/nodes.tsv"));
    const attrs = try rel.load(a, c.io, try util.join(a, dir, "extracted/attrs.tsv"));
    const resolved = try loadOr(c, dir, "extracted/resolved.tsv", &.{ "path", "kind", "detail" });
    const status = try loadOr(c, dir, "extracted/status.tsv", &.{ "path", "status", "n_rows" });

    // the source facts, one value per path (paramdoc: every value, in order)
    var loc = std.StringHashMap([]const u8).init(a);
    var sig = std.StringHashMap([]const u8).init(a);
    var doc = std.StringHashMap([]const u8).init(a);
    var paramdoc = std.StringHashMap([]const u8).init(a);
    {
        const ap = attrs.col("path");
        const aa = attrs.col("attr");
        const av = attrs.col("value");
        for (attrs.rows) |r| {
            const m: ?*std.StringHashMap([]const u8) = if (std.mem.eql(u8, r[aa], "loc")) &loc else if (std.mem.eql(u8, r[aa], "sig")) &sig else if (std.mem.eql(u8, r[aa], "doc")) &doc else null;
            if (m) |map| {
                const g = try map.getOrPut(r[ap]);
                if (!g.found_existing) g.value_ptr.* = r[av];
            } else if (std.mem.eql(u8, r[aa], "paramdoc")) {
                const g = try paramdoc.getOrPut(r[ap]);
                g.value_ptr.* = if (g.found_existing) try a.print("{s}{s}{s}", .{ g.value_ptr.*, multi_sep, r[av] }) else r[av];
            }
        }
    }

    // what the compiler reports, first occurrence per path; and the families of shared types
    const Reported = struct { kind: []const u8, detail: []const u8 };
    var reported = std.StringHashMap(Reported).init(a);
    var families = std.StringHashMap(std.ArrayList([]const u8)).init(a);
    {
        const rp = resolved.col("path");
        const rk = resolved.col("kind");
        const rd = resolved.col("detail");
        for (resolved.rows) |r| {
            const g = try reported.getOrPut(r[rp]);
            if (g.found_existing) continue;
            g.value_ptr.* = .{ .kind = r[rk], .detail = r[rd] };
            if (std.mem.eql(u8, r[rk], "type") and canon.nominal(r[rd])) {
                const f = try families.getOrPut(r[rd]);
                if (!f.found_existing) f.value_ptr.* = .empty;
                try f.value_ptr.append(a, r[rp]);
            }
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
    const nn = nodes.col("name");
    const nv = nodes.col("vis");
    const root = if (nodes.rows.len > 0) nodes.rows[0][np] else "std";

    // the top-level modules: the root's children that are a file or struct, or a fn that
    // returns a type (`std.Deque`, whose members are under `std.Deque()`)
    var modules = std.StringHashMap(void).init(a);
    {
        var paths = std.StringHashMap(void).init(a);
        for (nodes.rows) |r| try paths.put(r[np], {});
        for (nodes.rows) |r| {
            if (!std.mem.eql(u8, util.parent(r[np]), root)) continue;
            const k = r[nk];
            const factory = std.mem.eql(u8, k, "fn") and paths.contains(try a.print("{s}()", .{r[np]}));
            if (std.mem.eql(u8, k, "ns") or std.mem.eql(u8, k, "struct") or factory) try modules.put(r[np], {});
        }
    }

    var out: rel.Builder = .init(a, &columns);
    var nodeset = std.StringHashMap(void).init(a);
    for (nodes.rows) |r| {
        try nodeset.put(r[np], {});
        try out.add(try rowFor(a, .{
            .path = r[np],
            .kind = r[nk],
            .name = r[nn],
            .vis = r[nv],
            .root = root,
            .loc = loc.get(r[np]) orelse "",
            .sig = sig.get(r[np]) orelse "",
            .doc = doc.get(r[np]) orelse "",
            .paramdoc = paramdoc.get(r[np]) orelse "",
            .reported = if (reported.get(r[np])) |x| .{ x.kind, x.detail } else null,
            .families = &families,
            .swept = &swept,
            .modules = &modules,
        }));
    }
    // paths the compiler resolved that no declaration reaches (an arm of a per-platform const):
    // Zig reports them, so they are rows too, kind `resolved`, in the compiler's order
    {
        const rp = resolved.col("path");
        var seen = std.StringHashMap(void).init(a);
        for (resolved.rows) |r| {
            const path = r[rp];
            if (nodeset.contains(path) or (try seen.getOrPut(path)).found_existing) continue;
            const x = reported.get(path).?;
            try out.add(try rowFor(a, .{
                .path = path,
                .kind = "resolved",
                .name = util.lastSeg(path),
                .vis = "pub",
                .root = root,
                .loc = "",
                .sig = "",
                .doc = "",
                .paramdoc = "",
                .reported = .{ x.kind, x.detail },
                .families = &families,
                .swept = &swept,
                .modules = &modules,
            }));
        }
    }
    const table = try out.table();
    return .{ .table = table, .pages = try pages(a, table, root, &modules) };
}

const RowIn = struct {
    path: []const u8,
    kind: []const u8,
    name: []const u8,
    vis: []const u8,
    root: []const u8,
    loc: []const u8,
    sig: []const u8,
    doc: []const u8,
    paramdoc: []const u8,
    reported: ?[2][]const u8,
    families: *const std.StringHashMap(std.ArrayList([]const u8)),
    swept: *const std.StringHashMap([]const u8),
    modules: *const std.StringHashMap(void),
};

fn rowFor(a: std.mem.Allocator, in: RowIn) ![]const []const u8 {
    const zk = if (in.reported) |x| x[0] else "";
    const zr = if (in.reported) |x| x[1] else "";
    // `related` describes a TYPE the compiler reported: the type a declaration is, or a field's
    var related: []const u8 = "";
    var same_as: []const u8 = "";
    if (std.mem.eql(u8, zk, "type") or std.mem.eql(u8, zk, "field")) related = canon.related(zr);
    if (std.mem.eql(u8, zk, "type")) {
        if (in.families.get(zr)) |fam| if (fam.items.len > 1) {
            var buf: std.ArrayList(u8) = .empty;
            for (fam.items) |p| {
                if (std.mem.eql(u8, p, in.path)) continue;
                try buf.print(a, "{s}{s}", .{ if (buf.items.len > 0) ", " else "", p });
            }
            same_as = buf.items;
        };
    }
    return a.dupe([]const u8, &.{ in.path, in.kind, in.name, in.vis, moduleOf(in.path, in.root, in.modules), in.loc, in.sig, in.doc, in.paramdoc, zk, zr, same_as, related, sweptStatus(in.swept, in.path) });
}

/// The top-level module `path` sits in: its ancestor that is a direct child of `root` when
/// that child is a module (`modules`), otherwise `root` (the root's own members: aliases, fns,
/// consts).
pub fn moduleOf(path: []const u8, root: []const u8, modules: *const std.StringHashMap(void)) []const u8 {
    var p = path;
    while (true) {
        const up = util.parent(p);
        if (up.len == 0) return root;
        if (std.mem.eql(u8, up, root)) return if (modules.contains(p)) p else root;
        p = up;
    }
}

/// The depth sweep's status of `path` or its nearest swept ancestor, "" when none was swept.
fn sweptStatus(swept: *const std.StringHashMap([]const u8), path: []const u8) []const u8 {
    var p = path;
    while (p.len > 0) : (p = util.parent(p)) {
        if (swept.get(p)) |s| return s;
    }
    return "";
}

fn loadOr(c: Ctx, dir: []const u8, name: []const u8, cols: []const []const u8) !rel.Table {
    return rel.load(c.a, c.io, try util.join(c.a, dir, name)) catch |e| switch (e) {
        error.FileNotFound => .{ .columns = cols, .rows = &.{}, .a = c.a },
        else => e,
    };
}

// ── pages ────────────────────────────────────────────────────────────────────

/// A page per public top-level module (a direct child of the root, public, a file or struct),
/// one for the root's own public members, and README.md. A page lists the public declarations
/// that can be reached from outside: the row and every ancestor up to the module are public.
fn pages(a: std.mem.Allocator, t: rel.Table, root: []const u8, modules: *const std.StringHashMap(void)) ![]const Page {
    const pc = t.col("path");
    const vc = t.col("vis");
    const mc = t.col("module");

    var vis = std.StringHashMap(bool).init(a);
    for (t.rows) |r| try vis.put(r[pc], std.mem.eql(u8, r[vc], "pub"));

    // the modules with their own page, in source order; the root's page first
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(a, root);
    var has_page = std.StringHashMap(void).init(a);
    try has_page.put(root, {});
    for (t.rows) |r| {
        if (!modules.contains(r[pc]) or !std.mem.eql(u8, r[vc], "pub")) continue;
        try names.append(a, r[pc]);
        try has_page.put(r[pc], {});
    }

    var bodies = std.StringHashMap(std.ArrayList(u8)).init(a);
    var counts = std.StringHashMap(usize).init(a);
    for (names.items) |n| {
        try bodies.put(n, .empty);
        try counts.put(n, 0);
    }
    for (t.rows) |r| {
        if (std.mem.eql(u8, r[pc], root)) continue;
        if (!reachable(&vis, r[pc], root)) continue;
        // the module's own row heads its page; the root page takes the root's other members
        if (has_page.contains(r[pc])) continue; // a module: its page, listed in the index
        const page = if (has_page.contains(r[mc])) r[mc] else root;
        const body = bodies.getPtr(page).?;
        try entry(a, body, t, r);
        counts.getPtr(page).?.* += 1;
    }

    var out: std.ArrayList(Page) = .empty;
    var index: std.ArrayList(u8) = .empty;
    try index.appendSlice(a, readme_head);
    for (names.items) |n| {
        const file = try a.print("{s}.md", .{n});
        try index.print(a, "| [`{s}`]({s}) | {d} |\n", .{ n, file, counts.get(n).? });
        var page: std.ArrayList(u8) = .empty;
        try page.print(a, "# `{s}`\n\n{d} public declarations, in source order. Generated by `zephem datasheet` from this map; every column is in [table.tsv](table.tsv) ([README](README.md)).\n\n", .{ n, counts.get(n).? });
        try page.appendSlice(a, bodies.get(n).?.items);
        try out.append(a, .{ .name = file, .body = page.items });
    }
    try out.insert(a, 0, .{ .name = "README.md", .body = index.items });
    return out.items;
}

/// `path` and each ancestor below `root` are public.
fn reachable(vis: *const std.StringHashMap(bool), path: []const u8, root: []const u8) bool {
    var p = path;
    while (p.len > 0 and !std.mem.eql(u8, p, root)) : (p = util.parent(p)) {
        if (!(vis.get(p) orelse true)) return false; // a path with no row (a `()` level) does not hide
    }
    return true;
}

fn entry(a: std.mem.Allocator, b: *std.ArrayList(u8), t: rel.Table, r: rel.Row) !void {
    const v = struct {
        fn of(tt: rel.Table, rr: rel.Row, name: []const u8) []const u8 {
            return rr[tt.col(name)];
        }
    }.of;
    try b.print(a, "### `{s}` · {s}\n\n", .{ v(t, r, "path"), v(t, r, "kind") });
    if (v(t, r, "sig").len > 0) try b.print(a, "```zig\n{s}\n```\n\n", .{v(t, r, "sig")});
    if (v(t, r, "doc").len > 0) try b.print(a, "{s}\n\n", .{v(t, r, "doc")});
    const pd = v(t, r, "paramdoc");
    if (pd.len > 0) {
        var it = std.mem.splitSequence(u8, pd, multi_sep);
        while (it.next()) |p| {
            const colon = std.mem.find(u8, p, ": ") orelse p.len;
            try b.print(a, "- `{s}`{s}\n", .{ p[0..colon], p[colon..] });
        }
        try b.appendSlice(a, "\n");
    }
    var facts: std.ArrayList(u8) = .empty;
    if (v(t, r, "zig_kind").len > 0) try facts.print(a, "Zig reports: {s} `{s}`", .{ v(t, r, "zig_kind"), v(t, r, "zig_reports") });
    if (v(t, r, "related").len > 0) try facts.print(a, " · related: {s}", .{v(t, r, "related")});
    if (v(t, r, "same_as").len > 0) try facts.print(a, " · same as: {s}", .{v(t, r, "same_as")});
    if (v(t, r, "loc").len > 0) try facts.print(a, "{s}source: {s}", .{ if (facts.items.len > 0) " · " else "", v(t, r, "loc") });
    if (facts.items.len > 0) try b.print(a, "{s}\n\n", .{facts.items});
}

const readme_head =
    \\# The datasheet of this map
    \\
    \\What is literally inside this Zig std, generated by `zephem datasheet` from the map beside
    \\it. Every row of [table.tsv](table.tsv) is a declaration (private ones too) or a path the
    \\compiler resolved for this target. **Zig's own report is the fact**: the columns from the
    \\source and the compiler are never filtered or rewritten. Our own grouping sits beside them
    \\in two labelled columns, `same_as` and `related`.
    \\
    \\| column | from | meaning |
    \\|---|---|---|
    \\| `path`, `kind`, `name`, `vis` | source | the declaration as the source names it; `vis` is `pub` or `priv` |
    \\| `module` | source | the top-level module it sits in |
    \\| `loc`, `sig`, `doc` | source | file:line, the signature as written, the `///` doc |
    \\| `paramdoc` | source | `///` docs inside the parameter list, `name: doc`, several joined by ` ¶ ` |
    \\| `zig_kind`, `zig_reports` | compiler | what the compiler reports: a type, a fn type, a field's type, a value |
    \\| `same_as` | ours | other paths the compiler reports as this very type (named and shape types only) |
    \\| `related` | ours | the kind of type reported: `named`, `shape`, `primitive`, `error set`, `anonymous` |
    \\| `compiler` | depth sweep | status of the nearest swept container: `resolved`, `partial`, `poison`, `private`, `skipped` |
    \\
    \\One page per public top-level module lists its public declarations in source order:
    \\
    \\| page | public declarations |
    \\|---|---|
    \\
;
