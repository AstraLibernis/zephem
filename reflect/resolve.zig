// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! resolve.zig — the L5 (resolved depth) reflector for ONE container.
//!
//! Where parse/walk.zig *parses* source (total coverage, never dies), this program
//! asks the *compiler*: it reflects a single container the map points at and emits the
//! resolved truth that parsing cannot compute — constant VALUES (the real
//! `digest_length = 32`), expanded aliases/generics, and fully-typed function signatures
//! WITH error sets. Output is keyed by the same logical `path` as nodes.tsv:
//!
//!   path · kind · detail
//!
//!   kind=type       detail = the resolved @typeName (alias/generic already expanded)
//!   kind=const_int  detail = the integer value           (e.g. 32)
//!   kind=const_bool detail = true|false
//!   kind=fn         detail = the resolved fn type signature, error set included
//!   kind=const_other detail = the value's @typeName
//!   kind=field      detail = a struct/union field's resolved @typeName (a union's payload)
//!
//! Reflecting evaluates decls, so a platform-gated / @compileError ("poison") decl makes
//! THIS process fail to compile. That is the design: one container per process, so a
//! poison kills only this subprocess. The orchestrator (`zephem depth`, src/depth.zig) records
//! the failure as `path · reason` and moves on — depth on demand, poison contained.
//!
//! The TARGET lines below are rewritten per-container by the orchestrator. Left at their
//! defaults this file is a runnable self-test:  `zig run reflect/resolve.zig`.
//!
//! The batched sweep (src/depth.zig) reuses everything above `main` and generates its own
//! entry points: many `export fn` probes in one object (analysis only, no binary) to find the
//! containers that fail, then one `main` reflecting ~50 clean containers, each introduced by a
//! `#zephem-target\t<i>` line so the rows can be split back out.

const std = @import("std");

// ── rewritten per-container by `zephem depth` (src/depth/gen.zig; matched by line prefix) ──
const TARGET_PATH = "std.crypto.hash.sha2";
const TARGET = @import("std").crypto.hash.sha2;
// SKIP = this container's DIRECT child decls that are themselves map containers. We don't
// descend into them — they get reflected on their own turn, and descending here would emit
// their decls a second time (with a divergent @typeName), the dup/conflict the verifier rejects.
const SKIP = [_][]const u8{};
// ONLY = when set, reflect just these direct decls of the container (the rescue of a container
// that one bad decl fails: src/depth.zig bisects its decls). Null for an ordinary sweep. Not
// rewritten by line prefix like the three above; the rescue generates its own entry point.
const ONLY: ?[]const []const u8 = null;
// ────────────────────────────────────────────────────────────────────────────────────────

/// How many levels of nested *type* decls to descend. 1 = the container's own decls plus,
/// for each NON-container type it declares (a generic/alias the map left as a leaf), that
/// type's scalar decls — so `sha2` yields not just `Sha256` but `Sha256.digest_length = 32`,
/// the resolved value the map cannot compute. Kept shallow on purpose.
const DESCEND: u8 = 1;

/// Source-faithful identifier. The map (parse/walk.zig) keys paths on the verbatim source token, so a
/// decl named with a keyword or a primitive type appears quoted (`@"type"`, `@"switch"`).
/// Reflection only has the bare decl name, so re-apply the same `@"..."` quoting — otherwise the
/// L5 path key (`…section_64.type`) silently diverges from the map key (`…section_64.@"type"`)
/// and the overlay's "keyed by path" contract breaks for those decls. Rule matches the language:
/// quote iff the bare name is not a legal identifier OR shadows a primitive.
fn quoteId(comptime name: []const u8) []const u8 {
    return if (comptime (!std.zig.isValidId(name) or std.zig.primitives.isPrimitive(name)))
        "@\"" ++ name ++ "\""
    else
        name;
}

/// True if `name` is one of this container's direct child containers (don't descend into it).
/// The list is a parameter, not the global `SKIP`, so one generated file can reflect many containers
/// (the batched sweep in src/depth.zig), each with its own skip list.
fn inSkip(comptime skip_list: []const []const u8, comptime name: []const u8) bool {
    inline for (skip_list) |s| {
        if (comptime std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

/// The public decls of a container type, or null if `T` is not a decl-bearing container.
fn declsOf(comptime T: type) ?[]const [:0]const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"enum", .@"union", .@"opaque" => |info| info.decl_names,
        else => null,
    };
}

fn isContainer(comptime T: type) bool {
    return declsOf(T) != null;
}

/// One struct/union field: its name as the map keys it and its resolved type.
const Field = struct { name: []const u8, type: type };

/// The fields of a struct or union (a union's payload types; `void` for a bare tag), or null
/// for any other type (`field_names` and `field_types` are parallel lists).
fn fieldsOf(comptime T: type) ?[]const Field {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |info| fieldPairs(info),
        else => null,
    };
}

fn fieldPairs(comptime info: anytype) []const Field {
    const n = info.field_names.len;
    const tuple = comptime @hasField(@TypeOf(info), "is_tuple") and info.is_tuple;
    comptime var out: [n]Field = undefined;
    inline for (0..n) |i| {
        const name = info.field_names[i];
        // the map names a positional field `[N]` (parse/walk.zig), never `@"0"`
        out[i] = .{
            .name = if (tuple) std.fmt.comptimePrint("[{d}]", .{i}) else quoteId(name),
            .type = info.field_types[i],
        };
    }
    const frozen = out;
    return &frozen;
}

/// Reflect one container, emitting a row per public decl. For a type decl, descend `descend`
/// levels — but only into types that are NOT themselves map containers: at the top level a
/// child container is in SKIP (it reflects itself); deeper, generic/alias internals are never
/// map containers, so they descend freely. `top` gates the SKIP check to direct children.
fn emit(w: *std.Io.Writer, comptime skip_list: []const []const u8, comptime path: []const u8, comptime T: type, comptime descend: u8, comptime top: bool) !void {
    @setEvalBranchQuota(2_000_000); // big namespaces (std, os.linux) blow past the 1000 default
    // Field types, as the compiler resolves them: the facts the self-check holds the map's
    // written field types against. Not in a rescue (ONLY set), which bisects DECLS: a field
    // type that fails would fail every half.
    if (comptime !(top and ONLY != null)) {
        if (comptime fieldsOf(T)) |fields| inline for (fields) |f| {
            try w.print("{s}.{s}\tfield\t{s}\n", .{ path, f.name, @typeName(f.type) });
        };
    }
    const decls = comptime declsOf(T) orelse return;
    inline for (decls) |d| {
        // before `@field`: an excluded decl is never evaluated, so it cannot fail the compile
        if (comptime top and ONLY != null and !inSkip(ONLY.?, d)) continue;
        const field = @field(T, d);
        const FT = @TypeOf(field);
        const child = path ++ "." ++ comptime quoteId(d);

        if (FT == type) {
            try w.print("{s}\ttype\t{s}\n", .{ child, @typeName(field) });
            const skip = top and comptime inSkip(skip_list, d);
            if (descend > 0 and comptime isContainer(field) and !skip) {
                try emit(w, skip_list, child, field, descend - 1, false);
            }
            continue;
        }
        try emitScalar(w, child, field);
    }
}

/// Emit one row for a resolved VALUE (not a type) — int / bool / fn / anything else — keyed by
/// `path`. Shared by `emit` (a container's non-type decls) and the top-level value case (the map
/// indexed an `@import`-realiased decl like `pub const asin = @import("asin.zig").asin`, a fn, as a
/// container, but the public access lands on the value — emit its resolved fact, not poison).
fn emitScalar(w: *std.Io.Writer, comptime path: []const u8, val: anytype) !void {
    const VT = @TypeOf(val);
    switch (@typeInfo(VT)) {
        .int, .comptime_int => try w.print("{s}\tconst_int\t{d}\n", .{ path, val }),
        .bool => try w.print("{s}\tconst_bool\t{}\n", .{ path, val }),
        .@"fn" => try w.print("{s}\tfn\t{s}\n", .{ path, @typeName(VT) }),
        else => try w.print("{s}\tconst_other\t{s}\n", .{ path, @typeName(VT) }),
    }
}

pub fn main(init: std.process.Init) !void {
    var wbuf: [1 << 16]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(init.io, &wbuf);
    const w = &fw.interface;

    try w.print("path\tkind\tdetail\n", .{});
    // comptime branch: a type reflects as a container; a value emits its single resolved fact.
    if (comptime @TypeOf(TARGET) == type) {
        try emit(w, &SKIP, TARGET_PATH, TARGET, DESCEND, true);
    } else {
        try emitScalar(w, TARGET_PATH, TARGET);
    }
    try w.flush();
}
