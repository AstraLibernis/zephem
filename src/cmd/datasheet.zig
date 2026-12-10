// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cmd/datasheet.zig — the `zephem datasheet` subcommand: write the map's datasheet
//! (`src/datasheet.zig`) into `<map>/datasheet/`, recorded in `SHA256SUMS.datasheet`, or with
//! `--check` prove the committed one is exactly what the map produces now.
const std = @import("std");
const stdio = @import("../stdio.zig");
const argv = @import("../args.zig");
const Ctx = @import("../ctx.zig").Ctx;
const vars = @import("../vars.zig");
const manifest = @import("../manifest.zig");
const rel = @import("../relation.zig");
const util = @import("../util.zig");
const datasheet = @import("../datasheet.zig");

const manifest_name = "SHA256SUMS.datasheet";

pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem datasheet [--check]
        \\
        \\  write this map's datasheet into <map>/datasheet/: table.tsv (every declaration),
        \\  one page per public top-level module, README.md
        \\
        \\  --check    prove the committed datasheet is exactly what the map produces now
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;
    var check = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) check = true else argv.reject(c, arg, usage);
    }

    const a = c.a;
    const dir = try vars.dataDir(c);
    var ow = stdio.stdout().writerStreaming(c.io, try a.alloc(u8, 4096));
    const w = &ow.interface;

    const sheet = try datasheet.build(c, dir);
    var aw: std.Io.Writer.Allocating = .init(a);
    try rel.writeTsv(sheet.table, &aw.writer);
    // every file, as `datasheet/<name>` (the manifest's keys); table.tsv first
    var files: std.ArrayList([2][]const u8) = .empty;
    try files.append(a, .{ "datasheet/table.tsv", aw.writer.buffered() });
    for (sheet.pages) |p| try files.append(a, .{ try a.print("datasheet/{s}", .{p.name}), p.body });

    if (check) {
        var ok = true;
        const bytes = std.Io.Dir.cwd().readFileAlloc(c.io, try util.join(a, dir, manifest_name), a, .unlimited) catch |e| switch (e) {
            error.FileNotFound => {
                try w.flush();
                argv.unavailable(c, "zephem datasheet --check: ✗ no {s} in {s} — run `zephem datasheet` first\n", .{ manifest_name, dir });
            },
            else => return e,
        };
        const recorded = try manifest.parse(a, bytes);
        for (files.items) |f| {
            const want = manifest.sha256Hex(f[1]);
            const rec_ok = if (manifest.hexFor(recorded, f[0])) |x| std.mem.eql(u8, x, &want) else false;
            const disk_ok = if (manifest.sha256File(c.io, a, try util.join(a, dir, f[0]))) |h| std.mem.eql(u8, &h, &want) else |_| false;
            if (!rec_ok or !disk_ok) {
                ok = false;
                try w.print("  ✗ {s}: {s}\n", .{ f[0], if (!rec_ok) "differs from the manifest" else "the file on disk differs" });
            }
        }
        if (recorded.len != files.items.len) {
            ok = false;
            try w.print("  ✗ the manifest records {d} files, the map produces {d}\n", .{ recorded.len, files.items.len });
        }
        if (ok) {
            try w.print("datasheet: ✓ the committed datasheet is what the map produces ({d} rows, {d} files)\n", .{ sheet.table.rows.len, files.items.len });
            try w.flush();
            return;
        }
        try w.writeAll("datasheet: ✗ DRIFT — run `zephem datasheet` and commit the result\n");
        try w.flush();
        std.process.exit(1);
    }

    // stage, then install with the manifest last (an interrupted install leaves none)
    const stage = try vars.repoFile(c, ".zig-cache/zephem-datasheet");
    std.Io.Dir.cwd().deleteTree(c.io, stage) catch {}; // zsnag:ok — this command's own scratch; absent on a first run
    try std.Io.Dir.cwd().createDirPath(c.io, try util.join(a, stage, "datasheet"));
    try std.Io.Dir.cwd().createDirPath(c.io, try util.join(a, dir, "datasheet"));
    var names: std.ArrayList([]const u8) = .empty;
    for (files.items) |f| {
        try util.writeFile(c.io, try util.join(a, stage, f[0]), f[1]);
        try names.append(a, f[0]);
    }
    try manifest.install(c.io, a, stage, dir, names.items, &.{}, manifest_name);

    // a page whose module is gone is not in the manifest; remove it so the folder matches
    var removed: usize = 0;
    {
        var d = try std.Io.Dir.cwd().openDir(c.io, try util.join(a, dir, "datasheet"), .{ .iterate = true });
        defer d.close(c.io);
        var stale: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(c.io)) |e| {
            const key = try a.print("datasheet/{s}", .{e.name});
            var known = false;
            for (names.items) |n| if (std.mem.eql(u8, n, key)) {
                known = true;
                break;
            };
            if (!known) try stale.append(a, try a.dupe(u8, e.name));
        }
        for (stale.items) |s| {
            try d.deleteFile(c.io, s);
            removed += 1;
        }
    }
    try w.print("datasheet: {d} rows → {s}/datasheet/table.tsv, {d} pages + README.md  (manifest → {s}){s}\n", .{
        sheet.table.rows.len, dir, sheet.pages.len - 1, manifest_name, if (removed > 0) try a.print("; {d} stale file(s) removed", .{removed}) else "",
    });
    try w.flush();
}
