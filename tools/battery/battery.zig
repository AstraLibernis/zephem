// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The proof battery: runs zephem on a fixed list of cases, writes one transcript per suite
//! (each case's stdout, stderr and exit code), and compares it with the golden transcript kept
//! in the repository. A refactor or a tuning change must leave every transcript identical; a fix
//! changes exactly the lines it states.
//!
//!     zig build battery                    the fast suites: cli, query
//!     zig build battery -- maps            one suite (or several); `all` = every suite
//!     zig build battery -- --update maps   rewrite the golden transcript from this run
//!
//! Suites are case files in tools/battery/cases/<suite>.txt; goldens are
//! tools/battery/golden/<os>/<suite>.txt (each OS has its own map, paths and compiler facts, so
//! its own transcripts); this run's transcripts are written to
//! .zig-cache/battery/<suite>.txt so a mismatch can be read whole (`git diff --no-index`).
//!
//! The `maps` suite regenerates the std map and the docs in place (they must come back
//! byte-identical), maps the fixture packages in tools/battery/fixture into data/deps and
//! deletes data/deps afterwards; it refuses to start when data/deps already exists.
//!
//! The `depth` suite sweeps the same eleven containers on every OS at 2 lanes (slow, so not in
//! the default set): three that end the same everywhere and the eight whose outcome depends on
//! the OS. cases/depth-expect.tsv holds what each must be per OS; a container that is poison or
//! partial on this OS is a known failure here, and the suite fails if it stops failing.
//!
//! A case file holds one step per line (`#` starts a comment line):
//!
//!     [cd:DIR] [NAME=VALUE]... run ARGS...   run zephem with ARGS (none is allowed)
//!     rm PATH          delete a file or a tree     cp SRC DST   copy a file or a tree
//!     mkdir PATH       create a directory path     ls DIR       list a directory, sorted
//!     expect-status EXPECT STATUS   each container of EXPECT (path, then a status and a row
//!                      count per OS) must have this OS's status and rows in the sweep's STATUS
//!     hash PATH...     sha256 of each file; a directory is hashed file by file, sorted
//!     git-status PATHSPEC...   `git status --porcelain` limited to those paths
//!     note TEXT        a heading line in the transcript
//!
//! `$FIX` is the work copy of the fixture packages and `$WORK` the work directory (outside the
//! repository, so a case can run zephem from a directory that is not a Zig project).
//! `$OS` is the OS this battery runs on (`linux`, `windows`) and `$MAP` its map directory under
//! data/ (`std`, `std-windows`). Arguments are split on spaces. In the transcript the repository
//! root, the work directory and Zig's lib
//! directory are written as <repo>, <work> and <zig-lib>, so it does not depend on the machine's
//! paths, and every timing (`123 ms`) as `<n> ms`. Exit codes: 0 every suite matches, 1 a suite differs, 2 usage, 3 the battery could not
//! run.
const std = @import("std");
const stdio = @import("stdio");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const all_suites = [_][]const u8{ "cli", "query", "maps", "depth" };
const fast_suites = [_][]const u8{ "cli", "query" };

const here = "tools/battery";
const os_name = @tagName(@import("builtin").os.tag);
/// The map directory under data/ that zephem uses on this OS (src/vars.zig `map_name`).
const map_name = if (@import("builtin").os.tag == .windows) "std-windows" else "std";
const golden_dir = here ++ "/golden/" ++ os_name;

const usage =
    \\usage: battery [--update] [SUITE...]
    \\  SUITE: cli, query, maps, depth, or all (default: cli query)
    \\  --update  write this run's transcripts as the new goldens
    \\
;

var err_buf: [4096]u8 = undefined;

fn say(io: Io, comptime fmt: []const u8, args: anytype) void {
    var w = stdio.stderr().writerStreaming(io, &err_buf);
    w.interface.print(fmt, args) catch return; // a message that cannot be written has nowhere else to go
    w.interface.flush() catch return;
}

fn fail(io: Io, comptime fmt: []const u8, args: anytype) noreturn {
    say(io, "battery: " ++ fmt ++ "\n", args);
    std.process.exit(3);
}

const Mask = struct { needle: []const u8, label: []const u8 };

const Ctx = struct {
    io: Io,
    a: Allocator,
    exe: []const u8,
    repo: []const u8,
    work: []const u8,
    fix: []const u8,
    env: *const std.process.Environ.Map,
    masks: []const Mask,
    out: std.ArrayList(u8) = .empty,
    /// `expect-status` lines of this suite that the sweep contradicted.
    unexpected: usize = 0,

    fn put(c: *Ctx, s: []const u8) !void {
        try c.out.appendSlice(c.a, s);
    }

    fn print(c: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        try c.out.print(c.a, fmt, args);
    }

    /// `s` with the machine's paths written as labels, ending in a newline.
    fn putMasked(c: *Ctx, s: []const u8) !void {
        var text = s;
        for (c.masks) |m| text = try std.mem.replaceOwned(u8, c.a, text, m.needle, m.label);
        text = try maskMs(c.a, text);
        try c.put(text);
        if (text.len > 0 and text[text.len - 1] != '\n') try c.put("\n--- (no newline at the end)\n");
    }

    fn expand(c: *Ctx, s: []const u8) ![]const u8 {
        var t = try std.mem.replaceOwned(u8, c.a, s, "$FIX", c.fix);
        t = try std.mem.replaceOwned(u8, c.a, t, "$WORK", c.work);
        t = try std.mem.replaceOwned(u8, c.a, t, "$OS", os_name);
        return std.mem.replaceOwned(u8, c.a, t, "$MAP", map_name);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 2) fail(io, "usage: battery <zephem.exe> [--update] [SUITE...]", .{});

    var update = false;
    var picked: std.ArrayList([]const u8) = .empty;
    for (argv[2..]) |arg| {
        if (std.mem.eql(u8, arg, "--update")) {
            update = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            say(io, "{s}", .{usage});
            return;
        } else if (std.mem.eql(u8, arg, "all")) {
            try picked.appendSlice(a, &all_suites);
        } else if (isSuite(arg)) {
            try picked.append(a, arg);
        } else {
            say(io, "battery: unknown suite or flag `{s}`\n{s}", .{ arg, usage });
            std.process.exit(2);
        }
    }
    if (picked.items.len == 0) try picked.appendSlice(a, &fast_suites);

    const cwd = Io.Dir.cwd();
    const repo = std.process.currentPathAlloc(io, a) catch |e| fail(io, "current directory: {t}", .{e});
    cwd.access(io, "build.zig.zon", .{}) catch fail(io, "run from the zephem repository root (no build.zig.zon in {s})", .{repo});
    const exe = cwd.realPathFileAlloc(io, argv[1], a) catch |e| fail(io, "{s}: {t}", .{ argv[1], e });

    const tmp = init.environ_map.get("TEMP") orelse init.environ_map.get("TMPDIR") orelse "/tmp";
    const work = try std.Io.Dir.path.join(a, &.{ tmp, "zephem-battery" });
    const fix = try std.Io.Dir.path.join(a, &.{ work, "fix" });

    var c: Ctx = .{
        .io = io,
        .a = a,
        .exe = exe,
        .repo = repo,
        .work = work,
        .fix = fix,
        .env = init.environ_map,
        .masks = try masks(a, &.{
            .{ .needle = work, .label = "<work>" },
            .{ .needle = repo, .label = "<repo>" },
            .{ .needle = try zigLibDir(a, io, init.environ_map.get("ZIG") orelse "zig"), .label = "<zig-lib>" },
        }),
    };

    cwd.createDirPath(io, ".zig-cache/battery") catch |e| fail(io, ".zig-cache/battery: {t}", .{e});
    var differ: usize = 0;
    for (picked.items) |suite| {
        if (std.mem.eql(u8, suite, "maps")) {
            if (cwd.access(io, "data/deps", .{})) |_| {
                fail(io, "the maps suite rebuilds data/deps, which exists: move it aside first", .{});
            } else |_| {}
        }
        try freshWork(&c);
        c.out = .empty;
        c.unexpected = 0;
        const case_path = try a.print("{s}/cases/{s}.txt", .{ here, suite });
        const cases = cwd.readFileAlloc(io, case_path, a, .limited(1 << 20)) catch |e| fail(io, "{s}: {t}", .{ case_path, e });
        try runSuite(&c, cases);

        const actual_path = try a.print(".zig-cache/battery/{s}.txt", .{suite});
        const golden_path = try a.print("{s}/{s}.txt", .{ golden_dir, suite });
        cwd.writeFile(io, .{ .sub_path = actual_path, .data = c.out.items }) catch |e| fail(io, "{s}: {t}", .{ actual_path, e });
        if (c.unexpected > 0) {
            differ += 1;
            say(io, "{s}: ✗ {d} container(s) did not end as expected on {s}; see {s} (no golden is compared or written)\n", .{ suite, c.unexpected, os_name, actual_path });
            continue;
        }
        if (update) {
            cwd.createDirPath(io, golden_dir) catch |e| fail(io, "{s}: {t}", .{ golden_dir, e });
            cwd.writeFile(io, .{ .sub_path = golden_path, .data = c.out.items }) catch |e| fail(io, "{s}: {t}", .{ golden_path, e });
            say(io, "{s}: golden written ({d} lines)\n", .{ suite, lineCount(c.out.items) });
            continue;
        }
        const golden = cwd.readFileAlloc(io, golden_path, a, .limited(1 << 30)) catch |e| switch (e) {
            error.FileNotFound => fail(io, "{s}: no golden yet; run `zig build battery -- --update {s}`", .{ golden_path, suite }),
            else => fail(io, "{s}: {t}", .{ golden_path, e }),
        };
        if (std.mem.eql(u8, golden, c.out.items)) {
            say(io, "{s}: ✓ identical to the golden ({d} lines)\n", .{ suite, lineCount(golden) });
        } else {
            differ += 1;
            report(io, suite, golden, c.out.items, golden_path, actual_path);
        }
    }
    Io.Dir.cwd().deleteTree(io, work) catch |e| say(io, "battery: could not remove {s}: {t}\n", .{ work, e });
    if (differ > 0) std.process.exit(1);
}

/// `s` with every timing written as `<n> ms`: a run of digits followed by " ms" and then a
/// character that cannot continue a word. Timings differ run to run; the rest of the line not.
fn maskMs(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (!std.ascii.isDigit(s[i])) {
            try out.append(a, s[i]);
            i += 1;
            continue;
        }
        var j = i;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        const unit = std.mem.startsWith(u8, s[j..], " ms") and
            (j + 3 == s.len or !(std.ascii.isAlphanumeric(s[j + 3]) or s[j + 3] == '_'));
        try out.appendSlice(a, if (unit) "<n>" else s[i..j]);
        i = j;
    }
    return out.items;
}

fn isSuite(name: []const u8) bool {
    for (all_suites) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn lineCount(s: []const u8) usize {
    return std.mem.count(u8, s, "\n");
}

/// Each path in both slash forms, longest first, so a path inside another is masked first.
fn masks(a: Allocator, base: []const Mask) ![]const Mask {
    var list: std.ArrayList(Mask) = .empty;
    for (base) |m| {
        if (m.needle.len == 0) continue;
        const fwd = try std.mem.replaceOwned(u8, a, m.needle, "\\", "/");
        const back = try std.mem.replaceOwned(u8, a, m.needle, "/", "\\");
        try list.append(a, .{ .needle = fwd, .label = m.label });
        if (!std.mem.eql(u8, fwd, back)) try list.append(a, .{ .needle = back, .label = m.label });
    }
    std.mem.sortUnstable(Mask, list.items, {}, struct {
        fn lt(_: void, x: Mask, y: Mask) bool {
            return x.needle.len > y.needle.len;
        }
    }.lt);
    return list.items;
}

/// Zig's lib directory, from `zig env` (`$ZIG` picks the compiler, as zephem does).
fn zigLibDir(a: Allocator, io: Io, zig: []const u8) ![]const u8 {
    const r = std.process.run(a, io, .{ .argv = &.{ zig, "env" } }) catch |e| fail(io, "`{s} env`: {t}", .{ zig, e });
    var lines = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, ".lib_dir =") == null) continue;
        const open = std.mem.findScalar(u8, line, '"') orelse continue;
        const close = std.mem.findScalarPos(u8, line, open + 1, '"') orelse continue;
        // `zig env` writes a Zig string literal: `\\` stands for one backslash.
        return std.mem.replaceOwned(u8, a, line[open + 1 .. close], "\\\\", "\\");
    }
    fail(io, "no .lib_dir in `zig env`", .{});
}

/// An empty work directory holding a copy of the fixture packages (plus `gamma`, a dependency
/// directory with nothing in it, which git cannot store).
fn freshWork(c: *Ctx) !void {
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(c.io, c.work) catch |e| fail(c.io, "{s}: {t}", .{ c.work, e });
    copyTree(c, here ++ "/fixture", c.fix) catch |e| fail(c.io, "copy the fixture: {t}", .{e});
    const gamma = try std.Io.Dir.path.join(c.a, &.{ c.fix, "gamma" });
    cwd.createDirPath(c.io, gamma) catch |e| fail(c.io, "{s}: {t}", .{ gamma, e });
}

fn copyTree(c: *Ctx, src: []const u8, dst: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var dir = cwd.openDir(c.io, src, .{ .iterate = true }) catch |e| switch (e) {
        error.NotDir => return cwd.copyFile(src, cwd, dst, c.io, .{}),
        else => return e,
    };
    defer dir.close(c.io);
    try cwd.createDirPath(c.io, dst);
    var walker = try dir.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        // build output a `deps` run may have left in the fixture is not part of it
        if (inBuildOutput(entry.path)) continue;
        const to = try std.Io.Dir.path.join(c.a, &.{ dst, entry.path });
        switch (entry.kind) {
            .directory => try cwd.createDirPath(c.io, to),
            .file => try dir.copyFile(entry.path, cwd, to, c.io, .{}),
            else => return error.UnsupportedFileKind,
        }
    }
}

fn inBuildOutput(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".zig-cache") or std.mem.eql(u8, part, "zig-out")) return true;
    }
    return false;
}

/// Every file under `path` (or `path` itself), relative to the repository, `/`-separated, sorted.
fn filesUnder(c: *Ctx, path: []const u8) ![]const []const u8 {
    const cwd = Io.Dir.cwd();
    var list: std.ArrayList([]const u8) = .empty;
    var dir = cwd.openDir(c.io, path, .{ .iterate = true }) catch |e| switch (e) {
        error.NotDir => {
            try list.append(c.a, path);
            return list.items;
        },
        else => return e,
    };
    defer dir.close(c.io);
    var walker = try dir.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind != .file) continue;
        const rel = try std.mem.replaceOwned(u8, c.a, entry.path, "\\", "/");
        try list.append(c.a, try c.a.print("{s}/{s}", .{ path, rel }));
    }
    std.mem.sortUnstable([]const u8, list.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return list.items;
}

/// One line per container of `expect_path`: the status and row count the sweep gave it in
/// `status_path`, checked against the columns `<os>` and `<os>_rows`. A container expected to be
/// poison or partial here is a known failure on this OS: it must keep failing, and the same
/// container resolving on another OS is what shows the sweep tells the two apart.
fn expectStatus(c: *Ctx, expect_path: []const u8, status_path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const expect = try cwd.readFileAlloc(c.io, expect_path, c.a, .limited(1 << 20));
    const status = try cwd.readFileAlloc(c.io, status_path, c.a, .limited(1 << 30));
    var rows = std.mem.tokenizeAny(u8, expect, "\r\n");
    const header = rows.next() orelse return error.ExpectFileIsEmpty;
    var col: ?usize = null;
    var hi: usize = 0;
    var hs = std.mem.splitScalar(u8, header, '\t');
    while (hs.next()) |name| : (hi += 1) {
        if (std.mem.eql(u8, name, os_name)) col = hi;
    }
    const os_col = col orelse return error.ExpectFileHasNoColumnForThisOs;
    while (rows.next()) |row| {
        var cells: [16][]const u8 = undefined;
        var n: usize = 0;
        var cs = std.mem.splitScalar(u8, row, '\t');
        while (cs.next()) |cell| : (n += 1) {
            if (n == cells.len) return error.ExpectRowHasTooManyColumns;
            cells[n] = cell;
        }
        if (n < os_col + 2) return error.ExpectRowIsShort;
        const path = cells[0];
        const want_status = cells[os_col];
        const want_rows = cells[os_col + 1];
        var got_status: []const u8 = "not in the sweep";
        var got_rows: []const u8 = "";
        var sl = std.mem.tokenizeAny(u8, status, "\r\n");
        while (sl.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            if (!std.mem.eql(u8, f.next().?, path)) continue;
            got_status = f.next() orelse "";
            got_rows = f.next() orelse "";
            break;
        }
        if (std.mem.eql(u8, got_status, want_status) and std.mem.eql(u8, got_rows, want_rows)) {
            const known = std.mem.eql(u8, want_status, "poison") or std.mem.eql(u8, want_status, "partial");
            try c.print("  ✓ {s}: {s} {s}{s}\n", .{ path, got_status, got_rows, if (known) " (known failure on " ++ os_name ++ ")" else "" });
        } else {
            c.unexpected += 1;
            try c.print("  ✗ {s}: expected {s} {s} on " ++ os_name ++ ", the sweep says {s} {s}\n", .{ path, want_status, want_rows, got_status, got_rows });
        }
    }
}

fn runSuite(c: *Ctx, cases: []const u8) !void {
    var lines = std.mem.splitScalar(u8, cases, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        while (it.next()) |w| try words.append(c.a, w);
        step(c, line, words.items) catch |e| fail(c.io, "case line {d} `{s}`: {t}", .{ line_no, line, e });
    }
}

fn step(c: *Ctx, line: []const u8, words: []const []const u8) !void {
    const cwd = Io.Dir.cwd();
    const cmd = words[0];
    const rest = words[1..];
    if (std.mem.eql(u8, cmd, "note")) {
        try c.print("=== {s}\n", .{std.mem.trimStart(u8, line["note".len..], " ")});
    } else if (std.mem.eql(u8, cmd, "rm")) {
        for (rest) |p| try cwd.deleteTree(c.io, try c.expand(p));
    } else if (std.mem.eql(u8, cmd, "mkdir")) {
        for (rest) |p| try cwd.createDirPath(c.io, try c.expand(p));
    } else if (std.mem.eql(u8, cmd, "cp")) {
        if (rest.len != 2) return error.CpTakesTwoPaths;
        try copyTree(c, try c.expand(rest[0]), try c.expand(rest[1]));
    } else if (std.mem.eql(u8, cmd, "ls")) {
        if (rest.len != 1) return error.LsTakesOnePath;
        try c.print("=== ls {s}\n", .{rest[0]});
        try listDir(c, try c.expand(rest[0]));
    } else if (std.mem.eql(u8, cmd, "hash")) {
        try c.print("=== hash {s}\n", .{std.mem.trimStart(u8, line["hash".len..], " ")});
        for (rest) |p| {
            for (try filesUnder(c, try c.expand(p))) |f| {
                const data = try cwd.readFileAlloc(c.io, f, c.a, .limited(1 << 30));
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
                const shown = try std.mem.replaceOwned(u8, c.a, f, c.work, "<work>");
                try c.print("{x}  {s}\n", .{ &digest, shown });
            }
        }
    } else if (std.mem.eql(u8, cmd, "expect-status")) {
        if (rest.len != 2) return error.ExpectStatusTakesTwoPaths;
        try c.print("=== expect-status {s}\n", .{std.mem.trimStart(u8, line["expect-status".len..], " ")});
        try expectStatus(c, try c.expand(rest[0]), try c.expand(rest[1]));
    } else if (std.mem.eql(u8, cmd, "git-status")) {
        try c.print("=== git-status {s}\n", .{std.mem.trimStart(u8, line["git-status".len..], " ")});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.a, &.{ "git", "status", "--porcelain", "--" });
        try argv.appendSlice(c.a, rest);
        const r = try std.process.run(c.a, c.io, .{ .argv = argv.items });
        try c.putMasked(r.stdout);
        try c.putMasked(r.stderr);
    } else {
        try runZephem(c, line, words);
    }
}

fn listDir(c: *Ctx, path: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true });
    defer dir.close(c.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        const slash: []const u8 = if (entry.kind == .directory) "/" else "";
        try names.append(c.a, try c.a.print("{s}{s}", .{ entry.name, slash }));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    for (names.items) |n| try c.print("{s}\n", .{n});
}

/// `[cd:DIR] [NAME=VALUE]... run ARGS...`: one zephem run, recorded as the case line, the exit
/// code, stdout and stderr.
fn runZephem(c: *Ctx, line: []const u8, words: []const []const u8) !void {
    var cwd_path: ?[]const u8 = null;
    var env: ?std.process.Environ.Map = null;
    var i: usize = 0;
    while (i < words.len and !std.mem.eql(u8, words[i], "run")) : (i += 1) {
        const w = words[i];
        if (std.mem.startsWith(u8, w, "cd:")) {
            cwd_path = try c.expand(w["cd:".len..]);
        } else if (std.mem.findScalar(u8, w, '=')) |eq| {
            if (env == null) env = try c.env.clone(c.a);
            try env.?.put(w[0..eq], try c.expand(w[eq + 1 ..]));
        } else return error.UnknownStep;
    }
    if (i == words.len) return error.UnknownStep;

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(c.a, c.exe);
    for (words[i + 1 ..]) |w| try argv.append(c.a, try c.expand(w));

    const r = std.process.run(c.a, c.io, .{
        .argv = argv.items,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .environ_map = if (env) |*m| m else null,
        .stdout_limit = .limited(256 << 20),
        .stderr_limit = .limited(256 << 20),
    }) catch |e| {
        try c.print("=== {s} (could not run: {t})\n", .{ line, e });
        return;
    };
    const code: u32 = switch (r.term) {
        .exited => |x| x,
        else => 256,
    };
    try c.print("=== {s} (exit {d})\n--- stdout\n", .{ line, code });
    try c.putMasked(r.stdout);
    try c.put("--- stderr\n");
    try c.putMasked(r.stderr);
}

/// The first differing lines, so a small change can be read here; the whole transcript is in
/// `actual_path`.
fn report(io: Io, suite: []const u8, golden: []const u8, actual: []const u8, golden_path: []const u8, actual_path: []const u8) void {
    say(io, "{s}: ✗ differs from the golden ({d} lines, golden {d})\n", .{ suite, lineCount(actual), lineCount(golden) });
    var g = std.mem.splitScalar(u8, golden, '\n');
    var n = std.mem.splitScalar(u8, actual, '\n');
    var line_no: usize = 0;
    var shown: usize = 0;
    var differing: usize = 0;
    while (true) {
        line_no += 1;
        const gl = g.next();
        const nl = n.next();
        if (gl == null and nl == null) break;
        if (gl != null and nl != null and std.mem.eql(u8, gl.?, nl.?)) continue;
        differing += 1;
        if (shown < 8) {
            shown += 1;
            say(io, "  line {d}\n    golden: {s}\n    now:    {s}\n", .{ line_no, gl orelse "(end)", nl orelse "(end)" });
        }
    }
    say(io, "  {d} line(s) differ at the same position; compare whole: git diff --no-index {s} {s}\n", .{ differing, golden_path, actual_path });
}
