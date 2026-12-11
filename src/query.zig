// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Outcome of a read-only query, so the dispatcher can set a meaningful exit code.
//!
//! Every query path used to exit 0 — a hit, a miss, a garbage path, and "the lookup table does
//! not exist at all" were indistinguishable to any caller. A consumer could not tell "no
//! results" from "this tool is not working", which for a map that claims to be the sole source
//! of std truth is the difference between an answer and a silent absence of one.
const std = @import("std");

pub const Outcome = enum(u8) {
    /// Found what was asked for.
    hit = 0,
    /// Ran correctly; nothing matched.
    miss = 1,
    /// Bad invocation — unknown subcommand, missing argument.
    usage = 2,
    /// The map or lookup table is absent or unreadable. NOT the same as a miss.
    unavailable = 3,

    pub fn code(o: Outcome) u8 {
        return @backingInt(o);
    }
};

/// Is `path` platform-specific binding code the caller did not ask for?
///
/// `std.c.*` (libc and per-OS C bindings) and `std.os.*` (linux, windows, uefi, wasi, …) hold
/// thousands of decls — syscall numbers, ioctl constants, per-OS struct fields — that match
/// ordinary words (`args`, `sleep`, `copy`) and crowd out the portable API. Such hits are
/// ranked after it and counted in the header, never hidden. A query that names the platform
/// (`linux mmap`, `darwin`, `wasi args`) opts back in: a term EQUAL to the segment after
/// `std.os`/`std.c` (`linux` in `std.os.linux.mmap`) keeps its normal rank. Equal, not
/// contained: in `std.c.COPYFILE` that segment is the decl itself, and `copy` must not opt in.
///
/// `terms` are pre-lowercased.
pub fn platformDemoted(path: []const u8, terms: []const []const u8) bool {
    const is_c = std.mem.startsWith(u8, path, "std.c.") or std.mem.eql(u8, path, "std.c");
    const is_os = std.mem.startsWith(u8, path, "std.os.") or std.mem.eql(u8, path, "std.os");
    if (!is_c and !is_os) return false;
    // the platform part: `std.os.linux` / `std.c.darwin` — the first segment after the prefix
    const head_len = if (is_c) "std.c".len else "std.os".len;
    const seg_end = if (path.len > head_len + 1) std.mem.findScalarPos(u8, path, head_len + 1, '.') orelse path.len else path.len;
    const platform = path[0..seg_end];
    const segment = platform[head_len + @intFromBool(platform.len > head_len) ..];
    for (terms) |t| if (std.ascii.eqlIgnoreCase(segment, t)) return false;
    return true;
}

// ── case-insensitive search, shared by `look` and `map` ─────────────────────────

const V = @Vector(32, u8);

inline fn lo(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}
inline fn matchAt(hay: []const u8, pos: usize, needle: []const u8) bool {
    var j: usize = 1;
    while (j < needle.len and lo(hay[pos + j]) == needle[j]) j += 1;
    return j == needle.len;
}

/// Position of the first case-insensitive occurrence of `needle` (pre-lowercased) in `hay`.
/// SIMD scan: load 32 bytes at the term's first byte and 32 at its last, compare each to both
/// cases (vpcmpeqb), and verify in full only where both match.
pub fn ciFind(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (hay.len < needle.len) return null;
    const k = needle.len - 1; // the last byte: tested in the same compare as the first (E4)
    const f = needle[0];
    const fu: u8 = if (f >= 'a' and f <= 'z') f - 32 else f;
    const l = needle[k];
    const lu: u8 = if (l >= 'a' and l <= 'z') l - 32 else l;
    const last = hay.len - needle.len;
    const sl: V = @splat(f);
    const su: V = @splat(fu);
    const el: V = @splat(l);
    const eu: V = @splat(lu);
    var i: usize = 0;
    // A position is a candidate only where the first AND the last byte of the term match: one
    // byte alone lets a common letter through every few bytes, and each is verified in full.
    while (i + k + 32 <= hay.len) : (i += 32) {
        const head: V = hay[i..][0..32].*;
        const tail: V = hay[i + k ..][0..32].*;
        const mh: u32 = @as(u32, @bitCast(head == sl)) | @as(u32, @bitCast(head == su));
        const mt: u32 = @as(u32, @bitCast(tail == el)) | @as(u32, @bitCast(tail == eu));
        var mask: u32 = mh & mt;
        while (mask != 0) {
            const pos = i + @ctz(mask);
            if (matchAt(hay, pos, needle)) return pos;
            mask &= mask - 1;
        }
    }
    while (i <= last) : (i += 1) {
        if (lo(hay[i]) == f and matchAt(hay, i, needle)) return i;
    }
    return null;
}

/// Case-insensitive substring (needle pre-lowercased).
pub fn ciContains(hay: []const u8, needle: []const u8) bool {
    return ciFind(hay, needle) != null;
}

/// Position, at or after `from`, of a `\n` that is followed by `key` and has the byte `mark`
/// standing `dist` bytes after it. SIMD scan: the newline and the mark are tested in the same
/// 32-byte compare, and the key is compared only where both stand.
fn lineStart(bytes: []const u8, from: usize, key: []const u8, dist: usize, mark: u8) ?usize {
    const nl: V = @splat('\n');
    const mk: V = @splat(mark);
    var i = from;
    while (i + dist + 32 <= bytes.len) : (i += 32) {
        const head: V = bytes[i..][0..32].*;
        const tail: V = bytes[i + dist ..][0..32].*;
        var mask: u32 = @as(u32, @bitCast(head == nl)) & @as(u32, @bitCast(tail == mk));
        while (mask != 0) : (mask &= mask - 1) {
            const pos = i + @ctz(mask);
            if (std.mem.eql(u8, bytes[pos + 1 ..][0..key.len], key)) return pos;
        }
    }
    while (i + dist < bytes.len) : (i += 1) {
        if (bytes[i] == '\n' and bytes[i + dist] == mark and std.mem.eql(u8, bytes[i + 1 ..][0..key.len], key)) return i;
    }
    return null;
}

/// The data row of the table `bytes` whose first column is exactly `key`, or null. A data row
/// starts right after a `\n` (so the header is never one) and its first column ends at a tab.
pub fn rowByKey(bytes: []const u8, key: []const u8) ?[]const u8 {
    if (key.len == 0) return null;
    const start = (lineStart(bytes, 0, key, key.len + 1, '\t') orelse return null) + 1;
    const end = std.mem.findScalarPos(u8, bytes, start, '\n') orelse bytes.len;
    return bytes[start..end];
}

/// The data rows of a table that start with `prefix`, in the table's order, without visiting
/// the rows that do not. An empty prefix gives no rows.
pub const RowsFrom = struct {
    bytes: []const u8,
    prefix: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8, prefix: []const u8) RowsFrom {
        return .{ .bytes = bytes, .prefix = prefix };
    }

    pub fn next(r: *RowsFrom) ?[]const u8 {
        if (r.prefix.len == 0) return null;
        const n = r.prefix.len;
        const start = (lineStart(r.bytes, r.pos, r.prefix, n, r.prefix[n - 1]) orelse {
            r.pos = r.bytes.len;
            return null;
        }) + 1;
        const end = std.mem.findScalarPos(u8, r.bytes, start, '\n') orelse r.bytes.len;
        r.pos = end;
        return r.bytes[start..end];
    }
};

/// Case-insensitive whole-name equality (term pre-lowercased), ignoring a builtin's `@`.
pub fn exactName(name: []const u8, term: []const u8) bool {
    const n = if (name.len > 0 and name[0] == '@' and (term.len == 0 or term[0] != '@')) name[1..] else name;
    return n.len == term.len and ciContains(n, term);
}

/// `s` lowercased (ASCII), as every search term is before matching.
pub fn lower(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const d = try a.alloc(u8, s.len);
    for (s, 0..) |c, i| d[i] = lo(c);
    return d;
}

/// Cut `s` to at most `max` bytes on a CODEPOINT boundary, marking the cut with `…`. An
/// unmarked raw byte slice let a partial value read as a complete one (797 resolved types ran
/// past the 140-byte cut, `std.Build.RunError` showed 10 of its 41 members looking whole), and
/// could split a multibyte character in half. Prefer zlook's `renderResolved` for error sets.
pub fn truncMarked(a: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1; // back off continuation bytes
    return a.print("{s}…", .{s[0..end]}) catch s[0..end];
}

pub fn allContain(hay: []const u8, terms: []const []const u8) bool {
    for (terms) |t| if (!ciContains(hay, t)) return false;
    return true;
}

/// Does ONE alternative name in `aka` (the lookup's `, `-joined list) contain every term?
///
/// An alternative name ranks like the path because it is a name the caller would write
/// (`ArrayList append` → `Aligned().append`). A name through a platform arm
/// (`std.posix.system.[else].[linux].mmap`) is not writable, so it is shown but never ranks:
/// otherwise `linux` in the arm lifts `std.c.mmap` level with `std.os.linux.mmap`. Terms must
/// meet in one name, not be gathered across several.
pub fn akaContains(aka: []const u8, terms: []const []const u8) bool {
    var it = std.mem.splitSequence(u8, aka, ", ");
    while (it.next()) |name| {
        if (std.mem.find(u8, name, ".[") != null) continue;
        if (allContain(name, terms)) return true;
    }
    return false;
}

/// How well one row answers `terms` (pre-lowercased), for `look` and `map find` alike:
/// 0 its name is the one term (`args` → `Args`; a builtin's `@` is ignored unless the term
/// carries one) · 1 its name holds every term · 2 its path does, or one alternative name the
/// caller could write (`ArrayList append` → `Aligned().append`) · 3 the terms are elsewhere in
/// the row.
pub fn rank(name: []const u8, path: []const u8, aka: []const u8, terms: []const []const u8) u8 {
    if (terms.len == 1 and exactName(name, terms[0])) return 0;
    if (allContain(name, terms)) return 1;
    if (allContain(path, terms) or akaContains(aka, terms)) return 2;
    return 3;
}

/// What orders the hits of `look` and `map find`.
pub const Score = struct {
    rank: u8,
    priv: bool,
    /// A std.c/std.os binding the query did not name (`platformDemoted`).
    plat: bool,
    plen: usize,

    pub fn of(name: []const u8, path: []const u8, aka: []const u8, vis: []const u8, terms: []const []const u8) Score {
        return .{ .rank = rank(name, path, aka, terms), .priv = std.mem.eql(u8, vis, "priv"), .plat = platformDemoted(path, terms), .plen = path.len };
    }

    /// Public before private at every tier (a private helper whose name holds the terms cannot
    /// be called from outside its file, so it must not outrank real API), then the portable API
    /// before platform bindings, then the rank, then the shorter path.
    pub fn before(a: Score, b: Score) bool {
        if (a.priv != b.priv) return !a.priv;
        if (a.plat != b.plat) return !a.plat;
        if (a.rank != b.rank) return a.rank < b.rank;
        return a.plen < b.plen;
    }
};

/// The data rows of a lookup table (its header skipped) that hold every term, in table order.
/// One pass: the table is searched for the first term, and only a row where it occurs is cut
/// out and checked for the other terms, so a row without it is never looked at on its own
/// (E4; the same rows as splitting into rows and calling `allContain` on each, held by
/// query_test). Terms are pre-lowercased and hold no newline.
pub const Rows = struct {
    buf: []const u8,
    terms: []const []const u8,
    /// Always the start of a row.
    pos: usize,

    pub fn init(buf: []const u8, terms: []const []const u8) Rows {
        const header_end = std.mem.findScalar(u8, buf, '\n') orelse buf.len;
        return .{ .buf = buf, .terms = terms, .pos = @min(header_end + 1, buf.len) };
    }

    pub fn next(r: *Rows) ?[]const u8 {
        while (r.pos < r.buf.len) {
            const first: []const u8 = if (r.terms.len > 0) r.terms[0] else "";
            const at = r.pos + (ciFind(r.buf[r.pos..], first) orelse {
                r.pos = r.buf.len;
                return null;
            });
            const start = if (std.mem.findScalarLast(u8, r.buf[r.pos..at], '\n')) |nl| r.pos + nl + 1 else r.pos;
            const end = std.mem.findScalarPos(u8, r.buf, at, '\n') orelse r.buf.len;
            r.pos = @min(end + 1, r.buf.len);
            const row = r.buf[start..end];
            if (row.len == 0) continue;
            if (r.terms.len > 1 and !allContain(row, r.terms[1..])) continue;
            return row;
        }
        return null;
    }
};
