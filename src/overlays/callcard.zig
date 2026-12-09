// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays/callcard.zig — signatures ⋈ reflection: each fn's written signature beside the
//! compiler's resolved one, and which witness has it, `path · witness · sig · resolved`.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const common = @import("common.zig");
const normPath = common.normPath;
const join = common.join;

pub fn derive(c: Ctx, dir: []const u8) !rel.Table {
    const a = c.a;
    const attrs = try rel.load(a, c.io, try join(a, dir, "extracted/attrs.tsv"));
    const resolved = try rel.load(a, c.io, try join(a, dir, "extracted/resolved.tsv"));

    // sigs: {spath, sig, np}
    const aa = attrs.col("attr");
    const ap = attrs.col("path");
    const av = attrs.col("value");
    var sigs: rel.Builder = .init(a, &.{ "spath", "sig", "np" });
    for (attrs.rows) |r| {
        if (!std.mem.eql(u8, r[aa], "sig")) continue;
        try sigs.add(&.{ r[ap], r[av], normPath(a, r[ap]) });
    }

    // res: fn rows, uniq by path → {rpath, resolved, np}
    const rk = resolved.col("kind");
    var fn_rows: std.ArrayList(rel.Row) = .empty;
    for (resolved.rows) |r| {
        if (std.mem.eql(u8, r[rk], "fn")) try fn_rows.append(a, r);
    }
    const res_fn = try rel.uniqBy(a, rel.Table{ .columns = resolved.columns, .rows = try fn_rows.toOwnedSlice(a), .a = a }, "path");
    const rp = res_fn.col("path");
    const rd = res_fn.col("detail");
    var res: rel.Builder = .init(a, &.{ "rpath", "resolved", "np" });
    for (res_fn.rows) |r| try res.add(&.{ r[rp], r[rd], normPath(a, r[rp]) });

    const joined = try rel.joinOuter(a, try sigs.table(), try res.table(), "np");
    const jsp = joined.col("spath");
    const jsig = joined.col("sig");
    const jrp = joined.col("rpath");
    const jres = joined.col("resolved");
    var out: rel.Builder = .init(a, &.{ "path", "witness", "sig", "resolved" });
    for (joined.rows) |r| {
        const has_s = r[jsp].len != 0;
        const has_r = r[jrp].len != 0;
        const path = if (has_s) r[jsp] else r[jrp];
        const witness = if (has_s and has_r) "both" else if (has_s) "parser-only" else "reflect-only";
        try out.add(&.{ path, witness, r[jsig], r[jres] });
    }
    return rel.sortBy(a, try out.table(), &.{"path"});
}
