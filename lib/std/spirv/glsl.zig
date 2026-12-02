const builtin = @import("builtin");
const std = @import("std");

pub fn sign(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    const E = if (@typeInfo(V) == .vector) @typeInfo(V).vector.child else V;
    return switch (@typeInfo(E)) {
        .float => fsign(v),
        .int => |info| if (info.signedness == .signed)
            ssign(v)
        else
            @compileError("expected float, signed int, or vector, got '" ++ @typeName(V) ++ "'"),
        else => @compileError("expected int, float, or vector type, got '" ++ @typeName(V) ++ "'"),
    };
}

fn fsign(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 6 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

fn ssign(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 7 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub fn fract(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 10 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub fn asin(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 16 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub fn acos(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 17 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub fn atan(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 18 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (@as(V, v)),
    );
}

pub fn atan2(y: anytype, x: anytype) @TypeOf(y, x) {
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

pub fn pow(x: anytype, y: anytype) @TypeOf(x, y) {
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

pub fn clamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
    const V = @TypeOf(v, min_v, max_v);
    const E = if (@typeInfo(V) == .vector) @typeInfo(V).vector.child else V;
    return switch (@typeInfo(E)) {
        .float => fclamp(v, min_v, max_v),
        .int => |info| switch (info.signedness) {
            .unsigned => uclamp(v, min_v, max_v),
            .signed => sclamp(v, min_v, max_v),
        },
        else => @compileError("expected int, float, or vector type, got '" ++ @typeName(V) ++ "'"),
    };
}

fn fclamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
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

fn uclamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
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

fn sclamp(v: anytype, min_v: anytype, max_v: anytype) @TypeOf(v, min_v, max_v) {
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

pub fn mix(a: anytype, b: anytype, t: @TypeOf(a, b)) @TypeOf(a, b) {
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

pub fn step(edge: anytype, x: anytype) @TypeOf(edge, x) {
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

pub fn smoothstep(edge0: anytype, edge1: anytype, x: anytype) @TypeOf(edge0, edge1, x) {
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

pub fn length(v: anytype) @typeInfo(@TypeOf(v)).vector.child {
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

pub fn distance(p0: anytype, p1: anytype) @typeInfo(@TypeOf(p0, p1)).vector.child {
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

pub fn cross(x: anytype, y: anytype) @TypeOf(x, y) {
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

pub fn normalize(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 69 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (v),
    );
}

pub fn reflect(i: anytype, n: anytype) @TypeOf(i, n) {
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

pub fn refract(i: anytype, n: anytype, eta: @typeInfo(@TypeOf(i, n)).vector.child) @TypeOf(i, n) {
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

pub fn inverseSqrt(v: anytype) @TypeOf(v) {
    const V = @TypeOf(v);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 32 %v
        : [ret] "" (-> V),
        : [V] "t" (V),
          [v] "" (v),
    );
}

pub fn faceForward(
    normal: anytype,
    incident: anytype,
    reference: anytype,
) @TypeOf(normal, incident, reference) {
    const V = @TypeOf(normal, incident, reference);
    return asm (
        \\%glsl = OpExtInstImport "GLSL.std.450"
        \\%ret = OpExtInst %V %glsl 70 %normal %incident %reference
        : [ret] "" (-> V),
        : [V] "t" (V),
          [normal] "" (@as(V, normal)),
          [incident] "" (@as(V, incident)),
          [reference] "" (@as(V, reference)),
    );
}
