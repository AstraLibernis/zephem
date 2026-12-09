// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! build.zig — zephem builds by Zig. One `zephem` binary with subcommands; each named step
//! below invokes it with the matching subcommand. `reflect/resolve.zig` is NOT built here —
//! it is a compile-per-container template the `depth` subcommand rewrites and `zig run`s.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Default to ReleaseSafe, not Debug: the query commands are ~10x faster (`map doc` 330 ms →
    // 33 ms) and the integrity asserts stay live — ReleaseFast would elide them.
    // `-Doptimize=Debug` still works for debugging.
    const optimize = b.option(std.lang.Optimize, "optimize", "optimization mode (default: safe)") orelse .safe;

    // The three engines live in their own directories (parse/ · reflect/ · derive/); the ex-Nushell
    // orchestration, relational lib, overlays, query, and docs live in src/. The parser and index
    // engines are imported as modules so `zephem std` drives them in-process.
    const parse_mod = b.createModule(.{ .root_source_file = b.path("parse/walk.zig"), .target = target, .optimize = optimize });
    // `derive` splits paths with `parse.text` (the one dotted-path splitter), as `src/` does.
    const derive_mod = b.createModule(.{ .root_source_file = b.path("derive/index.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "parse", .module = parse_mod }} });
    const langref_mod = b.createModule(.{ .root_source_file = b.path("parse/langref.zig"), .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "zephem",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "parse", .module = parse_mod },
                .{ .name = "derive", .module = derive_mod },
                .{ .name = "langref", .module = langref_mod },
            },
        }),
    });
    b.installArtifact(exe);

    // A subcommand step: `zig build <name>` runs the installed binary with `sub` (plus any
    // trailing `-- <args>` the user passes through).
    const Sub = struct {
        fn add(bb: *std.Build, e: *std.Build.Step.Compile, name: []const u8, desc: []const u8, argv: []const []const u8) void {
            const run = bb.addRunArtifact(e);
            run.addArgs(argv);
            run.addPassthruArgs();
            bb.step(name, desc).dependOn(&run.step);
        }
    };
    Sub.add(b, exe, "std", "regenerate the core std map (parse+index+verify+manifest)", &.{"std"});
    Sub.add(b, exe, "depth", "run the L5 reflection sweep (slow; --commit/--only/--jobs …)", &.{"depth"});
    Sub.add(b, exe, "overlays", "rebuild the derived overlays (canon,consensus,callcard,doccov,sigshape)", &.{"overlays"});
    Sub.add(b, exe, "docs", "regenerate the markdown docs from templates/", &.{"docs"});
    Sub.add(b, exe, "lookup", "bake the denormalized lookup table zlook searches", &.{"lookup"});
    Sub.add(b, exe, "snapshot", "freeze the verified live map into data/versions/<zig-version>/", &.{"snapshot"});
    Sub.add(b, exe, "diff", "compare two frozen maps: `zig build diff -- 0.16.0 0.17.0 [--module std.mem]`", &.{"diff"});
    // `zig build autodoc-witness -- <out-dir>`: the live map against Zig's own autodoc extractor
    // and an independent source lister (tools/autodoc-witness/witness.zig drives it).
    {
        const witness = b.addExecutable(.{ .name = "autodoc-witness", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/autodoc-witness/witness.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }) });
        const run = b.addRunArtifact(witness);
        run.setCwd(b.path("."));
        run.setEnvironmentVariable("ZIG", b.graph.environ_map.get("ZIG") orelse b.graph.zig_exe);
        run.addPassthruArgs();
        b.step("autodoc-witness", "check the live map against autodoc and a source lister: `zig build autodoc-witness -- <out-dir>`").dependOn(&run.step);
    }
    Sub.add(b, exe, "smoke", "run the query smoke battery", &.{"test"});
    // `zig build battery [-- [--update] SUITE...]`: run zephem on the fixed cases in
    // tools/battery/cases and compare each transcript (stdout, stderr, exit) with its golden.
    const stdio_mod = b.createModule(.{ .root_source_file = b.path("src/stdio.zig"), .target = target, .optimize = .ReleaseSafe });
    {
        const battery = b.addExecutable(.{ .name = "battery", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/battery/battery.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "stdio", .module = stdio_mod }},
        }) });
        const run = b.addRunArtifact(battery);
        run.setCwd(b.path("."));
        // The installed binary, not the cached one: zephem finds the repository from its own
        // location when run outside any project, and a case checks that. Assumes the default
        // prefix (zig-out); a run with `-p` elsewhere tests the binary that is in zig-out.
        run.addArg(b.fmt("zig-out/bin/{s}", .{exe.out_filename}));
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        run.has_side_effects = true;
        b.step("battery", "compare zephem's output on fixed cases with the goldens: `zig build battery -- [--update] [cli|query|diff|maps|all]`").dependOn(&run.step);
    }
    // `zig build bench [-- [--rounds N] [--exe NAME=PATH]... [CASE...]]`: time the commands in
    // tools/bench/cases.txt through zstrata's runtimer, every run checked against the first.
    {
        const bench = b.addExecutable(.{ .name = "bench", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench/bench.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "stdio", .module = stdio_mod }},
        }) });
        const run = b.addRunArtifact(bench);
        run.setCwd(b.path("."));
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        run.has_side_effects = true;
        b.step("bench", "time zephem's commands (tools/bench/cases.txt): `zig build bench -- [--rounds N] [--exe NAME=PATH]... [CASE...]`").dependOn(&run.step);
    }

    // `zig build verify` — the FAST parity gate: map + overlays + docs each prove they rebuild.
    // Deliberately excludes the depth sweep (two full reflection passes — machine-dependent).
    // Not named `check`: tools (zcanon's background compiler, editors) take a `check` step to be
    // a type-check only and rerun it after every edit; this gate runs zephem itself. With no
    // `check` step here, zcanon type-checks zephem through its own wrapper like any project.
    const verify = b.step("verify", "fast parity gate: std --check && overlays --check && docs --check && snapshot --check");
    inline for (.{ "std", "overlays", "docs", "snapshot" }) |sub| {
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ sub, "--check" });
        verify.dependOn(&run.step);
    }
    {
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ "depth", "--check" });
        b.step("depth-check", "prove the depth overlay rebuilds (SLOW, machine-dependent)").dependOn(&run.step);
    }

    // `zig build test` — unit tests under src/test/. They reach the internals via the `zephem`
    // barrel module (a test file can't import across the module boundary directly).
    const zephem_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "parse", .module = parse_mod }},
    });
    const test_step = b.step("test", "run unit tests");
    {
        // The classifiers of the autodoc witness (tools/autodoc-witness/witness.zig).
        const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tools/autodoc-witness/witness.zig"), .target = target, .optimize = optimize }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
    {
        // The extractor engine, on a fixture std written to a temp dir.
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/parse_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "parse", .module = parse_mod }},
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
    {
        // The langref extractor is its own module (like the engines), so it is tested directly.
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/test/langref_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "langref", .module = langref_mod }},
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
    // The tests that reach the internals through the `zephem` module. `tsan`: also run under
    // ThreadSanitizer by `test-tsan` (the same list it ran before this table existed).
    const ZephemTest = struct { path: []const u8, tsan: bool };
    const zephem_tests = [_]ZephemTest{
        .{ .path = "src/test/relation_test.zig", .tsan = true },
        .{ .path = "src/test/manifest_test.zig", .tsan = true },
        .{ .path = "src/test/query_test.zig", .tsan = true },
        .{ .path = "src/test/pkg_test.zig", .tsan = true },
        .{ .path = "src/test/diff_test.zig", .tsan = true },
        .{ .path = "src/test/portability_test.zig", .tsan = true },
        .{ .path = "src/test/toolchain_test.zig", .tsan = true },
        .{ .path = "src/test/stdio_test.zig", .tsan = false },
        .{ .path = "src/test/fieldtype_test.zig", .tsan = false },
        .{ .path = "src/test/depth_test.zig", .tsan = false },
        .{ .path = "src/test/path_test.zig", .tsan = false },
    };
    for (zephem_tests) |tf| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(tf.path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zephem", .module = zephem_mod }},
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // `zig build test-tsan` — the tests that reach the `zephem` module (proc.zig runs work on
    // threads) under ThreadSanitizer, which reports data races at run time. Needs LLVM (the
    // self-hosted x86 backend does not instrument), libc, and an explicit linux-gnu target, whose
    // kernel headers ship with Zig; the native one reads /usr/include, which lacks them here.
    const tsan_step = b.step("test-tsan", "run the zephem-module tests under ThreadSanitizer (data races)");
    const tsan_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const tsan_zephem = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = tsan_target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = true,
        .imports = &.{.{ .name = "parse", .module = b.createModule(.{
            .root_source_file = b.path("parse/walk.zig"),
            .target = tsan_target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = true,
        }) }},
    });
    for (zephem_tests) |tf| {
        if (!tf.tsan) continue;
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(tf.path),
                .target = tsan_target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = true,
                .imports = &.{.{ .name = "zephem", .module = tsan_zephem }},
            }),
            .use_llvm = true,
        });
        tsan_step.dependOn(&b.addRunArtifact(t).step);
    }
}
