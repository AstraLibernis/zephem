// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cmd/std.zig — the `zephem std` subcommand: regenerate the core map, prove it (forward ==
//! backward), and record the reproducibility manifest. Port of `scripts/build_std.nu`.
//!
//!   normal   parse std → nodes/attrs/edges, derive index, write PINNED, verify, write SHA256SUMS
//!   --check  two fresh rebuilds must agree (intrinsic), reproduce the committed manifest
//!            (regression), and match the on-disk snapshot (integrity)
//!
//! The source walk (parse/main.zig) is built by the toolchain being mapped and run as its own
//! process, so each std is parsed by its own release's parser and an older or newer std maps the
//! same way the current one does. The builtins table and the index run in-process. The
//! intermediate TSVs ARE the product, so they are written to disk.
const std = @import("std");
const stdio = @import("../stdio.zig");
const argv = @import("../args.zig");
const Ctx = @import("../ctx.zig").Ctx;
const vars = @import("../vars.zig");
const toolchain = @import("../toolchain.zig");
const manifest = @import("../manifest.zig");
const proc = @import("../proc.zig");
const derive_index = @import("derive");
const langref = @import("langref");
const verify = @import("../verify/std.zig");
const rel = @import("../relation.zig");
const util = @import("../util.zig");
const depth_cmd = @import("depth.zig");

/// The datasets this build produces and hashes, as data-dir-relative names (manifest keys).
const names = [_][]const u8{
    "extracted/nodes.tsv",
    "extracted/attrs.tsv",
    "extracted/edges.tsv",
    "extracted/builtins.tsv",
    "derived/index.tsv",
};

/// This run's own working dir under .zig-cache — the staging dir, the --check rebuilds and the
/// extractor binary — so concurrent runs (a `zig build verify --watch` beside a manual one)
/// never share a path: a shared one let one run delete or replace what the other was using.
fn scratchDir(c: Ctx) ![]const u8 {
    var id: [8]u8 = undefined;
    c.io.random(&id);
    const dir = try vars.repoFile(c, try c.a.print(".zig-cache/zephem-run-{x}", .{&id}));
    try std.Io.Dir.cwd().createDirPath(c.io, dir);
    return dir;
}

pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem std [--check]
        \\
        \\  regenerate the core std map (parse + index + verify + manifest)
        \\
        \\  --check      prove the map rebuilds; do not overwrite
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;

    var check = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check")) {
            check = true;
        } else argv.reject(c, args[i], usage);
    }

    const data_dir = try vars.dataDir(c);
    const env = try toolchain.probe(c);
    const root = try std.Io.Dir.path.join(c.a, &.{ env.std_dir, "std.zig" });
    const zver = env.version;
    const scratch = try scratchDir(c);
    defer std.Io.Dir.cwd().deleteTree(c.io, scratch) catch {}; // zsnag:ok — best-effort cleanup of this run's own dir; nothing reads it after
    const src: Sources = .{ .root = root, .builtin_fn = try std.Io.Dir.path.join(c.a, &.{ env.std_dir, "zig", "BuiltinFn.zig" }), .langref = langrefPath(c, env), .zig_exe = env.zig_exe, .zig_version = zver, .scratch = scratch };

    var buf: [4096]u8 = undefined;
    var ow = stdio.stdout().writerStreaming(c.io, &buf);
    const w = &ow.interface;

    if (check) {
        try proveReproducible(c, src, data_dir, zver, w);
        try w.flush();
        return;
    }

    // ── forward: regenerate into a staging dir ───────────────────────────────
    // Nothing reaches data_dir until the backward check passes: a rejected regeneration leaves the
    // committed map untouched.
    try w.print("[forward]  scanning {s}  (zig {s})\n", .{ root, zver });
    if (src.langref == null) try w.writeAll("[builtins] ⚠ this toolchain ships no doc/langref.html — builtins get names and arity only\n");
    const stage = try join(c.a, src.scratch, "stage");
    try regen(c, src, &.{stage});
    // PINNED: first line the version (consumers read it), second the target triple (the reflect
    // layer is target-scoped — a Windows decl poisons on linux, usize=u64 here, etc.).
    try util.writeFile(c.io, try join(c.a, stage, "PINNED"), try c.a.print("zig {s}\ntarget {s}\n", .{ zver, env.target }));
    try report(c, stage, w);

    // ── backward: verify ─────────────────────────────────────────────────────
    try w.writeAll("[backward] re-reading the datasets — must reconcile...\n");
    try w.flush();
    if (!try verify.run(c, stage)) {
        try w.writeAll("std: ✗ forward and backward DISAGREE — snapshot rejected; the committed map is unchanged.\n");
        try w.flush();
        std.process.exit(1);
    }

    // ── install with its manifest (the manifest last; an interrupted install leaves none) ──
    // A first map for a target (data/std-windows) starts with no folders.
    try util.makeMapDirs(c.io, c.a, data_dir);
    try manifest.install(c.io, c.a, stage, data_dir, &names, &.{"PINNED"}, "SHA256SUMS");
    try w.writeAll("std: ✓ true (forward == backward) and recorded — run --check to prove it rebuilds.\n");
    // A depth sweep is long; say whether this regeneration needs one (only a changed tree or Zig does).
    if (try depth_cmd.sweepNeeded(c, data_dir)) |why| {
        try w.print("depth: ⚠ {s} — run `zephem depth --commit` (a full sweep)\n", .{why});
    } else try w.writeAll("depth: ✓ the depth overlay is current (its inputs are unchanged) — no sweep needed\n");
    try w.flush();
}

/// `scratch`: this run's own working dir (`scratchDir`).
const Sources = struct { root: []const u8, builtin_fn: []const u8, langref: ?[]const u8, zig_exe: []const u8, zig_version: []const u8, scratch: []const u8 };

/// `doc/langref.html` beside the toolchain's `lib/` (the layout of the official tarballs), or
/// null when this install has no docs.
fn langrefPath(c: Ctx, env: toolchain.Env) ?[]const u8 {
    const lib = std.Io.Dir.path.dirname(env.std_dir) orelse return null;
    const prefix = std.Io.Dir.path.dirname(lib) orelse return null;
    const p = std.Io.Dir.path.join(c.a, &.{ prefix, "doc", "langref.html" }) catch return null;
    return if (util.exists(c.io, p)) p else null;
}

/// Regenerate the datasets into each of `out_dirs`. The single build path, shared by the normal
/// build (one folder) and --check (two), so they cannot diverge. The extractor runs for all the
/// folders at the same time: the runs share only the std source, which they read. What each
/// printed is relayed in the folders' order once all have ended.
fn regen(c: Ctx, src: Sources, out_dirs: []const []const u8) !void {
    const walker = try buildExtractor(c, src);
    const runs = try c.a.alloc([]const []const u8, out_dirs.len);
    for (out_dirs, runs) |out_dir, *run_argv| {
        try util.makeMapDirs(c.io, c.a, out_dir);
        run_argv.* = try c.a.dupe([]const u8, &.{
            walker,                                        src.root,
            try join(c.a, out_dir, "extracted/nodes.tsv"), try join(c.a, out_dir, "extracted/edges.tsv"),
            try join(c.a, out_dir, "extracted/attrs.tsv"),
        });
    }
    const outs = try proc.parMap(Extracted, c.a, runs.len, runs.len, Extraction{ .io = c.io, .runs = runs }, Extraction.one);
    for (outs, runs) |out, run_argv| try relayChecked(c, try out, run_argv[0], "the extractor");
    for (out_dirs) |out_dir| {
        _ = try langref.run(c.a, c.io, src.builtin_fn, src.langref, try join(c.a, out_dir, "extracted/builtins.tsv"));
        _ = try derive_index.run(c.a, c.io, try join(c.a, out_dir, "extracted/nodes.tsv"), try join(c.a, out_dir, "derived/index.tsv"));
    }
}

const Extracted = anyerror!proc.Output;

/// The extractor runs of one `regen`, one per output folder; `one` is the `proc.parMap` worker.
const Extraction = struct {
    io: std.Io,
    runs: []const []const []const u8,

    fn one(x: Extraction, i: usize) Extracted {
        return proc.capture(std.heap.page_allocator, x.io, x.runs[i]); // zsnag:ok — R009: thread-safe per-lane allocator (parMap worker)
    }
};

/// Build parse/main.zig with the toolchain whose std is being mapped, so the std is parsed by
/// its own release's parser. Only the current Zig is supported (no compatibility shims).
/// Returns the binary's path.
///
/// The binary is kept under .zig-cache/zephem-extract/<zig version>/walk-<key>, the key a hash of
/// the parser's sources and the compiler, and reused while they are unchanged (G12: a rebuild
/// took 14.5 s of every `std`, ~88% of it). A new binary is built into this run's own scratch
/// dir and renamed into place, so a concurrent run never sees half a file; if the rename fails
/// (another run placed it first, or it is running), this run uses its own copy.
fn buildExtractor(c: Ctx, src: Sources) ![]const u8 {
    const dir = try vars.repoFile(c, try c.a.print(".zig-cache/zephem-extract/{s}", .{src.zig_version}));
    try std.Io.Dir.cwd().createDirPath(c.io, dir);
    const key = try extractorKey(c, src);
    const name = try c.a.print("walk-{s}", .{key[0..16]});
    const kept = try join(c.a, dir, name);
    if (util.exists(c.io, kept)) return kept;

    const fresh = try join(c.a, src.scratch, "walk");
    try runChecked(c, &.{
        src.zig_exe,                               "build-exe",
        "-OReleaseSafe",                           try vars.repoFile(c, "parse/main.zig"),
        try c.a.print("-femit-bin={s}", .{fresh}), "--cache-dir",
        try join(c.a, dir, "cache"),
    }, "building the extractor");
    const cwd = std.Io.Dir.cwd();
    cwd.rename(fresh, cwd, kept, c.io) catch return fresh; // this run's copy still works
    try pruneExtractors(c, dir, name);
    return kept;
}

/// The extractor's identity: the compiler (version and path) and every source file in
/// `parse/` (the extractor imports nothing else but std, which the version pins), by name and
/// content, in name order. Hex SHA-256.
fn extractorKey(c: Ctx, src: Sources) ![manifest.hex_len]u8 {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var h = Sha256.init(.{});
    h.update(src.zig_version);
    h.update("\x00");
    h.update(src.zig_exe);
    h.update("\x00");
    const parse_dir = try vars.repoFile(c, "parse");
    var d = try std.Io.Dir.cwd().openDir(c.io, parse_dir, .{ .iterate = true });
    defer d.close(c.io);
    var sources: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(c.io)) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.name, ".zig")) try sources.append(c.a, try c.a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, sources.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    for (sources.items) |n| {
        h.update(n);
        h.update("\x00");
        h.update(try d.readFileAlloc(c.io, n, c.a, .unlimited));
        h.update("\x00");
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

/// Delete the extractors in `dir` other than `keep` (older parser sources). Best effort: one
/// that is running (a concurrent run) cannot be deleted on Windows and stays until next time.
fn pruneExtractors(c: Ctx, dir: []const u8, keep: []const u8) !void {
    var d = try std.Io.Dir.cwd().openDir(c.io, dir, .{ .iterate = true });
    defer d.close(c.io);
    var old: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(c.io)) |e| {
        if (e.kind == .file and std.mem.startsWith(u8, e.name, "walk-") and !std.mem.eql(u8, e.name, keep)) try old.append(c.a, try c.a.dupe(u8, e.name));
    }
    for (old.items) |n| d.deleteFile(c.io, n) catch {}; // zsnag:ok — best effort, see above
}

/// Run `argv`, pass its stderr through, and stop zephem when it fails.
fn runChecked(c: Ctx, argv_: []const []const u8, what: []const u8) !void {
    try relayChecked(c, try proc.capture(c.a, c.io, argv_), argv_[0], what);
}

/// Relay what a finished child wrote to stderr; a non-zero exit ends zephem, naming `what`.
fn relayChecked(c: Ctx, out: proc.Output, exe: []const u8, what: []const u8) !void {
    var er = stdio.stderr().writerStreaming(c.io, try c.a.alloc(u8, 4096));
    try er.interface.writeAll(out.stderr);
    if (out.exit_code != 0) {
        try er.interface.flush();
        argv.unavailable(c, "zephem std: ✗ {s} failed (exit {d}): {s}\n", .{ what, out.exit_code, exe });
    }
    try er.interface.flush();
}

/// The forward-build stats line, re-reading the datasets the way `build_std.nu` did.
fn report(c: Ctx, data_dir: []const u8, w: *std.Io.Writer) !void {
    const nodes = try rel.load(c.a, c.io, try join(c.a, data_dir, "extracted/nodes.tsv"));
    try w.print("           rows: {d}   files: {d}   private: {d}\n", .{ nodes.rows.len, nodes.count("kind", "ns"), nodes.count("vis", "priv") });

    const attrs = try rel.load(c.a, c.io, try join(c.a, data_dir, "extracted/attrs.tsv"));
    try w.print("[attrs]    {d} rows — doc {d} · sig {d} · value {d} · example {d} · paramdoc {d}\n", .{
        attrs.rows.len, attrs.count("attr", "doc"), attrs.count("attr", "sig"), attrs.count("attr", "value"), attrs.count("attr", "example"), attrs.count("attr", "paramdoc"),
    });

    const bt = try rel.load(c.a, c.io, try join(c.a, data_dir, "extracted/builtins.tsv"));
    const n = bt.rows.len;
    try w.print("[builtins] {d} builtins — {d} documented in langref · {d} with an example\n", .{ n, n - bt.count("sig", ""), n - bt.count("example", "") });
}

// ── --check: reproducibility ────────────────────────────────────────────────

fn proveReproducible(c: Ctx, src: Sources, data_dir: []const u8, zver: []const u8, w: *std.Io.Writer) !void {
    try w.print("[check]    proving reproducibility  (zig {s})\n", .{zver});

    // committed hashes (before touching anything) + the recorded manifest
    for (names ++ [_][]const u8{"SHA256SUMS"}) |name| {
        std.Io.Dir.cwd().access(c.io, try join(c.a, data_dir, name), .{}) catch {
            try w.flush();
            argv.unavailable(c, "zephem std --check: ✗ {s} is missing from {s} — run `zephem std` first\n", .{ name, data_dir });
        };
    }
    var committed: [names.len][manifest.hex_len]u8 = undefined;
    for (names, 0..) |name, k| committed[k] = try manifest.sha256File(c.io, c.a, try join(c.a, data_dir, name));
    const man_bytes = try std.Io.Dir.cwd().readFileAlloc(c.io, try join(c.a, data_dir, "SHA256SUMS"), c.a, .unlimited);
    const recorded = try manifest.parse(c.a, man_bytes);

    const dir_a = try join(c.a, src.scratch, "check-a");
    const dir_b = try join(c.a, src.scratch, "check-b");
    try regen(c, src, &.{ dir_a, dir_b });

    var ok = true;
    for (names, 0..) |name, k| {
        const ha = try manifest.sha256File(c.io, c.a, try join(c.a, dir_a, name));
        const hb = try manifest.sha256File(c.io, c.a, try join(c.a, dir_b, name));
        const want = manifest.hexFor(recorded, name);
        const intrinsic = std.mem.eql(u8, &ha, &hb);
        const regression = if (want) |x| std.mem.eql(u8, &ha, x) else false;
        const integrity = if (want) |x| std.mem.eql(u8, &committed[k], x) else false;
        if (!intrinsic or !regression or !integrity) ok = false;
        try w.print("  {s}: intrinsic {s}   reproduces-manifest {s}   on-disk-matches-manifest {s}\n", .{
            name, mark(intrinsic), mark(regression), mark(integrity),
        });
    }

    if (ok) {
        try w.writeAll("reproducible: ✓ two fresh rebuilds agree, reproduce the manifest, and the snapshot matches it\n");
    } else {
        try w.writeAll("reproducible: ✗ DRIFT — the snapshot is NOT provably rebuildable\n");
        try w.flush();
        std.process.exit(1);
    }
}

const mark = util.mark;
const join = util.join;
