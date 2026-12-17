// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The open set on disk, split into shards (W16 step A): `open/` beside the book holds one
//! file per scanned source file for the quick check's rows (`f-<hash of the file>.tsv`) and
//! one per project root for the build check's rows (`r-<hash of the root>.tsv`). A hook run
//! reads and writes only the shards of the scopes it records, so its cost no longer grows
//! with every finding open anywhere. Every shard is an ordinary open set (`book.Book`) in the
//! same 11-column form; its rows carry their path, so two keys that hash alike share a file
//! harmlessly (`Scope.covers` filters by path). An emptied shard's file is deleted.
//!
//! The quick check records with `.file` scope and the build check with `.under` scope, never
//! the other way round (zcanon.zig `analyze` / `semanticBlocks`), so each row has one shard.
const std = @import("std");
const book = @import("book.zig");
const semantic = @import("semantic.zig");

pub const dir_name = "open";
/// The single-file open set before the split; renamed to `migrated_name` once split.
pub const legacy_name = "open.tsv";
pub const migrated_name = "open.tsv.migrated";

const Scope = book.Book.Scope;

/// `f-0123456789abcdef.tsv` / `r-…`: FNV-1a 64 of the path as recorded (stable across Zig
/// versions, unlike the hash maps' seeds).
pub fn shardName(buf: *[22]u8, scope: Scope) []const u8 {
    const kind: u8, const key = switch (scope) {
        .file => |f| .{ 'f', f },
        .under => |r| .{ 'r', r },
    };
    const hex = "0123456789abcdef";
    const h = std.hash.Fnv1a_64.hash(key);
    buf[0] = kind;
    buf[1] = '-';
    for (0..16) |i| buf[2 + i] = hex[@as(u4, @truncate(h >> @intCast(60 - 4 * i)))];
    buf[18..22].* = ".tsv".*;
    return buf;
}

/// The scope whose shard holds `rec`, for rows that arrive without one (a split, a migration).
/// A build-check row belongs to its file's project root, found the way the hook finds it; with
/// no root on disk it goes to its file's shard, where `zcanon prune` can still drop it.
pub fn scopeOf(gpa: std.mem.Allocator, io: std.Io, rec: book.Record) !Scope {
    if (std.mem.eql(u8, rec.rule, book.COMPILE_RULE)) {
        if (try semantic.projectRoot(gpa, io, rec.file)) |root| return .{ .under = root };
    }
    return .{ .file = rec.file };
}

pub const Shard = struct {
    name: []const u8,
    /// The shard's text as read: lazily parsed rows borrow it, so it lives as long as the book.
    text: []const u8,
    book: book.Book,
    /// The file was there when read: an emptied shard deletes it, an absent empty one is left.
    existed: bool,
};

pub const Open = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The `open/` folder's path.
    dir: []const u8,
    shards: std.array_hash_map.String(*Shard) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) Open {
        return .{ .gpa = gpa, .io = io, .dir = dir };
    }

    /// The book of `scope`'s shard, read from disk on first use (`lazy`: see `Book.parseLazy`).
    pub fn get(o: *Open, scope: Scope, lazy: bool) !*book.Book {
        var buf: [22]u8 = undefined;
        return &(try o.load(shardName(&buf, scope), lazy)).book;
    }

    fn load(o: *Open, name: []const u8, lazy: bool) !*Shard {
        if (o.shards.get(name)) |s| return s;
        const path = try std.Io.Dir.path.join(o.gpa, &.{ o.dir, name });
        defer o.gpa.free(path);
        var existed = true;
        const text = std.Io.Dir.cwd().readFileAlloc(o.io, path, o.gpa, .unlimited) catch |e| switch (e) {
            error.FileNotFound => blk: {
                existed = false;
                break :blk "";
            },
            else => return e,
        };
        const s = try o.gpa.create(Shard);
        s.* = .{ .name = try o.gpa.dupe(u8, name), .text = text, .book = .init(o.gpa), .existed = existed };
        try if (lazy) s.book.parseLazy(text) else s.book.parse(text);
        try o.shards.put(o.gpa, s.name, s);
        return s;
    }

    /// Read every shard in the folder (the readers: `book open`, `prune`). No folder, no rows.
    pub fn loadAll(o: *Open) !void {
        var dir = std.Io.Dir.cwd().openDir(o.io, o.dir, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer dir.close(o.io);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(o.gpa);
        var it = dir.iterate();
        while (try it.next(o.io)) |entry| {
            if (entry.kind != .file or !isShardName(entry.name)) continue;
            try names.append(o.gpa, try o.gpa.dupe(u8, entry.name));
        }
        // Name order, so every reader sees the rows in the same order on every OS.
        std.mem.sort([]const u8, names.items, {}, lessThan);
        for (names.items) |n| _ = try o.load(n, false);
    }

    /// Add a row to the shard that holds it, unchanged (a split or a migration).
    pub fn add(o: *Open, rec: book.Record) !void {
        const b = try o.get(try scopeOf(o.gpa, o.io, rec), false);
        try b.recs.append(o.gpa, rec);
        b.as_read = false;
    }

    /// Every loaded row, shard by shard in name order, each shard's rows in file order: the
    /// same rows in the same order however the shards were reached (read from disk, or split
    /// in memory). A borrowed view for the reports; the slice is the caller's.
    pub fn records(o: *const Open, gpa: std.mem.Allocator) ![]book.Record {
        const names = try gpa.dupe([]const u8, o.shards.keys());
        defer gpa.free(names);
        std.mem.sort([]const u8, names, {}, lessThan);
        var all: std.ArrayList(book.Record) = .empty;
        for (names) |n| try all.appendSlice(gpa, o.shards.get(n).?.book.recs.items);
        return all.toOwnedSlice(gpa);
    }

    /// The loaded books, for callers that change rows in place (`prune`). A caller that
    /// removes rows clears that book's `as_read`.
    pub fn books(o: *Open) []*Shard {
        return o.shards.values();
    }

    /// Write each shard this run changed; delete the file of a shard left empty. `write_file`
    /// is the caller's atomic write (zcanon's `writeBook` shape: path, book).
    pub fn save(o: *Open, ctx: anytype, comptime write_file: anytype) !void {
        for (o.shards.values()) |s| {
            const empty = s.book.recs.items.len == 0;
            if (empty and !s.existed) continue;
            if (!empty and s.book.as_read) continue;
            const path = try std.Io.Dir.path.join(o.gpa, &.{ o.dir, s.name });
            defer o.gpa.free(path);
            if (empty) {
                std.Io.Dir.cwd().deleteFile(o.io, path) catch |e| switch (e) {
                    error.FileNotFound => {},
                    else => return e,
                };
                s.existed = false;
            } else {
                try write_file(ctx, &s.book, path);
                s.existed = true;
                s.book.as_read = true;
            }
        }
    }
};

fn isShardName(name: []const u8) bool {
    return name.len == 22 and (name[0] == 'f' or name[0] == 'r') and name[1] == '-' and std.mem.endsWith(u8, name, ".tsv");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
