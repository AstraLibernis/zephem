//! Alpha module.
const std = @import("std");
/// Adds two numbers.
pub fn add(a: u32, b: u32) u32 {
    return a + b;
}
pub const Point = struct {
    x: i32,
    y: i32,
    /// Length squared.
    pub fn len2(p: Point) i32 {
        return p.x * p.x + p.y * p.y;
    }
};
test "add" {
    try std.testing.expectEqual(@as(u32, 3), add(1, 2));
}
