// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! diff/load.zig — one side of the comparison, read from a map folder's TSV files.
const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const rel = @import("../relation.zig");
const util = @import("../util.zig");
const model = @import("model.zig");
const Side = model.Side;
const lessThan = model.lessThan;

/// Build a side from the two core TSV texts (the shape used by the tests).
pub fn loadSideBytes(a: std.mem.Allocator, nodes_tsv: []const u8, attrs_tsv: []const u8) !Side {
    const nodes = try rel.loadBytes(a, nodes_tsv);
    const attrs = try rel.loadBytes(a, attrs_tsv);
    var side: Side = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    for (nodes.rows) |row| {
        const path = nodes.cell(row, "path");
        try side.decls.put(a, path, .{ .name = nodes.cell(row, "name"), .kind = nodes.cell(row, "kind"), .vis = nodes.cell(row, "vis") });
        try paths.append(a, path);
    }
    for (attrs.rows) |row| {
        const attr = attrs.cell(row, "attr");
        const is_sig = std.mem.eql(u8, attr, "sig");
        const is_doc = std.mem.eql(u8, attr, "doc");
        if (!is_sig and !is_doc) continue;
        if (side.decls.getPtr(attrs.cell(row, "path"))) |d| {
            if (is_sig) d.sig = attrs.cell(row, "value") else d.doc = attrs.cell(row, "value");
        }
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    side.paths = paths.items;
    return side;
}

/// Add the optional datasets to a side (either text may be empty = absent).
pub fn loadExtrasBytes(a: std.mem.Allocator, side: *Side, builtins_tsv: []const u8, resolved_tsv: []const u8) !void {
    if (builtins_tsv.len > 0) {
        const t = try rel.loadBytes(a, builtins_tsv);
        var names: std.ArrayList([]const u8) = .empty;
        for (t.rows) |row| {
            const name = t.cell(row, "name");
            try side.builtins.put(a, name, .{ .sig = t.cell(row, "sig"), .doc = t.cell(row, "doc") });
            try names.append(a, name);
        }
        std.mem.sort([]const u8, names.items, {}, lessThan);
        side.builtin_names = names.items;
    }
    if (resolved_tsv.len > 0) {
        const t = try rel.loadBytes(a, resolved_tsv);
        var paths: std.ArrayList([]const u8) = .empty;
        for (t.rows) |row| {
            const path = t.cell(row, "path");
            const gop = try side.resolved.getOrPut(a, path);
            if (gop.found_existing) continue; // resolved.tsv repeats some fn/type paths
            gop.value_ptr.* = .{ .kind = t.cell(row, "kind"), .detail = t.cell(row, "detail") };
            try paths.append(a, path);
        }
        std.mem.sort([]const u8, paths.items, {}, lessThan);
        side.resolved_paths = paths.items;
    }
}

/// Add the `alias` and `delegates` edges of edges.tsv to a side (empty text = absent). A path
/// carries at most one such edge in the data; should one carry two, the first row wins.
pub fn loadAliasesBytes(a: std.mem.Allocator, side: *Side, edges_tsv: []const u8) !void {
    if (edges_tsv.len == 0) return;
    const t = try rel.loadBytes(a, edges_tsv);
    var paths: std.ArrayList([]const u8) = .empty;
    for (t.rows) |row| {
        const edge = t.cell(row, "type");
        if (!std.mem.eql(u8, edge, "alias") and !std.mem.eql(u8, edge, "delegates")) continue;
        const src = t.cell(row, "src");
        const gop = try side.aliases.getOrPut(a, src);
        if (gop.found_existing) continue;
        gop.value_ptr.* = .{ .edge = edge, .target = t.cell(row, "target"), .scope = t.cell(row, "scope") };
        try paths.append(a, src);
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    side.alias_paths = paths.items;
}

fn readOptional(c: Ctx, dir: []const u8, rel_path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(c.io, try util.join(c.a, dir, rel_path), c.a, .unlimited) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

/// Build a side from a map folder.
pub fn loadSide(c: Ctx, dir: []const u8) !Side {
    const nodes = try std.Io.Dir.cwd().readFileAlloc(c.io, try util.join(c.a, dir, "extracted/nodes.tsv"), c.a, .unlimited);
    const attrs = try std.Io.Dir.cwd().readFileAlloc(c.io, try util.join(c.a, dir, "extracted/attrs.tsv"), c.a, .unlimited);
    var side = try loadSideBytes(c.a, nodes, attrs);
    try loadExtrasBytes(c.a, &side, try readOptional(c, dir, "extracted/builtins.tsv"), try readOptional(c, dir, "extracted/resolved.tsv"));
    try loadAliasesBytes(c.a, &side, try readOptional(c, dir, "extracted/edges.tsv"));
    return side;
}
