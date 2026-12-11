// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! vars.zig — the ONE per-repo config surface: where the repo, the datasets, and the baked
//! lookup live, with env overrides. No hardcoded install paths; the repo root self-locates by
//! walking up for the `build.zig.zon` marker (cwd stays fixed, so a relative root is enough).
//!
//! Precedence everywhere: explicit env override → derived-from-repo-root default.
//!   $ZEPHEM_HOME   → repo root                (else: walk up for build.zig.zon)
//!   $ZEPHEM_DATA   → the datasets dir         (else: <repo>/data/std, data/std-windows on Windows)
//!   $ZEPHEM_LOOKUP → the baked lookup table    (else: <repo>/data/lookup.tsv, git-ignored)
//!
//! Nothing zephem generates lives outside the repo: delete the checkout and it is all gone.
const std = @import("std");
const builtin = @import("builtin");
const Ctx = @import("ctx.zig").Ctx;
const util = @import("util.zig");

pub const Error = error{RepoRootNotFound};

/// The repo root. `$ZEPHEM_HOME` wins. Otherwise walk up from cwd for `build.zig.zon`, but
/// only accept a directory that is actually a zephem checkout (it has `data/std/PINNED`):
/// every Zig project has a `build.zig.zon`, and running zephem from inside another project
/// used to adopt THAT project as the root. Failing that, use the checkout this binary was
/// built in (`<repo>/zig-out/bin/zephem`), so zephem works from any directory.
pub fn repoRoot(c: Ctx) ![]const u8 {
    if (c.getEnv("ZEPHEM_HOME")) |h| return h;
    var level: usize = 0;
    while (level < 12) : (level += 1) {
        const prefix = try repeatDotDot(c.a, level);
        const marker = try std.Io.Dir.path.join(c.a, &.{ prefix, "build.zig.zon" });
        if (util.exists(c.io, marker)) {
            const root = if (level == 0) "." else prefix;
            if (isCheckout(c, root)) return root;
        }
    }
    if (exeRoot(c)) |root| return root;
    return Error.RepoRootNotFound;
}

fn isCheckout(c: Ctx, root: []const u8) bool {
    const pinned = std.Io.Dir.path.join(c.a, &.{ root, "data", "std", "PINNED" }) catch return false;
    return util.exists(c.io, pinned);
}

fn exeRoot(c: Ctx) ?[]const u8 {
    const self = std.process.executablePathAlloc(c.io, c.a) catch return null;
    const bin = std.Io.Dir.path.dirname(self) orelse return null;
    const out = std.Io.Dir.path.dirname(bin) orelse return null;
    const root = std.Io.Dir.path.dirname(out) orelse return null;
    return if (isCheckout(c, root)) root else null;
}

/// The live map's folder under `data/`. The reflected layer is target-scoped (std.c, std.posix,
/// std.os resolve differently per OS), so Windows keeps its own map beside Linux's.
pub const map_name = if (builtin.os.tag == .windows) "std-windows" else "std";

/// The datasets directory. `$ZEPHEM_DATA` wins; else `<repo>/data/<map_name>`.
pub fn dataDir(c: Ctx) ![]const u8 {
    if (c.getEnv("ZEPHEM_DATA")) |d| return d;
    return std.Io.Dir.path.join(c.a, &.{ try repoRoot(c), "data", map_name });
}

/// The map the generated docs describe: always the Linux one (`data/std`), so the docs read
/// the same whichever OS regenerates them. `$ZEPHEM_DATA` does not apply (G3): the documents
/// are written into the repository and say they describe `data/std`, so numbers from a map
/// the caller points queries at would be false there.
pub fn docsDataDir(c: Ctx) ![]const u8 {
    return std.Io.Dir.path.join(c.a, &.{ try repoRoot(c), "data", "std" });
}

/// The baked lookup table zlook reads. `$ZEPHEM_LOOKUP` wins; else `<repo>/data/lookup.tsv`.
/// It is derived (about half a second to rebuild with `zephem lookup`), so it is git-ignored,
/// but it lives in the checkout: deleting zephem deletes it.
pub fn lookupPath(c: Ctx) ![]const u8 {
    if (c.getEnv("ZEPHEM_LOOKUP")) |p| return p;
    return std.Io.Dir.path.join(c.a, &.{ try repoRoot(c), "data", "lookup.tsv" });
}

/// Where `zephem deps` writes dependency maps: `<repo>/data/deps/<package>/<module>/`, one
/// map per module, each shaped like data/std (git-ignored: it is third-party code).
pub fn depsDir(c: Ctx) ![]const u8 {
    return std.Io.Dir.path.join(c.a, &.{ try repoRoot(c), "data", "deps" });
}

/// One module folder under the deps dir: `<deps>/<pkg>/<module>`.
pub const DepModule = struct { pkg: []const u8, dir: []const u8 };

/// Every `<deps>/<pkg>/<module>/` folder, in directory order (complete or not).
pub fn depModuleDirs(c: Ctx) ![]const DepModule {
    var out: std.ArrayList(DepModule) = .empty;
    const root = try depsDir(c);
    var top = std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true }) catch return out.items;
    defer top.close(c.io);
    var it = top.iterate();
    while (try it.next(c.io)) |pkg| {
        if (pkg.kind != .directory) continue;
        const pkg_name = try c.a.dupe(u8, pkg.name);
        const pkg_dir = try std.Io.Dir.path.join(c.a, &.{ root, pkg_name });
        var pd = std.Io.Dir.cwd().openDir(c.io, pkg_dir, .{ .iterate = true }) catch continue;
        defer pd.close(c.io);
        var mit = pd.iterate();
        while (try mit.next(c.io)) |m| {
            if (m.kind != .directory) continue;
            try out.append(c.a, .{ .pkg = pkg_name, .dir = try std.Io.Dir.path.join(c.a, &.{ pkg_dir, m.name }) });
        }
    }
    return out.items;
}

/// Every dependency map present (`data/deps/*/*/` holding a `SHA256SUMS`), sorted, so what the
/// lookup table includes does not depend on directory order.
pub fn depMaps(c: Ctx) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try depModuleDirs(c)) |m| {
        if (!util.exists(c.io, try std.Io.Dir.path.join(c.a, &.{ m.dir, "SHA256SUMS" }))) continue;
        try out.append(c.a, m.dir);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

/// A file baked next to the lookup table (`examples.tsv`, `lookup.stamp`): same directory,
/// so a `$ZEPHEM_LOOKUP` override moves them together.
pub fn besideLookup(c: Ctx, name: []const u8) ![]const u8 {
    const lp = try lookupPath(c);
    return std.Io.Dir.path.join(c.a, &.{ std.Io.Dir.path.dirname(lp) orelse ".", name });
}

/// Where the lookup table used to be baked (`~/.config/zephem/lookup.tsv`), before it moved
/// into the repo. Only used to tell the user the old copy can be deleted.
pub fn legacyLookupPath(c: Ctx) ?[]const u8 {
    const home = c.getEnv("HOME") orelse windowsHome(c) orelse return null;
    return std.Io.Dir.path.join(c.a, &.{ home, ".config", "zephem", "lookup.tsv" }) catch null;
}

fn windowsHome(c: Ctx) ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    return c.getEnv("USERPROFILE");
}

/// A file under the repo root (e.g. `repoFile(c, "reflect/resolve.zig")`).
pub fn repoFile(c: Ctx, rel: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(c.a, &.{ try repoRoot(c), rel });
}

fn repeatDotDot(a: std.mem.Allocator, level: usize) ![]const u8 {
    if (level == 0) return ".";
    const buf = try a.alloc(u8, level * 3 - 1); // "../" * level, minus the trailing slash
    var i: usize = 0;
    while (i < level) : (i += 1) {
        buf[i * 3] = '.';
        buf[i * 3 + 1] = '.';
        if (i != level - 1) buf[i * 3 + 2] = '/';
    }
    return buf;
}
