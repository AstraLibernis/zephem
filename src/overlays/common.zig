// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays/common.zig — what more than one overlay needs.
const std = @import("std");
const util = @import("../util.zig");

/// Strip Zig keyword-quoting: `@"type"` → `type` (so the parser's quoted path and the compiler's
/// bare name compare equal). Fast path: only rewrite when a `@"` actually appears.
pub fn normPath(a: std.mem.Allocator, p: []const u8) []const u8 {
    if (std.mem.find(u8, p, "@\"") == null) return p;
    var out = a.alloc(u8, p.len) catch return p;
    var n: usize = 0;
    var i: usize = 0;
    while (i < p.len) {
        if (i + 1 < p.len and p[i] == '@' and p[i + 1] == '"') {
            i += 2;
            while (i < p.len and p[i] != '"') : (i += 1) {
                out[n] = p[i];
                n += 1;
            }
            if (i < p.len) i += 1; // skip closing quote
        } else {
            out[n] = p[i];
            n += 1;
            i += 1;
        }
    }
    return out[0..n];
}

pub const join = util.join;
