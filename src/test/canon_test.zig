// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! canon: paths that share the type the compiler reports form a family. The `match` label says
//! how they share it: a type with a name of its own (`named`) or a type that only describes a
//! form, a pointer, optional, array, slice, function or vector (`shape`). A shape family is
//! still what Zig reports (16 handles ARE `*anyopaque` to Zig), so it is labelled, never
//! dropped (D2).
const std = @import("std");
const testing = std.testing;
const canon = @import("zephem").canon;

test "named types are labelled named" {
    for ([_][]const u8{ "Target.generic.Feature", "os.windows.ws2_32.sockaddr.in6", "crypto.sha3.Keccak(1600,224,6,24).Options" }) |id| {
        try testing.expectEqualStrings("named", canon.match(id));
        try testing.expect(canon.nominal(id));
    }
}

test "shapes are labelled shape and still form families (D2)" {
    for ([_][]const u8{
        "*anyopaque",
        "[32]u8",
        "[16]usize",
        "[*:0]u16",
        "[*:0]const u16",
        "[]const u8",
        "?*const fn () callconv(.c) void",
        "fn (u8) void",
        "@Vector(4, f32)",
        "*Target.generic.Feature", // a pointer to a named type is a shape
    }) |id| {
        try testing.expectEqualStrings("shape", canon.match(id));
        try testing.expect(canon.nominal(id)); // kept: Zig reports these paths as one type
    }
}

test "primitives, error sets and anonymous types form no family (unchanged)" {
    for ([_][]const u8{ "u8", "usize", "c_int", "anyopaque", "error{OutOfMemory}", "fs.__struct_1234" }) |id| {
        try testing.expect(!canon.nominal(id));
    }
}
