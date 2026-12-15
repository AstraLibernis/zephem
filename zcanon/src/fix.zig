// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! `zcanon fix`: applies the fixes the Zig compiler itself names, for the old-Zig habits an LLM
//! repeats. It reads the compiler's errors for one file, finds the node each error points at in
//! the syntax tree, and rewrites only cases it is sure of:
//!
//!   local variable is never mutated          `var x` -> `const x`
//!   remainder division with signed ints      `a % b` -> `@rem(a, b)`      (`a %= b` -> `a = @rem(a, b)`)
//!   division with signed ints                `a / b` -> `@divTrunc(a, b)` (`a /= b` -> `a = @divTrunc(a, b)`)
//!   expected 1 argument, found 2 (a cast)    `@intCast(T, x)` / `@intCast(x, T)` -> `@as(T, @intCast(x))`,
//!                                            only when exactly one argument is plainly a type
//!   extra capture in for loop                `for (xs) |x, i|` -> `for (xs, 0..) |x, i|`
//!
//! `@rem` and `@divTrunc` keep the meaning `%` and `/` have in C, Go, Rust and Java (truncate
//! toward zero), the languages these habits come from. Anything else is left alone: the compiler
//! reports one error per place, so a caller rebuilds and runs `fix` again until nothing applies.
//!
//!   zcanon fix [--dry] <file.zig> <compiler-output-file | ->
//!
//! Prints one line per fix ("line N: what: before -> after"). Exit 0 = fixes applied (or would be,
//! with --dry), 1 = nothing to fix, 2 = usage or a read/parse failure.
const std = @import("std");
const Ast = std.zig.Ast;
const vars = @import("vars.zig");
const stdio = @import("stdio.zig");

pub const Edit = struct {
    start: usize,
    end: usize,
    text: []const u8,
    line: usize,
    what: []const u8,
};

/// The edits for `src` (the file named `file_name`) from the compiler errors in `output`.
/// Errors about other files are skipped; overlapping edits keep the first (the next pass gets the rest).
pub fn plan(gpa: std.mem.Allocator, a: std.mem.Allocator, src: [:0]const u8, file_name: []const u8, output: []const u8) ![]const Edit {
    var tree = try Ast.parse(gpa, src, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return &.{};
    var edits: std.ArrayList(Edit) = .empty;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const e = parseError(line) orelse continue;
        if (!std.mem.eql(u8, std.Io.Dir.path.basename(e.path), std.Io.Dir.path.basename(file_name))) continue;
        const offset = offsetOf(src, e.line, e.col) orelse continue;
        const edit = (try editFor(a, &tree, src, offset, e.message)) orelse continue;
        var with_line = edit;
        with_line.line = e.line;
        const overlaps = for (edits.items) |old| {
            if (with_line.start < old.end and old.start < with_line.end) break true;
        } else false;
        if (!overlaps) try edits.append(a, with_line);
    }
    std.mem.sort(Edit, edits.items, {}, struct {
        fn lt(_: void, x: Edit, y: Edit) bool {
            return x.start < y.start;
        }
    }.lt);
    return edits.items;
}

/// `src` with the edits (sorted, not overlapping) applied.
pub fn apply(a: std.mem.Allocator, src: []const u8, edits: []const Edit) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (edits) |e| {
        try out.appendSlice(a, src[at..e.start]);
        try out.appendSlice(a, e.text);
        at = e.end;
    }
    try out.appendSlice(a, src[at..]);
    return out.items;
}

const CompileError = struct { path: []const u8, line: usize, col: usize, message: []const u8 };

/// "path/sol.zig:4:13: error: message" -> its parts.
fn parseError(line: []const u8) ?CompileError {
    const marker = ": error: ";
    const at = std.mem.find(u8, line, marker) orelse return null;
    const head = line[0..at];
    const c2 = std.mem.findScalarLast(u8, head, ':') orelse return null;
    const c1 = std.mem.findScalarLast(u8, head[0..c2], ':') orelse return null;
    const ln = std.fmt.parseInt(usize, head[c1 + 1 .. c2], 10) catch return null;
    const col = std.fmt.parseInt(usize, head[c2 + 1 ..], 10) catch return null;
    if (ln == 0 or col == 0) return null;
    return .{ .path = head[0..c1], .line = ln, .col = col, .message = line[at + marker.len ..] };
}

/// Byte offset of a 1-based line and column.
fn offsetOf(src: []const u8, line: usize, col: usize) ?usize {
    var ln: usize = 1;
    var start: usize = 0;
    while (ln < line) : (ln += 1) {
        const nl = std.mem.findScalarPos(u8, src, start, '\n') orelse return null;
        start = nl + 1;
    }
    const offset = start + col - 1;
    return if (offset < src.len) offset else null;
}

fn editFor(a: std.mem.Allocator, tree: *const Ast, src: []const u8, offset: usize, message: []const u8) !?Edit {
    if (std.mem.startsWith(u8, message, "local variable is never mutated")) {
        const name = tokenAt(tree, offset) orelse return null;
        if (name == 0 or tree.tokenTag(name - 1) != .keyword_var) return null;
        const kw = name - 1;
        const s = tree.tokenStart(kw);
        return .{ .start = s, .end = s + 3, .text = "const", .line = 0, .what = "never mutated: var -> const" };
    }
    const is_rem = std.mem.startsWith(u8, message, "remainder division with") and std.mem.find(u8, message, "@rem") != null;
    const is_div = std.mem.startsWith(u8, message, "division with") and std.mem.find(u8, message, "@divTrunc") != null;
    if (is_rem or is_div) {
        const n = innermostAt(tree, offset, if (is_rem) &.{ .mod, .assign_mod } else &.{ .div, .assign_div }) orelse return null;
        const lr = tree.nodeData(n).node_and_node;
        const lhs = nodeSrc(tree, src, lr[0]);
        const rhs = nodeSrc(tree, src, lr[1]);
        const builtin = if (is_rem) "@rem" else "@divTrunc";
        const span = nodeSpan(tree, n);
        const assign = tree.nodeTag(n) == .assign_mod or tree.nodeTag(n) == .assign_div;
        const text = if (assign) try a.print("{s} = {s}({s}, {s})", .{ lhs, builtin, lhs, rhs }) else try a.print("{s}({s}, {s})", .{ builtin, lhs, rhs });
        return .{ .start = span[0], .end = span[1], .text = text, .line = 0, .what = if (is_rem) "signed %: @rem" else "signed /: @divTrunc" };
    }
    if (std.mem.startsWith(u8, message, "expected 1 argument, found 2")) {
        const n = builtinCallAt(tree, offset) orelse return null;
        const name = tree.tokenSlice(tree.nodeMainToken(n));
        if (!isCast(name)) return null;
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, n) orelse return null;
        if (params.len != 2) return null;
        const t0 = isTypeExpr(tree, params[0]);
        const t1 = isTypeExpr(tree, params[1]);
        if (t0 == t1) return null; // neither or both look like a type: not sure which is which
        const ty = nodeSrc(tree, src, if (t0) params[0] else params[1]);
        const value = nodeSrc(tree, src, if (t0) params[1] else params[0]);
        const span = nodeSpan(tree, n);
        return .{ .start = span[0], .end = span[1], .text = try a.print("@as({s}, {s}({s}))", .{ ty, name, value }), .line = 0, .what = "two-argument cast: @as(T, cast(x))" };
    }
    if (std.mem.startsWith(u8, message, "extra capture in for loop")) {
        for (0..tree.nodes.len) |i| {
            const n: Ast.Node.Index = @fromBackingInt(@intCast(i)); // zcanon:ok — R007: i < nodes.len, a valid node index
            const f = tree.fullFor(n) orelse continue;
            if (f.ast.inputs.len != 1) continue;
            const pay = tree.tokenStart(f.payload_token);
            const body = tree.tokenStart(tree.firstToken(f.ast.then_expr));
            if (offset < pay or offset >= body) continue;
            const end = nodeSpan(tree, f.ast.inputs[0])[1];
            return .{ .start = end, .end = end, .text = ", 0..", .line = 0, .what = "index capture: add 0.. input" };
        }
        return null;
    }
    return null;
}

/// The token that starts exactly at `offset`.
fn tokenAt(tree: *const Ast, offset: usize) ?Ast.TokenIndex {
    for (0..tree.tokens.len) |i| {
        const t: Ast.TokenIndex = @intCast(i); // zcanon:ok — R007: i < tokens.len, a valid token index
        if (tree.tokenStart(t) == offset) return t;
    }
    return null;
}

/// The smallest node of one of `tags` whose source span contains `offset`. The compiler puts a
/// division error at the operator (`/`, `/=`), at the left side's main token (`.*` of `x.* %= 7`)
/// or at the left side's start (`%`): each lies inside the node, and an outer node's error
/// column never lies inside an inner one, so the smallest container is the node meant.
fn innermostAt(tree: *const Ast, offset: usize, tags: []const Ast.Node.Tag) ?Ast.Node.Index {
    var best: ?Ast.Node.Index = null;
    var best_len: usize = std.math.maxInt(usize);
    for (0..tree.nodes.len) |i| {
        const n: Ast.Node.Index = @fromBackingInt(@intCast(i)); // zcanon:ok — R007: i < nodes.len, a valid node index
        const tag = tree.nodeTag(n);
        const wanted = for (tags) |t| {
            if (t == tag) break true;
        } else false;
        if (!wanted) continue;
        const span = nodeSpan(tree, n);
        if (offset < span[0] or offset >= span[1]) continue;
        if (span[1] - span[0] < best_len) {
            best = n;
            best_len = span[1] - span[0];
        }
    }
    return best;
}

fn builtinCallAt(tree: *const Ast, offset: usize) ?Ast.Node.Index {
    for (0..tree.nodes.len) |i| {
        const n: Ast.Node.Index = @fromBackingInt(@intCast(i)); // zcanon:ok — R007: i < nodes.len, a valid node index
        switch (tree.nodeTag(n)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        if (tree.tokenStart(tree.nodeMainToken(n)) == offset) return n;
    }
    return null;
}

/// Byte range of a node, first token's start to last token's end.
fn nodeSpan(tree: *const Ast, n: Ast.Node.Index) [2]usize {
    const last = tree.lastToken(n);
    return .{ tree.tokenStart(tree.firstToken(n)), tree.tokenStart(last) + tree.tokenSlice(last).len };
}

fn nodeSrc(tree: *const Ast, src: []const u8, n: Ast.Node.Index) []const u8 {
    const span = nodeSpan(tree, n);
    return src[span[0]..span[1]];
}

/// The casts that took the result type as a first argument before Zig 0.11.
fn isCast(name: []const u8) bool {
    const casts = [_][]const u8{ "@intCast", "@floatCast", "@truncate", "@bitCast", "@ptrCast", "@alignCast", "@errorCast", "@intFromFloat", "@floatFromInt", "@enumFromInt", "@fromBackingInt", "@ptrFromInt" };
    for (casts) |c| if (std.mem.eql(u8, c, name)) return true;
    return false;
}

/// A node that is plainly a type: a primitive type name, or `@TypeOf(...)`.
fn isTypeExpr(tree: *const Ast, n: Ast.Node.Index) bool {
    switch (tree.nodeTag(n)) {
        .identifier => return isPrimitiveType(tree.tokenSlice(tree.nodeMainToken(n))),
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@TypeOf"),
        else => return false,
    }
}

pub fn isPrimitiveType(name: []const u8) bool {
    const named = [_][]const u8{ "usize", "isize", "bool", "f16", "f32", "f64", "f80", "f128", "comptime_int", "comptime_float", "c_int", "c_uint", "c_long", "c_ulong", "c_short", "c_ushort", "c_char", "c_longlong", "c_ulonglong" };
    for (named) |t| if (std.mem.eql(u8, t, name)) return true;
    if (name.len < 2 or (name[0] != 'i' and name[0] != 'u')) return false;
    for (name[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

const usage =
    \\usage: zcanon fix [--dry] <file.zig> <compiler-output-file | ->
    \\
    \\  Applies the fixes the Zig compiler names in its errors for <file.zig>: var never mutated,
    \\  signed % and /, two-argument casts, a for loop's index capture. --dry prints, changes nothing.
    \\  Exit 0 = fixes applied, 1 = nothing to fix, 2 = usage or read/parse failure.
    \\
;

pub fn run(c: vars.Ctx, args: []const []const u8) !u8 {
    const io = c.io;
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out_buf: [1 << 14]u8 = undefined;
    var ow = stdio.stdout().writerStreaming(io, &out_buf);
    const out = &ow.interface;
    defer out.flush() catch {}; // zcanon:ok — R005: nothing left to report a failed stdout flush to

    var dry = false;
    var pos: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--dry")) dry = true else try pos.append(a, arg);
    }
    if (pos.items.len != 2) {
        try out.writeAll(usage);
        return 2;
    }
    const file = pos.items[0];
    const cwd = std.Io.Dir.cwd();
    const src = cwd.readFileAlloc(io, file, a, .limited(16 << 20)) catch |e| {
        try out.print("zcanon fix: cannot read {s}: {s}\n", .{ file, @errorName(e) });
        return 2;
    };
    const output = if (std.mem.eql(u8, pos.items[1], "-")) blk: {
        var in_buf: [1 << 14]u8 = undefined;
        var ir = stdio.prepare(std.Io.File.stdin()).readerStreaming(io, &in_buf);
        break :blk try ir.interface.allocRemaining(a, .limited(16 << 20));
    } else cwd.readFileAlloc(io, pos.items[1], a, .limited(16 << 20)) catch |e| {
        try out.print("zcanon fix: cannot read {s}: {s}\n", .{ pos.items[1], @errorName(e) });
        return 2;
    };
    const edits = try plan(c.gpa, a, try a.dupeSentinel(u8, src, 0), file, output);
    if (edits.len == 0) return 1;
    for (edits) |e| try out.print("line {d}: {s}: {s} -> {s}\n", .{ e.line, e.what, src[e.start..e.end], e.text });
    if (!dry) try cwd.writeFile(io, .{ .sub_path = file, .data = try apply(a, src, edits) });
    return 0;
}
