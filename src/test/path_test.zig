// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The dotted-path splitter (P1.2 family 1: E2, C7, D7). Known answers taken from real map rows
//! whose quoted name holds a dot; the old naive split got every one of them wrong.

const std = @import("std");
const util = @import("zephem").util;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqual = std.testing.expectEqual;

test "a dot inside a quoted name does not split the parent (D7: consensus owner, C7: SKIP key)" {
    try expectEqualStrings("std", util.dottedParent("std.@\"buf_map.zig\""));
    try expectEqualStrings("std.fmt.@\"parse_float.zig\"", util.dottedParent("std.fmt.@\"parse_float.zig\".@\"convert_slow.zig\""));
    try expectEqualStrings("std.http.Version", util.dottedParent("std.http.Version.@\"HTTP/1.1\""));
    // ordinary paths are unchanged
    try expectEqualStrings("std.mem", util.dottedParent("std.mem.eql"));
    try expectEqualStrings("std", util.dottedParent("std.ArrayList()"));
    try expectEqualStrings("", util.dottedParent("std"));
    try expectEqualStrings("", util.dottedParent("@\"a.b\""));
}

test "a dot inside a quoted name does not split the leaf (C7: SKIP name, lookup name)" {
    try expectEqualStrings("@\"buf_map.zig\"", util.lastSeg("std.@\"buf_map.zig\""));
    try expectEqualStrings("@\"thread.pointer\"", util.lastSeg("std.zig.llvm.Builder.Intrinsic.@\"thread.pointer\""));
    try expectEqualStrings("eql", util.lastSeg("std.mem.eql"));
    try expectEqualStrings("std", util.lastSeg("std"));
}

test "depth counts separator dots and () markers only, as index.tsv does (E2)" {
    try expectEqual(@as(u32, 1), util.pathDepth("std.@\"buf_map.zig\""));
    try expectEqual(@as(u32, 3), util.pathDepth("std.http.Version.@\"HTTP/1.0\""));
    try expectEqual(@as(u32, 5), util.pathDepth("std.zig.llvm.Builder.Intrinsic.@\"thread.pointer\""));
    try expectEqual(@as(u32, 2), util.pathDepth("std.ArrayList()"));
    try expectEqual(@as(u32, 0), util.pathDepth("std"));
    try expectEqual(@as(u32, 1), util.pathDepth("std.@\"f().zig\""));
}

test "nthDot skips quoted dots (diff's module grouping)" {
    try expectEqual(@as(?usize, 7), util.nthDot("std.mem.eql", 2));
    try expectEqual(@as(?usize, null), util.nthDot("std.@\"buf_map.zig\"", 2));
    try expectEqual(@as(?usize, 18), util.nthDot("std.@\"buf_map.zig\".BufMap", 2));
}
