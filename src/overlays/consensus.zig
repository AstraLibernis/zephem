// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays/consensus.zig — the parse-vs-reflect census: every declaration, and whether the
//! parser read it, the compiler ran it, or both, `path · origin · owner`.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const util = @import("../util.zig");
const common = @import("common.zig");
const normPath = common.normPath;
const join = common.join;

pub fn derive(c: Ctx, dir: []const u8) !rel.Table {
    const a = c.a;
    const nodes_raw = try rel.load(a, c.io, try join(a, dir, "extracted/nodes.tsv"));
    const resolved_raw = try rel.load(a, c.io, try join(a, dir, "extracted/resolved.tsv"));

    // nodes: decls/containers only (drop field/tag and `()` factory members), keyed by norm-path.
    const nk = nodes_raw.col("kind");
    const np_ = nodes_raw.col("path");
    var nodes: rel.Builder = .init(a, &.{ "ppath", "np" });
    for (nodes_raw.rows) |r| {
        if (std.mem.eql(u8, r[nk], "field") or std.mem.eql(u8, r[nk], "tag")) continue;
        if (std.mem.findScalar(u8, r[np_], '(') != null) continue;
        try nodes.add(&.{ r[np_], normPath(a, r[np_]) });
    }

    const res_uniq = try rel.uniqBy(a, resolved_raw, "path");
    const rp = res_uniq.col("path");
    const rk = res_uniq.col("kind");
    var res: rel.Builder = .init(a, &.{ "cpath", "np" });
    for (res_uniq.rows) |r| {
        // a census of decls: reflected fields are dropped, as the map's fields are above
        if (std.mem.eql(u8, r[rk], "field")) continue;
        try res.add(&.{ r[rp], normPath(a, r[rp]) });
    }

    const joined = try rel.joinOuter(a, try nodes.table(), try res.table(), "np");
    const jpp = joined.col("ppath");
    const jcp = joined.col("cpath");
    var out: rel.Builder = .init(a, &.{ "path", "origin", "owner" });
    for (joined.rows) |r| {
        const has_p = r[jpp].len != 0;
        const has_c = r[jcp].len != 0;
        const path = if (has_p) r[jpp] else r[jcp];
        const origin = if (has_p and has_c) "read+run" else if (has_c) "run-only" else "read-only";
        try out.add(&.{ path, origin, util.dottedParent(path) });
    }
    return rel.sortBy(a, try out.table(), &.{"path"});
}
