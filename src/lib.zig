// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! lib.zig — barrel module that re-exports zephem's internals under one name, so tests under
//! src/test/ can `@import("zephem")` and reach any module (a test file can't `@import("../x.zig")`
//! across the module boundary; a named module import is the sanctioned way in).
//!
//! Only the leaf modules that need no engine (`parse`/`derive`) imports are re-exported here — the
//! subset the current tests exercise. Add more as tests grow (a module that imports `parse`/`derive`
//! also needs those wired into the test module in build.zig).
pub const util = @import("util.zig");
pub const relation = @import("relation.zig");
pub const manifest = @import("manifest.zig");
pub const proc = @import("proc.zig");
pub const vars = @import("vars.zig");
pub const toolchain = @import("toolchain.zig");
pub const ctx = @import("ctx.zig");
pub const query = @import("query.zig");
pub const pkg = @import("pkg.zig");
pub const depth = @import("depth.zig");
pub const depth_cmd = @import("cmd/depth.zig");
pub const warm = @import("depth/warm.zig");
pub const stdio = @import("stdio.zig");
pub const fieldtype = @import("verify/fieldtype.zig");
pub const verify_std = @import("verify/std.zig");
pub const verify_depth = @import("verify/depth.zig");
pub const derive_index = @import("derive");
pub const canon = @import("overlays/canon.zig");
pub const datasheet = @import("datasheet.zig");
