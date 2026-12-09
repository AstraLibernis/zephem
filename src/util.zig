// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! util.zig — small shared helpers that were duplicated across the src/ layer: path joins, raw
//! file writes, existence checks, map folders, substring replace, and the naive dotted-path
//! parent/leaf.
const std = @import("std");

/// Join a directory and a relative subpath (the one-line wrapper reimplemented ~7×).
pub fn join(a: std.mem.Allocator, dir: []const u8, sub: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(a, &.{ dir, sub });
}

/// Write raw bytes to `path`, creating/truncating it.
pub fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var buf: [1 << 16]u8 = undefined;
    var fw = f.writer(io, &buf);
    try fw.interface.writeAll(bytes);
    try fw.interface.flush();
}

/// Whether `path` exists (relative to the working directory).
pub fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Create a map folder's `extracted/` and `derived/` (and the folder itself) if missing.
pub fn makeMapDirs(io: std.Io, a: std.mem.Allocator, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, try join(a, dir, "extracted"));
    try std.Io.Dir.cwd().createDirPath(io, try join(a, dir, "derived"));
}

/// Replace every occurrence of `needle` with `with` (returns `hay` unchanged when absent).
pub fn replaceAll(a: std.mem.Allocator, hay: []const u8, needle: []const u8, with: []const u8) ![]const u8 {
    if (needle.len == 0) return hay;
    const count = std.mem.count(u8, hay, needle);
    if (count == 0) return hay;
    const out = try a.alloc(u8, hay.len - needle.len * count + with.len * count);
    _ = std.mem.replace(u8, hay, needle, with, out);
    return out;
}

/// The dotted path splitter, one for the whole tool (`parse/text.zig`): a `.` inside a `@"…"`
/// quoted name is part of the name (`std.@"buf_map.zig"` → parent `std`, leaf `@"buf_map.zig"`).
/// `dottedParent` keeps a trailing `()` (the dotted grouping); the tree parent is `parse.parent`.
const path_text = @import("parse").text;
pub const dottedParent = path_text.dottedParent;
pub const lastSeg = path_text.lastSeg;
pub const pathDepth = path_text.pathDepth;
pub const nthDot = path_text.nthDot;

/// A ✓ / ✗ marker for the reproducibility `--check` reports.
pub fn mark(ok: bool) []const u8 {
    return if (ok) "✓" else "✗ DRIFT";
}
