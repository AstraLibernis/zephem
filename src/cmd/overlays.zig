// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cmd/overlays.zig — the `zephem overlays` subcommand: rebuild the derived overlays (today
//! one: `canon`). Each overlay is a pure
//! relational transform; `--check` proves each rebuilds to its recorded single-file manifest.
const std = @import("std");
const stdio = @import("../stdio.zig");
const argv = @import("../args.zig");
const Ctx = @import("../ctx.zig").Ctx;
const vars = @import("../vars.zig");
const manifest = @import("../manifest.zig");
const overlays = @import("../overlays.zig");
const rel = @import("../relation.zig");
const util = @import("../util.zig");

const all = overlays.all;

pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem overlays [--check] [<name>]
        \\
        \\  rebuild the derived overlays; <name> limits it to one
        \\  names: canon
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;

    var check = false;
    var only: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) check = true else if (!std.mem.startsWith(u8, arg, "--")) only = arg else argv.reject(c, arg, usage);
    }

    // A name that matches no overlay used to skip every iteration, print nothing and exit 0 —
    // reporting success having done nothing. A typo must fail, not silently no-op.
    if (only) |o| {
        var known = false;
        for (all) |ov| {
            if (std.mem.eql(u8, o, ov.name)) known = true;
        }
        if (!known) argv.reject(c, o, usage);
    }

    const a = c.a;
    const dir = try vars.dataDir(c);
    try std.Io.Dir.cwd().createDirPath(c.io, try std.Io.Dir.path.join(a, &.{ dir, "derived" }));

    var ow = stdio.stdout().writerStreaming(c.io, try a.alloc(u8, 4096));
    const w = &ow.interface;
    defer w.flush() catch {}; // zsnag:ok — progress report only (datasets are written with `try`); a defer cannot return the error

    var ok = true;
    for (all) |ov| {
        if (only) |o| if (!std.mem.eql(u8, o, ov.name)) continue;
        const table = try ov.derive(c, dir);
        const tsv = try serialize(a, table);
        const man_path = try a.print("{s}/SHA256SUMS.{s}", .{ dir, ov.name });

        if (check) {
            const got = manifest.sha256Hex(tsv);
            const want = firstHash(c, man_path) catch {
                try w.print("[{s} check] no manifest — build first\n", .{ov.name});
                ok = false;
                continue;
            };
            if (std.mem.eql(u8, &got, want)) {
                try w.print("[{s} check] ✓ rebuilds byte-identical\n", .{ov.name});
            } else {
                try w.print("[{s} check] ✗ DRIFT — manifest {s} vs rebuild {s}\n", .{ ov.name, want, got[0..] });
                ok = false;
            }
            // The stages it was derived from, as recorded: a regenerated core or depth sweep
            // changes them, and the overlay's manifest must be rewritten to say it was rebuilt
            // from those (the overlay's own rows can be unchanged).
            const recs = try manifest.parse(a, try std.Io.Dir.cwd().readFileAlloc(c.io, man_path, a, .unlimited));
            for (recs[1..]) |r| {
                const now = manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ dir, r.path })) catch |e| switch (e) {
                    error.FileNotFound => {
                        try w.print("[{s} check] ✗ STALE — its input {s} is gone\n", .{ ov.name, r.path });
                        ok = false;
                        continue;
                    },
                    else => return e,
                };
                if (!std.mem.eql(u8, &now, r.hex)) {
                    try w.print("[{s} check] ✗ STALE — {s} changed since it was built; run `zephem overlays`\n", .{ ov.name, r.path });
                    ok = false;
                }
            }
        } else {
            const out_path = try a.print("{s}/derived/{s}.tsv", .{ dir, ov.name });
            try util.writeFile(c.io, out_path, tsv);
            // The overlay's own file first (`--check` reads that line), then the manifests of the
            // stages it was derived from: if the core or the depth sweep is regenerated with a
            // different result afterwards, these no longer match the manifests beside them.
            var entries: std.ArrayList(manifest.Entry) = .empty;
            try entries.append(a, .{ .path = try a.print("derived/{s}.tsv", .{ov.name}), .hex = manifest.sha256Hex(tsv) });
            for ([_][]const u8{ "SHA256SUMS", "SHA256SUMS.depth" }) |input| {
                const hex = manifest.sha256File(c.io, a, try std.Io.Dir.path.join(a, &.{ dir, input })) catch |e| switch (e) {
                    error.FileNotFound => continue, // a map without that stage
                    else => return e,
                };
                try entries.append(a, .{ .path = input, .hex = hex });
            }
            try manifest.writeManifest(c.io, entries.items, man_path);
            try w.print("[{s}] {d} rows → derived/{s}.tsv  (manifest → SHA256SUMS.{s})\n", .{ ov.name, table.rows.len, ov.name, ov.name });
        }
    }
    if (!ok) {
        try w.flush();
        std.process.exit(1);
    }
}

fn serialize(a: std.mem.Allocator, t: rel.Table) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    try rel.writeTsv(t, &aw.writer);
    return aw.writer.buffered();
}

fn firstHash(c: Ctx, man_path: []const u8) ![]const u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(c.io, man_path, c.a, .unlimited);
    const recs = try manifest.parse(c.a, bytes);
    if (recs.len == 0) return error.EmptyManifest;
    return recs[0].hex;
}
