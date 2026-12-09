// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! docs.zig — regenerate the markdown docs from templates + live data (port of
//! `scripts/build_arch.nu`). Nothing is hand-authored: prose lives in `templates/*.tmpl.md`, every
//! number is an `@@TOKEN@@` injected from the datasets, and each output leads with a generated
//! banner. `--check` proves each doc rebuilds byte-identical.
const std = @import("std");
const stdio = @import("stdio.zig");
const argv = @import("args.zig");
const Ctx = @import("ctx.zig").Ctx;
const vars = @import("vars.zig");
const rel = @import("relation.zig");
const util = @import("util.zig");

const Page = struct { tmpl: []const u8, out: []const u8 };
const pages = [_]Page{
    .{ .tmpl = "templates/root.tmpl.md", .out = "README.md" },
    .{ .tmpl = "templates/plan.tmpl.md", .out = "PLAN.md" },
    .{ .tmpl = "templates/parse.tmpl.md", .out = "parse/README.md" },
    .{ .tmpl = "templates/reflect.tmpl.md", .out = "reflect/README.md" },
    .{ .tmpl = "templates/data.tmpl.md", .out = "data/README.md" },
    .{ .tmpl = "templates/extracted.tmpl.md", .out = "data/std/extracted/README.md" },
    .{ .tmpl = "templates/derived.tmpl.md", .out = "data/std/derived/README.md" },
};

const Sub = struct { key: []const u8, val: []const u8 };

/// The @@TOKEN@@ table under construction: `num` commafies (12,345), `raw` does not.
const Subs = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(Sub) = .empty,

    fn str(s: *Subs, key: []const u8, val: []const u8) !void {
        try s.list.append(s.a, .{ .key = key, .val = val });
    }
    fn num(s: *Subs, key: []const u8, n: usize) !void {
        try s.str(key, try commafy(s.a, n));
    }
    fn raw(s: *Subs, key: []const u8, n: usize) !void {
        try s.str(key, try s.a.print("{d}", .{n}));
    }
};

pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem docs [--check]
        \\
        \\  regenerate the markdown docs from templates/
        \\
        \\  --check      prove they regenerate unchanged; do not overwrite
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;

    var check = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) check = true else argv.reject(c, arg, usage);
    }
    const a = c.a;
    var ow = stdio.stdout().writerStreaming(c.io, try a.alloc(u8, 4096));
    const w = &ow.interface;
    defer w.flush() catch {}; // zsnag:ok — progress report only (datasets are written with `try`); a defer cannot return the error

    const subs = try computeSubs(c);

    var ok = true;
    for (pages) |p| {
        const tmpl = try std.Io.Dir.cwd().readFileAlloc(c.io, try vars.repoFile(c, p.tmpl), a, .unlimited);
        var md: []const u8 = tmpl;
        for (subs) |s| md = try util.replaceAll(a, md, s.key, s.val);
        const banner = try a.print("<!-- GENERATED from {s} by `zephem docs` — edit the template, not this file. -->\n", .{p.tmpl});
        const content = try std.mem.concat(a, u8, &.{ banner, md });

        if (std.mem.find(u8, content, "@@") != null) {
            try w.print("arch: ✗ unfilled @@TOKEN@@ remains in {s} — template/generator out of sync\n", .{p.out});
            try w.flush();
            std.process.exit(1);
        }

        const out_path = try vars.repoFile(c, p.out);
        if (check) {
            const existing = std.Io.Dir.cwd().readFileAlloc(c.io, out_path, a, .unlimited) catch {
                try w.print("arch: ✗ {s} missing — run without --check\n", .{p.out});
                try w.flush();
                std.process.exit(1);
            };
            if (std.mem.eql(u8, content, existing)) {
                try w.print("  ✓ {s}\n", .{p.out});
            } else {
                try w.print("  ✗ DRIFT {s}\n", .{p.out});
                ok = false;
            }
        } else {
            try util.writeFile(c.io, out_path, content);
            try w.print("  ✓ {s}\n", .{p.out});
        }
    }
    if (!ok) {
        try w.writeAll("arch: ✗ DRIFT — a doc no longer matches the data; rerun `zephem docs`\n");
        try w.flush();
        std.process.exit(1);
    }
    if (check) try w.writeAll("arch: ✓ every doc regenerates byte-identical from data/std + engine source\n") else try w.writeAll("arch: ✓ regenerated the markdown docs from data/std + engine source\n");
}

fn computeSubs(c: Ctx) ![]const Sub {
    const a = c.a;
    const dir = try vars.docsDataDir(c);
    const nodes = try load(c, dir, "extracted/nodes.tsv");
    const attrs = try load(c, dir, "extracted/attrs.tsv");
    const edges = try load(c, dir, "extracted/edges.tsv");
    const builtins = try load(c, dir, "extracted/builtins.tsv");
    const index = try load(c, dir, "derived/index.tsv");
    const canon = try load(c, dir, "derived/canon.tsv");
    const consensus = try load(c, dir, "derived/consensus.tsv");
    const status = try load(c, dir, "extracted/status.tsv");
    const poison = try load(c, dir, "extracted/poison.tsv");
    const doccov = try load(c, dir, "derived/doccov.tsv");
    const sigshape = try load(c, dir, "derived/sigshape.tsv");
    const callcard = try load(c, dir, "derived/callcard.tsv");
    const resolved = try load(c, dir, "extracted/resolved.tsv");

    const n = nodes.rows.len;
    const priv = nodes.count("vis", "priv");
    const files = nodes.count("kind", "ns");
    const fields = nodes.count("kind", "field") + nodes.count("kind", "tag");
    const maxdepth = maxInt(index, "depth");

    const a_doc = attrs.count("attr", "doc");
    const a_sig = attrs.count("attr", "sig");
    const a_val = attrs.count("attr", "value");
    const a_loc = attrs.count("attr", "loc");
    const a_ex = attrs.count("attr", "example");

    const e_local = edges.count("scope", "local");
    const e_cross = edges.count("scope", "cross");
    const e_prim = edges.count("scope", "primitive");
    const e_gen = edges.count("scope", "generic");
    const e_mod = edges.count("scope", "module");
    const e_inl = edges.count("scope", "inline");
    const e_unres = edges.count("scope", "unresolved");
    const e_res = e_local + e_cross + e_prim + e_gen;

    const dc_total = doccov.rows.len;
    const dc_doc = doccov.count("documented", "yes");
    const dc_pct = pct(dc_doc, dc_total);

    const cc_both = callcard.count("witness", "both");
    const cc_parser = callcard.count("witness", "parser-only");
    const cc_reflect = callcard.count("witness", "reflect-only");

    const con_ro = consensus.count("origin", "read-only");
    const con_run = consensus.count("origin", "run-only");
    const con_rr = consensus.count("origin", "read+run");

    const canon_families = try distinctCount(a, canon, "canon");
    // PINNED's first line is the version stamp (`zig X.Y.Z`); the second is the target triple.
    const pinned_raw = try std.Io.Dir.cwd().readFileAlloc(c.io, try util.join(a, dir, "PINNED"), a, .unlimited);
    const pinned = std.mem.trim(u8, std.mem.sliceTo(pinned_raw, '\n'), " \t\r");
    // PINNED's second line is `target <triple>`; @@TARGET@@ is its arch-os prefix (e.g. x86_64-linux).
    const pinned_target = blk: {
        const nl = std.mem.findScalar(u8, pinned_raw, '\n') orelse break :blk "";
        const line2 = std.mem.trim(u8, std.mem.sliceTo(pinned_raw[nl + 1 ..], '\n'), " \t\r");
        const after = if (std.mem.startsWith(u8, line2, "target ")) line2["target ".len..] else line2;
        break :blk std.mem.sliceTo(after, '.');
    };

    var s: Subs = .{ .a = a };

    try s.str("@@ZIG@@", pinned);
    try s.str("@@TARGET@@", pinned_target);
    try s.num("@@N_NODES@@", n);
    try s.num("@@N_PUB@@", n - priv);
    try s.num("@@N_PRIV@@", priv);
    try s.num("@@N_FILES@@", files);
    try s.raw("@@MAXDEPTH@@", maxdepth);
    try s.num("@@N_RESOLVED@@", resolved.rows.len);
    try s.num("@@N_RES_CONT@@", status.count("status", "resolved"));
    try s.num("@@N_POISON@@", poison.rows.len);
    try s.num("@@N_POISON_CONT@@", status.count("status", "poison"));
    try s.num("@@N_DECL_POISON@@", poison.rows.len - status.count("status", "poison"));
    try s.num("@@N_PARTIAL@@", status.count("status", "partial"));
    try s.num("@@N_PRIVATE@@", status.count("status", "private"));
    try s.num("@@N_SKIPPED@@", status.count("status", "skipped"));
    try s.num("@@N_INDEX@@", index.rows.len);
    try s.num("@@N_ATTRS@@", attrs.rows.len);
    try s.num("@@N_SIGS@@", a_sig);
    try s.num("@@N_DOCS@@", a_doc);
    try s.num("@@N_VALUES@@", a_val);
    try s.num("@@N_LOC@@", a_loc);
    try s.num("@@N_EXAMPLES@@", a_ex);
    try s.num("@@N_MOD@@", attrs.count("attr", "mod"));
    try s.num("@@N_ERRMEMBER@@", attrs.count("attr", "errmember"));
    try s.num("@@N_TYPES@@", attrs.count("attr", "type"));
    try s.num("@@N_WHEN@@", attrs.count("attr", "when"));
    try s.num("@@N_FIELDS@@", fields);
    try s.num("@@N_EDGES@@", edges.rows.len);
    try s.num("@@N_BUILTINS@@", builtins.rows.len);
    try s.num("@@N_BUILTINS_UNDOC@@", builtins.count("sig", ""));
    try s.num("@@N_BUILTINS_DOC@@", builtins.rows.len - builtins.count("sig", ""));
    try s.num("@@N_BUILTINS_EX@@", builtins.rows.len - builtins.count("example", ""));
    try s.num("@@N_HASTYPE@@", edges.count("type", "has_type"));
    try s.num("@@N_ALIASEDGE@@", edges.count("type", "alias"));
    try s.num("@@N_ERRSET@@", edges.count("type", "error_set"));
    try s.num("@@N_IMPORTS@@", edges.count("type", "imports"));
    try s.num("@@N_DELEGATES@@", edges.count("type", "delegates"));
    try s.num("@@N_INSTANTIATES@@", edges.count("type", "instantiates"));
    try s.num("@@E_LOCAL@@", e_local);
    try s.num("@@E_CROSS@@", e_cross);
    try s.num("@@E_PRIM@@", e_prim);
    try s.num("@@E_MODULE@@", e_mod);
    try s.num("@@E_GENERIC@@", e_gen);
    try s.num("@@E_INLINE@@", e_inl);
    try s.num("@@E_UNRES@@", e_unres);
    try s.num("@@E_RESOLVED@@", e_res);
    try s.raw("@@E_RESOLVED_PCT@@", pct(e_res, e_res + e_unres));
    try s.num("@@N_FN@@", nodes.count("kind", "fn"));
    try s.num("@@N_NSREF@@", nodes.count("kind", "nsref"));
    try s.raw("@@N_NODES_RAW@@", n);
    try s.raw("@@N_PRIV_RAW@@", priv);
    try s.raw("@@N_INDEX_RAW@@", index.rows.len);
    try s.raw("@@N_ATTRS_RAW@@", attrs.rows.len);
    try s.raw("@@N_EDGES_RAW@@", edges.rows.len);
    try s.raw("@@E_RESOLVED_RAW@@", e_res);
    try s.raw("@@E_UNRES_RAW@@", e_unres);
    try s.raw("@@A_DOC_RAW@@", a_doc);
    try s.raw("@@A_SIG_RAW@@", a_sig);
    try s.raw("@@A_VAL_RAW@@", a_val);
    try s.raw("@@A_EX_RAW@@", a_ex);
    try s.str("@@CRYPTO_LINE@@", try lookupCell(a, index, "path", "std.crypto", "line"));
    try s.str("@@CRYPTO_SPAN@@", try lookupCell(a, index, "path", "std.crypto", "span"));
    try s.num("@@N_CANON@@", canon.rows.len);
    try s.num("@@CANON_FAMILIES@@", canon_families);
    try s.num("@@N_CONSENSUS@@", consensus.rows.len);
    try s.num("@@CON_RR@@", con_rr);
    try s.num("@@CON_RUNONLY@@", con_run);
    try s.num("@@CON_READONLY@@", con_ro);
    try s.num("@@DOC_DOCUMENTED@@", dc_doc);
    try s.num("@@DOC_UNDOC@@", dc_total - dc_doc);
    try s.raw("@@DOC_PCT@@", dc_pct);
    try s.raw("@@DOC_UNDOC_PCT@@", 100 - dc_pct);
    try s.num("@@N_SIGSHAPE@@", sigshape.rows.len);
    try s.num("@@SIG_METHODS@@", sigshape.count("first_param", "self"));
    try s.num("@@SIG_IO@@", sigshape.count("io", "yes"));
    try s.num("@@SIG_GENERIC@@", sigshape.count("generic", "yes"));
    try s.num("@@N_CALLCARD@@", callcard.rows.len);
    try s.num("@@CC_BOTH@@", cc_both);
    try s.num("@@CC_PARSER@@", cc_parser);
    try s.num("@@CC_REFLECT@@", cc_reflect);
    return s.list.toOwnedSlice(a);
}

// ── stat helpers ─────────────────────────────────────────────────────────────

fn maxInt(t: rel.Table, col: []const u8) usize {
    const ci = t.col(col);
    var m: usize = 0;
    for (t.rows) |r| {
        const v = std.fmt.parseInt(usize, r[ci], 10) catch 0;
        if (v > m) m = v;
    }
    return m;
}

fn distinctCount(a: std.mem.Allocator, t: rel.Table, col: []const u8) !usize {
    const ci = t.col(col);
    var set = std.StringHashMap(void).init(a);
    defer set.deinit();
    for (t.rows) |r| try set.put(r[ci], {});
    return set.count();
}

fn lookupCell(a: std.mem.Allocator, t: rel.Table, key_col: []const u8, key: []const u8, want_col: []const u8) ![]const u8 {
    const ki = t.col(key_col);
    const wi = t.col(want_col);
    for (t.rows) |r| {
        if (std.mem.eql(u8, r[ki], key)) return try a.dupe(u8, r[wi]);
    }
    return "";
}

/// round(num*100/den) as an integer percentage (half away from zero, matching Nushell math round).
fn pct(num: usize, den: usize) usize {
    if (den == 0) return 0;
    const v = @as(f64, @floatFromInt(num)) * 100.0 / @as(f64, @floatFromInt(den));
    return @round(v);
}

/// 12345 → "12,345".
fn commafy(a: std.mem.Allocator, n: usize) ![]const u8 {
    var tmp: [32]u8 = undefined;
    const digits = try std.mem.print(&tmp, "{d}", .{n});
    const ncommas = (digits.len - 1) / 3;
    const out = try a.alloc(u8, digits.len + ncommas);
    var oi: usize = 0;
    for (digits, 0..) |d, i| {
        const rem = digits.len - i; // digits remaining including this one
        out[oi] = d;
        oi += 1;
        if (rem > 1 and rem % 3 == 1) {
            out[oi] = ',';
            oi += 1;
        }
    }
    return out[0..oi];
}

fn load(c: Ctx, dir: []const u8, rel_path: []const u8) !rel.Table {
    return rel.load(c.a, c.io, try std.Io.Dir.path.join(c.a, &.{ dir, rel_path }));
}
