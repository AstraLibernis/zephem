// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! derive/index.zig — the transform engine's table of contents for extracted/nodes.tsv. Imported
//! as the `derive` module and driven in-process by `zephem std` via `run`, which writes the index
//! file directly. Reads no Zig — only the datasets.
//!
//! nodes.tsv (path · kind · name · vis) is written in tree order (`parse.writeTreeOrder`), so EVERY node's subtree is a
//! single contiguous run of rows. This reads it and, for each container (a node that has children),
//! records where that block lives:
//!
//!   path · line · span · depth · kind · n_children
//!
//!   line = 1-based file line in nodes.tsv (header is line 1) — a consumer reads exactly the block
//!          with `Read(offset=line, limit=span)` / `sed`.
//!   span = rows in this node's subtree, including the node itself → block is [line, line + span).
//!
//! depth is NOT a column — it's derived from the path (count of top-level `.`, ignoring dots inside
//! `@"…"`). span then falls out of a monotonic-stack scan on depth; n_children is the count of
//! direct children found while reconciling each span.
//!
//! Self-checking: every row's parent is an ancestor still open above it (the subtree is contiguous,
//! `error.SubtreeNotContiguous` otherwise); the root's span must equal the whole file, and every
//! container's span must equal 1 + Σ its direct children's spans — checked before a row is written.

const std = @import("std");

/// Logical depth from the path (`parse.text.pathDepth`, the one splitter): each top-level `.` and
/// each `()` factory marker is one level; a `.` inside `@"…"` is part of a name.
const depthOf = @import("parse").text.pathDepth;
/// The tree parent (a `()` factory's parent is its fn), for the contiguity check.
const parentOf = @import("parse").text.parent;

pub const Stats = struct { containers: usize, rows: usize, max_depth: u32 };

/// Read `in_path` (nodes.tsv) and write the table of contents to `out_path`. Self-checks the
/// contiguity and the span recurrence; a violation, or a file with no rows, is an error (the
/// caller reports it; `zephem deps` on an unusual package must not crash).
pub fn run(arena: std.mem.Allocator, io: std.Io, in_path: []const u8, out_path: []const u8) !Stats {
    const content = try std.Io.Dir.cwd().readFileAllocOptions(io, in_path, arena, .unlimited, .of(u8), 0);

    var n: usize = 0;
    {
        var it = std.mem.splitScalar(u8, content, '\n');
        _ = it.next(); // header
        while (it.next()) |ln| if (ln.len > 0) {
            n += 1;
        };
    }

    const paths = try arena.alloc([]const u8, n);
    const depths = try arena.alloc(u32, n);
    const kinds = try arena.alloc([]const u8, n);

    var lines = std.mem.splitScalar(u8, content, '\n');
    _ = lines.next(); // header
    var idx: usize = 0;
    while (lines.next()) |ln| {
        if (ln.len == 0) continue;
        var f = std.mem.splitScalar(u8, ln, '\t');
        const path = f.next() orelse continue;
        const kind = f.next() orelse continue; // parser column order: path · kind · name · vis
        paths[idx] = path;
        depths[idx] = depthOf(path);
        kinds[idx] = kind;
        idx += 1;
    }

    // Contiguity: spans come from depth alone, which is right only if every subtree is one run of
    // rows. Check it directly: each row's parent must be an ancestor still open above it. (A row
    // whose parent is not a node at all is CONNECTED's finding, not this one.)
    {
        var is_node = std.StringHashMap(void).init(arena);
        for (paths) |p| try is_node.put(p, {});
        var open: std.ArrayList([]const u8) = .empty;
        for (paths) |p| {
            const par = parentOf(p);
            while (open.items.len > 0 and !std.mem.eql(u8, open.items[open.items.len - 1], par)) _ = open.pop();
            if (open.items.len == 0 and par.len > 0 and is_node.contains(par)) return error.SubtreeNotContiguous;
            try open.append(arena, p);
        }
    }

    // span via monotonic stack: end[i] = first j>i with depth[j] <= depth[i].
    const span = try arena.alloc(usize, n);
    const endi = try arena.alloc(usize, n);
    const stack = try arena.alloc(usize, n);
    var sp: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        while (sp > 0 and depths[i] <= depths[stack[sp - 1]]) : (sp -= 1) endi[stack[sp - 1]] = i;
        stack[sp] = i;
        sp += 1;
    }
    while (sp > 0) : (sp -= 1) endi[stack[sp - 1]] = n;
    i = 0;
    while (i < n) : (i += 1) span[i] = endi[i] - i;

    // self-check + direct-child counts. A container is any node with descendants (span > 1).
    if (n == 0) return error.NoNodes;
    if (span[0] != n) return error.RootSpanMismatch;
    const nch = try arena.alloc(u32, n);
    var containers: usize = 0;
    i = 0;
    while (i < n) : (i += 1) {
        nch[i] = 0;
        if (span[i] <= 1) continue;
        containers += 1;
        var s: usize = 1;
        var j: usize = i + 1;
        while (j < i + span[i]) : (j += span[j]) {
            s += span[j];
            nch[i] += 1;
        }
        if (s != span[i]) return error.SpanMismatch;
    }

    const of = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer of.close(io);
    var wbuf: [1 << 16]u8 = undefined;
    var fw = of.writer(io, &wbuf);
    const w = &fw.interface;
    try w.print("path\tline\tspan\tdepth\tkind\tn_children\n", .{});
    var max_depth: u32 = 0;
    i = 0;
    while (i < n) : (i += 1) {
        if (span[i] <= 1) continue;
        if (depths[i] > max_depth) max_depth = depths[i];
        try w.print("{s}\t{d}\t{d}\t{d}\t{s}\t{d}\n", .{ paths[i], i + 2, span[i], depths[i], kinds[i], nch[i] });
    }
    try w.flush();

    return Stats{ .containers = containers, .rows = n, .max_depth = max_depth };
}
