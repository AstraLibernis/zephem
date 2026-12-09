// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays/doccov.zig — the doc-coverage census: every node and whether it carries a `doc`,
//! `path · kind · documented`.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const join = @import("common.zig").join;

pub fn derive(c: Ctx, dir: []const u8) !rel.Table {
    const a = c.a;
    const nodes = try rel.load(a, c.io, try join(a, dir, "extracted/nodes.tsv"));
    const attrs = try rel.load(a, c.io, try join(a, dir, "extracted/attrs.tsv"));

    var documented = std.StringHashMap(void).init(a);
    const aa = attrs.col("attr");
    const ap = attrs.col("path");
    for (attrs.rows) |r| {
        if (std.mem.eql(u8, r[aa], "doc")) try documented.put(r[ap], {});
    }
    const np_ = nodes.col("path");
    const nk = nodes.col("kind");
    var out: rel.Builder = .init(a, &.{ "path", "kind", "documented" });
    for (nodes.rows) |r| {
        try out.add(&.{ r[np_], r[nk], if (documented.contains(r[np_])) "yes" else "no" });
    }
    return rel.sortBy(a, try out.table(), &.{"path"});
}
