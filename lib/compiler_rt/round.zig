const builtin = @import("builtin");

const std = @import("std");
const float = std.math.float;
const expect = std.testing.expect;

const compiler_rt = @import("../compiler_rt.zig");
const symbol = compiler_rt.symbol;

comptime {
    symbol(&__roundh, "__roundh");
    symbol(&roundf, "roundf");
    symbol(&round, "round");
    symbol(&__roundx, "__roundx");
    symbol(&roundq, "roundf128");
    if (compiler_rt.have_c_longdouble) symbol(&roundl, "roundl");
}

fn roundGeneric(comptime F: type, x: F) F {
    const to_int = 1.0 / float.epsilon(F);
    const u: @Int(.unsigned, @bitSizeOf(F)) = @bitCast(x);
    const fractional_bits = float.fractionalBits(F);
    const exp_mask = (1 << float.exponentBits(F)) - 1;
    const e = (u >> fractional_bits) & exp_mask;

    if (e >= (exp_mask / 2) + fractional_bits) return x;

    const negate = u >> (@bitSizeOf(F) - 1) != 0;
    const abs_x = if (negate) -x else x;

    if (e < (exp_mask / 2) - 1) return if (negate) -0.0 else 0.0;

    const y: F = abs_x + to_int - to_int - abs_x;
    const result = y + if (y > 0.5) abs_x - 1 else if (y <= -0.5) abs_x + 1 else abs_x;
    return if (negate) -result else result;
}

fn __roundh(x: compiler_rt.f16.Abi) callconv(.c) compiler_rt.f16.Abi {
    return compiler_rt.f16.toAbi(roundGeneric(f16, compiler_rt.f16.fromAbi(x)));
}

fn roundf(x: compiler_rt.f32.Abi) callconv(.c) compiler_rt.f32.Abi {
    return compiler_rt.f32.toAbi(roundGeneric(f32, compiler_rt.f32.fromAbi(x)));
}

fn round(x: compiler_rt.f64.Abi) callconv(.c) compiler_rt.f64.Abi {
    return compiler_rt.f64.toAbi(roundGeneric(f64, compiler_rt.f64.fromAbi(x)));
}

fn __roundx(x: compiler_rt.f80.Abi) callconv(.c) compiler_rt.f80.Abi {
    return compiler_rt.f80.toAbi(round_f80(compiler_rt.f80.fromAbi(x)));
}

fn round_f80(x: f80) f80 {
    return @floatCast(roundGeneric(f128, x));
}

fn roundq(x: compiler_rt.f128.Abi) callconv(.c) compiler_rt.f128.Abi {
    return compiler_rt.f128.toAbi(roundGeneric(f128, compiler_rt.f128.fromAbi(x)));
}

fn roundl(x: c_longdouble) callconv(.c) c_longdouble {
    switch (@typeInfo(c_longdouble).float.bits) {
        64 => return roundGeneric(f64, x),
        80 => return round_f80(x),
        128 => return roundGeneric(f128, x),
        else => comptime unreachable,
    }
}

test "roundGeneric f16" {
    try expect(roundGeneric(f16, 1.3) == 1.0);
    try expect(roundGeneric(f16, -1.3) == -1.0);
    try expect(roundGeneric(f16, 1.8) == 2.0);
    try expect(roundGeneric(f16, -1.8) == -2.0);
    try expect(float.isPositiveZero(roundGeneric(f16, 0.2)));
    try expect(float.isNegativeZero(roundGeneric(f16, -0.2)));
    try expect(float.isPositiveZero(roundGeneric(f16, 0.0)));
    try expect(float.isNegativeZero(roundGeneric(f16, -0.0)));
    try expect(float.isPositiveInf(roundGeneric(f16, float.inf(f32))));
    try expect(float.isNegativeInf(roundGeneric(f16, -float.inf(f32))));
    try expect(float.isNan(roundGeneric(f16, float.nan(f32))));
}

test "roundGeneric f32" {
    try expect(roundGeneric(f32, 1.3) == 1.0);
    try expect(roundGeneric(f32, -1.3) == -1.0);
    try expect(roundGeneric(f32, 1.8) == 2.0);
    try expect(roundGeneric(f32, -1.8) == -2.0);
    try expect(float.isPositiveZero(roundGeneric(f32, 0.2)));
    try expect(float.isNegativeZero(roundGeneric(f32, -0.2)));
    try expect(float.isPositiveZero(roundGeneric(f32, 0.0)));
    try expect(float.isNegativeZero(roundGeneric(f32, -0.0)));
    try expect(float.isPositiveInf(roundGeneric(f32, float.inf(f32))));
    try expect(float.isNegativeInf(roundGeneric(f32, -float.inf(f32))));
    try expect(float.isNan(roundGeneric(f32, float.nan(f32))));
}

test "roundGeneric f64" {
    try expect(roundGeneric(f64, 1.3) == 1.0);
    try expect(roundGeneric(f64, -1.3) == -1.0);
    try expect(roundGeneric(f64, 1.8) == 2.0);
    try expect(roundGeneric(f64, -1.8) == -2.0);
    try expect(float.isPositiveZero(roundGeneric(f64, 0.2)));
    try expect(float.isNegativeZero(roundGeneric(f64, -0.2)));
    try expect(float.isPositiveZero(roundGeneric(f64, 0.0)));
    try expect(float.isNegativeZero(roundGeneric(f64, -0.0)));
    try expect(float.isPositiveInf(roundGeneric(f64, float.inf(f64))));
    try expect(float.isNegativeInf(roundGeneric(f64, -float.inf(f64))));
    try expect(float.isNan(roundGeneric(f64, float.nan(f64))));
}

test round_f80 {
    try expect(round_f80(1.3) == 1.0);
    try expect(round_f80(-1.3) == -1.0);
    try expect(round_f80(1.8) == 2.0);
    try expect(round_f80(-1.8) == -2.0);
    try expect(float.isPositiveZero(round_f80(0.2)));
    try expect(float.isNegativeZero(round_f80(-0.2)));
    try expect(float.isPositiveZero(round_f80(0.0)));
    try expect(float.isNegativeZero(round_f80(-0.0)));
    try expect(float.isPositiveInf(round_f80(float.inf(f64))));
    try expect(float.isNegativeInf(round_f80(-float.inf(f64))));
    try expect(float.isNan(round_f80(float.nan(f64))));
}

test "roundGeneric f128" {
    try expect(roundGeneric(f128, 1.3) == 1.0);
    try expect(roundGeneric(f128, -1.3) == -1.0);
    try expect(roundGeneric(f128, 1.8) == 2.0);
    try expect(roundGeneric(f128, -1.8) == -2.0);
    try expect(float.isPositiveZero(roundGeneric(f128, 0.2)));
    try expect(float.isNegativeZero(roundGeneric(f128, -0.2)));
    try expect(float.isPositiveZero(roundGeneric(f128, 0.0)));
    try expect(float.isNegativeZero(roundGeneric(f128, -0.0)));
    try expect(float.isPositiveInf(roundGeneric(f128, float.inf(f128))));
    try expect(float.isNegativeInf(roundGeneric(f128, -float.inf(f128))));
    try expect(float.isNan(roundGeneric(f128, float.nan(f128))));
}
