// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! depth/warm.zig — kept-running compilers for the sweep's analyse-only checks (lab E73, E74).
//! A fresh `zig build-obj -fno-emit-bin` pays a fixed start-up (re-analysing std) before it
//! looks at the file; one compiler kept running with `-fincremental --listen=-` re-checks an
//! edited file without it (timings in the lab book). Each lane takes one compiler from the
//! pool, rewrites that compiler's root file, sends `update` (std/zig/Client.zig) and reads messages until the `error_bundle`
//! that ends every update (std/zig/Server.zig; empty on success). The bundle is rendered as the
//! CLI would print it, so a check returns the same `proc.Output` a fresh compile does.
const std = @import("std");
const Io = std.Io;
const proc = @import("../proc.zig");
const util = @import("../util.zig");
/// Every analyse check, warm or cold, asks for this deep a reference trace, so an error inside
/// std leads back to the generated function that reached it (the pre-sweep round-1 self-test,
/// lab E80) and both engines render the same text. It only adds lines after each error; the
/// first error line, which every poison reason is taken from, is unchanged.
pub const proc_ref_trace = "-freference-trace=200";

/// One kept-running compiler and the root file it watches.
pub const Warm = struct {
    child: std.process.Child = undefined,
    /// Fresh per start: a killed compiler's pending read still points into the old ones (stop).
    buf: *Io.File.MultiReader.Buffer(2) = undefined,
    mr: *Io.File.MultiReader = undefined,
    file: []const u8 = "",
    /// Its own local cache, so lanes' incremental compilers never share state.
    cache: []const u8 = "",
    /// The job it is warm for (Pool.check); "" before its first.
    job: []const u8 = "",
    alive: bool = false,

    fn start(w: *Warm, io: Io, zig_exe: []const u8) !void {
        const pa = std.heap.page_allocator; // zsnag:ok — R009: called from any lane
        w.buf = try pa.create(Io.File.MultiReader.Buffer(2));
        w.mr = try pa.create(Io.File.MultiReader);
        w.child = try std.process.spawn(io, .{
            .argv = &.{ zig_exe, "build-obj", "-fno-emit-bin", proc_ref_trace, "-fincremental", "--cache-dir", w.cache, "--listen=-", w.file },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        w.mr.init(pa, io, w.buf.toStreams(), &.{ w.child.stdout.?, w.child.stderr.? });
        w.alive = true;
    }

    fn stop(w: *Warm, io: Io) void {
        if (!w.alive) return;
        w.alive = false;
        // Kill, and leave the pipe reader to process exit (two small buffers per compiler). Its
        // `deinit` cancels the pending pipe read, and on Windows that never returned, before or
        // after `kill`; asking the compiler to exit (`exit` + stdin closed) and draining to the
        // end worked for one compiler of two, the other stayed up until killed (lab E75, open).
        w.child.kill(io);
    }

    fn send(w: *Warm, io: Io, tag: std.zig.Client.Message.Tag) !void {
        var fw = w.child.stdin.?.writer(io, &.{});
        fw.interface.writeStruct(std.zig.Client.Message.Header{ .tag = tag, .bytes_len = 0 }, .little) catch return fw.err.?;
    }

    /// Analyse `body` as this compiler's root file. exit 0 clean, 1 with the rendered errors in
    /// `stderr`, 124 on timeout (the compiler is killed; the next check starts a new one).
    /// error.Crashed when the compiler died mid-update: the caller falls back to a fresh compile.
    fn check(w: *Warm, a: std.mem.Allocator, io: Io, zig_exe: []const u8, body: []const u8, timeout_s: u32) !proc.Output {
        try util.writeFile(io, w.file, body);
        if (!w.alive) try w.start(io, zig_exe);
        errdefer w.stop(io);
        try w.send(io, .update);
        const dur = Io.Clock.Duration{ .raw = Io.Duration.fromSeconds(@intCast(timeout_s)), .clock = .awake }; // zsnag:ok — R007: u32 seconds always fit
        const deadline = (Io.Timeout{ .duration = dur }).toDeadline(io);
        var client: std.zig.Client = .{ .in = w.mr.reader(0), .out = undefined };
        while (true) {
            const header = client.receiveMessageWithMultiReader(w.mr, deadline) catch |err| switch (err) {
                error.Timeout => {
                    w.stop(io);
                    return .{ .exit_code = 124, .stdout = "", .stderr = "" };
                },
                error.EndOfStream => return error.Crashed,
                else => |e| return e,
            };
            const msg = client.in.take(header.bytes_len) catch return error.Crashed;
            if (header.tag != .error_bundle) continue; // zig_version, emit_digest, …
            var eb = try std.zig.Server.allocErrorBundle(a, msg);
            if (eb.errorMessageCount() == 0) return .{ .exit_code = 0, .stdout = "", .stderr = "" };
            var aw: Io.Writer.Allocating = .init(a);
            try eb.renderToWriter(.{}, &aw.writer);
            return .{ .exit_code = 1, .stdout = "", .stderr = aw.written() };
        }
    }
};

/// One compiler per lane, started on first use and kept until `deinit`.
pub const Pool = struct {
    slots: []Warm,
    busy: []std.atomic.Value(bool),

    pub fn init(a: std.mem.Allocator, lanes: usize, scratch_dir: []const u8) !Pool {
        const p: Pool = .{ .slots = try a.alloc(Warm, lanes), .busy = try a.alloc(std.atomic.Value(bool), lanes) };
        for (p.slots, p.busy, 0..) |*s, *b, k| {
            s.* = .{
                .file = try a.print("{s}/x-warm-{d}.zig", .{ scratch_dir, k }),
                .cache = try a.print("{s}/warm-cache-{d}", .{ scratch_dir, k }),
            };
            b.* = .init(false);
        }
        return p;
    }

    pub fn deinit(p: Pool, io: Io) void {
        for (p.slots) |*s| s.stop(io);
    }

    /// Analyse `body` on a free compiler. `file` is set to the root file it was written to (the
    /// error locations name it). Falls back to a fresh compile if the kept one crashes.
    ///
    /// `job` names the work (the probe, or one rescued container): a compiler keeps everything it
    /// has analysed, and in a full sweep one carried from job to job got several times slower per
    /// check (lab E77), so a compiler moving to another job is restarted, and a check
    /// prefers a free compiler already on its job.
    pub fn check(p: Pool, a: std.mem.Allocator, io: Io, zig_exe: []const u8, job: []const u8, body: []const u8, timeout_s: u32, file: *[]const u8) !proc.Output {
        const k = p.take(job);
        defer p.busy[k].store(false, .release);
        const w = &p.slots[k];
        if (!std.mem.eql(u8, w.job, job)) {
            w.stop(io);
            w.job = try std.heap.page_allocator.dupe(u8, job); // zsnag:ok — R009: any lane; a few dozen jobs per sweep
        }
        file.* = w.file;
        return w.check(a, io, zig_exe, body, timeout_s) catch |err| switch (err) {
            error.Crashed => proc.runTimed(a, io, &.{ zig_exe, "build-obj", "-fno-emit-bin", proc_ref_trace, w.file }, timeout_s),
            else => |e| return e,
        };
    }

    fn take(p: Pool, job: []const u8) usize {
        while (true) {
            // a slot's `job` is only read while holding it (its holder may be rewriting it)
            for (p.busy, p.slots, 0..) |*b, s, k| {
                if (b.cmpxchgStrong(false, true, .acquire, .monotonic) != null) continue;
                if (std.mem.eql(u8, s.job, job)) return k;
                b.store(false, .release);
            }
            for (p.busy, 0..) |*b, k| {
                if (b.cmpxchgStrong(false, true, .acquire, .monotonic) == null) return k;
            }
            std.Thread.yield() catch {}; // zsnag:ok — lanes never outnumber slots; only a spurious race lands here
        }
    }
};

/// Whether a batched sweep uses kept-running compilers (default; `zephem depth --cold` turns it
/// off to re-prove the fresh-compiler engine gives the same bytes).
pub var enabled = true;
/// The pool of the sweep in progress (set and cleared by `depth.sweep`).
pub var pool: ?Pool = null;
