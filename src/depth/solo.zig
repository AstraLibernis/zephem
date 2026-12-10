// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth/solo.zig — the reference path: ONE container per `zig run` of the template with its
//! TARGET lines rewritten, plus the state every sweep path shares (the sweep's inputs, one
//! container's verdict, the compile counters). The batched sweep and the rescue settle anything
//! they cannot through `soloReflect`, so a container reflected alone gives the same bytes
//! whichever sweep drove it.
const std = @import("std");
const proc = @import("../proc.zig");
const gen = @import("gen.zig");
const norm = @import("norm.zig");
const util = @import("../util.zig");
const warm = @import("warm.zig");

/// One container's verdict. Slices are page_allocator-owned (built on a worker thread).
pub const One = struct {
    status: []const u8, // "path\tstatus\tn_rows"
    resolved: []const []const u8, // resolved rows (normalized), empty if poison/skipped
    poison: ?[]const u8, // "path\treason", or null
    skipped: bool = false, // structurally unreflectable (a `()` factory container) — not attempted
    /// reached only through a private decl (`'x' is not marked 'pub'`): not reflectable from
    /// outside its file, which is a fact about the path, not a failure of the container
    private: bool = false,
    /// a `partial` container (rescued): its decls that still fail, one "path.decl\treason" each
    decl_poison: []const []const u8 = &.{},
};

/// The sweep's read-only inputs, shared by every lane.
pub const SweepCtx = struct {
    io: std.Io,
    zig_exe: []const u8,
    template: []const u8,
    std_dir: []const u8,
    scratch_dir: []const u8,
    timeout_s: u32,
    targets: []const []const u8,
    skips: []const []const []const u8, // per-target direct-child names to SKIP
    values: []const bool, // per-target: a const or alias (a value its parent reflects), not a container
};

/// Compiles per kind, reported after a sweep: probe and run batches (and their split halves),
/// one-container solo runs, and the rescue's per-decl compiles.
pub var compiles_probe = std.atomic.Value(usize).init(0);
pub var compiles_run = std.atomic.Value(usize).init(0);
pub var compiles_solo = std.atomic.Value(usize).init(0);
pub var compiles_rescue = std.atomic.Value(usize).init(0);

/// Zero the counters: each sweep reports its own compiles (`--check` runs two in one process).
pub fn resetCompiles() void {
    compiles_probe.store(0, .monotonic);
    compiles_run.store(0, .monotonic);
    compiles_solo.store(0, .monotonic);
    compiles_rescue.store(0, .monotonic);
}

/// How a scratch file is compiled: `zig run`, or analysis only (`build-obj -fno-emit-bin`).
pub const How = enum { run, analyse };

/// How `zig run` builds. Always Zig's default code generator: `-fno-llvm` builds quicker but
/// changes facts (std.lang.VaList is "disabled due to miscompilations" only under LLVM;
/// std.os.wasi links only without LLD), and the map records what a default compile says (lab
/// E77). `cache_dir`: a cache of the sweep's own, so it can be cleared to measure a cold run
/// (unset: Zig's default cache).
pub const RunOptions = struct { cache_dir: ?[]const u8 = null };
pub var run_options: RunOptions = .{};

fn runArgv(a: std.mem.Allocator, zig_exe: []const u8, file: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ zig_exe, "run" });
    if (run_options.cache_dir) |d| try argv.appendSlice(a, &.{ "--cache-dir", d });
    try argv.append(a, file);
    return argv.items;
}

pub fn compile(a: std.mem.Allocator, io: std.Io, zig_exe: []const u8, how: How, file: []const u8, timeout_s: u32) !proc.Output {
    const t = std.Io.Clock.awake.now(io);
    const out = switch (how) {
        .run => proc.runTimed(a, io, try runArgv(a, zig_exe, file), timeout_s),
        .analyse => proc.runTimed(a, io, &.{ zig_exe, "build-obj", "-fno-emit-bin", warm.proc_ref_trace, file }, timeout_s),
    };
    if (compile_log.on) compile_log.add(io, how, file, null, t, if (out) |o| o.exit_code else |_| -1);
    return out;
}

/// Analyse `body` (no binary): on a kept-running compiler when the sweep has a pool (the default; not with `--cold`),
/// else written to `name` and compiled fresh. `used` is set to the file actually compiled —
/// the one the compiler's error locations name.
pub fn analyse(a: std.mem.Allocator, io: std.Io, zig_exe: []const u8, job: []const u8, name: []const u8, body: []const u8, timeout_s: u32, used: *[]const u8) !proc.Output {
    if (warm.pool) |p| {
        const t = std.Io.Clock.awake.now(io);
        const out = p.check(a, io, zig_exe, job, body, timeout_s, used);
        if (compile_log.on) compile_log.add(io, .analyse, name, body, t, if (out) |o| o.exit_code else |_| -1);
        return out;
    }
    used.* = name;
    try util.writeFile(io, name, body);
    return compile(a, io, zig_exe, .analyse, name, timeout_s);
}

/// The compile log (`zephem depth --log FILE`), an instrument for the sweep study: one line per
/// compile, appended by every lane: `phase · how · items · wall_ms · exit · file`. The phase
/// comes from the scratch file's name (`p-` probe, `r-` run batch, `r-<i>` solo, `x-` rescue);
/// `items` counts the probes (`export fn`) or run blocks (`#zephem-target`) in the file, 1 for
/// a solo or rescue compile. exit -1: the compile could not be started or timed.
pub const Log = struct {
    on: bool = false,
    mutex: std.Io.Mutex = .init,
    lines: std.ArrayList(u8) = .empty,

    /// `name` is the scratch name that says the phase; `src` the compiled source (read from
    /// `name` when null — a warm check writes its compiler's root file instead, which another
    /// lane may already have rewritten).
    pub fn add(l: *Log, io: std.Io, how: How, name: []const u8, src_in: ?[]const u8, start: std.Io.Timestamp, exit: i64) void {
        const ms = @divTrunc(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);
        const base = std.Io.Dir.path.basename(name);
        const dashes = std.mem.count(u8, base, "-");
        const phase = if (std.mem.startsWith(u8, base, "p-")) "probe" else if (std.mem.startsWith(u8, base, "x-")) "rescue" else if (dashes == 1) "solo" else "run";
        const a = std.heap.page_allocator; // zsnag:ok — R009: called from any lane; the log outlives the sweep
        var items: usize = 1;
        const read = if (src_in == null) std.Io.Dir.cwd().readFileAlloc(io, name, a, .unlimited) catch null else null;
        defer if (read) |r| a.free(r);
        if (src_in orelse read) |src| {
            const n = std.mem.count(u8, src, "\nexport fn ") + std.mem.count(u8, src, "#zephem-target");
            if (n > 0) items = n;
            // a rescue compile analyses or reflects the decls named in its ONLY list
            if (std.mem.find(u8, src, "const ONLY: ?[]const []const u8 = &")) |k| {
                const end = std.mem.findScalarPos(u8, src, k, '\n') orelse src.len;
                items = std.mem.count(u8, src[k..end], "\"") / 2;
            }
        }
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        l.lines.print(a, "{s}\t{s}\t{d}\t{d}\t{d}\t{s}\n", .{ phase, @tagName(how), items, ms, exit, base }) catch {}; // zsnag:ok — an instrument line lost to OOM must not stop the sweep
    }
};
pub var compile_log: Log = .{};

/// Per-lane unit of work. Thread-safe: reads only shared read-only state and allocates from the
/// page allocator (never a shared arena). Returns page_allocator-owned strings.
pub fn reflectOne(cx: SweepCtx, i: usize) One {
    const a = std.heap.page_allocator; // zsnag:ok — R009: thread-safe per-lane allocator, see the doc comment
    const path = cx.targets[i];
    const skip = cx.skips[i];

    // A `()` factory container is an UNINSTANTIATED generic — `@import("std").Foo()` can't be
    // reflected standalone (the compiler needs the type args), so it would only ever poison.
    // Skip it structurally (no compile, no wasted process) — its real members are Phase D
    // (instantiate the generic, then reflect). Provably safe: no `()` container resolves.
    if (notAnExpression(path) or cx.values[i]) return skippedOne(a, path);
    if (local.failed()) return local.fail(path, "", error.Unexpected); // the sweep is failing: stop taking work

    const rfile = a.print("{s}/r-{d}.zig", .{ cx.scratch_dir, i }) catch |e| return local.fail(path, "naming its scratch file", e);
    return soloReflect(a, cx.io, cx.zig_exe, cx.template, cx.std_dir, cx.timeout_s, path, skip, rfile);
}

/// A failure of this machine during a sweep, not of Zig: out of memory, a scratch file that
/// cannot be written, a compiler that cannot be started. Any lane records it (the first one
/// wins); the other lanes stop taking work (`local.failed()`), and the sweep returns
/// `error.LocalFailure`, which `zephem depth` reports with this cause, exit 3, writing nothing.
/// Before (C5, C9) a batch panicked the whole process, the solo path wrote a poison row such as
/// `spawn failed` as if std had failed to compile, and the rescue silently left its container
/// poison.
///
/// Lock-free, so a verdict builder with no `Io` can record one too: the first lane to claim it
/// writes the cause; the cause is read only after every lane has joined (`zephem depth`).
pub const Local = struct {
    claimed: std.atomic.Value(bool) = .init(false),
    is_set: std.atomic.Value(bool) = .init(false),
    path: []const u8 = "",
    what: []const u8 = "",
    err: anyerror = error.Unexpected,

    /// Record the failure (if it is the first) and return a placeholder verdict for `path`: the
    /// sweep fails, so it is never written.
    pub fn fail(l: *Local, path: []const u8, what: []const u8, err: anyerror) One {
        l.note(path, what, err);
        return .{ .status = path, .resolved = &.{}, .poison = null };
    }

    pub fn note(l: *Local, path: []const u8, what: []const u8, err: anyerror) void {
        if (l.claimed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return; // not the first
        l.path = path;
        l.what = what;
        l.err = err;
        l.is_set.store(true, .release);
    }

    pub fn failed(l: *Local) bool {
        return l.is_set.load(.acquire);
    }

    pub fn reset(l: *Local) void {
        l.* = .{};
    }
};
pub var local: Local = .{};

/// Reflect ONE container via the solo `resolve.zig` template — the canonical path. Shared by the
/// solo sweep and by the batch sweep's size-1 bisect base case / special-path fallback, so a
/// container reflected alone here produces byte-identical output regardless of which sweep drove it.
fn soloReflect(a: std.mem.Allocator, io: std.Io, zig_exe: []const u8, template: []const u8, std_dir: []const u8, timeout_s: u32, path: []const u8, skip: []const []const u8, rfile: []const u8) One {
    // A failure of this machine is never a poison row (C9): it fails the sweep with its cause.
    const src = gen.genSource(a, template, path, skip) catch |e| return local.fail(path, "writing its source", e);
    util.writeFile(io, rfile, src) catch |e| return local.fail(path, "writing its scratch file", e);
    const out = compile(a, io, zig_exe, .run, rfile, timeout_s) catch |e| return local.fail(path, "starting the compiler", e);

    if (out.exit_code == 0) {
        // Out of memory here must not produce a container marked `resolved` with rows missing.
        const rows = parseRows(a, out.stdout, true) catch |e| return local.fail(path, "reading the resolver's output", e);
        const status = a.print("{s}\tresolved\t{d}", .{ path, rows.len }) catch |e| return local.fail(path, "recording its status", e);
        return .{ .status = status, .resolved = rows, .poison = null };
    }
    // out of memory here used to write a different reason ("timeout", "exit") as Zig's
    if (out.exit_code == 124) {
        return poisonOne(a, path, a.print("timeout after {d}s", .{timeout_s}) catch |e| return local.fail(path, "recording its timeout", e));
    }
    var reason = norm.normReason(a, norm.firstErrorLine(out.stderr), std_dir, rfile);
    if (reason.len == 0) reason = a.print("exit {d}", .{out.exit_code}) catch |e| return local.fail(path, "recording its exit code", e);
    return poisonOne(a, path, reason);
}

/// Parse resolver stdout into normalized rows. `has_header` skips the leading `path\tkind\tdetail`.
/// Fails rather than dropping a row: this used to `catch {}` the append and return an empty
/// slice on a failed `toOwnedSlice`, so an allocation failure silently shortened resolved.tsv.
pub fn parseRows(a: std.mem.Allocator, stdout: []const u8, has_header: bool) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    if (has_header) _ = lines.next();
    while (lines.next()) |ln| {
        if (ln.len == 0) continue;
        try rows.append(a, try norm.normRow(a, ln));
    }
    return rows.toOwnedSlice(a);
}

/// A `()` factory container is structurally unreflectable standalone — recorded as skipped.
/// Out of memory while building a verdict is a local failure, not a shorter row: these used to
/// fall back to the bare path (`catch path`), a status line with no status and a poison line
/// with no reason (C4, found beside it).
pub fn skippedOne(a: std.mem.Allocator, path: []const u8) One {
    const status = a.print("{s}\tskipped\t0", .{path}) catch |e| return local.fail(path, "recording it as skipped", e);
    return .{ .status = status, .resolved = &.{}, .poison = null, .skipped = true };
}

pub fn poisonOne(a: std.mem.Allocator, path: []const u8, reason: []const u8) One {
    if (std.mem.startsWith(u8, reason, "<gen>") and std.mem.find(u8, reason, "is not marked 'pub'") != null) {
        const status = a.print("{s}\tprivate\t0", .{path}) catch |e| return local.fail(path, "recording it as private", e);
        return .{ .status = status, .resolved = &.{}, .poison = null, .private = true };
    }
    const status = a.print("{s}\tpoison\t0", .{path}) catch |e| return local.fail(path, "recording its poison", e);
    const p = a.print("{s}\t{s}", .{ path, reason }) catch |e| return local.fail(path, "recording its poison", e);
    return .{ .status = status, .resolved = &.{}, .poison = p };
}

/// A container no Zig expression reaches, so there is nothing to reflect: an uninstantiated `()`
/// factory (the compiler needs its type args), a `[…]` switch/if variant (one platform's arm,
/// not this target's value — the const itself is reflected), or a private file node `@"f.zig"`
/// (the rest of a file std reaches only through a re-export).
pub fn notAnExpression(path: []const u8) bool {
    return std.mem.find(u8, path, "()") != null or std.mem.find(u8, path, ".[") != null or
        std.mem.find(u8, path, ".zig\"") != null;
}
