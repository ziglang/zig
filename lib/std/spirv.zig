const builtin = @import("builtin");
const std = @import("std.zig");

pub const glsl = @import("spirv/glsl.zig");
pub const image = @import("spirv/image.zig");

pub const position_in = @extern(*addrspace(.input) @Vector(4, f32), .{ .name = "position" });
pub const position_out = @extern(*addrspace(.output) @Vector(4, f32), .{ .name = "position" });
pub const point_size_in = @extern(*addrspace(.input) f32, .{ .name = "point_size" });
pub const point_size_out = @extern(*addrspace(.output) f32, .{ .name = "point_size" });
pub extern const invocation_id: u32 addrspace(.input);
pub extern const frag_coord: @Vector(4, f32) addrspace(.input);
pub extern const point_coord: @Vector(2, f32) addrspace(.input);
pub extern const front_facing: bool addrspace(.input);
pub extern const sample_mask: [1]u32 addrspace(.input);
pub extern var frag_depth: f32 addrspace(.output);
pub extern const num_workgroups: @Vector(3, u32) addrspace(.input);
pub extern const workgroup_size: @Vector(3, u32) addrspace(.input);
pub extern const workgroup_id: @Vector(3, u32) addrspace(.input);
pub extern const local_invocation_id: @Vector(3, u32) addrspace(.input);
pub extern const global_invocation_id: @Vector(3, u32) addrspace(.input);
pub extern const vertex_index: u32 addrspace(.input);
pub extern const instance_index: u32 addrspace(.input);

pub const Scope = enum(u32) {
    cross_device = 0,
    device = 1,
    workgroup = 2,
    subgroup = 3,
    invocation = 4,
    queue_family = 5,
    shader_call_khr = 6,
};

pub const MemorySemantics = bitpack struct(u32) {
    _reserved_bit_0: bool = false,
    acquire: bool = false,
    release: bool = false,
    acquire_release: bool = false,
    sequentially_consistent: bool = false,
    _reserved_bit_5: bool = false,
    uniform_memory: bool = false,
    subgroup_memory: bool = false,
    workgroup_memory: bool = false,
    cross_workgroup_memory: bool = false,
    atomic_counter_memory: bool = false,
    image_memory: bool = false,
    output_memory: bool = false,
    make_available: bool = false,
    make_visible: bool = false,
    @"volatile": bool = false,
    _reserved: u16 = 0,
};

pub fn controlBarrier(
    comptime execution: Scope,
    comptime memory: Scope,
    comptime semantics: MemorySemantics,
) void {
    asm volatile (
        \\OpControlBarrier %exec %mem %sem
        :
        : [exec] "" (@as(u32, @backingInt(execution))),
          [mem] "" (@as(u32, @backingInt(memory))),
          [sem] "" (@as(u32, @bitCast(semantics))),
    );
}

pub fn memoryBarrier(comptime memory: Scope, comptime semantics: MemorySemantics) void {
    asm volatile (
        \\OpMemoryBarrier %mem %sem
        :
        : [mem] "" (@as(u32, @backingInt(memory))),
          [sem] "" (@as(u32, @bitCast(semantics))),
    );
}

pub fn workgroupBarrier() void {
    controlBarrier(
        .workgroup,
        .workgroup,
        .{ .acquire_release = true, .workgroup_memory = true },
    );
}

pub fn specConst(T: type, comptime default_value: T, comptime spec_id: u32) T {
    switch (@typeInfo(T)) {
        .bool => {
            const op = if (default_value) "OpSpecConstantTrue" else "OpSpecConstantFalse";
            return asm ("%ret = " ++ op ++ " %ty\n" ++
                    "OpDecorate %ret SpecId $spec_id"
                : [ret] "" (-> T),
                : [ty] "t" (T),
                  [spec_id] "c" (spec_id),
            );
        },
        .int, .float => return asm (
            \\%ret = OpSpecConstant %ty $default_value
            \\       OpDecorate %ret SpecId $spec_id
            : [ret] "" (-> T),
            : [ty] "t" (T),
              [default_value] "c" (default_value),
              [spec_id] "c" (spec_id),
        ),
        .vector => return asm (
            \\%ret = OpSpecConstantComposite %ty %default_value %spec_id
            : [ret] "" (-> T),
            : [ty] "t" (T),
              [default_value] "c" (default_value),
              [spec_id] "c" (spec_id),
        ),
        else => @compileError("invalid spec-constant type"),
    }
}

/// Demotes the fragment invocation to a helper invocation.
/// It keeps executing but produces no outputs. Only valid in the fragment execution model.
pub fn demote() void {
    if (comptime !builtin.target.cpu.has(.spirv, .demote_to_helper_invocation)) {
        @compileError("demote() requires the `demote_to_helper_invocation` target feature");
    }
    asm volatile ("OpDemoteToHelperInvocation");
}

pub fn setMeshOutputs(vertex_count: u32, primitive_count: u32) void {
    asm volatile (
        \\OpSetMeshOutputsEXT %vertex_count %primitive_count
        :
        : [vertex_count] "" (vertex_count),
          [primitive_count] "" (primitive_count),
    );
}

pub fn dot(x: anytype, y: anytype) @typeInfo(@TypeOf(x, y)).vector.child {
    const V = @TypeOf(x, y);
    const E = @typeInfo(V).vector.child;
    return asm (
        \\%ret = OpDot %E %x %y
        : [ret] "" (-> E),
        : [E] "t" (E),
          [x] "" (@as(V, x)),
          [y] "" (@as(V, y)),
    );
}

pub fn dPdx(p: anytype) @TypeOf(p) {
    const V = @TypeOf(p);
    return asm (
        \\%ret = OpDPdx %V %p
        : [ret] "" (-> V),
        : [V] "t" (V),
          [p] "" (p),
    );
}

pub fn dPdy(p: anytype) @TypeOf(p) {
    const V = @TypeOf(p);
    return asm (
        \\%ret = OpDPdy %V %p
        : [ret] "" (-> V),
        : [V] "t" (V),
          [p] "" (p),
    );
}

pub fn fwidth(p: anytype) @TypeOf(p) {
    const V = @TypeOf(p);
    return asm (
        \\%ret = OpFwidth %V %p
        : [ret] "" (-> V),
        : [V] "t" (V),
          [p] "" (p),
    );
}
