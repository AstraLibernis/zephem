// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Host-OS independence: the same Zig must produce the same map rows whether zephem runs on
//! Linux or Windows. Each fix is tested with a Linux-shaped input (must stay unchanged) and the
//! Windows-shaped one (must normalize to the Linux result).
const std = @import("std");
const tc = @import("zephem").toolchain;
const depth = @import("zephem").depth;

test "normReason: Linux error lines normalize as before" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const sd = "/home/dev/.local/zig-0.17.1/lib/std";
    const rf = ".zig-cache/zephem-depth/scratch/r-8.zig";
    try std.testing.expectEqualStrings(
        "std/lang.zig:1165:29: error: disabled due to miscompilations",
        depth.normReason(a, "/home/dev/.local/zig-0.17.1/lib/std/lang.zig:1165:29: error: disabled due to miscompilations", sd, rf),
    );
    try std.testing.expectEqualStrings(
        "<gen>: error: 'State' is not marked 'pub'",
        depth.normReason(a, ".zig-cache/zephem-depth/scratch/r-8.zig:37:55: error: 'State' is not marked 'pub'", sd, rf),
    );
}

test "normReason: Windows error lines give the Linux rows; the message is untouched" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const sd = "C:\\Users\\me\\.local\\zig-0.17.1\\lib\\std";
    const rf = ".zig-cache\\zephem-depth\\scratch/r-8.zig"; // joined native, then `/r-N.zig` appended
    try std.testing.expectEqualStrings(
        "std/Build/Cache.zig:12:3: error: expected '\\n'",
        depth.normReason(a, "C:\\Users\\me\\.local\\zig-0.17.1\\lib\\std\\Build\\Cache.zig:12:3: error: expected '\\n'", sd, rf),
    );
    try std.testing.expectEqualStrings(
        "<gen>: error: 'State' is not marked 'pub'",
        depth.normReason(a, ".zig-cache\\zephem-depth\\scratch\\r-8.zig:37:55: error: 'State' is not marked 'pub'", sd, rf),
    );
}

test "normReason: the generated file's own struct name is ours, written '<gen>' on both hosts" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const want = "std/Build.zig:1996:33: error: root source file struct '<gen>' has no member named 'dependencies'";
    try std.testing.expectEqualStrings(want, depth.normReason(a, "/home/dev/zig/lib/std/Build.zig:1996:33: error: root source file struct 'x-2-6-7' has no member named 'dependencies'", "/home/dev/zig/lib/std", ".zig-cache/zephem-depth/scratch/x-2-6-7.zig"));
    try std.testing.expectEqualStrings(want, depth.normReason(a, "C:\\zig\\lib\\std\\Build.zig:1996:33: error: root source file struct 'x-warm-3' has no member named 'dependencies'", "C:\\zig\\lib\\std", ".zig-cache\\zephem-depth\\scratch/x-warm-3.zig"));
    // a quoted name that is not the generated file's stays as the compiler wrote it
    try std.testing.expectEqualStrings("<gen>: error: 'x-2-6-7' is not marked 'pub'", depth.normReason(a, ".zig-cache/zephem-depth/scratch/x-1-1-1.zig:3:4: error: 'x-2-6-7' is not marked 'pub'", "/z/lib/std", ".zig-cache/zephem-depth/scratch/x-1-1-1.zig"));
}

test "scanField reads plain `zig env` fields (Linux-style paths, no escapes)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const zon =
        \\.{
        \\    .zig_exe = "/home/dev/.local/zig-0.17.1/zig",
        \\    .std_dir = "/home/dev/.local/zig-0.17.1/lib/std",
        \\    .version = "0.17.1",
        \\    .target = "x86_64-linux.6.12...6.12-gnu.2.41",
        \\}
    ;
    try std.testing.expectEqualStrings("/home/dev/.local/zig-0.17.1/lib/std", (try tc.scanField(a, zon, "std_dir")).?);
    try std.testing.expectEqualStrings("0.17.1", (try tc.scanField(a, zon, "version")).?);
    try std.testing.expectEqualStrings("x86_64-linux.6.12...6.12-gnu.2.41", (try tc.scanField(a, zon, "target")).?);
    try std.testing.expect((try tc.scanField(a, zon, "missing")) == null);
}

test "scanField decodes ZON escapes (Windows `zig env` paths)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // A multiline literal is raw: the ZON below holds `\\` and `\"` exactly as `zig env` prints them.
    const zon =
        \\.{
        \\    .std_dir = "C:\\Users\\me\\zig\\lib\\std",
        \\    .odd = "say \"hi\"",
        \\}
    ;
    try std.testing.expectEqualStrings("C:\\Users\\me\\zig\\lib\\std", (try tc.scanField(a, zon, "std_dir")).?);
    try std.testing.expectEqualStrings("say \"hi\"", (try tc.scanField(a, zon, "odd")).?);
}

test "each OS reads its own map: data/std, or data/std-windows" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("ZEPHEM_HOME", "root");
    const c: @import("zephem").ctx.Ctx = .{ .a = a, .io = std.testing.io, .env = &env };
    const windows = @import("builtin").os.tag == .windows;
    const data = try @import("zephem").vars.dataDir(c);
    try std.testing.expectEqualStrings(if (windows) "std-windows" else "std", std.Io.Dir.path.basename(data));
    // The docs always describe the Linux map, whichever OS renders them.
    try std.testing.expectEqualStrings("std", std.Io.Dir.path.basename(try @import("zephem").vars.docsDataDir(c)));
    // G3: and whatever $ZEPHEM_DATA says. The documents are written into the repository, so
    // they describe the repository's map, never another one the caller is pointing queries at.
    try env.put("ZEPHEM_DATA", "elsewhere/othermap");
    try std.testing.expectEqualStrings("othermap", std.Io.Dir.path.basename(try @import("zephem").vars.dataDir(c)));
    const docs_dir = try @import("zephem").vars.docsDataDir(c);
    try std.testing.expectEqualStrings("std", std.Io.Dir.path.basename(docs_dir));
    try std.testing.expect(std.mem.startsWith(u8, docs_dir, "root"));
}

test "scanField: an unterminated value is absent, not a crash" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expect((try tc.scanField(ar.allocator(), ".{ .std_dir = \"C:\\\\x", "std_dir")) == null);
}
