// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Argument validation shared by every subcommand.
//!
//! Each subcommand used to parse its flags with an `if / else if` chain and NO final `else`, so
//! an unrecognised argument was silently discarded and execution continued into the action.
//! `zephem std --help` therefore performed a full map regeneration and `zephem depth --help`
//! started the multi-minute reflection sweep — five of the eight subcommands are destructive if
//! they proceed. A help flag must never be the most expensive operation the tool can do.
//!
//! Exit codes, the same for every command:
//!   0  done (a query found something)
//!   1  a check failed, or a query found nothing
//!   2  usage error
//!   3  could not run (the map or a file it needs is missing or unreadable, the toolchain does
//!      not match, a step failed) — never "nothing found"
const std = @import("std");
const stdio = @import("stdio.zig");
const Ctx = @import("ctx.zig").Ctx;

pub const exit_check_failed: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_could_not_run: u8 = 3;

/// The command could not run: `zephem <what>: ✗ <message>` on stderr, exit 3.
pub fn unavailable(c: Ctx, comptime fmt: []const u8, fmt_args: anytype) noreturn {
    var buf: [4096]u8 = undefined;
    var w = stdio.stderr().writerStreaming(c.io, &buf);
    w.interface.print(fmt, fmt_args) catch {}; // zsnag:ok — stderr before exit(3); if it cannot be written there is nowhere left to report
    w.interface.flush() catch {}; // zsnag:ok — stderr before exit(3); if it cannot be written there is nowhere left to report
    std.process.exit(exit_could_not_run);
}

/// The one handler for an error that escapes a command (E7): name the command and the error,
/// with what usually causes it, and exit 3. Before, `main` returned the error, the runtime
/// printed a bare `error: IsDir` and exited 1, which for `look`/`map` means "nothing matched".
pub fn couldNotRun(c: Ctx, cmd: []const u8, err: anyerror) noreturn {
    const hint: []const u8 = switch (err) {
        error.FileNotFound => " — a file or folder it needs is missing (has `zephem std` been run? does $ZEPHEM_DATA point at a map folder?)",
        error.AccessDenied, error.PermissionDenied => " — a file it needs cannot be opened (permissions, or a program holding it)",
        error.IsDir, error.NotDir => " — a path it reads or writes is a folder where a file is expected, or the other way round",
        error.OutOfMemory => " — out of memory",
        error.NoSpaceLeft => " — the disk is full",
        else => "",
    };
    unavailable(c, "zephem {s}: ✗ could not run: {s}{s}\n", .{ cmd, @errorName(err), hint });
}

pub fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

/// True if any argument asks for help, having printed `usage` to stdout.
///
/// Returns a bool rather than exiting. Calling `std.process.exit(0)` from here was actively
/// dangerous: in a test binary it exits the TEST RUNNER with status 0, so `zig build test`
/// reads success while every remaining test silently vanishes. A false pass is the worst
/// failure mode a test helper can have. Exiting is `main`'s job.
pub fn helpRequested(c: Ctx, args: []const []const u8, usage: []const u8) !bool {
    for (args) |a| {
        if (!isHelp(a)) continue;
        try printHelp(c, usage);
        return true;
    }
    return false;
}

/// Asked-for help is a success: `usage` to stdout. Only a usage ERROR goes to stderr.
pub fn printHelp(c: Ctx, usage: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = stdio.stdout().writerStreaming(c.io, &buf);
    try w.interface.writeAll(usage);
    try w.interface.flush();
}

/// Consume the value that must follow `flag`, or reject.
///
/// Every `--flag VALUE` handler used to be `i += 1; if (i < args.len) …` with NO else — so an
/// omitted value meant the flag was consumed, forgotten, and the ACTION RAN WITH DEFAULTS.
/// `zephem depth --jobs` started the sweep on every core; `zephem depth --only` — the flag whose
/// entire purpose is to avoid the multi-minute sweep — started the sweep. That is the same
/// hazard this module was written to close, wearing a different hat.
/// The next argument being another flag is a missing value too (G10): `depth --only --commit`
/// must not reflect a container named `--commit`.
pub fn value(c: Ctx, args: []const []const u8, i: *usize, flag: []const u8, usage: []const u8) []const u8 {
    i.* += 1;
    if (i.* >= args.len or std.mem.startsWith(u8, args[i.*], "--") or isHelp(args[i.*]))
        usageError(c, "zephem: {s} requires a value\n\n", .{flag}, usage);
    return args[i.*];
}

/// Parse a required numeric flag value, rejecting a non-number instead of silently keeping the
/// default — `zephem look parse --limit notanumber` used to print the default 12 hits.
pub fn intValue(c: Ctx, comptime T: type, args: []const []const u8, i: *usize, flag: []const u8, usage: []const u8) T {
    const raw = value(c, args, i, flag, usage);
    return std.fmt.parseInt(T, raw, 10) catch
        usageError(c, "zephem: {s} expects a number, got: {s}\n\n", .{ flag, raw }, usage);
}

/// A diagnostic line to STDERR. Misses, error-usage and unavailability are not results:
/// `zephem look x > out.txt` used to write "no lookup entry matches: x" into the data file.
/// A miss now leaves stdout empty, like grep.
pub fn diag(c: Ctx, comptime fmt: []const u8, fmt_args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w = stdio.stderr().writerStreaming(c.io, &buf);
    try w.interface.print(fmt, fmt_args);
    try w.interface.flush();
}

/// Reject an argument the subcommand did not consume. Exits 2 with usage.
pub fn reject(c: Ctx, arg: []const u8, usage: []const u8) noreturn {
    usageError(c, "zephem: unrecognised argument: {s}\n\n", .{arg}, usage);
}

/// The one way a usage error ends: the message, then `usage`, to stderr; exit 2.
pub fn usageError(c: Ctx, comptime fmt: []const u8, fmt_args: anytype, usage: []const u8) noreturn {
    var buf: [4096]u8 = undefined;
    var w = stdio.stderr().writerStreaming(c.io, &buf);
    w.interface.print(fmt, fmt_args) catch {}; // zsnag:ok — stderr before exit(2); if it cannot be written there is nowhere left to report
    w.interface.writeAll(usage) catch {}; // zsnag:ok — stderr before exit(2); if it cannot be written there is nowhere left to report
    w.interface.flush() catch {}; // zsnag:ok — stderr before exit(2); if it cannot be written there is nowhere left to report
    std.process.exit(exit_usage);
}
