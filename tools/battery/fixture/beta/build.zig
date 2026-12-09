const std = @import("std");
pub fn build(b: *std.Build) void {
    const name = "beta";
    _ = b.addModule(name, .{ .root_source_file = b.path("x.zig") });
}
