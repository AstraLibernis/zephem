// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const man = @import("zephem").manifest;

test "sha256Hex is the known empty-input digest" {
    const hex = man.sha256Hex("");
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &hex,
    );
}

/// A stage with `nodes` (manifested) and `PINNED` (not), plus a destination holding an older map.
fn installFixture(tmp: *std.testing.TmpDir) !void {
    const io = std.testing.io;
    for ([_][]const u8{ "stage/extracted", "dest/extracted" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/extracted/nodes.tsv", .data = "new nodes\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/extracted/edges.tsv", .data = "new edges\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/PINNED", .data = "zig new\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dest/extracted/nodes.tsv", .data = "old nodes\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dest/extracted/edges.tsv", .data = "old edges\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dest/SHA256SUMS", .data = "old manifest\n" });
}

test "install: the manifest describes exactly the installed files" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try installFixture(&tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const stage = try std.Io.Dir.path.join(a, &.{ root, "stage" });
    const dest = try std.Io.Dir.path.join(a, &.{ root, "dest" });

    const names = [_][]const u8{ "extracted/nodes.tsv", "extracted/edges.tsv" };
    try man.install(io, a, stage, dest, &names, &.{"PINNED"}, "SHA256SUMS");

    const recs = try man.parse(a, try tmp.dir.readFileAlloc(io, "dest/SHA256SUMS", a, .unlimited));
    try std.testing.expectEqual(names.len, recs.len);
    for (names) |n| {
        const on_disk = try man.sha256File(io, a, try std.Io.Dir.path.join(a, &.{ dest, n }));
        try std.testing.expectEqualStrings(&on_disk, man.hexFor(recs, n).?);
    }
    try std.testing.expectEqualStrings("new nodes\n", try tmp.dir.readFileAlloc(io, "dest/extracted/nodes.tsv", a, .unlimited));
    try std.testing.expectEqualStrings("zig new\n", try tmp.dir.readFileAlloc(io, "dest/PINNED", a, .unlimited));
}

test "install: one that stops part way leaves no manifest, never the old one (G7)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try installFixture(&tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const stage = try std.Io.Dir.path.join(a, &.{ root, "stage" });
    const dest = try std.Io.Dir.path.join(a, &.{ root, "dest" });

    // The manifested files are replaced; then a staged file that is missing stops the install,
    // the way a kill or a full disk would, before the new manifest goes in.
    const names = [_][]const u8{ "extracted/nodes.tsv", "extracted/edges.tsv" };
    try std.testing.expectError(error.FileNotFound, man.install(io, a, stage, dest, &names, &.{"gone"}, "SHA256SUMS"));

    try std.testing.expectEqualStrings("new nodes\n", try tmp.dir.readFileAlloc(io, "dest/extracted/nodes.tsv", a, .unlimited));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "dest/SHA256SUMS", .{}));
}

test "install: a stage that cannot be hashed changes nothing" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try installFixture(&tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const stage = try std.Io.Dir.path.join(a, &.{ root, "stage" });
    const dest = try std.Io.Dir.path.join(a, &.{ root, "dest" });

    const names = [_][]const u8{ "extracted/nodes.tsv", "extracted/gone.tsv" };
    try std.testing.expectError(error.FileNotFound, man.install(io, a, stage, dest, &names, &.{}, "SHA256SUMS"));

    try std.testing.expectEqualStrings("old nodes\n", try tmp.dir.readFileAlloc(io, "dest/extracted/nodes.tsv", a, .unlimited));
    try std.testing.expectEqualStrings("old manifest\n", try tmp.dir.readFileAlloc(io, "dest/SHA256SUMS", a, .unlimited));
}

test "parse manifest lines (two-space separator) and hexFor lookup" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text =
        "aaaa  data/std/extracted/nodes.tsv\n" ++
        "bbbb  data/std/derived/index.tsv\n";
    const recs = try man.parse(a, text);
    try std.testing.expectEqual(@as(usize, 2), recs.len);
    try std.testing.expectEqualStrings("aaaa", man.hexFor(recs, "data/std/extracted/nodes.tsv").?);
    try std.testing.expectEqualStrings("bbbb", man.hexFor(recs, "data/std/derived/index.tsv").?);
    try std.testing.expectEqual(@as(?[]const u8, null), man.hexFor(recs, "nope"));
}
