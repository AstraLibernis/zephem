// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The `.zig` files checked lately: where a shell command is likely to edit next.
//!
//! A Bash call names no file, so the hook has to look for the `.zig` files it changed. It used
//! to walk the whole home folder for that (Z14: 23,718 entries, 6.4 ms per command on the
//! desktop, growing with the home). It now looks in the folders of the files on this list, the
//! working folder and any `.zig` path the command names (`hook.bashDirs`). The owner's rule
//! (2026-12-11): the last 15 files, and none older than 10 days; older work is not a working
//! project. A new file a command creates somewhere unrelated is checked at its first edit.
//!
//! One line per file in `<config>/recent.tsv`: `<nanoseconds>\t<path>`, newest first.
const std = @import("std");
const vars = @import("vars.zig");

pub const max_files = 15;
pub const max_age_ns: i96 = 10 * std.time.ns_per_day;

pub const Entry = struct { path: []const u8, when: i96 };

pub fn filePath(c: vars.Ctx) ![]u8 {
    const dir = try vars.configDir(c);
    defer c.gpa.free(dir);
    return std.Io.Dir.path.join(c.gpa, &.{ dir, "recent.tsv" });
}

/// Every well-formed line of `text`, in file order. A damaged line is skipped.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        const when = std.fmt.parseInt(i96, line[0..tab], 10) catch continue;
        const p = line[tab + 1 ..];
        if (p.len == 0) continue;
        try out.append(gpa, .{ .path = p, .when = when });
    }
    return out.items;
}

pub fn render(gpa: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    for (entries) |e| try w.writer.print("{d}\t{s}\n", .{ e.when, e.path });
    return w.written();
}

fn newerFirst(_: void, a: Entry, b: Entry) bool {
    if (a.when != b.when) return a.when > b.when;
    return std.mem.order(u8, a.path, b.path) == .lt;
}

/// `old` with each of `touched` stamped `now`, then sorted newest first, without entries
/// older than `max_age_ns`, and cut to `max_files`.
pub fn update(gpa: std.mem.Allocator, old: []const Entry, touched: []const []const u8, now: i96) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (touched) |p| {
        for (out.items) |e| {
            if (std.mem.eql(u8, e.path, p)) break;
        } else try out.append(gpa, .{ .path = p, .when = now });
    }
    for (old) |e| {
        if (now - e.when > max_age_ns) continue;
        for (out.items) |have| {
            if (std.mem.eql(u8, have.path, e.path)) break;
        } else try out.append(gpa, e);
    }
    std.mem.sort(Entry, out.items, {}, newerFirst);
    return out.items[0..@min(out.items.len, max_files)];
}

/// The list as stored, without entries too old to count. Empty when there is none.
pub fn load(c: vars.Ctx, now: i96) []const Entry {
    const p = filePath(c) catch return &.{};
    const text = std.Io.Dir.cwd().readFileAlloc(c.io, p, c.gpa, .limited(1 << 16)) catch return &.{};
    return update(c.gpa, parse(c.gpa, text) catch return &.{}, &.{}, now) catch &.{};
}

/// Put `touched` on the list. Best effort: a failure only means a shell edit near these files
/// is found by its next Edit instead. Written only when the text changes.
pub fn note(c: vars.Ctx, touched: []const []const u8, now: i96) void {
    if (touched.len == 0) return;
    const p = filePath(c) catch return;
    const old_text = std.Io.Dir.cwd().readFileAlloc(c.io, p, c.gpa, .limited(1 << 16)) catch "";
    const old = parse(c.gpa, old_text) catch return;
    const next = render(c.gpa, update(c.gpa, old, touched, now) catch return) catch return;
    if (std.mem.eql(u8, next, old_text)) return;
    vars.writeFileAtomic(c, p, next) catch return;
}
