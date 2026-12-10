// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zephem — one binary, many subcommands. Pointed at Zig's std, it regenerates and self-checks
//! the queryable map, and serves lookups over it. This dispatcher builds the ambient `Ctx`
//! (allocator · io · env) and hands off to the subcommand. Everything is built BY Zig: `build.zig`
//! exposes `zig build std/depth/overlays/docs/lookup/verify/depth-check/test/smoke` over
//! this binary.
const std = @import("std");
const stdio = @import("stdio.zig");
const Ctx = @import("ctx.zig").Ctx;
const cmd_std = @import("cmd/std.zig");
const cmd_depth = @import("cmd/depth.zig");
const cmd_overlays = @import("cmd/overlays.zig");
const cmd_docs = @import("docs.zig");
const cmd_lookup = @import("lookup.zig");
const cmd_test = @import("cmd/test.zig");
const cmd_deps = @import("cmd/deps.zig");
const cmd_datasheet = @import("cmd/datasheet.zig");
const cmd_regen = @import("cmd/regen.zig");
const zlook = @import("zlook.zig");
const zmap = @import("zmap.zig");
const Outcome = @import("query.zig").Outcome;
const argv = @import("args.zig");

const usage =
    \\zephem <command> [args]
    \\
    \\  regen      regenerate the map and every output, in order, with each step's time
    \\  std        regenerate the core std map (parse + index + verify + manifest)
    \\  depth      run the L5 reflection sweep (slow)
    \\  overlays   rebuild the derived overlays
    \\  datasheet  write the map's datasheet: every declaration, one page per module
    \\  docs       regenerate the markdown docs from templates/
    \\  deps       map a project's dependencies so look/map cover them
    \\  lookup     bake the denormalized lookup table zlook searches
    \\  look       keyword-search the map (SIMD)
    \\  map        browse the map: find / show / doc
    \\  test       run the query smoke battery
    \\
    \\  every command takes -h/--help
    \\
;

pub fn main(init: std.process.Init) !void {
    // The process arena std sets up for `main`; it is freed at exit.
    const arena = init.arena.allocator();

    const c = Ctx{ .a = arena, .io = init.io, .env = init.environ_map };
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) argv.usageError(c, "", .{}, usage);
    const cmd = args[1];
    if (argv.isHelp(cmd) or std.mem.eql(u8, cmd, "help")) return argv.printHelp(c, usage);
    const rest = args[2..];
    dispatch(c, cmd, rest) catch |err| argv.couldNotRun(c, cmd, err);
}

fn dispatch(c: Ctx, cmd: []const u8, rest: []const []const u8) !void {
    if (std.mem.eql(u8, cmd, "regen")) return cmd_regen.run(c, rest);
    if (std.mem.eql(u8, cmd, "std")) return cmd_std.run(c, rest);
    if (std.mem.eql(u8, cmd, "depth")) return cmd_depth.run(c, rest);
    if (std.mem.eql(u8, cmd, "overlays")) return cmd_overlays.run(c, rest);
    if (std.mem.eql(u8, cmd, "docs")) return cmd_docs.run(c, rest);
    if (std.mem.eql(u8, cmd, "datasheet")) return cmd_datasheet.run(c, rest);
    if (std.mem.eql(u8, cmd, "lookup")) return cmd_lookup.run(c, rest);
    if (std.mem.eql(u8, cmd, "deps")) return cmd_deps.run(c, rest);
    if (std.mem.eql(u8, cmd, "look")) return runWithStdout(c, zlook.run, rest);
    if (std.mem.eql(u8, cmd, "map")) return runWithStdout(c, zmap.run, rest);
    if (std.mem.eql(u8, cmd, "test")) return cmd_test.run(c, rest);
    argv.usageError(c, "zephem: unknown command: {s}\n\n", .{cmd}, usage); // G9
}

/// Run a query subcommand that writes to a caller-supplied writer, wiring it to stdout, and
/// turn its outcome into an EXIT CODE.
///
/// Every query used to exit 0 — a hit, a miss, a garbage path, and "the lookup table does not
/// exist at all" were indistinguishable to any caller. A consumer could not tell "no results"
/// from "this tool is not working", which for a map that claims to be the sole source of std
/// truth is the difference between an answer and a silent absence of one.
///   0 hit · 1 miss · 2 usage · 3 map/table unavailable
fn runWithStdout(c: Ctx, comptime f: fn (Ctx, []const []const u8, *std.Io.Writer) anyerror!Outcome, args: []const []const u8) !void {
    var buf: [1 << 16]u8 = undefined;
    var ow = stdio.stdout().writerStreaming(c.io, &buf);
    const outcome = try f(c, args, &ow.interface);
    try ow.interface.flush();
    if (outcome != .hit) std.process.exit(outcome.code());
}
