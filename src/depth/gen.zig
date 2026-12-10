// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth/gen.zig — every Zig file the sweep writes, built from the template
//! (`reflect/resolve.zig`). The solo path rewrites the template's three per-container lines; the
//! batched sweep and the rescue reuse the template's helpers (everything above `main`) and add
//! their own entry points, all spelled here.
const std = @import("std");
const util = @import("../util.zig");

/// The template's three per-container lines, matched by prefix.
const Line = enum { target_path, target, skip };

fn perTargetLine(ln: []const u8) ?Line {
    if (std.mem.startsWith(u8, ln, "const TARGET_PATH = ")) return .target_path;
    if (std.mem.startsWith(u8, ln, "const TARGET = ")) return .target;
    if (std.mem.startsWith(u8, ln, "const SKIP = ")) return .skip;
    return null;
}

/// Rewrite the template's three TARGET lines for `path`. The access chain is the path tail
/// appended to `@import("std")` (dropping the leading "std").
pub fn genSource(a: std.mem.Allocator, template: []const u8, path: []const u8, skip: []const []const u8) ![]const u8 {
    const target_path_line = try a.print("const TARGET_PATH = {s};", .{try zigString(a, path)});
    const target_line = try a.print("const TARGET = {s};", .{try targetExpr(a, path)});
    const skip_line = try a.print("const SKIP = {s};", .{try skipLiteral(a, skip)});

    var out: std.Io.Writer.Allocating = .init(a);
    var lines = std.mem.splitScalar(u8, template, '\n');
    var first = true;
    while (lines.next()) |ln| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        try out.writer.writeAll(if (perTargetLine(ln)) |which| switch (which) {
            .target_path => target_path_line,
            .target => target_line,
            .skip => skip_line,
        } else ln);
    }
    return out.writer.buffered();
}

/// `@import("std")` plus the path tail.
pub fn targetExpr(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const tail = if (std.mem.eql(u8, path, "std")) "" else path[3..];
    return a.print("@import(\"std\"){s}", .{tail});
}

/// The template minus its per-container lines and its `main`: the shared reflection helpers.
pub fn helpers(template: []const u8) []const u8 {
    const main_at = std.mem.find(u8, template, "pub fn main(") orelse template.len;
    return template[0..main_at];
}

/// Write `helpers` with the per-container lines removed (a batch has no single TARGET).
/// Returns the number of lines written.
pub fn writeHelpers(w: *std.Io.Writer, template: []const u8) !usize {
    var lines_out: usize = 0;
    var lines = std.mem.splitScalar(u8, helpers(template), '\n');
    while (lines.next()) |ln| {
        if (perTargetLine(ln) != null) {
            try w.writeAll("\n"); // keep the line count, drop the declaration
        } else {
            try w.writeAll(ln);
            try w.writeAll("\n");
        }
        lines_out += 1;
    }
    return lines_out;
}

/// The SKIP array literal. Entries are BARE decl names — the template compares them with
/// `@typeInfo`'s decl names — so a quoted child (`@"PE32+"`) is unquoted first, and every entry
/// is written as an escaped Zig string. Writing `"@"PE32+""` raw used to be a syntax error that
/// poisoned the parent container and matched nothing even when it parsed.
pub fn skipLiteral(a: std.mem.Allocator, skip: []const []const u8) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.writeAll("[_][]const u8{");
    for (skip, 0..) |x, k| try w.writer.print("{s}{s}", .{ if (k == 0) " " else ", ", try zigString(a, bareName(x)) });
    try w.writer.writeAll(if (skip.len > 0) " }" else "}");
    return w.written();
}

/// `s` as a double-quoted, escaped Zig string literal. Paths can contain quoted identifiers
/// (`std.coff.OptionalHeader.@"PE32+"`); pasting them raw between quotes broke the generated
/// file, and the four containers involved were recorded as compiler poison.
pub fn zigString(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return a.print("\"{f}\"", .{std.zig.fmtString(s)});
}

/// `@"PE32+"` → `PE32+`; any other name unchanged.
pub fn bareName(s: []const u8) []const u8 {
    if (s.len >= 3 and std.mem.startsWith(u8, s, "@\"") and s[s.len - 1] == '"') return s[2 .. s.len - 1];
    return s;
}

/// A decl name as the map writes it in a path: `@"…"` when it is not a plain identifier or
/// shadows a primitive (the rule `quoteId` applies in the template).
pub fn quoteDecl(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (std.zig.isValidId(name) and !std.zig.primitives.isPrimitive(name)) return name;
    return a.print("@\"{s}\"", .{name});
}

// ── the batched sweep's entry points ────────────────────────────────────────────────────────

/// One probe: analysis only, so `export fn`, its rows written into a fixed buffer and dropped.
pub fn probeFn(a: std.mem.Allocator, k: usize, path: []const u8, skip: []const []const u8) ![]const u8 {
    return a.print(
        \\export fn zephem_probe_{d}() void {{
        \\    var wbuf: [1 << 16]u8 = undefined;
        \\    var dw: std.Io.Writer = .fixed(&wbuf);
        \\    const TARGET = {s};
        \\    const SKIP = {s};
        \\    if (comptime @TypeOf(TARGET) == type) emit(&dw, &SKIP, {s}, TARGET, DESCEND, true) catch {{}} else emitScalar(&dw, {s}, TARGET) catch {{}};
        \\}}
        \\
    , .{ k, try targetExpr(a, path), try skipLiteral(a, skip), try zigString(a, path), try zigString(a, path) });
}

/// The opening of every generated `main` that prints rows to stdout as `w`.
const main_open =
    \\pub fn main(init: std.process.Init) !void {
    \\    var wbuf: [1 << 16]u8 = undefined;
    \\    var fw = std.Io.File.stdout().writerStreaming(init.io, &wbuf);
    \\    const w = &fw.interface;
    \\
;

/// The run batch's `main` opens with this; one `runBlock` per container follows, then `run_close`.
pub const run_open = main_open;
pub const run_close = "    try w.flush();\n}\n";

/// One container's block in the run batch, introduced by its `#zephem-target\t<k>` marker.
pub fn runBlock(w: *std.Io.Writer, a: std.mem.Allocator, k: usize, path: []const u8, skip: []const []const u8) !void {
    try w.print(
        \\    {{
        \\        try w.writeAll("#zephem-target\t{d}\n");
        \\        const TARGET = {s};
        \\        const SKIP = {s};
        \\        if (comptime @TypeOf(TARGET) == type) try emit(w, &SKIP, {s}, TARGET, DESCEND, true) else try emitScalar(w, {s}, TARGET);
        \\    }}
        \\
    , .{ k, try targetExpr(a, path), try skipLiteral(a, skip), try zigString(a, path), try zigString(a, path) });
}

// ── the rescue's entry points ───────────────────────────────────────────────────────────────

/// The template's helpers for one container, reflecting only `set` (all decls when null).
pub fn rescueSource(a: std.mem.Allocator, template: []const u8, path: []const u8, skip: []const []const u8, set: ?[]const []const u8) ![]const u8 {
    const src = helpers(try genSource(a, template, path, skip));
    const s = set orelse return src;
    const only = try a.print("const ONLY: ?[]const []const u8 = &{s};", .{try skipLiteral(a, s)});
    return util.replaceAll(a, src, "const ONLY: ?[]const []const u8 = null;", only);
}

/// `src` plus a `main` printing the container's decl names, one per line.
pub fn declNamesMain(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    return a.print("{s}{s}" ++
        \\    if (comptime @TypeOf(TARGET) == type) {{
        \\        inline for (comptime declsOf(TARGET) orelse &.{{}}) |d| try w.print("{{s}}\n", .{{d}});
        \\    }}
        \\    try w.flush();
        \\}}
        \\
    , .{ src, main_open });
}

/// `src` plus an analysis-only `export fn` reflecting the container (its ONLY set).
pub fn rescueProbe(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    return a.print("{s}" ++
        \\export fn zephem_rescue() void {{
        \\    var wbuf: [1 << 16]u8 = undefined;
        \\    var dw: std.Io.Writer = .fixed(&wbuf);
        \\    emit(&dw, &SKIP, TARGET_PATH, TARGET, DESCEND, true) catch {{}};
        \\}}
        \\
    , .{src});
}

/// `src` (no ONLY set) plus one analysis-only `export fn zephem_d<k>` per decl of `names`, each
/// with its own copy of `emit`'s per-decl step and a direct `@field`, so one compile reports each
/// failing decl's own error (lab E80): an error in its body falls in its line range, one inside
/// std names `zephem_d<k>` in its reference trace. `ranges` gets each function's first and last
/// line (1-based). The direct `@field` also skips the ONLY filter's scan of every decl of the
/// container, which makes each decl cheaper to check (E80).
pub fn perDeclProbe(a: std.mem.Allocator, src: []const u8, names: []const []const u8, ranges: [][2]usize) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.writeAll(src);
    var line = std.mem.count(u8, src, "\n");
    for (names, 0..) |d, k| {
        const body = try a.print(
            \\export fn zephem_d{d}() void {{
            \\    @setEvalBranchQuota(2_000_000);
            \\    var wbuf: [1 << 16]u8 = undefined;
            \\    var dw: std.Io.Writer = .fixed(&wbuf);
            \\    const w = &dw;
            \\    const d = {s};
            \\    const field = @field(TARGET, d);
            \\    const child = TARGET_PATH ++ "." ++ comptime quoteId(d);
            \\    if (@TypeOf(field) == type) {{
            \\        w.print("{{s}}\ttype\t{{s}}\n", .{{ child, @typeName(field) }}) catch {{}};
            \\        const skip = comptime inSkip(&SKIP, d);
            \\        if (DESCEND > 0 and comptime isContainer(field) and !skip) emit(w, &SKIP, child, field, DESCEND - 1, false) catch {{}};
            \\    }} else {{
            \\        emitScalar(w, child, field) catch {{}};
            \\    }}
            \\}}
            \\
        , .{ k, try zigString(a, d) });
        const nl = std.mem.count(u8, body, "\n");
        ranges[k] = .{ line + 1, line + nl };
        line += nl;
        try w.writer.writeAll(body);
    }
    return w.written();
}

/// `src` plus a `main` reflecting the container (its ONLY set) to stdout.
pub fn reflectMain(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    return a.print("{s}{s}" ++
        \\    try emit(w, &SKIP, TARGET_PATH, TARGET, DESCEND, true);
        \\    try w.flush();
        \\}}
        \\
    , .{ src, main_open });
}

// ── the pre-sweep self-test ─────────────────────────────────────────────────────────────────

/// Appended to `writeHelpers`: a struct defined in the generated file itself, reflected by a
/// `main`, so a template that no longer builds or runs with this Zig is caught before a sweep.
pub const selftest_main =
    \\const ZephemSelfTest = struct {
    \\    pub const n: u32 = 7;
    \\    pub const flag = true;
    \\    pub const T = u8;
    \\    pub fn f() void {}
    \\};
    \\const SELFTEST_SKIP = [_][]const u8{};
    \\pub fn main(init: std.process.Init) !void {
    \\    var wbuf: [4096]u8 = undefined;
    \\    var fw = std.Io.File.stdout().writerStreaming(init.io, &wbuf);
    \\    const w = &fw.interface;
    \\    try emit(w, &SELFTEST_SKIP, "selftest", ZephemSelfTest, DESCEND, true);
    \\    try w.flush();
    \\}
    \\
;

/// The rows the self-test must print.
pub const selftest_want = [_][]const u8{ "selftest.n\tconst_int\t7\n", "selftest.flag\tconst_bool\ttrue\n", "selftest.T\ttype\tu8\n", "selftest.f\tfn\t" };
