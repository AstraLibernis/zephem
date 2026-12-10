// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth/rescue.zig — a container that failed on a compile error may fail on only some of its
//! decls: reflecting evaluates every decl in one compile, so a single `@compileError` or
//! foreign-target decl blanks the whole container (`std.os.linux`, `std.c`, `std.posix`). The
//! rescue finds the decls that fail and reflects the rest.
const std = @import("std");
const proc = @import("../proc.zig");
const gen = @import("gen.zig");
const norm = @import("norm.zig");
const solo = @import("solo.zig");
const util = @import("../util.zig");

const One = solo.One;
const SweepCtx = solo.SweepCtx;

/// Three phases, each spread over the lanes:
///   1. ask the compiler for each failed container's decl names (listing them evaluates none);
///   2. analyse the decls in chunks of `rescue_chunk` (`build-obj -fno-emit-bin`, as the batched
///      probes do), halving a failing chunk until each failing decl stands alone — chunks rather
///      than whole containers, so `std.c`'s hundreds of libc externs do not serialise on one lane;
///   3. reflect each container's clean decls in one run.
/// The container becomes `partial`: every decl that resolves, plus one poison row per decl that
/// fails on its own. A failing decl that is itself a map container (in SKIP) has its own status
/// row and is not repeated; a container that fails only through those is `resolved`. One whose
/// names cannot be listed, or with nothing clean, stays poison.
pub fn rescueAll(a: std.mem.Allocator, sctx: SweepCtx, jobs: usize, results: []One) !void {
    var failed: std.ArrayList(usize) = .empty;
    for (results, 0..) |one, i| if (one.poison) |p| {
        if (std.mem.find(u8, p, "\ttimeout after ") == null) try failed.append(a, i);
    };
    if (failed.items.len == 0) return;

    const Ctx1 = struct { sctx: SweepCtx, idx: []const usize };
    const names = try proc.parMap(?[]const []const u8, a, jobs, failed.items.len, Ctx1{ .sctx = sctx, .idx = failed.items }, struct {
        fn go(x: Ctx1, k: usize) ?[]const []const u8 {
            var r = Rescue.init(x.sctx, x.idx[k], 0);
            return r.declNames();
        }
    }.go);
    if (solo.local.failed()) return error.LocalFailure;

    const Chunk = struct { k: usize, set: []const []const u8 };
    var chunks: std.ArrayList(Chunk) = .empty;
    for (names, 0..) |maybe, k| if (maybe) |ns| {
        var s: usize = 0;
        const step: usize = switch (strategy) {
            .halves => rescue_chunk,
            .adaptive, .direct => adaptive_segment,
        };
        while (s < ns.len) : (s += step) try chunks.append(a, .{ .k = k, .set = ns[s..@min(s + step, ns.len)] });
    };
    const Split = struct { good: []const []const u8, bad: []const []const u8, ok: bool };
    const Ctx2 = struct { sctx: SweepCtx, idx: []const usize, chunks: []const Chunk };
    const splits = try proc.parMap(Split, a, jobs, chunks.items.len, Ctx2{ .sctx = sctx, .idx = failed.items, .chunks = chunks.items }, struct {
        fn go(x: Ctx2, j: usize) Split {
            const ch = x.chunks[j];
            var r = Rescue.init(x.sctx, x.idx[ch.k], j + 1);
            var good: std.ArrayList([]const u8) = .empty;
            var bad: std.ArrayList([]const u8) = .empty;
            if (solo.local.failed()) return .{ .good = &.{}, .bad = &.{}, .ok = false };
            (switch (strategy) {
                .halves => r.bisect(ch.set, &good, &bad),
                .adaptive, .direct => r.adaptive(ch.set, &good, &bad),
            }) catch |e| {
                // a compile Zig refused never errors here: this is the machine (C9)
                solo.local.note(r.cx.io, r.path, "searching its decls", e);
                return .{ .good = &.{}, .bad = &.{}, .ok = false };
            };
            return .{ .good = good.items, .bad = bad.items, .ok = true };
        }
    }.go);
    if (solo.local.failed()) return error.LocalFailure;

    // merge the chunks per container, in decl order (chunks were cut in order)
    const goods = try a.alloc(std.ArrayList([]const u8), failed.items.len);
    const bads = try a.alloc(std.ArrayList([]const u8), failed.items.len);
    const ok = try a.alloc(bool, failed.items.len);
    for (goods, bads, ok, names) |*g, *b, *o, n| {
        g.* = .empty;
        b.* = .empty;
        o.* = n != null;
    }
    for (chunks.items, splits) |ch, sp| {
        if (!sp.ok) ok[ch.k] = false;
        try goods[ch.k].appendSlice(a, sp.good);
        try bads[ch.k].appendSlice(a, sp.bad);
    }
    if (dump_on) for (names, goods, ok, 0..) |maybe, g, o, k| if (maybe) |ns| if (o) {
        // the ground truth for the rescue workbench: every decl, in the order tested, and
        // whether it analyses cleanly (anything not clean failed on its own)
        for (ns, 0..) |n, pos| {
            const clean = for (g.items) |x| {
                if (std.mem.eql(u8, x, n)) break true;
            } else false;
            try dump_lines.print(a, "{s}\t{d}\t{s}\t{s}\n", .{ sctx.targets[failed.items[k]], pos, n, if (clean) "ok" else "fail" });
        }
    };

    const Ctx3 = struct { sctx: SweepCtx, idx: []const usize, goods: []const std.ArrayList([]const u8), bads: []const std.ArrayList([]const u8), ok: []const bool };
    const rescued = try proc.parMap(?One, a, jobs, failed.items.len, Ctx3{ .sctx = sctx, .idx = failed.items, .goods = goods, .bads = bads, .ok = ok }, struct {
        fn go(x: Ctx3, k: usize) ?One {
            if (!x.ok[k] or x.goods[k].items.len == 0) return null;
            var r = Rescue.init(x.sctx, x.idx[k], std.math.maxInt(u32));
            const rows = r.reflect(x.goods[k].items) orelse return null;
            const bad = x.bads[k].items;
            const status = r.a.print("{s}\t{s}\t{d}", .{ r.path, if (bad.len > 0) "partial" else "resolved", rows.len }) catch |e| {
                solo.local.note(r.cx.io, r.path, "recording its status", e);
                return null;
            };
            return .{ .status = status, .resolved = rows, .poison = null, .decl_poison = bad };
        }
    }.go);
    if (solo.local.failed()) return error.LocalFailure;
    for (failed.items, rescued) |i, maybe| if (maybe) |one| {
        results[i] = one;
    };
}

/// `zephem depth --rescue-dump FILE`: one line per rescued decl (container, position, name,
/// ok|fail), the ground truth for testing other search strategies offline (lab E78).
pub var dump_on = false;
pub var dump_lines: std.ArrayList(u8) = .empty;

/// How the rescue searches a container for its failing decls (`zephem depth --rescue S`):
/// - `direct` (default): the adaptive search, each check written as one function per decl (a
///   direct `@field`) instead of the ONLY filter that scans every decl of the container: same
///   checks and verdicts, ~29% less lane time on the 33 Windows containers that need a rescue
///   (lab E80); a full Windows sweep with it is byte-identical to the committed map.
/// - `adaptive`: segments of 64 walked in groups sized from the failure rate seen, checks via the
///   ONLY filter: 1,612 compiles vs 2,194 for `halves`, ~30% less lane time (lab E79).
/// - `halves`: chunks of 16 halved on failure. The last two are kept to re-prove the same bytes.
pub const Strategy = enum { halves, adaptive, direct };
pub var strategy: Strategy = .direct;

/// Decls per adaptive segment: the unit handed to a lane (E78: 32, 64 and 128 model the same).
const adaptive_segment = 64;

/// Decls per rescue chunk: small enough that a chunk of libc externs bisects in a few seconds,
/// large enough that a clean chunk costs one compile.
const rescue_chunk = 16;

/// The first error line a per-decl compile (`gen.perDeclProbe`, written to `file`, functions in
/// `ranges`) gave each decl, or null for a decl it named no error for. An error belongs to decl
/// k when it lies in k's function, or when its reference trace names `zephem_d<k>`. Used by the
/// pre-sweep self-test to prove the generated functions blame exactly the failing decl.
///
/// Not used to record reasons (lab E80): which decls fail it gets right (no false blame in
/// 3,490), but an error two decls share is reported once, for one of them, so the other may be
/// given its second error (std.heap.brk_allocator: `:187` instead of its own first, `:15`).
pub fn attribute(a: std.mem.Allocator, stderr: []const u8, file: []const u8, ranges: []const [2]usize) ![]?[]const u8 {
    const first = try a.alloc(?[]const u8, ranges.len);
    @memset(first, null);
    var head: ?[]const u8 = null; // the current error's first line, until it is attributed
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        if (raw.len > 0 and raw[0] != ' ' and raw[0] != '\t') if (std.mem.find(u8, raw, ": error: ")) |at| {
            head = raw;
            if (norm.genLine(raw[0..at], file)) |ln| for (ranges, 0..) |rg, k| {
                if (ln >= rg[0] and ln <= rg[1]) {
                    if (first[k] == null) first[k] = raw;
                    head = null;
                    break;
                }
            };
            continue;
        };
        const h = head orelse continue;
        const at = std.mem.find(u8, raw, "zephem_d") orelse continue;
        var end = at + "zephem_d".len;
        while (end < raw.len and std.ascii.isDigit(raw[end])) end += 1;
        const k = std.fmt.parseInt(usize, raw[at + "zephem_d".len .. end], 10) catch continue;
        if (k >= ranges.len) continue;
        if (first[k] == null) first[k] = h;
        head = null;
    }
    return first;
}

/// One container's rescue compiles. Thread-safe like `reflectOne`: page-allocator only, scratch
/// files unique per (container, chunk, compile).
const Rescue = struct {
    a: std.mem.Allocator,
    cx: SweepCtx,
    path: []const u8,
    skip: []const []const u8,
    i: usize,
    part: usize, // the rescue chunk (0 for the names, maxInt for the final run)
    n: usize = 0, // compiles so far in this chunk: names the scratch files
    last: []const u8 = "", // the scratch file of the latest compile (normReason strips it)

    fn init(cx: SweepCtx, i: usize, part: usize) Rescue {
        return .{ .a = std.heap.page_allocator, .cx = cx, .path = cx.targets[i], .skip = cx.skips[i], .i = i, .part = part }; // zsnag:ok — R009: thread-safe per-lane allocator, as in reflectOne
    }

    fn scratch(r: *Rescue) ![]const u8 {
        r.n += 1;
        return r.a.print("{s}/x-{d}-{d}-{d}.zig", .{ r.cx.scratch_dir, r.i, r.part, r.n });
    }

    fn source(r: *Rescue, set: ?[]const []const u8) ![]const u8 {
        return gen.rescueSource(r.a, r.cx.template, r.path, r.skip, set);
    }

    /// The container's decl names as the compiler lists them, or null if that does not compile.
    /// Null too when this machine fails (recorded in `solo.local`; the sweep then stops).
    fn declNames(r: *Rescue) ?[]const []const u8 {
        return r.declNamesOrErr() catch |e| {
            solo.local.note(r.cx.io, r.path, "listing its decls", e);
            return null;
        };
    }

    fn declNamesOrErr(r: *Rescue) !?[]const []const u8 {
        const body = try gen.declNamesMain(r.a, try r.source(null));
        const out = try r.compile(.run, body);
        if (out.exit_code != 0) return null; // the compiler's answer: the names cannot be listed
        var names: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, out.stdout, '\n');
        while (lines.next()) |ln| if (ln.len > 0) try names.append(r.a, ln);
        return names.items;
    }

    /// Analyse `set`: true when it fails. A set that passes is recorded good; a single decl that
    /// fails becomes a poison row (none for a map container: its own status row says it).
    fn tryset(r: *Rescue, set: []const []const u8, good: *std.ArrayList([]const u8), bad: *std.ArrayList([]const u8)) !bool {
        const body = if (strategy == .direct) blk: {
            const ranges = try r.a.alloc([2]usize, set.len);
            break :blk try gen.perDeclProbe(r.a, try r.source(null), set, ranges);
        } else try gen.rescueProbe(r.a, try r.source(set));
        const out = try r.compile(.analyse, body);
        if (out.exit_code == 0) {
            try good.appendSlice(r.a, set);
            return false;
        }
        if (set.len == 1) {
            for (r.skip) |c| if (std.mem.eql(u8, gen.bareName(c), set[0])) return true;
            const why = if (out.exit_code == 124)
                try r.a.print("timeout after {d}s", .{r.cx.timeout_s})
            else
                norm.normReason(r.a, norm.firstErrorLine(out.stderr), r.cx.std_dir, r.last);
            try bad.append(r.a, try r.a.print("{s}.{s}\t{s}", .{ r.path, try gen.quoteDecl(r.a, set[0]), if (why.len > 0) why else "compile failed" }));
        }
        return true;
    }

    /// The adaptive search (lab E78, H-2026-12-10-6): walk `set` in groups sized from the
    /// failure rate seen so far in it (about one failure per group: ~0.7/p decls, 2 to 64), and
    /// one decl at a time once 30% or more fail. A failing group is searched by `quarters`.
    /// Finds the same failing decls as `bisect`, in the same order.
    fn adaptive(r: *Rescue, set: []const []const u8, good: *std.ArrayList([]const u8), bad: *std.ArrayList([]const u8)) !void {
        var seen: usize = 0;
        var fails: usize = 0;
        var i: usize = 0;
        while (i < set.len) {
            // smoothed rate p = (fails+1)/(seen+2); dense when p >= 0.3
            const dense = (fails + 1) * 10 >= (seen + 2) * 3;
            const size: usize = if (dense) 1 else std.math.clamp((7 * (seen + 2) + 5 * (fails + 1)) / (10 * (fails + 1)), 2, 64);
            const group = set[i..@min(i + size, set.len)];
            if (try r.tryset(group, good, bad)) fails += if (group.len == 1) 1 else try r.quarters(group, good, bad);
            seen += group.len;
            i += group.len;
        }
    }

    /// `set` (2+ decls) failed as a whole: test its quarters, and search each failing one the
    /// same way. When every quarter but the last passed, the last must hold the failure, so it is
    /// split without being tested whole (a single decl is always tested: its compile gives the
    /// reason). Returns the failing decls found.
    fn quarters(r: *Rescue, set: []const []const u8, good: *std.ArrayList([]const u8), bad: *std.ArrayList([]const u8)) !usize {
        const parts = @min(4, set.len);
        const size = (set.len + parts - 1) / parts;
        var found: usize = 0;
        var s: usize = 0;
        while (s < set.len) : (s += size) {
            const part = set[s..@min(s + size, set.len)];
            const last = s + size >= set.len;
            if (last and found == 0 and part.len > 1) {
                found += try r.quarters(part, good, bad);
            } else if (try r.tryset(part, good, bad)) {
                found += if (part.len == 1) 1 else try r.quarters(part, good, bad);
            }
        }
        return found;
    }

    /// Analyse `set`; when it fails, split it, down to single decls, which become poison rows.
    fn bisect(r: *Rescue, set: []const []const u8, good: *std.ArrayList([]const u8), bad: *std.ArrayList([]const u8)) !void {
        if (set.len == 0) return;
        if (!try r.tryset(set, good, bad) or set.len == 1) return;
        const mid = set.len / 2;
        try r.bisect(set[0..mid], good, bad);
        try r.bisect(set[mid..], good, bad);
    }

    /// Reflect `set` (decls that analyse cleanly) in one run: their rows, or null if it fails.
    /// Null too when this machine fails (recorded in `solo.local`; the sweep then stops).
    fn reflect(r: *Rescue, set: []const []const u8) ?[]const []const u8 {
        return r.reflectOrErr(set) catch |e| {
            solo.local.note(r.cx.io, r.path, "reflecting its clean decls", e);
            return null;
        };
    }

    fn reflectOrErr(r: *Rescue, set: []const []const u8) !?[]const []const u8 {
        const body = try gen.reflectMain(r.a, try r.source(set));
        const out = try r.compile(.run, body);
        if (out.exit_code != 0) return null; // the compiler's answer: the container stays poison
        return try solo.parseRows(r.a, out.stdout, false);
    }

    /// Write `body` to a fresh scratch file and compile it.
    /// Analyse-only checks go to a kept-running compiler when the sweep has a pool (the default; not with `--cold`).
    fn compile(r: *Rescue, how: solo.How, body: []const u8) !proc.Output {
        _ = solo.compiles_rescue.fetchAdd(1, .monotonic);
        if (how == .analyse) return solo.analyse(r.a, r.cx.io, r.cx.zig_exe, r.path, try r.scratch(), body, r.cx.timeout_s, &r.last);
        const file = try r.scratch();
        r.last = file;
        try util.writeFile(r.cx.io, file, body);
        return solo.compile(r.a, r.cx.io, r.cx.zig_exe, how, file, r.cx.timeout_s);
    }
};
