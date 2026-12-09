// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! diff/signature.zig — signatures compared the way a caller feels them: formatting folded
//! away, then parsed into parameters and return type, and a difference classified by how it fails.
const std = @import("std");
const sigmod = @import("../sig.zig");
const model = @import("model.zig");
const SigChange = model.SigChange;

/// A signature with runs of whitespace collapsed to one space and a trailing comma before
/// `)` removed — the two ways `zig fmt` rewrites a signature without changing it.
pub fn normalizeSig(a: std.mem.Allocator, sig: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (sig) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n') {
            pending_space = out.items.len > 0;
            continue;
        }
        if (pending_space) {
            // No space before a closer or a comma, nor after an opener; otherwise one space.
            const last = out.items[out.items.len - 1];
            const after_opener = last == '(' or last == '[' or last == '{';
            if (!after_opener and ch != ')' and ch != ']' and ch != '}' and ch != ',') try out.append(a, ' ');
            pending_space = false;
        }
        if (ch == ')' and out.items.len > 0 and out.items[out.items.len - 1] == ',') _ = out.pop();
        try out.append(a, ch);
    }
    return out.items;
}

pub fn sigEqlNormalized(a: std.mem.Allocator, x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null and y == null) return true;
    if (x == null or y == null) return false;
    const nx = normalizeSig(a, x.?) catch return false;
    const ny = normalizeSig(a, y.?) catch return false;
    return std.mem.eql(u8, nx, ny);
}

/// A parsed signature: parameter names, parameter types and the return type, as written.
pub const SigShape = struct {
    names: []const []const u8,
    types: []const []const u8,
    ret: []const u8,
};

/// Parse `fn name(a: T, comptime b: U) R` into its parts (prose inside the parameter list is
/// removed first, see sig.zig). Returns null when the text is not shaped like a fn signature.
pub fn parseSig(a: std.mem.Allocator, raw: []const u8) ?SigShape {
    const text = sigmod.split(a, raw).sig;
    const open = std.mem.find(u8, text, "(") orelse return null;
    // The matching close paren at depth 0.
    var depth: usize = 0;
    var close: ?usize = null;
    for (text[open..], open..) |ch, i| {
        switch (ch) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -|= 1;
                if (depth == 0) {
                    close = i;
                    break;
                }
            },
            else => {},
        }
    }
    const end = close orelse return null;
    var names: std.ArrayList([]const u8) = .empty;
    var types: std.ArrayList([]const u8) = .empty;
    var seg_start = open + 1;
    depth = 0;
    var i = open + 1;
    while (i <= end) : (i += 1) {
        const ch = text[i];
        if (i < end) switch (ch) {
            '(', '[', '{' => {
                depth += 1;
                continue;
            },
            ')', ']', '}' => {
                depth -|= 1;
                continue;
            },
            else => {},
        };
        if (i == end or (ch == ',' and depth == 0)) {
            const seg = std.mem.trim(u8, text[seg_start..i], " \t\n");
            seg_start = i + 1;
            if (seg.len == 0) continue; // trailing comma
            // `name: Type`, with `comptime`/`noalias` qualifiers before the name; `...` is varargs.
            if (findColonAtDepth0(seg)) |colon| {
                var name = std.mem.trim(u8, seg[0..colon], " ");
                while (std.mem.findScalarLast(u8, name, ' ')) |sp| name = std.mem.trim(u8, name[sp + 1 ..], " ");
                names.append(a, name) catch return null;
                types.append(a, std.mem.trim(u8, seg[colon + 1 ..], " ")) catch return null;
            } else {
                names.append(a, "") catch return null;
                types.append(a, seg) catch return null;
            }
        }
    }
    return .{ .names = names.items, .types = types.items, .ret = std.mem.trim(u8, text[end + 1 ..], " ") };
}

fn findColonAtDepth0(seg: []const u8) ?usize {
    var depth: usize = 0;
    for (seg, 0..) |ch, i| switch (ch) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -|= 1,
        ':' => if (depth == 0) return i,
        else => {},
    };
    return null;
}

/// The error-set part and the payload of a return type (`Allocator.Error!void` → both;
/// `!void` → inferred set + payload; `void` → none + payload).
fn splitReturn(ret: []const u8) struct { err: []const u8, payload: []const u8 } {
    var depth: usize = 0;
    for (ret, 0..) |ch, i| switch (ch) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -|= 1,
        '!' => if (depth == 0) return .{ .err = ret[0..i], .payload = ret[i + 1 ..] },
        else => {},
    };
    return .{ .err = "", .payload = ret };
}

/// Classify how `new_sig` differs from `old_sig` for a caller of the old one.
pub fn classify(a: std.mem.Allocator, old_sig: []const u8, new_sig: []const u8) SigChange {
    const o = parseSig(a, old_sig) orelse return .other;
    const n = parseSig(a, new_sig) orelse return .other;
    if (o.types.len != n.types.len) return .arity;
    var same_types = true;
    for (o.types, n.types) |x, y| if (!std.mem.eql(u8, x, y)) {
        same_types = false;
    };
    if (same_types) {
        if (std.mem.eql(u8, o.ret, n.ret)) {
            for (o.names, n.names) |x, y| if (!std.mem.eql(u8, x, y)) return .names;
            return .format;
        }
        const ro = splitReturn(o.ret);
        const rn = splitReturn(n.ret);
        return if (std.mem.eql(u8, ro.payload, rn.payload)) .error_set else .return_type;
    }
    // Same multiset of types in a different order?
    const used = a.alloc(bool, n.types.len) catch return .types;
    @memset(used, false);
    var all_found = true;
    outer: for (o.types) |x| {
        for (n.types, 0..) |y, j| {
            if (!used[j] and std.mem.eql(u8, x, y)) {
                used[j] = true;
                continue :outer;
            }
        }
        all_found = false;
        break;
    }
    return if (all_found) .order else .types;
}
