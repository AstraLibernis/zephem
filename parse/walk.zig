// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! parse/walk.zig — the parser engine's entry point: one walk over the source tree emitting the
//! shape model. Built by the Zig whose std it maps and run as its own program (parse/main.zig). `zephem deps` and the verifiers import it in-process as
//! the `parse` module; its public face is `run`, `runNamed`, `Stats` and `parent`.
//!
//! One walk, node-centric: at each node we pull the Tree, and every Edge that node offers, then
//! RESOLVE each edge's target to mark WHERE it points — inside its own container, elsewhere in the
//! tree, at a language primitive, or out of the tree entirely. So instead of many tiny files, the
//! shape carries its own edges with their reach recorded.
//!
//!   nodes.tsv : path · kind · name · vis          (the Tree; vis = pub|priv)
//!   attrs.tsv : path · attr · value                (the node's own facts: doc · sig · value · …)
//!   edges.tsv : src · type · target · scope        (typed Edges, resolved)
//!
//! Edge types (declaration-level, read where the decl is declared):
//!   alias · imports · has_type · error_set · delegates · instantiates
//! Scope (resolved in a 2nd pass against the walked node set):
//!   local     → resolves to a node inside src's own container (incl. @This())
//!   cross     → resolves to a node elsewhere in the tree              ← "points outside itself"
//!   primitive → a language builtin (i32, usize, type, …)
//!   module    → an @import alias / a file or module we didn't walk    ← "points outside the tree"
//!   generic   → a comptime param of a fn or factory (`T`, `T.Index`): fixed per instance, no node
//!   inline    → an anonymous container written in place (`error{…}`, `struct {…}`)
//!   unresolved→ couldn't place it (comptime-built, …)
//!
//! Every `.zig` import is followed (each file walked once, at its first import), and type
//! factories are descended: `fn F() type { return struct {…} }` walks the product under `F()`.
//!
//! The engine, by file — each step hands the next only the state in `W`:
//!   walk.zig     this driver: phase 1 repeated until every declaration's home settles, phase 2
//!   state.zig    `W` (writers + lookup tables), one home per declaration (`homeOf`), locations
//!   emit.zig     phase 1's declaration walk: nodes, facts and raw edges
//!   files.zig    reading files; settling files the declaration walk reached partly or not at all
//!   facts.zig    what a declaration says about itself, read off the Ast (docs, sig, modifiers)
//!   text.zig     pure helpers over source text (`parent`, escapes, names out of text)
//!   resolve.zig  phase 2: place every edge target, write edges.tsv
//!
//! Driven by `zephem std` via `run(arena, io, root, nodes_out, edges_out, attrs_out)`.

const std = @import("std");
const Ast = std.zig.Ast;
/// Path splitting and text helpers; `derive` and `src/` split dotted paths through it.
pub const text = @import("text.zig");
const state = @import("state.zig");
const facts = @import("facts.zig");
const emit = @import("emit.zig");
const files = @import("files.zig");
const resolver = @import("resolve.zig");

const walk = emit.walk;
const fileDoc = facts.fileDoc;
const linkNsrefs = files.linkNsrefs;
const scopeFiles = files.scopeFiles;
const sweepImports = files.sweepImports;
pub const Stats = resolver.Stats;
const resolveEdges = resolver.resolveEdges;
const Home = state.Home;
const W = state.W;
pub const parent = text.parent;

/// Walk `root` (a std.zig path) and write the three TSV streams. `arena` must outlive nothing past
/// return (all working state is arena-scoped); pass a fresh arena per call.
pub fn run(arena: std.mem.Allocator, io: std.Io, root: []const u8, nodes_out: []const u8, edges_out: []const u8, attrs_out: []const u8) !Stats {
    return runNamed(arena, io, root, std.Io.Dir.path.stem(root), nodes_out, edges_out, attrs_out, true);
}

/// `run`, with the root node named `root_name` instead of after its file. A package's module
/// root is usually `src/root.zig` or similar; its paths must start with the MODULE name
/// (`clap.parse`), the name code `@import`s it by.
/// `report` prints the per-walk summary to stderr (std's regeneration shows it; `zephem deps`
/// prints one line per module instead).
pub fn runNamed(arena: std.mem.Allocator, io: std.Io, root: []const u8, root_name: []const u8, nodes_out: []const u8, edges_out: []const u8, attrs_out: []const u8, report: bool) !Stats {
    const src = try std.Io.Dir.cwd().readFileAllocOptions(io, root, arena, .unlimited, .of(u8), 0);
    var ast = try Ast.parse(arena, src, .{});
    var ast_cache = std.StringHashMap(*Ast).init(arena); // parsed once, carried from pass to pass (`walkPass` takes it by value)
    var line_cache = std.StringHashMap([]usize).init(arena);

    // Phase 1, repeated until every declaration's home is its best placement and was reached
    // (`homeOf`). Moving a home moves the paths inside it, so a pass can change the next one's
    // best; std settles in a few passes, and a walk that does not settle fails loudly.
    var prefer = std.StringHashMap([]const u8).init(arena);
    var pass: usize = 0;
    var w = while (true) : (pass += 1) {
        if (pass == MAX_HOME_PASSES) return error.HomesDidNotSettle;
        var pw = try walkPass(arena, io, &ast, root, root_name, nodes_out, attrs_out, &prefer, ast_cache, line_cache);
        ast_cache = pw.ast_cache; // the copies this pass grew; the ones passed in are stale
        line_cache = pw.line_cache;
        // `best` keys ⊆ `selected` keys (homeOf puts both; `prefer` seeds only `selected`), so equal
        // counts mean no seeded home went unmet this pass.
        var settled = pw.selected.count() == pw.best.count();
        var it = pw.best.iterator();
        while (it.next()) |e| {
            const home = pw.selected.get(e.key_ptr.*) orelse unreachable; // homeOf sets both
            if (!std.mem.eql(u8, home, e.value_ptr.path)) settled = false;
        }
        if (settled) break pw;
        prefer = std.StringHashMap([]const u8).init(arena);
        it = pw.best.iterator();
        while (it.next()) |e| try prefer.put(e.key_ptr.*, e.value_ptr.path);
    };

    // Phase 2 — resolve every edge target against the node set, emit with scope.
    return resolveEdges(&w, root, edges_out, report, pass + 1);
}

/// The most phase-1 passes `runNamed` takes to settle the homes before giving up.
const MAX_HOME_PASSES = 8;

/// One phase-1 walk of the whole organism, `prefer` (key → home) seeding `selected`. Writes the
/// nodes and attrs files; the returned W's writers are retired (`failing`), its maps stay valid.
/// The node rows are collected and written at the end in tree order (`writeTreeOrder`), because
/// the files settled after the main walk add nodes under parents emitted long before.
fn walkPass(arena: std.mem.Allocator, io: std.Io, ast: *Ast, root: []const u8, root_name: []const u8, nodes_out: []const u8, attrs_out: []const u8, prefer: *const std.StringHashMap([]const u8), ast_cache: std.StringHashMap(*Ast), line_cache: std.StringHashMap([]usize)) !W {
    var node_rows: std.Io.Writer.Allocating = .init(arena);
    const af = try std.Io.Dir.cwd().createFile(io, attrs_out, .{});
    defer af.close(io);
    var abuf: [1 << 16]u8 = undefined;
    var afw = af.writer(io, &abuf);
    var w = W{
        .arena = arena,
        .io = io,
        .nodes = &node_rows.writer,
        .attrs = &afw.interface,
        .node_set = std.StringHashMap(void).init(arena),
        .imports = std.StringHashMap([]const u8).init(arena),
        .visited = std.StringHashMap(void).init(arena),
        .aliases = std.StringHashMap([]const u8).init(arena),
        .instances = std.StringHashMap([]const u8).init(arena),
        .forwards = std.StringHashMap([]const u8).init(arena),
        .generics = std.StringHashMap(void).init(arena),
        .edges = .empty,
        .root_dir = std.Io.Dir.path.dirname(root) orelse ".",
        .root_name = root_name,
        .ast_cache = ast_cache,
        .line_cache = line_cache,
        .deferred = .empty,
        .file_home = std.StringHashMap([]const u8).init(arena),
        .lexical = std.StringHashMap([]const u8).init(arena),
        .lexical_names = std.StringHashMap([]const u8).init(arena),
        .nsrefs = .empty,
        .selected = try prefer.clone(),
        .best = std.StringHashMap(Home).init(arena),
        .private_nodes = std.StringHashMap(void).init(arena),
    };
    try w.nodes.print("path\tkind\tname\tvis\n", .{});
    try w.attrs.print("path\tattr\tvalue\n", .{});
    try w.node(root_name, "ns", root_name, "pub");
    try w.attr(root_name, "doc", try fileDoc(&w, ast));
    const root_abs = std.Io.Dir.path.resolve(arena, &.{root}) catch root;
    try w.visited.put(root_abs, {});

    // walk the whole organism: follow every @import, building the complete node set.
    const root_dir = std.Io.Dir.path.dirname(root) orelse ".";
    try walk(&w, ast, ast.rootDecls(), root_name, "root", root_dir, 0, std.Io.Dir.path.basename(root));
    try w.file_home.put(try std.Io.Dir.path.resolve(arena, &.{root}), root_name);
    try scopeFiles(&w);
    try sweepImports(&w);
    try linkNsrefs(&w);
    try w.attrs.flush();
    {
        const nf = try std.Io.Dir.cwd().createFile(io, nodes_out, .{});
        defer nf.close(io);
        var nbuf: [1 << 16]u8 = undefined;
        var nfw = nf.writer(io, &nbuf);
        try writeTreeOrder(arena, node_rows.written(), &nfw.interface);
        try nfw.interface.flush();
    }
    w.nodes = &failing_writer;
    w.attrs = &failing_writer;
    return w;
}

/// Write the node rows `rows` (header first, one row per line, path first) in tree order: every
/// node's subtree is one contiguous run of rows, the order `derive/index.zig` relies on. Children
/// keep the order they were emitted in, so only rows added after their parent's block closed move.
/// A row whose parent is not a node keeps its place at the end (CONNECTED reports it); a path
/// given twice is an error (each node is one row).
pub fn writeTreeOrder(arena: std.mem.Allocator, rows: []const u8, out: *std.Io.Writer) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, rows, '\n');
    while (it.next()) |ln| if (ln.len > 0) try lines.append(arena, ln);
    if (lines.items.len == 0) return;
    try out.print("{s}\n", .{lines.items[0]});
    const body = lines.items[1..];
    if (body.len == 0) return;

    const pathOf = struct {
        fn f(ln: []const u8) []const u8 {
            return ln[0 .. std.mem.findScalar(u8, ln, '\t') orelse ln.len];
        }
    }.f;
    var index = std.StringHashMap(usize).init(arena);
    for (body, 0..) |ln, i| {
        const gop = try index.getOrPut(pathOf(ln));
        if (gop.found_existing) return error.DuplicateNode;
        gop.value_ptr.* = i;
    }
    // children of each row, in emission order: first child + next sibling
    const none = std.math.maxInt(usize);
    const first = try arena.alloc(usize, body.len);
    const last = try arena.alloc(usize, body.len);
    const next = try arena.alloc(usize, body.len);
    @memset(first, none);
    @memset(next, none);
    var orphans: std.ArrayList(usize) = .empty;
    for (body, 0..) |ln, i| {
        if (i == 0) continue; // the root
        const par = index.get(text.parent(pathOf(ln))) orelse {
            try orphans.append(arena, i);
            continue;
        };
        if (first[par] == none) first[par] = i else next[last[par]] = i;
        last[par] = i;
    }
    // pre-order, iteratively (std nests deep)
    var stack: std.ArrayList(usize) = .empty;
    try stack.append(arena, 0);
    var written: usize = 0;
    var kids: std.ArrayList(usize) = .empty;
    while (stack.pop()) |i| {
        try out.print("{s}\n", .{body[i]});
        written += 1;
        // push the children last-first, so the first child is written next
        kids.clearRetainingCapacity();
        var c = first[i];
        while (c != none) : (c = next[c]) try kids.append(arena, c);
        var k = kids.items.len;
        while (k > 0) {
            k -= 1;
            try stack.append(arena, kids.items[k]);
        }
    }
    for (orphans.items) |i| {
        try out.print("{s}\n", .{body[i]});
        written += 1;
    }
    // a parent cycle cannot happen (a parent path is shorter than its child's), so all are written
    std.debug.assert(written == body.len);
}

/// Where a retired W's writers point: the files are closed, a write is a bug.
var failing_writer: std.Io.Writer = .failing;
