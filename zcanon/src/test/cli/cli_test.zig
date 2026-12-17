// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");
const testing = std.testing;
const h = @import("harness.zig");

const clean_zig = "const std = @import(\"std\");\npub fn add(a: u8, b: u8) u8 {\n    return a + b;\n}\n";
const book_header = "first_ts\tlast_ts\thits\tzig_version\tfile\trule\tseverity\tline\tcol\tmessage\tsnippet";
const dirty_zig = "const std = @import(\"std\");\npub fn f() void {\n    const n = foo() catch unreachable;\n    _ = n;\n}\n";

fn box(name: []const u8) !h.Sandbox {
    return h.Sandbox.init(testing.allocator, name);
}

// ---- install / status / uninstall ------------------------------------------

test "cli: install writes the hook and status reports it" {
    var s = try box("install");
    defer s.deinit();
    _ = try s.write("settings.json", "{\"theme\":\"dark\"}");

    const inst = try s.zcanon(&.{"install"});
    try testing.expectEqual(@as(u8, 0), inst.code);

    const st = try s.zcanon(&.{"status"});
    try testing.expect(st.outContains("installed in settings: true"));
    try testing.expect(st.outContains("runtime state: enabled"));

    // The user's own key survives, and a backup was taken.
    const text = try s.read("settings.json");
    try testing.expect(std.mem.find(u8, text, "\"theme\"") != null);
    try testing.expect(std.mem.find(u8, text, "zcanon-zig-hook") != null);
    try testing.expect(s.exists("settings.json.bak"));
}

test "cli: uninstall removes only our entry" {
    var s = try box("uninstall");
    defer s.deinit();
    _ = try s.write("settings.json",
        \\{"theme":"dark","hooks":{"PostToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"other"}]}]}}
    );

    _ = try s.zcanon(&.{"install"});
    const un = try s.zcanon(&.{"uninstall"});
    try testing.expectEqual(@as(u8, 0), un.code);
    try testing.expect(un.outContains("hook removed"));

    const text = try s.read("settings.json");
    try testing.expect(std.mem.find(u8, text, "zcanon-zig-hook") == null);
    try testing.expect(std.mem.find(u8, text, "\"other\"") != null); // foreign hook intact
    try testing.expect(std.mem.find(u8, text, "\"theme\"") != null);
}

test "cli: install is idempotent across repeated runs" {
    var s = try box("idempotent");
    defer s.deinit();
    _ = try s.write("settings.json", "{}");
    _ = try s.zcanon(&.{"install"});
    _ = try s.zcanon(&.{"install"});
    _ = try s.zcanon(&.{"install"});

    // Exactly one occurrence of the marker.
    const text = try s.read("settings.json");
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.findPos(u8, text, i, "zcanon-zig-hook")) |at| : (i = at + 1) n += 1;
    try testing.expectEqual(@as(usize, 1), n);
}

test "cli: status on a fresh sandbox reports not installed" {
    var s = try box("fresh-status");
    defer s.deinit();
    const st = try s.zcanon(&.{"status"});
    try testing.expectEqual(@as(u8, 0), st.code);
    try testing.expect(st.outContains("installed in settings: false"));
}

// ---- the hook --------------------------------------------------------------

test "cli: the hook reports findings and records them" {
    var s = try box("hook-findings");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);

    const r = try s.hook(f);
    try testing.expectEqual(@as(u8, 0), r.code); // PostToolUse must never exit non-zero
    const ctx = (try h.additionalContext(s.gpa(), r.stdout)).?;
    try testing.expect(std.mem.find(u8, ctx, "⚠ [R004] 3:") != null);
    try testing.expect(std.mem.find(u8, ctx, "CORRECTNESS RISK") == null); // short view

    const bookfile = try s.read("config/book.tsv");
    try testing.expect(std.mem.find(u8, bookfile, "R004") != null);
}

test "cli: view full switches the hook to the full layout, and back" {
    var s = try box("hook-view");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);

    try testing.expectEqual(@as(u8, 0), (try s.zcanon(&.{ "view", "full" })).code);
    const full = (try h.additionalContext(s.gpa(), (try s.hook(f)).stdout)).?;
    try testing.expect(std.mem.find(u8, full, "CORRECTNESS RISK") != null);

    try testing.expectEqual(@as(u8, 0), (try s.zcanon(&.{ "view", "short" })).code);
    const short = (try h.additionalContext(s.gpa(), (try s.hook(f)).stdout)).?;
    try testing.expect(std.mem.find(u8, short, "CORRECTNESS RISK") == null);
    try testing.expectEqual(@as(u8, 2), (try s.zcanon(&.{ "view", "wide" })).code);
}

test "cli: a clean file produces no output at all" {
    var s = try box("hook-clean");
    defer s.deinit();
    // Without zephem's table the hook rightly says the map rules did not run.
    std.Io.Dir.cwd().access(s.io, try h.zephemLookup(s.gpa()), .{}) catch return error.SkipZigTest;
    const f = try s.write("t.zig", clean_zig);
    const r = try s.hook(f);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqual(@as(?[]const u8, null), try h.additionalContext(s.gpa(), r.stdout));
}

test "cli: a non-.zig file is ignored" {
    var s = try box("hook-nonzig");
    defer s.deinit();
    const f = try s.write("notes.md", "# hello\n");
    const r = try s.hook(f);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqual(@as(?[]const u8, null), try h.additionalContext(s.gpa(), r.stdout));
}

test "cli: a malformed payload is survived, not crashed on" {
    var s = try box("hook-badpayload");
    defer s.deinit();
    for ([_][]const u8{ "not json", "{}", "[1,2,3]", "" }) |p| {
        const r = try s.zcanonStdin(&.{"hook"}, p);
        try testing.expectEqual(@as(u8, 0), r.code);
    }
}

test "cli: disable silences the hook without touching settings" {
    var s = try box("hook-disable");
    defer s.deinit();
    _ = try s.write("settings.json", "{}");
    _ = try s.zcanon(&.{"install"});
    const before = try s.read("settings.json");

    _ = try s.zcanon(&.{"disable"});
    const st = try s.zcanon(&.{"status"});
    try testing.expect(st.outContains("runtime state: disabled"));

    const f = try s.write("t.zig", dirty_zig);
    const r = try s.hook(f);
    try testing.expectEqual(@as(?[]const u8, null), try h.additionalContext(s.gpa(), r.stdout));

    // settings.json is byte-identical: the off switch is a flag file, not an edit.
    try testing.expectEqualStrings(before, try s.read("settings.json"));

    _ = try s.zcanon(&.{"enable"});
    const r2 = try s.hook(f);
    try testing.expect((try h.additionalContext(s.gpa(), r2.stdout)) != null);
}

test "cli: re-saving an unchanged file is one occurrence, not three" {
    var s = try box("hook-hits");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);
    _ = try s.hook(f);
    _ = try s.hook(f);
    _ = try s.hook(f);

    // Three saves of the same unchanged file: the mistake was made once. (Two mistakes here:
    // R004 plus an ast-check error for the undeclared `foo`.)
    const history = try s.read("config/book.tsv");
    try testing.expect(std.mem.startsWith(u8, history, "rule\tseverity\tcount"));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, history, "\n"), '\n');
    _ = lines.next(); // header
    var rows: usize = 0;
    while (lines.next()) |line| {
        rows += 1;
        var col = std.mem.splitScalar(u8, line, '\t');
        _ = col.next(); // rule
        _ = col.next(); // severity
        try testing.expectEqualStrings("1", col.next().?); // count
    }
    try testing.expectEqual(@as(usize, 2), rows);
    // The open set saw each finding on all three saves.
    try testing.expect(std.mem.find(u8, try s.readOpen(), "\t3\t") != null);
}

test "cli: fixing a mistake keeps it in the book; making it again counts +1" {
    var s = try box("hook-again");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);
    _ = try s.hook(f);
    _ = try s.write("t.zig", clean_zig);
    _ = try s.hook(f);
    try testing.expect(std.mem.find(u8, try s.readOpen(), "R004") == null);
    try testing.expect((try s.zcanon(&.{"book"})).outContains("1×"));

    _ = try s.write("t.zig", dirty_zig);
    _ = try s.hook(f);
    const r = try s.zcanon(&.{ "book", "R004" });
    try testing.expect(r.outContains("    2×"));
    try testing.expect(r.outContains("t.zig:3"));
}

test "cli: a file's first scan is a baseline: old code is not counted, the edit's own lines are" {
    var s = try box("baseline");
    defer s.deinit();
    // An existing file with a mistake zcanon has never seen, then an Edit elsewhere in it.
    const f = try s.write("t.zig", dirty_zig);
    const edit = try s.gpa().print("{{\"tool_name\":\"Edit\",\"tool_input\":{{\"file_path\":{f},\"new_string\":\"_ = n;\"}}}}", .{std.json.fmt(f, .{})});
    _ = try s.zcanonStdin(&.{"hook"}, edit);
    try testing.expect(std.mem.find(u8, try s.readOpen(), "R004") != null); // tracked
    try testing.expect((try s.zcanon(&.{"book"})).outContains("the book is empty")); // not counted

    // Now an Edit that writes a second `catch unreachable` of its own: counted.
    _ = try s.write("t.zig", dirty_zig ++ "fn g() void {\n    bar() catch unreachable;\n}\n");
    const edit2 = try s.gpa().print("{{\"tool_name\":\"Edit\",\"tool_input\":{{\"file_path\":{f},\"new_string\":\"    bar() catch unreachable;\"}}}}", .{std.json.fmt(f, .{})});
    _ = try s.zcanonStdin(&.{"hook"}, edit2);
    try testing.expect((try s.zcanon(&.{ "book", "R004" })).outContains("    1×"));
}

test "cli: a mistake made five times lands in the bug report, and stays" {
    var s = try box("bugs");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);
    for (0..5) |_| {
        _ = try s.write("t.zig", dirty_zig);
        _ = try s.hook(f);
        _ = try s.write("t.zig", clean_zig);
        _ = try s.hook(f);
    }
    const md = try s.read("config/bugs.md");
    try testing.expect(std.mem.find(u8, md, "## [R004] catch unreachable") != null);
    try testing.expect(std.mem.find(u8, md, "made 5 times") != null);
    try testing.expect((try s.zcanon(&.{"bugs"})).outContains("[R004]"));

    // Wiping the book does not remove it from the report.
    try std.Io.Dir.cwd().deleteFile(s.io, try s.path("config/book.tsv"));
    _ = try s.hook(f);
    try testing.expect(std.mem.find(u8, try s.read("config/bugs.tsv"), "R004") != null);
}

test "cli: a syntax error does not erase the structural rules' history" {
    var s = try box("hook-syntaxerror");
    defer s.deinit();
    // A real leak, recorded while the file parses.
    const leaky = "const std = @import(\"std\");\npub fn f(gpa: std.mem.Allocator) void {\n    var l: std.heap.ArenaAllocator = .init(gpa);\n    _ = l;\n}\n";
    const f = try s.write("t.zig", leaky);
    _ = try s.hook(f);
    try testing.expect(std.mem.find(u8, try s.readOpen(), "R008") != null);

    // Now the file stops parsing — exactly what an LLM writing stale syntax produces. R008
    // cannot run, so its silence must NOT be read as "the leak was fixed". The leak is still
    // right there in the file.
    _ = try s.write("t.zig", leaky ++ "const x = async foo();\n");
    _ = try s.hook(f);
    try testing.expect(std.mem.find(u8, try s.readOpen(), "R008") != null);
}

test "cli: the status record reports structural only when the file parses" {
    var s = try box("status-structural");
    defer s.deinit();
    const ok = try s.write("ok.zig", clean_zig);
    const broken = try s.write("broken.zig", "const x = async foo();\n");

    const a = try s.quick(&.{ "--json", "--no-map", ok });
    try testing.expect(std.mem.find(u8, a.stdout, "\"structural\"") != null);

    const b = try s.quick(&.{ "--json", "--no-map", broken });
    try testing.expect(std.mem.find(u8, b.stdout, "\"structural\"") == null);
    try testing.expect(std.mem.find(u8, b.stdout, "\"core\"") != null);
}

// ---- the book --------------------------------------------------------------

test "cli: book reports render, and an empty book says so" {
    var s = try box("book");
    defer s.deinit();
    const empty = try s.zcanon(&.{"book"});
    try testing.expect(empty.outContains("the book is empty"));

    const f = try s.write("t.zig", dirty_zig);
    _ = try s.hook(f);

    try testing.expect((try s.zcanon(&.{"book"})).outContains("R004"));
    try testing.expect((try s.zcanon(&.{ "book", "open" })).outContains("t.zig"));
    try testing.expect((try s.zcanon(&.{ "book", "rules" })).outContains("R004"));
    try testing.expect((try s.zcanon(&.{ "book", "recent", "5" })).outContains("R004"));
    try testing.expect((try s.zcanon(&.{ "book", "R004" })).outContains("catch unreachable"));
    try testing.expect((try s.zcanon(&.{ "book", "R999" })).outContains("no mistakes recorded"));
}

test "cli: prune forgets open findings in deleted files, never the history" {
    var s = try box("prune");
    defer s.deinit();
    const f = try s.write("gone.zig", dirty_zig);
    _ = try s.hook(f);
    try testing.expect(std.mem.find(u8, try s.readOpen(), "R004") != null);

    try std.Io.Dir.cwd().deleteFile(s.io, f);
    const r = try s.zcanon(&.{"prune"});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.find(u8, try s.readOpen(), "R004") == null);
    try testing.expect(std.mem.find(u8, try s.read("config/book.tsv"), "R004") != null);
}

test "cli: an old per-finding book is migrated into the history" {
    var s = try box("migrate");
    defer s.deinit();
    _ = try s.write("config/book.tsv", "first_ts\tlast_ts\thits\tzig_version\tfile\trule\tseverity\tline\tcol\tmessage\tsnippet\n" ++
        "2026-09-01 10:00:00\t2026-09-02 10:00:00\t4\t0.16.0\t/p/a.zig\tR004\twarn\t3\t5\tcatch unreachable\tx() catch unreachable;\n");
    try testing.expect((try s.zcanon(&.{"book"})).outContains("1×  2026-09-01 10:00  [R004] /p/a.zig:3"));
    const f = try s.write("t.zig", clean_zig);
    _ = try s.hook(f);
    try testing.expect(std.mem.startsWith(u8, try s.read("config/book.tsv"), "rule\t"));
    try testing.expect(std.mem.find(u8, try s.readOpen(), "/p/a.zig") != null);
}

test "cli: W16 a one-file open.tsv is split into shards, every row kept" {
    var s = try box("open-split");
    defer s.deinit();
    // A project with its own build.zig: its compile row goes to the project's shard.
    _ = try s.write("proj/build.zig", "");
    const proj_file = try s.path("proj/src/x.zig");
    const row = "2026-09-01 10:00:00\t2026-09-02 10:00:00\t{d}\t0.17.1\t{s}\t{s}\terror\t{d}\t1\tmsg {d}\t\n";
    var text: std.Io.Writer.Allocating = .init(s.gpa());
    try text.writer.writeAll(book_header ++ "\n");
    try text.writer.print(row, .{ 1, "/p/a.zig", "R004", 3, 1 });
    try text.writer.print(row, .{ 2, "/p/a.zig", "R007", 4, 2 });
    try text.writer.print(row, .{ 3, "/p/b.zig", "R004", 5, 3 });
    try text.writer.print(row, .{ 4, proj_file, "compile", 6, 4 });
    try text.writer.print(row, .{ 5, "/nowhere/c.zig", "compile", 7, 5 });
    _ = try s.write("config/open.tsv", text.written());
    const before = try s.zcanon(&.{ "book", "open" });

    // A clean file's edit takes the book: the split happens then.
    _ = try s.hook(try s.write("t.zig", clean_zig));
    try testing.expect(!s.exists("config/open.tsv"));
    try testing.expectEqualStrings(text.written(), try s.read("config/open.tsv.migrated"));
    // a.zig, b.zig, the project, and the compile row with no project (its own file's shard).
    try testing.expectEqual(@as(usize, 4), (try s.openShards()).len);
    const open = try s.readOpen();
    for (1..6) |i| try testing.expect(std.mem.find(u8, open, try s.gpa().print("\tmsg {d}\t", .{i})) != null);
    try testing.expectEqualStrings(before.stdout, (try s.zcanon(&.{ "book", "open" })).stdout);
}

test "cli: W16 an edit rewrites only its own shard" {
    var s = try box("open-shard-only");
    defer s.deinit();
    const a = try s.write("a.zig", dirty_zig);
    const b = try s.write("b.zig", dirty_zig);
    _ = try s.hook(a);
    const shards = try s.openShards();
    try testing.expectEqual(@as(usize, 1), shards.len);
    const a_shard = try std.Io.Dir.path.join(s.gpa(), &.{ "config/open", shards[0] });
    const a_text = try s.read(a_shard);
    // A shard another run left unreadable: an edit elsewhere neither reads nor rewrites it.
    _ = try s.write("config/open/f-0000000000000000.tsv", "not a shard\n");

    _ = try s.hook(b);
    _ = try s.hook(b);
    try testing.expectEqual(@as(usize, 3), (try s.openShards()).len);
    try testing.expectEqualStrings(a_text, try s.read(a_shard));
    try testing.expectEqualStrings("not a shard\n", try s.read("config/open/f-0000000000000000.tsv"));
    try testing.expect(std.mem.find(u8, try s.readOpen(), "b.zig\tR004") != null);

    // Fixed: the file's shard goes away.
    _ = try s.write("a.zig", clean_zig);
    _ = try s.hook(a);
    try testing.expect(!s.exists(a_shard));
}

// ---- zcanon quick (the old zsnag program) ----------------------------------

test "cli: zcanon quick exit codes are distinct" {
    var s = try box("quick-exits");
    defer s.deinit();
    const clean = try s.write("clean.zig", clean_zig);
    const err = try s.write("err.zig", "usingnamespace foo;\n");

    try testing.expectEqual(@as(u8, 0), (try s.quick(&.{ "--no-map", clean })).code);
    try testing.expectEqual(@as(u8, 1), (try s.quick(&.{ "--no-map", err })).code);
    try testing.expectEqual(@as(u8, 2), (try s.quick(&.{"--no-map"})).code);
    try testing.expectEqual(@as(u8, 3), (try s.quick(&.{ "--no-map", "/does/not/exist.zig" })).code);
}

test "cli: zcanon quick writes findings to stdout, diagnostics to stderr" {
    var s = try box("quick-streams");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);
    const r = try s.quick(&.{ "--no-map", f });
    try testing.expect(r.outContains("R004"));
    try testing.expect(!r.errContains("R004"));
}

test "cli: zcanon quick --json emits a status record then valid JSONL" {
    var s = try box("quick-json");
    defer s.deinit();
    const f = try s.write("t.zig", dirty_zig);
    const r = try s.quick(&.{ "--json", "--no-map", f });

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.stdout, "\n"), '\n');
    const first = lines.next().?;
    const status = try std.json.parseFromSliceLeaky(std.json.Value, s.gpa(), first, .{});
    try testing.expectEqualStrings("status", status.object.get("zcanon").?.string);
    // --no-map means the map group did NOT run, and the record must say so. The file parses,
    // so the structural group DID run.
    const ran = status.object.get("ran").?.array;
    var saw_core = false;
    var saw_structural = false;
    for (ran.items) |g| {
        if (std.mem.eql(u8, g.string, "core")) saw_core = true;
        if (std.mem.eql(u8, g.string, "structural")) saw_structural = true;
        try testing.expect(!std.mem.eql(u8, g.string, "map"));
    }
    try testing.expect(saw_core);
    try testing.expect(saw_structural);

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, s.gpa(), line, .{});
        try testing.expect(v.object.get("rule") != null);
    }
}

test "cli: zcanon quick --list-rules covers every rule" {
    var s = try box("quick-rules");
    defer s.deinit();
    const r = try s.quick(&.{"--list-rules"});
    for ([_][]const u8{ "R001", "R004", "R008", "R010", "R011", "R012", "R013" }) |code| {
        try testing.expect(r.outContains(code));
    }
}

test "cli: argument order is preserved across files" {
    var s = try box("quick-order");
    defer s.deinit();
    const a = try s.write("aaa.zig", "const std = @import(\"std\");\npub fn a() void { std.debug.print(\"x\", .{}); }\n");
    const b = try s.write("bbb.zig", "const std = @import(\"std\");\npub fn b() void {\n    std.debug.print(\"y\", .{});\n}\n");

    const r = try s.quick(&.{ "--no-map", b, a });
    const at_b = std.mem.find(u8, r.stdout, "bbb.zig").?;
    const at_a = std.mem.find(u8, r.stdout, "aaa.zig").?;
    // b was given first, and its finding is on a LATER line — sorting must not reorder files.
    try testing.expect(at_b < at_a);
}

// ---- setup / doctor / check -------------------------------------------------

const build_options = @import("build_options");

/// setup needs the zephem lookup table; with HOME unset (as in every CLI test) it has to be
/// told where the table is. No table on this machine → skip, don't fail.
fn setupEnv(s: *h.Sandbox) ![2][2][]const u8 {
    const lookup = try h.zephemLookup(s.gpa());
    std.Io.Dir.cwd().access(s.io, lookup, .{}) catch return error.SkipZigTest;
    return .{
        .{ "ZEPHEM_LOOKUP", lookup },
        .{ "ZCANON_SKILL", try s.path("skills/zcanon/SKILL.md") },
    };
}

test "cli: doctor on a fresh sandbox fails and changes nothing" {
    var s = try box("doctor-fresh");
    defer s.deinit();
    const env = try setupEnv(&s);

    const r = try s.zcanonEnv(&.{"doctor"}, &env);
    try testing.expectEqual(@as(u8, 1), r.code);
    try testing.expect(r.outContains("hook not installed"));
    try testing.expect(r.outContains("Not ready"));
    try testing.expect(!s.exists("settings.json"));
    try testing.expect(!s.exists("skills/zcanon/SKILL.md"));
    try testing.expect(!s.exists("config/zephem-home"));
}

test "cli: setup fills the skill's mistake list from the book, and doctor leaves it alone" {
    var s = try box("setup-mistakes");
    defer s.deinit();
    const env = try setupEnv(&s);
    _ = try s.write("config/book.tsv", "rule\tseverity\tcount\tfirst_ts\tlast_ts\tfile\tline\tpattern\tmessage\tsnippet\n" ++
        "ast-check\terror\t3\t2026-09-28 00:00:00\t2026-09-30 00:00:00\t/x.zig\t1\tlocal constant shadows declaration of '…'\tm\tsnip\n");

    const r = try s.zcanonEnv(&.{"setup"}, &env);
    try testing.expectEqual(@as(u8, 0), r.code);
    const installed = try s.read("skills/zcanon/SKILL.md");
    try testing.expect(std.mem.find(u8, installed, "- **Shadowing** (3×, last 2026-09-30)") != null);

    // doctor's live test runs the hook on a probe book; it must not rewrite the real skill
    // from that empty book (it did, before the probe got a skill path of its own).
    const d = try s.zcanonEnv(&.{"doctor"}, &env);
    try testing.expectEqual(@as(u8, 0), d.code);
    try testing.expectEqualStrings(installed, try s.read("skills/zcanon/SKILL.md"));
}

test "cli: setup installs the hook, records zephem, and proves the hook fires" {
    var s = try box("setup");
    defer s.deinit();
    const env = try setupEnv(&s);
    _ = try s.write("settings.json", "{\"theme\":\"dark\"}");

    const r = try s.zcanonEnv(&.{"setup"}, &env);
    if (r.code != 0) std.debug.print("setup output:\n{s}\n{s}\n", .{ r.stdout, r.stderr });
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(r.outContains("core rules, zephem map rules and the syntax check all reported"));
    try testing.expect(!r.outContains("[FAIL]"));

    // The command is quoted, the user's key survives, zephem is recorded, the skill is in place.
    const text = try s.read("settings.json");
    try testing.expect(std.mem.find(u8, text, "\\\"") != null);
    try testing.expect(std.mem.find(u8, text, "\"theme\"") != null);
    try testing.expect(s.exists("config/zephem-home"));
    try testing.expect(s.exists("skills/zcanon/SKILL.md"));
    // The installed skill carries real paths, not the repo's placeholders.
    const skill_text = try s.read("skills/zcanon/SKILL.md");
    try testing.expect(std.mem.find(u8, skill_text, "{{") == null);
    // Forward slashes on every OS (the model runs it through a shell; Windows means Git Bash).
    // The tests run their own copy in zig-out/test-bin, never the live zig-out/bin (Z18).
    const exe_setup = if (@import("builtin").os.tag == .windows) "zig-out/test-bin/zcanon.exe setup" else "zig-out/test-bin/zcanon setup";
    try testing.expect(std.mem.find(u8, skill_text, exe_setup) != null);
    // The live test's probe and its book leave nothing behind.
    try testing.expect(!s.exists("config/probe"));
    try testing.expect(!s.exists("config/book.tsv"));

    // Idempotent, and doctor now agrees.
    const again = try s.zcanonEnv(&.{"setup"}, &env);
    try testing.expectEqual(@as(u8, 0), again.code);
    try testing.expect(!again.outContains("[fixed]"));
    const doc = try s.zcanonEnv(&.{"doctor"}, &env);
    try testing.expectEqual(@as(u8, 0), doc.code);
    try testing.expect(doc.outContains("All checks pass"));
}

test "cli: setup refuses a settings file it cannot parse, and leaves it alone" {
    var s = try box("setup-badjson");
    defer s.deinit();
    const env = try setupEnv(&s);
    const bad = "{\"theme\": \"dark\",";
    _ = try s.write("settings.json", bad);

    const r = try s.zcanonEnv(&.{"setup"}, &env);
    try testing.expectEqual(@as(u8, 1), r.code);
    try testing.expect(r.outContains("is not valid JSON"));
    try testing.expectEqualStrings(bad, try s.read("settings.json"));
}

test "cli: setup switches a disabled hook back on; doctor reports it off" {
    var s = try box("setup-disabled");
    defer s.deinit();
    const env = try setupEnv(&s);
    _ = try s.zcanonEnv(&.{"setup"}, &env);
    _ = try s.zcanon(&.{"disable"});

    const doc = try s.zcanonEnv(&.{"doctor"}, &env);
    try testing.expectEqual(@as(u8, 1), doc.code);
    try testing.expect(doc.outContains("switched off"));

    const r = try s.zcanonEnv(&.{"setup"}, &env);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(r.outContains("switched it back on"));
    try testing.expect(r.outContains("all reported"));
    try testing.expect(!s.exists("config/hook.disabled"));
}

test "cli: check exits 1 on blocking findings, 0 when clean, 3 when unreadable" {
    var s = try box("check");
    defer s.deinit();
    const dirty = try s.write("dirty.zig", "const std = @import(\"std\");\npub fn f() void {\n    const unused = 1;\n}\n");
    const clean = try s.write("clean.zig", clean_zig);

    const d = try s.zcanon(&.{ "check", dirty });
    try testing.expectEqual(@as(u8, 1), d.code);
    try testing.expect(d.outContains("[syntax]"));

    const c = try s.zcanon(&.{ "check", clean });
    try testing.expectEqual(@as(u8, 0), c.code);
    try testing.expect(c.outContains("no findings"));

    const m = try s.zcanon(&.{ "check", try s.path("missing.zig") });
    try testing.expectEqual(@as(u8, 3), m.code);
}

test "cli: uninstall after setup removes the hook and skill, keeps the book; --purge removes it" {
    var s = try box("uninstall-full");
    defer s.deinit();
    const env = try setupEnv(&s);
    _ = try s.write("settings.json", "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"guard\"}]}]}}");
    const r0 = try s.zcanonEnv(&.{"setup"}, &env);
    try testing.expectEqual(@as(u8, 0), r0.code);
    const dirty = try s.write("dirty.zig", dirty_zig);
    _ = try s.zcanon(&.{ "check", dirty });
    try testing.expect(s.exists("config/book.tsv"));

    const u = try s.zcanonEnv(&.{"uninstall"}, &env);
    try testing.expectEqual(@as(u8, 0), u.code);
    const text = try s.read("settings.json");
    try testing.expect(std.mem.find(u8, text, "zcanon-zig-hook") == null);
    try testing.expect(std.mem.find(u8, text, "\"guard\"") != null);
    try testing.expect(!s.exists("skills/zcanon/SKILL.md"));
    try testing.expect(!s.exists("skills/zcanon"));
    try testing.expect(s.exists("config/book.tsv"));

    const p = try s.zcanonEnv(&.{ "uninstall", "--purge" }, &env);
    try testing.expectEqual(@as(u8, 0), p.code);
    try testing.expect(!s.exists("config"));
}

test "cli: uninstall leaves a skill that is not zcanon's" {
    var s = try box("uninstall-foreign-skill");
    defer s.deinit();
    const skill = [_][2][]const u8{.{ "ZCANON_SKILL", try s.path("skills/zcanon/SKILL.md") }};
    const mine = "---\nname: myskill\n---\nmine\n";
    _ = try s.write("skills/zcanon/SKILL.md", mine);

    const u = try s.zcanonEnv(&.{"uninstall"}, &skill);
    try testing.expectEqual(@as(u8, 0), u.code);
    try testing.expect(u.outContains("not a zcanon skill"));
    try testing.expectEqualStrings(mine, try s.read("skills/zcanon/SKILL.md"));
}

test "cli: uninstall removes a zcanon skill whose name is the last frontmatter line" {
    var s = try box("uninstall-name-last");
    defer s.deinit();
    const skill = [_][2][]const u8{.{ "ZCANON_SKILL", try s.path("skills/zcanon/SKILL.md") }};
    _ = try s.write("skills/zcanon/SKILL.md", "---\ndescription: checks Zig\nname: zcanon\n---\nbody\n");

    const u = try s.zcanonEnv(&.{"uninstall"}, &skill);
    try testing.expectEqual(@as(u8, 0), u.code);
    try testing.expect(!s.exists("skills/zcanon/SKILL.md"));
}

test "cli: runs at the same time all land in the book, none overwriting another" {
    var s = try box("concurrent-book");
    defer s.deinit();
    const n = 16;
    var runs: [n][]const []const u8 = undefined;
    for (&runs, 0..) |*run, i| {
        const file = try s.write(try s.gpa().print("f{d}.zig", .{i}), dirty_zig);
        run.* = try s.gpa().dupe([]const u8, &.{ "check", file });
    }
    try testing.expectEqual(@as(usize, n), try s.zcanonAllAtOnce(&runs));

    // Every run loads the book, adds its own file and writes all of it back: without the
    // lock, a run that loaded before another saved wrote that one's rows away.
    const open = try s.readOpen();
    const seen = try s.read("config/seen.txt");
    for (0..n) |i| {
        const name = try s.gpa().print("f{d}.zig\t", .{i});
        try testing.expect(std.mem.find(u8, open, name) != null);
        try testing.expect(std.mem.find(u8, seen, name[0 .. name.len - 1]) != null);
    }
    try testing.expectEqual(@as(usize, n), std.mem.count(u8, seen, "\n"));
}

test "cli: uninstall refuses to rewrite an unparseable settings file" {
    var s = try box("uninstall-badjson");
    defer s.deinit();
    const bad = "{\"a\":";
    _ = try s.write("settings.json", bad);

    const u = try s.zcanon(&.{"uninstall"});
    try testing.expectEqual(@as(u8, 1), u.code);
    try testing.expectEqualStrings(bad, try s.read("settings.json"));
}

// ---- the background compiler ----------------------------------------------------

const demo_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const exe = b.addExecutable(.{
    \\        .name = "demo",
    \\        .root_module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = b.graph.host }),
    \\    });
    \\    b.installArtifact(exe);
    \\}
    \\
;

test "cli: add-check adds a working check step, and refuses a second time" {
    var s = try box("add-check");
    defer s.deinit();
    _ = try s.write("proj/build.zig", demo_build);
    _ = try s.write("proj/main.zig", "pub fn main() void {}\n");
    const r = try s.zcanon(&.{ "add-check", try s.path("proj") });
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.find(u8, try s.read("proj/build.zig"), "zcanonCheck(b)") != null);
    try testing.expectEqual(@as(u8, 2), (try s.zcanon(&.{ "add-check", try s.path("proj") })).code);
}

test "cli: add-check restores build.zig when the result does not build" {
    var s = try box("add-check-restore");
    defer s.deinit();
    // A project that already has its own `check` step: a second one fails at configure time.
    const own = demo_build[0 .. demo_build.len - 2] ++ "    _ = b.step(\"check\", \"mine\");\n}\n";
    _ = try s.write("proj/build.zig", own);
    _ = try s.write("proj/main.zig", "pub fn main() void {}\n");
    const r = try s.zcanon(&.{ "add-check", try s.path("proj") });
    try testing.expectEqual(@as(u8, 2), r.code);
    try testing.expectEqualStrings(own, try s.read("proj/build.zig"));
}

test "cli: the daemon reports a type error ast-check cannot see, in a project with no check step" {
    var s = try box("daemon");
    defer s.deinit();
    // No `check` step and no add-check: the daemon checks through its own build file, and the
    // project's build.zig is left exactly as it was.
    _ = try s.write("proj/build.zig", demo_build);
    const main = try s.write("proj/main.zig", "pub fn main() void {\n    const x: u32 = \"five\";\n    _ = x;\n}\n");
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    const proj = try s.path("proj");
    // Stop it even when an assertion below fails. zsnag:ok — nothing to do if already gone
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zsnag:ok — see above

    // The first run starts the daemon; wait (bounded) for its first build to finish.
    _ = try s.hookEnv(main, &on);
    var ctx: ?[]const u8 = null;
    for (0..300) |_| {
        try s.io.sleep(.fromMilliseconds(100), .awake);
        const r = try s.hookEnv(main, &on);
        try testing.expectEqual(@as(u8, 0), r.code);
        ctx = try h.additionalContext(s.gpa(), r.stdout);
        if (ctx != null and std.mem.find(u8, ctx.?, "[build check]") != null) break;
    }
    try testing.expect(ctx != null);
    try testing.expect(std.mem.find(u8, ctx.?, "main.zig:2:20  expected type 'u32'") != null);
    // W6: an error `zcanon fix` cannot handle brings no suggestion.
    try testing.expect(std.mem.find(u8, ctx.?, "zcanon fix would") == null);
    try testing.expectEqualStrings(demo_build, try s.read("proj/build.zig"));

    const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
    try testing.expect(std.mem.find(u8, st.stdout, "compiler errors") != null);
    const stop = try s.zcanonEnv(&.{ "build-check", "stop", proj }, &on);
    try testing.expect(std.mem.find(u8, stop.stdout, "build check stopped") != null);
    // The old command name still works (scripts and notes written before the rename).
    const old = try s.zcanonEnv(&.{ "daemon", "status", proj }, &on);
    try testing.expect(std.mem.find(u8, old.stdout, "build check not running") != null);
}

// Z4: the hook asks the build check again until its result is newer than the edit (up to
// 500 ms by default), so an edit's own type error reaches the model with that edit, not the next.
test "cli: Z4: by default the build check's result for this very edit is reported" {
    var s = try box("wait");
    defer s.deinit();
    _ = try s.write("proj/build.zig", demo_build);
    const main = try s.write("proj/main.zig", "pub fn main() void {}\n");
    const proj = try s.path("proj");
    // No ZCANON_WAIT_MS: the owner chose accuracy first (2026-12-11), so waiting is the default.
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zcanon:ok — nothing to do if already gone

    // Start the build check and let its first build finish.
    _ = try s.hookEnv(main, &on);
    for (0..300) |_| {
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler ok") != null) break;
        try s.io.sleep(.fromMilliseconds(100), .awake);
    }

    // One edit plants a type error: that same hook run reports it, fresh.
    _ = try s.write("proj/main.zig", "pub fn main() void {\n    const x: u32 = \"five\";\n    _ = x;\n}\n");
    const bad = (try h.additionalContext(s.gpa(), (try s.hookEnv(main, &on)).stdout)) orelse "";
    try testing.expect(std.mem.find(u8, bad, "main.zig:2:20  expected type 'u32'") != null);
    try testing.expect(std.mem.find(u8, bad, "from the build before this edit") == null);

    // The next edit removes it: that same hook run no longer shows it.
    _ = try s.write("proj/main.zig", "pub fn main() void {}\n");
    const fixed = (try h.additionalContext(s.gpa(), (try s.hookEnv(main, &on)).stdout)) orelse "";
    try testing.expect(std.mem.find(u8, fixed, "expected type") == null);
}

// W6 (owner 2026-12-15): when the edit's compiler errors are ones `zcanon fix` can fix, the hook
// suggests the edits, one line each, and leaves the file as it is.
test "cli: W6: the hook suggests zcanon fix for a never-mutated var and a signed /, and changes nothing" {
    var s = try box("suggest");
    defer s.deinit();
    _ = try s.write("proj/build.zig", demo_build);
    const main = try s.write("proj/main.zig", "pub fn main() void {}\n");
    const proj = try s.path("proj");
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zcanon:ok — nothing to do if already gone

    _ = try s.hookEnv(main, &on);
    for (0..300) |_| {
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler ok") != null) break;
        try s.io.sleep(.fromMilliseconds(100), .awake);
    }

    // zig 0.17.1 reports both: the `var` from the syntax check, the `/` from the build.
    const bad = "pub fn main() void {\n    var b: i32 = 7;\n    _ = b / 2;\n}\n";
    _ = try s.write("proj/main.zig", bad);
    // The hook waits at most 500 ms for the build; on a busy machine (the tablet, T22: the unit
    // tests compiling alongside) it answers later. Wait for it as M1 does, then ask again.
    _ = try s.hookEnv(main, &on);
    for (0..300) |_| {
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler errors") != null) break;
        try s.io.sleep(.fromMilliseconds(100), .awake);
    }
    const ctx = (try h.additionalContext(s.gpa(), (try s.hookEnv(main, &on)).stdout)) orelse "";
    const ok = std.mem.find(u8, ctx, "zcanon fix would change main.zig (not applied):") != null and
        std.mem.find(u8, ctx, "  line 2: var -> const") != null and
        std.mem.find(u8, ctx, "  line 3: b / 2 -> @divTrunc(b, 2)") != null;
    if (!ok) std.debug.print("hook output:\n{s}\n", .{ctx}); // zcanon:ok — shows what was reported instead
    try testing.expect(ok);
    try testing.expectEqualStrings(bad, try s.read("proj/main.zig"));
}

test "cli: W6: zcanon check suggests the fix for a syntax-check error, with no build check running" {
    var s = try box("suggest-check");
    defer s.deinit();
    const src = "pub fn f() u32 {\n    var n: u32 = 3;\n    return n;\n}\n";
    const file = try s.write("sol.zig", src);
    const r = try s.zcanon(&.{ "check", file });
    try testing.expectEqual(@as(u8, 1), r.code);
    try testing.expect(r.outContains("  line 2: var -> const"));
    try testing.expectEqualStrings(src, try s.read("sol.zig"));
}

// ---- build check corners (engine merge, M1) -----------------------------------
//
// A project with one planted error in each place only one of its build outputs reaches: code
// only the app uses, the app's use of a build option, a second program, a program whose `main`
// has the wrong shape (reported from std's start code), settings std reads from a program's
// root file (`std_options`, `panic`), a unit-test block, and a second test root with its own build
// options. Whatever the build check's engines look like, every one of
// these must be reported: this is the check that merging them loses nothing.

const corners_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const t = b.graph.host;
    \\    const opts = b.addOptions();
    \\    opts.addOption([]const u8, "flavor", "plain");
    \\    const lib = b.createModule(.{ .root_source_file = b.path("src/lib.zig"), .target = t });
    \\    const app = b.createModule(.{ .root_source_file = b.path("src/app.zig"), .target = t });
    \\    app.addImport("lib", lib);
    \\    app.addOptions("build_options", opts);
    \\    b.installArtifact(b.addExecutable(.{ .name = "app", .root_module = app }));
    \\    b.installArtifact(b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("src/tool.zig"), .target = t }) }));
    \\    b.installArtifact(b.addExecutable(.{ .name = "shape", .root_module = b.createModule(.{ .root_source_file = b.path("src/shape.zig"), .target = t }) }));
    \\    b.installArtifact(b.addExecutable(.{ .name = "rooty", .root_module = b.createModule(.{ .root_source_file = b.path("src/rooty.zig"), .target = t }) }));
    \\    const unit = b.createModule(.{ .root_source_file = b.path("src/tests/all.zig"), .target = t });
    \\    unit.addImport("lib", lib);
    \\    const second = b.createModule(.{ .root_source_file = b.path("src/tests2/all.zig"), .target = t });
    \\    second.addOptions("build_options", opts);
    \\    const test_step = b.step("test", "the tests");
    \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "unit", .root_module = unit })).step);
    \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "second", .root_module = second })).step);
    \\}
    \\
;

const corners_files = [_][2][]const u8{
    .{ "src/lib.zig", "pub fn shared() u32 {\n    return 1;\n}\n" },
    .{ "src/app.zig", "const lib = @import(\"lib\");\nconst app_only = @import(\"app_only.zig\");\npub fn main() void {\n    _ = lib.shared();\n    app_only.appOnly();\n    const e: u32 = @import(\"build_options\").flavor;\n    _ = e;\n}\n" },
    .{ "src/app_only.zig", "pub fn appOnly() void {\n    const a: u32 = \"app\";\n    _ = a;\n}\n" },
    .{ "src/tool.zig", "pub fn main() void {\n    toolOnly();\n}\nfn toolOnly() void {\n    const b2: u32 = \"tool\";\n    _ = b2;\n}\n" },
    .{ "src/shape.zig", "pub fn main(x: u32) void {\n    _ = x;\n}\n" },
    // Settings in a program's root file, read by std through `root`: its log function.
    .{ "src/rooty.zig", "const std = @import(\"std\");\npub const std_options: std.Options = .{ .logFn = logFn };\nfn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {\n    _ = level;\n    _ = scope;\n    _ = format;\n    _ = args;\n    const g: u32 = \"log\";\n    _ = g;\n}\npub const panic = std.debug.FullPanic(onPanic);\nfn onPanic(msg: []const u8, ra: ?usize) noreturn {\n    _ = msg;\n    _ = ra;\n    const p: u32 = \"panic\";\n    _ = p;\n    @trap();\n}\npub fn main() void {\n    std.log.info(\"x\", .{});\n}\n" },
    .{ "src/tests/all.zig", "test \"unit\" {\n    const c: u32 = \"unit\";\n    _ = c;\n    _ = @import(\"lib\").shared();\n}\n" },
    .{ "src/tests2/all.zig", "test \"second\" {\n    const d: u32 = \"second\";\n    _ = d;\n    _ = @import(\"build_options\").flavor;\n}\n" },
};

/// What the build check must report for `corners_files`, one entry per corner.
const corners_expected = [_][2][]const u8{
    .{ "code only the app uses", "app_only.zig:2:20" },
    .{ "the app's build option", "app.zig:6:44" },
    .{ "a second program", "tool.zig:5:21" },
    .{ "a program's main shape", "does not support struct initialization syntax" },
    .{ "a program's root settings (std_options)", "rooty.zig:8:20" },
    .{ "a program's root settings (panic)", "rooty.zig:15:20" },
    .{ "a unit-test block", "tests/all.zig:2:20" },
    .{ "a second test root", "tests2/all.zig:2:20" },
};

test "cli: M1: the build check reports a planted error in every corner of a project" {
    var s = try box("corners");
    defer s.deinit();
    _ = try s.write("proj/build.zig", corners_build);
    for (corners_files) |f| _ = try s.write(try s.gpa().print("proj/{s}", .{f[0]}), f[1]);
    const app = try s.path("proj/src/app.zig");
    const proj = try s.path("proj");
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zcanon:ok — nothing to do if already gone
    try testing.expectEqual(@as(u8, 0), (try s.zcanonEnv(&.{ "view", "full" }, &on)).code);

    _ = try s.hookEnv(app, &on);
    for (0..600) |_| {
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler errors") != null) break;
        try s.io.sleep(.fromMilliseconds(100), .awake);
    }
    const ctx = try s.gpa().dupe(u8, (try h.additionalContext(s.gpa(), (try s.hookEnv(app, &on)).stdout)) orelse "");
    std.mem.replaceScalar(u8, ctx, '\\', '/'); // Windows prints src\tests\all.zig; the needles use '/'
    var missed: usize = 0;
    for (corners_expected) |want| if (std.mem.find(u8, ctx, want[1]) == null) {
        std.debug.print("corner not reported: {s} (looked for `{s}`)\n", .{ want[0], want[1] }); // zcanon:ok — names the corner that was lost
        missed += 1;
    };
    if (missed > 0) std.debug.print("build check output:\n{s}\n", .{ctx}); // zcanon:ok — shows what was reported instead
    try testing.expectEqual(@as(usize, 0), missed);

    // M3: the status lists the engines, and every program is inside one of them.
    if (@import("builtin").os.tag == .linux) {
        const st = (try s.zcanonEnv(&.{ "build-check", "status", proj }, &on)).stdout;
        try testing.expect(std.mem.find(u8, st, "engines (one Zig compiler each)") != null);
        for ([_][]const u8{ "src/app.zig", "src/tool.zig", "src/shape.zig", "src/rooty.zig", "src/tests/all.zig", "src/tests2/all.zig" }) |f|
            try testing.expect(std.mem.find(u8, st, f) != null);
    }
}

// W9 (2026-12-16): a test root and a program in one folder that both import a file by path
// (zstrata's tools/drive.zig and tools/compare.zig with tools/findings.zig). Folding the program
// into the test's compile put that file in two modules ("file exists in modules 'root' and
// 'zcanon_corner_0'"), which hid every real error of that engine. The program must get its own
// compiler, and a planted error in each root still be reported.
const shared_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const t = b.graph.host;
    \\    b.installArtifact(b.addExecutable(.{ .name = "cmp", .root_module = b.createModule(.{ .root_source_file = b.path("tools/cmp.zig"), .target = t }) }));
    \\    const unit = b.createModule(.{ .root_source_file = b.path("tools/drive.zig"), .target = t });
    \\    const test_step = b.step("test", "the tests");
    \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "drive", .root_module = unit })).step);
    \\}
    \\
;

const shared_files = [_][2][]const u8{
    .{ "tools/shared.zig", "pub fn at() u32 {\n    return 1;\n}\n" },
    .{ "tools/cmp.zig", "const shared = @import(\"shared.zig\");\npub fn main() void {\n    _ = shared.at();\n    const c: u32 = \"cmp\";\n    _ = c;\n}\n" },
    .{ "tools/drive.zig", "const shared = @import(\"shared.zig\");\ntest \"drive\" {\n    _ = shared.at();\n    const d: u32 = \"drive\";\n    _ = d;\n}\n" },
};

test "cli: W9: a program sharing a path-imported file with a test root is checked on its own" {
    var s = try box("shared-file");
    defer s.deinit();
    _ = try s.write("proj/build.zig", shared_build);
    for (shared_files) |f| _ = try s.write(try s.gpa().print("proj/{s}", .{f[0]}), f[1]);
    const drive = try s.path("proj/tools/drive.zig");
    const proj = try s.path("proj");
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zcanon:ok — nothing to do if already gone
    try testing.expectEqual(@as(u8, 0), (try s.zcanonEnv(&.{ "view", "full" }, &on)).code);

    _ = try s.hookEnv(drive, &on);
    for (0..600) |_| {
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler errors") != null) break;
        try s.io.sleep(.fromMilliseconds(100), .awake);
    }
    const ctx = (try h.additionalContext(s.gpa(), (try s.hookEnv(drive, &on)).stdout)) orelse "";
    const ok = std.mem.find(u8, ctx, "exists in modules") == null and
        std.mem.find(u8, ctx, "cmp.zig:4:20") != null and
        std.mem.find(u8, ctx, "drive.zig:4:20") != null;
    if (!ok) std.debug.print("build check output:\n{s}\n", .{ctx}); // zcanon:ok — shows what was reported instead
    try testing.expect(ok);
}

// A program built only by a run step (zstrata's tools/drive.zig, run by `zig build runs`) is in
// neither the install step nor the test step, so the build check never compiled it: an error in
// its main went unreported. Every top-level step is walked now, for programs built for this
// machine; one built for another target (here Windows, from a "release" step) stays out, as
// other targets are added with `zcanon targets`.
const run_only_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const t = b.graph.host;
    \\    const unit = b.createModule(.{ .root_source_file = b.path("lib.zig"), .target = t });
    \\    b.step("test", "the tests").dependOn(&b.addRunArtifact(b.addTest(.{ .name = "lib", .root_module = unit })).step);
    \\    const runner = b.addExecutable(.{ .name = "runner", .root_module = b.createModule(.{ .root_source_file = b.path("runner.zig"), .target = t }) });
    \\    b.step("runs", "run it").dependOn(&b.addRunArtifact(runner).step);
    \\    const other = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = if (t.result.os.tag == .windows) .linux else .windows });
    \\    const win = b.addExecutable(.{ .name = "other", .root_module = b.createModule(.{ .root_source_file = b.path("other.zig"), .target = other }) });
    \\    b.step("release", "another target").dependOn(&b.addInstallArtifact(win, .{}).step);
    \\}
    \\
;

const run_only_files = [_][2][]const u8{
    .{ "lib.zig", "test \"lib\" {}\n" },
    .{ "runner.zig", "pub fn main() void {\n    const r: u32 = \"runner\";\n    _ = r;\n}\n" },
    .{ "other.zig", "pub fn main() void {\n    const o: u32 = \"other\";\n    _ = o;\n}\n" },
};

test "cli: S4: a program built only by a run step is checked; one for another target is not" {
    var s = try box("run-only");
    defer s.deinit();
    _ = try s.write("proj/build.zig", run_only_build);
    for (run_only_files) |f| _ = try s.write(try s.gpa().print("proj/{s}", .{f[0]}), f[1]);
    const runner = try s.path("proj/runner.zig");
    const proj = try s.path("proj");
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zcanon:ok — nothing to do if already gone
    try testing.expectEqual(@as(u8, 0), (try s.zcanonEnv(&.{ "view", "full" }, &on)).code);

    _ = try s.hookEnv(runner, &on);
    var settled = false;
    for (0..600) |_| {
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler errors") != null or std.mem.find(u8, st.stdout, "compiler ok") != null) {
            settled = true;
            break;
        }
        try s.io.sleep(.fromMilliseconds(100), .awake);
    }
    const ctx = (try h.additionalContext(s.gpa(), (try s.hookEnv(runner, &on)).stdout)) orelse "";
    const ok = settled and std.mem.find(u8, ctx, "runner.zig:2:20") != null and
        std.mem.find(u8, ctx, "other.zig") == null;
    if (!ok) std.debug.print("build check output:\n{s}\n", .{ctx}); // zcanon:ok — shows what was reported instead
    try testing.expect(ok);
}

// R013 runs by default: a removed or invented std path must reach the reader of `check` and
// the hook without a flag, and `zcanon quick` can still switch it off on its own.
const unknown_std_src =
    \\const std = @import("std");
    \\pub fn main() void {
    \\    _ = std.fs.cwd();
    \\    _ = std.totally.fake.thing();
    \\}
    \\
;

test "cli: R013 fires by default in zcanon check with its full message under --full" {
    var s = try box("r013-check");
    defer s.deinit();
    const env = try setupEnv(&s);
    const f = try s.write("unknown.zig", unknown_std_src);

    const r = try s.zcanonEnv(&.{ "check", "--full", f }, &env);
    try testing.expectEqual(@as(u8, 0), r.code); // never blocking
    try testing.expect(r.outContains("[R013] "));
    try testing.expect(r.outContains("`std.fs.cwd` is not in the zephem map"));
    try testing.expect(r.outContains("`std.totally.fake.thing` is not in the zephem map"));
}

test "cli: Z3: an absent std path is a warning, named in the short view" {
    var s = try box("r013-short");
    defer s.deinit();
    const env = try setupEnv(&s);
    const f = try s.write("unknown.zig", unknown_std_src);

    const r = try s.zcanonEnv(&.{ "check", f }, &env);
    try testing.expectEqual(@as(u8, 0), r.code); // a warning, never blocking
    try testing.expect(r.outContains("`std.fs.cwd` is not in the zephem map"));
    try testing.expect(r.outContains("`std.totally.fake.thing` is not in the zephem map"));

    const z = try s.quickEnv(&.{f}, &env);
    try testing.expect(z.outContains("[R013 warn]"));
}

test "cli: zcanon quick runs R013 by default; --no-check-existence skips only R013" {
    var s = try box("r013-quick");
    defer s.deinit();
    const env = try setupEnv(&s);
    const f = try s.write("unknown.zig", unknown_std_src ++ "fn g() void { _ = std.mem.indexOf(u8, \"ab\", \"b\"); }\n");

    const on = try s.quickEnv(&.{f}, &env);
    try testing.expect(on.outContains("R013"));
    try testing.expect(on.outContains("R011"));

    const off = try s.quickEnv(&.{ "--no-check-existence", f }, &env);
    try testing.expect(!off.outContains("R013"));
    try testing.expect(off.outContains("R011"));
}

// B33: a symlinked skills dir made `setup` write the installed (path-filled) skill over the
// repo template, and d01e863 (33d42a1 before the merge) committed it. The template must keep its placeholders, and an
// install path that resolves to the template must be refused.
fn templatePath(s: *h.Sandbox) ![]const u8 {
    return std.Io.Dir.path.join(s.gpa(), &.{ build_options.bin_dir, "..", "..", "skill", "SKILL.md" });
}

test "cli: the repo's skill template keeps its placeholders" {
    var s = try box("skill-template");
    defer s.deinit();
    const text = try std.Io.Dir.cwd().readFileAlloc(s.io, try templatePath(&s), s.gpa(), .unlimited);
    for ([_][]const u8{ "{{ZCANON}}", "{{ZEPHEM}}" }) |ph| {
        try testing.expect(std.mem.find(u8, text, ph) != null);
    }
    // zsnag is now `zcanon quick`: its placeholder is gone, and a leftover would reach the model unfilled.
    try testing.expect(std.mem.find(u8, text, "{{ZSNAG}}") == null);
}

test "cli: doctor refuses an installed skill that resolves to the template" {
    var s = try box("skill-is-template");
    defer s.deinit();
    const env = try setupEnv(&s);
    // doctor never writes, so pointing it at the real template is safe.
    const r = try s.zcanonEnv(&.{"doctor"}, &.{ env[0], .{ "ZCANON_SKILL", try templatePath(&s) } });
    try testing.expectEqual(@as(u8, 1), r.code);
    try testing.expect(r.outContains("resolves to this checkout's template"));
}

test "cli: zcanon quick rejects unknown flags instead of reading them as files" {
    var s = try box("quick-flags");
    defer s.deinit();
    const old = try s.quick(&.{"--check-existence"});
    try testing.expectEqual(@as(u8, 2), old.code);
    try testing.expect(old.errContains("R013 is on by default"));
    const bogus = try s.quick(&.{"--bogus"});
    try testing.expectEqual(@as(u8, 2), bogus.code);
    try testing.expect(bogus.errContains("unknown flag --bogus"));
}

// B34: `zig build --watch` never re-runs the build script, so the daemon kept checking a
// project against its old build graph after build.zig changed (a module added to
// build.zig was still "no module named …"). It must restart the watcher on its own.
test "cli: the daemon picks up a changed build.zig without being restarted" {
    var s = try box("daemon-buildzig");
    defer s.deinit();
    const main = try s.write("proj/main.zig", "const opts = @import(\"opts\");\npub fn main() void {\n    _ = opts.x;\n}\n");
    _ = try s.write("proj/build.zig", demo_build);
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    const proj = try s.path("proj");
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zsnag:ok — nothing to do if already gone

    // The module `opts` does not exist yet: wait (bounded) for that error.
    _ = try s.hookEnv(main, &on);
    var saw_error = false;
    for (0..300) |_| {
        try s.io.sleep(.fromMilliseconds(100), .awake);
        _ = try s.hookEnv(main, &on);
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler errors") != null) {
            saw_error = true;
            break;
        }
    }
    try testing.expect(saw_error);

    // Add the module in build.zig only; main.zig is untouched.
    const with_opts = demo_build[0 .. demo_build.len - 2] ++
        "    const o = b.addOptions();\n    o.addOption(u32, \"x\", 1);\n    exe.root_module.addOptions(\"opts\", o);\n}\n";
    _ = try s.write("proj/build.zig", with_opts);
    var clean = false;
    for (0..600) |_| {
        try s.io.sleep(.fromMilliseconds(100), .awake);
        _ = try s.hookEnv(main, &on);
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler ok") != null) {
            clean = true;
            break;
        }
    }
    try testing.expect(clean);
}

// B34, second half: while a project did not build, the daemon waited for build.zig only,
// so fixing a broken build.zig.zon was never noticed.
test "cli: the daemon recovers when only build.zig.zon is fixed" {
    var s = try box("daemon-zon");
    defer s.deinit();
    const main = try s.write("proj/main.zig", "pub fn main() void {}\n");
    _ = try s.write("proj/build.zig", demo_build);
    _ = try s.write("proj/build.zig.zon", "this is not zon\n");
    const on = [_][2][]const u8{.{ "ZCANON_DAEMON", "1" }};
    const proj = try s.path("proj");
    defer _ = s.zcanonEnv(&.{ "build-check", "stop", proj }, &on) catch {}; // zsnag:ok — nothing to do if already gone

    _ = try s.hookEnv(main, &on);
    var down = false;
    for (0..300) |_| {
        try s.io.sleep(.fromMilliseconds(100), .awake);
        _ = try s.hookEnv(main, &on);
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "does not build") != null) {
            down = true;
            break;
        }
    }
    try testing.expect(down);

    try std.Io.Dir.cwd().deleteFile(s.io, try s.path("proj/build.zig.zon"));
    var ok = false;
    for (0..600) |_| {
        try s.io.sleep(.fromMilliseconds(100), .awake);
        _ = try s.hookEnv(main, &on);
        const st = try s.zcanonEnv(&.{ "build-check", "status", proj }, &on);
        if (std.mem.find(u8, st.stdout, "compiler ok") != null) {
            ok = true;
            break;
        }
    }
    try testing.expect(ok);
}

// ---- shell edits (Bash) -------------------------------------------------------

/// A sandbox home with a stamp: the first Bash hook run only creates the stamp (there is
/// nothing to compare against yet) and reports nothing.
fn bashHome(s: *h.Sandbox) ![2][2][]const u8 {
    const home = try s.path("home");
    try std.Io.Dir.cwd().createDirPath(s.io, home);
    const env = [2][2][]const u8{ .{ "HOME", home }, .{ "ZCANON_STAMP", try s.path("stamp") } };
    const first = try s.hookBash(home, "true", &env);
    try testing.expectEqualStrings("", first.stdout);
    try testing.expect(s.exists("stamp"));
    return env;
}

/// Give `rel` a modification time `secs` seconds after the stamp's: a file written right after
/// the stamp can share its timestamp on a coarse-clock filesystem and would not count as changed.
fn touchAfterStamp(s: *h.Sandbox, rel: []const u8, secs: usize) !void {
    const stamp = try std.Io.Dir.cwd().statFile(s.io, try s.path("stamp"), .{});
    const t = stamp.mtime.nanoseconds + @as(i96, @intCast(secs)) * std.time.ns_per_s;
    // Through a file handle: `Dir.setTimestamps` is an unimplemented panic on Windows in Zig 0.17.
    const f = try std.Io.Dir.cwd().openFile(s.io, try s.path(rel), .{ .mode = .read_write });
    defer f.close(s.io);
    try f.setTimestamps(s.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(t) } });
}

test "cli: Z14: a Bash run checks recent files' folders, the working folder and named paths, not all of home" {
    var s = try box("bash-recent");
    defer s.deinit();
    const env = try bashHome(&s);

    // Nothing edited: `cd ~` stays silent.
    const quiet = try s.hookBash(try s.path("home"), "cd ~; ls", &env);
    try testing.expectEqualStrings("", quiet.stdout);

    // An edit through Write puts known.zig on the recent list.
    const known = try s.write("home/proj/src/known.zig", clean_zig);
    _ = try s.hookEnv(known, &env);
    try testing.expect(s.exists("config/recent.tsv"));

    // Then a shell command changes known.zig, adds a file beside it, one in the working
    // folder, one it names by a relative path, and one far away that nothing points at.
    _ = try s.write("home/proj/src/known.zig", dirty_zig);
    _ = try s.write("home/proj/src/sibling.zig", dirty_zig);
    _ = try s.write("home/ws/here.zig", dirty_zig);
    _ = try s.write("home/named/n.zig", dirty_zig);
    _ = try s.write("home/far/away/deep.zig", dirty_zig);
    for ([_][]const u8{ "home/proj/src/known.zig", "home/proj/src/sibling.zig", "home/ws/here.zig", "home/named/n.zig", "home/far/away/deep.zig" }) |rel|
        try touchAfterStamp(&s, rel, 1);
    const r = try s.hookBash(try s.path("home/ws"), "python3 edit.py && sed -i 's/a/b/' ../named/n.zig", &env);
    const ctx = (try h.additionalContext(s.gpa(), r.stdout)).?;
    for ([_][]const u8{ "known.zig", "sibling.zig", "here.zig", "n.zig" }) |name|
        try testing.expect(std.mem.find(u8, ctx, name) != null);
    // The limit the owner chose (2026-12-11): an unrelated new file is found by its first edit.
    try testing.expect(std.mem.find(u8, ctx, "deep.zig") == null);
}

test "cli: a Bash run skips the .zig files Zig itself writes (dependencies, Windows global cache)" {
    var s = try box("bash-zig-owned");
    defer s.deinit();
    const env = try bashHome(&s);

    _ = try s.write("home/ws/mine.zig", dirty_zig);
    _ = try s.write("home/ws/zig-pkg/dep-0.1.0-abc/src/dep.zig", dirty_zig);
    _ = try s.write("home/AppData/Local/zig/b/0123/builtin.zig", dirty_zig);
    try touchAfterStamp(&s, "home/ws/mine.zig", 1);
    try touchAfterStamp(&s, "home/ws/zig-pkg/dep-0.1.0-abc/src/dep.zig", 1);
    try touchAfterStamp(&s, "home/AppData/Local/zig/b/0123/builtin.zig", 1);
    const r = try s.hookBash(try s.path("home/ws"), "zig build", &env);
    const ctx = (try h.additionalContext(s.gpa(), r.stdout)).?;
    try testing.expect(std.mem.find(u8, ctx, "mine.zig") != null);
    try testing.expect(std.mem.find(u8, ctx, "dep.zig") == null);
    // Nothing outside the working folder's own files is searched (Z14).
    try testing.expect(std.mem.find(u8, ctx, "builtin.zig") == null);
}

test "cli: a Bash run that changed many .zig files checks the newest and lists the rest" {
    var s = try box("bash-newest");
    defer s.deinit();
    const env = try bashHome(&s);

    // 22 files with explicit, increasing mtimes after the stamp: f0 and f1 are the oldest.
    for (0..22) |i| {
        const rel = try s.gpa().print("home/ws/f{d}.zig", .{i});
        _ = try s.write(rel, clean_zig);
        try touchAfterStamp(&s, rel, i + 1);
    }
    const r = try s.hookBash(try s.path("home/ws"), "zig fmt .", &env);
    const ctx = (try h.additionalContext(s.gpa(), r.stdout)).?;
    try testing.expect(std.mem.find(u8, ctx, "changed 22 .zig files; only the 20 newest were checked") != null);
    const rest = ctx[std.mem.find(u8, ctx, "on the others:").?..];
    try testing.expect(std.mem.find(u8, rest, "f0.zig") != null);
    try testing.expect(std.mem.find(u8, rest, "f1.zig") != null);
    try testing.expect(std.mem.find(u8, rest, "f21.zig") == null);
}

// Z8: zephem's one command for a map out of step with the compiler is `zephem regen --sweep`;
// zcanon named two older command chains in two places.
test "cli: Z8: a map pinned to another Zig names zephem's regen command" {
    var s = try box("stale-map");
    defer s.deinit();
    const env = try setupEnv(&s);
    _ = try s.write("data/PINNED", "zig 0.0.1\n");
    const f = try s.write("a.zig", "const std = @import(\"std\");\n");
    const stale = [_][2][]const u8{ env[0], env[1], .{ "ZEPHEM_DATA", try s.path("data") } };

    const z = try s.quickEnv(&.{f}, &stale);
    try testing.expect(z.errContains("pinned to zig 0.0.1"));
    try testing.expect(z.errContains("`zephem regen --sweep`"));
    try testing.expect(!z.errContains("zephem std"));
}

// Z9: zcanon no longer strips parameter prose from signatures; zephem does. If a map ever
// carries a function signature with `///` in it again, R012 skips that function, and this
// test says so instead of letting it pass unseen.
test "cli: Z9: no function signature in zephem's table carries inline doc prose" {
    var s = try box("sig-prose");
    defer s.deinit();
    const env = try setupEnv(&s);
    const table = try std.Io.Dir.cwd().readFileAlloc(s.io, env[0][1], s.gpa(), .unlimited);
    var rows = std.mem.splitScalar(u8, table, '\n');
    var functions: usize = 0;
    while (rows.next()) |row| {
        var cols = std.mem.splitScalar(u8, row, '\t');
        _ = cols.next() orelse continue; // path
        _ = cols.next() orelse continue; // depth
        const kind = cols.next() orelse continue;
        if (!std.mem.eql(u8, kind, "fn")) continue;
        _ = cols.next(); // name
        _ = cols.next(); // n_children
        _ = cols.next(); // detail
        const sig = cols.next() orelse continue;
        functions += 1;
        try testing.expect(std.mem.find(u8, sig, "///") == null);
    }
    try testing.expect(functions > 1000);
}

// Z17: `zig version` was asked four ways (the hook's cache, and a fresh spawn each in zsnag,
// setup and the daemon). All go through zigver now, so zsnag fills and reuses the cache too.
test "cli: Z17: zcanon quick takes the Zig version from the shared cache and fills it" {
    var s = try box("zigver-shared");
    defer s.deinit();
    const env = try setupEnv(&s);
    const f = try s.write("a.zig", "const std = @import(\"std\");\n");
    try testing.expect(!s.exists("config/zig-version"));

    _ = try s.quickEnv(&.{f}, &env);
    try testing.expect(s.exists("config/zig-version"));

    // A cached answer is believed: plant another version under the same key and the stale-map
    // warning quotes it, which a fresh `zig version` never would.
    const line = try std.Io.Dir.cwd().readFileAlloc(s.io, try s.path("config/zig-version"), s.gpa(), .unlimited);
    const tab = std.mem.findScalarLast(u8, line, '\t').?;
    _ = try s.write("config/zig-version", try s.gpa().print("{s}\t9.9.9\n", .{line[0..tab]}));
    const z = try s.quickEnv(&.{f}, &env);
    try testing.expect(z.errContains("but you are on 9.9.9"));
}
