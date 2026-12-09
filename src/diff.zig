// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! diff.zig — `zephem diff <old> <new>`: what changed in std between two frozen maps
//! (`data/versions/<zig-version>/`, see snapshot.zig; `live` names `data/std/`).
//!
//! The comparison is over the datasets alone, so it needs no compiler and no oracle. The
//! items it reports are the rows of docs/release-diff.md:
//!
//! - **extracted** facts: a declaration **added** (path only in the new map), **removed** (only
//!   in the old), **changed** (both, with a different kind, visibility or signature);
//!   **deprecated** states (the doc gains or loses the `Deprecated` marker lookup.zig uses, or a
//!   deprecated declaration is gone); **enum tag sets** summarised per enum instead of as one
//!   removal and one addition per tag; **builtins** added, removed or re-signed
//!   (`builtins.tsv`); **resolved values** that changed (`resolved.tsv`: a const_int or
//!   const_bool with a different value); **signature changes classified by how they fail**
//!   (arity, parameter order with the same types, types, return type, error set, names only);
//!   **doc-only changes** (same declaration, different prose), flagged when the new text says
//!   "no longer" or "now" — the one signal for a semantics change; **alias / delegation
//!   targets** (`edges.tsv`): a declaration on both sides whose alias or delegation now points
//!   elsewhere, or that became or stopped being one.
//! - a **curated** note per version (`data/versions/<v>/LANGUAGE.md`, from the release notes,
//!   hand-written): language changes the map cannot see. Appended to the report, labelled.
//! - one **inferred** item, always labelled: **moved** — a removed and an added declaration
//!   with the same name, kind and signature, when that match is unique on both sides.
//!
//! Public declarations only by default: a private rename is nobody's break. The report is
//! for a reader porting code (removed first, then what moved where); `--tsv` is one row per
//! change with a provenance column, for tools.
const std = @import("std");
const stdio = @import("stdio.zig");
const argv = @import("args.zig");
const Ctx = @import("ctx.zig").Ctx;
const rel = @import("relation.zig");
const snapshot = @import("snapshot.zig");
const util = @import("util.zig");
const sigmod = @import("sig.zig");

const model = @import("diff/model.zig");
const signature = @import("diff/signature.zig");
const load = @import("diff/load.zig");
const analyses = @import("diff/analyses.zig");
const report_mod = @import("diff/report.zig");

// The public names, as before the split (the tests reach them through `lib.diff`).
pub const Decl = model.Decl;
pub const Builtin = model.Builtin;
pub const Resolved = model.Resolved;
pub const Alias = model.Alias;
pub const Side = model.Side;
pub const What = model.What;
pub const Change = model.Change;
pub const SigChange = model.SigChange;
pub const DocChange = model.DocChange;
pub const Move = model.Move;
pub const Deprecation = model.Deprecation;
pub const TagSet = model.TagSet;
pub const BuiltinChange = model.BuiltinChange;
pub const ValueChange = model.ValueChange;
pub const AliasChange = model.AliasChange;
pub const VariantChange = model.VariantChange;
pub const TagMembers = model.TagMembers;
pub const Result = model.Result;
pub const normalizeSig = signature.normalizeSig;
pub const SigShape = signature.SigShape;
pub const parseSig = signature.parseSig;
pub const classify = signature.classify;
pub const loadSideBytes = load.loadSideBytes;
pub const loadExtrasBytes = load.loadExtrasBytes;
pub const loadAliasesBytes = load.loadAliasesBytes;
pub const loadSide = load.loadSide;
pub const compute = analyses.compute;
pub const moves = analyses.moves;
pub const deprecations = analyses.deprecations;
pub const tagSets = analyses.tagSets;
pub const builtinChanges = analyses.builtinChanges;
pub const valueChanges = analyses.valueChanges;
pub const docChanges = analyses.docChanges;
pub const aliasChanges = analyses.aliasChanges;
pub const Variant = analyses.Variant;
pub const variantOf = analyses.variantOf;
pub const variantChanges = analyses.variantChanges;
pub const analyze = analyses.analyze;
pub const module = analyses.module;
pub const under = analyses.under;
pub const Tally = analyses.Tally;
pub const tallies = analyses.tallies;
pub const Options = report_mod.Options;
pub const report = report_mod.report;


pub fn run(c: Ctx, args: []const []const u8) !void {
    const usage =
        \\usage: zephem diff <old> <new> [--module <prefix>] [--only added|removed|changed]
        \\                   [--private] [--limit N] [--tsv]
        \\
        \\  compare two frozen maps: a Zig version under data/versions/ (0.16.0), or `live`
        \\  for data/std/. Public declarations by default. Reports removed / changed / added
        \\  declarations, moves (inferred), enum tag sets, deprecations, builtins, resolved
        \\  values and alias / delegation targets — see docs/release-diff.md.
        \\  --module P   only paths under P (std.mem, std.Io.Dir, …)
        \\  --only W     one kind of declaration change in the lists
        \\  --private    include private declarations
        \\  --limit N    rows per section (default 40; 0 = all)
        \\  --tsv        one row per finding: change · provenance · path · kind_old · kind_new · old · new · detail
        \\
    ;
    if (try argv.helpRequested(c, args, usage)) return;

    var names: [2]?[]const u8 = .{ null, null };
    var o: Options = .{};
    var include_private = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--module")) {
            o.prefix = argv.value(c, args, &i, "--module", usage);
        } else if (std.mem.eql(u8, arg, "--only")) {
            const v = argv.value(c, args, &i, "--only", usage);
            o.only = std.meta.stringToEnum(What, v) orelse argv.reject(c, v, usage);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            o.limit = argv.intValue(c, usize, args, &i, "--limit", usage);
        } else if (std.mem.eql(u8, arg, "--private")) {
            include_private = true;
        } else if (std.mem.eql(u8, arg, "--tsv")) {
            o.tsv = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            argv.reject(c, arg, usage);
        } else if (names[0] == null) {
            names[0] = arg;
        } else if (names[1] == null) {
            names[1] = arg;
        } else argv.reject(c, arg, usage);
    }
    const old_name = names[0] orelse argv.reject(c, "<old>", usage);
    const new_name = names[1] orelse argv.reject(c, "<new>", usage);

    var ow = stdio.stdout().writerStreaming(c.io, try c.a.alloc(u8, 1 << 16));
    const w = &ow.interface;
    defer w.flush() catch {}; // zsnag:ok — report only; a defer cannot return the error

    const old_dir = try snapshot.versionDir(c, old_name);
    const new_dir = try snapshot.versionDir(c, new_name);
    const old = loadSide(c, old_dir) catch {
        try argv.diag(c, "zephem diff: no map at {s} (versions: data/versions/<zig-version>, or `live`)\n", .{old_dir});
        std.process.exit(3);
    };
    const new = loadSide(c, new_dir) catch {
        try argv.diag(c, "zephem diff: no map at {s} (versions: data/versions/<zig-version>, or `live`)\n", .{new_dir});
        std.process.exit(3);
    };
    const result = try analyze(c.a, old, new, include_private);
    try report(c.a, w, old_name, new_name, result, o);

    // Curated, not extracted: language changes the map cannot see, written by hand from the
    // release notes and kept beside the version folder. Labelled so in the report; never in TSV.
    if (!o.tsv) {
        const note_path = try util.join(c.a, new_dir, "LANGUAGE.md");
        if (std.Io.Dir.cwd().readFileAlloc(c.io, note_path, c.a, .unlimited)) |note| {
            try w.print("\n## language changes — CURATED from the release notes, not extracted ({s})\n\n", .{note_path});
            try w.writeAll(note);
            if (note.len > 0 and note[note.len - 1] != '\n') try w.writeAll("\n");
        } else |_| {}
    }
}
