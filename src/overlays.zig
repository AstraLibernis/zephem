// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! overlays.zig — the derived overlays (ports of `scripts/build_{canon,consensus,callcard,doccov,
//! sigshape}.nu`). Each is a pure relational transform over the committed extracted streams,
//! producing one derived table, in its own file under `overlays/`. No Zig is read here — only the
//! datasets. A new overlay is one file there and one entry in `all`.
const Ctx = @import("ctx.zig").Ctx;
const rel = @import("relation.zig");

pub const Overlay = struct {
    name: []const u8, // derived/<name>.tsv and SHA256SUMS.<name>
    derive: *const fn (Ctx, []const u8) anyerror!rel.Table,
};

/// Every overlay, in build order.
pub const all = [_]Overlay{
    .{ .name = "canon", .derive = @import("overlays/canon.zig").derive },
    .{ .name = "consensus", .derive = @import("overlays/consensus.zig").derive },
    .{ .name = "callcard", .derive = @import("overlays/callcard.zig").derive },
    .{ .name = "doccov", .derive = @import("overlays/doccov.zig").derive },
    .{ .name = "sigshape", .derive = @import("overlays/sigshape.zig").derive },
};
