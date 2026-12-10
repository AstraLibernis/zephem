const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("badzon", .{ .root_source_file = b.path("badzon.zig") });
}
