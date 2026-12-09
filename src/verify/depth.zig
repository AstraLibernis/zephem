// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! verify/depth.zig — prove the L5 overlay reconciles with the map, read a SECOND way (port of
//! `scripts/verify_depth.nu`). Never trusts status.tsv on its own: re-reads the buckets + the map
//! and checks they reconcile.
//!
//!   PARTITION     each listed container (a status.tsv row) once: resolved, partial (rescued: some decls failed
//!                 alone), poison, private (reached only through a private decl) or skipped;
//!                 poison file == the poison containers + the failing decls of the partial ones
//!   CONSERVATION  Σ status.n_rows (resolved + partial) == rows in resolved.tsv
//!   REGISTRATION  every listed container is a real container in index.tsv
//!   HONEST POISON every reason is a compiler `error:` line or a `timeout after` tag
//!   PRISTINE      no path resolves to two conflicting (kind, detail)
//!   FIELD TYPES   every field type the map prints (lookup.fieldTypes) has the shape of the
//!                 compiler's resolved type: no dropped slice, pointer, optional or array
//!   COVERAGE      (--full) every index container was listed
const std = @import("std");
const stdio = @import("../stdio.zig");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const util = @import("../util.zig");
const parse = @import("parse"); // `parent`: the quote-aware one the map is built with
const report = @import("report.zig");
const lookup = @import("../lookup.zig");
const fieldtype = @import("fieldtype.zig");

/// The overlay's three files and the map's container index, read once.
const Overlay = struct {
    status: rel.Table,
    resolved: rel.Table,
    poison: rel.Table,
    index: rel.Table,
};

pub fn run(c: Ctx, outdir: []const u8, data_dir: []const u8, index_path: []const u8, full: bool) !bool {
    var er = stdio.stderr().writerStreaming(c.io, try c.a.alloc(u8, 4096));
    defer er.interface.flush() catch {}; // zsnag:ok — progress report only (datasets are written with `try`); a defer cannot return the error
    return runTo(c, outdir, data_dir, index_path, full, &er.interface);
}

/// The checks, reported to `w` (the unit tests read the report).
pub fn runTo(c: Ctx, outdir: []const u8, data_dir: []const u8, index_path: []const u8, full: bool, w: *std.Io.Writer) !bool {
    const a = c.a;
    const o: Overlay = .{
        .status = try rel.load(a, c.io, try join(a, outdir, "extracted/status.tsv")),
        .resolved = try rel.load(a, c.io, try join(a, outdir, "extracted/resolved.tsv")),
        .poison = try rel.load(a, c.io, try join(a, outdir, "extracted/poison.tsv")),
        .index = try rel.load(a, c.io, index_path),
    };

    var ok = true;
    var listed = std.StringHashMap(void).init(a); // every container status.tsv names
    if (!try partition(a, w, o, &listed)) ok = false;
    if (!try conservation(w, o)) ok = false;
    if (!try registration(a, w, o)) ok = false;
    if (!try honestPoison(w, o)) ok = false;
    if (!try pristine(a, w, o)) ok = false;
    if (!try fieldTypesAgree(c, w, o.resolved, data_dir)) ok = false;
    if (full and !try coverage(w, o, listed)) ok = false;

    if (ok) try w.writeAll("DEPTH VERDICT: ✓ overlay reconciles with the map\n") else try w.writeAll("DEPTH VERDICT: ✗ reconciliation FAILED\n");
    return ok;
}

/// 1. PARTITION — each container once, in one known bucket; the poison file agrees with the
/// ledger. Fills `listed` with every container status.tsv names (for COVERAGE).
fn partition(a: std.mem.Allocator, w: *std.Io.Writer, o: Overlay, listed: *std.StringHashMap(void)) !bool {
    const sp = o.status.col("path");
    const sst = o.status.col("status");
    var dups: usize = 0;
    var bad_status: usize = 0;
    var n_res: usize = 0;
    var n_part: usize = 0;
    var n_priv: usize = 0;
    var n_skip: usize = 0;
    var status_poison = std.StringHashMap(void).init(a);
    var status_partial = std.StringHashMap(void).init(a);
    for (o.status.rows) |r| {
        const gop = try listed.getOrPut(r[sp]);
        if (gop.found_existing) dups += 1;
        const st = r[sst];
        if (std.mem.eql(u8, st, "resolved")) {
            n_res += 1;
        } else if (std.mem.eql(u8, st, "partial")) {
            n_part += 1;
            try status_partial.put(r[sp], {});
        } else if (std.mem.eql(u8, st, "poison")) {
            try status_poison.put(r[sp], {});
        } else if (std.mem.eql(u8, st, "private")) {
            n_priv += 1;
        } else if (std.mem.eql(u8, st, "skipped")) {
            n_skip += 1;
        } else bad_status += 1;
    }
    const n_poi = status_poison.count();
    // Every poison.tsv row is a `poison` container, or one decl of a `partial` container (its
    // parent); every `poison` container has its row, and every `partial` one at least one decl.
    var set_mismatch = false;
    var pfile_set = std.StringHashMap(void).init(a);
    var partial_with_rows = std.StringHashMap(void).init(a);
    var n_decl_poison: usize = 0;
    const pp = o.poison.col("path");
    for (o.poison.rows) |r| {
        const p = r[pp];
        if (status_poison.contains(p)) {
            try pfile_set.put(p, {});
        } else if (status_partial.contains(parse.parent(p))) {
            try partial_with_rows.put(parse.parent(p), {});
            n_decl_poison += 1;
        } else set_mismatch = true;
    }
    if (pfile_set.count() != status_poison.count() or partial_with_rows.count() != status_partial.count()) set_mismatch = true;
    const n_listed = n_res + n_part + n_poi + n_priv + n_skip;
    const total = o.status.rows.len;
    try w.print("partition:    {d} listed = {d} resolved + {d} partial + {d} poison + {d} private + {d} skipped   ({d} decl poison rows)\n", .{ total, n_res, n_part, n_poi, n_priv, n_skip, n_decl_poison });
    // one ✗ per broken rule, one ✓ only when all of them hold
    if (dups > 0) try w.print("  ✗ {d} container(s) appear twice in status\n", .{dups});
    if (bad_status > 0) try w.print("  ✗ {d} row(s) with an unknown status\n", .{bad_status});
    if (set_mismatch) try w.writeAll("  ✗ poison.tsv ≠ the poison containers plus the failing decls of the partial ones\n");
    if (n_listed != total) try w.writeAll("  ✗ buckets don't sum to the listed containers\n");
    const ok = dups == 0 and bad_status == 0 and !set_mismatch and n_listed == total;
    if (ok) try w.writeAll("  ✓ every container is resolved, partial, poison, private, or skipped; the poison file agrees with the ledger\n");
    return ok;
}

/// 2. CONSERVATION — Σ status.n_rows (resolved + partial) == rows in resolved.tsv.
fn conservation(w: *std.Io.Writer, o: Overlay) !bool {
    const sst = o.status.col("status");
    const sn = o.status.col("n_rows");
    var declared: usize = 0;
    var unreadable: usize = 0;
    for (o.status.rows) |r| {
        if (std.mem.eql(u8, r[sst], "resolved") or std.mem.eql(u8, r[sst], "partial")) {
            declared += std.fmt.parseInt(usize, r[sn], 10) catch {
                unreadable += 1;
                continue;
            };
        }
    }
    const actual = o.resolved.rows.len;
    try w.print("conservation: Σ resolved n_rows = {d}   resolved.tsv rows = {d}\n", .{ declared, actual });
    const readable = try report.count(w, unreadable, "status row(s) with an unreadable n_rows", "every n_rows a number");
    const agrees = try report.holds(w, declared == actual, "row accounting disagrees", .{}, "resolved rows fully accounted to their containers");
    return readable and agrees;
}

/// 3. REGISTRATION — every listed container is a container in index.tsv.
fn registration(a: std.mem.Allocator, w: *std.Io.Writer, o: Overlay) !bool {
    const ip = o.index.col("path");
    var idx_set = std.StringHashMap(void).init(a);
    for (o.index.rows) |r| try idx_set.put(r[ip], {});
    const sp = o.status.col("path");
    var phantom: usize = 0;
    for (o.status.rows) |r| {
        if (!idx_set.contains(r[sp])) phantom += 1;
    }
    try w.print("registration: {d} listed containers vs {d} in index.tsv\n", .{ o.status.rows.len, o.index.rows.len });
    return report.count(w, phantom, "listed path(s) are not containers in the map", "every listed container exists in the map");
}

/// 4. HONEST POISON — every reason is a compiler `error:` line or a `timeout after` tag.
fn honestPoison(w: *std.Io.Writer, o: Overlay) !bool {
    const pr = o.poison.col("reason");
    var dishonest: usize = 0;
    for (o.poison.rows) |r| {
        const reason = r[pr];
        if (std.mem.find(u8, reason, "error:") == null and !std.mem.startsWith(u8, reason, "timeout after")) dishonest += 1;
    }
    try w.print("honest-poison: {d} poison reason(s)\n", .{o.poison.rows.len});
    return report.count(w, dishonest, "reason(s) are neither a compiler error nor a timeout tag", "every poison reason is a compiler error or an explicit timeout");
}

/// 5. PRISTINE — no path resolves to two different (kind, detail).
fn pristine(a: std.mem.Allocator, w: *std.Io.Writer, o: Overlay) !bool {
    const rp = o.resolved.col("path");
    const rk = o.resolved.col("kind");
    const rd = o.resolved.col("detail");
    var facts = std.StringHashMap([]const u8).init(a); // path → "kind\tdetail" (first seen)
    var conflicts: usize = 0;
    for (o.resolved.rows) |r| {
        const fact = try a.print("{s}\t{s}", .{ r[rk], r[rd] });
        const gop = try facts.getOrPut(r[rp]);
        if (gop.found_existing) {
            if (!std.mem.eql(u8, gop.value_ptr.*, fact)) conflicts += 1;
        } else gop.value_ptr.* = fact;
    }
    try w.print("pristine:     {d} distinct resolved paths\n", .{facts.count()});
    return report.count(w, conflicts, "path(s) carry conflicting facts", "no path resolves to two different values");
}

/// 6. FIELD TYPES — every reflected field whose written type the map prints must agree with the
/// compiler (fieldtype.judge): `agrees`, or `hidden` behind a name. A `wrong` one fails the
/// overlay, so a printer that drops part of a type cannot ship. A reflected field the map prints
/// no type for (an arm of a per-platform const, a factory's instance) is counted, not judged.
fn fieldTypesAgree(c: Ctx, w: *std.Io.Writer, resolved: rel.Table, data_dir: []const u8) !bool {
    const a = c.a;
    const attrs = try rel.load(a, c.io, try join(a, data_dir, "extracted/attrs.tsv"));
    const printed = try lookup.fieldTypes(a, attrs);
    const rp = resolved.col("path");
    const rk = resolved.col("kind");
    const rd = resolved.col("detail");
    var n_field: usize = 0;
    var n_agree: usize = 0;
    var n_hidden: usize = 0;
    var n_unprinted: usize = 0;
    var wrong: std.ArrayList([]const u8) = .empty;
    for (resolved.rows) |r| {
        if (!std.mem.eql(u8, r[rk], "field")) continue;
        n_field += 1;
        const p = printed.get(r[rp]) orelse {
            n_unprinted += 1;
            continue;
        };
        switch (fieldtype.judge(p, r[rd])) {
            .agrees => n_agree += 1,
            .hidden => n_hidden += 1,
            .wrong => try wrong.append(a, try a.print("{s}: map prints `{s}`, compiler says `{s}`", .{ r[rp], p, r[rd] })),
        }
    }
    try w.print("field types:  {d} reflected fields = {d} agree + {d} behind a name + {d} wrong + {d} with no printed type\n", .{ n_field, n_agree, n_hidden, wrong.items.len, n_unprinted });
    if (n_field == 0) {
        try w.writeAll("  ✗ no field was reflected — the check would pass on nothing\n");
        return false;
    }
    for (wrong.items[0..@min(wrong.items.len, 10)]) |line| try w.print("  ✗ {s}\n", .{line});
    return report.count(w, wrong.items.len, "printed field type(s) disagree with the compiler", "every printed field type has the compiler's shape");
}

/// 7. COVERAGE (--full) — every container of the map was listed.
fn coverage(w: *std.Io.Writer, o: Overlay, listed: std.StringHashMap(void)) !bool {
    const ip = o.index.col("path");
    var missed: usize = 0;
    for (o.index.rows) |r| {
        if (!listed.contains(r[ip])) missed += 1;
    }
    try w.print("coverage:     {d} listed / {d} map containers\n", .{ o.status.rows.len, o.index.rows.len });
    return report.count(w, missed, "map container(s) never listed", "every container in the map was listed");
}

const join = util.join;
