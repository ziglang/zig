const builtin = @import("builtin");
const std = @import("std");

pub inline fn sign(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return switch (comptime valueType(V)) {
        .sint => ssign(v),
        .float => fsign(v),
        .uint => @compileError("expected float, signed int, or vector, got '" ++ @typeName(V) ++ "'"),
    };
}

inline fn fsign(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 6 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

inline fn ssign(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 7 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub inline fn fract(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 10 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub inline fn asin(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 16 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub inline fn acos(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 17 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub inline fn atan(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 18 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub inline fn atan2(y: anytype, x: anytype) @TypeOf(y, x) {
    const V = @TypeOf(y, x);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 25 %y %x
        : [ret] "" (-> V),
        : [V] "t" (V),
          [y] "" (@as(V, y)),
          [x] "" (@as(V, x)),
    );
}

pub inline fn pow(x: anytype, y: anytype) @TypeOf(x, y) {
    const V = @TypeOf(x, y);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 26 %x %y
        : [ret] "" (-> V),
        : [V] "t" (V),
          [x] "" (@as(V, x)),
          [y] "" (@as(V, y)),
    );
}

pub inline fn clamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
    const V = @TypeOf(v, min_v, max_v);
    return switch (comptime valueType(V)) {
        .float => fclamp(v, min_v, max_v),
        .uint => uclamp(v, min_v, max_v),
        .sint => sclamp(v, min_v, max_v),
    };
}

inline fn fclamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
    const V = @TypeOf(v, min_v, max_v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 43 %v %min_v %max_v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
          [min_v] "" (@as(V, min_v)),
          [max_v] "" (@as(V, max_v)),
    );
}

inline fn uclamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
    const V = @TypeOf(v, min_v, max_v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 44 %v %min_v %max_v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
          [min_v] "" (@as(V, min_v)),
          [max_v] "" (@as(V, max_v)),
    );
}

inline fn sclamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
    const V = @TypeOf(v, min_v, max_v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 45 %v %min_v %max_v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
          [min_v] "" (@as(V, min_v)),
          [max_v] "" (@as(V, max_v)),
    );
}

pub inline fn mix(a: anytype, b: anytype, t: @TypeOf(a, b)) @TypeOf(a, b) {
    const V = @TypeOf(a, b);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 46 %a %b %t
        : [ret] "" (-> V),
        : [V] "t" (V),
          [a] "" (@as(V, a)),
          [b] "" (@as(V, b)),
          [t] "" (@as(V, t)),
    );
}

pub inline fn step(edge: anytype, x: anytype) @TypeOf(edge, x) {
    const V = @TypeOf(edge, x);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 48 %edge %x
        : [ret] "" (-> V),
        : [V] "t" (V),
          [edge] "" (@as(V, edge)),
          [x] "" (@as(V, x)),
    );
}

pub inline fn smoothstep(edge0: anytype, edge1: anytype, x: anytype) @TypeOf(edge0, edge1, x) {
    const V = @TypeOf(edge0, edge1, x);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 49 %edge0 %edge1 %x
        : [ret] "" (-> V),
        : [V] "t" (V),
          [edge0] "" (@as(V, edge0)),
          [edge1] "" (@as(V, edge1)),
          [x] "" (@as(V, x)),
    );
}

pub inline fn length(v: anytype) @typeInfo(@TypeOf(v)).vector.child {
    const V = @TypeOf(v);
    const E = @typeInfo(V).vector.child;
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %E %glsl 66 %v
        : [ret] "" (-> E),
        : [E] "t" (E),
          [v] "" (v),
    );
}

pub inline fn distance(p0: anytype, p1: anytype) @typeInfo(@TypeOf(p0, p1)).vector.child {
    const V = @TypeOf(p0, p1);
    const E = @typeInfo(V).vector.child;
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %E %glsl 67 %p0 %p1
        : [ret] "" (-> E),
        : [E] "t" (E),
          [p0] "" (@as(V, p0)),
          [p1] "" (@as(V, p1)),
    );
}

pub inline fn cross(x: anytype, y: anytype) @TypeOf(x, y) {
    const V = @TypeOf(x, y);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 68 %x %y
        : [ret] "" (-> V),
        : [V] "t" (V),
          [x] "" (@as(V, x)),
          [y] "" (@as(V, y)),
    );
}

pub inline fn normalize(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 69 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (v),
    );
}

pub inline fn reflect(i: anytype, n: anytype) @TypeOf(i, n) {
    const V = @TypeOf(i, n);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 71 %i %n
        : [ret] "" (-> V),
        : [V] "t" (V),
          [i] "" (@as(V, i)),
          [n] "" (@as(V, n)),
    );
}

pub inline fn refract(i: anytype, n: anytype, eta: @typeInfo(@TypeOf(i, n)).vector.child) @TypeOf(i, n) {
    const V = @TypeOf(i, n);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 72 %i %n %eta
        : [ret] "" (-> V),
        : [V] "t" (V),
          [i] "" (@as(V, i)),
          [n] "" (@as(V, n)),
          [eta] "" (eta),
    );
}

const ValueType = enum { float, uint, sint };

fn valueType(comptime V: type) ValueType {
    comptime {
        return switch (@typeInfo(V)) {
            .int => |i| switch (i.signedness) {
                .signed => .sint,
                .unsigned => .uint,
            },
            .float => .float,
            .vector => |v| switch (@typeInfo(v.child)) {
                .int => |i| switch (i.signedness) {
                    .signed => .sint,
                    .unsigned => .uint,
                },
                .float => .float,
                else => unreachable,
            },
            else => @compileError("expected int, float, or vector type, got '" ++ @typeName(V) ++ "'"),
        };
    }
}
