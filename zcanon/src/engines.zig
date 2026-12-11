// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! What the build check is running right now: one Zig compiler per engine, read from the
//! compilers' own command lines (engine merge, M3). A merged engine is a test compile whose
//! modules named `zcanon_corner_N` are the programs folded into it (`semantic.twins_body`), so
//! `zcanon build-check status` can show which compiler checks which program. Read from /proc,
//! so Linux only; elsewhere the list is empty (ZW, the tablet).
const std = @import("std");
const builtin = @import("builtin");
const vars = @import("vars.zig");

pub const Kind = enum { tests, program, library };

pub const Engine = struct {
    kind: Kind,
    /// The compile's name (`--name`), empty if it has none.
    name: []const u8,
    /// Its root source file, relative to the project when inside it.
    root: []const u8,
    /// The programs folded into it, relative like `root`.
    corners: []const []const u8,
};

const corner_prefix = "-Mzcanon_corner_";

/// One compiler's argv as an engine, or null when it is not a compile (the build runner, the
/// watcher, anything else).
/// `cwd` is the compiler's working folder: a relative path it names is resolved from there.
pub fn describe(gpa: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, project: []const u8) ?Engine {
    if (argv.len < 2) return null;
    const kind: Kind = if (std.mem.eql(u8, argv[1], "test"))
        .tests
    else if (std.mem.eql(u8, argv[1], "build-exe"))
        .program
    else if (std.mem.eql(u8, argv[1], "build-lib") or std.mem.eql(u8, argv[1], "build-obj"))
        .library
    else
        return null;
    var e: Engine = .{ .kind = kind, .name = "", .root = "", .corners = &.{} };
    var corners: std.ArrayList([]const u8) = .empty;
    for (argv[2..], 2..) |arg, i| {
        if (std.mem.eql(u8, arg, "--name") and i + 1 < argv.len) {
            e.name = argv[i + 1];
        } else if (std.mem.startsWith(u8, arg, "-Mroot=")) {
            e.root = relative(project, std.Io.Dir.path.resolveAlloc(gpa, &.{ cwd, arg["-Mroot=".len..] }) catch return null);
        } else if (std.mem.startsWith(u8, arg, corner_prefix)) {
            const eq = std.mem.findScalar(u8, arg, '=') orelse continue;
            const full = std.Io.Dir.path.resolveAlloc(gpa, &.{ cwd, arg[eq + 1 ..] }) catch return null;
            corners.append(gpa, relative(project, full)) catch return null;
        }
    }
    e.corners = corners.items;
    return e;
}

fn relative(project: []const u8, path: []const u8) []const u8 {
    if (project.len > 0 and path.len > project.len + 1 and std.mem.startsWith(u8, path, project) and
        (path[project.len] == '/' or path[project.len] == '\\')) return path[project.len + 1 ..];
    return path;
}

pub fn render(w: *std.Io.Writer, list: []const Engine) !void {
    try w.print("  {d} engine{s} (one Zig compiler each):\n", .{ list.len, if (list.len == 1) "" else "s" });
    for (list) |e| {
        try w.print("    {t} \"{s}\" ({s})", .{ e.kind, e.name, e.root });
        for (e.corners, 0..) |c, i| try w.print("{s}{s}", .{ if (i == 0) ", with programs: " else ", ", c });
        try w.writeByte('\n');
    }
}

fn byRoot(_: void, a: Engine, b: Engine) bool {
    return std.mem.order(u8, a.root, b.root) == .lt;
}

/// The engines under the build check of `project` (its daemon's process tree), sorted by root
/// file. Empty when none runs, or off Linux.
pub fn running(c: vars.Ctx, project: []const u8) []const Engine {
    if (builtin.os.tag != .linux) return &.{};
    return scan(c, project) catch &.{};
}

const Proc = struct { pid: u32, ppid: u32, argv: []const []const u8 };

/// A /proc file: its size reads as 0, so it is read as a stream, not by size.
fn readProc(c: vars.Ctx, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    const file = try dir.openFile(c.io, sub_path, .{});
    defer file.close(c.io);
    var buf: [4096]u8 = undefined;
    var r = file.readerStreaming(c.io, &buf);
    return r.interface.allocRemaining(c.gpa, .limited(1 << 20));
}

fn scan(c: vars.Ctx, project: []const u8) ![]const Engine {
    var procs: std.ArrayList(Proc) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(c.io, "/proc", .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        const stat = readProc(c, dir, try c.gpa.print("{d}/stat", .{pid})) catch continue;
        const close = std.mem.findScalarLast(u8, stat, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        _ = fields.next(); // state
        const ppid = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        const raw = readProc(c, dir, try c.gpa.print("{d}/cmdline", .{pid})) catch continue;
        var argv: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\x00"), 0);
        while (parts.next()) |p| try argv.append(c.gpa, p);
        try procs.append(c.gpa, .{ .pid = pid, .ppid = ppid, .argv = argv.items });
    }
    // The daemon for this project: `zcanon daemon <project>`.
    const daemon_pid = for (procs.items) |p| {
        if (p.argv.len == 3 and std.mem.eql(u8, p.argv[1], "daemon") and std.mem.eql(u8, p.argv[2], project)) break p.pid;
    } else return &.{};
    var out: std.ArrayList(Engine) = .empty;
    for (procs.items) |p| {
        var up = p.ppid;
        const under = for (0..16) |_| {
            if (up == daemon_pid) break true;
            up = for (procs.items) |q| {
                if (q.pid == up) break q.ppid;
            } else break false;
            if (up <= 1) break false;
        } else false;
        if (!under) continue;
        var link: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = dir.readLink(c.io, try c.gpa.print("{d}/cwd", .{p.pid}), &link) catch continue;
        if (describe(c.gpa, p.argv, link[0..n], project)) |e| try out.append(c.gpa, e);
    }
    std.mem.sort(Engine, out.items, {}, byRoot);
    return out.items;
}
