// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Finding priority tiers. Findings are never hidden — the tier only LABELS how much
//! to worry, so the noisy advisory rules don't read as alarms. Pure function of
//! (severity, file): error→blocking, warn→caution, else advisory; an advisory finding
//! in throwaway code demotes to `expected`.
const std = @import("std");

pub const Tier = enum(u2) {
    blocking = 0,
    caution = 1,
    advisory = 2,
    expected = 3,

    /// Header shown above the group. Lower rank = more urgent; the enum value IS the rank,
    /// so `std.sort` on it yields display order.
    pub fn head(t: Tier) []const u8 {
        return switch (t) {
            .blocking => "▲ BLOCKING — fix before continuing",
            .caution => "⚠ CORRECTNESS RISK — review, likely a real bug",
            .advisory => "ℹ ADVISORY — usually fine, noted for awareness",
            .expected => "· EXPECTED (bench/test/scratch) — no action needed",
        };
    }

    /// The head's leading symbol, for the short view's one-line rows.
    pub fn mark(t: Tier) []const u8 {
        return switch (t) {
            .blocking => "▲",
            .caution => "⚠",
            .advisory => "ℹ",
            .expected => "·",
        };
    }

    pub fn key(t: Tier) []const u8 {
        return @tagName(t);
    }
};

/// Throwaway code: a folder named like scratch work anywhere in the path, or a file named
/// like it. Whole names are compared, ignoring case, so a project whose name only contains
/// such a word (`zstrata-bench`) is real code, while its own `bench/` folder is not (Z6).
/// `/` and `\\` both separate, so Windows paths are read the same way.
fn isScratch(file: []const u8) bool {
    const folders = [_][]const u8{
        "tmp",  "temp",  "bench",      "benches",     "benchmark", "benchmarks",
        "test", "tests", "experiment", "experiments",
    };
    var parts = std.mem.tokenizeAny(u8, file, "/\\");
    while (parts.next()) |part| {
        if (parts.peek() == null) {
            // The file itself: `bench.zig`, `experiment.zig`, `foo_test.zig`.
            const stem = if (endsWithIgnoreCase(part, ".zig")) part[0 .. part.len - 4] else part;
            if (endsWithIgnoreCase(stem, "_test")) return true;
            for ([_][]const u8{ "bench", "experiment" }) |w| if (std.ascii.eqlIgnoreCase(stem, w)) return true;
            return false;
        }
        if (std.ascii.startsWithIgnoreCase(part, "scratch")) return true; // scratch, scratchpad
        for (folders) |w| if (std.ascii.eqlIgnoreCase(part, w)) return true;
    }
    return false;
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    std.debug.assert(suffix.len > 0);
    if (suffix.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

/// `severity` is zsnag's own spelling: "error" | "warn" | anything else (info).
/// ast-check findings arrive as "error", which is why they land in `blocking`.
pub fn classify(severity: []const u8, file: []const u8) Tier {
    const base: Tier = if (std.mem.eql(u8, severity, "error"))
        .blocking
    else if (std.mem.eql(u8, severity, "warn"))
        .caution
    else
        .advisory;

    if (base == .advisory and isScratch(file)) return .expected;
    return base;
}
