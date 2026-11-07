const std = @import("std");
const builtin = @import("builtin");
const glsl = std.spirv.glsl;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const Sampler = @SpirvType(.sampler);
const Image = @SpirvType(.{ .image = .{
    .usage = .{ .sampled = u32 },
    .format = .unknown,
    .dim = .@"2d",
    .depth = .unknown,
    .arrayed = false,
    .multisampled = false,
    .access = .unknown,
} });
const SampledImage = @SpirvType(.{ .sampled_image = Image });
const StorageImage = @SpirvType(.{ .image = .{
    .usage = .{ .storage = u32 },
    .format = .unknown,
    .dim = .@"2d",
    .depth = .unknown,
    .arrayed = false,
    .multisampled = false,
    .access = .unknown,
} });
const RuntimeArray = @SpirvType(.{ .runtime_array = u32 });
const AccelerationStructure = @SpirvType(.acceleration_structure);
const RayQuery = @SpirvType(.ray_query);

const RuntimeArrayBuf = extern struct { e: RuntimeArray };

const sampler = @extern(*addrspace(.constant) const Sampler, .{
    .name = "sampler",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
});
const sampled_image = @extern(*addrspace(.constant) const SampledImage, .{
    .name = "sampled_image",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
});
const storage_image = @extern(*addrspace(.constant) const StorageImage, .{
    .name = "storage_image",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 2 } },
});
const runtime_array = @extern(*addrspace(.storage_buffer) const RuntimeArrayBuf, .{
    .name = "runtime_array",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 3 } },
});

test "@SpirvType" {
    if (builtin.cpu.arch.isSpirv() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest;

    _ = sampler;
    _ = sampled_image;
    _ = storage_image;
    _ = runtime_array;
}

test "@ptrCast to first field type" {
    if (builtin.cpu.arch.isSpirv() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest;

    const Inner = extern struct { a: u32 };
    const Outer = extern struct { a: Inner, b: u32 };
    var outer: Outer = undefined;
    var inner: *Inner = @ptrCast(&outer);
    _ = &inner;
}

test "@SpirvType equality" {
    if (builtin.cpu.arch.isSpirv() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest;

    try expect(@SpirvType(.sampler) == Sampler);
    try expect(@SpirvType(.{ .runtime_array = u32 }) == RuntimeArray);
    try expect(@SpirvType(.{ .sampled_image = Image }) == SampledImage);
    try expect(@SpirvType(.{ .image = .{
        .usage = .{ .sampled = u32 },
        .format = .unknown,
        .dim = .@"2d",
        .depth = .unknown,
        .arrayed = false,
        .multisampled = false,
        .access = .unknown,
    } }) == Image);
    try expect(@SpirvType(.{ .image = .{
        .usage = .{ .sampled = u32 },
        .format = .unknown,
        .dim = .@"3d",
        .depth = .unknown,
        .arrayed = false,
        .multisampled = false,
        .access = .unknown,
    } }) != Image);
    try expect(@SpirvType(.{ .runtime_array = u32 }) != @SpirvType(.{ .runtime_array = u8 }));
    try expect(@SpirvType(.sampler) != @SpirvType(.{ .runtime_array = u32 }));
    try expect(@SpirvType(.acceleration_structure) == AccelerationStructure);
    try expect(@SpirvType(.ray_query) == RayQuery);
    try expect(@SpirvType(.acceleration_structure) != @SpirvType(.ray_query));
    try expect(@SpirvType(.acceleration_structure) != Sampler);
    try expect(@SpirvType(.ray_query) != Sampler);
}

test "GLSL.std.450" {
    const eps: comptime_float = std.math.floatEps(f16);

    try expectEqual(-1, glsl.sign(@as(f16, -5)));
    try expectEqual(-1, glsl.sign(@as(f32, -5)));
    try expectEqual(-1, glsl.sign(@as(i16, -5)));
    try expectEqual(-1, glsl.sign(@as(i32, -5)));
    try expectEqual(-1, glsl.sign(@as(i64, -5)));

    try expectApproxEqAbs(std.math.pi * 0.5, glsl.asin(@as(f16, 1.0)), eps);
    try expectApproxEqAbs(0, glsl.acos(@as(f16, 1.0)), eps);
    try expectApproxEqAbs(std.math.pi * 0.25, glsl.atan(@as(f16, 1.0)), eps);
    try expectApproxEqAbs(std.math.pi * 0.25, glsl.atan2(@as(f16, 1.0), 1), eps);
    try expectApproxEqAbs(81, glsl.pow(@as(f16, 3), 4), eps);

    try expectApproxEqAbs(std.math.pi * 0.5, glsl.asin(@as(f32, 1.0)), eps);
    try expectApproxEqAbs(0, glsl.acos(@as(f32, 1.0)), eps);
    try expectApproxEqAbs(std.math.pi * 0.25, glsl.atan(@as(f32, 1.0)), eps);
    try expectApproxEqAbs(std.math.pi * 0.25, glsl.atan2(@as(f32, 1.0), 1), eps);
    try expectApproxEqAbs(81, glsl.pow(@as(f32, 3), 4), eps);

    try expectApproxEqAbs(0.245, glsl.fract(@as(f16, 0.245)), eps);
    try expectApproxEqAbs(4, glsl.mix(@as(f16, 2), 6, 0.5), eps);
    try expectEqual(1, glsl.step(@as(f16, 2), 6));
    try expectEqual(0, glsl.step(@as(f16, 6), 2));
    try expectApproxEqAbs(0.5, glsl.smoothstep(@as(f16, 4), 8, 6), eps);

    try expectApproxEqAbs(0.245, glsl.fract(@as(f32, 0.245)), eps);
    try expectApproxEqAbs(4, glsl.mix(@as(f32, 2), 6, 0.5), eps);
    try expectEqual(1, glsl.step(@as(f32, 2), 6));
    try expectEqual(0, glsl.step(@as(f32, 6), 2));
    try expectApproxEqAbs(0.5, glsl.smoothstep(@as(f32, 4), 8, 6), eps);

    try expectApproxEqAbs(0.245, glsl.fract(@as(f64, 0.245)), eps);
    try expectApproxEqAbs(4, glsl.mix(@as(f64, 2), 6, 0.5), eps);
    try expectEqual(1, glsl.step(@as(f64, 2), 6));
    try expectEqual(0, glsl.step(@as(f64, 6), 2));
    try expectApproxEqAbs(0.5, glsl.smoothstep(@as(f64, 4), 8, 6), eps);

    const f16x3 = @Vector(3, f16);
    try expectApproxEqAbs(@sqrt(14.0), glsl.length(f16x3{ 1, 2, 3 }), eps);
    try expectApproxEqAbs(@sqrt(3.0), glsl.distance(f16x3{ 1, 2, 3 }, f16x3{ 2, 3, 4 }), eps);
    try expect(@reduce(.And, f16x3{ -1, -4, 3 } == glsl.cross(f16x3{ 1, 2, 3 }, f16x3{ 1, 5, 7 })));
    try expect(@reduce(.And, f16x3{ 0, 1, 0 } == glsl.normalize(f16x3{ 0, 4, 0 })));
    try expect(@reduce(.And, f16x3{ 1, 1, 0 } == glsl.reflect(f16x3{ -1, 1, 0 }, f16x3{ 1, 0, 0 })));
    try expect(@reduce(.And, f16x3{ -1, 1, 0 } == glsl.refract(f16x3{ -1, 1, 0 }, f16x3{ 1, 0, 0 }, 1)));

    const f32x3 = @Vector(3, f32);
    try expectApproxEqAbs(@sqrt(14.0), glsl.length(f32x3{ 1, 2, 3 }), eps);
    try expectApproxEqAbs(@sqrt(3.0), glsl.distance(f32x3{ 1, 2, 3 }, f32x3{ 2, 3, 4 }), eps);
    try expect(@reduce(.And, f32x3{ -1, -4, 3 } == glsl.cross(f32x3{ 1, 2, 3 }, f32x3{ 1, 5, 7 })));
    try expect(@reduce(.And, f32x3{ 0, 1, 0 } == glsl.normalize(f32x3{ 0, 4, 0 })));
    try expect(@reduce(.And, f32x3{ 1, 1, 0 } == glsl.reflect(f32x3{ -1, 1, 0 }, f32x3{ 1, 0, 0 })));
    try expect(@reduce(.And, f32x3{ -1, 1, 0 } == glsl.refract(f32x3{ -1, 1, 0 }, f32x3{ 1, 0, 0 }, 1)));

    const f64x3 = @Vector(3, f64);
    try expectApproxEqAbs(@sqrt(14.0), glsl.length(f64x3{ 1, 2, 3 }), eps);
    try expectApproxEqAbs(@sqrt(3.0), glsl.distance(f64x3{ 1, 2, 3 }, f64x3{ 2, 3, 4 }), eps);
    try expect(@reduce(.And, f64x3{ -1, -4, 3 } == glsl.cross(f64x3{ 1, 2, 3 }, f64x3{ 1, 5, 7 })));
    try expect(@reduce(.And, f64x3{ 0, 1, 0 } == glsl.normalize(f64x3{ 0, 4, 0 })));
    try expect(@reduce(.And, f64x3{ 1, 1, 0 } == glsl.reflect(f64x3{ -1, 1, 0 }, f64x3{ 1, 0, 0 })));
    try expect(@reduce(.And, f64x3{ -1, 1, 0 } == glsl.refract(f64x3{ -1, 1, 0 }, f64x3{ 1, 0, 0 }, 1)));

    try expectEqual(20, glsl.clamp(@as(f16, 10), 20, 30));
    try expectEqual(20, glsl.clamp(@as(f32, 10), 20, 30));
    try expectEqual(20, glsl.clamp(@as(f64, 10), 20, 30));
    try expectEqual(20, glsl.clamp(@as(i32, 10), 20, 30));
    try expectEqual(20, glsl.clamp(@as(u32, 10), 20, 30));
    try expectEqual(20, glsl.clamp(@as(i64, 10), 20, 30));
    try expectEqual(20, glsl.clamp(@as(u64, 10), 20, 30));
}
