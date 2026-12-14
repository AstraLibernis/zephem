// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The timing driver: what each zephem command costs, measured the lab's way (provenance
//! METHOD.md, "Rules of a fair test"). Every run goes through zstrata's runtimer (a Windows job
//! object: the whole process tree's wall, CPU, peak memory and the machine's load), one discarded
//! warm-up per contender, then N rounds (default 4) with the contenders in rotating order; each
//! run is checked against the first contender's warm-up (exit code, stdout, the files a case
//! names), and a run that differs fails the case: a fast wrong answer is not timed.
//!
//!     zig build bench -- [--rounds N] [--exe NAME=PATH]... [--out FILE] [CASE...]
//!
//! With no --exe the contender is zig-out/bin/zephem (`zephem`); two or more compare builds
//! (A B, B A, ...). Cases are in tools/bench/cases.txt; naming some runs only those. Every run is
//! appended to --out as one JSON line (default .zig-cache/bench/runs.jsonl); the summary is
//! printed: median wall time with its range, median CPU time (user + kernel), peak memory, and
//! the cores other programs kept busy during the run (a run with more than 0.5 such cores is
//! marked `busy`; its number is not trusted).
//!
//! The case file, one directive per line (`#` starts a comment):
//!
//!     case NAME            starts a case
//!     env NAME=VALUE       set for the run (repeatable)
//!     run ARGS...          the zephem arguments (exactly one per case)
//!     mask-ms              in stdout, a number right before " ms" is not compared
//!     files PATH...        files whose bytes must match the reference run's
//!     clean PATHSPEC...    `git status --porcelain` on these must be empty after every run
//!     cooldown SECONDS     idle time before each run (after heavy runs, rule 12)
//!     exit CODE            the exit code every run must have (default 0)
//!
//! `$RUN` is an empty directory made fresh before every run (outside the repository), so a case
//! can point a cache or an output there and every run starts cold. Before anything is timed the
//! runtimer's machine conditions must carry no warning (power, power mode, timer), and the
//! zcanon daemon must not be running. Exit codes: 0 done, 1 a run failed or differed, 2 usage,
//! 3 the driver could not run.
const std = @import("std");
const stdio = @import("stdio");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const runtimer = "../zstrata/measure/windows/zig-out/bin/zstrata-runtimer.exe";
const zcanon = "../zcanon/zig-out/bin/zcanon.exe";
const cases_path = "tools/bench/cases.txt";

var out_buf: [8192]u8 = undefined;

fn say(io: Io, comptime fmt: []const u8, args: anytype) void {
    var w = stdio.stdout().writerStreaming(io, &out_buf);
    w.interface.print(fmt, args) catch return; // nowhere else to report a failed write
    w.interface.flush() catch return;
}

fn fail(io: Io, comptime fmt: []const u8, args: anytype) noreturn {
    say(io, "bench: " ++ fmt ++ "\n", args);
    std.process.exit(3);
}

const Case = struct {
    name: []const u8,
    env: std.ArrayList([2][]const u8) = .empty,
    args: []const []const u8 = &.{},
    mask_ms: bool = false,
    files: []const []const u8 = &.{},
    clean: []const []const u8 = &.{},
    cooldown_s: i64 = 0,
    exit: i64 = 0,
};

const Contender = struct { name: []const u8, exe: []const u8 };

/// What one run produced and cost.
const Run = struct {
    exit: i64,
    stdout: []const u8,
    files: []const [32]u8,
    wall_ms: f64,
    cpu_ms: f64,
    peak_mb: f64,
    other_cores: f64,
    json: []const u8,
};

const Ctx = struct {
    io: Io,
    a: Allocator,
    env: *const std.process.Environ.Map,
    run_dir: []const u8,
    ncpu: f64,
    log: std.ArrayList(u8) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);

    var rounds: usize = 4;
    var out_path: []const u8 = ".zig-cache/bench/runs.jsonl";
    var contenders: std.ArrayList(Contender) = .empty;
    var only: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--rounds") and i + 1 < argv.len) {
            i += 1;
            rounds = std.fmt.parseInt(usize, argv[i], 10) catch usage(io, "--rounds takes a number");
            if (rounds == 0) usage(io, "--rounds must be at least 1");
        } else if (std.mem.eql(u8, arg, "--out") and i + 1 < argv.len) {
            i += 1;
            out_path = argv[i];
        } else if (std.mem.eql(u8, arg, "--exe") and i + 1 < argv.len) {
            i += 1;
            const eq = std.mem.findScalar(u8, argv[i], '=') orelse usage(io, "--exe takes NAME=PATH");
            try contenders.append(a, .{ .name = argv[i][0..eq], .exe = argv[i][eq + 1 ..] });
        } else if (std.mem.startsWith(u8, arg, "-")) {
            usage(io, "unknown flag or missing value");
        } else {
            try only.append(a, arg);
        }
    }
    if (contenders.items.len == 0) try contenders.append(a, .{ .name = "zephem", .exe = "zig-out/bin/zephem.exe" });
    const cwd = Io.Dir.cwd();
    for (contenders.items) |*c| c.exe = cwd.realPathFileAlloc(io, c.exe, a) catch |e| fail(io, "{s}: {t}", .{ c.exe, e });
    cwd.access(io, runtimer, .{}) catch fail(io, "no runtimer at {s} (zig build runtimer in zstrata/measure/windows)", .{runtimer});

    const text = cwd.readFileAlloc(io, cases_path, a, .limited(1 << 20)) catch |e| fail(io, "{s}: {t}", .{ cases_path, e });
    const all = try parseCases(a, io, text);
    var picked: std.ArrayList(Case) = .empty;
    for (all) |c| {
        if (only.items.len == 0) {
            try picked.append(a, c);
            continue;
        }
        for (only.items) |n| if (std.mem.eql(u8, n, c.name)) try picked.append(a, c);
    }
    for (only.items) |n| {
        for (all) |c| {
            if (std.mem.eql(u8, n, c.name)) break;
        } else usage(io, try a.print("no case named `{s}` in {s}", .{ n, cases_path }));
    }

    const tmp = init.environ_map.get("TEMP") orelse init.environ_map.get("TMPDIR") orelse "/tmp";
    var cx: Ctx = .{
        .io = io,
        .a = a,
        .env = init.environ_map,
        .run_dir = try std.Io.Dir.path.join(a, &.{ tmp, "zephem-bench", "run" }),
        .ncpu = @floatFromInt(std.Thread.getCpuCount() catch 1),
    };
    try preflight(&cx);

    if (std.Io.Dir.path.dirname(out_path)) |d| cwd.createDirPath(io, d) catch |e| fail(io, "{s}: {t}", .{ d, e });
    var failed = false;
    say(io, "{s:<16} {s:<10} {s:>10} {s:>19} {s:>10} {s:>9} {s:>6}  {s}\n", .{ "case", "build", "wall ms", "range", "cpu ms", "peak MB", "other", "runs" });
    for (picked.items) |case| {
        if (!try bench(&cx, case, contenders.items, rounds)) failed = true;
        // append as we go, so an interrupted session keeps what it measured
        const f = cwd.openFile(io, out_path, .{ .mode = .write_only }) catch |e| switch (e) {
            error.FileNotFound => try cwd.createFile(io, out_path, .{}),
            else => fail(io, "{s}: {t}", .{ out_path, e }),
        };
        defer f.close(io);
        const end = try f.length(io);
        try f.writePositionalAll(io, cx.log.items, end);
        cx.log.clearRetainingCapacity();
    }
    cwd.deleteTree(io, cx.run_dir) catch |e| say(io, "bench: could not remove {s}: {t}\n", .{ cx.run_dir, e });
    if (failed) std.process.exit(1);
}

fn usage(io: Io, why: []const u8) noreturn {
    say(io, "bench: {s}\nusage: zig build bench -- [--rounds N] [--exe NAME=PATH]... [--out FILE] [CASE...]\n", .{why});
    std.process.exit(2);
}

fn parseCases(a: Allocator, io: Io, text: []const u8) ![]Case {
    var cases: std.ArrayList(Case) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        while (it.next()) |w| try words.append(a, w);
        const cmd = words.items[0];
        const rest = words.items[1..];
        if (std.mem.eql(u8, cmd, "case")) {
            if (rest.len != 1) fail(io, "{s}:{d}: case takes one name", .{ cases_path, n });
            try cases.append(a, .{ .name = rest[0] });
            continue;
        }
        if (cases.items.len == 0) fail(io, "{s}:{d}: `{s}` before any case", .{ cases_path, n, cmd });
        const c = &cases.items[cases.items.len - 1];
        if (std.mem.eql(u8, cmd, "env")) {
            for (rest) |kv| {
                const eq = std.mem.findScalar(u8, kv, '=') orelse fail(io, "{s}:{d}: env takes NAME=VALUE", .{ cases_path, n });
                try c.env.append(a, .{ kv[0..eq], kv[eq + 1 ..] });
            }
        } else if (std.mem.eql(u8, cmd, "run")) {
            c.args = rest;
        } else if (std.mem.eql(u8, cmd, "mask-ms")) {
            c.mask_ms = true;
        } else if (std.mem.eql(u8, cmd, "files")) {
            c.files = rest;
        } else if (std.mem.eql(u8, cmd, "clean")) {
            c.clean = rest;
        } else if (std.mem.eql(u8, cmd, "exit")) {
            if (rest.len != 1) fail(io, "{s}:{d}: exit takes a code", .{ cases_path, n });
            c.exit = std.fmt.parseInt(i64, rest[0], 10) catch fail(io, "{s}:{d}: exit takes a code", .{ cases_path, n });
        } else if (std.mem.eql(u8, cmd, "cooldown")) {
            if (rest.len != 1) fail(io, "{s}:{d}: cooldown takes seconds", .{ cases_path, n });
            c.cooldown_s = std.fmt.parseInt(i64, rest[0], 10) catch fail(io, "{s}:{d}: cooldown takes seconds", .{ cases_path, n });
        } else fail(io, "{s}:{d}: unknown directive `{s}`", .{ cases_path, n, cmd });
    }
    return cases.items;
}

/// Refuse to time on a setup known to skew numbers: runtimer's condition warnings (power,
/// power mode, timer resolution) and a running zcanon daemon (it recompiles on edits).
fn preflight(cx: *Ctx) !void {
    const z = std.process.run(cx.a, cx.io, .{ .argv = &.{ zcanon, "daemon", "status" } }) catch |e| fail(cx.io, "zcanon daemon status: {t}", .{e});
    if (std.mem.find(u8, z.stdout, "no daemon running") == null) fail(cx.io, "the zcanon daemon is running; stop it first (zcanon daemon stop): {s}", .{std.mem.trim(u8, z.stdout, " \r\n")});
    try freshRunDir(cx);
    const probe = try std.Io.Dir.path.join(cx.a, &.{ cx.run_dir, "probe.out" });
    const r = std.process.run(cx.a, cx.io, .{ .argv = &.{ runtimer, probe, ".", "git", "--version" } }) catch |e| fail(cx.io, "runtimer: {t}", .{e});
    if (std.mem.find(u8, r.stderr, "WARNING") != null) fail(cx.io, "runtimer reports a condition that skews timings:\n{s}", .{r.stderr});
}

fn freshRunDir(cx: *Ctx) !void {
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(cx.io, cx.run_dir) catch |e| fail(cx.io, "{s}: {t}", .{ cx.run_dir, e });
    cwd.createDirPath(cx.io, cx.run_dir) catch |e| fail(cx.io, "{s}: {t}", .{ cx.run_dir, e });
}

fn expand(cx: *Ctx, s: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, cx.a, s, "$RUN", cx.run_dir);
}

/// Warm-up per contender, then `rounds` rounds in rotating order; false if any run failed or
/// differed from the reference.
fn bench(cx: *Ctx, case: Case, contenders: []const Contender, rounds: usize) !bool {
    if (case.args.len == 0) fail(cx.io, "case {s} has no run line", .{case.name});
    const k = contenders.len;
    var runs = try cx.a.alloc(std.ArrayList(Run), k);
    for (runs) |*r| r.* = .empty;
    var reference: ?Run = null;
    var ok = true;
    for (contenders) |c| {
        const r = try once(cx, case, c, "warm-up", 0) orelse return false;
        if (reference) |ref| {
            if (!same(cx, case, ref, r, c.name, "warm-up")) ok = false;
        } else reference = r;
    }
    for (0..rounds) |round| {
        for (0..k) |j| {
            const ci = (j + round) % k;
            const r = try once(cx, case, contenders[ci], "round", round + 1) orelse return false;
            if (!same(cx, case, reference.?, r, contenders[ci].name, "round")) ok = false;
            try runs[ci].append(cx.a, r);
        }
    }
    for (contenders, 0..) |c, ci| summary(cx, case.name, c.name, runs[ci].items);
    return ok;
}

/// One measured run; null when it could not be measured (reported).
fn once(cx: *Ctx, case: Case, c: Contender, kind: []const u8, round: usize) !?Run {
    if (case.cooldown_s > 0) try cx.io.sleep(std.Io.Duration.fromSeconds(case.cooldown_s), .awake);
    try freshRunDir(cx);
    const stdout_file = try std.Io.Dir.path.join(cx.a, &.{ cx.run_dir, "..", "stdout.txt" });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(cx.a, &.{ runtimer, stdout_file, ".", c.exe });
    for (case.args) |w| try argv.append(cx.a, try expand(cx, w));
    var env = try cx.env.clone(cx.a);
    for (case.env.items) |kv| try env.put(kv[0], try expand(cx, kv[1]));

    const r = std.process.run(cx.a, cx.io, .{ .argv = argv.items, .environ_map = &env, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(256 << 20) }) catch |e| {
        say(cx.io, "  {s} {s}: runtimer could not start: {t}\n", .{ case.name, c.name, e });
        return null;
    };
    const last = lastLine(r.stdout);
    const parsed = std.json.parseFromSlice(std.json.Value, cx.a, last, .{}) catch {
        say(cx.io, "  {s} {s}: runtimer printed no result line:\n{s}{s}\n", .{ case.name, c.name, r.stdout, r.stderr });
        return null;
    };
    const o = parsed.value.object;
    if (std.mem.find(u8, r.stderr, "runtimer: WARNING") != null) say(cx.io, "  {s} {s}: {s}", .{ case.name, c.name, r.stderr });

    var stdout: []const u8 = Io.Dir.cwd().readFileAlloc(cx.io, stdout_file, cx.a, .limited(1 << 30)) catch |e| fail(cx.io, "{s}: {t}", .{ stdout_file, e });
    if (case.mask_ms) stdout = try maskMs(cx.a, stdout);
    var hashes = try cx.a.alloc([32]u8, case.files.len);
    for (case.files, 0..) |f, fi| {
        const path = try expand(cx, f);
        const data = Io.Dir.cwd().readFileAlloc(cx.io, path, cx.a, .limited(1 << 30)) catch |e| {
            say(cx.io, "  {s} {s}: {s}: {t}\n", .{ case.name, c.name, path, e });
            return null;
        };
        std.crypto.hash.sha2.Sha256.hash(data, &hashes[fi], .{});
    }
    if (case.clean.len > 0) {
        var gargv: std.ArrayList([]const u8) = .empty;
        try gargv.appendSlice(cx.a, &.{ "git", "status", "--porcelain", "--" });
        try gargv.appendSlice(cx.a, case.clean);
        const g = try std.process.run(cx.a, cx.io, .{ .argv = gargv.items });
        if (g.stdout.len > 0) {
            say(cx.io, "  {s} {s}: changed files it must leave as they were:\n{s}", .{ case.name, c.name, g.stdout });
            return null;
        }
    }

    const run: Run = .{
        .exit = num(o, "exit"),
        .stdout = stdout,
        .files = hashes,
        .wall_ms = numF(o, "wall_ms"),
        .cpu_ms = numF(o, "user_ms") + numF(o, "kernel_ms"),
        .peak_mb = numF(o, "peak_job_mb"),
        .other_cores = if (num(o, "samples") > 0) @max(0, numF(o, "sys_busy_avg") * cx.ncpu / 100 - numF(o, "job_cores_cyc_avg")) else 0,
        .json = last,
    };
    try cx.log.print(cx.a, "{{\"case\":\"{s}\",\"build\":\"{s}\",\"kind\":\"{s}\",\"round\":{d},\"runtimer\":{s}}}\n", .{ case.name, c.name, kind, round, last });
    return run;
}

fn lastLine(s: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, s, "\r\n");
    const nl = std.mem.findScalarLast(u8, t, '\n') orelse return t;
    return t[nl + 1 ..];
}

fn num(o: std.json.ObjectMap, key: []const u8) i64 {
    return switch (o.get(key) orelse return -1) {
        .integer => |x| x,
        .float => |x| @intFromFloat(x), // zsnag:ok — runtimer's counts are small whole numbers
        else => -1,
    };
}

fn numF(o: std.json.ObjectMap, key: []const u8) f64 {
    return switch (o.get(key) orelse return 0) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => 0,
    };
}

/// `s` with every run of digits right before " ms" replaced by `N`.
fn maskMs(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (std.ascii.isDigit(s[i])) {
            var j = i;
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            if (std.mem.startsWith(u8, s[j..], " ms")) {
                try out.append(a, 'N');
            } else try out.appendSlice(a, s[i..j]);
            i = j;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

fn same(cx: *Ctx, case: Case, ref: Run, r: Run, who: []const u8, kind: []const u8) bool {
    var ok = true;
    if (r.exit != case.exit) {
        say(cx.io, "  {s} {s} ({s}): exit {d}, the case expects {d}\n", .{ case.name, who, kind, r.exit, case.exit });
        ok = false;
    } else if (ref.exit != r.exit) {
        say(cx.io, "  {s} {s} ({s}): exit {d}, the reference exited {d}\n", .{ case.name, who, kind, r.exit, ref.exit });
        ok = false;
    }
    if (!std.mem.eql(u8, ref.stdout, r.stdout)) {
        say(cx.io, "  {s} {s} ({s}): stdout differs from the reference\n", .{ case.name, who, kind });
        ok = false;
    }
    for (case.files, 0..) |f, i| if (!std.mem.eql(u8, &ref.files[i], &r.files[i])) {
        say(cx.io, "  {s} {s} ({s}): {s} differs from the reference\n", .{ case.name, who, kind, f });
        ok = false;
    };
    return ok;
}

fn lessF(_: void, x: f64, y: f64) bool {
    return x < y;
}

fn median(a: Allocator, xs: []const f64) f64 {
    const s = a.dupe(f64, xs) catch return std.math.nan(f64);
    std.mem.sortUnstable(f64, s, {}, lessF);
    const m = s.len / 2;
    return if (s.len % 2 == 1) s[m] else (s[m - 1] + s[m]) / 2;
}

fn summary(cx: *Ctx, case: []const u8, build: []const u8, runs: []const Run) void {
    var wall: [64]f64 = undefined;
    var cpu: [64]f64 = undefined;
    var peak: f64 = 0;
    var other: f64 = 0;
    const n = @min(runs.len, wall.len);
    for (runs[0..n], 0..) |r, i| {
        wall[i] = r.wall_ms;
        cpu[i] = r.cpu_ms;
        peak = @max(peak, r.peak_mb);
        other = @max(other, r.other_cores);
    }
    var lo: f64 = std.math.inf(f64);
    var hi: f64 = 0;
    for (wall[0..n]) |w| {
        lo = @min(lo, w);
        hi = @max(hi, w);
    }
    var range_buf: [64]u8 = undefined;
    const range = std.mem.print(&range_buf, "{d:.0}-{d:.0}", .{ lo, hi }) catch "?";
    const busy: []const u8 = if (other > 0.5) "  busy" else "";
    say(cx.io, "{s:<16} {s:<10} {d:>10.0} {s:>19} {d:>10.0} {d:>9.1} {d:>6.2}  {d}{s}\n", .{ case, build, median(cx.a, wall[0..n]), range, median(cx.a, cpu[0..n]), peak, other, n, busy });
}
