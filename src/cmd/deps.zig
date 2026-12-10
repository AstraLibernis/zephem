// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cmd/deps.zig — the `zephem deps` subcommand: map a project's dependencies the way `zephem std`
//! maps std, so `look` and `map` answer for the packages a project actually uses.
//!
//!   1. read `<project>/build.zig.zon` (and, for each package, its own) — `src/pkg.zig`
//!   2. find each package where `zig build --fetch` unpacked it: `<project>/zig-pkg/<hash>/`, or
//!      its `.path` for a local one. Nothing is fetched and no build script is run.
//!   3. read each package's `build.zig` for the modules it exports (`b.addModule`)
//!   4. walk each module with the std parser, root named after the module (`clap.parse`),
//!      derive the index, run the same structural self-check, and record a manifest
//!
//! Output: `data/deps/<package-hash>/<module>/{extracted,derived}/…` + `SOURCE` + `SHA256SUMS`.
//! A map that fails its self-check is deleted, never queried. The compiler-reflection layer is
//! std-only (it would need the build system to `@import` a package), so dependency rows carry
//! the source-level facts: tree, signatures, docs, fields, references, test examples.
const std = @import("std");
const stdio = @import("../stdio.zig");
const argv = @import("../args.zig");
const Ctx = @import("../ctx.zig").Ctx;
const vars = @import("../vars.zig");
const toolchain = @import("../toolchain.zig");
const manifest = @import("../manifest.zig");
const pkg = @import("../pkg.zig");
const parse = @import("parse");
const derive_index = @import("derive");
const verify = @import("../verify/std.zig");
const util = @import("../util.zig");

const dataset_names = [_][]const u8{ "extracted/nodes.tsv", "extracted/attrs.tsv", "extracted/edges.tsv", "derived/index.tsv" };

pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem deps [PROJECT_DIR]
        \\
        \\  map the dependencies of the Zig project in PROJECT_DIR (default: .) so `look` and
        \\  `map` cover them. Packages must be fetched first: `zig build --fetch` in the project.
        \\  Maps go to data/deps/ (git-ignored); `rm -rf data/deps` forgets them all.
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;
    var project: []const u8 = ".";
    var positional: usize = 0;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "-")) argv.reject(c, arg, usage);
        positional += 1;
        if (positional > 1) argv.reject(c, arg, usage);
        project = arg;
    }

    const a = c.a;
    var ow = stdio.stdout().writerStreaming(c.io, try a.alloc(u8, 4096));
    const w = &ow.interface;
    defer w.flush() catch {}; // zsnag:ok — progress report only (datasets are written with `try`); a defer cannot return the error

    const zon_path = try std.Io.Dir.path.join(a, &.{ project, "build.zig.zon" });
    const zon = std.Io.Dir.cwd().readFileAllocOptions(c.io, zon_path, a, .unlimited, .of(u8), 0) catch |e| {
        try argv.diag(c, "zephem deps: cannot read {s} ({s}) — is {s} a Zig project?\n", .{ zon_path, @errorName(e), project });
        std.process.exit(2);
    };
    const zig_version = (try toolchain.probe(c)).version;
    const out_root = try vars.depsDir(c);

    // Breadth-first over the dependency graph: a package's own manifest lists ITS dependencies,
    // all unpacked into the top project's zig-pkg/. Each package directory is visited once.
    // `rel`: the manifest's directory relative to the project, `/`-separated ("" for the project).
    const Pending = struct { dep: pkg.Dep, rel: []const u8 };
    var queue: std.ArrayList(Pending) = .empty;
    const top_deps = pkg.depsOf(a, zon) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => argv.unavailable(c, "zephem deps: ✗ {s} cannot be parsed ({s})\n", .{ zon_path, @errorName(e) }),
    };
    for (top_deps) |d| try queue.append(a, .{ .dep = d, .rel = "" });
    var seen = std.StringHashMap(void).init(a);
    // The package directories mapped by this run, in order: never pruned as "an older version".
    var mapped_keys: std.ArrayList(Mapped) = .empty;

    var mapped: usize = 0;
    var problems: usize = 0;
    var head: usize = 0;
    if (queue.items.len == 0) try w.print("{s} has no dependencies.\n", .{zon_path});
    while (head < queue.items.len) : (head += 1) {
        const p = queue.items[head];
        // A fetched package lives in the project's zig-pkg/; a local one at its path, relative
        // to the manifest that names it.
        const rel = if (p.dep.hash) |h|
            try a.print("zig-pkg/{s}", .{h})
        else
            try std.Io.Dir.path.resolveAllocPosix(a, &.{ p.rel, try slashes(a, p.dep.path.?) });
        const dir = try std.Io.Dir.path.resolveAlloc(a, &.{ project, rel });
        if ((try seen.getOrPut(dir)).found_existing) continue;

        if (!util.exists(c.io, dir)) {
            try w.print("  {s}: not fetched — run `zig build --fetch` in {s}\n", .{ p.dep.name, project });
            problems += 1;
            continue;
        }
        // its own dependencies (a package without a build.zig.zon has none)
        const sub_zon = try join(a, dir, "build.zig.zon");
        if (std.Io.Dir.cwd().readFileAllocOptions(c.io, sub_zon, a, .unlimited, .of(u8), 0)) |bytes| {
            if (pkg.depsOf(a, bytes)) |sub| {
                for (sub) |d| try queue.append(a, .{ .dep = d, .rel = rel });
            } else |e| switch (e) {
                error.OutOfMemory => return e,
                else => {
                    try w.print("  {s}: ✗ its build.zig.zon cannot be parsed ({s}) — its own dependencies are not mapped\n", .{ p.dep.name, @errorName(e) });
                    problems += 1;
                },
            }
        } else |e| switch (e) {
            error.FileNotFound => {},
            else => {
                try w.print("  {s}: ✗ cannot read its build.zig.zon ({s}) — its own dependencies are not mapped\n", .{ p.dep.name, @errorName(e) });
                problems += 1;
            },
        }

        const build_zig = try join(a, dir, "build.zig");
        const build_src = std.Io.Dir.cwd().readFileAllocOptions(c.io, build_zig, a, .unlimited, .of(u8), 0) catch |e| switch (e) {
            error.FileNotFound => {
                try w.print("  {s}: no build.zig — nothing exported to map\n", .{p.dep.name});
                continue;
            },
            else => {
                try w.print("  {s}: ✗ cannot read its build.zig ({s}) — not mapped\n", .{ p.dep.name, @errorName(e) });
                problems += 1;
                continue;
            },
        };
        const modules = pkg.modulesOf(a, build_src) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                try w.print("  {s}: ✗ its build.zig cannot be parsed ({s}) — not mapped\n", .{ p.dep.name, @errorName(e) });
                problems += 1;
                continue;
            },
        };
        if (modules.len == 0) {
            try w.print("  {s}: its build.zig exports no module with a literal name and root (b.addModule(\"name\", .{{ .root_source_file = b.path(\"…\") }}))\n", .{p.dep.name});
            continue;
        }
        // A local package is keyed by its name and where it is (G5): two local packages with
        // the same name in one project used to share `local-<name>` and overwrite each other.
        const key = p.dep.hash orelse try localKey(a, p.dep.name, rel);
        // Two different packages with one name in this project: both are kept, and their
        // module paths may answer from either.
        for (mapped_keys.items) |k| if (!std.mem.eql(u8, k.key, key) and std.mem.eql(u8, k.name, p.dep.name)) {
            try w.print("  {s}: ⚠ a second package with this name ({s}, beside {s}) — both are mapped; their module paths may answer from either\n", .{ p.dep.name, key, k.key });
        };
        try mapped_keys.append(a, .{ .key = key, .name = p.dep.name });
        for (modules) |m| {
            const out = try std.Io.Dir.path.join(a, &.{ out_root, key, m.name });
            const root = try join(a, dir, m.root);
            if (try mapModule(c, m.name, root, out)) |n| {
                try util.writeFile(c.io, try std.Io.Dir.path.join(a, &.{ out, "SOURCE" }), try a.print(
                    \\package {s}
                    \\{s} {s}
                    \\module {s}
                    \\root {s}
                    \\zig {s}
                    \\
                , .{ p.dep.name, if (p.dep.hash != null) "hash" else "path", p.dep.hash orelse p.dep.path.?, m.name, m.root, zig_version }));
                try w.print("  {s} → module {s}: {d} declarations  ✓ self-check\n", .{ p.dep.name, m.name, n });
                mapped += 1;
            } else {
                try w.print("  {s} → module {s}: ✗ failed its self-check — not kept\n", .{ p.dep.name, m.name });
                problems += 1;
            }
        }
        try w.flush();
    }
    // One version per package: a map of the same package under another hash (an older fetch)
    // would answer for the same paths (`clap.parse`) and `map doc` would pick one silently. It
    // is replaced. Pruned only after the whole graph is mapped, so a package this run mapped is
    // never taken for an older version of another package with its name.
    names: for (mapped_keys.items, 0..) |k, i| {
        for (mapped_keys.items[0..i]) |prev| if (std.mem.eql(u8, prev.name, k.name)) continue :names; // each name once
        for (try otherVersions(c, k.name, mapped_keys.items)) |old| {
            try std.Io.Dir.cwd().deleteTree(c.io, try join(a, out_root, old));
            try w.print("  {s}: replaced the map of an older version ({s})\n", .{ k.name, old });
        }
    }
    try w.print("deps: {d} module(s) mapped into {s}{s}\n", .{ mapped, out_root, if (problems > 0) " — see the problems above" else "" });
    if (mapped > 0) try w.writeAll("      `zephem look` / `zephem map` now include them (paths start with the module name).\n");
    if (problems > 0) {
        try w.flush();
        std.process.exit(1);
    }
}

/// Walk one module into `out` and prove it. Returns its node count, or null (and deletes `out`)
/// if the self-check fails.
fn mapModule(c: Ctx, name: []const u8, root: []const u8, out: []const u8) !?usize {
    const a = c.a;
    std.Io.Dir.cwd().deleteTree(c.io, out) catch {}; // zsnag:ok — a previous map of this module is replaced; if it is absent there is nothing to delete
    try util.makeMapDirs(c.io, a, out);
    const nodes = try join(a, out, "extracted/nodes.tsv");
    const stats = try parse.runNamed(a, c.io, root, name, nodes, try join(a, out, "extracted/edges.tsv"), try join(a, out, "extracted/attrs.tsv"), false);
    _ = try derive_index.run(a, c.io, nodes, try join(a, out, "derived/index.tsv"));
    if (!try verify.runShape(c, out)) {
        std.Io.Dir.cwd().deleteTree(c.io, out) catch {}; // zsnag:ok — best effort; a leftover without SHA256SUMS is never queried
        return null;
    }
    try manifest.writeFor(c.io, a, out, &dataset_names, try join(a, out, "SHA256SUMS"));
    return stats.nodes;
}

/// A package directory this run mapped: its key (the directory name) and package name.
const Mapped = struct { key: []const u8, name: []const u8 };

/// Package directories under the deps dir, other than the ones in `keep`, whose modules record
/// `package <name>`, each once, in directory order.
fn otherVersions(c: Ctx, name: []const u8, keep: []const Mapped) ![]const []const u8 {
    const a = c.a;
    var out: std.ArrayList([]const u8) = .empty;
    const want = try a.print("package {s}\n", .{name});
    next: for (try vars.depModuleDirs(c)) |m| {
        for (keep) |k| if (std.mem.eql(u8, m.pkg, k.key)) continue :next;
        if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1], m.pkg)) continue; // already matched
        const source = std.Io.Dir.cwd().readFileAlloc(c.io, try join(a, m.dir, "SOURCE"), a, .unlimited) catch continue;
        if (std.mem.startsWith(u8, source, want)) try out.append(a, m.pkg);
    }
    return out.items;
}

/// The data directory of a local package: `local-<name>-<8 hex>`, the hex from the SHA256 of
/// its `/`-separated path relative to the project, so the key is the same on every machine
/// and every checkout.
pub fn localKey(a: std.mem.Allocator, name: []const u8, rel: []const u8) ![]const u8 {
    const hex = manifest.sha256Hex(rel);
    return a.print("local-{s}-{s}", .{ name, hex[0..8] });
}

/// `p` with every `\` as `/` (a manifest written on Windows may use either).
fn slashes(a: std.mem.Allocator, p: []const u8) ![]const u8 {
    const out = try a.dupe(u8, p);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

const join = util.join;
