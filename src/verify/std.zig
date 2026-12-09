// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! verify/std.zig — the backward check: read the three streams a SECOND way and prove they
//! reconcile (port of `scripts/verify_std.nu`). No external oracle — the data checks itself; a
//! regeneration this rejects is rejected.
//!
//!   CONNECTED  every non-root node hangs off a real parent
//!   PARTITION  every row is a known kind; for std, no file failed to parse (`nserr`)
//!   INDEX      every index entry is a real node; root span == total rows
//!   ATTRS      every attr keys onto a real node; known attr kinds only
//!   EDGES      every edge starts at a real node; every local/cross edge resolves to a real node
//!   BUILTINS   one row per builtin, each `@`-named once, arity a count or `var`, and every
//!              documented signature is a call of that same builtin
//!
//! Membership is a hash-set lookup (not a per-row scan) — the same discipline the Nushell used.
const std = @import("std");
const stdio = @import("../stdio.zig");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const parse = @import("parse");
const util = @import("../util.zig");
const report = @import("report.zig");

const known_kinds = [_][]const u8{ "ns", "nsref", "nserr", "modref", "struct", "enum", "union", "opaque", "fn", "const", "alias", "field", "tag" };
const known_attrs = [_][]const u8{ "doc", "sig", "value", "type", "when", "loc", "example", "mod", "errmember" };

/// Run the integrity checks against the std datasets in `data_dir`. Returns true iff all pass;
/// prints a per-check report to stderr.
pub fn run(c: Ctx, data_dir: []const u8) !bool {
    return runChecks(c, data_dir, true, false);
}

/// The same checks for a dependency map (`zephem deps`): the tree, attributes, edges and
/// index — everything but the builtins, which exist only for std.
/// The report is printed only if a check fails.
pub fn runShape(c: Ctx, data_dir: []const u8) !bool {
    return runChecks(c, data_dir, false, true);
}

fn runChecks(c: Ctx, data_dir: []const u8, with_builtins: bool, quiet: bool) !bool {
    var er = stdio.stderr().writerStreaming(c.io, try c.a.alloc(u8, 4096));
    defer er.interface.flush() catch {}; // zsnag:ok — progress report only (datasets are written with `try`); a defer cannot return the error
    if (!quiet) return checks(c, data_dir, with_builtins, &er.interface);
    // quiet: collect the report, and show it only if something failed
    var held: std.Io.Writer.Allocating = .init(c.a);
    const ok = try checks(c, data_dir, with_builtins, &held.writer);
    if (!ok) try er.interface.writeAll(held.written());
    return ok;
}

/// The node table every check reads against: its rows, and its paths as a set (the resolution
/// target for every membership check).
const Nodes = struct {
    table: rel.Table,
    set: std.StringHashMap(void),
    path: usize, // column index of `path`
    kind: usize, // column index of `kind`
};

fn checks(c: Ctx, data_dir: []const u8, with_builtins: bool, w: *std.Io.Writer) !bool {
    const a = c.a;
    const table = try rel.load(a, c.io, try join(a, data_dir, "extracted/nodes.tsv"));
    if (table.rows.len == 0) {
        try w.writeAll("verify: ✗ empty node set\n");
        return false;
    }
    var nodes: Nodes = .{ .table = table, .set = .init(a), .path = table.col("path"), .kind = table.col("kind") };
    for (table.rows) |r| try nodes.set.put(r[nodes.path], {});

    var ok = true;
    if (!try connected(w, nodes)) ok = false;
    if (!try partition(a, w, nodes, with_builtins)) ok = false;
    if (!try index(c, w, nodes, data_dir)) ok = false;
    if (!try attrs(c, w, nodes, data_dir)) ok = false;
    if (!try edges(c, w, nodes, data_dir)) ok = false;
    if (with_builtins and !try builtins(c, w, data_dir)) ok = false;

    if (ok) try w.writeAll("VERDICT: ✓ all integrity checks pass\n") else try w.writeAll("VERDICT: ✗ integrity FAILED\n");
    return ok;
}

/// 1. CONNECTED — every non-root node's parent is a node.
fn connected(w: *std.Io.Writer, nodes: Nodes) !bool {
    const root = nodes.table.rows[0][nodes.path];
    var orphans: usize = 0;
    for (nodes.table.rows) |r| {
        const path = r[nodes.path];
        if (std.mem.eql(u8, path, root)) continue;
        const par = parse.parent(path);
        if (par.len == 0) continue;
        if (!nodes.set.contains(par)) orphans += 1;
    }
    try w.print("connected:  {d} nodes\n", .{nodes.table.rows.len});
    return report.count(w, orphans, "orphan(s) — parent path missing", "every node hangs off a real parent");
}

/// 2. PARTITION — every row a known kind (+ by-kind census); for std, every file parsed.
fn partition(a: std.mem.Allocator, w: *std.Io.Writer, nodes: Nodes, with_builtins: bool) !bool {
    var bad_kind: usize = 0;
    for (nodes.table.rows) |r| {
        if (!report.isKnown(&known_kinds, r[nodes.kind])) bad_kind += 1;
    }
    const by_kind = try rel.groupBy(a, nodes.table, "kind");
    try w.print("partition:  {d} distinct kinds\n", .{by_kind.len});
    var ok = try report.count(w, bad_kind, "row(s) with an unknown kind", "every row a known kind");
    // An `nserr` is a file the extractor could not read or parse: everything under it is missing
    // from the map. std always parses with its own release's parser, so for std one is a broken
    // regeneration (an extractor built by a different Zig than the std it read), never a fact.
    if (with_builtins) {
        var nserr: usize = 0;
        for (nodes.table.rows) |r| if (std.mem.eql(u8, r[nodes.kind], "nserr")) {
            if (nserr < 5) try w.print("  ✗ unparsed file: {s}\n", .{r[nodes.path]});
            nserr += 1;
        };
        if (!try report.count(w, nserr, "file(s) failed to parse — their declarations are missing (was the extractor built by the Zig whose std it read?)", "every file parsed")) ok = false;
    }
    return ok;
}

/// 3. INDEX — every entry a real node; root span == total rows.
fn index(c: Ctx, w: *std.Io.Writer, nodes: Nodes, data_dir: []const u8) !bool {
    const ix = try rel.load(c.a, c.io, try join(c.a, data_dir, "derived/index.tsv"));
    const ip = ix.col("path");
    const is = ix.col("span");
    var notreal: usize = 0;
    var max_span: usize = 0;
    for (ix.rows) |r| {
        if (!nodes.set.contains(r[ip])) notreal += 1;
        const s = std.fmt.parseInt(usize, r[is], 10) catch 0;
        if (s > max_span) max_span = s;
    }
    const n = nodes.table.rows.len;
    try w.print("index:      {d} containers\n", .{ix.rows.len});
    const real = try report.count(w, notreal, "index row(s) point at a non-node", "every index entry is a real node");
    const spans = try report.holds(w, max_span == n, "root span {d} != {d} rows", .{ max_span, n }, "root span == total rows");
    return real and spans;
}

/// 4. ATTRS — every attr keys onto a real node; known attr kinds only.
fn attrs(c: Ctx, w: *std.Io.Writer, nodes: Nodes, data_dir: []const u8) !bool {
    const t = try rel.load(c.a, c.io, try join(c.a, data_dir, "extracted/attrs.tsv"));
    const ap = t.col("path");
    const at = t.col("attr");
    var orphan: usize = 0;
    var badk: usize = 0;
    for (t.rows) |r| {
        if (!nodes.set.contains(r[ap])) orphan += 1;
        if (!report.isKnown(&known_attrs, r[at])) badk += 1;
    }
    try w.print("attrs:      {d} rows\n", .{t.rows.len});
    const keyed = try report.count(w, orphan, "attr(s) key onto a missing node", "every attr keys onto a real node");
    const known = try report.count(w, badk, "attr(s) of an unknown kind", "every attr a known kind (doc/sig/value/loc/example)");
    return keyed and known;
}

/// 5. EDGES — start at a real node; every resolved (local/cross) edge points at a real node.
fn edges(c: Ctx, w: *std.Io.Writer, nodes: Nodes, data_dir: []const u8) !bool {
    const t = try rel.load(c.a, c.io, try join(c.a, data_dir, "extracted/edges.tsv"));
    const es = t.col("src");
    const et = t.col("target");
    const esc = t.col("scope");
    var orphan: usize = 0;
    var bad_link: usize = 0;
    for (t.rows) |r| {
        if (!nodes.set.contains(r[es])) orphan += 1;
        const sc = r[esc];
        if (std.mem.eql(u8, sc, "local") or std.mem.eql(u8, sc, "cross")) {
            if (!nodes.set.contains(r[et])) bad_link += 1;
        }
    }
    try w.print("edges:      {d} rows\n", .{t.rows.len});
    const rooted = try report.count(w, orphan, "edge(s) start at a missing node", "every edge starts at a real node");
    const linked = try report.count(w, bad_link, "resolved edge(s) point at a MISSING node — a link lies", "every local/cross edge resolves to a real node — links are valid");
    return rooted and linked;
}

/// 6. BUILTINS — read back the second way: the extractor already cross-checked langref against
/// the compiler's table; this re-derives the row invariants from the file alone.
fn builtins(c: Ctx, w: *std.Io.Writer, data_dir: []const u8) !bool {
    const bt = try rel.load(c.a, c.io, try join(c.a, data_dir, "extracted/builtins.tsv"));
    const bn = bt.col("name");
    const bp = bt.col("params");
    const bs = bt.col("sig");
    var seen = std.StringHashMap(void).init(c.a);
    var bad: usize = 0;
    for (bt.rows) |r| {
        const name = r[bn];
        const dup = (try seen.getOrPut(name)).found_existing;
        const named = name.len > 1 and name[0] == '@';
        const arity_ok = std.mem.eql(u8, r[bp], "var") or (std.fmt.parseInt(u8, r[bp], 10) catch null) != null;
        const sig_ok = r[bs].len == 0 or (std.mem.startsWith(u8, r[bs], name) and r[bs].len > name.len and r[bs][name.len] == '(');
        if (dup or !named or !arity_ok or !sig_ok) bad += 1;
    }
    try w.print("builtins:   {d} rows\n", .{bt.rows.len});
    // an empty table fails as well: the check would otherwise pass on nothing
    return report.holds(w, bt.rows.len > 0 and bad == 0, "{d} malformed builtin row(s)", .{bad}, "every builtin named once, with an arity, its signature a call of itself");
}

const join = util.join;
