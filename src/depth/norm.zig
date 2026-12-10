// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth/norm.zig — volatile bytes normalized out of the sweep's output so a rebuild is stable:
//! anonymous-type disambiguators in rows (`__struct_1234` → `__struct`), and in poison reasons
//! the absolute toolchain path (`<std_dir>/…` → `std/…`), the scratch file (`<gen>`), and the
//! line/column inside the generated file.
const std = @import("std");
const util = @import("../util.zig");

/// Strip the volatile anonymous-type disambiguator digits: `__struct_1234` → `__struct` (kind
/// marker kept). Covers struct/union/enum/opaque.
pub fn normRow(a: std.mem.Allocator, line: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var i: usize = 0;
    while (i < line.len) {
        if (matchAnonPrefix(line[i..])) |kind_len| {
            // "__<kind>_" then digits — emit "__<kind>", skip the "_<digits>"
            const kw_end = i + kind_len; // index of the '_' before digits
            try out.writer.writeAll(line[i..kw_end]);
            i = kw_end + 1; // skip '_'
            while (i < line.len and line[i] >= '0' and line[i] <= '9') i += 1;
        } else {
            try out.writer.writeByte(line[i]);
            i += 1;
        }
    }
    return out.writer.buffered();
}

/// If `s` starts with `__<kind>_<digit>`, return the byte length of `__<kind>` (up to but not
/// including the trailing `_`). Else null.
fn matchAnonPrefix(s: []const u8) ?usize {
    inline for (.{ "struct", "union", "enum", "opaque" }) |kw| {
        const pat = "__" ++ kw ++ "_";
        if (std.mem.startsWith(u8, s, pat) and s.len > pat.len and s[pat.len] >= '0' and s[pat.len] <= '9') {
            return 2 + kw.len; // "__" + kw, excludes the trailing '_'
        }
    }
    return null;
}

/// The compiler's first `error:` line (trimmed), else the first non-empty line, else "" (the
/// caller substitutes a stable `exit N`).
pub fn firstErrorLine(stderr: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |ln| {
        if (std.mem.find(u8, ln, "error:") != null) return std.mem.trim(u8, ln, " \t\r");
    }
    var l2 = std.mem.splitScalar(u8, stderr, '\n');
    while (l2.next()) |ln| {
        const t = std.mem.trim(u8, ln, " \t\r");
        if (t.len != 0) return t;
    }
    return "";
}

/// Render a poison reason location-independent: the scratch file → `<gen>`, the std dir → `std/`.
/// Separators are compared and written as `/`, so a Windows sweep (`C:\…\std\x.zig:1:2: error`)
/// yields the same rows as a Linux one; only the leading location is touched, never the message.
/// The generated file's own struct name (`root source file struct 'x-2-12-7'`) is ours too: it
/// moved with the rescue's chunk numbering (Windows `x-2-12-7`, Linux `x-2-6-7` for one fact)
/// and with the warm compiler that ran it, so it is written `'<gen>'` as well (lab E77).
pub fn normReason(a: std.mem.Allocator, reason: []const u8, std_dir: []const u8, rfile: []const u8) []const u8 {
    const r0 = slashLocation(a, reason);
    const std_prefix = a.print("{s}/", .{slashed(a, std_dir)}) catch return r0;
    const s1 = util.replaceAll(a, r0, slashed(a, rfile), "<gen>") catch r0;
    const base = std.Io.Dir.path.basename(slashed(a, rfile));
    const stem = if (std.mem.endsWith(u8, base, ".zig")) base[0 .. base.len - 4] else base;
    const quoted = a.print("'{s}'", .{stem}) catch return dropGenLocation(a, util.replaceAll(a, s1, std_prefix, "std/") catch s1);
    const s2 = if (stem.len > 0) util.replaceAll(a, s1, quoted, "'<gen>'") catch s1 else s1;
    return dropGenLocation(a, util.replaceAll(a, s2, std_prefix, "std/") catch s2);
}

/// The line of a compiler error location `loc` (`<path>:L:C`, everything before `": error: "`)
/// when `<path>` is the generated file `file`, else null. Separators compare equal either way:
/// on Windows the compiler prints `C:\…\scratch\p-0-0-3.zig` for the file written as
/// `C:\…/scratch/p-0-0-3.zig`, and a byte comparison never matched (C1: every failing probe
/// batch was halved down to solo runs).
pub fn genLine(loc: []const u8, file: []const u8) ?usize {
    if (loc.len <= file.len or loc[file.len] != ':') return null;
    for (loc[0..file.len], file) |x, y| {
        const xs = if (x == '\\') '/' else x;
        const ys = if (y == '\\') '/' else y;
        if (xs != ys) return null;
    }
    const rest = loc[file.len + 1 ..];
    const end = std.mem.findScalar(u8, rest, ':') orelse rest.len;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch null;
}

/// `s` with every `\` turned into `/`; `s` itself when it has none (or on OOM).
fn slashed(a: std.mem.Allocator, s: []const u8) []const u8 {
    if (std.mem.findScalar(u8, s, '\\') == null) return s;
    const out = a.dupe(u8, s) catch return s;
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// The leading `path:L:C` of a compiler error line (everything before the first `": "`) with its
/// separators slashed; the message after it is left exactly as the compiler wrote it.
fn slashLocation(a: std.mem.Allocator, reason: []const u8) []const u8 {
    const end = std.mem.find(u8, reason, ": ") orelse return reason;
    const loc = slashed(a, reason[0..end]);
    if (loc.ptr == reason.ptr) return reason;
    return a.print("{s}{s}", .{ loc, reason[end..] }) catch reason;
}

/// `<gen>:32:55: error: …` → `<gen>: error: …`. The line and column point into the generated
/// wrapper, not into std, so they carry no information about the container — but they move
/// whenever the template changes. Adding a three-line licence header to `reflect/resolve.zig`
/// shifted all 891 of them and broke `depth --check` with no change to what was poisoned.
/// Locations inside std (`std/…/x.zig:12:3`) are real and are kept.
fn dropGenLocation(a: std.mem.Allocator, reason: []const u8) []const u8 {
    const head = "<gen>:";
    if (!std.mem.startsWith(u8, reason, head)) return reason;
    var i = head.len;
    var colons: usize = 0;
    while (i < reason.len and colons < 2) : (i += 1) {
        const ch = reason[i];
        if (ch == ':') {
            colons += 1;
        } else if (!std.ascii.isDigit(ch)) return reason; // not `L:C:` — leave it alone
    }
    if (colons < 2) return reason;
    return a.print("{s}{s}", .{ head, reason[i..] }) catch reason;
}
