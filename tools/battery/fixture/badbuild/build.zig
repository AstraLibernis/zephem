const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("badbuild", .{ .root_source_file = b.path("badbuild.zig") }
}
