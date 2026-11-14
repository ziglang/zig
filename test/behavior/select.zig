const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const expect = std.testing.expect;

test "@select vectors" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try comptime selectVectors();
    try selectVectors();
}

fn selectVectors() !void {
    var a = @Vector(4, bool){ true, false, true, false };
    var b = @Vector(4, i32){ -1, 4, 999, -31 };
    var c = @Vector(4, i32){ -5, 1, 0, 1234 };
    _ = .{ &a, &b, &c };
    const abc = @select(i32, a, b, c);
    try expect(abc[0] == -1);
    try expect(abc[1] == 1);
    try expect(abc[2] == 999);
    try expect(abc[3] == 1234);

    var x = @Vector(4, bool){ false, false, false, true };
    var y = @Vector(4, f32){ 0.001, 33.4, 836, -3381.233 };
    var z = @Vector(4, f32){ 0.0, 312.1, -145.9, 9993.55 };
    _ = .{ &x, &y, &z };
    const xyz = @select(f32, x, y, z);
    try expect(mem.eql(f32, &@as([4]f32, xyz), &[4]f32{ 0.0, 312.1, -145.9, -3381.233 }));

    try testSelectVectors(f16);
    try testSelectVectors(f32);
    try testSelectVectors(f64);
    try testSelectVectors(f80);
    try testSelectVectors(f128);

    var vec_u0: @Vector(4, u0) = @splat(0);
    var mask_u0 = @Vector(4, bool){ true, false, true, false };
    var mask_empty = @Vector(0, i32){};
    var vec_empty = @Vector(0, i32){};
    _ = .{ &vec_u0, &mask_u0, &mask_empty, &vec_empty };
    const sel_u0 = @select(u0, mask_u0, vec_u0, vec_u0);
    const sel_u0_undefined = @select(u0, mask_u0, undefined, undefined);
    comptime if (sel_u0[0] != 0) unreachable;
    comptime if (sel_u0_undefined[1] != 0) unreachable;
    const sel_empty = @select(i32, mask_empty, vec_empty, vec_empty);
    const sel_empty_undefined = @select(i32, @Vector(0, bool){}, undefined, undefined);
    comptime if (@as(u0, @bitCast(sel_empty)) != 0) unreachable;
    comptime if (@as(u0, @bitCast(sel_empty_undefined)) != 0) unreachable;
}

fn testSelectVectors(comptime T: type) !void {
    var x = @Vector(4, bool){ false, false, false, true };
    var y = @Vector(4, T){ 0.001, 33.4, 836, -3381.233 };
    var z = @Vector(4, T){ 0.0, 312.1, -145.9, 9993.55 };
    _ = .{ &x, &y, &z };
    const xyz = @select(T, x, y, z);
    try expect(mem.eql(T, &@as([4]T, xyz), &[4]T{ 0.0, 312.1, -145.9, -3381.233 }));
}

test "@select arrays" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try comptime selectArrays();
    try selectArrays();
}

fn selectArrays() !void {
    var a = [4]bool{ false, true, false, true };
    var b = [4]usize{ 0, 1, 2, 3 };
    var c = [4]usize{ 4, 5, 6, 7 };
    _ = .{ &a, &b, &c };
    const abc = @select(usize, a, b, c);
    try expect(abc[0] == 4);
    try expect(abc[1] == 1);
    try expect(abc[2] == 6);
    try expect(abc[3] == 3);

    var x = [4]bool{ false, false, false, true };
    var y = [4]f32{ 0.001, 33.4, 836, -3381.233 };
    var z = [4]f32{ 0.0, 312.1, -145.9, 9993.55 };
    _ = .{ &x, &y, &z };
    const xyz = @select(f32, x, y, z);
    try expect(mem.eql(f32, &@as([4]f32, xyz), &[4]f32{ 0.0, 312.1, -145.9, -3381.233 }));

    try testSelectArrays(f16);
    try testSelectArrays(f32);
    try testSelectArrays(f64);
    try testSelectArrays(f80);
    try testSelectArrays(f128);
}

fn testSelectArrays(comptime T: type) !void {
    var x = [4]bool{ false, false, false, true };
    var y = [4]T{ 0.001, 33.4, 836, -3381.233 };
    var z = [4]T{ 0.0, 312.1, -145.9, 9993.55 };
    _ = .{ &x, &y, &z };
    const xyz = @select(T, x, y, z);
    try expect(mem.eql(T, &@as([4]T, xyz), &[4]T{ 0.0, 312.1, -145.9, -3381.233 }));
}

test "@select compare result" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn min(comptime V: type, lhs: V, rhs: V) V {
            return @select(@typeInfo(V).vector.child, lhs < rhs, lhs, rhs);
        }

        fn doTheTest() !void {
            try expect(@reduce(.And, min(@Vector(4, f16), .{ -1, 2, -3, 4 }, .{ 1, -2, 3, -4 }) == @Vector(4, f16){ -1, -2, -3, -4 }));
            try expect(@reduce(.And, min(@Vector(4, f32), .{ -1, 2, -3, 4 }, .{ 1, -2, 3, -4 }) == @Vector(4, f32){ -1, -2, -3, -4 }));
            try expect(@reduce(.And, min(@Vector(2, f64), .{ -1, 2 }, .{ 1, -2 }) == @Vector(2, f64){ -1, -2 }));
            try expect(@reduce(.And, min(@Vector(2, f80), .{ -1, 2 }, .{ 1, -2 }) == @Vector(2, f80){ -1, -2 }));
            try expect(@reduce(.And, min(@Vector(2, f128), .{ -1, 2 }, .{ 1, -2 }) == @Vector(2, f128){ -1, -2 }));
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}
