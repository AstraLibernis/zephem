// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! canon: which reflected types are an identity two paths can share. A named type is; a type
//! that only describes a shape (a pointer, optional, array, slice, function or vector of
//! something) is not: 16 unrelated handles are all `*anyopaque`, 7 keys all `[32]u8` (D2).
const std = @import("std");
const testing = std.testing;
const nominal = @import("zephem").canon.nominal;

test "named types are identities" {
    try testing.expect(nominal("Target.generic.Feature"));
    try testing.expect(nominal("os.windows.ws2_32.sockaddr.in6"));
    try testing.expect(nominal("crypto.sha3.Keccak(1600,224,6,24).Options"));
}

test "primitives, error sets and anonymous types are not" {
    for ([_][]const u8{ "u8", "usize", "c_int", "anyopaque", "error{OutOfMemory}", "fs.__struct_1234" }) |id| {
        try testing.expect(!nominal(id));
    }
}

test "shapes are not identities (D2)" {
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
        "*Target.generic.Feature", // a pointer to a named type is still a shape
    }) |id| {
        if (nominal(id)) {
            std.debug.print("counted as an identity: {s}\n", .{id});
            return error.TestUnexpectedResult;
        }
    }
}
