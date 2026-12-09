// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! verify/report.zig — how a self-check reports: one `✗` line per failure, one `✓` line when the
//! check holds. Shared by the backward checks (`std.zig`, `depth.zig`) so every check reads the
//! same way and a pass line can never be printed beside a failure of the same check.
const std = @import("std");

/// `bad` rows broke the check: `  ✗ <bad> <fail>`; none: `  ✓ <pass>`. True when none.
pub fn count(w: *std.Io.Writer, bad: usize, comptime fail: []const u8, pass: []const u8) !bool {
    if (bad > 0) {
        try w.print("  ✗ {d} " ++ fail ++ "\n", .{bad});
        return false;
    }
    try w.print("  ✓ {s}\n", .{pass});
    return true;
}

/// A check that is not a row count: `  ✓ <pass>` when `good`, else `  ✗ <fail_fmt>` with `args`.
pub fn holds(w: *std.Io.Writer, good: bool, comptime fail_fmt: []const u8, args: anytype, pass: []const u8) !bool {
    if (!good) {
        try w.print("  ✗ " ++ fail_fmt ++ "\n", args);
        return false;
    }
    try w.print("  ✓ {s}\n", .{pass});
    return true;
}

/// Is `v` one of `set`?
pub fn isKnown(set: []const []const u8, v: []const u8) bool {
    for (set) |k| if (std.mem.eql(u8, k, v)) return true;
    return false;
}
