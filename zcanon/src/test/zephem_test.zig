// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const testing = std.testing;
const zephem = @import("zcanon").zephem;

// ---- arity, the part that got it wrong first ------------------------------

test "arity counts parameters, not commas" {
    try testing.expectEqual(@as(?usize, 0), zephem.arityOf("fn cwd() Dir"));
    try testing.expectEqual(@as(?usize, 1), zephem.arityOf("fn ArrayList(comptime T: type) type"));
    try testing.expectEqual(
        @as(?usize, 3),
        zephem.arityOf("fn parseInt(comptime T: type, buf: []const u8, base: u8) ParseIntError!T"),
    );
}

test "a trailing comma in a wrapped signature is not an extra parameter" {
    // std wraps long signatures and leaves a trailing comma — four params, four commas.
    const sig =
        "fn parseFromSliceLeaky( comptime T: type, allocator: Allocator, s: []const u8, " ++
        "options: ParseOptions, ) ParseError(Scanner)!T";
    try testing.expectEqual(@as(?usize, 4), zephem.arityOf(sig));
}

test "arity ignores commas nested inside parameter types" {
    // The fn-typed parameter carries its own commas at depth > 1.
    const sig =
        "fn sort( comptime T: type, items: []T, context: anytype, " ++
        "comptime lessThanFn: fn (@TypeOf(context), lhs: T, rhs: T) bool, ) void";
    try testing.expectEqual(@as(?usize, 4), zephem.arityOf(sig));

    const sig2 = "fn directEnumArray( comptime E: type, comptime Data: type, " ++
        "comptime max_unused_slots: comptime_int, init_values: EnumFieldStruct(E, Data, null), ) [x]Data";
    try testing.expectEqual(@as(?usize, 4), zephem.arityOf(sig2));
}

test "Z9: a signature that still carries inline doc prose has no arity" {
    // zephem once stored `///` text INLINE in the signature and zcanon stripped it; zephem
    // strips it now (cli_test "Z9" checks the map). Counting through prose is how a
    // two-parameter function once read as three, so a signature that still has it is not counted.
    const sig =
        "fn init( /// Must be threadsafe. If these functions are avoided, then " ++
        "`Allocator.failing` may be passed /// here. gpa: Allocator, options: InitOptions, ) Threaded";
    try testing.expectEqual(@as(?usize, null), zephem.arityOf(sig));
}

test "arity is null for a non-signature or an unbalanced one" {
    try testing.expectEqual(@as(?usize, null), zephem.arityOf(""));
    try testing.expectEqual(@as(?usize, null), zephem.arityOf("const x = 1"));
    try testing.expectEqual(@as(?usize, null), zephem.arityOf("fn broken(a: T"));
}

// ---- deprecation ----------------------------------------------------------

test "deprecation is recognised across std's phrasings" {
    try testing.expect(zephem.isDeprecated("Deprecated; use `array_list.Aligned`."));
    try testing.expect(zephem.isDeprecated("Deprecated, use `addFilePath`."));
    try testing.expect(zephem.isDeprecated("Deprecated in favor of `find`."));
    try testing.expect(zephem.isDeprecated("deprecated, see `getPath3`."));
    try testing.expect(!zephem.isDeprecated("Returns the index of the first match."));
    try testing.expect(!zephem.isDeprecated(""));
}

test "Z2: 'deprecated' describing the thing itself is not a deprecation notice" {
    // The docs of std.os.linux.ETH.P.QINQ1-3 (std 0.17.1): the word describes the protocol.
    try testing.expect(!zephem.isDeprecated("deprecated QinQ VLAN [ NOT AN OFFICIALLY REGISTERED ID ]"));
    try testing.expectEqual(@as(?[]const u8, null), zephem.deprecationOf("deprecated `QinQ` VLAN"));
    try testing.expect(!zephem.isDeprecated("Deprecatedly named."));
    // Notices: the word alone, or followed by punctuation or "in favor of".
    try testing.expect(zephem.isDeprecated("Deprecated")); // std.array_list.Aligned().getLast
    try testing.expect(zephem.isDeprecated("Deprecated: use `x`."));
    try testing.expect(zephem.isDeprecated("Deprecated. Do not use."));
    try testing.expect(zephem.isDeprecated("deprecated, see struct io_uring_rsrc_update")); // std.os.linux.io_uring_files_update
}

test "the replacement name is extracted from the doc" {
    try testing.expectEqualStrings("array_list.Aligned", zephem.deprecationOf("Deprecated; use `array_list.Aligned`.").?);
    try testing.expectEqualStrings("addFilePath", zephem.deprecationOf("Deprecated, use `addFilePath`.").?);
    try testing.expectEqualStrings("find", zephem.deprecationOf("Deprecated in favor of `find`.").?);
    try testing.expectEqualStrings("getPath3", zephem.deprecationOf("Deprecated, see `getPath3`.").?);
}

test "a deprecation with no backticked target yields null, not a bogus name" {
    try testing.expectEqual(@as(?[]const u8, null), zephem.deprecationOf("Deprecated. Do not use."));
    try testing.expectEqual(@as(?[]const u8, null), zephem.deprecationOf("Deprecated ``"));
    // Not deprecated at all, even though it has backticks.
    try testing.expectEqual(@as(?[]const u8, null), zephem.deprecationOf("See `other` for details."));
}

// ---- the map ---------------------------------------------------------------
//
// Parsing is tested against a synthetic table so it does not depend on the ambient
// environment. The real 8.8 MB table is exercised end-to-end by `zsnag` itself.

/// A synthetic lookup table in zephem's 16-column layout:
/// path depth kind name n_children detail sig doc rkind rdetail canon ftype fval delegate vis mod
const synthetic_tsv =
    "path\tdepth\tkind\tname\tn_children\tdetail\tsig\tdoc\trkind\trdetail\tcanon\tftype\tfval\tdelegate\tvis\tmod\n" ++
    "std.fmt.parseInt\t2\tfn\tparseInt\t0\t\tfn parseInt(comptime T: type, buf: []const u8, base: u8) E!T\t\t\t\t\t\t\t\tpub\t\n" ++
    "std.mem.indexOf\t2\tfn\tindexOf\t0\t\tfn indexOf(comptime T: type, h: []const T, n: []const T) ?usize\tDeprecated in favor of `find`.\t\t\t\t\t\t\tpub\t\n" ++
    "std.hidden.thing\t2\tfn\tthing\t0\t\tfn thing() void\t\t\t\t\t\t\t\tpriv\t\n" ++
    "malformed\trow\twith\tfew\tcolumns\n";

fn synthetic(gpa: std.mem.Allocator) ![]u8 {
    return gpa.dupe(u8, synthetic_tsv);
}

test "parsing indexes by path and skips the header and malformed rows" {
    var m = try zephem.parse(testing.allocator, try synthetic(testing.allocator), null);
    defer m.deinit();

    try testing.expectEqual(@as(usize, 3), m.count());
    try testing.expect(m.get("path") == null); // header not indexed
    try testing.expect(m.get("malformed") == null); // short row dropped
}

test "entry fields land in the right columns" {
    var m = try zephem.parse(testing.allocator, try synthetic(testing.allocator), null);
    defer m.deinit();

    const e = m.get("std.fmt.parseInt").?;
    try testing.expectEqualStrings("fn", e.kind);
    try testing.expectEqualStrings("fn parseInt(comptime T: type, buf: []const u8, base: u8) E!T", e.sig);
    try testing.expectEqual(@as(?usize, 3), zephem.arityOf(e.sig).?);
}

test "a deprecated entry carries its replacement through to the reader" {
    var m = try zephem.parse(testing.allocator, try synthetic(testing.allocator), null);
    defer m.deinit();
    const e = m.get("std.mem.indexOf").?;
    try testing.expect(zephem.isDeprecated(e.doc));
    try testing.expectEqualStrings("find", zephem.deprecationOf(e.doc).?);
}

test "a wanted set indexes only the rows asked for" {
    var keys: zephem.Keys = .empty;
    defer zephem.freeKeys(testing.allocator, &keys);
    try zephem.addKey(testing.allocator, &keys, "std.fmt.parseInt");
    try zephem.addKey(testing.allocator, &keys, "std.fmt.parseInt"); // a repeat is not a leak
    try zephem.addKey(testing.allocator, &keys, "std.not.there");

    var m = try zephem.parse(testing.allocator, try synthetic(testing.allocator), &keys);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.count());
    try testing.expectEqualStrings("fn", m.get("std.fmt.parseInt").?.kind);
    try testing.expect(m.get("std.mem.indexOf") == null);
}

test "an absent path resolves to null — the basis for R013" {
    var m = try zephem.parse(testing.allocator, try synthetic(testing.allocator), null);
    defer m.deinit();
    try testing.expect(m.get("std.mem.copy") == null);
    try testing.expect(m.get("std.mem.copyForwards2") == null);
}

// ---- kinds (Z10) -----------------------------------------------------------

test "Z10: every kind in zephem's table has a decision, and an unknown one is named" {
    // The 14 kinds of the table baked from std 0.17.1 on 2026-12-11.
    const kinds = [_][]const u8{
        "tag",  "field", "const",  "fn",    "alias", "struct",  "resolved",
        "enum", "ns",    "modref", "nsref", "union", "builtin", "opaque",
    };
    for (kinds) |k| try testing.expect(zephem.kindClass(k) != null);
    try testing.expectEqual(@as(?zephem.KindClass, null), zephem.kindClass("a_kind_zephem_adds_later"));

    // Only these have their members as rows under their own path.
    for ([_][]const u8{ "ns", "struct", "enum", "union", "opaque" }) |k| try testing.expect(zephem.isContainerKind(k));
    for ([_][]const u8{ "resolved", "modref", "nsref", "builtin", "fn", "alias" }) |k| try testing.expect(!zephem.isContainerKind(k));
}

test "Z10: undecidedKind names the first kind of a table zcanon has no decision for" {
    const gpa = testing.allocator;
    const header = "path\tdepth\tkind\tname\tn_children\tdetail\tsig\tdoc\trkind\trdetail\tcanon\tftype\tfval\tdelegate\tvis\tmod\n";
    var known = try zephem.parse(gpa, try gpa.dupe(u8, header ++ "std.mem\t1\tns\tmem\t0\t\t\t\t\t\t\t\t\t\t\tpub\t\n"), null);
    defer known.deinit();
    try testing.expectEqual(@as(?[]const u8, null), zephem.undecidedKind(known));

    var odd = try zephem.parse(gpa, try gpa.dupe(u8, header ++ "std.x\t1\tnewkind\tx\t0\t\t\t\t\t\t\t\t\t\t\tpub\t\n"), null);
    defer odd.deinit();
    try testing.expectEqualStrings("newkind", zephem.undecidedKind(odd).?);
}
