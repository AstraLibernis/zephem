const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("twin", .{ .root_source_file = b.path("twin.zig") });
}
