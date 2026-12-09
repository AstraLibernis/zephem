// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! diff/analyses.zig — every comparison between two sides: added / removed / changed, inferred
//! moves, deprecations, enum tag sets, builtins, resolved values, doc-only changes, alias targets,
//! per-platform arms; and the per-module tallies.
const std = @import("std");
const util = @import("../util.zig");
const model = @import("model.zig");
const sortBy = model.sortBy;
const signature = @import("signature.zig");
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
const sigEqlNormalized = signature.sigEqlNormalized;
const classify = signature.classify;

/// Every added / removed / changed declaration, sorted by path. With `include_private` false
/// a declaration counts only while it is public on the side(s) it exists on. Inside a `[…]`
/// variant (an arm of a const chosen per platform) a path on one side only is not listed here:
/// arms are compared per tag in `variantChanges`, because adding one tag to a prong relabels the
/// whole arm.
pub fn compute(a: std.mem.Allocator, old: Side, new: Side, include_private: bool) ![]const Change {
    var out: std.ArrayList(Change) = .empty;
    for (old.paths) |p| {
        const o = old.decls.get(p).?;
        if (new.decls.get(p)) |n| {
            if (!include_private and !isPub(o) and !isPub(n)) continue;
            const same_sig = sigEqlNormalized(a, o.sig, n.sig);
            const same = std.mem.eql(u8, o.kind, n.kind) and std.mem.eql(u8, o.vis, n.vis) and same_sig;
            if (!same) {
                const sc: ?SigChange = if (same_sig) null else if (o.sig != null and n.sig != null) classify(a, o.sig.?, n.sig.?) else if (o.sig != null) .sig_dropped else .sig_gained;
                try out.append(a, .{ .what = .changed, .path = p, .old = o, .new = n, .sig_change = sc });
            }
        } else {
            if (!include_private and !isPub(o)) continue;
            if (variantOf(p) != null) continue;
            try out.append(a, .{ .what = .removed, .path = p, .old = o, .new = null });
        }
    }
    for (new.paths) |p| {
        if (old.decls.contains(p) or variantOf(p) != null) continue;
        const n = new.decls.get(p).?;
        if (!include_private and !isPub(n)) continue;
        try out.append(a, .{ .what = .added, .path = p, .old = null, .new = n });
    }
    sortBy(Change, out.items, "path");
    return out.items;
}

/// Moves (INFERRED): a removed and an added declaration with the same name, kind and
/// signature, where that key matches exactly one removed and exactly one added declaration.
/// Enum tags are excluded (they are summarised per enum).
///
/// A declaration without a signature (a field, a container, a const) has only its name and
/// kind to pair on, and a unique name is not enough: an audit of the 0.16 → 0.17 run found
/// ~3% coincidences (`Fuzz.CoverageMap.mapped_memory` → `MachOFile.DsymFile.mapped_memory`).
/// So a sig-less candidate is accepted only with **support**, any of:
/// - its parent is itself an accepted move to the new parent (downward);
/// - at least two of its own children are accepted moves into the new path (upward);
/// - at least two candidates move between the same two parents;
/// - the two parents share at least two members by (name, kind) among what one lost and the
///   other gained — members whose names are too common to be candidates themselves still
///   count here (a `Struct` whose `layout`, `fields`, `decls` all reappear under the new parent);
///   the candidate itself is not counted.
/// Two coincidences between the same pair of containers are unlikely; one is not. Computed to a
/// fixpoint so a moved container vouches for its members and vice versa. The second audit of
/// 0.16 → 0.17 found 12 true moves lost to the parent-only rule; the last two clauses recover them.
pub fn moves(a: std.mem.Allocator, changes: []const Change) ![]const Move {
    const Key = struct {
        fn of(al: std.mem.Allocator, d: Decl) ![]const u8 {
            return al.print("{s}\x00{s}\x00{s}", .{ d.name, d.kind, d.sig orelse "" });
        }
    };
    // key → index of the one change with it, or `ambiguous`.
    const ambiguous = std.math.maxInt(usize);
    var removed: std.StringHashMapUnmanaged(usize) = .empty;
    var added: std.StringHashMapUnmanaged(usize) = .empty;
    for (changes, 0..) |ch, i| {
        const d = ch.oneSided() orelse continue;
        if (isTag(d)) continue;
        const map = if (ch.what == .removed) &removed else &added;
        const gop = try map.getOrPut(a, try Key.of(a, d));
        gop.value_ptr.* = if (gop.found_existing) ambiguous else i;
    }
    // Candidates: unique on both sides.
    var cands: std.ArrayList(Move) = .empty;
    for (changes) |ch| {
        if (ch.what != .removed) continue;
        const d = ch.old.?;
        if (isTag(d)) continue;
        const key = try Key.of(a, d);
        const ri = removed.get(key).?;
        if (ri == ambiguous) continue;
        const ai = added.get(key) orelse continue;
        if (ai == ambiguous) continue;
        try cands.append(a, .{ .from = ch.path, .to = changes[ai].path, .decl = d, .support = if (d.sig != null) .signature else .parents });
    }
    // Signature-backed candidates stand on their own. Sig-less ones need support.
    const accepted = try a.alloc(bool, cands.items.len);
    @memset(accepted, false);
    var pair_count: std.StringHashMapUnmanaged(usize) = .empty; // "fromParent\x00toParent" → candidates
    for (cands.items) |m| {
        try bump(a, &pair_count, try parentPair(a, m));
    }
    // Members each container lost / gained, by (name, kind), for the shared-members clause.
    var lost: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty; // parent → ["name\x00kind"]
    var gained: std.StringHashMapUnmanaged(void) = .empty; // "parent\x00name\x00kind"
    for (changes) |ch| {
        const d = ch.oneSided() orelse continue;
        if (isTag(d)) continue;
        const parent = util.dottedParent(ch.path);
        if (ch.what == .removed) {
            const gop = try lost.getOrPut(a, parent);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, try a.print("{s}\x00{s}", .{ d.name, d.kind }));
        } else {
            try gained.put(a, try a.print("{s}\x00{s}\x00{s}", .{ parent, d.name, d.kind }), {});
        }
    }
    var accepted_pairs: std.StringHashMapUnmanaged(void) = .empty; // "from\x00to" of accepted moves
    var child_count: std.StringHashMapUnmanaged(usize) = .empty; // "fromParent\x00toParent" → accepted children
    for (cands.items, 0..) |m, i| if (m.support == .signature) {
        accepted[i] = true;
        try accepted_pairs.put(a, try a.print("{s}\x00{s}", .{ m.from, m.to }), {});
        try bump(a, &child_count, try parentPair(a, m));
    };
    var progress = true;
    while (progress) {
        progress = false;
        for (cands.items, 0..) |m, i| {
            if (accepted[i]) continue;
            const pp = try parentPair(a, m);
            const own = try a.print("{s}\x00{s}", .{ m.from, m.to });
            const ok = (pair_count.get(pp) orelse 0) >= 2 or // two candidates between the same parents
                accepted_pairs.contains(pp) or // the parent itself moved there (downward)
                (child_count.get(own) orelse 0) >= 2 or // two of its children already moved there (upward)
                try sharedMembers(a, lost, gained, m, util.dottedParent(m.from), util.dottedParent(m.to)) >= 2;
            if (!ok) continue;
            accepted[i] = true;
            try accepted_pairs.put(a, own, {});
            try bump(a, &child_count, pp);
            progress = true;
        }
    }
    var out: std.ArrayList(Move) = .empty;
    for (cands.items, 0..) |m, i| if (accepted[i]) try out.append(a, m);
    return out.items;
}

/// How many members `from_parent` lost that `to_parent` gained, matched by (name, kind) — not
/// counting the candidate itself, which would otherwise vouch for its own move (a `State` enum
/// beside a `state` field, an `in` beside an `out`: one shared neighbour is still one coincidence).
fn sharedMembers(a: std.mem.Allocator, lost: std.StringHashMapUnmanaged(std.ArrayList([]const u8)), gained: std.StringHashMapUnmanaged(void), self: Move, from_parent: []const u8, to_parent: []const u8) !usize {
    const members = lost.get(from_parent) orelse return 0;
    const own = try a.print("{s}\x00{s}", .{ self.decl.name, self.decl.kind });
    var n: usize = 0;
    for (members.items) |nk| {
        if (std.mem.eql(u8, nk, own)) continue;
        if (gained.contains(try a.print("{s}\x00{s}", .{ to_parent, nk }))) n += 1;
    }
    return n;
}

fn parentPair(a: std.mem.Allocator, m: Move) ![]const u8 {
    return a.print("{s}\x00{s}", .{ util.dottedParent(m.from), util.dottedParent(m.to) });
}

/// Deprecation state changes among the (public-filtered) declarations.
pub fn deprecations(a: std.mem.Allocator, old: Side, new: Side, changes: []const Change) ![]const Deprecation {
    var out: std.ArrayList(Deprecation) = .empty;
    // Both sides: the marker appeared or disappeared (independent of other changes).
    for (old.paths) |p| {
        const o = old.decls.get(p).?;
        const n = new.decls.get(p) orelse continue;
        if (!isPub(o) and !isPub(n)) continue;
        if (!o.deprecated() and n.deprecated()) try out.append(a, .{ .path = p, .state = .newly, .doc = n.doc.? });
        if (o.deprecated() and !n.deprecated()) try out.append(a, .{ .path = p, .state = .lifted, .doc = o.doc.? });
    }
    // Removed while deprecated: the deprecation ran its course.
    for (changes) |ch| {
        if (ch.what != .removed) continue;
        if (ch.old.?.deprecated()) try out.append(a, .{ .path = ch.path, .state = .removed, .doc = ch.old.?.doc.? });
    }
    sortBy(Deprecation, out.items, "path");
    return out.items;
}

/// Enum tag sets: removed and added tags grouped under their enum, in path order.
pub fn tagSets(a: std.mem.Allocator, changes: []const Change) ![]const TagSet {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var removed_lists: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    var added_lists: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    var enums: std.ArrayList([]const u8) = .empty;
    for (changes) |ch| {
        const d = ch.oneSided() orelse continue;
        if (!isTag(d)) continue;
        const parent = util.dottedParent(ch.path);
        const gop = try index.getOrPut(a, parent);
        if (!gop.found_existing) {
            gop.value_ptr.* = enums.items.len;
            try enums.append(a, parent);
            try removed_lists.append(a, .empty);
            try added_lists.append(a, .empty);
        }
        const i = gop.value_ptr.*;
        if (ch.what == .removed) try removed_lists.items[i].append(a, d.name) else try added_lists.items[i].append(a, d.name);
    }
    var out: std.ArrayList(TagSet) = .empty;
    for (enums.items, 0..) |e, i| {
        try out.append(a, .{ .@"enum" = e, .removed = removed_lists.items[i].items, .added = added_lists.items[i].items });
    }
    sortBy(TagSet, out.items, "enum");
    return out.items;
}

/// Builtins added, removed, with a different signature, or with the same signature and
/// different langref prose (`doc`: the only signal for a semantics change, e.g. `@bitCast`).
pub fn builtinChanges(a: std.mem.Allocator, old: Side, new: Side) ![]const BuiltinChange {
    var out: std.ArrayList(BuiltinChange) = .empty;
    for (old.builtin_names) |n| {
        const o = old.builtins.get(n).?;
        if (new.builtins.get(n)) |nw| {
            if (!std.mem.eql(u8, o.sig, nw.sig)) {
                try out.append(a, .{ .name = n, .state = .changed, .old = o, .new = nw });
            } else if (!std.mem.eql(u8, o.doc, nw.doc)) {
                try out.append(a, .{ .name = n, .state = .doc, .old = o, .new = nw });
            }
        } else try out.append(a, .{ .name = n, .state = .removed, .old = o, .new = null });
    }
    for (new.builtin_names) |n| {
        if (old.builtins.contains(n)) continue;
        try out.append(a, .{ .name = n, .state = .added, .old = null, .new = new.builtins.get(n).? });
    }
    sortBy(BuiltinChange, out.items, "name");
    return out.items;
}

/// Resolved constants (const_int / const_bool) present in both sweeps with a different value.
pub fn valueChanges(a: std.mem.Allocator, old: Side, new: Side, include_private: bool) ![]const ValueChange {
    var out: std.ArrayList(ValueChange) = .empty;
    for (old.resolved_paths) |p| {
        const o = old.resolved.get(p).?;
        if (!std.mem.eql(u8, o.kind, "const_int") and !std.mem.eql(u8, o.kind, "const_bool")) continue;
        const n = new.resolved.get(p) orelse continue;
        if (!std.mem.eql(u8, o.kind, n.kind)) continue;
        if (std.mem.eql(u8, o.detail, n.detail)) continue;
        if (!include_private) {
            if (new.decls.get(p)) |d| if (!isPub(d)) continue;
        }
        try out.append(a, .{ .path = p, .kind = o.kind, .old = o.detail, .new = n.detail });
    }
    return out.items;
}

fn semanticHint(old_doc: []const u8, new_doc: []const u8) bool {
    const phrases = [_][]const u8{ "no longer", "now " };
    for (phrases) |ph| {
        if (std.ascii.findIgnoreCase(new_doc, ph) != null and std.ascii.findIgnoreCase(old_doc, ph) == null) return true;
    }
    return false;
}

/// Declarations present on both sides, otherwise unchanged, whose doc text differs.
pub fn docChanges(a: std.mem.Allocator, old: Side, new: Side, include_private: bool) ![]const DocChange {
    var out: std.ArrayList(DocChange) = .empty;
    for (old.paths) |p| {
        const o = old.decls.get(p).?;
        const n = new.decls.get(p) orelse continue;
        if (!include_private and !isPub(o) and !isPub(n)) continue;
        const same_decl = std.mem.eql(u8, o.kind, n.kind) and std.mem.eql(u8, o.vis, n.vis) and sigEqlNormalized(a, o.sig, n.sig);
        if (!same_decl) continue;
        if (optEql(o.doc, n.doc)) continue;
        // Gaining or losing the Deprecated marker is reported as a deprecation, not a doc change.
        if (o.deprecated() != n.deprecated()) continue;
        const od = o.doc orelse "";
        const nd = n.doc orelse "";
        try out.append(a, .{ .path = p, .old = od, .new = nd, .hint = semanticHint(od, nd) });
    }
    return out.items;
}

/// Declarations present on both sides whose alias / delegation edge points elsewhere
/// (`retargeted`: a different target or edge type), appeared (`gained`: the declaration became an
/// alias — its definition now lives at the target) or disappeared (`lost`). Declarations on only
/// one side are already added / removed / moved rows. Sorted by path.
pub fn aliasChanges(a: std.mem.Allocator, old: Side, new: Side, include_private: bool, mv: []const Move) ![]const AliasChange {
    var move_pairs: std.StringHashMapUnmanaged(void) = .empty;
    for (mv) |m| try move_pairs.put(a, try a.print("{s}\x00{s}", .{ m.from, m.to }), {});
    var out: std.ArrayList(AliasChange) = .empty;
    for (old.alias_paths) |p| {
        const od = old.decls.get(p) orelse continue;
        const nd = new.decls.get(p) orelse continue;
        if (!include_private and !isPub(od) and !isPub(nd)) continue;
        const o = old.aliases.get(p).?;
        if (new.aliases.get(p)) |n| {
            if (std.mem.eql(u8, o.edge, n.edge) and std.mem.eql(u8, o.target, n.target)) continue;
            const moved = move_pairs.contains(try a.print("{s}\x00{s}", .{ o.target, n.target }));
            try out.append(a, .{ .path = p, .state = .retargeted, .old = o, .new = n, .target_moved = moved });
        } else try out.append(a, .{ .path = p, .state = .lost, .old = o, .new = null });
    }
    for (new.alias_paths) |p| {
        if (old.aliases.contains(p)) continue;
        const od = old.decls.get(p) orelse continue;
        const nd = new.decls.get(p) orelse continue;
        if (!include_private and !isPub(od) and !isPub(nd)) continue;
        try out.append(a, .{ .path = p, .state = .gained, .old = null, .new = new.aliases.get(p).? });
    }
    sortBy(AliasChange, out.items, "path");
    return out.items;
}

/// The `[…]` arm a path lies in: the const, the arm's tags (`macos,ios`) and the rest of the path
/// below the arm (`` for the arm itself, `.TCP` for a member). Null outside any arm. A tuple
/// field's `[0]` is not an arm: an arm's label starts with a letter.
pub const Variant = struct { @"const": []const u8, tags: []const u8, rest: []const u8 };

pub fn variantOf(path: []const u8) ?Variant {
    var from: usize = 0;
    while (std.mem.findPos(u8, path, from, ".[")) |i| {
        from = i + 2;
        if (i + 2 >= path.len or std.ascii.isDigit(path[i + 2])) continue;
        const close = std.mem.findScalarPos(u8, path, i + 2, ']') orelse return null;
        return .{ .@"const" = path[0..i], .tags = path[i + 2 .. close], .rest = path[close + 1 ..] };
    }
    return null;
}

/// Per side: const → tag → the set of paths below that tag's arm (`` for the arm itself).
const VariantTable = std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)));

fn variantTable(a: std.mem.Allocator, side: Side, include_private: bool) !VariantTable {
    var t: VariantTable = .empty;
    for (side.paths) |p| {
        const v = variantOf(p) orelse continue;
        if (!include_private and !isPub(side.decls.get(p).?)) continue;
        const per_const = try t.getOrPut(a, v.@"const");
        if (!per_const.found_existing) per_const.value_ptr.* = .empty;
        var tags = std.mem.splitScalar(u8, v.tags, ',');
        while (tags.next()) |tag| {
            const per_tag = try per_const.value_ptr.getOrPut(a, tag);
            if (!per_tag.found_existing) per_tag.value_ptr.* = .empty;
            try per_tag.value_ptr.put(a, v.rest, {});
        }
    }
    return t;
}

/// The arms of consts chosen per platform, compared per tag rather than per path: an arm's
/// label lists every tag of its prong, so a release that adds one tag to a prong (`maccatalyst`
/// beside `macos`) relabels the arm, and comparing paths would report the whole arm removed and
/// re-added. Each arm is expanded to one entry per tag; a const present on both sides (directly,
/// or through an inferred move) reports the tags that gained or lost an arm and, per tag on both
/// sides, how many members its arm gained or lost. A const on one side only is already a
/// removed/added declaration. Sorted by path.
pub fn variantChanges(a: std.mem.Allocator, old: Side, new: Side, include_private: bool, mv: []const Move) ![]const VariantChange {
    const ot = try variantTable(a, old, include_private);
    const nt = try variantTable(a, new, include_private);
    var moved_to: std.StringHashMapUnmanaged([]const u8) = .empty; // new path → old path
    for (mv) |m| try moved_to.put(a, m.to, m.from);
    var out: std.ArrayList(VariantChange) = .empty;
    var it = nt.iterator();
    while (it.next()) |e| {
        const path = e.key_ptr.*;
        const old_path = if (ot.contains(path)) path else moved_to.get(path) orelse continue;
        const o = ot.get(old_path) orelse continue;
        const n = e.value_ptr.*;
        var added: std.ArrayList([]const u8) = .empty;
        var removed: std.ArrayList([]const u8) = .empty;
        var members: std.ArrayList(TagMembers) = .empty;
        var nit = n.iterator();
        while (nit.next()) |te| {
            const old_rest = o.get(te.key_ptr.*) orelse {
                try added.append(a, te.key_ptr.*);
                continue;
            };
            var plus: usize = 0;
            var minus: usize = 0;
            var r = te.value_ptr.keyIterator();
            while (r.next()) |k| if (!old_rest.contains(k.*)) {
                plus += 1;
            };
            var r2 = old_rest.keyIterator();
            while (r2.next()) |k| if (!te.value_ptr.contains(k.*)) {
                minus += 1;
            };
            if (plus + minus > 0) try members.append(a, .{ .tag = te.key_ptr.*, .added = plus, .removed = minus });
        }
        var oit = o.keyIterator();
        while (oit.next()) |k| if (!n.contains(k.*)) try removed.append(a, k.*);
        if (added.items.len + removed.items.len + members.items.len == 0) continue;
        std.mem.sort([]const u8, added.items, {}, lessThan);
        std.mem.sort([]const u8, removed.items, {}, lessThan);
        sortBy(TagMembers, members.items, "tag");
        try out.append(a, .{ .path = path, .old_path = old_path, .tags_added = added.items, .tags_removed = removed.items, .members = members.items });
    }
    sortBy(VariantChange, out.items, "path");
    return out.items;
}

/// Run every analysis.
pub fn analyze(a: std.mem.Allocator, old: Side, new: Side, include_private: bool) !Result {
    const changes = try compute(a, old, new, include_private);
    const mv = try moves(a, changes);
    var moved: std.StringHashMapUnmanaged(void) = .empty;
    for (mv) |m| {
        try moved.put(a, m.from, {});
        try moved.put(a, m.to, {});
    }
    return .{
        .changes = changes,
        .moves = mv,
        .deprecations = try deprecations(a, old, new, changes),
        .tag_sets = try tagSets(a, changes),
        .builtins = try builtinChanges(a, old, new),
        .values = try valueChanges(a, old, new, include_private),
        .docs = try docChanges(a, old, new, include_private),
        .aliases = try aliasChanges(a, old, new, include_private, mv),
        .variants = try variantChanges(a, old, new, include_private, mv),
        .moved = moved,
    };
}

// ---------------------------------------------------------------- grouping ---------

/// The module a path belongs to for grouping: its first two segments (`std.mem.eql` →
/// `std.mem`), or the path itself when it has fewer.
pub fn module(path: []const u8) []const u8 {
    var dots: usize = 0;
    for (path, 0..) |ch, i| {
        if (ch == '.') {
            dots += 1;
            if (dots == 2) return path[0..i];
        }
    }
    return path;
}

/// Is `path` under `prefix` (equal, or a dotted child of it)?
pub fn under(path: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '.';
}

pub const Tally = struct { module: []const u8, added: usize = 0, removed: usize = 0, changed: usize = 0 };

/// Per-module counts, largest total first (ties by name) — the table that says where a Zig
/// release moved.
pub fn tallies(a: std.mem.Allocator, changes: []const Change) ![]const Tally {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var list: std.ArrayList(Tally) = .empty;
    for (changes) |ch| {
        const m = module(ch.path);
        const gop = try index.getOrPut(a, m);
        if (!gop.found_existing) {
            gop.value_ptr.* = list.items.len;
            try list.append(a, .{ .module = m });
        }
        const t = &list.items[gop.value_ptr.*];
        switch (ch.what) {
            .added => t.added += 1,
            .removed => t.removed += 1,
            .changed => t.changed += 1,
        }
    }
    std.mem.sort(Tally, list.items, {}, struct {
        fn lt(_: void, x: Tally, y: Tally) bool {
            const tx = x.added + x.removed + x.changed;
            const ty = y.added + y.removed + y.changed;
            if (tx != ty) return tx > ty;
            return std.mem.order(u8, x.module, y.module) == .lt;
        }
    }.lt);
    return list.items;
}

/// Count one more for `key`.
fn bump(a: std.mem.Allocator, map: *std.StringHashMapUnmanaged(usize), key: []const u8) !void {
    const gop = try map.getOrPut(a, key);
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* += 1;
}
