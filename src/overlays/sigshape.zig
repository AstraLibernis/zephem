// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays/sigshape.zig — signature-shape classification of every fn signature:
//! `path · first_param · io · generic`.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const join = @import("common.zig").join;

/// The substring inside the FIRST balanced `(...)` group — the parameter list.
fn paramList(sig: []const u8) []const u8 {
    var depth: i32 = 0;
    var started = false;
    var start: usize = 0;
    for (sig, 0..) |ch, i| {
        if (ch == '(') {
            if (!started) {
                started = true;
                depth = 1;
                start = i + 1;
                continue;
            }
            depth += 1;
        } else if (ch == ')') {
            depth -= 1;
            if (depth == 0) return sig[start..i];
        }
    }
    return if (started) sig[start..] else "";
}

/// The first top-level parameter (split the list on depth-0 commas, keep the first), trimmed.
fn firstOf(plist: []const u8) []const u8 {
    var depth: i32 = 0;
    for (plist, 0..) |ch, i| {
        switch (ch) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -= 1,
            ',' => if (depth == 0) return std.mem.trim(u8, plist[0..i], " \t"),
            else => {},
        }
    }
    return std.mem.trim(u8, plist, " \t");
}

fn sliceUntil(s: []const u8, ch: u8) []const u8 {
    return if (std.mem.findScalar(u8, s, ch)) |k| s[0..k] else s;
}

pub fn derive(c: Ctx, dir: []const u8) !rel.Table {
    const a = c.a;
    const attrs = try rel.load(a, c.io, try join(a, dir, "extracted/attrs.tsv"));
    const aa = attrs.col("attr");
    const ap = attrs.col("path");
    const av = attrs.col("value");
    var out: rel.Builder = .init(a, &.{ "path", "first_param", "io", "generic" });
    for (attrs.rows) |r| {
        if (!std.mem.eql(u8, r[aa], "sig")) continue;
        const sig = r[av];
        const plist = paramList(sig);
        const plist_trim = std.mem.trim(u8, plist, " \t");
        const first_param = if (plist_trim.len == 0) "none" else blk: {
            const fp = firstOf(plist);
            const name = std.mem.trim(u8, sliceUntil(fp, ':'), " \t");
            if (std.mem.eql(u8, name, "self") or std.mem.eql(u8, name, "this")) break :blk "self";
            if (std.mem.find(u8, fp, "Allocator") != null) break :blk "allocator";
            break :blk "other";
        };
        // any `Io` in the text, not only the `std.Io` type (PLAN, "Part D — found in the review")
        const io = if (std.mem.find(u8, sig, "Io") != null) "yes" else "no";
        const generic = if (std.mem.find(u8, plist, "comptime ") != null or std.mem.find(u8, plist, "anytype") != null) "yes" else "no";
        try out.add(&.{ r[ap], first_param, io, generic });
    }
    return rel.sortBy(a, try out.table(), &.{"path"});
}
