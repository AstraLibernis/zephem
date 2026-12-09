// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! lookup_row.zig — the row contract of `lookup.tsv`, in one place: its 20 columns by number,
//! one cell of a row, and a whole row parsed. `lookup.zig` writes rows in this shape; `look`
//! (zlook.zig) and `map` (zmap.zig) read them. Columns are only ever APPENDED, so readers that
//! take a fixed number of leading columns (zcanon) are unaffected. What each column holds is
//! documented in `lookup.zig`.
const std = @import("std");

/// Column numbers.
pub const col = struct {
    pub const path = 0;
    pub const depth = 1;
    pub const kind = 2;
    pub const name = 3;
    pub const n_children = 4;
    pub const detail = 5;
    pub const sig = 6;
    pub const doc = 7;
    pub const rkind = 8;
    pub const rdetail = 9;
    pub const canon = 10;
    pub const ftype = 11;
    pub const fval = 12;
    pub const delegate = 13;
    pub const vis = 14;
    pub const mod = 15;
    pub const aka = 16;
    pub const redirect = 17;
    pub const errmembers = 18;
    pub const arity = 19;
};

/// The header, in column order.
pub const names = [_][]const u8{ "path", "depth", "kind", "name", "n_children", "detail", "sig", "doc", "rkind", "rdetail", "canon", "ftype", "fval", "delegate", "vis", "mod", "aka", "redirect", "errmembers", "arity" };

pub const ncols = names.len;

/// The Nth tab-separated cell of a row ("" if absent).
pub fn field(row: []const u8, n: usize) []const u8 {
    var it = std.mem.splitScalar(u8, row, '\t');
    var i: usize = 0;
    while (it.next()) |f| : (i += 1) if (i == n) return f;
    return "";
}

/// The cells `map` prints, from one row.
pub const Node = struct { path: []const u8, kind: []const u8, name: []const u8, vis: []const u8, sig: []const u8, doc: []const u8, mod: []const u8, errmembers: []const u8, arity: []const u8, rdetail: []const u8, aka: []const u8, ftype: []const u8, fval: []const u8 };

pub fn parse(row: []const u8) Node {
    var f: [ncols][]const u8 = @splat("");
    var it = std.mem.splitScalar(u8, row, '\t');
    var k: usize = 0;
    while (it.next()) |x| : (k += 1) {
        if (k == ncols) break;
        f[k] = x;
    }
    return .{
        .path = f[col.path],
        .kind = f[col.kind],
        .name = f[col.name],
        .sig = f[col.sig],
        .doc = f[col.doc],
        .rdetail = f[col.rdetail],
        .ftype = f[col.ftype],
        .fval = f[col.fval],
        .vis = f[col.vis],
        .mod = f[col.mod],
        .aka = f[col.aka],
        .errmembers = f[col.errmembers],
        .arity = f[col.arity],
    };
}
