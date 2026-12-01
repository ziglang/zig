const std = @import("std");
const target_util = @import("../target.zig");
const Air = @import("../Air.zig");
const Sema = @import("../Sema.zig");
const Block = Sema.Block;
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");
const CompileError = Zcu.CompileError;
const LazySrcLoc = Zcu.LazySrcLoc;

pub fn checkSliceAllowed(
    sema: *Sema,
    block: *Block,
    src: LazySrcLoc,
    address_space: std.lang.AddressSpace,
) CompileError!void {
    const zcu = sema.pt.zcu;
    const target = zcu.getTarget();
    if (!target.cpu.arch.isSpirv()) return;
    if (block.isComptime()) return;
    if (!target_util.addrSpaceIsLogical(target, address_space)) return;
    return sema.fail(block, src, "cannot construct slice from logical address space {q}", .{@tagName(address_space)});
}

pub fn analyzeSpirvRuntimeArrayLen(
    sema: *Sema,
    block: *Block,
    src: LazySrcLoc,
    runtime_array_ptr: Air.Inst.Ref,
    src_for_err: LazySrcLoc,
) CompileError!Air.Inst.Ref {
    const pt = sema.pt;
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;

    const struct_operand: Air.Inst.Ref, const field_index: u32 = sf: {
        if (runtime_array_ptr.toIndex()) |inst| {
            const tag = sema.air_instructions.items(.tag)[@backingInt(inst)];
            const data = sema.air_instructions.items(.data)[@backingInt(inst)];
            switch (tag) {
                .struct_field_ptr => {
                    const extra = sema.getTmpAir().extraData(Air.StructField, data.ty_pl.payload).data;
                    break :sf .{ extra.struct_operand, extra.field_index };
                },
                .struct_field_ptr_index_0 => break :sf .{ data.ty_op.operand, 0 },
                .struct_field_ptr_index_1 => break :sf .{ data.ty_op.operand, 1 },
                .struct_field_ptr_index_2 => break :sf .{ data.ty_op.operand, 2 },
                .struct_field_ptr_index_3 => break :sf .{ data.ty_op.operand, 3 },
                else => {},
            }
        }

        const ptr_val = sema.resolveValue(runtime_array_ptr) orelse return sema.fail(
            block,
            src_for_err,
            "'len' field on a SPIR-V runtime_array requires direct struct field access",
            .{},
        );
        const ptr_key = ip.indexToKey(ptr_val.toIntern()).ptr;
        if (ptr_key.base_addr == .field and ptr_key.byte_offset == 0) {
            const field = ptr_key.base_addr.field;
            break :sf .{ .fromIntern(field.base), @intCast(field.index) };
        }

        const parent_ty: Type = switch (ptr_key.base_addr) {
            .nav => |nav| .fromInterned(ip.getNav(nav).resolved.?.type),
            .uav => |uav| .fromInterned(ip.typeOf(uav.val)),
            .comptime_alloc,
            .comptime_field,
            .eu_payload,
            .opt_payload,
            .arr_elem,
            .field,
            .int,
            => return sema.fail(
                block,
                src_for_err,
                "'len' field on a SPIR-V runtime_array requires direct struct field access",
                .{},
            ),
        };
        if (parent_ty.zigTypeTag(zcu) != .@"struct") return sema.fail(
            block,
            src_for_err,
            "'len' field on a SPIR-V runtime_array requires the array to be a struct field",
            .{},
        );

        const field_ptr_info = ip.indexToKey(ptr_key.ty).ptr_type;
        const rtarr_ty_ip = field_ptr_info.child;
        const struct_obj = ip.loadStructType(parent_ty.toIntern());
        const field_idx: u32 = for (struct_obj.field_types.get(ip), 0..) |field_ty_ip, i| {
            if (field_ty_ip == rtarr_ty_ip and
                struct_obj.field_offsets.get(ip)[i] == ptr_key.byte_offset)
            {
                break @intCast(i);
            }
        } else unreachable;
        const struct_ptr_ty = try pt.ptrType(.{
            .child = parent_ty.toIntern(),
            .flags = field_ptr_info.flags,
        });
        const struct_ptr_val = try sema.ptrSubtract(
            block,
            src_for_err,
            ptr_val,
            ptr_key.byte_offset,
            struct_ptr_ty,
        );
        break :sf .{ .fromIntern(struct_ptr_val.toIntern()), field_idx };
    };

    try sema.requireRuntimeBlock(block, src, null);
    return block.addInst(.{
        .tag = .spirv_runtime_array_len,
        .data = .{ .ty_pl = .{
            .ty = .u32,
            .payload = try sema.addExtra(Air.StructField{
                .struct_operand = struct_operand,
                .field_index = field_index,
            }),
        } },
    });
}

pub fn validateVariableLayout(
    sema: *Sema,
    block: *Block,
    src: LazySrcLoc,
    ty: Type,
    address_space: std.lang.AddressSpace,
    ptr_size: std.lang.Type.Pointer.Size,
) CompileError!void {
    const zcu = sema.pt.zcu;
    const os = zcu.getTarget().os.tag;
    if (os != .vulkan and os != .opengl) return;

    const pointee = switch (ty.zigTypeTag(zcu)) {
        .array => ty.childType(zcu),
        .spirv => if (ty.isSpirvRuntimeArray(zcu)) ty.childType(zcu) else ty,
        else => ty,
    };
    const block_ty = switch (address_space) {
        .uniform, .storage_buffer => blk: {
            if (ptr_size != .one or pointee.zigTypeTag(zcu) != .@"struct") {
                return sema.fail(block, src, "extern in {q} address space must be a single-item pointer to a struct", .{@tagName(address_space)});
            }
            break :blk pointee;
        },
        .push_constant => blk: {
            if (ptr_size != .one or ty.zigTypeTag(zcu) != .@"struct") {
                return sema.fail(block, src, "extern in \"push_constant\" address space must be a single-item pointer to a struct", .{});
            }
            break :blk ty;
        },
        .constant => {
            if (os == .vulkan and (pointee.zigTypeTag(zcu) != .spirv or pointee.isSpirvRuntimeArray(zcu))) {
                return sema.fail(block, src, "extern in \"constant\" address space must point to an opaque SPIR-V type, or to an array of one", .{});
            }
            return;
        },
        else => blk: {
            if (ty.isSpirvRuntimeArray(zcu)) {
                return sema.fail(block, src, "SPIR-V runtime array is not allowed in the {q} address space", .{@tagName(address_space)});
            }
            if (address_space != .physical_storage_buffer) return;
            break :blk ty;
        },
    };

    if (os != .vulkan) return;
    if (block_ty.zigTypeTag(zcu) != .@"struct" or block_ty.isTuple(zcu)) return;
    if (block_ty.containerLayout(zcu) != .@"extern") return;

    try sema.ensureLayoutResolved(block_ty, src, .@"extern");
    _ = try vulkanBlockLayout(sema, block, src, block_ty, address_space);
}

const VulkanBlockLayout = struct {
    size: u64,
    alignment: u64,
};

fn vulkanBlockLayout(
    sema: *Sema,
    block: *Block,
    src: LazySrcLoc,
    ty: Type,
    address_space: std.lang.AddressSpace,
) CompileError!VulkanBlockLayout {
    const zcu = sema.pt.zcu;
    const ip = &zcu.intern_pool;
    const target = zcu.getTarget();
    const semver = target.os.version_range.semver;
    const relaxed = semver.min.order(.{
        .major = 1,
        .minor = 1,
        .patch = 0,
    }) != .lt or target.cpu.has(.spirv, .v1_3);

    switch (ty.zigTypeTag(zcu)) {
        .int, .bool => |tag| {
            const bits = if (tag == .bool) 8 else ty.intInfo(zcu).bits;
            if (target_util.supportsIntWidth(target, bits)) {
                return .{ .size = bits / 8, .alignment = bits / 8 };
            }
        },
        .@"enum" => return vulkanBlockLayout(sema, block, src, ty.backingIntType(zcu), address_space),
        .float => {
            const size = ty.floatBits(target) / 8;
            return .{ .size = size, .alignment = size };
        },
        .pointer, .optional => {
            if (ty.isPtrAtRuntime(zcu) and ty.ptrAddressSpace(zcu) == .physical_storage_buffer) {
                return .{ .size = 8, .alignment = 8 };
            }
        },
        .vector => {
            const elem_ty = ty.childType(zcu);
            const len = ty.vectorLen(zcu);
            if (len >= 2 and len <= 4 and (elem_ty.isInt(zcu) or elem_ty.isRuntimeFloat())) {
                const elem = try vulkanBlockLayout(sema, block, src, elem_ty, address_space);
                return .{
                    .size = elem.size * len,
                    .alignment = elem.alignment * (if (len == 3) 4 else len),
                };
            }
        },
        .@"struct" => {
            const container = ip.loadStructType(ty.toIntern());
            if (container.layout == .@"bitpack") {
                return vulkanBlockLayout(
                    sema,
                    block,
                    src,
                    .fromInterned(container.bitpack_backing_int_type),
                    address_space,
                );
            }

            var alignment: u64 = if (address_space == .uniform) 16 else 1;
            var end: u64 = 0;
            var field = container.iterateRuntimeOrder(ip);
            while (field.next()) |index| {
                const field_ty: Type = .fromInterned(container.field_types.get(ip)[index]);
                if (!field_ty.hasRuntimeBits(zcu) and !field_ty.isSpirvRuntimeArray(zcu)) continue;

                const field_layout = try vulkanBlockLayout(sema, block, src, field_ty, address_space);
                const offset = ty.structFieldOffset(index, zcu);
                const name = container.field_names.get(ip)[index].toSlice(ip);
                const field_tag = field_ty.zigTypeTag(zcu);
                const required = if (relaxed and field_tag == .vector)
                    @divExact(field_layout.size, field_ty.vectorLen(zcu))
                else
                    field_layout.alignment;

                if (offset % required != 0) {
                    return failVulkanLayout(sema, block, src, address_space, ty, "struct field {q} must be aligned to {d} bytes", .{ name, required });
                }
                if (offset < end) {
                    return failVulkanLayout(sema, block, src, address_space, ty, "struct field {q} must start at byte offset {d} or later", .{ name, end });
                }
                if (field_tag == .vector and offset % 16 != 0 and field_layout.size > (16 - offset % 16)) {
                    if (field_layout.size <= 16) {
                        return failVulkanLayout(sema, block, src, address_space, ty, "struct field {q} of vector type must fit within one 16-byte block", .{name});
                    }
                    return failVulkanLayout(sema, block, src, address_space, ty, "struct field {q} of vector type must start at an offset divisible by 16", .{name});
                }

                alignment = @max(alignment, field_layout.alignment);
                end = offset + field_layout.size;
                switch (field_tag) {
                    .array, .spirv => end = std.mem.alignForward(u64, end, field_layout.alignment),
                    .@"struct" => if (field_ty.containerLayout(zcu) != .@"bitpack") {
                        end = std.mem.alignForward(u64, end, field_layout.alignment);
                    },
                    else => {},
                }
            }

            return .{ .size = end, .alignment = alignment };
        },
        .@"union" => {
            const container = ip.loadUnionType(ty.toIntern());
            if (container.layout == .@"bitpack") {
                return vulkanBlockLayout(
                    sema,
                    block,
                    src,
                    .fromInterned(container.bitpack_backing_int_type),
                    address_space,
                );
            }
        },
        .array, .spirv => if (ty.zigTypeTag(zcu) == .array or ty.isSpirvRuntimeArray(zcu)) {
            const elem_ty = ty.childType(zcu);
            const elem = try vulkanBlockLayout(sema, block, src, elem_ty, address_space);
            const stride = elem_ty.abiSize(zcu);
            const alignment = if (address_space == .uniform) @max(elem.alignment, 16) else elem.alignment;

            if (stride == 0 or stride < elem.size) {
                return failVulkanLayout(sema, block, src, address_space, ty, "array stride of {qf} must be at least {d} bytes", .{ ty.fmt(zcu), @max(elem.size, 1) });
            }
            if (stride % alignment != 0) {
                return failVulkanLayout(sema, block, src, address_space, ty, "array stride of {qf} must be a multiple of {d} bytes", .{ ty.fmt(zcu), alignment });
            }

            return .{
                .size = if (ty.isSpirvRuntimeArray(zcu)) 0 else ty.abiSize(zcu),
                .alignment = alignment,
            };
        },
        else => {},
    }
    return failVulkanLayout(sema, block, src, address_space, ty, "type {qf} cannot be used with this address", .{ty.fmt(zcu)});
}

fn failVulkanLayout(
    sema: *Sema,
    block: *Block,
    src: LazySrcLoc,
    address_space: std.lang.AddressSpace,
    ty: Type,
    comptime format: []const u8,
    args: anytype,
) CompileError {
    return sema.failWithOwnedErrorMsg(block, msg: {
        const msg = try sema.errMsg(src, format, args);
        errdefer msg.destroy(sema.gpa);
        try sema.errNote(src, msg, "vulkan restricts the memory layout of types used with {q} address space", .{@tagName(address_space)});
        try sema.addDeclaredHereNote(msg, ty);
        break :msg msg;
    });
}
