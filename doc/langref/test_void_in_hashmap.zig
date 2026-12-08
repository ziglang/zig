const std = @import("std");
const expect = std.testing.expect;

test "turn HashMap into a set with void" {
    const allocator = std.testing.allocator;

    var map: std.hash_map.Auto(i32, void) = .empty;
    defer map.deinit(allocator);

    try map.put(allocator, 1, {});
    try map.put(allocator, 2, {});

    try expect(map.contains(2));
    try expect(!map.contains(3));

    _ = map.remove(2);
    try expect(!map.contains(2));
}

// test
