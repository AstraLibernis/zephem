// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! diff/report.zig — the report for a reader porting code, and the one-row-per-finding TSV.
const std = @import("std");
const model = @import("model.zig");
const analyses = @import("analyses.zig");
const Decl = model.Decl;
const Builtin = model.Builtin;
const Resolved = model.Resolved;
const Alias = model.Alias;
const Side = model.Side;
const What = model.What;
const Change = model.Change;
const SigChange = model.SigChange;
const DocChange = model.DocChange;
const Move = model.Move;
const Deprecation = model.Deprecation;
const TagSet = model.TagSet;
const BuiltinChange = model.BuiltinChange;
const ValueChange = model.ValueChange;
const AliasChange = model.AliasChange;
const VariantChange = model.VariantChange;
const TagMembers = model.TagMembers;
const Result = model.Result;
const lessThan = model.lessThan;
const optEql = model.optEql;
const isPub = model.isPub;
const isTag = model.isTag;
const under = analyses.under;
const module = analyses.module;
const Tally = analyses.Tally;
const tallies = analyses.tallies;
const variantOf = analyses.variantOf;

pub const Options = struct {
    /// Restrict to paths under this prefix (`std.mem`).
    prefix: ?[]const u8 = null,
    /// Show only this kind of declaration change (the other sections are still printed).
    only: ?What = null,
    /// Rows per section before the list is cut with a "… N more" line (0 = no cut).
    limit: usize = 40,
    /// One TSV row per change instead of the report.
    tsv: bool = false,
};

fn inScope(path: []const u8, o: Options) bool {
    if (o.prefix) |p| return under(path, p);
    return true;
}

fn keep(ch: Change, o: Options) bool {
    if (o.only) |w| if (ch.what != w) return false;
    return inScope(ch.path, o);
}

fn sigOr(d: ?Decl) []const u8 {
    if (d) |x| return x.sig orelse "";
    return "";
}

fn kindOr(d: ?Decl) []const u8 {
    return if (d) |x| x.kind else "";
}

/// Write the report (or the TSV) for `r` filtered by `o`.
pub fn report(a: std.mem.Allocator, w: *std.Io.Writer, old_name: []const u8, new_name: []const u8, r: Result, o: Options) !void {
    var kept: std.ArrayList(Change) = .empty;
    for (r.changes) |ch| if (keep(ch, o)) try kept.append(a, ch);

    if (o.tsv) return tsv(w, r, kept.items, o);

    var n_added: usize = 0;
    var n_removed: usize = 0;
    var n_changed: usize = 0;
    var n_tags: usize = 0;
    var n_hidden: usize = 0;
    for (kept.items) |ch| {
        switch (ch.what) {
            .added => n_added += 1,
            .removed => n_removed += 1,
            .changed => {
                n_changed += 1;
                if (isPub(ch.old.?) and !isPub(ch.new.?)) n_hidden += 1;
            },
        }
        const d = (ch.old orelse ch.new).?;
        if (ch.what != .changed and isTag(d)) n_tags += 1;
    }
    var n_moves: usize = 0;
    for (r.moves) |m| if (inScope(m.from, o) or inScope(m.to, o)) {
        n_moves += 1;
    };
    try w.print("# zephem diff {s} → {s}", .{ old_name, new_name });
    if (o.prefix) |p| try w.print("  (under {s})", .{p});
    try w.print("\n\n{d} removed · {d} changed · {d} added  (public declarations", .{ n_removed, n_changed, n_added });
    if (n_tags > 0) try w.print("; {d} of them enum tags, summarised per enum", .{n_tags});
    if (n_moves > 0) try w.print("; {d} moves inferred", .{n_moves});
    if (n_hidden > 0) try w.print("; {d} went private — a removal in practice", .{n_hidden});
    try w.writeAll(")\n");
    {
        var by_class: [@typeInfo(SigChange).@"enum".field_names.len]usize = @splat(0);
        var any = false;
        for (kept.items) |ch| if (ch.sig_change) |sc| {
            by_class[@backingInt(sc)] += 1;
            any = true;
        };
        if (any) {
            try w.writeAll("signature changes by failure mode:");
            inline for (@typeInfo(SigChange).@"enum".field_names, 0..) |name, idx| {
                if (by_class[idx] > 0) try w.print(" {d} {s} ·", .{ by_class[idx], name });
            }
            try w.writeAll("  (order = compiles and is wrong)\n");
        }
    }
    if (kept.items.len == 0 and r.builtins.len == 0 and r.values.len == 0 and r.docs.len == 0 and r.aliases.len == 0 and r.variants.len == 0) return;

    // Where it moved.
    if (kept.items.len > 0) {
        const ts = try tallies(a, kept.items);
        try w.writeAll("\n## by module\n\n| module | removed | changed | added |\n|---|---:|---:|---:|\n");
        var shown: usize = 0;
        for (ts) |t| {
            if (o.limit != 0 and shown == o.limit) {
                try w.print("| … {d} more modules | | | |\n", .{ts.len - shown});
                break;
            }
            try w.print("| {s} | {d} | {d} | {d} |\n", .{ t.module, t.removed, t.changed, t.added });
            shown += 1;
        }
    }

    // Moves (inferred) come before the removed list, so the reader sees "went here" first.
    try scoped(Move, w, r.moves, o, "\n## moved — INFERRED: unique name + kind, backed by the signature or by the parents moving together ({d})\n\n", "", struct {
        fn in(m: Move, opt: Options) bool {
            return inScope(m.from, opt) or inScope(m.to, opt);
        }
        fn write(out: *std.Io.Writer, m: Move) !void {
            try out.print("- `{s}` → `{s}`  ({s}; by {t})\n", .{ m.from, m.to, m.decl.kind, m.support });
        }
    });

    try section(w, kept.items, r.moved, .removed, "removed — these break code that used them (moves and enum tags listed in their own sections)", o.limit);

    try scoped(TagSet, w, r.tag_sets, o, "\n## enum tag sets ({d} enums)\n\n", " enums", struct {
        fn in(t: TagSet, opt: Options) bool {
            return inScope(t.@"enum", opt);
        }
        fn write(out: *std.Io.Writer, t: TagSet) !void {
            try out.print("- `{s}`:", .{t.@"enum"});
            for (t.removed) |n| try out.print(" -{s}", .{n});
            for (t.added) |n| try out.print(" +{s}", .{n});
            try out.writeAll("\n");
        }
    });

    try section(w, kept.items, r.moved, .changed, "changed — kind, visibility or signature", o.limit);

    try scoped(Deprecation, w, r.deprecations, o, "\n## deprecations ({d})\n\n", "", struct {
        fn in(d: Deprecation, opt: Options) bool {
            return inScope(d.path, opt);
        }
        fn write(out: *std.Io.Writer, d: Deprecation) !void {
            const label: []const u8 = switch (d.state) {
                .newly => "newly deprecated",
                .lifted => "no longer deprecated",
                .removed => "deprecated, now removed",
            };
            try out.print("- `{s}`  {s}: {s}\n", .{ d.path, label, firstLine(d.doc) });
        }
    });

    if (r.builtins.len > 0 and o.prefix == null) {
        try w.print("\n## builtins ({d})\n\n", .{r.builtins.len});
        for (r.builtins) |b| switch (b.state) {
            .added => try w.print("- `{s}`  added  {s}\n", .{ b.name, b.new.?.sig }),
            .removed => try w.print("- `{s}`  removed  {s}\n", .{ b.name, b.old.?.sig }),
            .changed => try w.print("- `{s}`\n    - was: {s}\n    - now: {s}\n", .{ b.name, b.old.?.sig, b.new.?.sig }),
            .doc => try w.print("- `{s}`  same signature, langref text changed — read it\n", .{b.name}),
        };
    }

    try scoped(ValueChange, w, r.values, o, "\n## resolved values changed ({d})\n\n", "", struct {
        fn in(v: ValueChange, opt: Options) bool {
            return inScope(v.path, opt);
        }
        fn write(out: *std.Io.Writer, v: ValueChange) !void {
            try out.print("- `{s}`  {s} → {s}\n", .{ v.path, v.old, v.new });
        }
    });

    try scoped(AliasChange, w, r.aliases, o, "\n## aliases and delegations changed — member lookups follow these ({d})\n\n", "", struct {
        fn in(al: AliasChange, opt: Options) bool {
            return inScope(al.path, opt);
        }
        fn write(out: *std.Io.Writer, al: AliasChange) !void {
            switch (al.state) {
                .retargeted => try out.print("- `{s}`  {s} `{s}` → {s} `{s}`{s}\n", .{ al.path, al.old.?.edge, al.old.?.target, al.new.?.edge, al.new.?.target, if (al.target_moved) "  (the target moved — inferred)" else "" }),
                .gained => try out.print("- `{s}`  now {s} `{s}`\n", .{ al.path, al.new.?.edge, al.new.?.target }),
                .lost => try out.print("- `{s}`  no longer {s} `{s}`\n", .{ al.path, al.old.?.edge, al.old.?.target }),
            }
        }
    });

    try scoped(VariantChange, w, r.variants, o, "\n## platform variants — the arms of per-platform consts, compared per tag ({d})\n\n", "", struct {
        fn in(v: VariantChange, opt: Options) bool {
            return inScope(v.path, opt);
        }
        fn write(out: *std.Io.Writer, v: VariantChange) !void {
            try out.print("- `{s}`", .{v.path});
            if (!std.mem.eql(u8, v.path, v.old_path)) try out.print(" (was `{s}`, moved — inferred)", .{v.old_path});
            try out.writeAll(":");
            for (v.tags_added) |t| try out.print(" +{s}", .{t});
            for (v.tags_removed) |t| try out.print(" -{s}", .{t});
            for (v.members) |m| try out.print(" · [{s}] +{d} -{d}", .{ m.tag, m.added, m.removed });
            try out.writeAll("\n");
        }
    });

    {
        var count: usize = 0;
        var hints: usize = 0;
        for (r.docs) |d| if (inScope(d.path, o)) {
            count += 1;
            if (d.hint) hints += 1;
        };
        if (count > 0) {
            try w.print("\n## docs changed, declaration unchanged ({d}; {d} say \"no longer\" / \"now\" — read those)\n\n", .{ count, hints });
            var shown: usize = 0;
            for (r.docs) |d| {
                if (!inScope(d.path, o) or !d.hint) continue;
                if (o.limit != 0 and shown == o.limit) {
                    try w.print("… {d} more flagged\n", .{hints - shown});
                    break;
                }
                shown += 1;
                try w.print("- `{s}`\n    - was: {s}\n    - now: {s}\n", .{ d.path, firstLine(d.old), firstLine(d.new) });
            }
            if (count > hints) try w.print("- … and {d} with reworded docs and no such phrase (listed in --tsv as doc_changed)\n", .{count - hints});
        }
    }

    try section(w, kept.items, r.moved, .added, "added (moves and enum tags listed in their own sections)", o.limit);
}

fn firstLine(s: []const u8) []const u8 {
    return if (std.mem.find(u8, s, "\n")) |i| s[0..i] else s;
}

fn listed(ch: Change, moved: std.StringHashMapUnmanaged(void)) bool {
    const d = (ch.old orelse ch.new).?;
    if (ch.what != .changed and isTag(d)) return false;
    if (moved.contains(ch.path)) return false;
    return true;
}

fn section(w: *std.Io.Writer, changes: []const Change, moved: std.StringHashMapUnmanaged(void), what: What, title: []const u8, limit: usize) !void {
    var total: usize = 0;
    for (changes) |ch| if (ch.what == what and listed(ch, moved)) {
        total += 1;
    };
    if (total == 0) return;
    try w.print("\n## {s} ({d})\n\n", .{ title, total });
    var shown: usize = 0;
    for (changes) |ch| {
        if (ch.what != what or !listed(ch, moved)) continue;
        if (limit != 0 and shown == limit) {
            try w.print("… {d} more (raise --limit, narrow with --module, or use --tsv)\n", .{total - shown});
            return;
        }
        shown += 1;
        switch (what) {
            .removed => try w.print("- `{s}`  ({s}){s}{s}\n", .{ ch.path, ch.old.?.kind, if (ch.old.?.sig != null) "  " else "", sigOr(ch.old) }),
            .added => try w.print("- `{s}`  ({s}){s}{s}\n", .{ ch.path, ch.new.?.kind, if (ch.new.?.sig != null) "  " else "", sigOr(ch.new) }),
            .changed => {
                const o = ch.old.?;
                const n = ch.new.?;
                try w.print("- `{s}`", .{ch.path});
                if (!std.mem.eql(u8, o.kind, n.kind)) try w.print("  kind {s} → {s}", .{ o.kind, n.kind });
                if (!std.mem.eql(u8, o.vis, n.vis)) try w.print("  {s} → {s}", .{ o.vis, n.vis });
                try w.writeAll("\n");
                if (!optEql(o.sig, n.sig)) {
                    if (ch.sig_change) |sc| try w.print("    - signature: {t}{s}\n", .{ sc, if (sc == .order) " — same types, different order: compiles and is wrong" else "" });
                    try w.print("    - was: {s}\n    - now: {s}\n", .{ sigOr(ch.old), sigOr(ch.new) });
                }
            },
        }
    }
}

/// One row per finding. Columns are stable and only ever appended to:
/// change · provenance · path · kind_old · kind_new · old · new · detail
/// (`detail` = the signature failure mode for changed rows, `hint` for flagged doc rows,
/// `target_moved` for an alias retarget that follows an inferred move, the tag for a
/// `variant_members` row, whose old / new are `-removed` / `+added` members; alias rows put the edge
/// type in kind_old / kind_new and the targets in old / new)
fn tsv(w: *std.Io.Writer, r: Result, kept: []const Change, o: Options) !void {
    try w.writeAll("change\tprovenance\tpath\tkind_old\tkind_new\told\tnew\tdetail\n");
    for (kept) |ch| {
        try w.print("{t}\textracted\t{s}\t{s}\t{s}\t{s}\t{s}\t", .{ ch.what, ch.path, kindOr(ch.old), kindOr(ch.new), sigOr(ch.old), sigOr(ch.new) });
        if (ch.sig_change) |sc| try w.print("{t}", .{sc});
        try w.writeAll("\n");
    }
    for (r.docs) |d| {
        if (!inScope(d.path, o)) continue;
        try w.print("doc_changed\textracted\t{s}\t\t\t{s}\t{s}\t{s}\n", .{ d.path, firstLine(d.old), firstLine(d.new), if (d.hint) "hint" else "" });
    }
    for (r.moves) |m| {
        if (!(inScope(m.from, o) or inScope(m.to, o))) continue;
        try w.print("moved\tinferred\t{s}\t{s}\t{s}\t{s}\t{s}\t{t}\n", .{ m.from, m.decl.kind, m.decl.kind, m.from, m.to, m.support });
    }
    for (r.deprecations) |d| {
        if (!inScope(d.path, o)) continue;
        const tag: []const u8 = switch (d.state) {
            .newly => "deprecated",
            .lifted => "undeprecated",
            .removed => "deprecated_removed",
        };
        try w.print("{s}\textracted\t{s}\t\t\t\t{s}\t\n", .{ tag, d.path, firstLine(d.doc) });
    }
    if (o.prefix == null) for (r.builtins) |b| {
        const tag: []const u8 = switch (b.state) {
            .added => "builtin_added",
            .removed => "builtin_removed",
            .changed => "builtin_changed",
            .doc => "builtin_doc_changed",
        };
        try w.print("{s}\textracted\t{s}\tbuiltin\tbuiltin\t{s}\t{s}\t\n", .{ tag, b.name, if (b.old) |x| x.sig else "", if (b.new) |x| x.sig else "" });
    };
    for (r.values) |v| {
        if (!(inScope(v.path, o))) continue;
        try w.print("value_changed\textracted\t{s}\t{s}\t{s}\t{s}\t{s}\t\n", .{ v.path, v.kind, v.kind, v.old, v.new });
    }
    for (r.aliases) |al| {
        if (!(inScope(al.path, o))) continue;
        try w.print("alias_{t}\textracted\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{
            al.state,                                    al.path,
            if (al.old) |x| x.edge else "",              if (al.new) |x| x.edge else "",
            if (al.old) |x| x.target else "",            if (al.new) |x| x.target else "",
            if (al.target_moved) "target_moved" else "",
        });
    }
    for (r.variants) |v| {
        if (!(inScope(v.path, o))) continue;
        const prov: []const u8 = if (std.mem.eql(u8, v.path, v.old_path)) "extracted" else "inferred";
        for (v.tags_added) |t| try w.print("variant_tag_added\t{s}\t{s}\t\t\t\t{s}\t\n", .{ prov, v.path, t });
        for (v.tags_removed) |t| try w.print("variant_tag_removed\t{s}\t{s}\t\t\t{s}\t\t\n", .{ prov, v.path, t });
        for (v.members) |m| try w.print("variant_members\t{s}\t{s}\t\t\t-{d}\t+{d}\t{s}\n", .{ prov, v.path, m.removed, m.added, m.tag });
    }
}

// ---------------------------------------------------------------- command ----------

/// One report list: the items `Row.in` keeps, under `header` (formatted with their count), cut
/// after `o.limit` rows with "… N more<more>"; nothing at all when none is kept.
fn scoped(comptime T: type, w: *std.Io.Writer, items: []const T, o: Options, comptime header: []const u8, more: []const u8, comptime Row: type) !void {
    var count: usize = 0;
    for (items) |x| if (Row.in(x, o)) {
        count += 1;
    };
    if (count == 0) return;
    try w.print(header, .{count});
    var shown: usize = 0;
    for (items) |x| {
        if (!Row.in(x, o)) continue;
        if (o.limit != 0 and shown == o.limit) {
            try w.print("… {d} more{s}\n", .{ count - shown, more });
            break;
        }
        shown += 1;
        try Row.write(w, x);
    }
}
