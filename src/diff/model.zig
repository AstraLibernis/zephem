// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! diff/model.zig — what a comparison is made of: one side's declarations, builtins, resolved
//! values and aliases; every kind of change found; the `Result` the report draws from.
const std = @import("std");

pub const Decl = struct {
    name: []const u8,
    kind: []const u8,
    vis: []const u8,
    sig: ?[]const u8 = null,
    doc: ?[]const u8 = null,

    /// The marker the lookup table uses (lookup.zig): a doc that starts with `Deprecated`.
    pub fn deprecated(d: Decl) bool {
        return if (d.doc) |doc| std.mem.startsWith(u8, doc, "Deprecated") else false;
    }
};

pub const Builtin = struct { sig: []const u8, doc: []const u8 };
pub const Resolved = struct { kind: []const u8, detail: []const u8 };
/// An `alias` or `delegates` edge from edges.tsv: what a declaration resolves to.
pub const Alias = struct { edge: []const u8, target: []const u8, scope: []const u8 };

/// One side of the comparison: every declaration by path, plus the paths in sorted order so
/// the output never depends on hash order. Builtins, resolved values and aliases are optional
/// (a map without a depth sweep has no resolved.tsv).
pub const Side = struct {
    decls: std.StringHashMapUnmanaged(Decl) = .empty,
    paths: []const []const u8 = &.{},
    builtins: std.StringHashMapUnmanaged(Builtin) = .empty,
    builtin_names: []const []const u8 = &.{},
    resolved: std.StringHashMapUnmanaged(Resolved) = .empty,
    resolved_paths: []const []const u8 = &.{},
    aliases: std.StringHashMapUnmanaged(Alias) = .empty,
    alias_paths: []const []const u8 = &.{},
};

pub const What = enum { added, removed, changed };

pub const Change = struct {
    what: What,
    path: []const u8,
    old: ?Decl,
    new: ?Decl,
    /// For a `changed` declaration whose signature differs: how the change fails.
    sig_change: ?SigChange = null,

    /// The declaration of an added or removed change; null for a changed one.
    pub fn oneSided(ch: Change) ?Decl {
        return if (ch.what == .removed) ch.old else if (ch.what == .added) ch.new else null;
    }
};

/// How a signature change fails for code written against the old one.
pub const SigChange = enum {
    /// parameter count differs — the call does not compile
    arity,
    /// same parameter types in a different order — the call COMPILES and is wrong
    order,
    /// a parameter type differs
    types,
    /// the return payload differs
    return_type,
    /// only the error set differs
    error_set,
    /// only parameter names differ — cosmetic
    names,
    /// whitespace or a trailing comma only — cosmetic (normally folded away before classifying)
    format,
    /// the new side has no signature at all (a fn became an alias or a const)
    sig_dropped,
    /// the old side had no signature and the new one has (an alias or const became a fn)
    sig_gained,
    /// one side could not be parsed as `fn name(params) ret`
    other,
};

/// A declaration whose prose changed while kind, visibility and signature stayed the same.
pub const DocChange = struct {
    path: []const u8,
    old: []const u8,
    new: []const u8,
    /// The new text says "no longer" or "now" where the old did not — read it.
    hint: bool,
};

pub const Move = struct {
    from: []const u8,
    to: []const u8,
    decl: Decl,
    /// What backs the pairing beyond the unique name + kind: the signature, or the parents
    /// (the declaration's parent moved to the new parent too, or two or more declarations
    /// moved between the same two parents).
    support: enum { signature, parents },
};

pub const Deprecation = struct {
    pub const State = enum { newly, lifted, removed };
    path: []const u8,
    state: State,
    /// The doc text in the version that carries the marker (it usually names the replacement).
    doc: []const u8,
};

pub const TagSet = struct {
    @"enum": []const u8,
    removed: []const []const u8,
    added: []const []const u8,
};

pub const BuiltinChange = struct {
    pub const State = enum { added, removed, changed, doc };
    name: []const u8,
    state: State,
    old: ?Builtin,
    new: ?Builtin,
};

pub const ValueChange = struct { path: []const u8, kind: []const u8, old: []const u8, new: []const u8 };

/// A declaration present on both sides whose alias / delegation edge changed.
pub const AliasChange = struct {
    pub const State = enum { retargeted, gained, lost };
    path: []const u8,
    state: State,
    old: ?Alias,
    new: ?Alias,
    /// A retarget whose old target → new target is itself an (inferred) move: the alias follows
    /// a relocation, not a different definition.
    target_moved: bool = false,
};

/// A const chosen per platform whose `[…]` arms differ between the two maps, compared per tag.
pub const VariantChange = struct {
    /// the const, at its new path
    path: []const u8,
    /// its old path: differs only when the const moved (an inferred pairing)
    old_path: []const u8,
    /// tags (platforms, options) that gained or lost an arm
    tags_added: []const []const u8,
    tags_removed: []const []const u8,
    /// tags on both sides whose arm gained or lost members (or whose arm is in another shape)
    members: []const TagMembers,
};

pub const TagMembers = struct { tag: []const u8, added: usize, removed: usize };

/// Everything the diff found, in one place, so the report and the TSV draw from the same facts.
pub const Result = struct {
    changes: []const Change,
    moves: []const Move,
    deprecations: []const Deprecation,
    tag_sets: []const TagSet,
    builtins: []const BuiltinChange,
    values: []const ValueChange,
    docs: []const DocChange,
    aliases: []const AliasChange,
    variants: []const VariantChange,
    /// Paths that are part of a move (either end), so the lists can skip them.
    moved: std.StringHashMapUnmanaged(void),
};

pub fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

pub fn optEql(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null and y == null) return true;
    if (x == null or y == null) return false;
    return std.mem.eql(u8, x.?, y.?);
}

pub fn isPub(d: Decl) bool {
    return std.mem.eql(u8, d.vis, "pub");
}

pub fn isTag(d: Decl) bool {
    return std.mem.eql(u8, d.kind, "tag");
}

/// Sort `items` ascending by their string field `field`.
pub fn sortBy(comptime T: type, items: []T, comptime field: []const u8) void {
    std.mem.sort(T, items, {}, struct {
        fn lt(_: void, x: T, y: T) bool {
            return std.mem.order(u8, @field(x, field), @field(y, field)) == .lt;
        }
    }.lt);
}
