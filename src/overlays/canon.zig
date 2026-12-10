// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays/canon.zig — dedup/dealias families: every path whose reflected type shares a nominal
//! identity with another path's, `path · canon · match` (`match`: `named` or `shape`, see
//! `match`). Feeds `lookup.tsv`'s `canon` column.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const join = @import("common.zig").join;

/// How two paths share a type, the `match` column: `named` when the type has a name of its own
/// (`std.Io.File`), `shape` when the type only describes a form, a pointer, optional, array,
/// slice, function or vector of something. Both are what the compiler reports: paths of one
/// shape ARE one type to Zig (16 handles are all `*anyopaque`), and the label only says so
/// (D2). Nothing is dropped for being a shape.
pub fn match(id: []const u8) []const u8 {
    if (id.len > 0 and (id[0] == '*' or id[0] == '?' or id[0] == '[')) return "shape";
    if (std.mem.startsWith(u8, id, "fn ") or std.mem.startsWith(u8, id, "fn(") or std.mem.startsWith(u8, id, "@Vector(")) return "shape";
    return "named";
}

/// The datasheet's `related` label for a type the compiler reports: `primitive` (`u8`,
/// `usize`, `c_int`, `anyopaque`, …), `error set`, `anonymous` (a struct/enum/union/opaque with
/// no name of its own), `shape` or `named` (see `match`). Every type gets one; it describes the
/// type Zig reported and never replaces it.
pub fn related(id: []const u8) []const u8 {
    if (std.mem.startsWith(u8, id, "error{")) return "error set";
    inline for (.{ "__struct", "__enum", "__union", "__opaque" }) |m| {
        if (std.mem.find(u8, id, m) != null) return "anonymous";
    }
    if (isPrimitiveId(id)) return "primitive";
    return match(id);
}

/// A nominal/relocatable identity worth deduping — excludes bare primitives, error sets, anon markers.
pub fn nominal(id: []const u8) bool {
    if (std.mem.startsWith(u8, id, "error{")) return false;
    inline for (.{ "__struct", "__enum", "__union", "__opaque" }) |m| {
        if (std.mem.find(u8, id, m) != null) return false;
    }
    return !isPrimitiveId(id);
}

fn isPrimitiveId(id: []const u8) bool {
    const fixed = [_][]const u8{ "void", "anyopaque", "anyerror", "anyframe", "bool", "type", "noreturn", "comptime_int", "comptime_float", "isize", "usize" };
    for (fixed) |k| if (std.mem.eql(u8, k, id)) return true;
    // [uif][0-9]+  (i32, u8, f64 …)
    if (id.len >= 2 and (id[0] == 'u' or id[0] == 'i' or id[0] == 'f')) {
        var all_digits = true;
        for (id[1..]) |ch| if (ch < '0' or ch > '9') {
            all_digits = false;
            break;
        };
        if (all_digits) return true;
    }
    // c_[a-z]+  (c_int, c_uint …)
    if (std.mem.startsWith(u8, id, "c_") and id.len > 2) {
        var all_lower = true;
        for (id[2..]) |ch| if (ch < 'a' or ch > 'z') {
            all_lower = false;
            break;
        };
        if (all_lower) return true;
    }
    return false;
}

pub fn derive(c: Ctx, dir: []const u8) !rel.Table {
    const a = c.a;
    const resolved = try rel.load(a, c.io, try join(a, dir, "extracted/resolved.tsv"));
    const kp = resolved.col("kind");
    const dp = resolved.col("detail");
    const pp = resolved.col("path");

    // types with a nominal identity, and how many paths share each identity
    var counts = std.StringHashMap(usize).init(a);
    var types: std.ArrayList(rel.Row) = .empty;
    for (resolved.rows) |r| {
        if (!std.mem.eql(u8, r[kp], "type")) continue;
        if (!nominal(r[dp])) continue;
        try types.append(a, r);
        const gop = try counts.getOrPut(r[dp]);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    var out: rel.Builder = .init(a, &.{ "path", "canon", "match" });
    for (types.items) |r| {
        if ((counts.get(r[dp]) orelse 0) > 1) try out.add(&.{ r[pp], r[dp], match(r[dp]) });
    }
    return rel.sortBy(a, try out.table(), &.{ "canon", "path" });
}
