// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Semantic checking: the pure parts of the background compiler. The daemon runs
//! `zig build check --watch -fincremental` in a project; this file parses what that prints,
//! finds a file's project, and adds the `check` step to a build.zig that lacks one.
//!
//! Why a `check` step: it is the convention ZLS uses for build-on-save. It compiles every
//! artifact without emitting a binary, so the compiler does full semantic analysis (types,
//! calls, fields) and skips codegen. Kept warm with -fincremental it re-checks only what an
//! edit touched, where a cold run analyses the whole project again.
const std = @import("std");
const builtin = @import("builtin");

pub const Diag = struct {
    /// As the compiler printed it: relative to the build root, or absolute.
    path: []const u8,
    line: u32,
    col: u32,
    /// "error" or "note".
    severity: []const u8,
    message: []const u8,
};

/// One diagnostic line: `<path>:<line>:<col>: error: <msg>` (or `note:`), at column 0.
/// The indented source echo, carets, "referenced by" traces and the build runner's own
/// lines never match. Returns null for anything else.
pub fn parseDiagLine(line: []const u8) ?Diag {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return null;
    const sev: []const u8, const sep: []const u8 = if (std.mem.find(u8, line, ": error: ") != null)
        .{ "error", ": error: " }
    else if (std.mem.find(u8, line, ": note: ") != null)
        .{ "note", ": note: " }
    else
        return null;
    const at = std.mem.find(u8, line, sep).?;
    const loc = line[0..at];
    const c2 = std.mem.findScalarLast(u8, loc, ':') orelse return null;
    const c1 = std.mem.findScalarLast(u8, loc[0..c2], ':') orelse return null;
    if (c1 == 0) return null;
    return .{
        .path = loc[0..c1],
        .line = std.fmt.parseInt(u32, loc[c1 + 1 .. c2], 10) catch return null,
        .col = std.fmt.parseInt(u32, loc[c2 + 1 ..], 10) catch return null,
        .severity = sev,
        .message = line[at + sep.len ..],
    };
}

/// Accumulates the watcher's output one line at a time. Each rebuild ends with a
/// `Build Summary:` line; `feed` returns true on that line, and `diags` then holds that
/// build's diagnostics, deduplicated (the same error is reported once per compile step that
/// includes the file — the exe and its tests, say).
pub const Collector = struct {
    gpa: std.mem.Allocator,
    diags: std.ArrayList(Diag) = .empty,
    /// Text the current `diags` slice into; owned.
    strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(k: *Collector) void {
        k.clear();
        k.diags.deinit(k.gpa);
        k.strings.deinit(k.gpa);
    }

    pub fn clear(k: *Collector) void {
        for (k.strings.items) |s| k.gpa.free(s);
        k.strings.clearRetainingCapacity();
        k.diags.clearRetainingCapacity();
    }

    pub fn feed(k: *Collector, line: []const u8) !bool {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.startsWith(u8, trimmed, "Build Summary:")) return true;
        const d = parseDiagLine(trimmed) orelse return false;
        for (k.diags.items) |seen| {
            if (seen.line == d.line and seen.col == d.col and std.mem.eql(u8, seen.path, d.path) and
                std.mem.eql(u8, seen.severity, d.severity) and std.mem.eql(u8, seen.message, d.message)) return false;
        }
        // Room in both lists first, so the string is never owned by one list and freed by an
        // error path as well.
        try k.strings.ensureUnusedCapacity(k.gpa, 1);
        try k.diags.ensureUnusedCapacity(k.gpa, 1);
        const owned = try k.gpa.dupe(u8, trimmed);
        k.strings.appendAssumeCapacity(owned);
        var copy = parseDiagLine(owned).?;
        copy.severity = if (std.mem.eql(u8, d.severity, "error")) "error" else "note";
        k.diags.appendAssumeCapacity(copy);
        return false;
    }
};

/// The nearest directory at or above `file`'s own that holds a build.zig, or null.
pub fn projectRoot(gpa: std.mem.Allocator, io: std.Io, file: []const u8) !?[]const u8 {
    var dir: []const u8 = std.Io.Dir.path.dirname(file) orelse return null;
    while (true) {
        const candidate = try std.Io.Dir.path.join(gpa, &.{ dir, "build.zig" });
        defer gpa.free(candidate);
        if (std.Io.Dir.cwd().access(io, candidate, .{})) |_| {
            return try gpa.dupe(u8, dir);
        } else |_| {}
        dir = std.Io.Dir.path.dirname(dir) orelse return null;
    }
}

/// The helper `addCheck` appends, and the marker it is recognised by.
pub const marker = "zcanonCheck";

const helper =
    \\
    \\// Added by zcanon: `zig build check` type-checks every artifact the install and test steps
    \\// build, without emitting binaries. zcanon's background compiler runs it incrementally on
    \\// each edit to report real compile errors. Safe to delete (with its call in `build`).
    \\fn zcanonCheck(b: *std.Build) void {
    \\    const check = b.step("check", "Type-check without emitting binaries (added by zcanon)");
    \\    const pb = b;
    \\
++ twins_body ++
    \\}
    \\
++ runner_decls;

/// The body of the `check` step, shared by the helper `addCheck` appends to a project and the
/// build file `writeWrapper` generates. It checks every Compile step reachable from the
/// install and test steps of `pb`, and those built for this machine from its other top-level
/// steps (S4: a program only a run step builds), without emitting binaries, with as few compilers as Zig
/// allows: one per test root, every program for the same target folded into it as a corner
/// (engine merge, M2). Libraries, tests with their own runner, and programs with no test root
/// for their target keep a compiler of their own.
const twins_body =
    \\    var seen: std.AutoArrayHashMapUnmanaged(*std.Build.Step, void) = .empty;
    \\    var stack: std.ArrayList(*std.Build.Step) = .empty;
    \\    var progs: std.ArrayList(*std.Build.Step.Compile) = .empty;
    \\    var tests: std.ArrayList(*std.Build.Step.Compile) = .empty;
    \\    stack.append(b.allocator, pb.getInstallStep()) catch @panic("OOM");
    \\    if (pb.top_level_steps.get("test")) |t| stack.append(b.allocator, &t.step) catch @panic("OOM");
    \\    // Two passes: everything the install and test steps build, then from the other top-level
    \\    // steps (a `runs` step that builds a tool and runs it) only what is built for this machine;
    \\    // another target's programs come in through `zcanon targets`, not by the way.
    \\    const host = b.graph.host.result;
    \\    for ([_]bool{ false, true }) |native_only| {
    \\        if (native_only) for (pb.top_level_steps.keys(), pb.top_level_steps.values()) |name, top| {
    \\            if (!std.mem.eql(u8, name, "check")) stack.append(b.allocator, &top.step) catch @panic("OOM");
    \\        };
    \\        while (stack.pop()) |step| {
    \\            if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
    \\            stack.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
    \\            const a = step.cast(std.Build.Step.Compile) orelse continue;
    \\            if (native_only) {
    \\                const t = (a.root_module.resolved_target orelse continue).result;
    \\                if (t.cpu.arch != host.cpu.arch or t.os.tag != host.os.tag or t.abi != host.abi) continue;
    \\            }
    \\            switch (a.kind) {
    \\                .exe => progs.append(b.allocator, a) catch @panic("OOM"),
    \\                .@"test" => tests.append(b.allocator, a) catch @panic("OOM"),
    \\                .lib => check.dependOn(&b.addLibrary(.{ .name = a.name, .root_module = a.root_module, .linkage = a.linkage orelse .static }).step),
    \\                else => {},
    \\            }
    \\        }
    \\    }
    \\    // One compiler per test root (Zig takes the tests of one root per compile). Each program joins
    \\    // the first test root built for the same target, as a named corner a generated test runner
    \\    // reaches: its main and the root settings std reads (std_options, panic), with main's shape
    \\    // checked the way std's start code checks it.
    \\    const joined = b.allocator.alloc(bool, progs.items.len) catch @panic("OOM");
    \\    @memset(joined, false);
    \\    // Zig refuses one source file in two modules of one compile (two programs and a test may each
    \\    // get their own `build_options` module over one generated file, or two roots in one folder may
    \\    // import one file by path), so a program joins only when none of its files is already there
    \\    // under another module. A module's files: its root file and every file it reaches by a path
    \\    // import (`@import("x.zig")`), read from the sources; a generated root counts as itself.
    \\    const Files = struct {
    \\        fn ofModule(bb: *std.Build, m: *std.Build.Module, out: *std.ArrayList([]const u8)) void {
    \\            const src = m.root_source_file orelse return;
    \\            const root = switch (src) {
    \\                .src_path => |sp| sp.owner.root.joinString(bb.allocator, sp.sub_path) catch @panic("OOM"),
    \\                else => {
    \\                    out.append(bb.allocator, bb.fmt("{any}", .{src})) catch @panic("OOM");
    \\                    return;
    \\                },
    \\            };
    \\            var todo: std.ArrayList([]const u8) = .empty;
    \\            var met: std.StringHashMapUnmanaged(void) = .empty;
    \\            todo.append(bb.allocator, std.Io.Dir.path.resolveAlloc(bb.allocator, &.{root}) catch @panic("OOM")) catch @panic("OOM");
    \\            while (todo.pop()) |file| {
    \\                if ((met.getOrPut(bb.allocator, file) catch @panic("OOM")).found_existing) continue;
    \\                out.append(bb.allocator, file) catch @panic("OOM");
    \\                // A file that cannot be read is the compiler's to report; it adds no imports here.
    \\                const text = std.Io.Dir.cwd().readFileAlloc(bb.graph.io, file, bb.allocator, .limited(64 << 20)) catch continue;
    \\                const dir = std.Io.Dir.path.dirname(file) orelse ".";
    \\                var at: usize = 0;
    \\                while (std.mem.findPos(u8, text, at, "@import(\"")) |i| {
    \\                    const from = i + "@import(\"".len;
    \\                    const to = std.mem.findScalarPos(u8, text, from, '"') orelse break;
    \\                    at = to;
    \\                    const name = text[from..to];
    \\                    if (!std.mem.endsWith(u8, name, ".zig") and !std.mem.endsWith(u8, name, ".zon")) continue;
    \\                    todo.append(bb.allocator, std.Io.Dir.path.resolveAlloc(bb.allocator, &.{ dir, name }) catch @panic("OOM")) catch @panic("OOM");
    \\                }
    \\            }
    \\        }
    \\        fn walk(bb: *std.Build, map: *std.StringHashMapUnmanaged(*std.Build.Module), root: *std.Build.Module, commit: bool) bool {
    \\            var todo: std.ArrayList(*std.Build.Module) = .empty;
    \\            var done: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    \\            todo.append(bb.allocator, root) catch @panic("OOM");
    \\            while (todo.pop()) |m| {
    \\                if ((done.getOrPut(bb.allocator, m) catch @panic("OOM")).found_existing) continue;
    \\                todo.appendSlice(bb.allocator, m.import_table.values()) catch @panic("OOM");
    \\                var mine: std.ArrayList([]const u8) = .empty;
    \\                ofModule(bb, m, &mine);
    \\                for (mine.items) |key| {
    \\                    if (map.get(key)) |other| {
    \\                        if (other != m) return false;
    \\                    } else if (commit) map.put(bb.allocator, key, m) catch @panic("OOM");
    \\                }
    \\            }
    \\            return true;
    \\        }
    \\    };
    \\    for (tests.items) |t| {
    \\        var runner: std.ArrayList(u8) = .empty;
    \\        var files: std.StringHashMapUnmanaged(*std.Build.Module) = .empty;
    \\        _ = Files.walk(b, &files, t.root_module, true);
    \\        if (t.test_runner == null) for (progs.items, 0..) |prog, i| {
    \\            if (joined[i]) continue;
    \\            if (!Files.walk(b, &files, prog.root_module, false)) continue;
    \\            const pt = prog.root_module.resolved_target orelse continue;
    \\            const tt = t.root_module.resolved_target orelse continue;
    \\            if (pt.result.cpu.arch != tt.result.cpu.arch or pt.result.os.tag != tt.result.os.tag or pt.result.abi != tt.result.abi) continue;
    \\            _ = Files.walk(b, &files, prog.root_module, true);
    \\            const name = b.fmt("zcanon_corner_{d}", .{i});
    \\            t.root_module.addImport(name, prog.root_module);
    \\            runner.print(b.allocator, "comptime {{\n    corner(@import(\"{s}\"), \"{s}\");\n}}\n", .{ name, prog.name }) catch @panic("OOM");
    \\            joined[i] = true;
    \\        };
    \\        if (runner.items.len == 0) {
    \\            check.dependOn(&b.addTest(.{ .name = t.name, .root_module = t.root_module }).step);
    \\            continue;
    \\        }
    \\        const text = std.mem.concat(b.allocator, u8, &.{ zcanon_runner_head, runner.items, zcanon_runner_tail }) catch @panic("OOM");
    \\        const path = b.addWriteFiles().add("zcanon_runner.zig", text);
    \\        check.dependOn(&b.addTest(.{ .name = t.name, .root_module = t.root_module, .test_runner = .{ .path = path, .mode = .simple } }).step);
    \\    }
    \\    for (progs.items, joined) |prog, j| {
    \\        if (!j) check.dependOn(&b.addExecutable(.{ .name = prog.name, .root_module = prog.root_module }).step);
    \\    }
;

/// The generated test runner of a merged compile, around the `corner(...)` lines; declared
/// in the generated build code as `zcanon_runner_head` / `zcanon_runner_tail`.
const runner_decls =
    \\const zcanon_runner_head =
    \\    \\// Generated by zcanon: the test runner of a check-only compile that also reaches
    \\    \\// the project's programs (corners), so one compiler checks tests and programs together.
    \\    \\const std = @import("std");
    \\    \\const builtin = @import("builtin");
    \\    \\// One comptime block per corner: an error in one must not stop the others being checked.
    \\    \\
    \\;
    \\const zcanon_runner_tail =
    \\    \\fn corner(comptime M: type, comptime name: []const u8) void {
    \\    \\    _ = &M.main;
    \\    \\    // Settings std reads from a program's root file. In the program's own build std calls
    \\    \\    // them; here nothing does, so they are reached on purpose (never run).
    \\    \\    if (@hasDecl(M, "std_options")) {
    \\    \\        _ = M.std_options;
    \\    \\        _ = &struct {
    \\    \\            fn log() void {
    \\    \\                M.std_options.logFn(.info, .default, "", .{});
    \\    \\            }
    \\    \\        }.log;
    \\    \\    }
    \\    \\    if (@hasDecl(M, "panic")) {
    \\    \\        _ = M.panic;
    \\    \\        if (@TypeOf(M.panic) == type and @hasDecl(M.panic, "call")) _ = &M.panic.call;
    \\    \\    }
    \\    \\    const info = @typeInfo(@TypeOf(M.main)).@"fn";
    \\    \\    if (info.param_types.len > 1) @compileError("main of program '" ++ name ++ "' takes more than one parameter");
    \\    \\    if (info.param_types.len == 1) {
    \\    \\        const P = info.param_types[0].?;
    \\    \\        if (P != std.process.Init and P != std.process.Init.Minimal) _ = @as(P, .{ .minimal = undefined });
    \\    \\    }
    \\    \\    const R = info.return_type orelse return;
    \\    \\    const bad = "expected return type of main to be 'void', '!void', 'noreturn', 'u8', or '!u8'";
    \\    \\    switch (R) {
    \\    \\        void, noreturn, u8 => {},
    \\    \\        else => switch (@typeInfo(R)) {
    \\    \\            .error_union => |eu| switch (eu.payload) {
    \\    \\                void, noreturn, u8 => {},
    \\    \\                else => @compileError(bad),
    \\    \\            },
    \\    \\            else => @compileError(bad),
    \\    \\        },
    \\    \\    }
    \\    \\}
    \\    \\pub fn main() void {
    \\    \\    for (builtin.test_functions) |t| t.func() catch {};
    \\    \\}
    \\;
    \\
;

/// Write the build file zcanon runs `zig build check` in for a project: `dir/build.zig` plus
/// a `build.zig.zon` naming `root` as a path dependency (relative, as the format requires).
/// The project is checked for the host and for each of `targets` (Zig triples such as
/// `x86_64-windows`): code built only for another OS is otherwise never analysed. Files are
/// rewritten only when they differ, so an identical write does not restart the watcher.
pub fn writeWrapper(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, root: []const u8, targets: []const []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    // Zig runs the build from the folder's real path, so `..` must be counted from there: a
    // config folder reached through a symlink sits at another depth than its spelling (Z1).
    // Windows keeps the spelling: the wrapper is inside the project there, and this is untested.
    const from = if (builtin.os.tag == .windows) dir else try std.Io.Dir.cwd().realPathFileAlloc(io, dir, gpa);
    const rel = try std.Io.Dir.path.relativeAlloc(gpa, "/", null, from, root);
    // A zon string reads `\` as an escape; Zig takes `/` on every OS.
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, rel, '\\', '/');

    var build: std.ArrayList(u8) = .empty;
    try build.appendSlice(gpa,
        \\// Generated by zcanon; rewritten when stale. It loads the project as a dependency — its
        \\// build.zig is only read — and adds a `check` step that type-checks everything the
        \\// project builds, without emitting binaries, for zcanon's background compiler.
        \\const std = @import("std");
        \\
        \\/// Checked in addition to the host (`zcanon targets`).
        \\const extra_targets = [_][]const u8{
    );
    for (targets) |t| try build.print(gpa, " \"{s}\",", .{t});
    try build.appendSlice(gpa,
        \\ };
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const check = b.step("check", "Type-check the project without emitting binaries (zcanon)");
        \\    twins(b, check, b.dependency("project", .{}).builder);
        \\    for (extra_targets) |triple| {
        \\        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("zcanon: bad target");
        \\        twins(b, check, b.dependency("project", .{ .target = b.resolveTargetQuery(query) }).builder);
        \\    }
        \\}
        \\
        \\fn twins(b: *std.Build, check: *std.Build.Step, pb: *std.Build) void {
        \\
    );
    try build.appendSlice(gpa, twins_body);
    try build.appendSlice(gpa, "}\n\n");
    try build.appendSlice(gpa, runner_decls);

    // The fingerprint is Zig's package identity; this one is valid for the name below.
    const zon = try gpa.print(
        \\.{{
        \\    .name = .zcanon_wrap,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0xbb9e267b1d99cdff,
        \\    .dependencies = .{{ .project = .{{ .path = "{s}" }} }},
        \\    .paths = .{{""}},
        \\}}
        \\
    , .{rel});
    for ([_][2][]const u8{ .{ "build.zig", build.items }, .{ "build.zig.zon", zon } }) |f| {
        const path = try std.Io.Dir.path.join(gpa, &.{ dir, f[0] });
        const cur = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch "";
        if (std.mem.eql(u8, cur, f[1])) continue;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = f[1] });
    }
}

/// Extra targets per project, one line each: `<root>\t<triple>,<triple>`. Kept in zcanon's
/// own folder, never in the project.
pub fn readTargets(gpa: std.mem.Allocator, io: std.Io, path: []const u8, root: []const u8) ![]const []const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return &.{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        if (!std.mem.eql(u8, line[0..tab], root)) continue;
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, line[tab + 1 ..], ',');
        while (it.next()) |t| try out.append(gpa, t);
        return out.items;
    }
    return &.{};
}

/// Set `root`'s extra targets (none removes its line).
pub fn writeTargets(gpa: std.mem.Allocator, io: std.Io, path: []const u8, root: []const u8, targets: []const []const u8) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch "";
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        if (std.mem.eql(u8, line[0..tab], root)) continue;
        try out.print(gpa, "{s}\n", .{line});
    }
    if (targets.len > 0) {
        try out.print(gpa, "{s}\t", .{root});
        for (targets, 0..) |t, i| try out.print(gpa, "{s}{s}", .{ if (i > 0) "," else "", t });
        try out.append(gpa, '\n');
    }
    if (std.Io.Dir.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

pub const AddCheckError = error{
    /// build.zig does not parse; nothing to edit safely.
    BuildZigInvalid,
    /// No top-level `fn build(<param>: …)` to call the helper from.
    NoBuildFn,
    /// The helper is already there.
    AlreadyAdded,
} || std.mem.Allocator.Error;

/// build.zig's source with the `check` step added: a call at the end of `build`'s body, using
/// its own parameter name, and the helper appended to the file. Located with the parser, not
/// by text search, so a comment or string that looks like `fn build` cannot misplace it.
pub fn addCheck(gpa: std.mem.Allocator, src: [:0]const u8) AddCheckError![]u8 {
    if (std.mem.find(u8, src, marker) != null) return error.AlreadyAdded;
    var tree = try std.zig.Ast.parse(gpa, src, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len != 0) return error.BuildZigInvalid;

    for (tree.rootDecls()) |node| {
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buf: [1]std.zig.Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, node) orelse continue;
        const name_tok = proto.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name_tok), "build")) continue;
        var params = proto.iterate(&tree);
        const p = params.next() orelse return error.NoBuildFn;
        const param = tree.tokenSlice(p.name_token orelse return error.NoBuildFn);

        // The fn decl's last token is its body's closing brace.
        const close = tree.tokenStart(tree.lastToken(node));
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const head = std.mem.trimEnd(u8, src[0..close], " \t\r\n");
        try out.appendSlice(gpa, head);
        try out.print(gpa, "\n\n    {s}({s}); // zcanon: the `check` step\n", .{ marker, param });
        try out.appendSlice(gpa, src[close..]);
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
        try out.appendSlice(gpa, helper);
        return out.toOwnedSlice(gpa);
    }
    return error.NoBuildFn;
}
