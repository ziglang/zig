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

fn __roundh(x: compiler_rt.f16.Abi) callconv(.c) compiler_rt.f16.Abi {
    return compiler_rt.f16.toAbi(round_f16(compiler_rt.f16.fromAbi(x)));
}
fn round_f16(x: f16) f16 {
    return @floatCast(round_f32(x));
}

fn roundf(x: compiler_rt.f32.Abi) callconv(.c) compiler_rt.f32.Abi {
    return compiler_rt.f32.toAbi(round_f32(compiler_rt.f32.fromAbi(x)));
}
fn round_f32(x: f32) f32 {
    const f32_toint = 1.0 / float.epsilon(f32);
    const u: u32 = @bitCast(x);
    const e = (u >> 23) & 0xFF;

    if (e >= 0x7F + 23) return x;

    const negate = u >> 31 != 0;
    const abs_x = if (negate) -x else x;

    if (e < 0x7F - 1) {
        if (compiler_rt.want_float_exceptions) std.mem.doNotOptimizeAway(abs_x + f32_toint);
        return 0 * @as(f32, @bitCast(u));
    }

    const y: f32 = abs_x + f32_toint - f32_toint - abs_x;
    const result = y + if (y > 0.5) abs_x - 1 else if (y <= -0.5) abs_x + 1 else abs_x;
    return if (negate) -result else result;
}

fn round(x: compiler_rt.f64.Abi) callconv(.c) compiler_rt.f64.Abi {
    return compiler_rt.f64.toAbi(round_f64(compiler_rt.f64.fromAbi(x)));
}

fn round_f64(x: f64) f64 {
    const f64_toint = 1.0 / float.epsilon(f64);
    const u: u64 = @bitCast(x);
    const e = (u >> 52) & 0x7FF;

    if (e >= 0x3FF + 52) return x;

    const negate = u >> 63 != 0;
    const abs_x = if (negate) -x else x;

    if (e < 0x3ff - 1) {
        if (compiler_rt.want_float_exceptions) std.mem.doNotOptimizeAway(abs_x + f64_toint);
        return 0 * @as(f64, @bitCast(u));
    }

    const y: f64 = abs_x + f64_toint - f64_toint - abs_x;
    const result = y + if (y > 0.5) abs_x - 1 else if (y <= -0.5) abs_x + 1 else abs_x;
    return if (negate) -result else result;
}

fn __roundx(x: compiler_rt.f80.Abi) callconv(.c) compiler_rt.f80.Abi {
    return compiler_rt.f80.toAbi(round_f80(compiler_rt.f80.fromAbi(x)));
}
fn round_f80(x: f80) f80 {
    return @floatCast(round_f128(x));
}

fn roundq(x: compiler_rt.f128.Abi) callconv(.c) compiler_rt.f128.Abi {
    return compiler_rt.f128.toAbi(round_f128(compiler_rt.f128.fromAbi(x)));
}
fn round_f128(x: f128) f128 {
    const f128_toint = 1.0 / float.epsilon(f128);
    const u: u128 = @bitCast(x);
    const e = (u >> 112) & 0x7FFF;

    if (e >= 0x3FFF + 112) return x;

    const negate = u >> 127 != 0;
    const abs_x = if (negate) -x else x;

    if (e < 0x3FFF - 1) {
        if (compiler_rt.want_float_exceptions) std.mem.doNotOptimizeAway(abs_x + f128_toint);
        return 0 * @as(f128, @bitCast(u));
    }

    const y: f128 = abs_x + f128_toint - f128_toint - abs_x;
    const result = y + if (y > 0.5) abs_x - 1 else if (y <= -0.5) abs_x + 1 else abs_x;
    return if (negate) -result else result;
}

fn roundl(x: c_longdouble) callconv(.c) c_longdouble {
    switch (@typeInfo(c_longdouble).float.bits) {
        64 => return round_f64(x),
        80 => return round_f80(x),
        128 => return round_f128(x),
        else => comptime unreachable,
    }
}

test round_f16 {
    try expect(round_f16(1.3) == 1.0);
    try expect(round_f16(-1.3) == -1.0);
    try expect(round_f16(1.8) == 2.0);
    try expect(round_f16(-1.8) == -2.0);
    try expect(float.isPositiveZero(round_f16(0.2)));
    try expect(float.isNegativeZero(round_f16(-0.2)));
    try expect(float.isPositiveZero(round_f16(0.0)));
    try expect(float.isNegativeZero(round_f16(-0.0)));
    try expect(float.isPositiveInf(round_f16(float.inf(f32))));
    try expect(float.isNegativeInf(round_f16(-float.inf(f32))));
    try expect(float.isNan(round_f16(float.nan(f32))));
}

test round_f32 {
    try expect(round_f32(1.3) == 1.0);
    try expect(round_f32(-1.3) == -1.0);
    try expect(round_f32(1.8) == 2.0);
    try expect(round_f32(-1.8) == -2.0);
    try expect(float.isPositiveZero(round_f32(0.2)));
    try expect(float.isNegativeZero(round_f32(-0.2)));
    try expect(float.isPositiveZero(round_f32(0.0)));
    try expect(float.isNegativeZero(round_f32(-0.0)));
    try expect(float.isPositiveInf(round_f32(float.inf(f32))));
    try expect(float.isNegativeInf(round_f32(-float.inf(f32))));
    try expect(float.isNan(round_f32(float.nan(f32))));
}

test round_f64 {
    try expect(round_f64(1.3) == 1.0);
    try expect(round_f64(-1.3) == -1.0);
    try expect(round_f64(1.8) == 2.0);
    try expect(round_f64(-1.8) == -2.0);
    try expect(float.isPositiveZero(round_f64(0.2)));
    try expect(float.isNegativeZero(round_f64(-0.2)));
    try expect(float.isPositiveZero(round_f64(0.0)));
    try expect(float.isNegativeZero(round_f64(-0.0)));
    try expect(float.isPositiveInf(round_f64(float.inf(f64))));
    try expect(float.isNegativeInf(round_f64(-float.inf(f64))));
    try expect(float.isNan(round_f64(float.nan(f64))));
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

test round_f128 {
    try expect(round_f128(1.3) == 1.0);
    try expect(round_f128(-1.3) == -1.0);
    try expect(round_f128(1.8) == 2.0);
    try expect(round_f128(-1.8) == -2.0);
    try expect(float.isPositiveZero(round_f128(0.2)));
    try expect(float.isNegativeZero(round_f128(-0.2)));
    try expect(float.isPositiveZero(round_f128(0.0)));
    try expect(float.isNegativeZero(round_f128(-0.0)));
    try expect(float.isPositiveInf(round_f128(float.inf(f128))));
    try expect(float.isNegativeInf(round_f128(-float.inf(f128))));
    try expect(float.isNan(round_f128(float.nan(f128))));
}
