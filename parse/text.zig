// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/text.zig — pure helpers over source text: path segments (`parent`, quote-aware), the
//! whitespace/escape forms a TSV cell needs, and the small readers that pick a name, an import
//! target or a type's base name out of text as written. No walk state, no Ast.

const std = @import("std");
const Ast = std.zig.Ast;
// zsnag:allow R011 — compiled by every supported Zig (see compat.zig); it keeps std names that exist in all of them, even where the newest deprecates them.

// ── dotted paths ────────────────────────────────────────────────────────────
// The one place a map path is split at its dots. A `.` inside a `@"…"` quoted name is part of
// the name, not a separator: 2,259 std paths hold one (`std.@"buf_map.zig"`,
// `Version.@"HTTP/1.1"`). Everything that splits a path (the walker, the index, `src/`'s lookup,
// overlays, depth sweep and diff) goes through these, so they cannot disagree.

/// Iterates the separator dots of a path: those outside a `@"…"` quoted name.
const Dots = struct {
    s: []const u8,
    j: usize = 0,
    inq: bool = false,

    fn next(it: *Dots) ?usize {
        while (it.j < it.s.len) {
            const j = it.j;
            const c = it.s[j];
            it.j += 1;
            if (it.inq) {
                if (c == '"') it.inq = false;
            } else if (c == '"') {
                it.inq = true;
            } else if (c == '.') return j;
        }
        return null;
    }
};

/// The last `.` in `s` outside a `@"…"` quoted name (where a dot is part of the name).
pub fn lastDot(s: []const u8) ?usize {
    var it: Dots = .{ .s = s };
    var last: ?usize = null;
    while (it.next()) |j| last = j;
    return last;
}

/// The `n`th (1-based) separator `.` in `s`, or null when it has fewer.
pub fn nthDot(s: []const u8, n: usize) ?usize {
    var it: Dots = .{ .s = s };
    var k: usize = 0;
    while (it.next()) |j| {
        k += 1;
        if (k == n) return j;
    }
    return null;
}

/// Everything before the last separator dot (`std.@"buf_map.zig"` → `std`), or "" for a
/// one-segment path. Unlike `parent`, a trailing `()` is kept: this is the dotted grouping.
pub fn dottedParent(path: []const u8) []const u8 {
    return if (lastDot(path)) |k| path[0..k] else "";
}

/// The last dotted segment, the leaf name (`std.@"buf_map.zig"` → `@"buf_map.zig"`).
pub fn lastSeg(path: []const u8) []const u8 {
    return if (lastDot(path)) |k| path[k + 1 ..] else path;
}

/// Logical depth: each separator `.` is one level, and each `()` factory marker outside a quoted
/// name is ALSO one level (`std.ArrayList()` is a child of the fn `std.ArrayList`).
pub fn pathDepth(path: []const u8) u32 {
    var d: u32 = 0;
    var in_quote = false;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const c = path[i];
        if (c == '"') {
            in_quote = !in_quote;
        } else if (in_quote) {
            continue;
        } else if (c == '.') {
            d += 1;
        } else if (c == '(' and i + 1 < path.len and path[i + 1] == ')') {
            d += 1;
            i += 1;
        }
    }
    return d;
}

/// The parent path in the tree. A `<fn>()` factory container's parent is the fn it descends from
/// (drop the trailing `()`); otherwise `dottedParent`.
pub fn parent(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, "()")) return path[0 .. path.len - 2];
    return dottedParent(path);
}

pub fn segmentsOf(path: []const u8) usize {
    var n: usize = 0;
    var p = path;
    while (p.len > 0) : (n += 1) p = parent(p);
    return n;
}

pub fn collapse(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    const buf = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var pending = false;
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (n > 0) pending = true;
        } else {
            if (pending) {
                buf[n] = ' ';
                n += 1;
                pending = false;
            }
            buf[n] = c;
            n += 1;
        }
    }
    return buf[0..n];
}

/// Escape a code snippet for one TSV cell — `\` `\t` `\r` `\n` → two chars — so a multi-line test
/// body survives as a single row (collapse would destroy its formatting).
pub fn escapeTsv(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var n: usize = 0;
    for (s) |c| n += switch (c) {
        '\\', '\t', '\r', '\n' => @as(usize, 2),
        else => 1,
    };
    const buf = try arena.alloc(u8, n);
    var i: usize = 0;
    for (s) |c| {
        const e: ?u8 = switch (c) {
            '\\' => '\\',
            '\t' => 't',
            '\r' => 'r',
            '\n' => 'n',
            else => null,
        };
        if (e) |x| {
            buf[i] = '\\';
            buf[i + 1] = x;
            i += 2;
        } else {
            buf[i] = c;
            i += 1;
        }
    }
    return buf[0..i];
}

/// `s` without its `//` comments (to the end of each line). A `//` inside a string or character
/// literal is kept.
pub fn stripComments(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.find(u8, s, "//") == null) return s;
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var quote: u8 = 0; // the open literal's delimiter, or 0
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < s.len) {
                out[n] = c;
                out[n + 1] = s[i + 1];
                n += 2;
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '/' and i + 1 < s.len and s[i + 1] == '/') {
            while (i < s.len and s[i] != '\n') i += 1;
            if (i < s.len) {
                out[n] = '\n';
                n += 1;
            }
            continue;
        }
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

/// The leading identifier of `t` — a `@"…"` quoted name, or the run of identifier chars — dropping
/// any trailing comment/whitespace.
pub fn leadingIdent(t: []const u8) []const u8 {
    if (std.mem.startsWith(u8, t, "@\"")) {
        const close = std.mem.findScalarPos(u8, t, 2, '"') orelse return t;
        return t[0 .. close + 1];
    }
    var j: usize = 0;
    while (j < t.len and (std.ascii.isAlphanumeric(t[j]) or t[j] == '_')) j += 1;
    return t[0..j];
}

pub fn importTarget(src: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, src, " \t\r\n");
    if (!std.mem.startsWith(u8, t, "@import(")) return null;
    const o = std.mem.findScalar(u8, t, '"') orelse return null;
    const rest = t[o + 1 ..];
    const c = std.mem.findScalar(u8, rest, '"') orelse return null;
    return rest[0..c];
}

/// The selector after `@import("f").` — e.g. `@import("x.zig").Foo` → `Foo`.
pub fn selectorOf(src: []const u8) []const u8 {
    const t = std.mem.trim(u8, src, " \t\r\n");
    const close = std.mem.findScalar(u8, t, ')') orelse return "";
    var s = std.mem.trim(u8, t[close + 1 ..], " \t\r\n");
    if (s.len > 0 and s[0] == '.') s = s[1..];
    return s;
}

pub fn isAliasChain(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') continue;
        // a quoted segment, `crc.@"CRC-32/ISO-HDLC"`, is a name like any other
        if (c == '@' and i > 0 and s[i - 1] == '.') if (quotedEnd(s, i)) |e| {
            i = e - 1;
            continue;
        };
        return false;
    }
    return true;
}

/// Past the `@"…"` identifier starting at `s[i]`, or null when there is none.
fn quotedEnd(s: []const u8, i: usize) ?usize {
    if (i + 1 >= s.len or s[i] != '@' or s[i + 1] != '"') return null;
    const close = std.mem.findScalarPos(u8, s, i + 2, '"') orelse return null;
    return close + 1;
}

/// Peel a type expression down to the leading referenced name: `[]const u8`→`u8`,
/// `[N]Elem`→`Elem`, `[]align(4) u8`→`u8`, `?Node.Index`→`Node.Index`, `ArrayList(u8)`→`ArrayList`,
/// `@This()`→`@This`. "" if none. A `[…]` group (array length, sentinel) and an `align(…)` /
/// `addrspace(…)` qualifier hold values, not the referenced type, so they are skipped whole.
pub fn extractBase(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '[') {
            i = skipGroup(s, i, '[', ']');
            continue;
        }
        // start of an identifier or @builtin
        if (std.ascii.isAlphabetic(s[i]) or s[i] == '_' or s[i] == '@') {
            var j = i + 1;
            while (j < s.len) {
                if (std.ascii.isAlphanumeric(s[j]) or s[j] == '_' or s[j] == '.') {
                    j += 1;
                } else if (s[j] == '@' and s[j - 1] == '.') { // `OptionalHeader.@"PE32+"`
                    j = quotedEnd(s, j) orelse break;
                } else break;
            }
            const word = s[i..j];
            // decoration keywords are not the referenced type — skip and keep scanning
            if (std.mem.eql(u8, word, "const") or std.mem.eql(u8, word, "volatile") or
                std.mem.eql(u8, word, "allowzero") or std.mem.eql(u8, word, "comptime") or
                std.mem.eql(u8, word, "error"))
            {
                i = j;
                continue;
            }
            if (std.mem.eql(u8, word, "align") or std.mem.eql(u8, word, "addrspace")) {
                var k = j;
                while (k < s.len and s[k] == ' ') k += 1;
                if (k < s.len and s[k] == '(') {
                    i = skipGroup(s, k, '(', ')');
                    continue;
                }
            }
            return word;
        }
        i += 1;
    }
    return "";
}

/// The index just past the group that opens at `s[start]`, nesting included (or `s.len`).
fn skipGroup(s: []const u8, start: usize, open: u8, close: u8) usize {
    var depth: usize = 0;
    var i = start;
    while (i < s.len) : (i += 1) {
        if (s[i] == open) depth += 1 else if (s[i] == close) {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return s.len;
}

/// True when `raw` is an anonymous container literal in type position — `struct {…}`,
/// `enum(u8) {…}`, `union(enum) {…}`, `opaque {…}`, `error{…}` (optionally `extern`/`packed`).
/// The leading keyword is what marks it, NOT the mere presence of `{`: `Tuple(&.{u8})` and
/// `meta.Int(.{…})` carry a brace but reference a real decl, so they must resolve, not bucket as inline.
pub fn isInlineContainer(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.findScalar(u8, s, '{') == null) return false;
    var t = s;
    for ([_][]const u8{ "extern ", "packed " }) |q| {
        if (std.mem.startsWith(u8, t, q)) {
            t = std.mem.trimStart(u8, t[q.len..], " \t");
            break;
        }
    }
    for ([_][]const u8{ "struct", "enum", "union", "opaque", "error" }) |kw| {
        if (std.mem.startsWith(u8, t, kw)) {
            const rest = t[kw.len..];
            if (rest.len == 0) return false; // bare keyword, no body
            return rest[0] == '{' or rest[0] == ' ' or rest[0] == '(';
        }
    }
    return false;
}

/// The keyword values an initializer can be that read like a name but alias nothing.
pub fn isValueWord(s: []const u8) bool {
    for ([_][]const u8{ "null", "undefined", "true", "false", "unreachable" }) |k| if (std.mem.eql(u8, s, k)) return true;
    return false;
}
