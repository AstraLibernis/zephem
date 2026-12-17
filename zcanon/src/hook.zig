// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The PostToolUse hook: read the tool payload, check the edited .zig file with zsnag and
//! `zig ast-check`, record what survives to the book, and feed the findings back grouped by
//! priority. The tier only labels urgency. The short view (the default) collapses the
//! advisory tiers to rule + line; the full view prints every message.
const std = @import("std");
const vars = @import("vars.zig");
const tier = @import("tier.zig");
const book = @import("book.zig");
const semantic = @import("semantic.zig");
const fix = @import("fix.zig");

/// Claude Code truncates nothing for us; keep the context bounded so a pathological file
/// cannot flood the conversation.
pub const MAX_CONTEXT = 9000;

pub const HINT = "\n\n(Confirm current std APIs against the zephem map before writing them: " ++
    "`zephem look <name>` — `zcanon doctor` prints where zephem is.)";

pub const Finding = struct {
    rule: []const u8,
    severity: []const u8,
    line: u32,
    col: u32,
    message: []const u8,
};

/// `tool_input.file_path` is the only field we need from the payload.
pub fn filePathFromPayload(arena: std.mem.Allocator, payload: []const u8) !?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    const ti = switch (obj.get("tool_input") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return switch (ti.get("file_path") orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// What the tool wrote, for telling the model's own new mistakes from code already in a file
/// zcanon had not seen before: Write authors the whole file; Edit and MultiEdit author their
/// `new_string`s; anything else (a shell command) is unknown.
pub const Authored = union(enum) {
    whole_file,
    text: []const u8,
    unknown,

    /// Did this tool write the (trimmed) source line `snippet`?
    pub fn wrote(a: Authored, snippet: []const u8) bool {
        return switch (a) {
            .whole_file => true,
            .text => |t| snippet.len > 0 and std.mem.find(u8, t, snippet) != null,
            .unknown => false,
        };
    }
};

pub fn authoredFromPayload(arena: std.mem.Allocator, payload: []const u8) Authored {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch return .unknown;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return .unknown,
    };
    const tool = strField(obj, "tool_name") orelse return .unknown;
    const ti = switch (obj.get("tool_input") orelse return .unknown) {
        .object => |o| o,
        else => return .unknown,
    };
    if (std.mem.eql(u8, tool, "Write")) return .whole_file;
    if (std.mem.eql(u8, tool, "Edit")) return .{ .text = strField(ti, "new_string") orelse return .unknown };
    if (std.mem.eql(u8, tool, "MultiEdit")) {
        const edits = switch (ti.get("edits") orelse return .unknown) {
            .array => |a| a,
            else => return .unknown,
        };
        var all: std.ArrayList(u8) = .empty;
        for (edits.items) |e| switch (e) {
            .object => |o| if (strField(o, "new_string")) |ns| {
                all.appendSlice(arena, ns) catch return .unknown;
                all.append(arena, '\n') catch return .unknown;
            },
            else => {},
        };
        return .{ .text = all.items };
    }
    return .unknown;
}

/// The tool that fired the hook (`Edit`, `Write`, `Bash`, …), or null.
pub fn toolNameFromPayload(arena: std.mem.Allocator, payload: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    return strField(obj, "tool_name");
}

pub const BashRun = struct { cwd: []const u8, command: []const u8 };

/// A Bash payload's working directory and command text, or null if either is missing.
pub fn bashFromPayload(arena: std.mem.Allocator, payload: []const u8) ?BashRun {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    const ti = switch (obj.get("tool_input") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return .{ .cwd = strField(obj, "cwd") orelse return null, .command = strField(ti, "command") orelse return null };
}

/// The folders searched, one level deep, for .zig files a shell command may have edited (Z14):
/// the session's working folder, the folder of each recently checked file (`recent.zig`), and
/// the folder of every `.zig` path the command names, a relative one taken from the working
/// folder. The home folder is never walked: it cost 6.4 ms per command on a 23,718-entry home
/// and grew with it. Duplicates and trailing separators collapse; a folder that does not
/// exist is skipped by the search.
///
/// The command is NOT parsed for `cd` targets or `~`: `~` in a command means the CALLER's home,
/// which is not this process's when the hook runs in a container for a host session.
pub fn bashDirs(arena: std.mem.Allocator, cwd: []const u8, command: []const u8, recent_files: []const []const u8) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try addDir(arena, &dirs, cwd);
    for (recent_files) |f| try addDir(arena, &dirs, std.Io.Dir.path.dirname(f) orelse continue);
    var it = std.mem.tokenizeAny(u8, command, " \t\r\n;&|()<>");
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, "\"'");
        if (!std.mem.endsWith(u8, t, ".zig")) continue;
        const full = if (std.Io.Dir.path.isAbsolute(t)) t else try std.Io.Dir.path.join(arena, &.{ cwd, t });
        try addDir(arena, &dirs, std.Io.Dir.path.dirname(full) orelse continue);
    }
    return dirs.items;
}

/// `p` in the OS's own separator form: on Windows a '/' a command named inside a `\` folder
/// becomes `\`, so one file has one spelling in the book and one open-set shard (tablet T21).
/// Elsewhere `p` itself: a `\` is an ordinary name byte there.
pub fn nativeSeps(arena: std.mem.Allocator, p: []const u8) ![]const u8 {
    if (std.Io.Dir.path.sep == '/' or std.mem.findScalar(u8, p, '/') == null) return p;
    const out = try arena.dupe(u8, p);
    std.mem.replaceScalar(u8, out, '/', std.Io.Dir.path.sep);
    return out;
}

/// Every folder in the OS's own separator form, whether from the working folder, a recent
/// edit or the command: one spelling, so the same folder is listed once (tablet T26).
fn addDir(arena: std.mem.Allocator, dirs: *std.ArrayList([]const u8), raw: []const u8) !void {
    const dir = try nativeSeps(arena, raw);
    const d = if (dir.len > 1) std.mem.trimEnd(u8, dir, "/\\") else dir;
    for (dirs.items) |have| if (std.mem.eql(u8, have, d)) return;
    try dirs.append(arena, d);
}

fn strField(o: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (o.get(name) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// What `zig ast-check <path>` prints, produced in-process: parse, lower to ZIR, and render any
/// compile errors with std's own error bundle. Output is byte-identical to the command's (the
/// compiler uses these same std functions), minus the ~2 ms process spawn. Empty when clean.
///
/// It checks with the std zcanon was BUILT with; `Run.init` warns when that differs from the
/// `zig` on PATH.
pub const AstCheckError = std.mem.Allocator.Error || std.Io.Writer.Error;

pub fn astCheck(gpa: std.mem.Allocator, path: []const u8, src: [:0]const u8) AstCheckError![]const u8 {
    var tree = try std.zig.Ast.parse(gpa, src, .{});
    defer tree.deinit(gpa);
    var zir = try std.zig.AstGen.generate(gpa, tree);
    defer zir.deinit(gpa);
    if (!zir.hasCompileErrors()) return "";

    var wip: std.zig.ErrorBundle.Wip = try .init(gpa);
    defer wip.deinit();
    try wip.addZirErrorMessages(zir, tree, src, path);
    var eb = try wip.toOwnedBundle("");
    defer eb.deinit(gpa);
    var w: std.Io.Writer.Allocating = .init(gpa);
    try eb.renderToWriter(.{}, &w.writer);
    return w.toOwnedSlice();
}

/// Parse `zig ast-check` diagnostics: `<file>:<line>:<col>: error: <message>`.
///
/// The line shape is `semantic.parseDiagLine`'s, shared with the background compiler's
/// output: column 0 only, line and column taken from the right of the path (so a path with a
/// colon parses). `note:` continuation lines are kept as advisory context instead of being
/// dropped.
pub fn parseAstCheck(
    arena: std.mem.Allocator,
    file: []const u8,
    text: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        // `zig ast-check` ECHOES the offending source line under each diagnostic, and that
        // echo may itself contain ": error: " (a string literal holding a diagnostic, say).
        // The indented echo is refused by the line parser; an unindented one by the path
        // test, because ast-check only ever reports on the file it was given.
        const d = semantic.parseDiagLine(std.mem.trimEnd(u8, raw, " \t\r")) orelse continue;
        if (!std.mem.eql(u8, d.path, file)) continue;
        try out.append(arena, .{
            .rule = book.AST_RULE,
            .severity = if (std.mem.eql(u8, d.severity, "note")) "info" else d.severity,
            .line = d.line,
            .col = d.col,
            .message = d.message,
        });
    }
}

/// Where each line of one file starts, so every finding's snippet (the source line it sits on,
/// trimmed) is found without counting lines from the top again. The book's dedup key includes
/// the snippet, so a finding that moves but stays identical is still one finding.
pub const Lines = struct {
    src: []const u8,
    /// `starts[k]` is the offset of line k + 1.
    starts: []const usize,

    /// Caller frees with `deinit`.
    pub fn init(gpa: std.mem.Allocator, src: []const u8) !Lines {
        var starts: std.ArrayList(usize) = .empty;
        errdefer starts.deinit(gpa);
        try starts.append(gpa, 0);
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, src, at, '\n')) |nl| {
            try starts.append(gpa, nl + 1);
            at = nl + 1;
        }
        return .{ .src = src, .starts = try starts.toOwnedSlice(gpa) };
    }

    pub fn deinit(l: Lines, gpa: std.mem.Allocator) void {
        gpa.free(l.starts);
    }

    pub fn snippet(l: Lines, line_no: u32) []const u8 {
        if (line_no == 0 or line_no > l.starts.len) return "";
        const start = l.starts[line_no - 1];
        const end = std.mem.findScalarPos(u8, l.src, start, '\n') orelse l.src.len;
        return std.mem.trim(u8, l.src[start..end], " \t\r");
    }
};

pub const View = enum { short, full };

/// Longest message a short-view row prints before it is cut with `…`. A deprecation doc or
/// a long signature can run to several hundred bytes; the full view keeps them whole.
pub const SHORT_MSG = 200;

/// Most line numbers listed per rule on a collapsed advisory row.
const SHORT_LINES = 6;

/// The short view: a one-line tally, then one row per blocking or caution finding, then the
/// advisory and expected tiers collapsed to rule + lines. The full view (`renderContext`
/// with `.full`, `zcanon check --full`) prints every message.
fn renderShort(arena: std.mem.Allocator, base: []const u8, file: []const u8, findings: []const Finding) ![]const u8 {
    var counts: [4]usize = @splat(0);
    for (findings) |f| counts[@backingInt(tier.classify(f.severity, file))] += 1;

    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.print("zcanon quick check: {s} —", .{base});
    var sep: []const u8 = " ";
    for (counts, 0..) |n, t| {
        if (n == 0) continue;
        try w.writer.print("{s}{d} {s}", .{ sep, n, @as(tier.Tier, @fromBackingInt(@intCast(t))).key() });
        sep = ", ";
    }

    for ([_]tier.Tier{ .blocking, .caution }) |t| {
        for (findings) |f| {
            if (tier.classify(f.severity, file) != t) continue;
            const msg = truncateUtf8(f.message, SHORT_MSG);
            try w.writer.print("\n{s} [{s}] {d}:{d}  {s}{s}", .{
                t.mark(), book.label(f.rule), f.line, f.col, msg,
                if (msg.len < f.message.len) "…" else "",
            });
        }
    }

    for ([_]tier.Tier{ .advisory, .expected }) |t| {
        if (counts[@backingInt(t)] == 0) continue;
        try w.writer.print("\n{s} {s}:", .{ t.mark(), if (t == .advisory) "advisory" else "expected (test/bench code)" });
        var entry_sep: []const u8 = " ";
        // One entry per rule, in order of first appearance.
        for (findings, 0..) |f, i| {
            if (tier.classify(f.severity, file) != t) continue;
            const first = for (findings[0..i]) |g| {
                if (tier.classify(g.severity, file) == t and std.mem.eql(u8, g.rule, f.rule)) break false;
            } else true;
            if (!first) continue;
            var n: usize = 0;
            for (findings[i..]) |g| {
                if (tier.classify(g.severity, file) == t and std.mem.eql(u8, g.rule, f.rule)) n += 1;
            }
            try w.writer.print("{s}[{s}]", .{ entry_sep, book.label(f.rule) });
            entry_sep = " · ";
            if (n > 1) try w.writer.print("×{d}", .{n});
            var listed: usize = 0;
            for (findings[i..]) |g| {
                if (tier.classify(g.severity, file) != t or !std.mem.eql(u8, g.rule, f.rule)) continue;
                if (listed == SHORT_LINES) {
                    try w.writer.writeAll(" …");
                    break;
                }
                try w.writer.print("{s}{d}", .{ if (listed == 0) " " else ",", g.line });
                listed += 1;
            }
        }
    }
    if (counts[@backingInt(tier.Tier.advisory)] + counts[@backingInt(tier.Tier.expected)] > 0)
        try w.writer.print("\nfull messages: zcanon check --full {s}", .{file});
    return w.written();
}

/// Most compiler errors the short view lists; the rest are counted.
const SHORT_SEMANTIC = 15;

/// The background compiler's errors for one project. `before_edit`: the build finished before
/// the newest edit, so this edit's own errors (or fixes) show up on a later one — the hook
/// never waits for the compiler. Null when there is nothing to show.
pub fn renderSemantic(
    arena: std.mem.Allocator,
    root: []const u8,
    diags: []const semantic.Diag,
    before_edit: bool,
    view: View,
) !?[]const u8 {
    var errors: usize = 0;
    for (diags) |d| {
        if (std.mem.eql(u8, d.severity, "error")) errors += 1;
    }
    if (errors == 0) return null;

    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.print("zcanon build check: {s} — {d} error{s}{s}", .{
        root,                                                                                  errors, if (errors == 1) "" else "s",
        if (before_edit) " (from the build before this edit; it is being re-checked)" else "",
    });
    var shown: usize = 0;
    for (diags) |d| {
        const is_error = std.mem.eql(u8, d.severity, "error");
        if (view == .short) {
            if (!is_error) continue;
            if (shown == SHORT_SEMANTIC) {
                try w.writer.print("\n… {d} more: run `zig build check` in {s}", .{ errors - shown, root });
                break;
            }
            const msg = truncateUtf8(d.message, SHORT_MSG);
            try w.writer.print("\n▲ [" ++ book.BUILD_LABEL ++ "] {s}:{d}:{d}  {s}{s}", .{
                d.path, d.line, d.col, msg,
                if (msg.len < d.message.len) "…" else "",
            });
            shown += 1;
        } else if (is_error) {
            try w.writer.print("\n  [" ++ book.BUILD_LABEL ++ "] {s}:{d}:{d}  {s}", .{ d.path, d.line, d.col, d.message });
        } else {
            try w.writer.print("\n      note: {s}:{d}:{d}  {s}", .{ d.path, d.line, d.col, d.message });
        }
    }
    return w.written();
}

/// What `zcanon fix` would change in `file` for its compiler errors: one line per edit, then how
/// to apply them. The owner's rule (W6, 2026-12-15): the hook suggests, it never applies. Null
/// when there is no edit.
pub fn renderSuggestions(arena: std.mem.Allocator, file: []const u8, src: []const u8, edits: []const fix.Edit) !?[]const u8 {
    if (edits.len == 0) return null;
    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.print("zcanon fix would change {s} (not applied):", .{std.Io.Dir.path.basename(file)});
    for (edits) |e| {
        if (e.start == e.end) {
            try w.writer.print("\n  line {d}: insert `{s}` ({s})", .{ e.line, e.text, e.what });
        } else {
            try w.writer.print("\n  line {d}: {s} -> {s}", .{ e.line, src[e.start..e.end], e.text });
        }
    }
    try w.writer.print("\nto apply: make these edits, or pipe the compiler's errors into `zcanon fix {s} -`", .{file});
    return w.written();
}

/// True when a map-backed rule (R011–R013) fired — the case where the zephem lookup hint is
/// actionable. The full view always carries the hint.
pub fn wantsHint(view: View, findings: []const Finding) bool {
    if (view == .full) return true;
    for (findings) |f| {
        if (std.mem.eql(u8, book.groupOf(f.rule), book.GROUP_MAP)) return true;
    }
    return false;
}

/// Group by tier and render the block Claude sees. Returns null when there is nothing to say.
pub fn renderContext(
    arena: std.mem.Allocator,
    base: []const u8,
    file: []const u8,
    findings: []const Finding,
    view: View,
) !?[]const u8 {
    if (findings.len == 0) return null;
    if (view == .short) return try renderShort(arena, base, file, findings);

    // Layout is byte-identical to the Nushell original: header, blank line, then tier blocks
    // separated by a blank line. Rows are JOINED by "\n" rather than each carrying a trailing
    // one, so the block does not end with a newline before the separator.
    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.print(
        "zcanon quick check — findings in {s}, grouped by priority (nothing hidden; lower tiers are informational):\n\n",
        .{base},
    );

    const order = [_]tier.Tier{ .blocking, .caution, .advisory, .expected };
    var first_block = true;
    for (order) |t| {
        var first_row = true;
        for (findings) |f| {
            if (tier.classify(f.severity, file) != t) continue;
            if (first_row) {
                if (!first_block) try w.writer.writeAll("\n\n");
                try w.writer.print("{s}:", .{t.head()});
                first_block = false;
                first_row = false;
            }
            try w.writer.print("\n  [{s}] {s}:{d}:{d}  {s}", .{ book.label(f.rule), base, f.line, f.col, f.message });
        }
    }
    return w.written();
}

/// Truncate to at most `max` bytes without splitting a UTF-8 sequence. The tier headers carry
/// `▲ ⚠ ℹ ·` and a filename may be non-ASCII, so a raw byte slice can cut mid-codepoint and
/// produce invalid JSON.
pub fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    // Walk back off any continuation bytes (0b10xxxxxx) to land on a lead byte.
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// Assemble the final context: findings, then any notices, then the hint (when `hint`) —
/// bounded by MAX_CONTEXT as a whole.
///
/// The budget is taken from the *findings* only. Notices explain why a check did not run and
/// the hint says how to look an API up; both are short and both are useless to drop, so they
/// are reserved rather than truncated away. Returns null when there is nothing to say.
pub fn compose(arena: std.mem.Allocator, body: []const u8, notices: []const []const u8, hint: bool) !?[]const u8 {
    const hint_text = if (hint) HINT else "";
    var extra: usize = hint_text.len;
    for (notices) |n| extra += n.len;
    if (body.len == 0 and extra == hint_text.len) return null;

    const budget = if (extra >= MAX_CONTEXT) 0 else MAX_CONTEXT - extra;
    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.writeAll(truncateUtf8(body, budget));
    for (notices) |n| try w.writer.writeAll(n);
    try w.writer.writeAll(hint_text);
    return w.written();
}

/// The PostToolUse response envelope. `hookSpecificOutput.additionalContext` is the modern
/// nested form; a bare top-level `additionalContext` is ignored by current Claude Code.
pub fn renderResponse(arena: std.mem.Allocator, context: []const u8) ![]u8 {
    var root: std.json.ObjectMap = .empty;
    var inner: std.json.ObjectMap = .empty;
    try inner.put(arena, "hookEventName", .{ .string = "PostToolUse" });
    try inner.put(arena, "additionalContext", .{ .string = context });
    try root.put(arena, "hookSpecificOutput", .{ .object = inner });
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});
}

/// Collapse findings identical under the BOOK's dedup key — (rule, message, snippet); the
/// file is the same for every finding in one hook run.
///
/// The Nushell original ended `build-recs` with `uniq-by file rule message snippet` and
/// rendered from that. Without it, a duplicate renders twice AND `Book.upsert` bumps `hits`
/// twice within a single batch, corrupting a counter documented as "real recurrences, not
/// repeated saves of a fix".
/// `lines` is the file's line index; each finding's snippet is looked up once.
pub fn dedup(arena: std.mem.Allocator, lines: Lines, items: []const Finding) ![]Finding {
    var out: std.ArrayList(Finding) = .empty;
    var snips: std.ArrayList([]const u8) = .empty;
    defer snips.deinit(arena);
    for (items) |f| {
        const snip = lines.snippet(f.line);
        const dup = for (out.items, snips.items) |seen, seen_snip| {
            if (std.mem.eql(u8, seen.rule, f.rule) and
                std.mem.eql(u8, seen.message, f.message) and
                std.mem.eql(u8, seen_snip, snip)) break true;
        } else false;
        if (!dup) {
            try out.append(arena, f);
            try snips.append(arena, snip);
        }
    }
    return out.items;
}

pub fn sortFindings(items: []Finding) void {
    vars.sortByPosition(Finding, items);
}
