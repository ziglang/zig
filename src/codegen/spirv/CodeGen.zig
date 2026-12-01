// Compilation
pt: Zcu.PerThread,
zcu: *Zcu,
gpa: Allocator,
arena: Allocator,
air: Air,
liveness: Air.Liveness,
owner_nav: InternPool.Nav.Index,
base_line: u32,

// Module-level output (accumulated across the nav's codegen)
next_result_id: Word = 1,
navs: std.array_hash_map.Auto(InternPool.Nav.Index, Id) = .empty,
externs: std.array_hash_map.Auto(InternPool.Nav.Index, Mir.Extern) = .empty,
entry_points: std.ArrayList(Mir.EntryPoint) = .empty,
struct_types: std.array_hash_map.Custom(StructType, Id, StructType.HashContext, true) = .empty,
/// SPIR-V ids of OpVariables whose pointee is a Block struct
block_var_ids: std.AutoHashMapUnmanaged(Id, void) = .empty,
builtins: std.AutoHashMapUnmanaged(struct { spec.BuiltIn, spec.StorageClass }, Id) = .empty,
module: Section = .empty,

// Per-function state
prologue: Section = .empty,
body: Section = .empty,
args: std.MultiArrayList(struct { id: Id, ty: Id }) = .empty,
next_arg_index: u32 = 0,
/// Caches the limb extractions for composite integer values so repeated
/// arithmetic on the same operand doesn't re-emit `OpCompositeExtract` per
/// limb per use. Slices are owned by `cg.arena`.
composite_limbs: std.AutoHashMapUnmanaged(Id, []const Id) = .empty,
block_stack: std.ArrayList(*Block) = .empty,
block_label: Id = .none,
/// Whether the current block has been terminated by a terminator
/// instruction (e.g. OpKill from inline assembly). When true, no further
/// branch instructions should be emitted for the current block.
block_terminated: bool = false,
block_results: std.AutoHashMapUnmanaged(Air.Inst.Index, Id) = .empty,
inst_results: std.AutoHashMapUnmanaged(Air.Inst.Index, Id) = .empty,
tracked_allocas: std.AutoHashMapUnmanaged(Id, ?Id) = .empty,
loop_switches: std.AutoHashMapUnmanaged(Air.Inst.Index, LoopSwitch) = .empty,
id_scratch: std.ArrayList(Id) = .empty,

fn bigIntBits(cg: *const CodeGen) u16 {
    return if (target_util.supportsIntWidth(cg.zcu.getTarget(), 64)) 64 else 32;
}

fn limbType(cg: *const CodeGen) Type {
    return if (cg.bigIntBits() == 64) .u64 else .u32;
}

fn limbTypeId(cg: *CodeGen) !Id {
    return cg.resolveType(cg.limbType(), .direct);
}

/// Data can be lowered into in two basic representations: indirect, which is when
/// a type is stored in memory, and direct, which is how a type is stored when its
/// a direct SPIR-V value.
pub const Repr = enum {
    /// A SPIR-V value as it would be used in operations.
    direct,
    /// A SPIR-V value as it is stored in memory.
    indirect,
};

const StructType = struct {
    fields: []const Id,
    ip_index: InternPool.Index,

    const HashContext = struct {
        pub fn hash(_: @This(), ty: StructType) u32 {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(std.mem.sliceAsBytes(ty.fields));
            hasher.update(std.mem.asBytes(&ty.ip_index));
            return @truncate(hasher.final());
        }

        pub fn eql(_: @This(), a: StructType, b: StructType, _: usize) bool {
            return a.ip_index == b.ip_index and std.mem.eql(Id, a.fields, b.fields);
        }
    };
};

pub fn legalizeFeatures(_: *const std.Target) *const Air.Legalize.Features {
    return comptime &.initMany(&.{
        .expand_bit_cast_safe,
        .expand_int_cast_safe,
        .expand_int_from_float_safe,
        .expand_int_from_float_optimized_safe,
        .expand_add_safe,
        .expand_sub_safe,
        .expand_mul_safe,

        .expand_array_splat,
        .expand_array_to_vector,
    });
}

const LoopSwitch = struct { cond_var: Id, continue_label: Id };

/// Pointer-typed AIR refs should resolve through `resolvePtr` to handle the
/// `tracked_allocas` case explicitly at every use site.
const Ptr = union(enum) {
    id: Id,
    /// Function-local pointer whose value lives in `tracked_allocas` rather
    /// than a real OpVariable. `slot` is the current pointee value.
    tracked: struct { id: Id, slot: *?Id },
};

/// Tracks how control flow leaves a Zig `block` under SPIR-V's structured
/// control flow rules.
const Block = union(enum) {
    const Incoming = struct {
        src_label: Id,
        /// Block index (u32) that control flow should jump to next.
        next_block: Id,
    };

    const SelectionMerge = struct {
        incoming: Incoming,
        /// Label of the cond_br's merge block (undefined for top-of-stack).
        merge_block: Id,
    };

    /// Selection blocks can't use early exits. Closing requires a "merge ladder"
    /// of nested OpSelectionMerge instructions, one per pending merge.
    selection: struct {
        merge_stack: std.ArrayList(SelectionMerge) = .empty,
    },
    /// Loop blocks early-exit by jumping to the loop merge label.
    loop: struct {
        merges: std.ArrayList(Incoming) = .empty,
        merge_block: Id,
    },

    fn deinit(block: *Block, gpa: Allocator) void {
        switch (block.*) {
            .selection => |*merge| merge.merge_stack.deinit(gpa),
            .loop => |*merge| merge.merges.deinit(gpa),
        }
        block.* = undefined;
    }
};

pub fn deinit(cg: *CodeGen) void {
    const gpa = cg.gpa;
    cg.block_stack.deinit(gpa);
    cg.block_results.deinit(gpa);
    cg.args.deinit(gpa);
    cg.composite_limbs.deinit(gpa);
    cg.tracked_allocas.deinit(gpa);
    cg.inst_results.deinit(gpa);
    cg.loop_switches.deinit(gpa);
    cg.id_scratch.deinit(gpa);
    cg.prologue.deinit(gpa);
    cg.body.deinit(gpa);

    cg.navs.deinit(gpa);
    cg.externs.deinit(gpa);

    cg.module.deinit(gpa);

    cg.struct_types.deinit(gpa);
    cg.block_var_ids.deinit(gpa);
    cg.builtins.deinit(gpa);

    for (cg.entry_points.items) |ep| gpa.free(ep.name);
    cg.entry_points.deinit(gpa);
}

pub fn generate(
    _: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) codegen.Error!Mir {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const nav_index = zcu.funcInfo(func_index).owner_nav;
    const nav = ip.getNav(nav_index);
    const fn_info = zcu.typeToFunc(.fromInterned(nav.resolved.?.type)).?;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var cg: CodeGen = .{
        .pt = pt,
        .gpa = gpa,
        .arena = arena.allocator(),
        .zcu = zcu,
        .air = air.*,
        .liveness = liveness.*.?,
        .owner_nav = nav_index,
        .base_line = zcu.navSrcLine(nav_index),
    };
    defer cg.deinit();

    const return_ty_id = try cg.resolveFnReturnType(.fromInterned(fn_info.return_type));
    const nav_id = try cg.resolveNav(nav_index);

    try cg.args.ensureUnusedCapacity(gpa, fn_info.param_types.len);
    for (fn_info.param_types.get(ip)) |param_ty_index| {
        const param_ty: Type = .fromInterned(param_ty_index);
        if (!param_ty.hasRuntimeBits(zcu)) continue;
        const param_ty_id = try cg.resolveType(param_ty, .direct);
        cg.args.appendAssumeCapacity(.{ .id = cg.allocId(), .ty = param_ty_id });
    }

    const root_block_id = cg.allocId();
    try cg.prologue.emit(gpa, .OpLabel, .{ .id_result = root_block_id });
    cg.block_label = root_block_id;
    _ = try cg.genStructuredBody(.selection, cg.air.getMainBody());
    try cg.body.emit(gpa, .OpUnreachable, {});
    try cg.body.emit(gpa, .OpFunctionEnd, {});

    const fn_ty_id = try cg.functionType(return_ty_id, cg.args.items(.ty));
    try cg.module.emit(gpa, .OpFunction, .{
        .id_result_type = return_ty_id,
        .id_result = nav_id,
        .function_control = .{},
        .function_type = fn_ty_id,
    });
    for (cg.args.items(.id), cg.args.items(.ty)) |arg_id, arg_ty_id| {
        try cg.module.emit(gpa, .OpFunctionParameter, .{
            .id_result_type = arg_ty_id,
            .id_result = arg_id,
        });
    }
    try cg.module.append(gpa, cg.prologue);
    try cg.module.append(gpa, cg.body);
    try cg.debugName(nav_id, nav.fqn.toSlice(ip));

    return cg.toOwnedMir();
}

pub fn generateNav(pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) codegen.Error!Mir {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const target = zcu.getTarget();
    const nav = ip.getNav(nav_index);
    const val = zcu.navValue(nav_index);
    const ty = val.typeOf(zcu);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var cg: CodeGen = .{
        .pt = pt,
        .gpa = gpa,
        .arena = arena.allocator(),
        .zcu = zcu,
        .air = undefined,
        .liveness = undefined,
        .owner_nav = nav_index,
        .base_line = zcu.navSrcLine(nav_index),
    };
    defer cg.deinit();

    const resolved = nav.resolved.?;
    if (nav.getExtern(ip)) |ext| {
        if (!ty.hasRuntimeBits(zcu)) {
            const child_ty = if (ty.zigTypeTag(zcu) == .pointer) ty.childType(zcu) else ty;
            if (child_ty.zigTypeTag(zcu) != .spirv) return cg.toOwnedMir();
        }

        const as = resolved.@"addrspace";
        const storage_class = cg.storageClass(as);
        const result_id = try cg.resolveNav(nav_index);
        const ty_id = try cg.pointeeType(as, ty, true);
        const ptr_ty_id = try cg.ptrType(ty_id, storage_class);

        try cg.module.emit(gpa, .OpVariable, .{
            .id_result_type = ptr_ty_id,
            .id_result = result_id,
            .storage_class = storage_class,
        });

        switch (target.os.tag) {
            .vulkan, .opengl => {
                switch (storage_class) {
                    .uniform,
                    .push_constant,
                    .storage_buffer,
                    .physical_storage_buffer,
                    => {
                        if (ty.hasRuntimeBits(zcu)) {
                            if (!ty.isSpirvRuntimeArray(zcu)) {
                                try cg.decorate(ptr_ty_id, .{ .array_stride = .{
                                    .array_stride = @intCast(ty.abiSize(zcu)),
                                } });
                            }
                            if (!cg.needsLayout(as, ty)) try cg.decorateLayout(ty, ty_id);
                        }
                        if (ext.is_const and storage_class == .storage_buffer) {
                            try cg.decorate(result_id, .non_writable);
                        }
                    },
                    else => {},
                }

                const image_ty = blk: {
                    if (ty.zigTypeTag(zcu) == .array or ty.isSpirvRuntimeArray(zcu)) {
                        break :blk ty.childType(zcu);
                    }
                    break :blk ty;
                };
                if (image_ty.zigTypeTag(zcu) == .spirv) {
                    const spirv_type = ip.loadSpirvType(image_ty.toIntern());
                    if (spirv_type.flags.tag == .image) switch (spirv_type.flags.access) {
                        .read_only => try cg.decorate(result_id, .non_writable),
                        .write_only => try cg.decorate(result_id, .non_readable),
                        .read_write, .unknown => {},
                    };
                }

                if (ext.decoration) |decoration| switch (decoration) {
                    .location => |location| {
                        try cg.decorate(result_id, .{
                            .location = .{ .location = location },
                        });
                    },
                    .flat => |location| {
                        try cg.decorate(result_id, .{ .location = .{ .location = location } });
                        try cg.decorate(result_id, .flat);
                    },
                    .descriptor => |descriptor| {
                        try cg.decorate(result_id, .{ .binding = .{
                            .binding_point = descriptor.binding,
                        } });
                        try cg.decorate(result_id, .{ .descriptor_set = .{
                            .descriptor_set = descriptor.set,
                        } });
                    },
                };
            },
            else => {},
        }

        if (std.meta.stringToEnum(spec.BuiltIn, nav.fqn.toSlice(ip))) |built_in| {
            try cg.decorate(result_id, .{ .built_in = .{ .built_in = built_in } });
        }

        try cg.debugName(result_id, nav.fqn.toSlice(ip));
    } else if (resolved.@"threadlocal" and ty.hasRuntimeBits(zcu)) {
        if (target.os.tag == .opencl) return cg.todo("threadlocal variables on OpenCL", .{});

        const ty_id = try cg.resolveType(ty, .indirect);
        const ptr_ty_id = try cg.ptrType(ty_id, .private);
        const init_id = try cg.constant(ty, val, .indirect);

        const result_id = try cg.resolveNav(nav_index);
        try cg.module.emit(gpa, .OpVariable, .{
            .id_result_type = ptr_ty_id,
            .id_result = result_id,
            .storage_class = .private,
            .initializer = init_id,
        });
        try cg.debugName(result_id, nav.fqn.toSlice(ip));
    }
    return cg.toOwnedMir();
}

fn toOwnedMir(cg: *CodeGen) Allocator.Error!Mir {
    const gpa = cg.gpa;

    const nav_refs = try gpa.alloc(Mir.NavRef, cg.navs.count());
    errdefer gpa.free(nav_refs);
    for (nav_refs, cg.navs.keys(), cg.navs.values()) |*ref, ref_nav, id| {
        ref.* = .{ .id = id, .nav = ref_nav };
    }

    const externs = try gpa.dupe(Mir.Extern, cg.externs.values());
    errdefer gpa.free(externs);

    const entry_points = try cg.entry_points.toOwnedSlice(gpa);
    const mir: Mir = .{
        .id_bound = cg.next_result_id,
        .module = cg.module,
        .nav_refs = nav_refs,
        .externs = externs,
        .entry_points = entry_points,
    };
    cg.module = .empty;

    return mir;
}

fn typeOf(cg: *CodeGen, inst: Air.Inst.Ref) Type {
    const zcu = cg.zcu;
    return cg.air.typeOf(inst, &zcu.intern_pool);
}

fn typeOfIndex(cg: *CodeGen, inst: Air.Inst.Index) Type {
    const zcu = cg.zcu;
    return cg.air.typeOfIndex(inst, &zcu.intern_pool);
}

pub fn resolveNav(cg: *CodeGen, nav_index: InternPool.Nav.Index) !Id {
    const gop = try cg.navs.getOrPut(cg.gpa, nav_index);
    if (!gop.found_existing) gop.value_ptr.* = cg.allocId();
    return gop.value_ptr.*;
}

fn resolveExternFn(cg: *CodeGen, nav_index: InternPool.Nav.Index) !Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    if (cg.externs.get(nav_index)) |ext| return ext.id;

    const nav = ip.getNav(nav_index);
    const fn_ty: Type = .fromInterned(nav.resolved.?.type);
    const fn_info = zcu.typeToFunc(fn_ty).?;
    const return_ty_id = try cg.resolveFnReturnType(.fromInterned(fn_info.return_type));
    const fn_ty_id = try cg.resolveType(fn_ty, .direct);
    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
    for (fn_info.param_types.get(ip)) |param_ty_index| {
        const param_ty: Type = .fromInterned(param_ty_index);
        if (!param_ty.hasRuntimeBits(zcu)) continue;
        try cg.id_scratch.append(gpa, try cg.resolveType(param_ty, .direct));
    }

    const id = cg.allocId();
    try cg.externs.putNoClobber(gpa, nav_index, .{
        .id = id,
        .name = nav.getExtern(ip).?.name.toSlice(ip),
    });
    try cg.module.emit(gpa, .OpFunction, .{
        .id_result_type = return_ty_id,
        .id_result = id,
        .function_control = .{},
        .function_type = fn_ty_id,
    });
    for (cg.id_scratch.items[scratch_top..]) |param_ty_id| {
        try cg.module.emit(gpa, .OpFunctionParameter, .{
            .id_result_type = param_ty_id,
            .id_result = cg.allocId(),
        });
    }
    try cg.module.emit(gpa, .OpFunctionEnd, {});
    return id;
}

pub fn allocIds(cg: *CodeGen, n: u32) spec.IdRange {
    defer cg.next_result_id += n;
    return .{ .base = cg.next_result_id, .len = n };
}

pub fn allocId(cg: *CodeGen) Id {
    return cg.allocIds(1).at(0);
}

pub fn idBound(cg: *const CodeGen) Word {
    return cg.next_result_id;
}

pub fn importInstructionSet(cg: *CodeGen, set: spec.InstructionSet) !Id {
    assert(set != .core);
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpExtInstImport, .{
        .id_result = result_id,
        .name = @tagName(set),
    });
    return result_id;
}

pub fn boolType(cg: *CodeGen) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeBool, .{
        .id_result = result_id,
    });
    return result_id;
}

pub fn voidType(cg: *CodeGen) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeVoid, .{
        .id_result = result_id,
    });
    try cg.debugName(result_id, "void");
    return result_id;
}

pub fn opaqueType(cg: *CodeGen, comptime fmt: []const u8, args: anytype) !Id {
    const result_id = cg.allocId();
    try cg.module.emitFormatted(cg.gpa, .OpTypeOpaque, &.{result_id}, fmt, args);
    try cg.debugNameFmt(result_id, fmt, args);
    return result_id;
}

pub fn backingIntBits(cg: *const CodeGen, bits: u16) struct { u16, bool } {
    assert(bits != 0);
    const target = cg.zcu.getTarget();
    for ([_]u16{ 8, 16, 32, 64 }) |width| {
        if (bits <= width and target_util.supportsIntWidth(target, width)) {
            return .{ width, false };
        }
    }
    return .{ std.mem.alignForward(u16, bits, cg.bigIntBits()), true };
}

pub fn intType(cg: *CodeGen, signedness: std.lang.Signedness, bits: u16) !Id {
    assert(bits > 0);

    const target = cg.zcu.getTarget();
    const actual_signedness = switch (target.os.tag) {
        // Kernel only supports unsigned ints.
        .opencl, .amdhsa => .unsigned,
        else => signedness,
    };
    const backing_bits, const big_int = cg.backingIntBits(bits);
    if (big_int) {
        const limb_bits = cg.bigIntBits();
        const limb_ty = try cg.intType(.unsigned, limb_bits);
        const len_ty = try cg.intType(.unsigned, 32);
        const len_id = cg.allocId();
        try cg.module.emit(cg.gpa, .OpConstant, .{
            .id_result_type = len_ty,
            .id_result = len_id,
            .value = .{ .uint32 = backing_bits / limb_bits },
        });
        return cg.arrayType(len_id, limb_ty);
    }

    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeInt, .{
        .id_result = result_id,
        .width = backing_bits,
        .signedness = switch (actual_signedness) {
            .signed => 1,
            .unsigned => 0,
        },
    });
    switch (actual_signedness) {
        .signed => try cg.debugNameFmt(result_id, "i{}", .{backing_bits}),
        .unsigned => try cg.debugNameFmt(result_id, "u{}", .{backing_bits}),
    }
    return result_id;
}

pub fn floatType(cg: *CodeGen, bits: u16) !Id {
    assert(bits > 0);
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeFloat, .{
        .id_result = result_id,
        .width = bits,
    });
    try cg.debugNameFmt(result_id, "f{}", .{bits});
    return result_id;
}

pub fn vectorType(cg: *CodeGen, len: u32, child_ty_id: Id) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeVector, .{
        .id_result = result_id,
        .component_type = child_ty_id,
        .component_count = len,
    });
    return result_id;
}

pub fn arrayType(cg: *CodeGen, len_id: Id, child_ty_id: Id) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeArray, .{
        .id_result = result_id,
        .element_type = child_ty_id,
        .length = len_id,
    });
    return result_id;
}

pub fn ptrType(cg: *CodeGen, child_ty_id: Id, storage_class: spec.StorageClass) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypePointer, .{
        .id_result = result_id,
        .storage_class = storage_class,
        .type = child_ty_id,
    });
    return result_id;
}

pub fn structType(
    cg: *CodeGen,
    types: []const Id,
    maybe_names: ?[]const []const u8,
    ip_index: InternPool.Index,
) !Id {
    const actual_ip_index = if (cg.zcu.comp.config.root_strip) .none else ip_index;

    if (cg.struct_types.get(.{ .fields = types, .ip_index = actual_ip_index })) |id| return id;
    const result_id = cg.allocId();
    const types_dup = try cg.arena.dupe(Id, types);
    try cg.module.emit(cg.gpa, .OpTypeStruct, .{
        .id_result = result_id,
        .id_ref = types_dup,
    });

    if (maybe_names) |names| {
        assert(names.len == types.len);
        for (names, 0..) |name, i| {
            try cg.memberDebugName(result_id, @intCast(i), name);
        }
    }

    try cg.struct_types.put(
        cg.gpa,
        .{ .fields = types_dup, .ip_index = actual_ip_index },
        result_id,
    );
    return result_id;
}

/// Returns the layout-decorated variant of `ty` for use inside a Vulkan/OpenGL
/// interface block. Vulkan forbids nested Block decorations, so recursive calls
/// pass `false`, except through an array, whose elements are each a
/// block of their own.
///
/// This is distinct from `resolveType` because SPIR-V forbids such decorations
/// on the pointee of a Function-scope variable.
pub fn layoutType(cg: *CodeGen, ty: Type, is_block_root: bool) Error!Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;

    const result_id: Id = switch (ty.zigTypeTag(zcu)) {
        .@"struct" => id: {
            const struct_type = ip.loadStructType(ty.toIntern());
            if (struct_type.layout == .@"bitpack") return cg.resolveType(ty, .indirect);

            var member_types: std.ArrayList(Id) = .empty;
            defer member_types.deinit(gpa);
            const id = cg.allocId();
            if (is_block_root) try cg.decorate(id, .block);
            var it = struct_type.iterateRuntimeOrder(ip);
            while (it.next()) |field_index| {
                const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                if (!field_ty.hasRuntimeBits(zcu)) continue;
                try cg.decorateMember(id, @intCast(member_types.items.len), .{ .offset = .{
                    .byte_offset = @intCast(ty.structFieldOffset(field_index, zcu)),
                } });
                try member_types.append(gpa, try cg.layoutType(field_ty, false));
            }
            try cg.module.emit(gpa, .OpTypeStruct, .{
                .id_result = id,
                .id_ref = member_types.items,
            });
            break :id id;
        },
        .@"union" => id: {
            const union_obj = zcu.typeToUnion(ty).?;
            if (union_obj.layout == .@"bitpack") return cg.resolveType(ty, .indirect);

            const layout = cg.unionLayout(ty);
            if (!layout.has_payload) return cg.resolveType(ty, .indirect);

            const id = cg.allocId();
            if (is_block_root) try cg.decorate(id, .block);

            var member_types: [4]Id = undefined;
            const u8_id = try cg.resolveType(.u8, .direct);
            if (layout.tag_size != 0) {
                const tag_ty: Type = .fromInterned(union_obj.enum_tag_type);
                try cg.decorateMember(id, layout.tag_index, .{ .offset = .{
                    .byte_offset = @intCast(ty.unionGetLayout(zcu).tagOffset()),
                } });
                member_types[layout.tag_index] = try cg.layoutType(tag_ty, false);
            }
            if (layout.payload_size != 0) {
                try cg.decorateMember(id, layout.payload_index, .{ .offset = .{
                    .byte_offset = @intCast(ty.unionGetLayout(zcu).payloadOffset()),
                } });
                member_types[layout.payload_index] = try cg.layoutType(layout.payload_ty, false);
            }
            if (layout.payload_padding_size != 0) {
                const len_id = try cg.constInt(.u32, layout.payload_padding_size);
                const arr_id = try cg.arrayType(len_id, u8_id);
                try cg.decorate(arr_id, .{ .array_stride = .{ .array_stride = 1 } });
                member_types[layout.payload_padding_index] = arr_id;
            }
            if (layout.padding_size != 0) {
                const len_id = try cg.constInt(.u32, layout.padding_size);
                const arr_id = try cg.arrayType(len_id, u8_id);
                try cg.decorate(arr_id, .{ .array_stride = .{ .array_stride = 1 } });
                member_types[layout.padding_index] = arr_id;
            }
            try cg.module.emit(gpa, .OpTypeStruct, .{
                .id_result = id,
                .id_ref = member_types[0..layout.total_fields],
            });
            break :id id;
        },
        .array => id: {
            const elem_ty = ty.childType(zcu);
            const elem_ty_id = try cg.layoutType(elem_ty, is_block_root);
            const total_len = std.math.cast(u32, ty.arrayLenIncludingSentinel(zcu)) orelse
                return cg.fail("array type of {} elements is too large", .{ty.arrayLenIncludingSentinel(zcu)});
            const id = try cg.arrayType(try cg.constInt(.u32, total_len), elem_ty_id);
            if (!is_block_root and elem_ty.hasRuntimeBits(zcu)) {
                try cg.decorate(id, .{
                    .array_stride = .{ .array_stride = @intCast(elem_ty.abiSize(zcu)) },
                });
            }
            break :id id;
        },
        .spirv => if (ty.isSpirvRuntimeArray(zcu)) id: {
            const elem_ty = ty.childType(zcu);
            const elem_ty_id = try cg.layoutType(elem_ty, is_block_root);
            const id = cg.allocId();
            try cg.module.emit(gpa, .OpTypeRuntimeArray, .{
                .id_result = id,
                .element_type = elem_ty_id,
            });
            if (!is_block_root and elem_ty.hasRuntimeBits(zcu)) {
                try cg.decorate(id, .{
                    .array_stride = .{ .array_stride = @intCast(elem_ty.abiSize(zcu)) },
                });
            }
            break :id id;
        } else return cg.resolveType(ty, .indirect),
        else => return cg.resolveType(ty, .indirect),
    };

    return result_id;
}

pub fn functionType(cg: *CodeGen, return_ty_id: Id, param_type_ids: []const Id) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpTypeFunction, .{
        .id_result = result_id,
        .return_type = return_ty_id,
        .id_ref_2 = param_type_ids,
    });
    return result_id;
}

pub fn constUndef(cg: *CodeGen, ty_id: Id) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpUndef, .{
        .id_result_type = ty_id,
        .id_result = result_id,
    });
    return result_id;
}

pub fn constNull(cg: *CodeGen, ty_id: Id) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpConstantNull, .{
        .id_result_type = ty_id,
        .id_result = result_id,
    });
    return result_id;
}

pub fn decorate(
    cg: *CodeGen,
    target: Id,
    decoration: spec.Decoration.Extended,
) !void {
    try cg.module.emit(cg.gpa, .OpDecorate, .{
        .target = target,
        .decoration = decoration,
    });
}

pub fn decorateMember(
    cg: *CodeGen,
    structure_type: Id,
    member: u32,
    decoration: spec.Decoration.Extended,
) !void {
    try cg.module.emit(cg.gpa, .OpMemberDecorate, .{
        .structure_type = structure_type,
        .member = member,
        .decoration = decoration,
    });
}

pub fn debugName(cg: *CodeGen, target: Id, name: []const u8) !void {
    if (cg.zcu.comp.config.root_strip) return;
    try cg.module.emit(cg.gpa, .OpName, .{
        .target = target,
        .name = name,
    });
}

pub fn debugNameFmt(cg: *CodeGen, target: Id, comptime fmt: []const u8, args: anytype) !void {
    if (cg.zcu.comp.config.root_strip) return;
    try cg.module.emitFormatted(cg.gpa, .OpName, &.{target}, fmt, args);
}

pub fn memberDebugName(cg: *CodeGen, target: Id, member: u32, name: []const u8) !void {
    if (cg.zcu.comp.config.root_strip) return;
    try cg.module.emit(cg.gpa, .OpMemberName, .{
        .type = target,
        .member = member,
        .name = name,
    });
}

pub fn storageClass(cg: *const CodeGen, as: std.lang.AddressSpace) spec.StorageClass {
    const target = cg.zcu.getTarget();
    return switch (as) {
        .global => switch (target.os.tag) {
            .opencl, .amdhsa => .cross_workgroup,
            else => unreachable,
        },
        .local, .generic => .function,
        .push_constant => .push_constant,
        .uniform => .uniform,
        .storage_buffer => .storage_buffer,
        .physical_storage_buffer => .physical_storage_buffer,
        .constant => .uniform_constant,
        .shared => .workgroup,
        .private => .private,
        .input => .input,
        .output => .output,
        .gs,
        .fs,
        .ss,
        .far,
        .param,
        .flash,
        .flash1,
        .flash2,
        .flash3,
        .flash4,
        .flash5,
        .cog,
        .lut,
        .hub,
        => unreachable,
    };
}

const Error = codegen.Error;

fn decorateLayout(cg: *CodeGen, ty: Type, ty_id: spec.Id) Error!void {
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    switch (ty.zigTypeTag(zcu)) {
        .array => {
            const elem_ty = ty.childType(zcu);
            if (!elem_ty.hasRuntimeBits(zcu)) return;
            try cg.decorate(ty_id, .{
                .array_stride = .{ .array_stride = @intCast(elem_ty.abiSize(zcu)) },
            });
            try cg.decorateLayout(elem_ty, try cg.resolveType(elem_ty, .indirect));
        },
        .vector => {
            const elem_ty = ty.childType(zcu);
            try cg.decorateLayout(elem_ty, try cg.resolveType(elem_ty, .indirect));
            if (cg.isSpvVector(ty)) return;
            try cg.decorate(ty_id, .{
                .array_stride = .{ .array_stride = @intCast(elem_ty.abiSize(zcu)) },
            });
        },
        .@"struct" => switch (ip.indexToKey(ty.toIntern())) {
            .struct_type => {
                const struct_type = ip.loadStructType(ty.toIntern());
                if (struct_type.layout == .@"bitpack") return;
                var it = struct_type.iterateRuntimeOrder(ip);
                var member: u32 = 0;
                while (it.next()) |field_index| {
                    const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                    if (!field_ty.hasRuntimeBits(zcu)) continue;
                    const offset: u32 = @intCast(ty.structFieldOffset(field_index, zcu));
                    try cg.decorateMember(ty_id, member, .{ .offset = .{ .byte_offset = offset } });
                    try cg.decorateLayout(field_ty, try cg.resolveType(field_ty, .indirect));
                    member += 1;
                }
            },
            .tuple_type => |tuple| {
                for (tuple.types.get(ip), tuple.values.get(ip)) |field_ty, field_val| {
                    if (field_val != .none) continue;
                    const ft: Type = .fromInterned(field_ty);
                    if (ft.hasRuntimeBits(zcu)) try cg.decorateLayout(ft, try cg.resolveType(ft, .indirect));
                }
            },
            else => {},
        },
        .@"union" => {
            const union_obj = zcu.typeToUnion(ty).?;
            if (union_obj.layout == .@"bitpack") return;
            const layout = cg.unionLayout(ty);
            if (layout.tag_size != 0) {
                const tag_ty: Type = .fromInterned(union_obj.enum_tag_type);
                try cg.decorateLayout(tag_ty, try cg.resolveType(tag_ty, .indirect));
            }
            if (layout.has_payload) {
                try cg.decorateLayout(layout.payload_ty, try cg.resolveType(layout.payload_ty, .indirect));
            }
            const u8_id = try cg.resolveType(.u8, .direct);
            if (layout.payload_padding_size != 0) {
                const len_id = try cg.constInt(.u32, layout.payload_padding_size);
                const arr_id = try cg.arrayType(len_id, u8_id);
                try cg.decorate(arr_id, .{ .array_stride = .{ .array_stride = 1 } });
            }
            if (layout.padding_size != 0) {
                const len_id = try cg.constInt(.u32, layout.padding_size);
                const arr_id = try cg.arrayType(len_id, u8_id);
                try cg.decorate(arr_id, .{ .array_stride = .{ .array_stride = 1 } });
            }
        },
        .optional => {
            const payload_ty = ty.optionalChild(zcu);
            if (payload_ty.hasRuntimeBits(zcu)) try cg.decorateLayout(payload_ty, try cg.resolveType(payload_ty, .indirect));
        },
        .error_union => {
            const payload_ty = ty.errorUnionPayload(zcu);
            if (payload_ty.hasRuntimeBits(zcu)) try cg.decorateLayout(payload_ty, try cg.resolveType(payload_ty, .indirect));
        },
        else => {},
    }
}

pub fn fail(cg: *CodeGen, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    return cg.zcu.codegenFail(cg.owner_nav, format, args);
}

pub fn todo(cg: *CodeGen, comptime format: []const u8, args: anytype) Error {
    return cg.fail("TODO (SPIR-V): " ++ format, args);
}

/// This imports the "default" extended instruction set for the target
/// For OpenCL, OpenCL.std.100. For Vulkan and OpenGL, GLSL.std.450.
fn importExtendedSet(cg: *CodeGen) !Id {
    const target = cg.zcu.getTarget();
    return switch (target.os.tag) {
        .opencl, .amdhsa => try cg.importInstructionSet(.@"OpenCL.std"),
        .vulkan, .opengl => try cg.importInstructionSet(.@"GLSL.std.450"),
        else => unreachable,
    };
}

/// Fetch the result-id for a previously generated instruction or constant.
fn resolve(cg: *CodeGen, inst: Air.Inst.Ref) !Id {
    const zcu = cg.zcu;
    if (inst.toInterned()) |val_ip_index| {
        const ty = cg.typeOf(inst);
        if (ty.zigTypeTag(zcu) == .@"fn") {
            const val_key = zcu.intern_pool.indexToKey(val_ip_index);
            return switch (val_key) {
                .@"extern" => |@"extern"| try cg.resolveExternFn(@"extern".owner_nav),
                .func => |func| try cg.resolveNav(func.owner_nav),
                else => unreachable,
            };
        }

        const val: Value = .fromInterned(val_ip_index);
        if (ty.isPtrAtRuntime(zcu)) {
            if (val.isUndef(zcu)) return try cg.constUndef(try cg.resolveType(ty, .direct));
            if (ty.zigTypeTag(zcu) == .optional) {
                const payload = val.optionalValue(zcu) orelse return try cg.constNull(try cg.resolveType(ty, .direct));
                return try cg.constantPtr(payload);
            }
            return try cg.constantPtr(val);
        }
        switch (zcu.intern_pool.indexToKey(val_ip_index)) {
            .ptr => unreachable,
            .slice => |slice| {
                const ptr_id = try cg.constantPtr(.fromInterned(slice.ptr));
                const len_id = try cg.constant(.usize, .fromInterned(slice.len), .indirect);
                return try cg.constructComposite(try cg.resolveType(ty, .direct), &.{ ptr_id, len_id });
            },
            .opt => {
                const payload_ty = ty.optionalChild(zcu);
                if (!payload_ty.isPtrAtRuntime(zcu)) return try cg.constant(ty, val, .direct);
                const payload_val = val.optionalValue(zcu);
                const ptr_id = if (payload_val) |payload|
                    try cg.constantPtr(payload)
                else
                    try cg.constUndef(try cg.resolveType(payload_ty, .direct));
                const valid_id = try cg.constBool(payload_val != null, .indirect);
                return try cg.constructComposite(try cg.resolveType(ty, .direct), &.{ ptr_id, valid_id });
            },
            else => return try cg.constant(ty, val, .direct),
        }
    }
    const index = inst.toIndex().?;
    return cg.inst_results.get(index).?; // Assertion means instruction does not dominate usage.
}

fn resolvePtr(cg: *CodeGen, ref: Air.Inst.Ref) !Ptr {
    const id = try cg.resolve(ref);
    if (cg.tracked_allocas.getPtr(id)) |slot| return .{ .tracked = .{ .id = id, .slot = slot } };
    return .{ .id = id };
}

/// Start a new SPIR-V block, Emits the label of the new block, and stores which
/// block we are currently generating.
/// Note that there is no such thing as nested blocks like in ZIR or AIR, so we don't need to
/// keep track of the previous block.
fn beginSpvBlock(cg: *CodeGen, label: Id) !void {
    try cg.body.emit(cg.gpa, .OpLabel, .{ .id_result = label });
    cg.block_label = label;
    cg.block_terminated = false;
}

const ArithmeticTypeInfo = struct {
    const Class = enum {
        bool,
        /// A regular, **native**, integer.
        /// This is only returned when the backend supports this int as a native type (when
        /// the relevant capability is enabled).
        integer,
        /// A regular float. These are all required to be natively supported. Floating points
        /// for which the relevant capability is not enabled are not emulated.
        float,
        /// An integer of a 'strange' size (which' bit size is not the same as its backing
        /// type. **Note**: this may **also** include power-of-2 integers for which the
        /// relevant capability is not enabled), but still within the limits of the largest
        /// natively supported integer type.
        strange_integer,
        /// An integer with more bits than the largest natively supported integer type.
        composite_integer,
    };

    /// A classification of the inner type.
    /// These scenarios will all have to be handled slightly different.
    class: Class,
    /// The number of bits in the inner type.
    /// This is the actual number of bits of the type, not the size of the backing integer.
    bits: u16,
    /// The number of bits required to store the type.
    /// For `integer` and `float`, this is equal to `bits`.
    /// For `strange_integer` and `bool` this is the size of the backing integer.
    /// For `composite_integer` this is the elements count.
    backing_bits: u16,
    /// Null if this type is a scalar, or the length of the vector otherwise.
    vector_len: ?u32,
    /// Whether the inner type is signed. Only relevant for integers.
    signedness: std.lang.Signedness,
};

fn arithmeticTypeInfo(cg: *CodeGen, ty: Type) ArithmeticTypeInfo {
    const zcu = cg.zcu;
    const target = cg.zcu.getTarget();
    var scalar_ty = ty.scalarType(zcu);
    if (scalar_ty.zigTypeTag(zcu) == .@"enum") {
        scalar_ty = scalar_ty.backingIntType(zcu);
    }
    const vector_len = if (ty.isVector(zcu)) ty.vectorLen(zcu) else null;
    return switch (scalar_ty.zigTypeTag(zcu)) {
        .bool => .{
            .bits = 1, // Doesn't matter for this class.
            .backing_bits = cg.backingIntBits(1).@"0",
            .vector_len = vector_len,
            .signedness = .unsigned, // Technically, but doesn't matter for this class.
            .class = .bool,
        },
        .float => .{
            .bits = scalar_ty.floatBits(target),
            .backing_bits = scalar_ty.floatBits(target), // TODO: F80?
            .vector_len = vector_len,
            .signedness = .signed, // Technically, but doesn't matter for this class.
            .class = .float,
        },
        .int => blk: {
            const int_info = scalar_ty.intInfo(zcu);
            // TODO: Maybe it's useful to also return this value.
            const backing_bits, const big_int = cg.backingIntBits(int_info.bits);
            break :blk .{
                .bits = int_info.bits,
                .backing_bits = backing_bits,
                .vector_len = vector_len,
                .signedness = int_info.signedness,
                .class = class: {
                    if (big_int) break :class .composite_integer;
                    break :class if (backing_bits == int_info.bits) .integer else .strange_integer;
                },
            };
        },
        .@"enum" => unreachable,
        .vector => unreachable,
        else => unreachable, // Unhandled arithmetic type
    };
}

/// Checks whether the type can be directly translated to SPIR-V vectors
fn isSpvVector(cg: *CodeGen, ty: Type) bool {
    const zcu = cg.zcu;
    const target = cg.zcu.getTarget();
    if (ty.zigTypeTag(zcu) != .vector) return false;

    // TODO: This check must be expanded for types that can be represented
    // as integers (enums / bitpack structs?) and types that are represented
    // by multiple SPIR-V values.
    const scalar_ty = ty.scalarType(zcu);
    switch (scalar_ty.zigTypeTag(zcu)) {
        .bool,
        .int,
        .float,
        => {},
        else => return false,
    }

    const elem_ty = ty.childType(zcu);
    const len = ty.vectorLen(zcu);

    if (elem_ty.isNumeric(zcu) or elem_ty.toIntern() == .bool_type) {
        if (len > 1 and len <= 4) return true;
        if (target.cpu.has(.spirv, .vector16)) return (len == 8 or len == 16);
    }

    return false;
}

/// Emits a bool constant in a particular representation.
fn constBool(cg: *CodeGen, value: bool, repr: Repr) !Id {
    switch (repr) {
        .indirect => return cg.constInt(.u1, @intFromBool(value)),
        .direct => {
            const result_ty_id = try cg.boolType();
            const result_id = cg.allocId();
            switch (value) {
                inline else => |value_ct| try cg.module.emit(
                    cg.gpa,
                    if (value_ct) .OpConstantTrue else .OpConstantFalse,
                    .{ .id_result_type = result_ty_id, .id_result = result_id },
                ),
            }
            return result_id;
        },
    }
}

fn literalInt(cg: *CodeGen, bits: u16, value: u64) spec.LiteralContextDependentNumber {
    const target = cg.zcu.getTarget();
    var int_val = value;
    if (bits < 32 and (target.os.tag == .opencl or target.os.tag == .amdhsa)) {
        int_val &= (@as(u64, 1) << @intCast(bits)) - 1;
    }
    return if (bits <= 32) .{ .uint32 = @truncate(int_val) } else .{ .uint64 = int_val };
}

/// Emits an integer constant.
fn constInt(cg: *CodeGen, ty: Type, value: anytype) !Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const scalar_ty = ty.scalarType(zcu);
    const backing_bits, _ = cg.backingIntBits(scalar_ty.intInfo(zcu).bits);
    const endian = zcu.getTarget().cpu.arch.endian();
    const bytes = try gpa.alloc(u8, backing_bits / 8);
    defer gpa.free(bytes);
    if (@TypeOf(value) == std.math.big.int.Const) {
        value.writeTwosComplement(bytes, endian);
    } else {
        const Int = switch (@typeInfo(@TypeOf(value))) {
            .comptime_int => std.math.IntFittingRange(value, value),
            .int => @TypeOf(value),
            else => unreachable,
        };
        @memset(bytes, if (value < 0) 0xff else 0);
        if (@bitSizeOf(Int) != 0) {
            const bits = @min(backing_bits, @bitSizeOf(Int));
            std.mem.writeVarPackedInt(bytes, 0, bits, @as(Int, value), endian);
        }
    }
    const result_id = try cg.constIntBytes(scalar_ty, bytes, backing_bits);
    if (!ty.isVector(zcu)) return result_id;

    const vector_ty_id = try cg.resolveType(ty, .direct);
    const constituents = try gpa.alloc(Id, @intCast(ty.arrayLen(zcu)));
    defer gpa.free(constituents);
    @memset(constituents, result_id);
    return cg.constantComposite(vector_ty_id, constituents);
}

fn constIntBytes(cg: *CodeGen, ty: Type, bytes: []const u8, bit_count: u16) Error!Id {
    const target = cg.zcu.getTarget();
    const endian = target.cpu.arch.endian();
    const int_info = ty.intInfo(cg.zcu);
    const backing_bits, const big_int = cg.backingIntBits(int_info.bits);
    const limb_bits = if (big_int) cg.bigIntBits() else backing_bits;
    const limb_ty_id = if (big_int) try cg.limbTypeId() else try cg.resolveType(ty, .indirect);
    const constituents = try cg.gpa.alloc(Id, backing_bits / limb_bits);
    defer cg.gpa.free(constituents);
    for (constituents, 0..) |*constituent, i| {
        const offset = i * limb_bits;
        const bits = @min(limb_bits, bit_count - offset);
        var value = std.mem.readVarPackedInt(u64, bytes, offset, bits, endian, .unsigned);
        if (i == constituents.len - 1 and int_info.signedness == .signed) {
            const shift: u6 = @intCast(64 - bits);
            value = @bitCast(@as(i64, @bitCast(value << shift)) >> shift);
        }
        constituent.* = cg.allocId();
        try cg.module.emit(cg.gpa, .OpConstant, .{
            .id_result_type = limb_ty_id,
            .id_result = constituent.*,
            .value = cg.literalInt(limb_bits, value),
        });
    }
    if (!big_int) return constituents[0];
    return cg.constantComposite(try cg.resolveType(ty, .indirect), constituents);
}

fn constantComposite(cg: *CodeGen, result_ty_id: Id, constituents: []const Id) !Id {
    const result_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpConstantComposite, .{
        .id_result_type = result_ty_id,
        .id_result = result_id,
        .constituents = constituents,
    });
    return result_id;
}

/// Construct a composite value from its constituents.
/// In logical addressing mode (Vulkan/OpenGL), OpCompositeConstruct cannot accept
/// pointer operands, so for struct types we use alloc, store for each field and load instead.
pub fn constructComposite(cg: *CodeGen, result_ty_id: Id, constituents: []const Id) !Id {
    const gpa = cg.gpa;

    const maybe_fields: ?[]const Id = for (cg.struct_types.keys(), cg.struct_types.values()) |key, val| {
        if (val == result_ty_id) break key.fields;
    } else null;
    if (maybe_fields) |fields| {
        assert(fields.len == constituents.len);
        const u32_ty_id = try cg.intType(.unsigned, 32);
        const var_id = try cg.alloc(result_ty_id, null);
        for (fields, constituents, 0..) |field_ty_id, constituent, i| {
            const field_ptr_ty_id = try cg.ptrType(field_ty_id, .function);
            const index_id = cg.allocId();
            try cg.module.emit(gpa, .OpConstant, .{
                .id_result_type = u32_ty_id,
                .id_result = index_id,
                .value = .{ .uint32 = @intCast(i) },
            });
            const field_ptr = try cg.accessChainId(field_ptr_ty_id, var_id, &.{index_id});
            try cg.body.emit(gpa, .OpStore, .{
                .pointer = field_ptr,
                .object = constituent,
            });
        }
        const result_id = cg.allocId();
        try cg.body.emit(gpa, .OpLoad, .{
            .id_result_type = result_ty_id,
            .id_result = result_id,
            .pointer = var_id,
        });
        return result_id;
    }

    const result_id = cg.allocId();
    try cg.body.emit(gpa, .OpCompositeConstruct, .{
        .id_result_type = result_ty_id,
        .id_result = result_id,
        .constituents = constituents,
    });
    return result_id;
}

/// Construct a composite at runtime with all lanes set to the same value.
/// ty must be an aggregate type.
/// This function generates a load for a constant in direct (ie, non-memory) representation.
/// When the constant is simple, it can be generated directly using OpConstant instructions.
/// When the constant is more complicated however, it needs to be constructed using multiple values. This
/// is done by emitting a sequence of instructions that initialize the value.
//
/// This function should only be called during function code generation.
fn constant(cg: *CodeGen, ty: Type, val: Value, repr: Repr) Error!Id {
    const gpa = cg.gpa;

    const pt = cg.pt;
    const zcu = cg.zcu;
    const target = cg.zcu.getTarget();
    const result_ty_id = try cg.resolveType(ty, repr);
    const ip = &zcu.intern_pool;

    log.debug("lowering constant: ty = {f}, val = {f}, key = {s}", .{
        ty.fmt(zcu),
        val.fmtValue(zcu),
        @tagName(ip.indexToKey(val.toIntern())),
    });
    assert(!ty.isPtrAtRuntime(zcu));

    if (val.isUndef(zcu)) {
        return cg.constUndef(result_ty_id);
    }

    const cacheable_id = cache: switch (ip.indexToKey(val.toIntern())) {
        .int_type,
        .ptr_type,
        .array_type,
        .vector_type,
        .opt_type,
        .anyframe_type,
        .error_union_type,
        .simple_type,
        .struct_type,
        .tuple_type,
        .union_type,
        .opaque_type,
        .spirv_type,
        .enum_type,
        .func_type,
        .error_set_type,
        .inferred_error_set_type,
        => unreachable, // types, not values

        .undef => unreachable, // handled above

        .@"extern",
        .func,
        .enum_literal,
        => unreachable, // non-runtime values

        .simple_value => |simple_value| switch (simple_value) {
            .void,
            .null,
            .@"unreachable",
            => unreachable, // non-runtime values

            .false, .true => break :cache try cg.constBool(val.toBool(), repr),
        },
        .int => {
            var space: Value.BigIntSpace = undefined;
            break :cache try cg.constInt(ty, val.toBigInt(&space, zcu));
        },
        .float => {
            const lit: spec.LiteralContextDependentNumber = switch (ty.floatBits(target)) {
                16 => .{ .uint32 = @as(u16, @bitCast(val.toFloat(f16, zcu))) },
                32 => .{ .float32 = val.toFloat(f32, zcu) },
                64 => .{ .float64 = val.toFloat(f64, zcu) },
                80, 128 => unreachable, // TODO
                else => unreachable,
            };
            const lit_id = cg.allocId();
            try cg.module.emit(gpa, .OpConstant, .{
                .id_result_type = result_ty_id,
                .id_result = lit_id,
                .value = lit,
            });
            break :cache lit_id;
        },
        .err => |err| {
            const value = try pt.getErrorValue(err.name);
            break :cache try cg.constInt(ty, value);
        },
        .error_union => |error_union| {
            // TODO: Error unions may be constructed with constant instructions if the payload type
            // allows it. For now, just generate it here regardless.
            const err_ty = ty.errorUnionSet(zcu);
            const payload_ty = ty.errorUnionPayload(zcu);
            const err_val_id = switch (error_union.val) {
                .err_name => |err_name| try cg.constInt(
                    err_ty,
                    try pt.getErrorValue(err_name),
                ),
                .payload => try cg.constInt(err_ty, 0),
            };
            const eu_layout = cg.errorUnionLayout(payload_ty);
            if (!eu_layout.payload_has_bits) {
                // We use the error type directly as the type.
                break :cache err_val_id;
            }

            const payload_val_id = switch (error_union.val) {
                .err_name => try cg.constant(payload_ty, .undef, .indirect),
                .payload => |p| try cg.constant(payload_ty, .fromInterned(p), .indirect),
            };

            var constituents: [2]Id = undefined;
            var types: [2]Type = undefined;
            if (eu_layout.error_first) {
                constituents[0] = err_val_id;
                constituents[1] = payload_val_id;
                types = .{ err_ty, payload_ty };
            } else {
                constituents[0] = payload_val_id;
                constituents[1] = err_val_id;
                types = .{ payload_ty, err_ty };
            }

            const comp_ty_id = try cg.resolveType(ty, .direct);
            return try cg.constantComposite(comp_ty_id, &constituents);
        },
        .enum_tag => {
            const int_val = val.backingInt(zcu);
            const int_ty = ty.backingIntType(zcu);
            break :cache try cg.constant(int_ty, int_val, repr);
        },
        .ptr, .slice => unreachable,
        .opt => {
            const payload_ty = ty.optionalChild(zcu);
            const maybe_payload_val = val.optionalValue(zcu);

            if (!payload_ty.hasRuntimeBits(zcu)) {
                break :cache try cg.constBool(maybe_payload_val != null, .indirect);
            } else if (ty.optionalReprIsPayload(zcu)) {
                // Optional representation is a nullable pointer or slice.
                if (maybe_payload_val) |payload_val| {
                    return try cg.constant(payload_ty, payload_val, .indirect);
                } else {
                    break :cache try cg.constNull(result_ty_id);
                }
            }

            // Optional representation is a structure.
            // { Payload, Bool }

            const has_pl_id = try cg.constBool(maybe_payload_val != null, .indirect);
            const payload_id = if (maybe_payload_val) |payload_val|
                try cg.constant(payload_ty, payload_val, .indirect)
            else
                try cg.constUndef(try cg.resolveType(payload_ty, .indirect));

            const comp_ty_id = try cg.resolveType(ty, .direct);
            return try cg.constantComposite(comp_ty_id, &.{ payload_id, has_pl_id });
        },
        .aggregate => |aggregate| switch (ip.indexToKey(ty.ip_index)) {
            inline .array_type, .vector_type => |array_type, tag| {
                const elem_ty: Type = .fromInterned(array_type.child);

                const scratch_top = cg.id_scratch.items.len;
                defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
                const constituents = try cg.id_scratch.addManyAsSlice(gpa, @intCast(ty.arrayLenIncludingSentinel(zcu)));

                const child_repr: Repr = switch (tag) {
                    .array_type => .indirect,
                    .vector_type => .direct,
                    else => unreachable,
                };

                switch (aggregate.storage) {
                    .bytes => |bytes| {
                        // TODO: This is really space inefficient, perhaps there is a better
                        // way to do it?
                        for (constituents, bytes.toSlice(constituents.len, ip)) |*constituent, byte| {
                            constituent.* = try cg.constInt(elem_ty, byte);
                        }
                    },
                    .elems => |elems| {
                        for (constituents, elems) |*constituent, elem| {
                            constituent.* = try cg.constant(elem_ty, .fromInterned(elem), child_repr);
                        }
                    },
                    .repeated_elem => |elem| {
                        @memset(constituents, try cg.constant(elem_ty, .fromInterned(elem), child_repr));
                    },
                }

                const comp_ty_id = try cg.resolveType(ty, .direct);
                return cg.constantComposite(comp_ty_id, constituents);
            },
            .struct_type => {
                const struct_type = zcu.typeToStruct(ty).?;
                assert(struct_type.layout != .@"bitpack"); // bitpack structs use `bitpack`

                var types: std.ArrayList(Type) = .empty;
                defer types.deinit(gpa);

                var constituents: std.ArrayList(Id) = .empty;
                defer constituents.deinit(gpa);

                var it = struct_type.iterateRuntimeOrder(ip);
                while (it.next()) |field_index| {
                    const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                    if (!field_ty.hasRuntimeBits(zcu)) {
                        // This is a zero-bit field - we only needed it for the alignment.
                        continue;
                    }

                    // TODO: Padding?
                    const field_val = try val.fieldValue(pt, field_index);
                    const field_id = try cg.constant(field_ty, field_val, .indirect);

                    try types.append(gpa, field_ty);
                    try constituents.append(gpa, field_id);
                }

                const comp_ty_id = try cg.resolveType(ty, .direct);
                return cg.constantComposite(comp_ty_id, constituents.items);
            },
            .tuple_type => |tuple| {
                var constituents: std.ArrayList(Id) = .empty;
                defer constituents.deinit(gpa);

                for (tuple.types.get(ip), tuple.values.get(ip), 0..) |field_ty, field_val, i| {
                    if (field_val != .none) continue;
                    const ft: Type = .fromInterned(field_ty);
                    if (!ft.hasRuntimeBits(zcu)) continue;

                    const fv = try val.fieldValue(pt, i);
                    const field_id = try cg.constant(ft, fv, .indirect);
                    try constituents.append(gpa, field_id);
                }

                const comp_ty_id = try cg.resolveType(ty, .direct);
                return cg.constantComposite(comp_ty_id, constituents.items);
            },
            else => unreachable,
        },
        .un => |un| {
            assert(ty.containerLayout(zcu) != .@"bitpack");
            if (un.tag == .none) return cg.todo("constant of untagged union", .{});

            const active_field = ty.unionTagFieldIndex(.fromInterned(un.tag), zcu).?;
            const union_obj = zcu.typeToUnion(ty).?;
            const field_ty: Type = .fromInterned(union_obj.field_types.get(ip)[active_field]);
            if (union_obj.layout == .auto) {
                if (ty.unionHasAllZeroBitFieldTypes(zcu)) {
                    const tag_ty = ty.unionTagTypeRuntime(zcu).?;
                    break :cache try cg.constant(tag_ty, .fromInterned(un.tag), .indirect);
                }

                const constituents = try gpa.alloc(Id, union_obj.field_types.len + 1);
                defer gpa.free(constituents);
                for (
                    constituents[0..union_obj.field_types.len],
                    union_obj.field_types.get(ip),
                    0..,
                ) |*constituent, member_ty_index, member| {
                    const member_ty: Type = .fromInterned(member_ty_index);
                    assert(!member_ty.isPtrAtRuntime(zcu));

                    const member_ty_id = if (member_ty.hasRuntimeBits(zcu))
                        try cg.resolveType(member_ty, .indirect)
                    else
                        try cg.structType(&.{}, null, .none);
                    constituent.* = if (member == active_field and member_ty.hasRuntimeBits(zcu))
                        try cg.constant(member_ty, .fromInterned(un.val), .indirect)
                    else
                        try cg.constUndef(member_ty_id);
                }

                var len = union_obj.field_types.len;
                if (ty.unionTagTypeRuntime(zcu)) |tag_ty| {
                    constituents[len] = try cg.constant(tag_ty, .fromInterned(un.tag), .indirect);
                    len += 1;
                }

                return cg.constantComposite(result_ty_id, constituents[0..len]);
            }

            const layout = cg.unionLayout(ty);
            if (field_ty.hasRuntimeBits(zcu) and layout.payload_ty.eql(field_ty)) {
                const constituents = try gpa.alloc(Id, layout.total_fields);
                defer gpa.free(constituents);
                constituents[layout.payload_index] = try cg.constant(
                    field_ty,
                    .fromInterned(un.val),
                    .indirect,
                );

                if (layout.payload_padding_size != 0) {
                    const u8_ty_id = try cg.resolveType(.u8, .indirect);
                    const len_id = try cg.constInt(.u32, layout.payload_padding_size);
                    constituents[layout.payload_padding_index] = try cg.constUndef(try cg.arrayType(len_id, u8_ty_id));
                }

                if (layout.padding_size != 0) {
                    const u8_ty_id = try cg.resolveType(.u8, .indirect);
                    const len_id = try cg.constInt(.u32, layout.padding_size);
                    constituents[layout.padding_index] = try cg.constUndef(try cg.arrayType(len_id, u8_ty_id));
                }

                return cg.constantComposite(result_ty_id, constituents);
            }

            const bytes = try gpa.alloc(u8, @intCast(ty.abiSize(zcu)));
            defer gpa.free(bytes);
            val.writeToMemory(zcu, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return cg.todo("serialize constant of '{f}': {s}", .{
                    ty.fmt(zcu), @errorName(err),
                }),
            };
            return cg.constantBytes(ty, bytes);
        },
        .@"bitpack" => |@"bitpack"| {
            const int_val: Value = .fromInterned(@"bitpack".backing_int_val);
            break :cache try cg.constant(int_val.typeOf(zcu), int_val, repr);
        },

        .memoized_call => unreachable,
    };
    return cacheable_id;
}

fn constantBytes(cg: *CodeGen, ty: Type, bytes: []const u8) Error!Id {
    const zcu = cg.zcu;
    const gpa = cg.gpa;
    const target = zcu.getTarget();
    const endian = target.cpu.arch.endian();
    const ty_id = try cg.resolveType(ty, .indirect);
    switch (ty.zigTypeTag(zcu)) {
        .bool => return cg.constBool(bytes[0] & 1 != 0, .indirect),
        .int => return cg.constIntBytes(ty, bytes, ty.intInfo(zcu).bits),
        .float => {
            const val: spec.LiteralContextDependentNumber = switch (ty.floatBits(target)) {
                16 => .{ .uint32 = std.mem.readInt(u16, bytes[0..2], endian) },
                32 => .{ .uint32 = std.mem.readInt(u32, bytes[0..4], endian) },
                64 => .{ .uint64 = std.mem.readInt(u64, bytes[0..8], endian) },
                else => unreachable,
            };
            const result_id = cg.allocId();
            try cg.module.emit(gpa, .OpConstant, .{
                .id_result_type = ty_id,
                .id_result = result_id,
                .value = val,
            });
            return result_id;
        },
        .@"enum" => return cg.constantBytes(ty.backingIntType(zcu), bytes),
        .array, .vector => {
            const elem_ty = ty.childType(zcu);
            const elem_size: usize = @intCast(elem_ty.abiSize(zcu));
            const constituents = try gpa.alloc(Id, @intCast(ty.arrayLenIncludingSentinel(zcu)));
            defer gpa.free(constituents);
            for (constituents, 0..) |*constituent, i| {
                constituent.* = try cg.constantBytes(
                    elem_ty,
                    bytes[i * elem_size ..][0..elem_size],
                );
            }
            return cg.constantComposite(ty_id, constituents);
        },
        .@"struct", .@"union" => {
            if (ty.containerLayout(zcu) == .@"bitpack") {
                return cg.constantBytes(ty.backingIntType(zcu), bytes);
            }
            assert(ty.containerLayout(zcu) == .@"extern");
            if (ty.zigTypeTag(zcu) == .@"struct") {
                var constituents: std.ArrayList(Id) = .empty;
                defer constituents.deinit(gpa);
                var it = zcu.typeToStruct(ty).?.iterateRuntimeOrder(&zcu.intern_pool);
                while (it.next()) |field_index| {
                    const field_ty = ty.fieldType(field_index, zcu);
                    if (!field_ty.hasRuntimeBits(zcu)) continue;
                    const offset: usize = @intCast(ty.structFieldOffset(field_index, zcu));
                    const size: usize = @intCast(field_ty.abiSize(zcu));
                    const field_id = try cg.constantBytes(field_ty, bytes[offset..][0..size]);
                    try constituents.append(gpa, field_id);
                }
                return cg.constantComposite(ty_id, constituents.items);
            }

            const layout = cg.unionLayout(ty);
            assert(layout.tag_size == 0);

            var constituents: [4]Id = undefined;
            constituents[layout.payload_index] = try cg.constantBytes(
                layout.payload_ty,
                bytes[0..layout.payload_size],
            );

            const padding_size, const padding_index = blk: {
                if (layout.payload_padding_size != 0) break :blk .{
                    layout.payload_padding_size,
                    layout.payload_padding_index,
                };
                break :blk .{ layout.padding_size, layout.padding_index };
            };
            if (padding_size != 0) {
                const len_id = try cg.constInt(.u32, padding_size);
                const padding_ty_id = try cg.arrayType(len_id, try cg.resolveType(.u8, .indirect));
                const padding_ids = try gpa.alloc(Id, padding_size);
                defer gpa.free(padding_ids);
                for (padding_ids, bytes[layout.payload_size..][0..padding_size]) |*padding_id, byte| {
                    padding_id.* = try cg.constInt(.u8, byte);
                }
                constituents[padding_index] = try cg.constantComposite(padding_ty_id, padding_ids);
            }

            return cg.constantComposite(ty_id, constituents[0..layout.total_fields]);
        },
        .pointer => {
            if (std.mem.allEqual(u8, bytes, 0)) return cg.constNull(ty_id);
            return cg.todo("non-null pointer constant from bytes", .{});
        },
        else => return cg.todo("constant of '{f}' from bytes", .{ty.fmt(zcu)}),
    }
}

fn constantPtr(cg: *CodeGen, ptr_val: Value) !Id {
    const zcu = cg.zcu;
    const gpa = cg.gpa;

    if (ptr_val.isUndef(zcu)) {
        const result_ty = ptr_val.typeOf(zcu);
        const result_ty_id = try cg.resolveType(result_ty, .direct);
        return cg.constUndef(result_ty_id);
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // TODO: `Value.pointerDerivation` ought to do this for us, but it doesn't receive
    // `pt`, so it actually *can't* until https://github.com/ziglang/zig/issues/24061 is
    // implemented.
    const non_packed_ptr_val: Value = non_packed_ptr: {
        const ptr_info = ptr_val.typeOf(zcu).ptrInfo(zcu);
        if (ptr_info.packed_offset.host_size == 0) {
            break :non_packed_ptr ptr_val;
        }
        const backing_ty: Type = switch (ptr_info.flags.vector_index) {
            _ => try cg.pt.vectorType(.{
                .child = ptr_info.child,
                .len = ptr_info.packed_offset.host_size,
            }),
            .none => try cg.pt.intType(
                .unsigned,
                @intCast(ptr_info.packed_offset.host_size * 8),
            ),
        };
        const new_ptr_ty = try cg.pt.ptrType(info: {
            var info = ptr_info;
            info.child = backing_ty.toIntern();
            info.packed_offset = .{ .host_size = 0, .bit_offset = 0 };
            info.flags.vector_index = .none;
            break :info info;
        });
        break :non_packed_ptr try cg.pt.getCoerced(ptr_val, new_ptr_ty);
    };

    const derivation = try non_packed_ptr_val.pointerDerivation(arena.allocator(), zcu, null);
    return cg.derivePtr(ptr_val.typeOf(zcu).ptrAddressSpace(zcu), derivation);
}

/// Emits the pointer type that one step of a pointer derivation results in, along with its
/// pointee type. A derivation is the sequence of steps that builds a comptime-known pointer: a
/// base address, such as a declaration, an anonymous value or an integer, followed by field,
/// element and cast steps, each of which is lowered on its own.
/// This function emits instructions on every call, and they stay in the module whether or not they
/// are read, so it should only be called where the resulting type is used: a buffer struct emitted
/// without `Block` fails validation even when nothing refers to it.
fn derivedPtrType(cg: *CodeGen, as: std.lang.AddressSpace, derivation: Value.PointerDerivation) !Id {
    return cg.ptrType(
        try cg.pointeeType(as, derivation.elem_ty, false),
        cg.storageClass(as),
    );
}

fn derivePtr(cg: *CodeGen, as: std.lang.AddressSpace, derivation: Value.PointerDerivation) !Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const target = zcu.getTarget();

    switch (derivation.addr) {
        .comptime_alloc, .comptime_field => unreachable,
        .int => |int| {
            if (target_util.addrSpaceIsLogical(target, as)) {
                return cg.fail(
                    "cannot cast integer to pointer with address space '{s}'",
                    .{@tagName(as)},
                );
            }
            // TODO: This can probably be an OpSpecConstantOp Bitcast, but
            // that is not implemented by Mesa yet. Therefore, just generate it
            // as a runtime operation.
            const result_ty_id = try cg.derivedPtrType(as, derivation);
            const result_ptr_id = cg.allocId();
            const value_id = try cg.constInt(.usize, int);
            try cg.body.emit(gpa, .OpConvertUToPtr, .{
                .id_result_type = result_ty_id,
                .id_result = result_ptr_id,
                .integer_value = value_id,
            });
            return result_ptr_id;
        },
        .nav => |nav_index| {
            const ip = &zcu.intern_pool;
            const nav = ip.getNav(nav_index);
            const nav_ty: Type = .fromInterned(nav.resolved.?.type);

            const is_extern = nav.getExtern(ip) != null;
            assert(nav.resolved.?.@"const" or is_extern);

            if (ip.isFunctionType(nav_ty.toIntern())) {
                if (is_extern) return try cg.resolveExternFn(nav_index);
                return try cg.constUndef(try cg.derivedPtrType(as, derivation));
            }
            if (!nav_ty.hasRuntimeBits(zcu) and nav_ty.zigTypeTag(zcu) != .spirv) {
                return cg.constUndef(try cg.derivedPtrType(as, derivation));
            }
            if (!is_extern) {
                return cg.todo("pointer to constant '{f}'", .{nav.fqn.fmt(ip)});
            }

            assert(nav.resolved.?.@"addrspace" != .generic);

            const var_id = try cg.resolveNav(nav_index);
            if (cg.needsLayout(as, nav_ty)) {
                try cg.block_var_ids.put(gpa, var_id, {});
            }
            if (target_util.addrSpaceIsLogical(target, as)) return var_id;

            // Match the pointee the variable was declared with. The
            // undecorated variant is emitted even if unreferenced, leaving a
            // buffer struct without Block that Vulkan rejects.
            const is_block_root = cg.needsLayout(as, nav_ty);
            const nav_ty_id = try cg.pointeeType(as, nav_ty, is_block_root);
            const decl_ptr_ty_id = try cg.ptrType(nav_ty_id, cg.storageClass(as));
            const result_ty_id = try cg.ptrType(
                try cg.pointeeType(as, derivation.elem_ty, is_block_root),
                cg.storageClass(as),
            );
            if (decl_ptr_ty_id == result_ty_id) return var_id;

            const casted_ptr_id = cg.allocId();
            try cg.body.emit(gpa, .OpBitcast, .{
                .id_result_type = result_ty_id,
                .id_result = casted_ptr_id,
                .operand = var_id,
            });
            return casted_ptr_id;
        },
        .uav => |uav_val| {
            const ip = &zcu.intern_pool;
            const uav_ty = uav_val.typeOf(zcu);

            switch (ip.indexToKey(uav_val.toIntern())) {
                .func => unreachable, // TODO
                .@"extern" => assert(!ip.isFunctionType(uav_ty.toIntern())),
                else => {},
            }

            if (!uav_ty.hasRuntimeBits(zcu) and uav_ty.zigTypeTag(zcu) != .spirv) {
                return cg.constUndef(try cg.derivedPtrType(as, derivation));
            }

            if (cg.storageClass(as) != .function) {
                return cg.todo("pointer to an anonymous constant of type '{f}'", .{uav_ty.fmt(zcu)});
            }

            const uav_ty_id = try cg.resolveType(uav_ty, .indirect);
            const ptr_id = try cg.alloc(uav_ty_id, null);
            const val_id = try cg.constant(uav_ty, uav_val, .indirect);
            try cg.body.emit(gpa, .OpStore, .{ .pointer = ptr_id, .object = val_id });
            return ptr_id;
        },
        .eu_payload => @panic("TODO"),
        .opt_payload => @panic("TODO"),
        .field => |derived| return cg.structFieldPtr(
            as,
            try cg.derivedPtrType(as, derivation),
            derivation.elem_ty,
            derived.parent.elem_ty,
            try cg.derivePtr(as, derived.parent.*),
            derived.field_index,
        ),
        .elem => |derived| return cg.ptrElemPtr(
            switch (derived.parent.size) {
                .one => .single_array_ptr,
                .many => .many_ptr,
            },
            as,
            derivation.elem_ty,
            try cg.derivePtr(as, derived.parent.*),
            try cg.constInt(.usize, derived.elem_index),
        ),
        .offset_and_cast => |derived| {
            const parent_ptr_id = try cg.derivePtr(as, derived.parent.*);

            if (derived.byte_offset == 0) {
                var depth: u32 = 0;
                var cur = derived.parent.elem_ty;
                const dst_child = derivation.elem_ty;
                while (cur.toIntern() != dst_child.toIntern()) {
                    switch (cur.zigTypeTag(zcu)) {
                        .array => {
                            if (dst_child.zigTypeTag(zcu) == .array and
                                dst_child.childType(zcu).toIntern() == cur.childType(zcu).toIntern() and
                                dst_child.arrayLenIncludingSentinel(zcu) <= cur.arrayLenIncludingSentinel(zcu))
                            {
                                cur = dst_child;
                                break;
                            }
                            cur = cur.childType(zcu);
                            depth += 1;
                        },
                        .@"struct" => {
                            if (cur.structFieldCount(zcu) == 0) break;
                            if (cur.structFieldOffset(0, zcu) != 0) break;
                            cur = cur.fieldType(0, zcu);
                            depth += 1;
                        },
                        else => break,
                    }
                }
                if (cur.toIntern() == dst_child.toIntern()) {
                    if (depth != 0) {
                        const scratch_top = cg.id_scratch.items.len;
                        defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
                        const zero = try cg.constInt(.u32, 0);
                        const ids = try cg.id_scratch.addManyAsSlice(gpa, depth);
                        @memset(ids, zero);
                        return cg.accessChainId(try cg.derivedPtrType(as, derivation), parent_ptr_id, ids);
                    } else {
                        return parent_ptr_id;
                    }
                }
                if (!target_util.addrSpaceIsLogical(target, as)) {
                    const result_ty_id = try cg.derivedPtrType(as, derivation);
                    const result_ptr_id = cg.allocId();
                    try cg.body.emit(gpa, .OpBitcast, .{
                        .id_result_type = result_ty_id,
                        .id_result = result_ptr_id,
                        .operand = parent_ptr_id,
                    });
                    return result_ptr_id;
                }
            }

            return cg.fail("cannot cast pointer '*{f}' to '*{f}'", .{
                derived.parent.elem_ty.fmt(zcu),
                derivation.elem_ty.fmt(zcu),
            });
        },
    }
}

/// Generate a union type. Union types are always generated with the
/// most aligned field active. If the tag alignment is greater
/// than that of the payload, a regular union (non-bitpack, with both tag and
/// payload), will be generated as follows:
///  struct {
///    tag: TagType,
///    payload: MostAlignedFieldType,
///    payload_padding: [payload_size - @sizeOf(MostAlignedFieldType)]u8,
///    padding: [padding_size]u8,
///  }
/// If the payload alignment is greater than that of the tag:
///  struct {
///    payload: MostAlignedFieldType,
///    payload_padding: [payload_size - @sizeOf(MostAlignedFieldType)]u8,
///    tag: TagType,
///    padding: [padding_size]u8,
///  }
/// If any of the fields' size is 0, it will be omitted.
fn resolveFnReturnType(cg: *CodeGen, ret_ty: Type) !Id {
    const zcu = cg.zcu;
    if (!ret_ty.hasRuntimeBits(zcu)) {
        // If the return type is an error set or an error union, then we make this
        // anyerror return type instead, so that it can be coerced into a function
        // pointer type which has anyerror as the return type.
        if (ret_ty.isError(zcu)) {
            return cg.resolveType(.anyerror, .direct);
        } else {
            return cg.resolveType(.void, .direct);
        }
    }

    return try cg.resolveType(ret_ty, .direct);
}

fn resolveType(cg: *CodeGen, ty: Type, repr: Repr) Error!Id {
    const gpa = cg.gpa;
    const pt = cg.pt;
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    const target = cg.zcu.getTarget();

    log.debug("resolveType: ty = {f}", .{ty.fmt(zcu)});

    switch (ty.zigTypeTag(zcu)) {
        .noreturn => {
            assert(repr == .direct);
            return try cg.voidType();
        },
        .void => return try cg.voidType(),
        .bool => switch (repr) {
            .direct => return try cg.boolType(),
            .indirect => return try cg.resolveType(.u1, .indirect),
        },
        .int => {
            if (ty.toIntern() == .u0_type) {
                assert(repr == .indirect);
                return try cg.voidType();
            }
            const int_info = ty.intInfo(zcu);
            return try cg.intType(int_info.signedness, int_info.bits);
        },
        .@"enum" => return try cg.resolveType(ty.backingIntType(zcu), repr),
        .float => {
            const bits = ty.floatBits(target);
            const supported = switch (bits) {
                16 => target.cpu.has(.spirv, .float16),
                32 => true,
                64 => target.cpu.has(.spirv, .float64),
                else => false,
            };
            if (!supported) return cg.fail(
                "'{f}' is not supported on the current SPIR-V feature set",
                .{ty.fmt(zcu)},
            );
            return try cg.floatType(bits);
        },
        .array => {
            const elem_ty = ty.childType(zcu);
            if (!elem_ty.hasRuntimeBits(zcu)) {
                assert(repr == .indirect);
                return try cg.voidType();
            }
            const elem_ty_id = try cg.resolveType(elem_ty, .indirect);
            const total_len = std.math.cast(u32, ty.arrayLenIncludingSentinel(zcu)) orelse {
                return cg.fail("array type of {} elements is too large", .{ty.arrayLenIncludingSentinel(zcu)});
            };

            if (total_len == 0) {
                // The size of the array would be 0, but that is not allowed in SPIR-V.
                // This path can be reached for example when there is a slicing of a pointer
                // that produces a zero-length array. In all cases where this type can be generated,
                // this should be an indirect path.
                assert(repr == .indirect);
                // In this case, we have an array of a non-zero sized type. In this case,
                // generate an array of 1 element instead, so that ptr_elem_ptr instructions
                // can be lowered to ptrAccessChain instead of manually performing the math.
                const len_id = try cg.constInt(.u32, 1);
                return try cg.arrayType(len_id, elem_ty_id);
            } else {
                const total_len_id = try cg.constInt(.u32, total_len);
                return try cg.arrayType(total_len_id, elem_ty_id);
            }
        },
        .vector => {
            const elem_ty = ty.childType(zcu);
            if (!elem_ty.hasRuntimeBits(zcu)) {
                assert(repr == .indirect);
                return try cg.voidType();
            }
            const elem_ty_id = try cg.resolveType(elem_ty, repr);
            const len = ty.vectorLen(zcu);
            if (cg.isSpvVector(ty)) return try cg.vectorType(len, elem_ty_id);
            const len_id = try cg.constInt(.u32, len);
            return try cg.arrayType(len_id, elem_ty_id);
        },
        .@"fn" => switch (repr) {
            .direct => {
                const fn_info = zcu.typeToFunc(ty).?;

                assert(!fn_info.is_var_args);
                switch (fn_info.cc) {
                    .auto,
                    .spirv_kernel,
                    .spirv_fragment,
                    .spirv_vertex,
                    .spirv_device,
                    .spirv_task,
                    .spirv_mesh,
                    => {},
                    else => unreachable,
                }

                const return_ty_id = try cg.resolveFnReturnType(.fromInterned(fn_info.return_type));

                const scratch_top = cg.id_scratch.items.len;
                defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
                const param_ty_ids = try cg.id_scratch.addManyAsSlice(gpa, fn_info.param_types.len);

                var param_index: usize = 0;
                for (fn_info.param_types.get(ip)) |param_ty_index| {
                    const param_ty: Type = .fromInterned(param_ty_index);
                    if (!param_ty.hasRuntimeBits(zcu)) continue;

                    param_ty_ids[param_index] = try cg.resolveType(param_ty, .direct);
                    param_index += 1;
                }

                return try cg.functionType(return_ty_id, param_ty_ids[0..param_index]);
            },
            .indirect => {
                // TODO: Represent function pointers properly.
                // For now, just use an usize type.
                return try cg.resolveType(.usize, .indirect);
            },
        },
        .pointer => {
            const ptr_info = ty.ptrInfo(zcu);

            const child_ty: Type = switch (ptr_info.packed_offset.host_size) {
                0 => .fromInterned(ptr_info.child),
                else => switch (ptr_info.flags.vector_index) {
                    // Accepted proposal https://github.com/ziglang/zig/issues/24061 will eliminate these usages of `pt`.
                    .none => try pt.intType(.unsigned, ptr_info.packed_offset.host_size * 8),
                    else => try pt.vectorType(.{
                        .child = ptr_info.child,
                        .len = ptr_info.packed_offset.host_size,
                    }),
                },
            };
            const child_ty_id = try cg.pointeeType(ptr_info.flags.address_space, child_ty, false);
            const storage_class = cg.storageClass(ptr_info.flags.address_space);
            const ptr_ty_id = try cg.ptrType(child_ty_id, storage_class);

            if (ptr_info.flags.size != .slice) {
                return ptr_ty_id;
            }

            const size_ty_id = try cg.resolveType(.usize, .direct);
            return try cg.structType(
                &.{ ptr_ty_id, size_ty_id },
                &.{ "ptr", "len" },
                .none,
            );
        },
        .@"struct" => {
            const struct_type = switch (ip.indexToKey(ty.toIntern())) {
                .tuple_type => |tuple| {
                    const scratch_top = cg.id_scratch.items.len;
                    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
                    const member_types = try cg.id_scratch.addManyAsSlice(gpa, tuple.values.len);

                    var member_index: usize = 0;
                    for (tuple.types.get(ip), tuple.values.get(ip)) |field_ty, field_val| {
                        if (field_val != .none or !Type.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;

                        member_types[member_index] = try cg.resolveType(.fromInterned(field_ty), .indirect);
                        member_index += 1;
                    }

                    const result_id = try cg.structType(
                        member_types[0..member_index],
                        null,
                        .none,
                    );
                    try cg.debugNameFmt(result_id, "{f}", .{ty.fmt(zcu)});
                    return result_id;
                },
                .struct_type => ip.loadStructType(ty.toIntern()),
                else => unreachable,
            };

            if (struct_type.layout == .@"bitpack") {
                return try cg.resolveType(.fromInterned(struct_type.bitpack_backing_int_type), .direct);
            }

            var member_types: std.ArrayList(Id) = .empty;
            defer member_types.deinit(gpa);

            var member_names: std.ArrayList([]const u8) = .empty;
            defer member_names.deinit(gpa);

            var it = struct_type.iterateRuntimeOrder(ip);
            while (it.next()) |field_index| {
                const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                if (!field_ty.hasRuntimeBits(zcu)) continue;

                const field_name = struct_type.field_names.get(ip)[field_index];
                try member_types.append(gpa, try cg.resolveType(field_ty, .indirect));
                try member_names.append(gpa, field_name.toSlice(ip));
            }

            const result_id = try cg.structType(
                member_types.items,
                member_names.items,
                ty.toIntern(),
            );

            try cg.debugNameFmt(result_id, "{f}", .{ty.fmt(zcu)});

            return result_id;
        },
        .optional => {
            const payload_ty = ty.optionalChild(zcu);
            if (!payload_ty.hasRuntimeBits(zcu)) {
                // Just use a bool.
                // Note: Always generate the bool with indirect format, to save on some sanity
                // Perform the conversion to a direct bool when the field is extracted.
                return try cg.resolveType(.bool, .indirect);
            }

            const payload_ty_id = try cg.resolveType(payload_ty, .indirect);
            if (ty.optionalReprIsPayload(zcu)) {
                // Optional is actually a pointer or a slice.
                return payload_ty_id;
            }

            const bool_ty_id = try cg.resolveType(.bool, .indirect);

            return try cg.structType(
                &.{ payload_ty_id, bool_ty_id },
                &.{ "payload", "valid" },
                .none,
            );
        },
        .@"union" => {
            const union_obj = zcu.typeToUnion(ty).?;
            switch (union_obj.layout) {
                .@"extern" => {},
                .@"bitpack" => return try cg.intType(.unsigned, @intCast(ty.bitSize(zcu))),
                .auto => {
                    if (ty.unionHasAllZeroBitFieldTypes(zcu)) {
                        return try cg.resolveType(ty.unionTagTypeRuntime(zcu).?, .indirect);
                    }

                    const member_types = try gpa.alloc(Id, union_obj.field_types.len + 1);
                    defer gpa.free(member_types);
                    for (member_types[0..union_obj.field_types.len], union_obj.field_types.get(ip)) |*member_ty_id, field_ty_index| {
                        const field_ty: Type = .fromInterned(field_ty_index);
                        member_ty_id.* = if (field_ty.hasRuntimeBits(zcu))
                            try cg.resolveType(field_ty, .indirect)
                        else
                            try cg.structType(&.{}, null, .none);
                    }

                    var len = union_obj.field_types.len;
                    if (ty.unionTagTypeRuntime(zcu)) |tag_ty| {
                        member_types[len] = try cg.resolveType(tag_ty, .indirect);
                        len += 1;
                    }

                    const result_id = try cg.structType(member_types[0..len], null, .none);
                    try cg.debugNameFmt(result_id, "{f}", .{ty.fmt(zcu)});
                    return result_id;
                },
            }

            const layout = cg.unionLayout(ty);
            if (!layout.has_payload) {
                return try cg.resolveType(.fromInterned(union_obj.enum_tag_type), .indirect);
            }
            var member_types: [4]Id = undefined;
            var member_names: [4][]const u8 = undefined;
            const u8_ty_id = try cg.resolveType(.u8, .direct);
            if (layout.tag_size != 0) {
                member_types[layout.tag_index] = try cg.resolveType(.fromInterned(union_obj.enum_tag_type), .indirect);
                member_names[layout.tag_index] = "(tag)";
            }
            if (layout.payload_size != 0) {
                member_types[layout.payload_index] = try cg.resolveType(layout.payload_ty, .indirect);
                member_names[layout.payload_index] = "(payload)";
            }
            if (layout.payload_padding_size != 0) {
                const len_id = try cg.constInt(.u32, layout.payload_padding_size);
                member_types[layout.payload_padding_index] = try cg.arrayType(len_id, u8_ty_id);
                member_names[layout.payload_padding_index] = "(payload padding)";
            }
            if (layout.padding_size != 0) {
                const len_id = try cg.constInt(.u32, layout.padding_size);
                member_types[layout.padding_index] = try cg.arrayType(len_id, u8_ty_id);
                member_names[layout.padding_index] = "(padding)";
            }
            const result_id = try cg.structType(
                member_types[0..layout.total_fields],
                member_names[0..layout.total_fields],
                .none,
            );
            try cg.debugNameFmt(result_id, "{f}", .{ty.fmt(zcu)});
            return result_id;
        },
        .error_set => {
            const err_int_ty = try pt.errorIntType();
            return try cg.resolveType(err_int_ty, repr);
        },
        .error_union => {
            const payload_ty = ty.errorUnionPayload(zcu);
            const err_ty = ty.errorUnionSet(zcu);
            const error_ty_id = try cg.resolveType(err_ty, .indirect);

            const eu_layout = cg.errorUnionLayout(payload_ty);
            if (!eu_layout.payload_has_bits) {
                return error_ty_id;
            }

            const payload_ty_id = try cg.resolveType(payload_ty, .indirect);

            var member_types: [2]Id = undefined;
            var member_names: [2][]const u8 = undefined;
            if (eu_layout.error_first) {
                // Put the error first
                member_types = .{ error_ty_id, payload_ty_id };
                member_names = .{ "error", "payload" };
                // TODO: ABI padding?
            } else {
                // Put the payload first.
                member_types = .{ payload_ty_id, error_ty_id };
                member_names = .{ "payload", "error" };
                // TODO: ABI padding?
            }

            return try cg.structType(&member_types, &member_names, .none);
        },
        .@"opaque" => {
            if (target.os.tag != .opencl) return cg.fail("cannot generate opaque type", .{});
            return try cg.opaqueType("{f}", .{ty.fmt(zcu)});
        },
        .spirv => {
            const spirv_type = ip.loadSpirvType(ty.toIntern());
            const result_id = cg.allocId();
            switch (spirv_type.flags.tag) {
                .sampler => try cg.module.emit(gpa, .OpTypeSampler, .{ .id_result = result_id }),
                .image => {
                    const sampled_type_id = try cg.resolveType(.fromInterned(spirv_type.ty), .direct);
                    try cg.module.emit(gpa, .OpTypeImage, .{
                        .id_result = result_id,
                        .sampled_type = sampled_type_id,
                        .dim = switch (spirv_type.flags.dim) {
                            .@"1d" => .@"1d",
                            .@"2d" => .@"2d",
                            .@"3d" => .@"3d",
                            .cube => .cube,
                        },
                        .depth = switch (spirv_type.flags.depth) {
                            .not_depth => 0,
                            .depth => 1,
                            .unknown => 2,
                        },
                        .arrayed = @intFromBool(spirv_type.flags.is_arrayed),
                        .ms = @intFromBool(spirv_type.flags.is_multisampled),
                        .sampled = switch (spirv_type.flags.usage) {
                            .unknown => 0,
                            .sampled => 1,
                            .storage => 2,
                        },
                        .image_format = switch (spirv_type.flags.format) {
                            .unknown => .unknown,
                            .rgba32f => .rgba32f,
                            .rgba32i => .rgba32i,
                            .rgba32u => .rgba32ui,
                            .rgba16f => .rgba16f,
                            .rgba16i => .rgba16i,
                            .rgba16u => .rgba16ui,
                            .rgba8unorm => .rgba8,
                            .rgba8snorm => .rgba8snorm,
                            .rgba8i => .rgba8i,
                            .rgba8u => .rgba8ui,
                            .r32f => .r32f,
                            .r32i => .r32i,
                            .r32u => .r32ui,
                        },
                        .access_qualifier = blk: {
                            if (target.os.tag == .opencl) {
                                break :blk switch (spirv_type.flags.access) {
                                    .unknown => null,
                                    .read_only => .read_only,
                                    .write_only => .write_only,
                                    .read_write => .read_write,
                                };
                            }
                            break :blk null;
                        },
                    });
                },
                .sampled_image => {
                    const image_ty_id = try cg.resolveType(.fromInterned(spirv_type.ty), .indirect);
                    try cg.module.emit(gpa, .OpTypeSampledImage, .{
                        .id_result = result_id,
                        .image_type = image_ty_id,
                    });
                },
                .runtime_array => {
                    const elem_ty: Type = .fromInterned(spirv_type.ty);
                    const elem_ty_id = try cg.resolveType(elem_ty, .indirect);
                    try cg.module.emit(gpa, .OpTypeRuntimeArray, .{
                        .id_result = result_id,
                        .element_type = elem_ty_id,
                    });
                    if (elem_ty.hasRuntimeBits(zcu)) {
                        try cg.decorate(result_id, .{ .array_stride = .{
                            .array_stride = @intCast(elem_ty.abiSize(zcu)),
                        } });
                    }
                },
                .acceleration_structure => try cg.module.emit(gpa, .OpTypeAccelerationStructureKHR, .{ .id_result = result_id }),
                .ray_query => try cg.module.emit(gpa, .OpTypeRayQueryKHR, .{ .id_result = result_id }),
            }
            return result_id;
        },

        .null,
        .undefined,
        .enum_literal,
        .comptime_float,
        .comptime_int,
        .type,
        => unreachable, // Must be comptime.

        .frame, .@"anyframe" => unreachable, // TODO
    }
}

const ErrorUnionLayout = struct {
    payload_has_bits: bool,
    error_first: bool,

    fn errorFieldIndex(cg: @This()) u32 {
        assert(cg.payload_has_bits);
        return if (cg.error_first) 0 else 1;
    }

    fn payloadFieldIndex(cg: @This()) u32 {
        assert(cg.payload_has_bits);
        return if (cg.error_first) 1 else 0;
    }
};

fn errorUnionLayout(cg: *CodeGen, payload_ty: Type) ErrorUnionLayout {
    const zcu = cg.zcu;

    const error_align = Type.abiAlignment(.anyerror, zcu);
    const payload_align = payload_ty.abiAlignment(zcu);

    const error_first = error_align.compare(.gt, payload_align);
    return .{
        .payload_has_bits = payload_ty.hasRuntimeBits(zcu),
        .error_first = error_first,
    };
}

const UnionLayout = struct {
    /// If false, this union is represented
    /// by only an integer of the tag type.
    has_payload: bool,
    tag_size: u32,
    tag_index: u32,
    /// Note: This is the size of the payload type itcg, NOT the size of the ENTIRE payload.
    /// Use `has_payload` instead!!
    payload_ty: Type,
    payload_size: u32,
    payload_index: u32,
    payload_padding_size: u32,
    payload_padding_index: u32,
    padding_size: u32,
    padding_index: u32,
    total_fields: u32,
};

fn unionLayout(cg: *CodeGen, ty: Type) UnionLayout {
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    const layout = ty.unionGetLayout(zcu);
    const union_obj = zcu.typeToUnion(ty).?;

    var union_layout: UnionLayout = .{
        .has_payload = layout.payload_size != 0,
        .tag_size = @intCast(layout.tag_size),
        .tag_index = undefined,
        .payload_ty = undefined,
        .payload_size = undefined,
        .payload_index = undefined,
        .payload_padding_size = undefined,
        .payload_padding_index = undefined,
        .padding_size = @intCast(layout.padding),
        .padding_index = undefined,
        .total_fields = undefined,
    };

    if (union_layout.has_payload) {
        const most_aligned_field = layout.most_aligned_field;
        const most_aligned_field_ty: Type = .fromInterned(union_obj.field_types.get(ip)[most_aligned_field]);
        union_layout.payload_ty = most_aligned_field_ty;
        union_layout.payload_size = @intCast(most_aligned_field_ty.abiSize(zcu));
    } else {
        union_layout.payload_size = 0;
    }

    union_layout.payload_padding_size = @intCast(layout.payload_size - union_layout.payload_size);

    const tag_first = layout.tag_align.compare(.gte, layout.payload_align);
    var field_index: u32 = 0;

    if (union_layout.tag_size != 0 and tag_first) {
        union_layout.tag_index = field_index;
        field_index += 1;
    }

    if (union_layout.payload_size != 0) {
        union_layout.payload_index = field_index;
        field_index += 1;
    }

    if (union_layout.payload_padding_size != 0) {
        union_layout.payload_padding_index = field_index;
        field_index += 1;
    }

    if (union_layout.tag_size != 0 and !tag_first) {
        union_layout.tag_index = field_index;
        field_index += 1;
    }

    if (union_layout.padding_size != 0) {
        union_layout.padding_index = field_index;
        field_index += 1;
    }

    union_layout.total_fields = field_index;

    return union_layout;
}

const Temporary = struct {
    scalar_ty: Type,
    shape: Shape = .scalar,
    value: Temporary.Value,

    const Shape = union(enum) {
        scalar,
        vector: u32,
        unrolled: u32,
    };

    const Value = union(enum) {
        singleton: Id,
        exploded_vector: IdRange,
    };

    fn init(scalar_ty: Type, singleton: Id) Temporary {
        return .{ .scalar_ty = scalar_ty, .value = .{ .singleton = singleton } };
    }

    fn instructionCount(temp: Temporary) u32 {
        return switch (temp.shape) {
            .scalar, .vector => 1,
            .unrolled => |n| n,
        };
    }

    fn at(temp: Temporary, i: usize) Id {
        return switch (temp.value) {
            .singleton => |id| id,
            .exploded_vector => |range| range.at(i),
        };
    }

    fn transform(temp: Temporary, cg: *CodeGen, shape: Shape) !Temporary {
        var result = temp;
        switch (shape) {
            .scalar => {
                assert(temp.shape == .scalar);
                assert(temp.value == .singleton);
            },
            .vector => |n| {
                result.shape = shape;
                if (temp.shape != .scalar) {
                    result.value = .{ .singleton = try temp.materialize(cg) };
                    return result;
                }
                const constituents = try cg.gpa.alloc(Id, n);
                defer cg.gpa.free(constituents);
                @memset(constituents, temp.value.singleton);
                result.value = .{ .singleton = try cg.constructComposite(
                    try cg.temporaryType(temp.scalar_ty, shape),
                    constituents,
                ) };
            },
            .unrolled => |n| {
                if (temp.shape == .scalar or temp.value == .exploded_vector) return temp;
                const ty_id = try cg.resolveType(temp.scalar_ty, .direct);
                const range = cg.allocIds(n);
                for (0..n) |i| {
                    try cg.body.emit(cg.gpa, .OpCompositeExtract, .{
                        .id_result_type = ty_id,
                        .id_result = range.at(i),
                        .composite = temp.value.singleton,
                        .indexes = &.{@intCast(i)},
                    });
                }
                result.shape = shape;
                result.value = .{ .exploded_vector = range };
            },
        }
        return result;
    }

    fn materialize(temp: Temporary, cg: *CodeGen) !Id {
        switch (temp.value) {
            .singleton => |id| return id,
            .exploded_vector => |range| {
                assert(temp.shape != .scalar);
                const scratch_top = cg.id_scratch.items.len;
                defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
                const constituents = try cg.id_scratch.addManyAsSlice(cg.gpa, range.len);
                for (constituents, 0..) |*id, i| id.* = range.at(i);
                const ty = try cg.temporaryType(temp.scalar_ty, temp.shape);
                return cg.constructComposite(ty, constituents);
            },
        }
    }

    fn pun(temp: Temporary, scalar_ty: Type) Temporary {
        var result = temp;
        result.scalar_ty = scalar_ty;
        return result;
    }
};

/// composite integers are represented as [N]u32 arrays
const CompositeInt = struct {
    cg: *CodeGen,
    limbs: []Id,
    n_limbs: u16,
    info: ArithmeticTypeInfo,

    fn init(cg: *CodeGen, composite_id: Id, info: ArithmeticTypeInfo) !CompositeInt {
        const n_limbs: u16 = info.backing_bits / cg.bigIntBits();
        const gpa = cg.gpa;
        if (cg.composite_limbs.get(composite_id)) |cached| {
            assert(cached.len == n_limbs);
            const limbs = try cg.id_scratch.addManyAsSlice(gpa, n_limbs);
            @memcpy(limbs, cached);
            return .{ .cg = cg, .limbs = limbs, .n_limbs = n_limbs, .info = info };
        }
        const limb_ty_id = try cg.limbTypeId();
        const limbs = try cg.id_scratch.addManyAsSlice(gpa, n_limbs);
        for (limbs, 0..) |*limb, i| {
            const result_id = cg.allocId();
            try cg.body.emit(gpa, .OpCompositeExtract, .{
                .id_result_type = limb_ty_id,
                .id_result = result_id,
                .composite = composite_id,
                .indexes = &.{@as(u32, @intCast(i))},
            });
            limb.* = result_id;
        }
        const cached = try cg.arena.dupe(Id, limbs);
        try cg.composite_limbs.put(gpa, composite_id, cached);
        return .{ .cg = cg, .limbs = limbs, .n_limbs = n_limbs, .info = info };
    }

    fn fromLimbs(cg: *CodeGen, limbs: []Id, info: ArithmeticTypeInfo) CompositeInt {
        return .{
            .cg = cg,
            .limbs = limbs,
            .n_limbs = @intCast(limbs.len),
            .info = info,
        };
    }

    fn zero(cg: *CodeGen, info: ArithmeticTypeInfo) !CompositeInt {
        const n_limbs: u16 = info.backing_bits / cg.bigIntBits();
        const limbs = try cg.id_scratch.addManyAsSlice(cg.gpa, n_limbs);
        const zero_id = try cg.constInt(cg.limbType(), @as(u64, 0));
        for (limbs) |*limb| limb.* = zero_id;
        return .{ .cg = cg, .limbs = limbs, .n_limbs = n_limbs, .info = info };
    }

    fn materialize(ci: CompositeInt, ty: Type) !Id {
        const result_ty_id = try ci.cg.resolveType(ty, .indirect);
        return ci.cg.constructComposite(result_ty_id, ci.limbs);
    }

    fn limbBinOp(ci: CompositeInt, opcode: Opcode, lhs: Id, rhs: Id) !Id {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const limb_ty_id = try cg.limbTypeId();
        const result_id = cg.allocId();
        try cg.body.emitRaw(gpa, opcode, 4);
        cg.body.writeOperand(Id, limb_ty_id);
        cg.body.writeOperand(Id, result_id);
        cg.body.writeOperand(Id, lhs);
        cg.body.writeOperand(Id, rhs);
        return result_id;
    }

    fn limbUnOp(ci: CompositeInt, opcode: Opcode, operand: Id) !Id {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const limb_ty_id = try cg.limbTypeId();
        const result_id = cg.allocId();
        try cg.body.emitRaw(gpa, opcode, 3);
        cg.body.writeOperand(Id, limb_ty_id);
        cg.body.writeOperand(Id, result_id);
        cg.body.writeOperand(Id, operand);
        return result_id;
    }

    fn bitwiseOp(ci: CompositeInt, other: CompositeInt, opcode: Opcode) !CompositeInt {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, ci.n_limbs);
        for (result_limbs, 0..) |*r, i| {
            r.* = try ci.limbBinOp(opcode, ci.limbs[i], other.limbs[i]);
        }
        return .fromLimbs(cg, result_limbs, ci.info);
    }

    fn bitwiseNot(ci: CompositeInt) !CompositeInt {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, ci.n_limbs);
        for (result_limbs, 0..) |*r, i| {
            r.* = try ci.limbUnOp(.OpNot, ci.limbs[i]);
        }
        return .fromLimbs(cg, result_limbs, ci.info);
    }

    fn cmp(ci: CompositeInt, other: CompositeInt, op: std.math.CompareOperator) !Id {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const bool_ty_id = try cg.resolveType(.bool, .direct);

        switch (op) {
            .eq, .neq => {
                var result = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpIEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = r,
                        .operand_1 = ci.limbs[0],
                        .operand_2 = other.limbs[0],
                    });
                    break :blk r;
                };
                for (1..ci.n_limbs) |i| {
                    const limb_eq = cg.allocId();
                    try cg.body.emit(gpa, .OpIEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = limb_eq,
                        .operand_1 = ci.limbs[i],
                        .operand_2 = other.limbs[i],
                    });
                    const combined = cg.allocId();
                    try cg.body.emit(gpa, .OpLogicalAnd, .{
                        .id_result_type = bool_ty_id,
                        .id_result = combined,
                        .operand_1 = result,
                        .operand_2 = limb_eq,
                    });
                    result = combined;
                }
                if (op == .neq) {
                    const negated = cg.allocId();
                    try cg.body.emit(gpa, .OpLogicalNot, .{
                        .id_result_type = bool_ty_id,
                        .id_result = negated,
                        .operand = result,
                    });
                    result = negated;
                }
                return result;
            },
            .lt, .lte, .gt, .gte => {
                const is_lt = (op == .lt or op == .lte);
                const is_strict = (op == .lt or op == .gt);
                var result = try cg.constBool(!is_strict, .direct);

                for (0..ci.n_limbs) |i| {
                    const l = ci.limbs[i];
                    const r = other.limbs[i];
                    const limb_ne = cg.allocId();
                    try cg.body.emit(gpa, .OpINotEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = limb_ne,
                        .operand_1 = l,
                        .operand_2 = r,
                    });

                    const is_top = (i == ci.n_limbs - 1);
                    const use_signed = is_top and ci.info.signedness == .signed;
                    var cmp_l = l;
                    var cmp_r = r;
                    if (use_signed) {
                        const signed_limb_ty: Type = if (cg.bigIntBits() == 64) .i64 else .i32;
                        const signed_limb_ty_id = try cg.resolveType(signed_limb_ty, .direct);
                        const sl = cg.allocId();
                        try cg.body.emit(gpa, .OpBitcast, .{
                            .id_result_type = signed_limb_ty_id,
                            .id_result = sl,
                            .operand = l,
                        });
                        const sr = cg.allocId();
                        try cg.body.emit(gpa, .OpBitcast, .{
                            .id_result_type = signed_limb_ty_id,
                            .id_result = sr,
                            .operand = r,
                        });
                        cmp_l = sl;
                        cmp_r = sr;
                    }

                    const cmp_opcode: Opcode = if (is_lt)
                        (if (use_signed) .OpSLessThan else .OpULessThan)
                    else
                        (if (use_signed) .OpSGreaterThan else .OpUGreaterThan);

                    const limb_cmp = cg.allocId();
                    try cg.body.emitRaw(gpa, cmp_opcode, 4);
                    cg.body.writeOperand(Id, bool_ty_id);
                    cg.body.writeOperand(Id, limb_cmp);
                    cg.body.writeOperand(Id, cmp_l);
                    cg.body.writeOperand(Id, cmp_r);

                    const selected = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = bool_ty_id,
                        .id_result = selected,
                        .condition = limb_ne,
                        .object_1 = limb_cmp,
                        .object_2 = result,
                    });
                    result = selected;
                }
                return result;
            },
        }
    }

    fn addSub(ci: CompositeInt, other: CompositeInt, comptime is_add: bool) !CompositeInt {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const pt = cg.pt;
        const zcu = cg.zcu;
        const ip = &zcu.intern_pool;
        const comp = zcu.comp;
        const io = comp.io;

        const limb_bits = cg.bigIntBits();
        const limb_zig = try pt.intType(.unsigned, limb_bits);
        const limb_ty_id = try cg.limbTypeId();
        const carry_struct_ty: Type = .fromInterned(try ip.getTupleType(gpa, io, pt.tid, .{
            .types = &.{ limb_zig.toIntern(), limb_zig.toIntern() },
            .values = &.{ .none, .none },
        }));
        const carry_struct_ty_id = try cg.resolveType(carry_struct_ty, .direct);

        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, ci.n_limbs);
        var carry_id = try cg.constInt(cg.limbType(), @as(u64, 0));

        const opcode: Opcode = if (is_add) .OpIAddCarry else .OpISubBorrow;

        for (0..ci.n_limbs) |i| {
            const op1 = cg.allocId();
            try cg.body.emitRaw(gpa, opcode, 4);
            cg.body.writeOperand(Id, carry_struct_ty_id);
            cg.body.writeOperand(Id, op1);
            cg.body.writeOperand(Id, ci.limbs[i]);
            cg.body.writeOperand(Id, other.limbs[i]);

            const sum1 = cg.allocId();
            try cg.body.emit(gpa, .OpCompositeExtract, .{
                .id_result_type = limb_ty_id,
                .id_result = sum1,
                .composite = op1,
                .indexes = &.{0},
            });
            const carry1 = cg.allocId();
            try cg.body.emit(gpa, .OpCompositeExtract, .{
                .id_result_type = limb_ty_id,
                .id_result = carry1,
                .composite = op1,
                .indexes = &.{1},
            });

            const op2 = cg.allocId();
            try cg.body.emitRaw(gpa, opcode, 4);
            cg.body.writeOperand(Id, carry_struct_ty_id);
            cg.body.writeOperand(Id, op2);
            cg.body.writeOperand(Id, sum1);
            cg.body.writeOperand(Id, carry_id);

            result_limbs[i] = cg.allocId();
            try cg.body.emit(gpa, .OpCompositeExtract, .{
                .id_result_type = limb_ty_id,
                .id_result = result_limbs[i],
                .composite = op2,
                .indexes = &.{0},
            });
            const carry2 = cg.allocId();
            try cg.body.emit(gpa, .OpCompositeExtract, .{
                .id_result_type = limb_ty_id,
                .id_result = carry2,
                .composite = op2,
                .indexes = &.{1},
            });

            carry_id = try ci.limbBinOp(.OpBitwiseOr, carry1, carry2);
        }

        return .fromLimbs(cg, result_limbs, ci.info);
    }

    fn shl(ci: CompositeInt, shift_amt_id: Id) !CompositeInt {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const limb_bits = cg.bigIntBits();
        const limb_ty = cg.limbType();
        const limb_ty_id = try cg.limbTypeId();
        const bool_ty_id = try cg.resolveType(.bool, .direct);
        const zero_id = try cg.constInt(limb_ty, @as(u64, 0));
        const log2_bits_id = try cg.constInt(limb_ty, @as(u64, std.math.log2_int(u16, limb_bits)));
        const bits_minus_1_id = try cg.constInt(limb_ty, @as(u64, limb_bits - 1));
        const bits_id = try cg.constInt(limb_ty, @as(u64, limb_bits));

        const whole = try ci.limbBinOp(.OpShiftRightLogical, shift_amt_id, log2_bits_id);
        const frac = try ci.limbBinOp(.OpBitwiseAnd, shift_amt_id, bits_minus_1_id);
        const comp_frac = try ci.limbBinOp(.OpISub, bits_id, frac);
        const frac_is_zero = blk: {
            const r = cg.allocId();
            try cg.body.emit(gpa, .OpIEqual, .{
                .id_result_type = bool_ty_id,
                .id_result = r,
                .operand_1 = frac,
                .operand_2 = zero_id,
            });
            break :blk r;
        };

        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, ci.n_limbs);

        for (0..ci.n_limbs) |i| {
            const i_id = try cg.constInt(limb_ty, @as(u64, @intCast(i)));
            var main_val = zero_id;
            var carry_val = zero_id;

            for (0..ci.n_limbs) |j| {
                const j_id = try cg.constInt(limb_ty, @as(u64, @intCast(j)));
                const j_plus_whole = try ci.limbBinOp(.OpIAdd, j_id, whole);

                const is_main = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpIEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = r,
                        .operand_1 = j_plus_whole,
                        .operand_2 = i_id,
                    });
                    break :blk r;
                };
                const shifted = try ci.limbBinOp(.OpShiftLeftLogical, ci.limbs[j], frac);
                main_val = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = limb_ty_id,
                        .id_result = r,
                        .condition = is_main,
                        .object_1 = shifted,
                        .object_2 = main_val,
                    });
                    break :blk r;
                };

                const one_id = try cg.constInt(limb_ty, @as(u64, 1));
                const j_plus_whole_plus_1 = try ci.limbBinOp(.OpIAdd, j_plus_whole, one_id);
                const is_carry = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpIEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = r,
                        .operand_1 = j_plus_whole_plus_1,
                        .operand_2 = i_id,
                    });
                    break :blk r;
                };
                const carry_shifted = try ci.limbBinOp(.OpShiftRightLogical, ci.limbs[j], comp_frac);
                const guarded_carry = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = limb_ty_id,
                        .id_result = r,
                        .condition = frac_is_zero,
                        .object_1 = zero_id,
                        .object_2 = carry_shifted,
                    });
                    break :blk r;
                };
                carry_val = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = limb_ty_id,
                        .id_result = r,
                        .condition = is_carry,
                        .object_1 = guarded_carry,
                        .object_2 = carry_val,
                    });
                    break :blk r;
                };
            }

            result_limbs[i] = try ci.limbBinOp(.OpBitwiseOr, main_val, carry_val);
        }

        return .fromLimbs(cg, result_limbs, ci.info);
    }

    fn shr(ci: CompositeInt, shift_amt_id: Id, comptime is_arithmetic: bool) !CompositeInt {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const limb_bits = cg.bigIntBits();
        const limb_ty = cg.limbType();
        const limb_ty_id = try cg.limbTypeId();
        const bool_ty_id = try cg.resolveType(.bool, .direct);
        const zero_id = try cg.constInt(limb_ty, @as(u64, 0));
        const log2_bits_id = try cg.constInt(limb_ty, @as(u64, std.math.log2_int(u16, limb_bits)));
        const bits_minus_1_id = try cg.constInt(limb_ty, @as(u64, limb_bits - 1));
        const bits_id = try cg.constInt(limb_ty, @as(u64, limb_bits));

        const whole = try ci.limbBinOp(.OpShiftRightLogical, shift_amt_id, log2_bits_id);
        const frac = try ci.limbBinOp(.OpBitwiseAnd, shift_amt_id, bits_minus_1_id);
        const comp_frac = try ci.limbBinOp(.OpISub, bits_id, frac);
        const frac_is_zero = blk: {
            const r = cg.allocId();
            try cg.body.emit(gpa, .OpIEqual, .{
                .id_result_type = bool_ty_id,
                .id_result = r,
                .operand_1 = frac,
                .operand_2 = zero_id,
            });
            break :blk r;
        };

        const fill_id = if (is_arithmetic) blk: {
            const signed_limb_ty: Type = if (limb_bits == 64) .i64 else .i32;
            const signed_limb_ty_id = try cg.resolveType(signed_limb_ty, .direct);
            const msb_signed = cg.allocId();
            try cg.body.emit(gpa, .OpBitcast, .{
                .id_result_type = signed_limb_ty_id,
                .id_result = msb_signed,
                .operand = ci.limbs[ci.n_limbs - 1],
            });
            const shift_amt = try cg.constInt(signed_limb_ty, @as(u64, limb_bits - 1));
            const sign_ext = cg.allocId();
            try cg.body.emit(gpa, .OpShiftRightArithmetic, .{
                .id_result_type = signed_limb_ty_id,
                .id_result = sign_ext,
                .base = msb_signed,
                .shift = shift_amt,
            });
            const back = cg.allocId();
            try cg.body.emit(gpa, .OpBitcast, .{
                .id_result_type = limb_ty_id,
                .id_result = back,
                .operand = sign_ext,
            });
            break :blk back;
        } else zero_id;

        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, ci.n_limbs);

        const arith_carry_init = if (is_arithmetic) blk: {
            const shifted_fill = try ci.limbBinOp(.OpShiftLeftLogical, fill_id, comp_frac);
            const guarded = cg.allocId();
            try cg.body.emit(gpa, .OpSelect, .{
                .id_result_type = limb_ty_id,
                .id_result = guarded,
                .condition = frac_is_zero,
                .object_1 = zero_id,
                .object_2 = shifted_fill,
            });
            break :blk guarded;
        } else zero_id;

        for (0..ci.n_limbs) |i| {
            const i_id = try cg.constInt(limb_ty, @as(u64, @intCast(i)));
            var main_val = fill_id;
            var carry_val = arith_carry_init;

            for (0..ci.n_limbs) |j| {
                const j_id = try cg.constInt(limb_ty, @as(u64, @intCast(j)));
                const i_plus_whole = try ci.limbBinOp(.OpIAdd, i_id, whole);
                const is_main = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpIEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = r,
                        .operand_1 = j_id,
                        .operand_2 = i_plus_whole,
                    });
                    break :blk r;
                };
                const shifted = try ci.limbBinOp(.OpShiftRightLogical, ci.limbs[j], frac);
                main_val = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = limb_ty_id,
                        .id_result = r,
                        .condition = is_main,
                        .object_1 = shifted,
                        .object_2 = main_val,
                    });
                    break :blk r;
                };

                const one_id = try cg.constInt(limb_ty, @as(u64, 1));
                const i_plus_whole_plus_1 = try ci.limbBinOp(.OpIAdd, i_plus_whole, one_id);
                const is_carry = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpIEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = r,
                        .operand_1 = j_id,
                        .operand_2 = i_plus_whole_plus_1,
                    });
                    break :blk r;
                };
                const carry_shifted = try ci.limbBinOp(.OpShiftLeftLogical, ci.limbs[j], comp_frac);
                const guarded_carry = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = limb_ty_id,
                        .id_result = r,
                        .condition = frac_is_zero,
                        .object_1 = zero_id,
                        .object_2 = carry_shifted,
                    });
                    break :blk r;
                };
                carry_val = blk: {
                    const r = cg.allocId();
                    try cg.body.emit(gpa, .OpSelect, .{
                        .id_result_type = limb_ty_id,
                        .id_result = r,
                        .condition = is_carry,
                        .object_1 = guarded_carry,
                        .object_2 = carry_val,
                    });
                    break :blk r;
                };
            }

            result_limbs[i] = try ci.limbBinOp(.OpBitwiseOr, main_val, carry_val);
        }

        return .fromLimbs(cg, result_limbs, ci.info);
    }

    fn mul(ci: CompositeInt, other: CompositeInt, comptime wide: bool) ![]Id {
        const cg = ci.cg;
        const gpa = cg.gpa;
        const pt = cg.pt;
        const zcu = cg.zcu;
        const ip = &zcu.intern_pool;
        const comp = zcu.comp;
        const io = comp.io;
        const target = zcu.getTarget();

        const n: usize = ci.n_limbs;
        const total: usize = if (wide) 2 * n else n;
        const limb_bits = cg.bigIntBits();
        const limb_zig = try pt.intType(.unsigned, limb_bits);
        const limb_ty_id = try cg.limbTypeId();

        const pair_struct_ty: Type = .fromInterned(try ip.getTupleType(gpa, io, pt.tid, .{
            .types = &.{ limb_zig.toIntern(), limb_zig.toIntern() },
            .values = &.{ .none, .none },
        }));
        const pair_struct_ty_id = try cg.resolveType(pair_struct_ty, .direct);

        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, total);
        const zero_id = try cg.constInt(cg.limbType(), @as(u64, 0));
        for (result_limbs) |*r| r.* = zero_id;

        for (0..n) |i| {
            var carry_id = zero_id;
            for (0..n) |j| {
                const k = i + j;
                if (k >= total) break;

                var lo: Id = undefined;
                var hi: Id = undefined;
                switch (target.os.tag) {
                    .opencl => {
                        lo = cg.allocId();
                        try cg.body.emit(gpa, .OpIMul, .{
                            .id_result_type = limb_ty_id,
                            .id_result = lo,
                            .operand_1 = ci.limbs[i],
                            .operand_2 = other.limbs[j],
                        });

                        const set = try cg.importExtendedSet();
                        hi = cg.allocId();
                        try cg.body.emit(gpa, .OpExtInst, .{
                            .id_result_type = limb_ty_id,
                            .id_result = hi,
                            .set = set,
                            .instruction = .{ .inst = @backingInt(spec.OpenClOpcode.u_mul_hi) },
                            .id_ref_4 = &.{ ci.limbs[i], other.limbs[j] },
                        });
                    },
                    else => {
                        const mul_result = cg.allocId();
                        try cg.body.emit(gpa, .OpUMulExtended, .{
                            .id_result_type = pair_struct_ty_id,
                            .id_result = mul_result,
                            .operand_1 = ci.limbs[i],
                            .operand_2 = other.limbs[j],
                        });

                        lo = cg.allocId();
                        try cg.body.emit(gpa, .OpCompositeExtract, .{
                            .id_result_type = limb_ty_id,
                            .id_result = lo,
                            .composite = mul_result,
                            .indexes = &.{0},
                        });
                        hi = cg.allocId();
                        try cg.body.emit(gpa, .OpCompositeExtract, .{
                            .id_result_type = limb_ty_id,
                            .id_result = hi,
                            .composite = mul_result,
                            .indexes = &.{1},
                        });
                    },
                }

                const add1 = cg.allocId();
                try cg.body.emit(gpa, .OpIAddCarry, .{
                    .id_result_type = pair_struct_ty_id,
                    .id_result = add1,
                    .operand_1 = result_limbs[k],
                    .operand_2 = lo,
                });

                const sum1 = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = sum1,
                    .composite = add1,
                    .indexes = &.{0},
                });
                const c1 = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = c1,
                    .composite = add1,
                    .indexes = &.{1},
                });

                const add2 = cg.allocId();
                try cg.body.emit(gpa, .OpIAddCarry, .{
                    .id_result_type = pair_struct_ty_id,
                    .id_result = add2,
                    .operand_1 = sum1,
                    .operand_2 = carry_id,
                });

                result_limbs[k] = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = result_limbs[k],
                    .composite = add2,
                    .indexes = &.{0},
                });
                const c2 = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = c2,
                    .composite = add2,
                    .indexes = &.{1},
                });

                const hi_plus_c1 = try ci.limbBinOp(.OpIAdd, hi, c1);
                carry_id = try ci.limbBinOp(.OpIAdd, hi_plus_c1, c2);
            }
            if (wide and i + n < 2 * n) {
                result_limbs[i + n] = try ci.limbBinOp(.OpIAdd, result_limbs[i + n], carry_id);
            }
        }

        return result_limbs;
    }

    fn normalize(ci: CompositeInt) !CompositeInt {
        if (ci.info.bits == ci.info.backing_bits) return ci;
        const cg = ci.cg;
        const gpa = cg.gpa;
        const limb_bits = cg.bigIntBits();
        const top_bits: u16 = ci.info.bits % limb_bits;
        assert(top_bits != 0);

        const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, ci.n_limbs);
        for (0..ci.n_limbs - 1) |i| {
            result_limbs[i] = ci.limbs[i];
        }

        const top_limb = ci.limbs[ci.n_limbs - 1];
        const limb_ty = cg.limbType();
        const limb_signed_ty: Type = if (limb_bits == 64) .i64 else .i32;
        switch (ci.info.signedness) {
            .unsigned => {
                const mask_val: u64 = (@as(u64, 1) << @as(u6, @intCast(top_bits))) - 1;
                const mask_id = try cg.constInt(limb_ty, mask_val);
                result_limbs[ci.n_limbs - 1] = try ci.limbBinOp(.OpBitwiseAnd, top_limb, mask_id);
            },
            .signed => {
                const limb_ty_id = try cg.limbTypeId();
                const signed_ty_id = try cg.resolveType(limb_signed_ty, .direct);
                const shift_amt: u32 = @intCast(limb_bits - top_bits);
                const shift_id = try cg.constInt(limb_ty, shift_amt);

                const as_signed = cg.allocId();
                try cg.body.emit(gpa, .OpBitcast, .{
                    .id_result_type = signed_ty_id,
                    .id_result = as_signed,
                    .operand = top_limb,
                });
                const shifted_left = cg.allocId();
                try cg.body.emit(gpa, .OpShiftLeftLogical, .{
                    .id_result_type = signed_ty_id,
                    .id_result = shifted_left,
                    .base = as_signed,
                    .shift = shift_id,
                });
                const shifted_right = cg.allocId();
                try cg.body.emit(gpa, .OpShiftRightArithmetic, .{
                    .id_result_type = signed_ty_id,
                    .id_result = shifted_right,
                    .base = shifted_left,
                    .shift = shift_id,
                });
                const back = cg.allocId();
                try cg.body.emit(gpa, .OpBitcast, .{
                    .id_result_type = limb_ty_id,
                    .id_result = back,
                    .operand = shifted_right,
                });
                result_limbs[ci.n_limbs - 1] = back;
            },
        }

        return .fromLimbs(cg, result_limbs, ci.info);
    }
};

fn temporary(cg: *CodeGen, ty: Type, id: Id) Temporary {
    return .{
        .scalar_ty = ty.scalarType(cg.zcu),
        .shape = if (!ty.isVector(cg.zcu)) .scalar else if (cg.isSpvVector(ty))
            .{ .vector = ty.vectorLen(cg.zcu) }
        else
            .{ .unrolled = ty.vectorLen(cg.zcu) },
        .value = .{ .singleton = id },
    };
}

fn temporaryType(cg: *CodeGen, scalar_ty: Type, shape: Temporary.Shape) !Id {
    const scalar_ty_id = try cg.resolveType(scalar_ty, .direct);
    return switch (shape) {
        .scalar => scalar_ty_id,
        .vector => |n| cg.vectorType(n, scalar_ty_id),
        .unrolled => |n| cg.arrayType(try cg.constInt(.u32, n), scalar_ty_id),
    };
}

/// This function builds the conversion between two numeric types: OpFConvert, OpSConvert or
/// OpUConvert within floats or integers, and OpConvert{S,U}ToF or OpConvertFTo{S,U} across them.
fn buildConvert(cg: *CodeGen, dst_ty: Type, src: Temporary) !Temporary {
    const zcu = cg.zcu;
    const target = zcu.getTarget();

    const dst_scalar = dst_ty.scalarType(zcu);
    const src_scalar = src.scalar_ty;
    var result = src.pun(dst_scalar);
    if (dst_scalar.toIntern() == src_scalar.toIntern()) {
        return result;
    }
    const equal_width = dst_scalar.isInt(zcu) and src_scalar.isInt(zcu) and
        cg.backingIntBits(dst_scalar.intInfo(zcu).bits).@"0" ==
            cg.backingIntBits(src_scalar.intInfo(zcu).bits).@"0";
    const signedness_changes = target.os.tag != .opencl and
        dst_scalar.isInt(zcu) and src_scalar.isInt(zcu) and
        dst_scalar.isSignedInt(zcu) != src_scalar.isSignedInt(zcu) and
        !cg.backingIntBits(dst_scalar.intInfo(zcu).bits).@"1";
    if (equal_width and !signedness_changes) {
        return result;
    }

    const ops = result.instructionCount();
    const results = cg.allocIds(ops);

    const result_ty_id = try cg.temporaryType(result.scalar_ty, if (result.shape == .unrolled) .scalar else result.shape);
    var op_result_ty_id = result_ty_id;
    if (!equal_width and signedness_changes) {
        op_result_ty_id = try cg.intType(
            src_scalar.intInfo(zcu).signedness,
            dst_scalar.intInfo(zcu).bits,
        );
        if (result.shape == .vector) {
            op_result_ty_id = try cg.vectorType(result.shape.vector, op_result_ty_id);
        }
    }

    const opcode: Opcode = blk: {
        if (dst_scalar.isAnyFloat()) {
            if (src_scalar.isAnyFloat()) break :blk .OpFConvert;
            if (src_scalar.isSignedInt(zcu)) break :blk .OpConvertSToF;
            break :blk .OpConvertUToF;
        }
        if (src_scalar.isAnyFloat()) {
            if (dst_scalar.isSignedInt(zcu)) break :blk .OpConvertFToS;
            break :blk .OpConvertFToU;
        }
        if (equal_width) break :blk .OpBitcast;
        if (src_scalar.isSignedInt(zcu)) break :blk .OpSConvert;
        break :blk .OpUConvert;
    };

    const op_src = try src.transform(cg, result.shape);

    for (0..ops) |i| {
        const value_id = if (op_result_ty_id == result_ty_id) results.at(i) else cg.allocId();
        try cg.body.emitRaw(cg.gpa, opcode, 3);
        cg.body.writeOperand(Id, op_result_ty_id);
        cg.body.writeOperand(Id, value_id);
        cg.body.writeOperand(Id, op_src.at(i));
        if (op_result_ty_id != result_ty_id) {
            try cg.body.emit(cg.gpa, .OpBitcast, .{
                .id_result_type = result_ty_id,
                .id_result = results.at(i),
                .operand = value_id,
            });
        }
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return result;
}

fn buildSelect(cg: *CodeGen, condition: Temporary, lhs: Temporary, rhs: Temporary) !Temporary {
    const zcu = cg.zcu;

    var result = lhs;
    if (result.shape == .scalar) result.shape = rhs.shape;
    if (result.shape == .scalar) result.shape = condition.shape;
    const ops = result.instructionCount();
    const results = cg.allocIds(ops);

    const op_result_ty_id = try cg.temporaryType(result.scalar_ty, if (result.shape == .unrolled) .scalar else result.shape);

    assert(condition.scalar_ty.zigTypeTag(zcu) == .bool);

    const cond = try condition.transform(cg, result.shape);
    const object_1 = try lhs.transform(cg, result.shape);
    const object_2 = try rhs.transform(cg, result.shape);

    for (0..ops) |i| {
        try cg.body.emit(cg.gpa, .OpSelect, .{
            .id_result_type = op_result_ty_id,
            .id_result = results.at(i),
            .condition = cond.at(i),
            .object_1 = object_1.at(i),
            .object_2 = object_2.at(i),
        });
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return result;
}

fn buildCmp(cg: *CodeGen, opcode: Opcode, lhs: Temporary, rhs: Temporary) !Temporary {
    var result = lhs.pun(.bool);
    if (result.shape == .scalar) result.shape = rhs.shape;
    const ops = result.instructionCount();
    const results = cg.allocIds(ops);

    const op_result_ty_id = try cg.temporaryType(result.scalar_ty, if (result.shape == .unrolled) .scalar else result.shape);

    const op_lhs = try lhs.transform(cg, result.shape);
    const op_rhs = try rhs.transform(cg, result.shape);

    for (0..ops) |i| {
        try cg.body.emitRaw(cg.gpa, opcode, 4);
        cg.body.writeOperand(Id, op_result_ty_id);
        cg.body.writeOperand(Id, results.at(i));
        cg.body.writeOperand(Id, op_lhs.at(i));
        cg.body.writeOperand(Id, op_rhs.at(i));
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return result;
}

const UnaryOp = enum {
    l_not,
    bit_not,
    i_neg,
    f_neg,
    i_abs,
    f_abs,
    clz,
    ctz,
    floor,
    ceil,
    trunc,
    round,
    sqrt,
    sin,
    cos,
    tan,
    exp,
    exp2,
    log,
    log2,
    log10,

    pub fn extInstOpcode(op: UnaryOp, target: *const std.Target) ?u32 {
        return switch (target.os.tag) {
            .opencl => @backingInt(@as(spec.OpenClOpcode, switch (op) {
                .i_abs => .s_abs,
                .f_abs => .fabs,
                .clz => .clz,
                .ctz => .ctz,
                .floor => .floor,
                .ceil => .ceil,
                .trunc => .trunc,
                .round => .round,
                .sqrt => .sqrt,
                .sin => .sin,
                .cos => .cos,
                .tan => .tan,
                .exp => .exp,
                .exp2 => .exp2,
                .log => .log,
                .log2 => .log2,
                .log10 => .log10,
                else => return null,
            })),
            // Note: We'll need to check these for floating point accuracy
            // Vulkan does not put tight requirements on these, for correction
            // we might want to emulate them at some point.
            .vulkan, .opengl => @backingInt(@as(spec.GlslOpcode, switch (op) {
                .i_abs => .SAbs,
                .f_abs => .FAbs,
                .floor => .Floor,
                .ceil => .Ceil,
                .trunc => .Trunc,
                .round => .Round,
                .sin => .Sin,
                .cos => .Cos,
                .tan => .Tan,
                .sqrt => .Sqrt,
                .exp => .Exp,
                .exp2 => .Exp2,
                .log => .Log,
                .log2 => .Log2,
                else => return null,
            })),
            else => unreachable,
        };
    }
};

fn buildUnary(cg: *CodeGen, op: UnaryOp, operand: Temporary) !Temporary {
    const target = cg.zcu.getTarget();
    var result = operand;
    const ops = result.instructionCount();
    const results = cg.allocIds(ops);
    const op_result_ty_id = try cg.temporaryType(result.scalar_ty, if (result.shape == .unrolled) .scalar else result.shape);
    const op_operand = try operand.transform(cg, result.shape);

    if (op.extInstOpcode(target)) |opcode| {
        const set = try cg.importExtendedSet();
        for (0..ops) |i| {
            try cg.body.emit(cg.gpa, .OpExtInst, .{
                .id_result_type = op_result_ty_id,
                .id_result = results.at(i),
                .set = set,
                .instruction = .{ .inst = opcode },
                .id_ref_4 = &.{op_operand.at(i)},
            });
        }
    } else {
        const opcode: Opcode = switch (op) {
            .l_not => .OpLogicalNot,
            .bit_not => .OpNot,
            .i_neg => .OpSNegate,
            .f_neg => .OpFNegate,
            else => return cg.todo(
                "implement unary operation '{s}' for {s} os",
                .{ @tagName(op), @tagName(target.os.tag) },
            ),
        };
        for (0..ops) |i| {
            try cg.body.emitRaw(cg.gpa, opcode, 3);
            cg.body.writeOperand(Id, op_result_ty_id);
            cg.body.writeOperand(Id, results.at(i));
            cg.body.writeOperand(Id, op_operand.at(i));
        }
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return result;
}

fn buildBinary(cg: *CodeGen, opcode: Opcode, lhs: Temporary, rhs: Temporary) !Temporary {
    var result = lhs;
    if (result.shape == .scalar) result.shape = rhs.shape;
    const ops = result.instructionCount();
    const results = cg.allocIds(ops);

    const op_result_ty_id = try cg.temporaryType(result.scalar_ty, if (result.shape == .unrolled) .scalar else result.shape);

    const op_lhs = try lhs.transform(cg, result.shape);
    const op_rhs = try rhs.transform(cg, result.shape);

    for (0..ops) |i| {
        try cg.body.emitRaw(cg.gpa, opcode, 4);
        cg.body.writeOperand(Id, op_result_ty_id);
        cg.body.writeOperand(Id, results.at(i));
        cg.body.writeOperand(Id, op_lhs.at(i));
        cg.body.writeOperand(Id, op_rhs.at(i));
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return result;
}

/// This function builds an extended multiplication, either OpSMulExtended or OpUMulExtended on Vulkan,
/// or OpIMul and s_mul_hi or u_mul_hi on OpenCL.
fn buildWideMul(
    cg: *CodeGen,
    signedness: std.lang.Signedness,
    lhs: Temporary,
    rhs: Temporary,
) !struct { Temporary, Temporary } {
    const gpa = cg.gpa;
    const target = cg.zcu.getTarget();

    var result = lhs;
    const ops = result.instructionCount();
    const arith_op_ty_id = try cg.temporaryType(
        result.scalar_ty,
        if (result.shape == .unrolled) .scalar else result.shape,
    );
    const lhs_op = try lhs.transform(cg, result.shape);
    const rhs_op = try rhs.transform(cg, result.shape);
    const value_results = cg.allocIds(ops);
    const overflow_results = cg.allocIds(ops);

    switch (target.os.tag) {
        .opencl => {
            // Currently, SPIRV-LLVM-Translator based backends cannot deal with OpSMulExtended and
            // OpUMulExtended. For these we will use the OpenCL s_mul_hi to compute the high-order bits
            // instead.
            const set = try cg.importExtendedSet();
            const overflow_inst: spec.OpenClOpcode = switch (signedness) {
                .signed => .s_mul_hi,
                .unsigned => .u_mul_hi,
            };

            for (0..ops) |i| {
                try cg.body.emit(gpa, .OpIMul, .{
                    .id_result_type = arith_op_ty_id,
                    .id_result = value_results.at(i),
                    .operand_1 = lhs_op.at(i),
                    .operand_2 = rhs_op.at(i),
                });

                try cg.body.emit(gpa, .OpExtInst, .{
                    .id_result_type = arith_op_ty_id,
                    .id_result = overflow_results.at(i),
                    .set = set,
                    .instruction = .{ .inst = @backingInt(overflow_inst) },
                    .id_ref_4 = &.{ lhs_op.at(i), rhs_op.at(i) },
                });
            }
        },
        .vulkan, .opengl => {
            // Operations return a struct{T, T}
            // where T is maybe vectorized.
            const op_result_ty_id = try cg.structType(
                &.{ arith_op_ty_id, arith_op_ty_id },
                null,
                .none,
            );

            const opcode: Opcode = switch (signedness) {
                .signed => .OpSMulExtended,
                .unsigned => .OpUMulExtended,
            };

            for (0..ops) |i| {
                const op_result = cg.allocId();

                try cg.body.emitRaw(gpa, opcode, 4);
                cg.body.writeOperand(Id, op_result_ty_id);
                cg.body.writeOperand(Id, op_result);
                cg.body.writeOperand(Id, lhs_op.at(i));
                cg.body.writeOperand(Id, rhs_op.at(i));

                // The above operation returns a struct. We might want to expand
                // Temporary to deal with the fact that these are structs eventually,
                // but for now, take the struct apart and return two separate vectors.

                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = arith_op_ty_id,
                    .id_result = value_results.at(i),
                    .composite = op_result,
                    .indexes = &.{0},
                });

                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = arith_op_ty_id,
                    .id_result = overflow_results.at(i),
                    .composite = op_result,
                    .indexes = &.{1},
                });
            }
        },
        else => unreachable,
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = value_results.at(0) },
        .unrolled => .{ .exploded_vector = value_results },
    };
    var overflow = result;
    overflow.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = overflow_results.at(0) },
        .unrolled => .{ .exploded_vector = overflow_results },
    };
    return .{ result, overflow };
}

/// The SPIR-V backend is not yet advanced enough to support the std testing infrastructure.
fn intFromBool(cg: *CodeGen, value: Temporary, result_ty: Type) !Temporary {
    const zero_id = try cg.constInt(result_ty, 0);
    const one_id = try cg.constInt(result_ty, 1);

    return try cg.buildSelect(
        value,
        cg.temporary(result_ty, one_id),
        cg.temporary(result_ty, zero_id),
    );
}

/// Convert representation from indirect (in memory) to direct (in 'register')
/// This converts the argument type from resolveType(ty, .indirect) to resolveType(ty, .direct).
fn convertToDirect(cg: *CodeGen, ty: Type, operand_id: Id) !Id {
    const zcu = cg.zcu;
    switch (ty.scalarType(zcu).zigTypeTag(zcu)) {
        .bool => {
            const false_id = try cg.constBool(false, .indirect);
            var operand = cg.temporary(ty, operand_id);
            operand.scalar_ty = .u1;

            const result = try cg.buildCmp(
                .OpINotEqual,
                operand,
                Temporary.init(.u1, false_id),
            );
            return try result.materialize(cg);
        },
        else => return operand_id,
    }
}

/// Convert representation from direct (in 'register) to direct (in memory)
/// This converts the argument type from resolveType(ty, .direct) to resolveType(ty, .indirect).
fn convertToIndirect(cg: *CodeGen, ty: Type, operand_id: Id) !Id {
    const zcu = cg.zcu;
    switch (ty.scalarType(zcu).zigTypeTag(zcu)) {
        .bool => {
            const result = try cg.intFromBool(cg.temporary(ty, operand_id), .u1);
            return try result.materialize(cg);
        },
        else => return operand_id,
    }
}

fn extractField(cg: *CodeGen, result_ty: Type, object: Id, field: u32) !Id {
    const result_ty_id = try cg.resolveType(result_ty, .indirect);
    const result_id = cg.allocId();
    const indexes = [_]u32{field};
    try cg.body.emit(cg.gpa, .OpCompositeExtract, .{
        .id_result_type = result_ty_id,
        .id_result = result_id,
        .composite = object,
        .indexes = &indexes,
    });
    // Convert bools; direct structs have their field types as indirect values.
    return try cg.convertToDirect(result_ty, result_id);
}

fn extractVectorComponent(cg: *CodeGen, result_ty: Type, vector_id: Id, field: u32) !Id {
    const result_ty_id = try cg.resolveType(result_ty, .direct);
    const result_id = cg.allocId();
    const indexes = [_]u32{field};
    try cg.body.emit(cg.gpa, .OpCompositeExtract, .{
        .id_result_type = result_ty_id,
        .id_result = result_id,
        .composite = vector_id,
        .indexes = &indexes,
    });
    // Vector components are already stored in direct representation.
    return result_id;
}

const MemoryOptions = struct {
    is_volatile: bool = false,
    ptr_address_space: std.lang.AddressSpace = .generic,
};

/// Returns true if a pointee at address space must use the
/// layout-decorated variant rather than the bare type.
fn needsLayout(cg: *CodeGen, as: std.lang.AddressSpace, pointee_ty: Type) bool {
    const target = cg.zcu.getTarget();
    if (target.os.tag != .vulkan and target.os.tag != .opengl) return false;
    return switch (as) {
        .uniform,
        .push_constant,
        .storage_buffer,
        .physical_storage_buffer,
        => switch (pointee_ty.zigTypeTag(cg.zcu)) {
            .@"struct", .@"union", .array => true,
            .spirv => pointee_ty.isSpirvRuntimeArray(cg.zcu),
            else => false,
        },
        else => false,
    };
}

fn pointeeType(cg: *CodeGen, as: std.lang.AddressSpace, ty: Type, is_block_root: bool) !Id {
    return if (cg.needsLayout(as, ty))
        cg.layoutType(ty, is_block_root)
    else
        cg.resolveType(ty, if (as == .input and ty.toIntern() == .bool_type) .direct else .indirect);
}

fn convertLayout(cg: *CodeGen, dst_ty_id: Id, src_id: Id, src_ty_id: Id) !Id {
    if (dst_ty_id == src_ty_id) return src_id;
    const id = cg.allocId();
    try cg.body.emit(cg.gpa, .OpCopyLogical, .{
        .id_result_type = dst_ty_id,
        .id_result = id,
        .operand = src_id,
    });
    return id;
}

fn load(cg: *CodeGen, value_ty: Type, ptr_id: Id, options: MemoryOptions) !Id {
    const zcu = cg.zcu;
    const alignment: u32 = @intCast(value_ty.abiAlignment(zcu).toByteUnits().?);
    const repr: Repr = repr: {
        if (options.ptr_address_space == .input and value_ty.toIntern() == .bool_type) break :repr .direct;
        break :repr .indirect;
    };
    const bare_ty_id = try cg.resolveType(value_ty, repr);
    const load_ty_id = if (cg.needsLayout(options.ptr_address_space, value_ty))
        try cg.layoutType(value_ty, cg.block_var_ids.contains(ptr_id))
    else
        bare_ty_id;

    const loaded_id = cg.allocId();
    try cg.body.emit(cg.gpa, .OpLoad, .{
        .id_result_type = load_ty_id,
        .id_result = loaded_id,
        .pointer = ptr_id,
        .memory_access = .{
            .@"volatile" = options.is_volatile,
            .aligned = .{ .literal_integer = alignment },
        },
    });
    if (repr == .direct) return loaded_id;

    const result_id = try cg.convertLayout(bare_ty_id, loaded_id, load_ty_id);
    return try cg.convertToDirect(value_ty, result_id);
}

fn store(cg: *CodeGen, value_ty: Type, ptr_id: Id, value_id: Id, options: MemoryOptions) !void {
    const zcu = cg.zcu;
    const alignment: u32 = @intCast(value_ty.abiAlignment(zcu).toByteUnits().?);
    const bare_value_id = try cg.convertToIndirect(value_ty, value_id);
    const bare_ty_id = try cg.resolveType(value_ty, .indirect);
    const store_ty_id = if (cg.needsLayout(options.ptr_address_space, value_ty))
        try cg.layoutType(value_ty, cg.block_var_ids.contains(ptr_id))
    else
        bare_ty_id;
    const object_id = try cg.convertLayout(store_ty_id, bare_value_id, bare_ty_id);
    try cg.body.emit(cg.gpa, .OpStore, .{
        .pointer = ptr_id,
        .object = object_id,
        .memory_access = .{
            .@"volatile" = options.is_volatile,
            .aligned = .{ .literal_integer = alignment },
        },
    });
}

fn genInst(cg: *CodeGen, inst: Air.Inst.Index) Error!void {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    if (cg.liveness.isUnused(inst) and !cg.air.mustLower(inst, ip))
        return;

    const air_tags = cg.air.instructions.items(.tag);
    const maybe_result_id: ?Id = switch (air_tags[@backingInt(inst)]) {
        .arg => cg.airArg(),
        .add, .add_optimized, .add_wrap => try cg.airArithOp(inst, .OpFAdd, .OpIAdd, .OpIAdd),
        .sub, .sub_optimized, .sub_wrap => try cg.airArithOp(inst, .OpFSub, .OpISub, .OpISub),
        .mul, .mul_optimized, .mul_wrap => try cg.airArithOp(inst, .OpFMul, .OpIMul, .OpIMul),
        .div_float, .div_float_optimized => try cg.airArithOp(inst, .OpFDiv, .OpSDiv, .OpUDiv),
        .div_trunc, .div_trunc_optimized => try cg.airDivTrunc(inst),
        .div_floor, .div_floor_optimized => try cg.airDivFloor(inst),
        .rem, .rem_optimized => try cg.airArithOp(inst, .OpFRem, .OpSRem, .OpUMod),
        .mod, .mod_optimized => try cg.airArithOp(inst, .OpFMod, .OpSMod, .OpUMod),
        .ptr_add => try cg.airPtrAdd(inst),
        .ptr_sub => try cg.airPtrSub(inst),
        .max => try cg.airMinMax(inst, .max),
        .min => try cg.airMinMax(inst, .min),
        .add_with_overflow => try cg.airAddSubOverflow(inst, .OpIAdd, .OpULessThan, .OpSLessThan),
        .sub_with_overflow => try cg.airAddSubOverflow(inst, .OpISub, .OpUGreaterThan, .OpSGreaterThan),
        .mul_with_overflow => try cg.airMulOverflow(inst),
        .shl_with_overflow => try cg.airShlOverflow(inst),
        .alloc => try cg.airAlloc(inst),
        .ret_ptr => try cg.airAlloc(inst),
        .assembly => try cg.airAssembly(inst),
        .bit_and => try cg.airBitwiseOp(inst, .bit_and),
        .bit_or => try cg.airBitwiseOp(inst, .bit_or),
        .shr, .shr_exact => try cg.airShift(inst, .OpShiftRightLogical, .OpShiftRightArithmetic),
        .shl, .shl_exact => try cg.airShift(inst, .OpShiftLeftLogical, .OpShiftLeftLogical),
        .xor => try cg.airBitwiseOp(inst, .xor),
        .not => try cg.airNot(inst),
        .bit_cast => try cg.airBitCast(inst),
        .ptr_cast => try cg.airBitCast(inst),
        .ptr_from_int => try cg.airBitCast(inst),
        .int_from_ptr => try cg.airBitCast(inst),
        .error_cast => try cg.airBitCast(inst),
        .error_from_int => try cg.airBitCast(inst),
        .int_from_error => try cg.airBitCast(inst),
        .union_from_enum => try cg.airBitCast(inst),
        .block => try cg.airBlock(inst),
        .loop => return cg.airLoop(inst),
        // For now just ignore this instruction. This effectively falls back on the old implementation,
        // this doesn't change anything for us.
        .repeat => return,
        .br => return cg.airBr(inst),
        .trap, .unreach => return cg.airUnreach(),
        .breakpoint => return,
        .call => try cg.airCall(inst, .auto),
        .call_always_tail => try cg.airCall(inst, .always_tail),
        .call_never_tail => try cg.airCall(inst, .never_tail),
        .call_never_inline => try cg.airCall(inst, .never_inline),
        .clz => try cg.airClzCtz(inst, .clz),
        .ctz => try cg.airClzCtz(inst, .ctz),
        .sqrt => try cg.airUnOpSimple(inst, .sqrt),
        .sin => try cg.airUnOpSimple(inst, .sin),
        .cos => try cg.airUnOpSimple(inst, .cos),
        .tan => try cg.airUnOpSimple(inst, .tan),
        .exp => try cg.airUnOpSimple(inst, .exp),
        .exp2 => try cg.airUnOpSimple(inst, .exp2),
        .log => try cg.airUnOpSimple(inst, .log),
        .log2 => try cg.airUnOpSimple(inst, .log2),
        .log10 => try cg.airUnOpSimple(inst, .log10),
        .abs => try cg.airAbs(inst),
        .floor => try cg.airUnOpSimple(inst, .floor),
        .ceil => try cg.airUnOpSimple(inst, .ceil),
        .round => try cg.airUnOpSimple(inst, .round),
        .trunc_float => try cg.airUnOpSimple(inst, .trunc),
        .neg, .neg_optimized => try cg.airUnOpSimple(inst, .f_neg),
        .cmp_lt => try cg.airCmp(inst, .lt),
        .cmp_lte => try cg.airCmp(inst, .lte),
        .cmp_eq => try cg.airCmp(inst, .eq),
        .cmp_gte => try cg.airCmp(inst, .gte),
        .cmp_gt => try cg.airCmp(inst, .gt),
        .cmp_neq => try cg.airCmp(inst, .neq),
        .cmp_vector => try cg.airVectorCmp(inst),
        .cond_br => return cg.airCondBr(inst),
        .switch_br => return cg.airSwitchBr(inst),
        .loop_switch_br => return cg.airLoopSwitchBr(inst),
        .switch_dispatch => return cg.airSwitchDispatch(inst),
        .@"try" => try cg.airTry(inst),
        .dbg_stmt => return cg.airDbgStmt(inst),
        .dbg_empty_stmt => return,
        .dbg_inline_block => try cg.airDbgInlineBlock(inst),
        .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => return cg.airDbgVar(inst),
        .is_null => try cg.airIsNull(inst, false, .is_null),
        .is_non_null => try cg.airIsNull(inst, false, .is_non_null),
        .is_null_ptr => try cg.airIsNull(inst, true, .is_null),
        .is_non_null_ptr => try cg.airIsNull(inst, true, .is_non_null),
        .is_err => try cg.airIsErr(inst, .is_err),
        .is_non_err => try cg.airIsErr(inst, .is_non_err),
        .load => try cg.airLoad(inst),
        .ret => return cg.airRet(inst),
        .ret_safe => return cg.airRet(inst), // TODO
        .ret_load => return cg.airRetLoad(inst),
        .store, .store_safe => return cg.airStore(inst),
        .fptrunc, .fpext => try cg.airFloatCast(inst),
        .int_cast, .trunc => try cg.airIntCast(inst),
        .optional_payload => try cg.airUnwrapOptional(inst),
        .optional_payload_ptr => try cg.airUnwrapOptionalPtr(inst),
        .optional_payload_ptr_set => try cg.airSetOptionalPtr(inst),
        .wrap_optional => try cg.airWrapOptional(inst),
        .unwrap_errunion_payload => try cg.airErrUnionPayload(inst),
        .unwrap_errunion_err => try cg.airErrUnionErr(inst),
        .wrap_errunion_payload => try cg.airWrapErrUnionPayload(inst),
        .wrap_errunion_err => try cg.airWrapErrUnionErr(inst),
        .struct_field_ptr => try cg.airStructFieldPtr(inst),
        .struct_field_ptr_index_0 => try cg.airStructFieldPtrIndex(inst, 0),
        .struct_field_ptr_index_1 => try cg.airStructFieldPtrIndex(inst, 1),
        .struct_field_ptr_index_2 => try cg.airStructFieldPtrIndex(inst, 2),
        .struct_field_ptr_index_3 => try cg.airStructFieldPtrIndex(inst, 3),
        .agg_field_val => try cg.airAggFieldVal(inst),
        .set_union_tag => return cg.airSetUnionTag(inst),
        .get_union_tag => try cg.airGetUnionTag(inst),
        .slice => try cg.airSlice(inst),
        .slice_len => try cg.airSliceField(inst, 1),
        .slice_ptr => try cg.airSliceField(inst, 0),
        .ptr_slice_len_ptr => try cg.airStructFieldPtrIndex(inst, 1),
        .ptr_slice_ptr_ptr => try cg.airStructFieldPtrIndex(inst, 0),
        .array_elem_val => try cg.airArrayElemVal(inst),
        .slice_elem_val => try cg.airSliceElemVal(inst),
        .slice_elem_ptr => try cg.airSliceElemPtr(inst),
        .ptr_elem_val => try cg.airPtrElemVal(inst),
        .ptr_elem_ptr => try cg.airPtrElemPtr(inst),
        .array_to_slice => try cg.airArrayToSlice(inst),
        .array_to_vector => unreachable, // legalize .expand_array_to_vector
        .int_from_float => try cg.airIntFromFloat(inst),
        .float_from_int => try cg.airFloatFromInt(inst),
        .reduce, .reduce_optimized => try cg.airReduce(inst),
        .splat => try cg.airSplat(inst),
        .shuffle_one => try cg.airShuffleOne(inst),
        .shuffle_two => try cg.airShuffleTwo(inst),
        .select => try cg.airSelect(inst),
        .memcpy => return cg.airMemcpy(inst),
        .memmove => return cg.airMemmove(inst),
        .aggregate_init => try cg.airAggregateInit(inst),
        .union_init => try cg.airUnionInit(inst),
        .mul_add => try cg.airMulAdd(inst),
        .field_parent_ptr => try cg.airFieldParentPtr(inst),
        .runtime_nav_ptr => try cg.airRuntimeNavPtr(inst),
        .spirv_runtime_array_len => try cg.airSpirvRuntimeArrayLen(inst),
        .work_item_id => try cg.airWorkItemId(inst),
        .work_group_size => try cg.airWorkGroupSize(inst),
        .work_group_id => try cg.airWorkGroupId(inst),
        else => |tag| return cg.todo("implement AIR tag {s}", .{@tagName(tag)}),
    };

    const result_id = maybe_result_id orelse return;
    try cg.inst_results.putNoClobber(gpa, inst, result_id);
}

fn airBinOpSimple(cg: *CodeGen, inst: Air.Inst.Index, op: Opcode) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));

    const result = try cg.buildBinary(op, lhs, rhs);
    return try result.materialize(cg);
}

const BitwiseOp = enum { bit_and, bit_or, xor };

fn airArg(cg: *CodeGen) Id {
    defer cg.next_arg_index += 1;
    return cg.args.items(.id)[cg.next_arg_index];
}

fn airArithOp(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    comptime fop: Opcode,
    comptime sop: Opcode,
    comptime uop: Opcode,
) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);
    const result: Temporary = tmp: switch (info.class) {
        .composite_integer => {
            const lhs_id = try lhs.materialize(cg);
            const rhs_id = try rhs.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci_lhs = try CompositeInt.init(cg, lhs_id, info);
            const ci_rhs = try CompositeInt.init(cg, rhs_id, info);
            const ci_result = switch (uop) {
                .OpIAdd => try ci_lhs.addSub(ci_rhs, true),
                .OpISub => try ci_lhs.addSub(ci_rhs, false),
                .OpIMul => CompositeInt.fromLimbs(cg, try ci_lhs.mul(ci_rhs, false), info),
                else => return cg.todo("arith op for composite integers", .{}),
            };
            const normalized = try ci_result.normalize();
            break :tmp .init(lhs.scalar_ty, try normalized.materialize(lhs.scalar_ty));
        },
        .integer, .strange_integer => {
            const raw = switch (info.signedness) {
                .signed => try cg.buildBinary(sop, lhs, rhs),
                .unsigned => try cg.buildBinary(uop, lhs, rhs),
            };
            break :tmp try cg.normalize(raw, info);
        },
        .float => try cg.buildBinary(fop, lhs, rhs),
        .bool => unreachable,
    };
    return try result.materialize(cg);
}

const MinMax = enum {
    min,
    max,

    pub fn extInstOpcode(
        op: MinMax,
        target: *const std.Target,
        info: ArithmeticTypeInfo,
    ) u32 {
        return switch (target.os.tag) {
            .opencl => @backingInt(@as(spec.OpenClOpcode, switch (info.class) {
                .float => switch (op) {
                    .min => .fmin,
                    .max => .fmax,
                },
                .integer, .strange_integer, .composite_integer => switch (info.signedness) {
                    .signed => switch (op) {
                        .min => .s_min,
                        .max => .s_max,
                    },
                    .unsigned => switch (op) {
                        .min => .u_min,
                        .max => .u_max,
                    },
                },
                .bool => unreachable,
            })),
            .vulkan, .opengl => @backingInt(@as(spec.GlslOpcode, switch (info.class) {
                .float => switch (op) {
                    .min => .FMin,
                    .max => .FMax,
                },
                .integer, .strange_integer, .composite_integer => switch (info.signedness) {
                    .signed => switch (op) {
                        .min => .SMin,
                        .max => .SMax,
                    },
                    .unsigned => switch (op) {
                        .min => .UMin,
                        .max => .UMax,
                    },
                },
                .bool => unreachable,
            })),
            else => unreachable,
        };
    }
};

fn airDivTrunc(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);
    switch (info.class) {
        .composite_integer => return cg.todo("div_trunc for composite integers", .{}),
        .integer, .strange_integer => switch (info.signedness) {
            .unsigned => {
                const result = try cg.buildBinary(.OpUDiv, lhs, rhs);
                return try result.materialize(cg);
            },
            .signed => {
                const result = try cg.buildBinary(.OpSDiv, lhs, rhs);
                return try result.materialize(cg);
            },
        },
        .float => {
            const div = try cg.buildBinary(.OpFDiv, lhs, rhs);
            const result = try cg.buildUnary(.trunc, div);
            return try result.materialize(cg);
        },
        .bool => unreachable,
    }
}

fn minMax(cg: *CodeGen, lhs: Temporary, rhs: Temporary, op: MinMax) !Temporary {
    const zcu = cg.zcu;
    const target = zcu.getTarget();
    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);

    var result = lhs;
    if (result.shape == .scalar) result.shape = rhs.shape;
    const ops = result.instructionCount();
    const results = cg.allocIds(ops);

    const op_result_ty_id = try cg.temporaryType(
        result.scalar_ty,
        if (result.shape == .unrolled) .scalar else result.shape,
    );
    const op_lhs = try lhs.transform(cg, result.shape);
    const op_rhs = try rhs.transform(cg, result.shape);

    const set = try cg.importExtendedSet();
    const opcode = op.extInstOpcode(target, info);
    for (0..ops) |i| {
        try cg.body.emit(cg.gpa, .OpExtInst, .{
            .id_result_type = op_result_ty_id,
            .id_result = results.at(i),
            .set = set,
            .instruction = .{ .inst = opcode },
            .id_ref_4 = &.{ op_lhs.at(i), op_rhs.at(i) },
        });
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return result;
}

/// This function normalizes values to a canonical representation
/// after some arithmetic operation. This mostly consists of wrapping
/// behavior for strange integers:
/// - Unsigned integers are bitwise masked with a mask that only passes
///   the valid bits through.
/// - Signed integers are also sign extended if they are negative.
/// All other values are returned unmodified (this makes strange integer
/// wrapping easier to use in generic operations).
fn normalize(cg: *CodeGen, value: Temporary, info: ArithmeticTypeInfo) !Temporary {
    const zcu = cg.zcu;
    const ty = value.scalar_ty;
    switch (info.class) {
        .integer, .bool, .float => return value,
        .composite_integer => {
            if (info.bits == info.backing_bits) return value;
            const val_id = try value.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci = try CompositeInt.init(cg, val_id, info);
            const normalized = try ci.normalize();
            return .init(ty, try normalized.materialize(ty));
        },
        .strange_integer => switch (info.signedness) {
            .unsigned => {
                const mask_value = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - info.bits));
                const mask_id = try cg.constInt(ty.scalarType(zcu), mask_value);
                return try cg.buildBinary(.OpBitwiseAnd, value, Temporary.init(ty.scalarType(zcu), mask_id));
            },
            .signed => {
                // Shift left and right so that we can copy the sight bit that way.
                const shift_amt_id = try cg.constInt(ty.scalarType(zcu), info.backing_bits - info.bits);
                const shift_amt: Temporary = .init(ty.scalarType(zcu), shift_amt_id);
                const left = try cg.buildBinary(.OpShiftLeftLogical, value, shift_amt);
                return try cg.buildBinary(.OpShiftRightArithmetic, left, shift_amt);
            },
        },
    }
}

fn airDivFloor(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);
    switch (info.class) {
        .composite_integer => return cg.todo("div_floor for composite integers", .{}),
        .integer, .strange_integer => {
            switch (info.signedness) {
                .unsigned => {
                    const result = try cg.buildBinary(.OpUDiv, lhs, rhs);
                    return try result.materialize(cg);
                },
                .signed => {},
            }

            // For signed integers:
            //   (a / b) - (a % b != 0 && a < 0 != b < 0);
            // There shouldn't be any overflow issues.

            const div = try cg.buildBinary(.OpSDiv, lhs, rhs);
            const rem = try cg.buildBinary(.OpSRem, lhs, rhs);
            const zero: Temporary = .init(lhs.scalar_ty, try cg.constInt(lhs.scalar_ty, 0));
            const rem_non_zero = try cg.buildCmp(.OpINotEqual, rem, zero);
            const lhs_rhs_xor = try cg.buildBinary(.OpBitwiseXor, lhs, rhs);
            const signs_differ = try cg.buildCmp(.OpSLessThan, lhs_rhs_xor, zero);
            const adjust = try cg.buildBinary(.OpLogicalAnd, rem_non_zero, signs_differ);
            const result = try cg.buildBinary(.OpISub, div, try cg.intFromBool(adjust, div.scalar_ty));
            return try result.materialize(cg);
        },
        .float => {
            const div = try cg.buildBinary(.OpFDiv, lhs, rhs);
            const result = try cg.buildUnary(.floor, div);
            return try result.materialize(cg);
        },
        .bool => unreachable,
    }
}

fn airPtrAdd(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr_id = try cg.resolve(bin_op.lhs);
    const offset_id = try cg.resolve(bin_op.rhs);
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const result_ty = cg.typeOfIndex(inst);

    return try cg.ptrAdd(result_ty, ptr_ty, ptr_id, offset_id);
}

fn airPtrSub(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr_id = try cg.resolve(bin_op.lhs);
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const offset_id = try cg.resolve(bin_op.rhs);
    const offset_ty = cg.typeOf(bin_op.rhs);
    const offset_ty_id = try cg.resolveType(offset_ty, .direct);
    const result_ty = cg.typeOfIndex(inst);

    const negative_offset_id = cg.allocId();
    try cg.body.emit(cg.gpa, .OpSNegate, .{
        .id_result_type = offset_ty_id,
        .id_result = negative_offset_id,
        .operand = offset_id,
    });
    return try cg.ptrAdd(result_ty, ptr_ty, ptr_id, negative_offset_id);
}

fn airMinMax(cg: *CodeGen, inst: Air.Inst.Index, op: MinMax) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const result = try cg.minMax(lhs, rhs, op);
    return try result.materialize(cg);
}

fn airAddSubOverflow(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    comptime add: Opcode,
    u_opcode: Opcode,
    s_opcode: Opcode,
) !?Id {
    // Note: OpIAddCarry and OpISubBorrow are not really useful here: For unsigned numbers,
    // there is in both cases only one extra operation required. For signed operations,
    // the overflow bit is set then going from 0x80.. to 0x00.., but this doesn't actually
    // normally set a carry bit. So the SPIR-V overflow operations are not particularly
    // useful here.

    _ = s_opcode;

    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const lhs = cg.temporary(cg.typeOf(extra.lhs), try cg.resolve(extra.lhs));
    const rhs = cg.temporary(cg.typeOf(extra.rhs), try cg.resolve(extra.rhs));
    const result_ty = cg.typeOfIndex(inst);
    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);
    switch (info.class) {
        .composite_integer => {
            const lhs_id = try lhs.materialize(cg);
            const rhs_id = try rhs.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci_lhs = try CompositeInt.init(cg, lhs_id, info);
            const ci_rhs = try CompositeInt.init(cg, rhs_id, info);
            const ci_sum = if (add == .OpIAdd) try ci_lhs.addSub(ci_rhs, true) else try ci_lhs.addSub(ci_rhs, false);
            const ci_result = try ci_sum.normalize();
            const result_val_id = try ci_result.materialize(lhs.scalar_ty);

            const ov_bool = switch (info.signedness) {
                .unsigned => blk: {
                    const ci_res2 = try CompositeInt.init(cg, result_val_id, info);
                    const ci_lhs2 = try CompositeInt.init(cg, lhs_id, info);
                    break :blk if (add == .OpIAdd)
                        try ci_res2.cmp(ci_lhs2, .lt)
                    else
                        try ci_res2.cmp(ci_lhs2, .gt);
                },
                .signed => blk: {
                    const ci_res2 = try CompositeInt.init(cg, result_val_id, info);
                    const ci_lhs2 = try CompositeInt.init(cg, lhs_id, info);
                    const ci_rhs2 = try CompositeInt.init(cg, rhs_id, info);
                    const ci_z = try CompositeInt.zero(cg, info);
                    const lhs_neg = try ci_lhs2.cmp(ci_z, .lt);
                    const rhs_neg = try ci_rhs2.cmp(ci_z, .lt);
                    const res_neg = try ci_res2.cmp(ci_z, .lt);

                    const bool_ty_id = try cg.resolveType(.bool, .direct);
                    const signs_match = cg.allocId();
                    try cg.body.emit(cg.gpa, .OpLogicalEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = signs_match,
                        .operand_1 = lhs_neg,
                        .operand_2 = rhs_neg,
                    });
                    const res_sign_diff = cg.allocId();
                    try cg.body.emit(cg.gpa, .OpLogicalNotEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = res_sign_diff,
                        .operand_1 = lhs_neg,
                        .operand_2 = res_neg,
                    });
                    const ov_cond = if (add == .OpIAdd) signs_match else blk2: {
                        const not_match = cg.allocId();
                        try cg.body.emit(cg.gpa, .OpLogicalNot, .{
                            .id_result_type = bool_ty_id,
                            .id_result = not_match,
                            .operand = signs_match,
                        });
                        break :blk2 not_match;
                    };
                    const ov_result = cg.allocId();
                    try cg.body.emit(cg.gpa, .OpLogicalAnd, .{
                        .id_result_type = bool_ty_id,
                        .id_result = ov_result,
                        .operand_1 = ov_cond,
                        .operand_2 = res_sign_diff,
                    });
                    break :blk ov_result;
                },
            };
            const ov = try cg.intFromBool(.init(.bool, ov_bool), .u1);
            const result_ty_id = try cg.resolveType(result_ty, .direct);
            return try cg.constructComposite(result_ty_id, &.{ result_val_id, try ov.materialize(cg) });
        },
        .strange_integer, .integer => {},
        .float, .bool => unreachable,
    }

    const sum = try cg.buildBinary(add, lhs, rhs);
    const result = try cg.normalize(sum, info);
    const overflowed = switch (info.signedness) {
        // Overflow happened if the result is smaller than either of the operands. It doesn't matter which.
        // For subtraction the conditions need to be swapped.
        .unsigned => try cg.buildCmp(u_opcode, result, lhs),
        // For signed operations, we check the signs of the operands and the result.
        .signed => blk: {
            // Signed overflow detection using the sign bits of the operands and the result.
            // For addition (a + b), overflow occurs if the operands have the same sign
            // and the result's sign is different from the operands' sign.
            //   (sign(a) == sign(b)) && (sign(a) != sign(result))
            // For subtraction (a - b), overflow occurs if the operands have different signs
            // and the result's sign is different from the minuend's (a's) sign.
            //   (sign(a) != sign(b)) && (sign(a) != sign(result))
            const zero: Temporary = .init(rhs.scalar_ty, try cg.constInt(rhs.scalar_ty, 0));
            const lhs_is_neg = try cg.buildCmp(.OpSLessThan, lhs, zero);
            const rhs_is_neg = try cg.buildCmp(.OpSLessThan, rhs, zero);
            const result_is_neg = try cg.buildCmp(.OpSLessThan, result, zero);
            const signs_match = try cg.buildCmp(.OpLogicalEqual, lhs_is_neg, rhs_is_neg);
            const result_sign_differs = try cg.buildCmp(.OpLogicalNotEqual, lhs_is_neg, result_is_neg);
            const overflow_condition = switch (add) {
                .OpIAdd => signs_match,
                .OpISub => try cg.buildUnary(.l_not, signs_match),
                else => unreachable,
            };
            break :blk try cg.buildCmp(.OpLogicalAnd, overflow_condition, result_sign_differs);
        },
    };

    const ov = try cg.intFromBool(overflowed, .u1);
    const result_ty_id = try cg.resolveType(result_ty, .direct);
    return try cg.constructComposite(result_ty_id, &.{ try result.materialize(cg), try ov.materialize(cg) });
}

fn airMulOverflow(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const pt = cg.pt;
    const gpa = cg.gpa;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const lhs = cg.temporary(cg.typeOf(extra.lhs), try cg.resolve(extra.lhs));
    const rhs = cg.temporary(cg.typeOf(extra.rhs), try cg.resolve(extra.rhs));
    const result_ty = cg.typeOfIndex(inst);

    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);
    switch (info.class) {
        .composite_integer => {
            const lhs_id = try lhs.materialize(cg);
            const rhs_id = try rhs.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci_lhs = try CompositeInt.init(cg, lhs_id, info);
            const ci_rhs = try CompositeInt.init(cg, rhs_id, info);

            const low_limbs = try ci_lhs.mul(ci_rhs, false);
            const ci_result = try CompositeInt.fromLimbs(cg, low_limbs, info).normalize();
            const result_val_id = try ci_result.materialize(lhs.scalar_ty);

            const ci_lhs2 = try CompositeInt.init(cg, lhs_id, info);
            const ci_rhs2 = try CompositeInt.init(cg, rhs_id, info);
            const wide_limbs = try ci_lhs2.mul(ci_rhs2, true);
            const high_limbs = wide_limbs[ci_lhs2.n_limbs..];

            const bool_ty_id = try cg.resolveType(.bool, .direct);
            const limb_ty_id = try cg.limbTypeId();
            const limb_ty = cg.limbType();
            const n: usize = info.backing_bits / cg.bigIntBits();

            const ov_bool = switch (info.signedness) {
                .unsigned => blk: {
                    const zero_id = try cg.constInt(limb_ty, @as(u64, 0));
                    var any_nonzero = cg.allocId();
                    try cg.body.emit(gpa, .OpINotEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = any_nonzero,
                        .operand_1 = high_limbs[0],
                        .operand_2 = zero_id,
                    });

                    for (1..n) |i| {
                        const limb_nz = cg.allocId();
                        try cg.body.emit(gpa, .OpINotEqual, .{
                            .id_result_type = bool_ty_id,
                            .id_result = limb_nz,
                            .operand_1 = high_limbs[i],
                            .operand_2 = zero_id,
                        });

                        const combined = cg.allocId();
                        try cg.body.emit(gpa, .OpLogicalOr, .{
                            .id_result_type = bool_ty_id,
                            .id_result = combined,
                            .operand_1 = any_nonzero,
                            .operand_2 = limb_nz,
                        });
                        any_nonzero = combined;
                    }

                    break :blk any_nonzero;
                },
                .signed => blk: {
                    const ci_res = try CompositeInt.init(cg, result_val_id, info);
                    const top_limb = ci_res.limbs[n - 1];
                    const signed_limb_ty: Type = if (cg.bigIntBits() == 64) .i64 else .i32;
                    const signed_limb_ty_id = try cg.resolveType(signed_limb_ty, .direct);

                    const top_bits: u16 = if (info.bits % cg.bigIntBits() == 0)
                        cg.bigIntBits()
                    else
                        info.bits % cg.bigIntBits();

                    const shift_amt: u64 = top_bits - 1;
                    const shift_id = try cg.constInt(limb_ty, shift_amt);

                    const as_signed = cg.allocId();
                    try cg.body.emit(gpa, .OpBitcast, .{
                        .id_result_type = signed_limb_ty_id,
                        .id_result = as_signed,
                        .operand = top_limb,
                    });
                    const sign_ext = cg.allocId();
                    try cg.body.emit(gpa, .OpShiftRightArithmetic, .{
                        .id_result_type = signed_limb_ty_id,
                        .id_result = sign_ext,
                        .base = as_signed,
                        .shift = shift_id,
                    });
                    const expected = cg.allocId();
                    try cg.body.emit(gpa, .OpBitcast, .{
                        .id_result_type = limb_ty_id,
                        .id_result = expected,
                        .operand = sign_ext,
                    });

                    var any_mismatch = cg.allocId();
                    try cg.body.emit(gpa, .OpINotEqual, .{
                        .id_result_type = bool_ty_id,
                        .id_result = any_mismatch,
                        .operand_1 = high_limbs[0],
                        .operand_2 = expected,
                    });

                    for (1..n) |i| {
                        const limb_ne = cg.allocId();
                        try cg.body.emit(gpa, .OpINotEqual, .{
                            .id_result_type = bool_ty_id,
                            .id_result = limb_ne,
                            .operand_1 = high_limbs[i],
                            .operand_2 = expected,
                        });

                        const combined = cg.allocId();
                        try cg.body.emit(gpa, .OpLogicalOr, .{
                            .id_result_type = bool_ty_id,
                            .id_result = combined,
                            .operand_1 = any_mismatch,
                            .operand_2 = limb_ne,
                        });
                        any_mismatch = combined;
                    }

                    if (info.bits != info.backing_bits) {
                        const top_bits_s: u16 = info.bits % cg.bigIntBits();
                        const s_shift_id = try cg.constInt(limb_ty, @as(u64, top_bits_s - 1));

                        const top_as_signed = cg.allocId();
                        try cg.body.emit(gpa, .OpBitcast, .{
                            .id_result_type = signed_limb_ty_id,
                            .id_result = top_as_signed,
                            .operand = top_limb,
                        });
                        const top_sign_ext = cg.allocId();
                        try cg.body.emit(gpa, .OpShiftRightArithmetic, .{
                            .id_result_type = signed_limb_ty_id,
                            .id_result = top_sign_ext,
                            .base = top_as_signed,
                            .shift = s_shift_id,
                        });
                        const top_expected = cg.allocId();
                        try cg.body.emit(gpa, .OpBitcast, .{
                            .id_result_type = limb_ty_id,
                            .id_result = top_expected,
                            .operand = top_sign_ext,
                        });
                        const top_mismatch = cg.allocId();
                        try cg.body.emit(gpa, .OpINotEqual, .{
                            .id_result_type = bool_ty_id,
                            .id_result = top_mismatch,
                            .operand_1 = top_limb,
                            .operand_2 = top_expected,
                        });

                        const combined = cg.allocId();
                        try cg.body.emit(gpa, .OpLogicalOr, .{
                            .id_result_type = bool_ty_id,
                            .id_result = combined,
                            .operand_1 = any_mismatch,
                            .operand_2 = top_mismatch,
                        });
                        any_mismatch = combined;
                    }

                    break :blk any_mismatch;
                },
            };

            const ov = try cg.intFromBool(.init(.bool, ov_bool), .u1);
            const result_ty_id = try cg.resolveType(result_ty, .direct);
            return try cg.constructComposite(result_ty_id, &.{ result_val_id, try ov.materialize(cg) });
        },
        .strange_integer, .integer => {},
        .float, .bool => unreachable,
    }

    // There are 3 cases which we have to deal with:
    // - If info.bits < 32 / 2, we will upcast to 32 and check the higher bits
    // - If info.bits > 32 / 2, we have to use extended multiplication
    // - Additionally, if info.bits != 32, we'll have to check the high bits
    //   of the result too.

    const target = cg.zcu.getTarget();
    const largest_int_bits: u16 = if (target_util.supportsIntWidth(target, 64)) 64 else 32;
    // If non-null, the number of bits that the multiplication should be performed in. If
    // null, we have to use wide multiplication.
    const maybe_op_ty_bits: ?u16 = switch (info.bits) {
        0 => unreachable,
        1...16 => 32,
        17...32 => if (largest_int_bits > 32) 64 else null, // Upcast if we can.
        33...64 => null, // Always use wide multiplication.
        else => unreachable,
    };

    const result, const overflowed = switch (info.signedness) {
        .unsigned => blk: {
            if (maybe_op_ty_bits) |op_ty_bits| {
                const op_ty = try pt.intType(.unsigned, op_ty_bits);
                const casted_lhs = try cg.buildConvert(op_ty, lhs);
                const casted_rhs = try cg.buildConvert(op_ty, rhs);
                const full_result = try cg.buildBinary(.OpIMul, casted_lhs, casted_rhs);
                const low_bits = try cg.buildConvert(lhs.scalar_ty, full_result);
                const result = try cg.normalize(low_bits, info);
                // Shift the result bits away to get the overflow bits.
                const shift: Temporary = .init(full_result.scalar_ty, try cg.constInt(full_result.scalar_ty, info.bits));
                const overflow = try cg.buildBinary(.OpShiftRightLogical, full_result, shift);
                // Directly check if its zero in the op_ty without converting first.
                const zero: Temporary = .init(full_result.scalar_ty, try cg.constInt(full_result.scalar_ty, 0));
                const overflowed = try cg.buildCmp(.OpINotEqual, zero, overflow);
                break :blk .{ result, overflowed };
            }

            const low_bits, const high_bits = try cg.buildWideMul(.unsigned, lhs, rhs);

            // Truncate the result, if required.
            const result = try cg.normalize(low_bits, info);

            // Overflow happened if the high-bits of the result are non-zero OR if the
            // high bits of the low word of the result (those outside the range of the
            // int) are nonzero.
            const zero: Temporary = .init(lhs.scalar_ty, try cg.constInt(lhs.scalar_ty, 0));
            const high_overflowed = try cg.buildCmp(.OpINotEqual, zero, high_bits);

            // If no overflow bits in low_bits, no extra work needs to be done.
            if (info.backing_bits == info.bits) break :blk .{ result, high_overflowed };

            // Shift the result bits away to get the overflow bits.
            const shift: Temporary = .init(lhs.scalar_ty, try cg.constInt(lhs.scalar_ty, info.bits));
            const low_overflow = try cg.buildBinary(.OpShiftRightLogical, low_bits, shift);
            const low_overflowed = try cg.buildCmp(.OpINotEqual, zero, low_overflow);

            const overflowed = try cg.buildCmp(.OpLogicalOr, low_overflowed, high_overflowed);

            break :blk .{ result, overflowed };
        },
        .signed => blk: {
            // - lhs >= 0, rhxs >= 0: expect positive; overflow should be  0
            // - lhs == 0          : expect positive; overflow should be  0
            // -           rhs == 0: expect positive; overflow should be  0
            // - lhs  > 0, rhs  < 0: expect negative; overflow should be -1
            // - lhs  < 0, rhs  > 0: expect negative; overflow should be -1
            // - lhs <= 0, rhs <= 0: expect positive; overflow should be  0
            // ------
            // overflow should be -1 when
            //   (lhs > 0 && rhs < 0) || (lhs < 0 && rhs > 0)

            const zero: Temporary = .init(lhs.scalar_ty, try cg.constInt(lhs.scalar_ty, 0));
            const lhs_negative = try cg.buildCmp(.OpSLessThan, lhs, zero);
            const rhs_negative = try cg.buildCmp(.OpSLessThan, rhs, zero);
            const lhs_positive = try cg.buildCmp(.OpSGreaterThan, lhs, zero);
            const rhs_positive = try cg.buildCmp(.OpSGreaterThan, rhs, zero);

            // Set to `true` if we expect -1.
            const expected_overflow_bit = try cg.buildBinary(
                .OpLogicalOr,
                try cg.buildCmp(.OpLogicalAnd, lhs_positive, rhs_negative),
                try cg.buildCmp(.OpLogicalAnd, lhs_negative, rhs_positive),
            );

            if (maybe_op_ty_bits) |op_ty_bits| {
                const op_ty = try pt.intType(.signed, op_ty_bits);
                // Assume normalized; sign bit is set. We want a sign extend.
                const casted_lhs = try cg.buildConvert(op_ty, lhs);
                const casted_rhs = try cg.buildConvert(op_ty, rhs);

                const full_result = try cg.buildBinary(.OpIMul, casted_lhs, casted_rhs);

                // Truncate to the result type.
                const low_bits = try cg.buildConvert(lhs.scalar_ty, full_result);
                const result = try cg.normalize(low_bits, info);

                // Now, we need to check the overflow bits AND the sign
                // bit for the expected overflow bits.
                // To do that, shift out everything bit the sign bit and
                // then check what remains.
                const shift: Temporary = .init(full_result.scalar_ty, try cg.constInt(full_result.scalar_ty, info.bits - 1));
                // Use SRA so that any sign bits are duplicated. Now we can just check if ALL bits are set
                // for negative cases.
                const overflow = try cg.buildBinary(.OpShiftRightArithmetic, full_result, shift);

                const long_all_set: Temporary = .init(full_result.scalar_ty, try cg.constInt(full_result.scalar_ty, -1));
                const long_zero: Temporary = .init(full_result.scalar_ty, try cg.constInt(full_result.scalar_ty, 0));
                const mask = try cg.buildSelect(expected_overflow_bit, long_all_set, long_zero);

                const overflowed = try cg.buildCmp(.OpINotEqual, mask, overflow);

                break :blk .{ result, overflowed };
            }

            const low_bits, const high_bits = try cg.buildWideMul(.signed, lhs, rhs);

            // Truncate result if required.
            const result = try cg.normalize(low_bits, info);

            const all_set: Temporary = .init(lhs.scalar_ty, try cg.constInt(lhs.scalar_ty, -1));
            const mask = try cg.buildSelect(expected_overflow_bit, all_set, zero);

            // Like with unsigned, overflow happened if high_bits are not the ones we expect,
            // and we also need to check some ones from the low bits.

            const high_overflowed = try cg.buildCmp(.OpINotEqual, mask, high_bits);

            // If no overflow bits in low_bits, no extra work needs to be done.
            // Careful, we still have to check the sign bit, so this branch
            // only goes for i33 and such.
            if (info.backing_bits == info.bits + 1) break :blk .{ result, high_overflowed };

            // Shift the result bits away to get the overflow bits.
            const shift: Temporary = .init(lhs.scalar_ty, try cg.constInt(lhs.scalar_ty, info.bits - 1));
            // Use SRA so that any sign bits are duplicated. Now we can just check if ALL bits are set
            // for negative cases.
            const low_overflow = try cg.buildBinary(.OpShiftRightArithmetic, low_bits, shift);
            const low_overflowed = try cg.buildCmp(.OpINotEqual, mask, low_overflow);

            const overflowed = try cg.buildCmp(.OpLogicalOr, low_overflowed, high_overflowed);

            break :blk .{ result, overflowed };
        },
    };

    const ov = try cg.intFromBool(overflowed, .u1);

    const result_ty_id = try cg.resolveType(result_ty, .direct);
    return try cg.constructComposite(result_ty_id, &.{ try result.materialize(cg), try ov.materialize(cg) });
}

fn airShlOverflow(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const base = cg.temporary(cg.typeOf(extra.lhs), try cg.resolve(extra.lhs));
    const shift = cg.temporary(cg.typeOf(extra.rhs), try cg.resolve(extra.rhs));
    const result_ty = cg.typeOfIndex(inst);
    const info = cg.arithmeticTypeInfo(base.scalar_ty);
    switch (info.class) {
        .composite_integer => return cg.todo("shl-with-overflow for composite integers", .{}),
        .integer, .strange_integer => {},
        .float, .bool => unreachable,
    }

    // Sometimes Zig doesn't make both of the arguments the same types here. SPIR-V expects that,
    // so just manually upcast it if required.
    const casted_shift = try cg.buildConvert(base.scalar_ty, shift);
    const left = try cg.buildBinary(.OpShiftLeftLogical, base, casted_shift);
    const result = try cg.normalize(left, info);
    const right = switch (info.signedness) {
        .unsigned => try cg.buildBinary(.OpShiftRightLogical, result, casted_shift),
        .signed => try cg.buildBinary(.OpShiftRightArithmetic, result, casted_shift),
    };
    const overflowed = try cg.buildCmp(.OpINotEqual, base, right);
    const ov = try cg.intFromBool(overflowed, .u1);
    const result_ty_id = try cg.resolveType(result_ty, .direct);
    return try cg.constructComposite(result_ty_id, &.{ try result.materialize(cg), try ov.materialize(cg) });
}

fn airAlloc(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const target = zcu.getTarget();
    const ptr_ty = cg.typeOfIndex(inst);
    const child_ty = ptr_ty.childType(zcu);

    if (child_ty.zigTypeTag(zcu) == .pointer and !child_ty.isSlice(zcu)) {
        const as = child_ty.ptrAddressSpace(zcu);
        if (target_util.addrSpaceIsLogical(target, as) and cg.storageClass(as) == .function) {
            const result_id = cg.allocId();
            try cg.tracked_allocas.put(cg.gpa, result_id, null);
            return result_id;
        }
    }

    const child_ty_id = try cg.resolveType(child_ty, .indirect);
    const ptr_align = ptr_ty.ptrAlignment(zcu);
    const result_id = try cg.alloc(child_ty_id, null);
    if (ptr_align != child_ty.abiAlignment(zcu)) {
        if (target.os.tag != .opencl) return cg.fail("cannot apply alignment to variables", .{});
        try cg.decorate(result_id, .{
            .alignment = .{ .alignment = @intCast(ptr_align.toByteUnits().?) },
        });
    }
    return result_id;
}

fn airAssembly(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const unwrapped_asm = cg.air.unwrapAsm(inst);

    const is_volatile = unwrapped_asm.is_volatile;
    const outputs_len = unwrapped_asm.outputs.len;

    if (!is_volatile and cg.liveness.isUnused(inst)) return null;

    if (outputs_len > 1) {
        return cg.todo("implement inline asm with more than 1 output", .{});
    }

    var ass: Assembler = .{ .cg = cg };
    defer ass.deinit();

    var it = unwrapped_asm.iterateOutputs();
    while (it.next()) |out| {
        if (out.operand != .none) {
            return cg.todo("implement inline asm with non-returned output", .{});
        }
    }

    it = unwrapped_asm.iterateInputs();
    while (it.next()) |in| {
        const input_ty = cg.typeOf(in.operand);

        if (std.mem.eql(u8, in.constraint, "c")) {
            const val: Value = .fromInterned(in.operand.toInterned().?);
            const ip = &zcu.intern_pool;
            const target = cg.pt.zcu.getTarget();
            switch (input_ty.zigTypeTag(zcu)) {
                .int => {
                    const bits: u64 = switch (input_ty.intInfo(zcu).signedness) {
                        .unsigned => val.toUnsignedInt(zcu),
                        .signed => @bitCast(val.toSignedInt(zcu)),
                    };
                    try ass.value_map.put(gpa, in.name, .{ .constant = bits });
                },
                .float => {
                    const bits: u64 = switch (input_ty.floatBits(target)) {
                        16 => @as(u16, @bitCast(val.toFloat(f16, zcu))),
                        32 => @as(u32, @bitCast(val.toFloat(f32, zcu))),
                        64 => @bitCast(val.toFloat(f64, zcu)),
                        else => unreachable, // Sema rejects unsupported float widths.
                    };
                    try ass.value_map.put(gpa, in.name, .{ .constant = bits });
                },
                .vector => {
                    const child_ty = input_ty.childType(zcu);
                    const child_kind = child_ty.zigTypeTag(zcu);
                    const child_bit_width: u16 = switch (child_kind) {
                        .bool => 0,
                        .int => @intCast(child_ty.intInfo(zcu).bits),
                        .float => child_ty.floatBits(target),
                        else => unreachable, // Sema rejects unsupported vector element types.
                    };
                    const vec_len: usize = @intCast(input_ty.vectorLen(zcu));
                    const values = try gpa.alloc(u64, vec_len);
                    errdefer gpa.free(values);
                    for (values, 0..) |*out, i| {
                        const elem: Value = try val.elemValue(cg.pt, i);
                        out.* = switch (child_kind) {
                            .bool => @intFromBool(elem.toBool()),
                            .int => switch (child_ty.intInfo(zcu).signedness) {
                                .unsigned => elem.toUnsignedInt(zcu),
                                .signed => @bitCast(elem.toSignedInt(zcu)),
                            },
                            .float => switch (child_bit_width) {
                                16 => @as(u16, @bitCast(elem.toFloat(f16, zcu))),
                                32 => @as(u32, @bitCast(elem.toFloat(f32, zcu))),
                                64 => @bitCast(elem.toFloat(f64, zcu)),
                                else => unreachable,
                            },
                            else => unreachable,
                        };
                    }
                    const child_ty_id = try cg.resolveType(child_ty, .direct);
                    try ass.value_map.put(gpa, in.name, .{ .constant_composite = .{
                        .child = child_ty_id,
                        .child_kind = child_kind,
                        .child_bit_width = child_bit_width,
                        .values = values,
                    } });
                },
                .@"enum" => switch (ip.indexToKey(val.toIntern())) {
                    .enum_literal => |str| try ass.value_map.put(gpa, in.name, .{ .string = str.toSlice(ip) }),
                    else => unreachable,
                },
                else => unreachable, // Sema rejects unsupported types.
            }
        } else if (std.mem.eql(u8, in.constraint, "t")) {
            // type
            if (input_ty.zigTypeTag(zcu) == .type) {
                // This assembly input is a type instead of a value.
                // That's fine for now, just make sure to resolve it as such.
                const ty_id = try cg.resolveType(in.operand.toType(), .direct);
                try ass.value_map.put(gpa, in.name, .{ .ty = ty_id });
            } else {
                const ty_id = try cg.resolveType(input_ty, .direct);
                try ass.value_map.put(gpa, in.name, .{ .ty = ty_id });
            }
        } else {
            if (input_ty.zigTypeTag(zcu) == .type) {
                return cg.fail("use the 't' constraint to supply types to SPIR-V inline assembly", .{});
            }

            const val_id = try cg.resolve(in.operand);
            try ass.value_map.put(gpa, in.name, .{ .value = val_id });
        }
    }
    // TODO: do something with clobbers
    _ = unwrapped_asm.clobbers;

    const asm_source = unwrapped_asm.source;

    ass.assemble(asm_source) catch |err| switch (err) {
        error.AssembleFail => {
            // TODO: For now the compiler only supports a single error message per decl,
            // so to translate the possible multiple errors from the assembler, emit
            // them as notes here.
            // TODO: Translate proper error locations.
            assert(ass.errors.items.len != 0);
            const msg: *Zcu.ErrorMsg = msg: {
                const src_loc = zcu.navSrcLoc(cg.owner_nav);
                var msg: *Zcu.ErrorMsg = try .create(zcu.gpa, src_loc, "failed to assemble SPIR-V inline assembly", .{});
                errdefer msg.destroy(zcu.gpa);

                const notes = try zcu.gpa.alloc(Zcu.ErrorMsg, ass.errors.items.len);
                errdefer zcu.gpa.free(notes);

                var i: usize = 0;
                errdefer for (notes[0..i]) |*note| {
                    note.deinit(zcu.gpa);
                };

                while (i < ass.errors.items.len) : (i += 1) {
                    notes[i] = try Zcu.ErrorMsg.init(zcu.gpa, src_loc, "{s}", .{ass.errors.items[i].msg});
                }

                msg.notes = notes;
                break :msg msg;
            };
            return zcu.codegenFailMsg(cg.owner_nav, msg);
        },
        else => |others| return others,
    };

    it = unwrapped_asm.iterateOutputs();
    while (it.next()) |out| {
        const result = ass.value_map.get(out.name) orelse return {
            return cg.fail("invalid asm output '{s}'", .{out.name});
        };
        switch (result) {
            .just_declared, .unresolved_forward_reference => unreachable,
            .ty => return cg.fail("cannot return spir-v type as value from assembly", .{}),
            .value => |ref| return ref,
            .constant, .constant_composite, .string => return cg.fail("cannot return constant from assembly", .{}),
        }
        // TODO: Multiple results
        // TODO: Check that the output type from assembly is the same as the type actually expected by Zig.

    }

    return null;
}

fn airBitwiseOp(cg: *CodeGen, inst: Air.Inst.Index, op: BitwiseOp) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const info = cg.arithmeticTypeInfo(lhs.scalar_ty);

    // SPIR-V requires logical opcodes for booleans, bitwise opcodes for integers.
    const opcode: Opcode = switch (info.class) {
        .bool => switch (op) {
            .bit_and => .OpLogicalAnd,
            .bit_or => .OpLogicalOr,
            .xor => .OpLogicalNotEqual,
        },
        .integer, .strange_integer => switch (op) {
            .bit_and => .OpBitwiseAnd,
            .bit_or => .OpBitwiseOr,
            .xor => .OpBitwiseXor,
        },
        .float => unreachable,
        .composite_integer => {
            const spv_opcode: Opcode = switch (op) {
                .bit_and => .OpBitwiseAnd,
                .bit_or => .OpBitwiseOr,
                .xor => .OpBitwiseXor,
            };
            const lhs_id = try lhs.materialize(cg);
            const rhs_id = try rhs.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci_lhs = try CompositeInt.init(cg, lhs_id, info);
            const ci_rhs = try CompositeInt.init(cg, rhs_id, info);
            const ci_result = try ci_lhs.bitwiseOp(ci_rhs, spv_opcode);
            return try ci_result.materialize(lhs.scalar_ty);
        },
    };

    const result = try cg.buildBinary(opcode, lhs, rhs);
    return try result.materialize(cg);
}

fn airShift(cg: *CodeGen, inst: Air.Inst.Index, unsigned: Opcode, signed: Opcode) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const base = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const shift = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const result_ty = cg.typeOfIndex(inst);
    const info = cg.arithmeticTypeInfo(result_ty);
    switch (info.class) {
        .composite_integer => {
            const shift_info = cg.arithmeticTypeInfo(shift.scalar_ty);
            const limb_ty = cg.limbType();
            const shift_amt_id = switch (shift_info.class) {
                .composite_integer => blk: {
                    const shift_id = try shift.materialize(cg);
                    const limb_ty_id = try cg.limbTypeId();
                    const result_id = cg.allocId();
                    try cg.body.emit(cg.gpa, .OpCompositeExtract, .{
                        .id_result_type = limb_ty_id,
                        .id_result = result_id,
                        .composite = shift_id,
                        .indexes = &.{@as(u32, 0)},
                    });
                    break :blk result_id;
                },
                else => blk: {
                    const converted = try cg.buildConvert(limb_ty, shift);
                    break :blk try converted.materialize(cg);
                },
            };
            const base_id = try base.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci = try CompositeInt.init(cg, base_id, info);
            const ci_result = if (unsigned == .OpShiftLeftLogical)
                try ci.shl(shift_amt_id)
            else switch (info.signedness) {
                .unsigned => try ci.shr(shift_amt_id, false),
                .signed => try ci.shr(shift_amt_id, true),
            };
            const normalized = try ci_result.normalize();
            return try normalized.materialize(result_ty);
        },
        .integer, .strange_integer => {},
        .float, .bool => unreachable,
    }

    // Sometimes Zig doesn't make both of the arguments the same types here. SPIR-V expects that,
    // so just manually upcast it if required.

    // Note: The sign may differ here between the shift and the base type, in case
    // of an arithmetic right shift. SPIR-V still expects the same type,
    // so in that case we have to cast convert to signed.
    const casted_shift = try cg.buildConvert(base.scalar_ty, shift);
    const shifted = switch (info.signedness) {
        .unsigned => try cg.buildBinary(unsigned, base, casted_shift),
        .signed => try cg.buildBinary(signed, base, casted_shift),
    };
    const result = try cg.normalize(shifted, info);
    return try result.materialize(cg);
}

fn airNot(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    const result_ty = cg.typeOfIndex(inst);
    const info = cg.arithmeticTypeInfo(result_ty);
    const result = switch (info.class) {
        .bool => try cg.buildUnary(.l_not, operand),
        .float => unreachable,
        .composite_integer => blk: {
            const op_id = try operand.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci = try CompositeInt.init(cg, op_id, info);
            const notted = try ci.bitwiseNot();
            const normalized = try notted.normalize();
            break :blk cg.temporary(result_ty, try normalized.materialize(result_ty));
        },
        .strange_integer, .integer => blk: {
            const complement = try cg.buildUnary(.bit_not, operand);
            break :blk try cg.normalize(complement, info);
        },
    };
    return try result.materialize(cg);
}

fn airBitCast(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_ty = cg.typeOf(ty_op.operand);
    const result_ty = cg.typeOfIndex(inst);
    if (operand_ty.toIntern() == .bool_type) {
        const operand = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
        const result = try cg.intFromBool(operand, .u1);
        return try result.materialize(cg);
    }
    if (operand_ty.zigTypeTag(cg.zcu) == .pointer) {
        switch (try cg.resolvePtr(ty_op.operand)) {
            .tracked => |t| return t.id, // TODO
            .id => |operand_id| return try cg.bitCast(result_ty, operand_ty, operand_id),
        }
    }
    const operand_id = try cg.resolve(ty_op.operand);
    return try cg.bitCast(result_ty, operand_ty, operand_id);
}

fn airBlock(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const block = cg.air.unwrapBlock(inst);
    return cg.lowerBlock(inst, block.body);
}

fn airLoop(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const gpa = cg.gpa;
    const block = cg.air.unwrapBlock(inst);

    const body_label = cg.allocId();

    const header_label = cg.allocId();
    const merge_label = cg.allocId();
    const continue_label = cg.allocId();

    // The back-edge must point to the loop header, so generate a separate block for the
    // loop header so that we don't accidentally include some instructions from there
    // in the loop.

    try cg.body.emit(gpa, .OpBranch, .{ .target_label = header_label });
    try cg.beginSpvBlock(header_label);

    // Emit loop header and jump to loop body
    try cg.body.emit(gpa, .OpLoopMerge, .{
        .merge_block = merge_label,
        .continue_target = continue_label,
        .loop_control = .{},
    });

    try cg.body.emit(gpa, .OpBranch, .{ .target_label = body_label });

    try cg.beginSpvBlock(body_label);

    const next_block = try cg.genStructuredBody(.{ .loop = .{
        .merge_label = merge_label,
        .continue_label = continue_label,
    } }, block.body);
    try cg.structuredBreak(next_block);

    try cg.beginSpvBlock(continue_label);

    try cg.body.emit(gpa, .OpBranch, .{ .target_label = header_label });
}

fn accessChainId(
    cg: *CodeGen,
    result_ty_id: Id,
    base: Id,
    indices: []const Id,
) !Id {
    const result_id = cg.allocId();
    try cg.body.emit(cg.gpa, .OpInBoundsAccessChain, .{
        .id_result_type = result_ty_id,
        .id_result = result_id,
        .base = base,
        .indexes = indices,
    });
    return result_id;
}

/// AccessChain is essentially PtrAccessChain with 0 as initial argument. The effective
/// difference lies in whether the resulting type of the first dereference will be the
/// same as that of the base pointer, or that of a dereferenced base pointer. AccessChain
/// is the latter and PtrAccessChain is the former.
fn accessChain(
    cg: *CodeGen,
    result_ty_id: Id,
    base: Id,
    indices: []const u32,
) !Id {
    const gpa = cg.gpa;
    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
    const ids = try cg.id_scratch.addManyAsSlice(gpa, indices.len);
    for (indices, ids) |index, *id| {
        id.* = try cg.constInt(.u32, index);
    }
    return try cg.accessChainId(result_ty_id, base, ids);
}

fn ptrAccessChain(
    cg: *CodeGen,
    as: std.lang.AddressSpace,
    result_ty_id: Id,
    base: Id,
    element: Id,
    indices: []const u32,
) !Id {
    const gpa = cg.gpa;
    const target = cg.zcu.getTarget();

    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
    const ids = try cg.id_scratch.addManyAsSlice(gpa, indices.len);
    for (indices, ids) |index, *id| {
        id.* = try cg.constInt(.u32, index);
    }

    const result_id = cg.allocId();
    switch (target.os.tag) {
        .opencl, .amdhsa => {
            try cg.body.emit(gpa, .OpInBoundsPtrAccessChain, .{
                .id_result_type = result_ty_id,
                .id_result = result_id,
                .base = base,
                .element = element,
                .indexes = ids,
            });
        },
        .vulkan, .opengl => {
            assert(!target_util.addrSpaceIsLogical(target, as));
            try cg.body.emit(gpa, .OpPtrAccessChain, .{
                .id_result_type = result_ty_id,
                .id_result = result_id,
                .base = base,
                .element = element,
                .indexes = ids,
            });
        },
        else => unreachable,
    }
    return result_id;
}

fn ptrAdd(cg: *CodeGen, result_ty: Type, ptr_ty: Type, ptr_id: Id, offset_id: Id) !Id {
    const zcu = cg.zcu;
    const as = result_ty.ptrAddressSpace(zcu);
    const child_ty_id = try cg.pointeeType(as, result_ty.childType(zcu), false);
    const result_ty_id = try cg.ptrType(child_ty_id, cg.storageClass(as));
    return switch (ptr_ty.ptrSize(zcu)) {
        .one => cg.accessChainId(result_ty_id, ptr_id, &.{offset_id}),
        .c, .many => cg.ptrAccessChain(as, result_ty_id, ptr_id, offset_id, &.{}),
        .slice => blk: {
            // TODO: This is probably incorrect. A slice should be returned here, though this is what llvm does.
            const slice_ptr_id = try cg.extractField(result_ty, ptr_id, 0);
            break :blk cg.ptrAccessChain(as, result_ty_id, slice_ptr_id, offset_id, &.{});
        },
    };
}

fn airBr(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const zcu = cg.zcu;
    const br = cg.air.instructions.items(.data)[@backingInt(inst)].br;
    const operand_ty = cg.typeOf(br.operand);

    if (operand_ty.hasRuntimeBits(zcu)) {
        const operand_id = try cg.resolve(br.operand);
        const block_result_var_id = cg.block_results.get(br.block_inst).?;
        try cg.store(operand_ty, block_result_var_id, operand_id, .{});
    }

    const next_block = try cg.constInt(.u32, @backingInt(br.block_inst));
    try cg.structuredBreak(next_block);
}

fn airUnreach(cg: *CodeGen) !void {
    try cg.body.emit(cg.gpa, .OpUnreachable, {});
}

fn cmp(
    cg: *CodeGen,
    op: std.math.CompareOperator,
    lhs: Temporary,
    rhs: Temporary,
) !Temporary {
    const gpa = cg.gpa;
    const pt = cg.pt;
    const zcu = cg.zcu;
    const scalar_ty = lhs.scalar_ty;
    const is_vector = lhs.shape != .scalar;

    switch (scalar_ty.zigTypeTag(zcu)) {
        .int, .bool, .float => {},
        .@"enum" => {
            assert(!is_vector);
            const ty = lhs.scalar_ty.backingIntType(zcu);
            return try cg.cmp(op, lhs.pun(ty), rhs.pun(ty));
        },
        .@"struct" => {
            const struct_ty = zcu.typeToBitpackStruct(scalar_ty).?;
            const ty: Type = .fromInterned(struct_ty.bitpack_backing_int_type);
            return try cg.cmp(op, lhs.pun(ty), rhs.pun(ty));
        },
        .error_set => {
            assert(!is_vector);
            const err_int_ty = try pt.errorIntType();
            return try cg.cmp(op, lhs.pun(err_int_ty), rhs.pun(err_int_ty));
        },
        .pointer => {
            assert(!is_vector);
            // Note that while SPIR-V offers OpPtrEqual and OpPtrNotEqual, they are
            // currently not implemented in the SPIR-V LLVM translator. Thus, we emit these using
            // OpConvertPtrToU...

            const usize_ty_id = try cg.resolveType(.usize, .direct);

            const lhs_int_id = cg.allocId();
            try cg.body.emit(gpa, .OpConvertPtrToU, .{
                .id_result_type = usize_ty_id,
                .id_result = lhs_int_id,
                .pointer = try lhs.materialize(cg),
            });

            const rhs_int_id = cg.allocId();
            try cg.body.emit(gpa, .OpConvertPtrToU, .{
                .id_result_type = usize_ty_id,
                .id_result = rhs_int_id,
                .pointer = try rhs.materialize(cg),
            });

            const lhs_int: Temporary = .init(.usize, lhs_int_id);
            const rhs_int: Temporary = .init(.usize, rhs_int_id);
            return try cg.cmp(op, lhs_int, rhs_int);
        },
        .optional => {
            assert(!is_vector);

            const ty = lhs.scalar_ty;
            const payload_ty = ty.optionalChild(zcu);
            if (ty.optionalReprIsPayload(zcu)) {
                assert(payload_ty.hasRuntimeBits(zcu));
                assert(!payload_ty.isSlice(zcu));

                return try cg.cmp(op, lhs.pun(payload_ty), rhs.pun(payload_ty));
            }

            const lhs_id = try lhs.materialize(cg);
            const rhs_id = try rhs.materialize(cg);

            const lhs_valid_id = if (payload_ty.hasRuntimeBits(zcu))
                try cg.extractField(.bool, lhs_id, 1)
            else
                try cg.convertToDirect(.bool, lhs_id);

            const rhs_valid_id = if (payload_ty.hasRuntimeBits(zcu))
                try cg.extractField(.bool, rhs_id, 1)
            else
                try cg.convertToDirect(.bool, rhs_id);

            const lhs_valid: Temporary = .init(.bool, lhs_valid_id);
            const rhs_valid: Temporary = .init(.bool, rhs_valid_id);

            if (!payload_ty.hasRuntimeBits(zcu)) {
                return try cg.cmp(op, lhs_valid, rhs_valid);
            }

            // a = lhs_valid
            // b = rhs_valid
            // c = lhs_pl == rhs_pl
            //
            // For op == .eq we have:
            //   a == b && a -> c
            // = a == b && (!a || c)
            //
            // For op == .neq we have
            //   a == b && a -> c
            // = !(a == b && a -> c)
            // = a != b || !(a -> c
            // = a != b || !(!a || c)
            // = a != b || a && !c

            const lhs_pl_id = try cg.extractField(payload_ty, lhs_id, 0);
            const rhs_pl_id = try cg.extractField(payload_ty, rhs_id, 0);
            const lhs_pl: Temporary = cg.temporary(payload_ty, lhs_pl_id);
            const rhs_pl: Temporary = cg.temporary(payload_ty, rhs_pl_id);

            return switch (op) {
                .eq => try cg.buildBinary(
                    .OpLogicalAnd,
                    try cg.cmp(.eq, lhs_valid, rhs_valid),
                    try cg.buildBinary(
                        .OpLogicalOr,
                        try cg.buildUnary(.l_not, lhs_valid),
                        try cg.cmp(.eq, lhs_pl, rhs_pl),
                    ),
                ),
                .neq => try cg.buildBinary(
                    .OpLogicalOr,
                    try cg.cmp(.neq, lhs_valid, rhs_valid),
                    try cg.buildBinary(
                        .OpLogicalAnd,
                        lhs_valid,
                        try cg.cmp(.neq, lhs_pl, rhs_pl),
                    ),
                ),
                else => unreachable,
            };
        },
        else => |ty| return cg.todo("implement cmp operation for '{s}' type", .{@tagName(ty)}),
    }

    const info = cg.arithmeticTypeInfo(scalar_ty);
    const pred: Opcode = switch (info.class) {
        .composite_integer => {
            const lhs_id = try lhs.materialize(cg);
            const rhs_id = try rhs.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci_lhs = try CompositeInt.init(cg, lhs_id, info);
            const ci_rhs = try CompositeInt.init(cg, rhs_id, info);
            const result_id = try ci_lhs.cmp(ci_rhs, op);
            return .init(.bool, result_id);
        },
        .float => switch (op) {
            .eq => .OpFOrdEqual,
            .neq => .OpFUnordNotEqual,
            .lt => .OpFOrdLessThan,
            .lte => .OpFOrdLessThanEqual,
            .gt => .OpFOrdGreaterThan,
            .gte => .OpFOrdGreaterThanEqual,
        },
        .bool => switch (op) {
            .eq => .OpLogicalEqual,
            .neq => .OpLogicalNotEqual,
            else => unreachable,
        },
        .integer, .strange_integer => switch (info.signedness) {
            .signed => switch (op) {
                .eq => .OpIEqual,
                .neq => .OpINotEqual,
                .lt => .OpSLessThan,
                .lte => .OpSLessThanEqual,
                .gt => .OpSGreaterThan,
                .gte => .OpSGreaterThanEqual,
            },
            .unsigned => switch (op) {
                .eq => .OpIEqual,
                .neq => .OpINotEqual,
                .lt => .OpULessThan,
                .lte => .OpULessThanEqual,
                .gt => .OpUGreaterThan,
                .gte => .OpUGreaterThanEqual,
            },
        },
    };

    return try cg.buildCmp(pred, lhs, rhs);
}

fn airCall(cg: *CodeGen, inst: Air.Inst.Index, modifier: std.lang.CallModifier) !?Id {
    _ = modifier;

    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const air_call = cg.air.unwrapCall(inst);
    const args = air_call.args;
    const callee_ty = cg.typeOf(air_call.callee);
    const zig_fn_ty = switch (callee_ty.zigTypeTag(zcu)) {
        .@"fn" => callee_ty,
        .pointer => blk: {
            const pointee = callee_ty.childType(zcu);
            if (pointee.zigTypeTag(zcu) != .@"fn") unreachable;
            break :blk pointee;
        },
        else => unreachable, // rejected by Sema for SPIR-V
    };
    const fn_info = zcu.typeToFunc(zig_fn_ty).?;
    const return_type = fn_info.return_type;

    const result_type_id = try cg.resolveFnReturnType(.fromInterned(return_type));
    const result_id = cg.allocId();
    const callee_id = try cg.resolve(air_call.callee);

    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);

    for (args) |arg| {
        const arg_ty = cg.typeOf(arg);
        if (!arg_ty.hasRuntimeBits(zcu)) continue;

        if (arg_ty.zigTypeTag(zcu) == .pointer and !arg_ty.isSlice(zcu) and
            arg_ty.childType(zcu).classify(zcu) == .one_possible_value and
            cg.storageClass(arg_ty.ptrAddressSpace(zcu)) == .function)
        {
            // in logical addressing, pointer arguments to function calls
            // must be memory object declarations (OpVariable). for pointers to
            // zero-sized types, the source value may not be a variable, so just
            // allocate a dummy one.
            const child_ty_id = try cg.resolveType(arg_ty.childType(zcu), .indirect);
            try cg.id_scratch.append(gpa, try cg.alloc(child_ty_id, null));
        } else {
            try cg.id_scratch.append(gpa, try cg.resolve(arg));
        }
    }

    try cg.body.emit(gpa, .OpFunctionCall, .{
        .id_result_type = result_type_id,
        .id_result = result_id,
        .function = callee_id,
        .id_ref_3 = cg.id_scratch.items[scratch_top..],
    });

    if (cg.liveness.isUnused(inst) or !Type.fromInterned(return_type).hasRuntimeBits(zcu)) {
        return null;
    }

    return result_id;
}

fn airClzCtz(cg: *CodeGen, inst: Air.Inst.Index, op: UnaryOp) !?Id {
    if (cg.liveness.isUnused(inst)) return null;

    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    const result_ty = cg.typeOfIndex(inst);
    const info = cg.arithmeticTypeInfo(operand.scalar_ty);
    switch (info.class) {
        .composite_integer => return cg.todo("@clz/@ctz for composite integers", .{}),
        .integer, .strange_integer => {},
        .float, .bool => unreachable,
    }

    const count = try cg.buildUnary(op, operand);
    const result = try cg.buildConvert(result_ty, count);
    return try result.materialize(cg);
}

/// Bitcast one type to another. Note: both types, input, output are expected in **direct** representation.
fn bitCast(
    cg: *CodeGen,
    dst_ty: Type,
    src_ty: Type,
    src_id: Id,
) !Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const target = zcu.getTarget();

    if (src_ty.toIntern() == dst_ty.toIntern()) return src_id;
    if (src_ty.isPtrAtRuntime(zcu) and dst_ty.isPtrAtRuntime(zcu)) {
        if (target_util.addrSpaceIsLogical(target, src_ty.ptrAddressSpace(zcu))) {
            const src_child = src_ty.childType(zcu);
            const dst_child = dst_ty.childType(zcu);
            if (!dst_child.hasRuntimeBits(zcu)) return src_id;
            if (src_child.toIntern() == dst_child.toIntern()) return src_id;
            if (src_ty.ptrInfo(zcu).packed_offset.host_size != 0 or
                dst_ty.ptrInfo(zcu).packed_offset.host_size != 0) return src_id;

            var indices: std.ArrayList(u32) = .empty;
            defer indices.deinit(gpa);
            var cur = src_child;
            while (cur.toIntern() != dst_child.toIntern()) : (try indices.append(gpa, 0)) {
                cur = switch (cur.zigTypeTag(zcu)) {
                    .array, .vector => cur.childType(zcu),
                    .@"struct" => field: {
                        for (0..cur.structFieldCount(zcu)) |i| {
                            const field_ty = cur.fieldType(i, zcu);
                            if (field_ty.hasRuntimeBits(zcu) and cur.structFieldOffset(i, zcu) == 0) break :field field_ty;
                        }
                        unreachable;
                    },
                    else => unreachable,
                };
            }
            const dst_ty_id = try cg.resolveType(dst_ty, .direct);
            return try cg.accessChain(dst_ty_id, src_id, indices.items);
        }
    }

    const dst_ty_id = try cg.resolveType(dst_ty, .direct);
    const result_id = blk: {
        // Big-int ↔ big-int bitcast: the indirect representation is an array,
        // which OpBitcast cannot operate on. The arrays are bitwise identical
        // apart from the top limb's padding; the normalize pass below fixes
        // the padding.
        if (src_ty.isInt(zcu) and dst_ty.isInt(zcu)) {
            const src_info = src_ty.intInfo(zcu);
            const dst_info = dst_ty.intInfo(zcu);
            const src_backing, const src_big = cg.backingIntBits(src_info.bits);
            const dst_backing, const dst_big = cg.backingIntBits(dst_info.bits);
            if (src_backing == dst_backing and src_big and dst_big) break :blk src_id;
        }

        // TODO: Some more cases are missing here
        //   See fn bitCast in llvm.zig

        // An elementwise vector bitcast is a scalar bitcast per lane, which also normalizes lanes
        // of strange integers.
        if (src_ty.isVector(zcu) and dst_ty.isVector(zcu) and
            src_ty.vectorLen(zcu) == dst_ty.vectorLen(zcu) and
            src_ty.childType(zcu).isNumeric(zcu) and dst_ty.childType(zcu).isNumeric(zcu))
        {
            const src_elem_ty = src_ty.childType(zcu);
            const dst_elem_ty = dst_ty.childType(zcu);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            for (0..src_ty.vectorLen(zcu)) |i| {
                const src_lane_id = try cg.extractVectorComponent(src_elem_ty, src_id, @intCast(i));
                try cg.id_scratch.append(gpa, try cg.bitCast(dst_elem_ty, src_elem_ty, src_lane_id));
            }
            break :blk try cg.constructComposite(dst_ty_id, cg.id_scratch.items[scratch_top..]);
        }

        if (src_ty.zigTypeTag(zcu) == .int and dst_ty.isPtrAtRuntime(zcu)) {
            if (target_util.addrSpaceIsLogical(target, dst_ty.ptrAddressSpace(zcu))) {
                return cg.fail(
                    "cannot cast integer to pointer with address space '{s}'",
                    .{@tagName(dst_ty.ptrAddressSpace(zcu))},
                );
            }

            const result_id = cg.allocId();
            try cg.body.emit(gpa, .OpConvertUToPtr, .{
                .id_result_type = dst_ty_id,
                .id_result = result_id,
                .integer_value = src_id,
            });
            break :blk result_id;
        }
        if (src_ty.isPtrAtRuntime(zcu) and dst_ty.zigTypeTag(zcu) == .int) {
            if (target_util.addrSpaceIsLogical(target, src_ty.ptrAddressSpace(zcu))) {
                return cg.fail(
                    "cannot cast pointer with address space '{s}' to integer",
                    .{@tagName(src_ty.ptrAddressSpace(zcu))},
                );
            }

            const result_id = cg.allocId();
            try cg.body.emit(gpa, .OpConvertPtrToU, .{
                .id_result_type = dst_ty_id,
                .id_result = result_id,
                .pointer = src_id,
            });
            break :blk result_id;
        }

        // We can only use OpBitcast for specific conversions: between numerical types, and
        // between pointers. If the resolved spir-v types fall into this category then emit OpBitcast,
        // otherwise use a temporary and perform a pointer cast.
        const can_bitcast = (src_ty.isNumeric(zcu) and dst_ty.isNumeric(zcu)) or (src_ty.isPtrAtRuntime(zcu) and dst_ty.isPtrAtRuntime(zcu));
        if (can_bitcast) {
            const result_id = cg.allocId();
            try cg.body.emit(gpa, .OpBitcast, .{
                .id_result_type = dst_ty_id,
                .id_result = result_id,
                .operand = src_id,
            });

            break :blk result_id;
        }

        if (target_util.addrSpaceIsLogical(target, .local)) {
            // Logical addressing forbids OpBitcast on pointers. Allocate
            // the temp with dst_ty so the load reads through a slot of the right type.
            const dst_ty_indirect_id = try cg.resolveType(dst_ty, .indirect);
            const tmp_id = try cg.alloc(dst_ty_indirect_id, null);
            try cg.store(dst_ty, tmp_id, src_id, .{});
            break :blk try cg.load(dst_ty, tmp_id, .{});
        }

        const dst_ptr_ty_id = try cg.ptrType(dst_ty_id, .function);

        const src_ty_indirect_id = try cg.resolveType(src_ty, .indirect);
        const tmp_id = try cg.alloc(src_ty_indirect_id, null);
        try cg.store(src_ty, tmp_id, src_id, .{});
        const casted_ptr_id = cg.allocId();
        try cg.body.emit(gpa, .OpBitcast, .{
            .id_result_type = dst_ptr_ty_id,
            .id_result = casted_ptr_id,
            .operand = tmp_id,
        });
        break :blk try cg.load(dst_ty, casted_ptr_id, .{});
    };

    // Because strange integers use sign-extended representation, we may need to normalize
    // the result here.
    // TODO: This detail could cause stuff like @as(*const i1, @ptrCast(&@as(u1, 1))) to break
    // should we change the representation of strange integers?
    if (dst_ty.zigTypeTag(zcu) == .int) {
        const info = cg.arithmeticTypeInfo(dst_ty);
        const result = try cg.normalize(cg.temporary(dst_ty, result_id), info);
        return try result.materialize(cg);
    }

    return result_id;
}

fn airUnOpSimple(cg: *CodeGen, inst: Air.Inst.Index, op: UnaryOp) !?Id {
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand = cg.temporary(cg.typeOf(un_op), try cg.resolve(un_op));
    const result = try cg.buildUnary(op, operand);
    return try result.materialize(cg);
}

fn airAbs(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const target = zcu.getTarget();
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const value = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    // Note: operand_ty may be signed, while ty is always unsigned.
    const result_ty = cg.typeOfIndex(inst);
    const operand_info = cg.arithmeticTypeInfo(value.scalar_ty);
    const result: Temporary = tmp: switch (operand_info.class) {
        .float => try cg.buildUnary(.f_abs, value),
        .integer, .strange_integer => {
            var abs_value = try cg.buildUnary(.i_abs, value);
            switch (target.os.tag) {
                .vulkan, .opengl => {
                    if (value.scalar_ty.intInfo(zcu).signedness == .signed) {
                        const abs_id = try abs_value.materialize(cg);
                        const dst_ty_id = try cg.resolveType(result_ty, .direct);
                        const cast_id = cg.allocId();
                        try cg.body.emit(cg.gpa, .OpBitcast, .{
                            .id_result_type = dst_ty_id,
                            .id_result = cast_id,
                            .operand = abs_id,
                        });
                        abs_value = cg.temporary(result_ty, cast_id);
                    }
                },
                else => {},
            }
            break :tmp try cg.normalize(abs_value, cg.arithmeticTypeInfo(result_ty));
        },
        .composite_integer => {
            const val_id = try value.materialize(cg);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const ci = try CompositeInt.init(cg, val_id, operand_info);
            const ci_z = try CompositeInt.zero(cg, operand_info);
            const is_neg = try ci.cmp(ci_z, .lt);
            const ci_neg = try ci_z.addSub(ci, false);
            const result_info = cg.arithmeticTypeInfo(result_ty);
            const limb_ty_id = try cg.limbTypeId();
            const result_limbs = try cg.id_scratch.addManyAsSlice(cg.gpa, ci.n_limbs);
            for (0..ci.n_limbs) |i| {
                result_limbs[i] = cg.allocId();
                try cg.body.emit(cg.gpa, .OpSelect, .{
                    .id_result_type = limb_ty_id,
                    .id_result = result_limbs[i],
                    .condition = is_neg,
                    .object_1 = ci_neg.limbs[i],
                    .object_2 = ci.limbs[i],
                });
            }
            const ci_result = CompositeInt.fromLimbs(cg, result_limbs, result_info);
            const normalized = try ci_result.normalize();
            break :tmp cg.temporary(result_ty, try normalized.materialize(result_ty));
        },
        .bool => unreachable,
    };
    return try result.materialize(cg);
}

fn intFromPtr(cg: *CodeGen, operand_id: Id) !Id {
    const result_type_id = try cg.resolveType(.usize, .direct);
    const result_id = cg.allocId();
    try cg.body.emit(cg.gpa, .OpConvertPtrToU, .{
        .id_result_type = result_type_id,
        .id_result = result_id,
        .pointer = operand_id,
    });
    return result_id;
}

fn airCmp(
    cg: *CodeGen,
    inst: Air.Inst.Index,
    comptime op: std.math.CompareOperator,
) !?Id {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const lhs = cg.temporary(cg.typeOf(bin_op.lhs), try cg.resolve(bin_op.lhs));
    const rhs = cg.temporary(cg.typeOf(bin_op.rhs), try cg.resolve(bin_op.rhs));
    const result = try cg.cmp(op, lhs, rhs);
    return try result.materialize(cg);
}

fn airVectorCmp(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const vec_cmp = cg.air.extraData(Air.VectorCmp, ty_pl.payload).data;
    const lhs = cg.temporary(cg.typeOf(vec_cmp.lhs), try cg.resolve(vec_cmp.lhs));
    const rhs = cg.temporary(cg.typeOf(vec_cmp.rhs), try cg.resolve(vec_cmp.rhs));
    const op = vec_cmp.compareOperator();
    const result = try cg.cmp(op, lhs, rhs);
    return try result.materialize(cg);
}

fn airCondBr(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const gpa = cg.gpa;
    const cond_br = cg.air.unwrapCondBr(inst);
    const then_body = cond_br.then_body;
    const else_body = cond_br.else_body;
    const condition_id = try cg.resolve(cond_br.condition);
    const then_label = cg.allocId();
    const else_label = cg.allocId();
    const merge_label = cg.allocId();

    try cg.body.emit(gpa, .OpSelectionMerge, .{
        .merge_block = merge_label,
        .selection_control = .{},
    });
    try cg.body.emit(gpa, .OpBranchConditional, .{
        .condition = condition_id,
        .true_label = then_label,
        .false_label = else_label,
    });

    try cg.beginSpvBlock(then_label);
    const then_next = try cg.genStructuredBody(.selection, then_body);
    const then_incoming: Block.Incoming = .{
        .src_label = cg.block_label,
        .next_block = then_next,
    };

    if (!cg.block_terminated) {
        try cg.body.emit(gpa, .OpBranch, .{ .target_label = merge_label });
    }

    try cg.beginSpvBlock(else_label);
    const else_next = try cg.genStructuredBody(.selection, else_body);
    const else_incoming: Block.Incoming = .{
        .src_label = cg.block_label,
        .next_block = else_next,
    };

    if (!cg.block_terminated) {
        try cg.body.emit(gpa, .OpBranch, .{ .target_label = merge_label });
    }

    try cg.beginSpvBlock(merge_label);
    const next_block = try cg.structuredNextBlock(&.{ then_incoming, else_incoming });

    try cg.structuredBreak(next_block);
}

fn airSwitchBr(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const target = cg.zcu.getTarget();
    const switch_br = cg.air.unwrapSwitch(inst);
    const cond_ty = cg.typeOf(switch_br.operand);
    const cond = try cg.resolve(switch_br.operand);
    var cond_indirect = try cg.convertToIndirect(cond_ty, cond);

    const cond_words: u32 = switch (cond_ty.zigTypeTag(zcu)) {
        .bool, .error_set => 1,
        .int => blk: {
            const bits = cond_ty.intInfo(zcu).bits;
            const backing_bits, const big_int = cg.backingIntBits(bits);
            if (big_int) return cg.todo("implement composite int switch", .{});
            break :blk if (backing_bits <= 32) 1 else 2;
        },
        .@"enum" => blk: {
            const int_ty = cond_ty.backingIntType(zcu);
            const int_info = int_ty.intInfo(zcu);
            const backing_bits, const big_int = cg.backingIntBits(int_info.bits);
            if (big_int) return cg.todo("implement composite int switch", .{});
            break :blk if (backing_bits <= 32) 1 else 2;
        },
        .pointer => blk: {
            cond_indirect = try cg.intFromPtr(cond_indirect);
            break :blk target.ptrBitWidth() / 32;
        },
        // TODO: Figure out which types apply here, and work around them as we can only do integers.
        else => return cg.todo("implement switch for type {s}", .{@tagName(cond_ty.zigTypeTag(zcu))}),
    };

    const num_cases = switch_br.cases_len;

    // compute the total number of scalar arms and find the last range case
    var num_conditions: u32 = 0;
    var last_range_case: ?u32 = null;
    {
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            if (case.ranges.len > 0) {
                last_range_case = case.idx;
            } else {
                num_conditions += @intCast(case.items.len);
            }
        }
    }

    // First, pre-allocate the labels for the cases.
    const case_labels = cg.allocIds(num_cases);
    // We always need the default case - if zig has none, we will generate unreachable there.
    const default_label = cg.allocId();
    const switch_default = if (last_range_case != null) cg.allocId() else default_label;

    const merge_label = cg.allocId();

    try cg.body.emit(gpa, .OpSelectionMerge, .{
        .merge_block = merge_label,
        .selection_control = .{},
    });

    // Emit the instruction before generating the blocks.
    try cg.body.emitRaw(gpa, .OpSwitch, 2 + (cond_words + 1) * num_conditions);
    cg.body.writeOperand(Id, cond_indirect);
    cg.body.writeOperand(Id, switch_default);

    // Emit the non-range cases into the OpSwitch.
    // Cases with ranges are handled by the conditional chain below.
    {
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            if (case.ranges.len > 0) continue;
            const label = case_labels.at(case.idx);

            for (case.items) |item| {
                const int_lit = cg.switchLiteralInt(cond_ty, cond_words, item);
                cg.body.writeOperand(spec.LiteralContextDependentNumber, int_lit);
                cg.body.writeOperand(Id, label);
            }
        }
    }

    var incoming_structured_blocks: std.ArrayList(Block.Incoming) = .empty;
    defer incoming_structured_blocks.deinit(gpa);
    try incoming_structured_blocks.ensureUnusedCapacity(gpa, num_cases + 1);

    // emit the range-checking chain as nested if-else inside the switch's default branch.
    // each range case becomes:
    // - check condition,
    // - if true emit case body and branch to merge,
    // - else continue to next check or default
    if (last_range_case != null) {
        const cond_tmp: Temporary = .init(cond_ty, cond);
        const bool_ty_id = try cg.resolveType(.bool, .direct);

        try cg.beginSpvBlock(switch_default);

        var it_range = switch_br.iterateCases();
        while (it_range.next()) |case| {
            if (case.ranges.len == 0) continue;

            var case_cond: ?Id = null;

            for (case.items) |item| {
                const item_tmp: Temporary = cg.temporary(cg.typeOf(item), try cg.resolve(item));
                const eq = try (try cg.cmp(.eq, cond_tmp, item_tmp)).materialize(cg);
                case_cond = if (case_cond) |prev| blk: {
                    const combined = cg.allocId();
                    try cg.body.emit(gpa, .OpLogicalOr, .{
                        .id_result_type = bool_ty_id,
                        .id_result = combined,
                        .operand_1 = prev,
                        .operand_2 = eq,
                    });
                    break :blk combined;
                } else eq;
            }

            for (case.ranges) |range| {
                const lo_tmp: Temporary = cg.temporary(cg.typeOf(range[0]), try cg.resolve(range[0]));
                const hi_tmp: Temporary = cg.temporary(cg.typeOf(range[1]), try cg.resolve(range[1]));
                const ge = try (try cg.cmp(.gte, cond_tmp, lo_tmp)).materialize(cg);
                const le = try (try cg.cmp(.lte, cond_tmp, hi_tmp)).materialize(cg);
                const in_range = cg.allocId();
                try cg.body.emit(gpa, .OpLogicalAnd, .{
                    .id_result_type = bool_ty_id,
                    .id_result = in_range,
                    .operand_1 = ge,
                    .operand_2 = le,
                });
                case_cond = if (case_cond) |prev| blk: {
                    const combined = cg.allocId();
                    try cg.body.emit(gpa, .OpLogicalOr, .{
                        .id_result_type = bool_ty_id,
                        .id_result = combined,
                        .operand_1 = prev,
                        .operand_2 = in_range,
                    });
                    break :blk combined;
                } else in_range;
            }

            const case_label = case_labels.at(case.idx);
            const is_last = case.idx == last_range_case.?;
            const next_check = if (is_last) default_label else cg.allocId();

            try cg.body.emit(gpa, .OpSelectionMerge, .{
                .merge_block = next_check,
                .selection_control = .{},
            });

            try cg.body.emit(gpa, .OpBranchConditional, .{
                .condition = case_cond.?,
                .true_label = case_label,
                .false_label = next_check,
            });

            if (!is_last) {
                try cg.beginSpvBlock(next_check);
            }
        }
    }

    // emit bodies
    var it = switch_br.iterateCases();
    while (it.next()) |case| {
        const label = case_labels.at(case.idx);

        try cg.beginSpvBlock(label);

        const next_block = try cg.genStructuredBody(.selection, case.body);
        incoming_structured_blocks.appendAssumeCapacity(.{
            .src_label = cg.block_label,
            .next_block = next_block,
        });

        try cg.body.emit(gpa, .OpBranch, .{ .target_label = merge_label });
    }

    const else_body = blk: {
        var it_else = switch_br.iterateCases();
        while (it_else.next()) |_| {}
        break :blk it_else.elseBody();
    };
    try cg.beginSpvBlock(default_label);
    if (else_body.len != 0) {
        const next_block = try cg.genStructuredBody(.selection, else_body);
        incoming_structured_blocks.appendAssumeCapacity(.{
            .src_label = cg.block_label,
            .next_block = next_block,
        });

        try cg.body.emit(gpa, .OpBranch, .{ .target_label = merge_label });
    } else {
        try cg.body.emit(gpa, .OpUnreachable, {});
    }

    try cg.beginSpvBlock(merge_label);
    const next_block = try cg.structuredNextBlock(incoming_structured_blocks.items);
    try cg.structuredBreak(next_block);
}

fn airLoopSwitchBr(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const target = cg.zcu.getTarget();
    const switch_br = cg.air.unwrapSwitch(inst);
    const cond_ty = cg.typeOf(switch_br.operand);
    const initial_cond = try cg.resolve(switch_br.operand);
    var initial_cond_indirect = try cg.convertToIndirect(cond_ty, initial_cond);

    const cond_words: u32 = switch (cond_ty.zigTypeTag(zcu)) {
        .bool, .error_set => 1,
        .int => blk: {
            const bits = cond_ty.intInfo(zcu).bits;
            const backing_bits, const big_int = cg.backingIntBits(bits);
            if (big_int) return cg.todo("implement composite int loop switch", .{});
            break :blk if (backing_bits <= 32) 1 else 2;
        },
        .@"enum" => blk: {
            const int_ty = cond_ty.backingIntType(zcu);
            const int_info = int_ty.intInfo(zcu);
            const backing_bits, const big_int = cg.backingIntBits(int_info.bits);
            if (big_int) return cg.todo("implement composite int loop switch", .{});
            break :blk if (backing_bits <= 32) 1 else 2;
        },
        .pointer => blk: {
            initial_cond_indirect = try cg.intFromPtr(initial_cond_indirect);
            break :blk target.ptrBitWidth() / 32;
        },
        else => return cg.todo("implement loop switch for type {s}", .{@tagName(cond_ty.zigTypeTag(zcu))}),
    };

    const cond_ty_id = try cg.resolveType(cond_ty, .indirect);
    const cond_var = try cg.alloc(cond_ty_id, null);
    try cg.store(cond_ty, cond_var, initial_cond_indirect, .{});

    const num_cases = switch_br.cases_len;

    var num_conditions: u32 = 0;
    var last_range_case: ?u32 = null;
    {
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            if (case.ranges.len > 0) {
                last_range_case = case.idx;
            } else {
                num_conditions += @intCast(case.items.len);
            }
        }
    }

    const case_labels = cg.allocIds(num_cases);
    const default_label = cg.allocId();
    const switch_default = if (last_range_case != null) cg.allocId() else default_label;

    const header_label = cg.allocId();
    const loop_merge = cg.allocId();
    const continue_label = cg.allocId();
    const switch_merge = cg.allocId();
    const body_label = cg.allocId();

    // switch_dispatch signals "continue the loop" by using this sentinel as the
    // next_block in structuredBreak. at switch_merge, a phi + comparison distinguishes
    // dispatch (continue) from break (exit)
    const dispatch_sentinel = try cg.constInt(.u32, @backingInt(inst));

    try cg.loop_switches.putNoClobber(gpa, inst, .{
        .cond_var = cond_var,
        .continue_label = dispatch_sentinel,
    });
    defer assert(cg.loop_switches.remove(inst));

    try cg.body.emit(gpa, .OpBranch, .{ .target_label = header_label });
    try cg.beginSpvBlock(header_label);

    try cg.body.emit(gpa, .OpLoopMerge, .{
        .merge_block = loop_merge,
        .continue_target = continue_label,
        .loop_control = .{},
    });

    try cg.body.emit(gpa, .OpBranch, .{ .target_label = body_label });
    try cg.beginSpvBlock(body_label);

    const cond = try cg.load(cond_ty, cond_var, .{});
    const cond_indirect = try cg.convertToIndirect(cond_ty, cond);

    try cg.body.emit(gpa, .OpSelectionMerge, .{
        .merge_block = switch_merge,
        .selection_control = .{},
    });

    try cg.body.emitRaw(gpa, .OpSwitch, 2 + (cond_words + 1) * num_conditions);
    cg.body.writeOperand(Id, cond_indirect);
    cg.body.writeOperand(Id, switch_default);

    // Emit the non-range cases into the OpSwitch.
    // Cases with ranges are handled by the conditional chain below.
    {
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            if (case.ranges.len > 0) continue;
            const label = case_labels.at(case.idx);

            for (case.items) |item| {
                const int_lit = cg.switchLiteralInt(cond_ty, cond_words, item);
                cg.body.writeOperand(spec.LiteralContextDependentNumber, int_lit);
                cg.body.writeOperand(Id, label);
            }
        }
    }

    var incoming_structured_blocks: std.ArrayList(Block.Incoming) = .empty;
    defer incoming_structured_blocks.deinit(gpa);
    try incoming_structured_blocks.ensureUnusedCapacity(gpa, num_cases + 1);

    if (last_range_case != null) {
        const cond_tmp: Temporary = .init(cond_ty, cond);
        const bool_ty_id = try cg.resolveType(.bool, .direct);

        try cg.beginSpvBlock(switch_default);

        var it_range = switch_br.iterateCases();
        while (it_range.next()) |case| {
            if (case.ranges.len == 0) continue;

            var case_cond: ?Id = null;

            for (case.items) |item| {
                const item_tmp: Temporary = cg.temporary(cg.typeOf(item), try cg.resolve(item));
                const eq = try (try cg.cmp(.eq, cond_tmp, item_tmp)).materialize(cg);
                case_cond = if (case_cond) |prev| blk: {
                    const combined = cg.allocId();
                    try cg.body.emit(gpa, .OpLogicalOr, .{
                        .id_result_type = bool_ty_id,
                        .id_result = combined,
                        .operand_1 = prev,
                        .operand_2 = eq,
                    });
                    break :blk combined;
                } else eq;
            }

            for (case.ranges) |range| {
                const lo_tmp: Temporary = cg.temporary(cg.typeOf(range[0]), try cg.resolve(range[0]));
                const hi_tmp: Temporary = cg.temporary(cg.typeOf(range[1]), try cg.resolve(range[1]));
                const ge = try (try cg.cmp(.gte, cond_tmp, lo_tmp)).materialize(cg);
                const le = try (try cg.cmp(.lte, cond_tmp, hi_tmp)).materialize(cg);
                const in_range = cg.allocId();
                try cg.body.emit(gpa, .OpLogicalAnd, .{
                    .id_result_type = bool_ty_id,
                    .id_result = in_range,
                    .operand_1 = ge,
                    .operand_2 = le,
                });
                case_cond = if (case_cond) |prev| blk: {
                    const combined = cg.allocId();
                    try cg.body.emit(gpa, .OpLogicalOr, .{
                        .id_result_type = bool_ty_id,
                        .id_result = combined,
                        .operand_1 = prev,
                        .operand_2 = in_range,
                    });
                    break :blk combined;
                } else in_range;
            }

            const case_label = case_labels.at(case.idx);
            const is_last = case.idx == last_range_case.?;
            const next_check = if (is_last) default_label else cg.allocId();

            try cg.body.emit(gpa, .OpSelectionMerge, .{
                .merge_block = next_check,
                .selection_control = .{},
            });

            try cg.body.emit(gpa, .OpBranchConditional, .{
                .condition = case_cond.?,
                .true_label = case_label,
                .false_label = next_check,
            });

            if (!is_last) {
                try cg.beginSpvBlock(next_check);
            }
        }
    }

    {
        var it = switch_br.iterateCases();
        while (it.next()) |case| {
            const label = case_labels.at(case.idx);
            try cg.beginSpvBlock(label);

            const next_block = try cg.genStructuredBody(.selection, case.body);
            incoming_structured_blocks.appendAssumeCapacity(.{
                .src_label = cg.block_label,
                .next_block = next_block,
            });
            try cg.body.emit(gpa, .OpBranch, .{ .target_label = switch_merge });
        }
    }

    const else_body = blk: {
        var it_else = switch_br.iterateCases();
        while (it_else.next()) |_| {}
        break :blk it_else.elseBody();
    };
    try cg.beginSpvBlock(default_label);
    if (else_body.len != 0) {
        const next_block = try cg.genStructuredBody(.selection, else_body);
        incoming_structured_blocks.appendAssumeCapacity(.{
            .src_label = cg.block_label,
            .next_block = next_block,
        });
        try cg.body.emit(gpa, .OpBranch, .{ .target_label = switch_merge });
    } else {
        try cg.body.emit(gpa, .OpUnreachable, {});
    }

    try cg.beginSpvBlock(switch_merge);
    const next_block = try cg.structuredNextBlock(incoming_structured_blocks.items);

    const is_dispatch = cg.allocId();
    const bool_ty_id = try cg.resolveType(.bool, .direct);
    try cg.body.emit(gpa, .OpIEqual, .{
        .id_result_type = bool_ty_id,
        .id_result = is_dispatch,
        .operand_1 = next_block,
        .operand_2 = dispatch_sentinel,
    });

    const dispatch_check_merge = cg.allocId();
    try cg.body.emit(gpa, .OpSelectionMerge, .{
        .merge_block = dispatch_check_merge,
        .selection_control = .{},
    });
    const exit_block = cg.allocId();
    try cg.body.emit(gpa, .OpBranchConditional, .{
        .condition = is_dispatch,
        .true_label = dispatch_check_merge,
        .false_label = exit_block,
    });

    try cg.beginSpvBlock(exit_block);
    try cg.body.emit(gpa, .OpBranch, .{ .target_label = loop_merge });

    try cg.beginSpvBlock(dispatch_check_merge);
    try cg.body.emit(gpa, .OpBranch, .{ .target_label = continue_label });

    try cg.beginSpvBlock(continue_label);
    try cg.body.emit(gpa, .OpBranch, .{ .target_label = header_label });

    try cg.beginSpvBlock(loop_merge);
    try cg.structuredBreak(next_block);
}

fn airSwitchDispatch(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const br = cg.air.instructions.items(.data)[@backingInt(inst)].br;
    const loop_switch = cg.loop_switches.get(br.block_inst).?;
    const cond_ty = cg.typeOf(br.operand);
    const operand = try cg.resolve(br.operand);
    const operand_indirect = try cg.convertToIndirect(cond_ty, operand);

    try cg.store(cond_ty, loop_switch.cond_var, operand_indirect, .{});
    try cg.structuredBreak(loop_switch.continue_label);
}

/// Returns the OpSwitch literal int corresponding to ref (case of the switch)
/// where ty is the type we switch on and words is the width of the literal
/// (words = 1 means up to 32 bits, and 2 means 64 bits).
fn switchLiteralInt(
    cg: *CodeGen,
    ty: Type,
    words: u32,
    ref: Air.Inst.Ref,
) spec.LiteralContextDependentNumber {
    const zcu = cg.zcu;
    const is_enum = ty.zigTypeTag(zcu) == .@"enum";
    const int_ty = if (is_enum) ty.backingIntType(zcu) else ty;
    const case_value: Value = .fromInterned(ref.toInterned().?);
    const value = if (is_enum) case_value.backingInt(zcu) else case_value;
    const bits: u16 = switch (int_ty.zigTypeTag(zcu)) {
        .int => cg.backingIntBits(int_ty.intInfo(zcu).bits).@"0",
        else => @intCast(words * 32),
    };
    const int_val: u64 = switch (int_ty.zigTypeTag(zcu)) {
        .int => if (int_ty.isSignedInt(zcu))
            @bitCast(value.toSignedInt(zcu))
        else
            value.toUnsignedInt(zcu),
        .bool, .pointer => value.toUnsignedInt(zcu),
        .error_set => value.getErrorInt(zcu),
        else => unreachable,
    };
    return cg.literalInt(bits, int_val);
}

fn airTry(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const unwrapped_try = cg.air.unwrapTry(inst);
    const body = unwrapped_try.else_body;

    const err_union_id = try cg.resolve(unwrapped_try.error_union);
    const err_union_ty = cg.air.typeOf(unwrapped_try.error_union, &zcu.intern_pool);
    const payload_ty = cg.typeOfIndex(inst);
    const bool_ty_id = try cg.resolveType(.bool, .direct);
    const eu_layout = cg.errorUnionLayout(payload_ty);

    if (!err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
        const err_id = if (eu_layout.payload_has_bits)
            try cg.extractField(.anyerror, err_union_id, eu_layout.errorFieldIndex())
        else
            err_union_id;

        const zero_id = try cg.constInt(.anyerror, 0);
        const is_err_id = cg.allocId();
        try cg.body.emit(gpa, .OpINotEqual, .{
            .id_result_type = bool_ty_id,
            .id_result = is_err_id,
            .operand_1 = err_id,
            .operand_2 = zero_id,
        });

        // When there is an error, we must evaluate `body`. Otherwise we must continue
        // with the current body.
        // Just generate a new block here, then generate a new block inline for the remainder of the body.

        const err_block = cg.allocId();
        const ok_block = cg.allocId();

        // According to AIR documentation, this block is guaranteed
        // to not break and end in a return instruction. Thus,
        // we can just naively use the ok block as the merge block here.
        try cg.body.emit(gpa, .OpSelectionMerge, .{
            .merge_block = ok_block,
            .selection_control = .{},
        });

        try cg.body.emit(gpa, .OpBranchConditional, .{
            .condition = is_err_id,
            .true_label = err_block,
            .false_label = ok_block,
        });

        try cg.beginSpvBlock(err_block);
        for (body) |body_inst| try cg.genInst(body_inst);

        try cg.beginSpvBlock(ok_block);
    }

    if (!eu_layout.payload_has_bits) {
        return null;
    }

    // Now just extract the payload, if required.
    return try cg.extractField(payload_ty, err_union_id, eu_layout.payloadFieldIndex());
}

fn sliceOrArrayPtr(cg: *CodeGen, operand_id: Id, ty: Type) !Id {
    const zcu = cg.zcu;
    if (ty.isSlice(zcu)) {
        const ptr_ty = ty.slicePtrFieldType(zcu);
        return cg.extractField(ptr_ty, operand_id, 0);
    }
    return operand_id;
}

fn airDbgStmt(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const zcu = cg.zcu;
    const dbg_stmt = cg.air.instructions.items(.data)[@backingInt(inst)].dbg_stmt;
    const path = zcu.navFileScope(cg.owner_nav).sub_file_path;

    if (zcu.comp.config.root_strip) return;

    const path_id = cg.allocId();
    try cg.module.emit(cg.gpa, .OpString, .{
        .id_result = path_id,
        .string = path,
    });
    try cg.body.emit(cg.gpa, .OpLine, .{
        .file = path_id,
        .line = cg.base_line + dbg_stmt.line + 1,
        .column = dbg_stmt.column + 1,
    });
}

fn airDbgInlineBlock(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const block = cg.air.unwrapDbgBlock(inst);
    const old_base_line = cg.base_line;
    defer cg.base_line = old_base_line;
    cg.base_line = zcu.navSrcLine(zcu.funcInfo(block.func).owner_nav);
    return cg.lowerBlock(inst, block.body);
}

fn airDbgVar(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    // A comptime-known value has no runtime variable of its own to name, and lowering it only to
    // name it can fail, as for a slice of a global constant.
    if (pl_op.operand.toInterned() != null) return;
    const target_id = switch (try cg.resolvePtr(pl_op.operand)) {
        .tracked => return,
        .id => |id| id,
    };
    const name: Air.NullTerminatedString = @fromBackingInt(@intCast(pl_op.payload));
    try cg.debugName(target_id, name.toSlice(cg.air));
}

fn airIsNull(cg: *CodeGen, inst: Air.Inst.Index, is_pointer: bool, pred: enum { is_null, is_non_null }) !?Id {
    const zcu = cg.zcu;
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand_id = try cg.resolve(un_op);
    const operand_ty = cg.typeOf(un_op);
    const optional_ty = if (is_pointer) operand_ty.childType(zcu) else operand_ty;
    const payload_ty = optional_ty.optionalChild(zcu);

    const bool_ty_id = try cg.resolveType(.bool, .direct);

    if (optional_ty.optionalReprIsPayload(zcu)) {
        // Pointer payload represents nullability: pointer or slice.
        const loaded_id = if (is_pointer)
            try cg.load(optional_ty, operand_id, .{})
        else
            operand_id;

        const ptr_ty = if (payload_ty.isSlice(zcu))
            payload_ty.slicePtrFieldType(zcu)
        else
            payload_ty;

        const ptr_id = if (payload_ty.isSlice(zcu))
            try cg.extractField(ptr_ty, loaded_id, 0)
        else
            loaded_id;

        const ptr_ty_id = try cg.resolveType(ptr_ty, .direct);
        const null_id = try cg.constNull(ptr_ty_id);
        const null_tmp: Temporary = .init(ptr_ty, null_id);
        const ptr: Temporary = .init(ptr_ty, ptr_id);

        const op: std.math.CompareOperator = switch (pred) {
            .is_null => .eq,
            .is_non_null => .neq,
        };
        const result = try cg.cmp(op, ptr, null_tmp);
        return try result.materialize(cg);
    }

    const is_non_null_id = blk: {
        if (is_pointer) {
            if (payload_ty.hasRuntimeBits(zcu)) {
                const storage_class = cg.storageClass(operand_ty.ptrAddressSpace(zcu));
                const bool_indirect_ty_id = try cg.resolveType(.bool, .indirect);
                const bool_ptr_ty_id = try cg.ptrType(bool_indirect_ty_id, storage_class);
                const tag_ptr_id = try cg.accessChain(bool_ptr_ty_id, operand_id, &.{1});
                break :blk try cg.load(.bool, tag_ptr_id, .{});
            }

            break :blk try cg.load(.bool, operand_id, .{});
        }

        break :blk if (payload_ty.hasRuntimeBits(zcu))
            try cg.extractField(.bool, operand_id, 1)
        else
            // Optional representation is bool indicating whether the optional is set
            // Optionals with no payload are represented as an (indirect) bool, so convert
            // it back to the direct bool here.
            try cg.convertToDirect(.bool, operand_id);
    };

    return switch (pred) {
        .is_null => blk: {
            // Invert condition
            const result_id = cg.allocId();
            try cg.body.emit(cg.gpa, .OpLogicalNot, .{
                .id_result_type = bool_ty_id,
                .id_result = result_id,
                .operand = is_non_null_id,
            });
            break :blk result_id;
        },
        .is_non_null => is_non_null_id,
    };
}

fn airIsErr(cg: *CodeGen, inst: Air.Inst.Index, pred: enum { is_err, is_non_err }) !?Id {
    const zcu = cg.zcu;
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const operand_id = try cg.resolve(un_op);
    const err_union_ty = cg.typeOf(un_op);

    if (err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
        return try cg.constBool(pred == .is_non_err, .direct);
    }

    const payload_ty = err_union_ty.errorUnionPayload(zcu);
    const eu_layout = cg.errorUnionLayout(payload_ty);
    const bool_ty_id = try cg.resolveType(.bool, .direct);

    const error_id = if (!eu_layout.payload_has_bits)
        operand_id
    else
        try cg.extractField(.anyerror, operand_id, eu_layout.errorFieldIndex());

    const result_id = cg.allocId();
    switch (pred) {
        inline else => |pred_ct| try cg.body.emit(
            cg.gpa,
            switch (pred_ct) {
                .is_err => .OpINotEqual,
                .is_non_err => .OpIEqual,
            },
            .{
                .id_result_type = bool_ty_id,
                .id_result = result_id,
                .operand_1 = error_id,
                .operand_2 = try cg.constInt(.anyerror, 0),
            },
        ),
    }
    return result_id;
}

fn airLoad(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const pt = cg.pt;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const ptr_ty = cg.typeOf(ty_op.operand);
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const elem_ty = cg.typeOfIndex(inst);
    const ptr = try cg.resolvePtr(ty_op.operand);
    assert(ptr_info.child == elem_ty.toIntern());

    const operand_ptr_id = switch (ptr) {
        .tracked => |t| return t.slot.*.?,
        .id => |id| id,
    };

    if (ptr_info.packed_offset.host_size != 0 and
        ptr_info.flags.vector_index == .none)
    {
        const host_bits: u16 = ptr_info.packed_offset.host_size * 8;
        if (cg.backingIntBits(host_bits).@"1") {
            return cg.todo("packed field access with composite backing integers", .{});
        }
        const elem_bit_size: u16 = @intCast(elem_ty.bitSize(zcu));
        const host_int_ty = try pt.intType(.unsigned, host_bits);
        const host_val = try cg.load(host_int_ty, operand_ptr_id, .{ .is_volatile = ptr_info.flags.is_volatile });
        const signedness: Signedness = if (elem_ty.isInt(zcu)) elem_ty.intInfo(zcu).signedness else .unsigned;
        const field_int_ty = try pt.intType(signedness, elem_bit_size);
        const narrowed = if (ptr_info.packed_offset.bit_offset > 0) blk: {
            const bit_offset_id = try cg.constInt(host_int_ty, ptr_info.packed_offset.bit_offset);
            const shifted = try cg.buildBinary(.OpShiftRightLogical, .{ .scalar_ty = host_int_ty, .value = .{ .singleton = host_val } }, .{ .scalar_ty = host_int_ty, .value = .{ .singleton = bit_offset_id } });
            break :blk try shifted.materialize(cg);
        } else host_val;
        const result_id = blk: {
            if (cg.backingIntBits(elem_bit_size).@"0" == cg.backingIntBits(host_bits).@"0")
                break :blk try cg.bitCast(field_int_ty, host_int_ty, narrowed);
            const trunc = try cg.buildConvert(field_int_ty, .{ .scalar_ty = host_int_ty, .value = .{ .singleton = narrowed } });
            const normalized = try cg.normalize(trunc, cg.arithmeticTypeInfo(field_int_ty));
            break :blk try normalized.materialize(cg);
        };
        if (elem_ty.ip_index == .bool_type) return try cg.convertToDirect(.bool, result_id);
        if (elem_ty.isInt(zcu)) return result_id;
        return try cg.bitCast(elem_ty, field_int_ty, result_id);
    }

    const ptr_id = switch (ptr_info.flags.vector_index) {
        .none => operand_ptr_id,
        else => |index| ptr_id: {
            const elem_ptr_ty_id = try cg.ptrType(
                try cg.resolveType(elem_ty, .indirect),
                cg.storageClass(ptr_info.flags.address_space),
            );
            break :ptr_id try cg.accessChain(elem_ptr_ty_id, operand_ptr_id, &.{@backingInt(index)});
        },
    };
    return try cg.load(elem_ty, ptr_id, .{
        .is_volatile = ptr_info.flags.is_volatile,
        .ptr_address_space = ptr_info.flags.address_space,
    });
}

fn ptrElemPtr(
    cg: *CodeGen,
    mode: enum { single_array_ptr, many_ptr },
    as: std.lang.AddressSpace,
    elem_ty: Type,
    ptr_id: Id,
    index_id: Id,
) !Id {
    // Construct new pointer type for the resulting pointer
    const elem_is_block = cg.block_var_ids.contains(ptr_id);
    const elem_ty_id = try cg.pointeeType(as, elem_ty, elem_is_block);
    const elem_ptr_ty_id = try cg.ptrType(elem_ty_id, cg.storageClass(as));
    const result_id = switch (mode) {
        .single_array_ptr => id: {
            // Pointer-to-array. In this case, the resulting pointer is not of the same type
            // as the ptr_ty (we want a *T, not a *[N]T), and hence we need to use accessChain.
            break :id try cg.accessChainId(elem_ptr_ty_id, ptr_id, &.{index_id});
        },
        .many_ptr => id: {
            // Resulting pointer type is the same as the ptr_ty, so use ptrAccessChain
            break :id try cg.ptrAccessChain(as, elem_ptr_ty_id, ptr_id, index_id, &.{});
        },
    };
    // The element pointee was built as a block root above, so record the derived
    // pointer too. `load` and `store` consult this set to pick the same layout
    // variant. Without it they resolve the undecorated struct and emit an OpLoad
    // whose result type does not match the pointee.
    if (elem_is_block) try cg.block_var_ids.put(cg.gpa, result_id, {});
    return result_id;
}

fn airRet(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const operand = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const ret_ty = cg.typeOf(operand);
    if (!ret_ty.hasRuntimeBits(zcu)) {
        const fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
        if (Type.fromInterned(fn_info.return_type).isError(zcu)) {
            // Functions with an empty error set are emitted with an error code
            // return type and return zero so they can be function pointers coerced
            // to functions that return anyerror.
            const no_err_id = try cg.constInt(.anyerror, 0);
            return try cg.body.emit(gpa, .OpReturnValue, .{ .value = no_err_id });
        } else {
            return try cg.body.emit(gpa, .OpReturn, {});
        }
    }

    const operand_id = try cg.resolve(operand);
    try cg.body.emit(gpa, .OpReturnValue, .{ .value = operand_id });
}

fn airRetLoad(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const un_op = cg.air.instructions.items(.data)[@backingInt(inst)].un_op;
    const ptr_ty = cg.typeOf(un_op);
    const ret_ty = ptr_ty.childType(zcu);

    if (!ret_ty.hasRuntimeBits(zcu)) {
        const fn_info = zcu.typeToFunc(zcu.navValue(cg.owner_nav).typeOf(zcu)).?;
        if (Type.fromInterned(fn_info.return_type).isError(zcu)) {
            // Functions with an empty error set are emitted with an error code
            // return type and return zero so they can be function pointers coerced
            // to functions that return anyerror.
            const no_err_id = try cg.constInt(.anyerror, 0);
            return try cg.body.emit(gpa, .OpReturnValue, .{ .value = no_err_id });
        } else {
            return try cg.body.emit(gpa, .OpReturn, {});
        }
    }

    const value = switch (try cg.resolvePtr(un_op)) {
        .tracked => |t| t.slot.*.?,
        .id => |ptr| try cg.load(ret_ty, ptr, .{ .is_volatile = ptr_ty.isVolatilePtr(zcu) }),
    };
    try cg.body.emit(gpa, .OpReturnValue, .{
        .value = value,
    });
}

fn airStore(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const zcu = cg.zcu;
    const pt = cg.pt;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const elem_ty: Type = .fromInterned(ptr_info.child);
    const value_id = try cg.resolve(bin_op.rhs);
    const operand_ptr_id = switch (try cg.resolvePtr(bin_op.lhs)) {
        .tracked => |t| {
            t.slot.* = value_id;
            return;
        },
        .id => |id| id,
    };

    if (ptr_info.packed_offset.host_size != 0 and
        ptr_info.flags.vector_index == .none)
    {
        const host_bits: u16 = ptr_info.packed_offset.host_size * 8;
        if (cg.backingIntBits(host_bits).@"1") {
            return cg.todo("packed field access with composite backing integers", .{});
        }
        const host_int_ty = try pt.intType(.unsigned, host_bits);
        const host_val = try cg.load(host_int_ty, operand_ptr_id, .{ .is_volatile = ptr_info.flags.is_volatile });
        const elem_bit_size: u16 = @intCast(elem_ty.bitSize(zcu));
        const signedness: Signedness = if (elem_ty.isInt(zcu)) elem_ty.intInfo(zcu).signedness else .unsigned;
        const field_int_ty = try pt.intType(signedness, elem_bit_size);

        var value_as_int: Id = undefined;
        if (elem_ty.ip_index == .bool_type) {
            value_as_int = try cg.convertToIndirect(.bool, value_id);
            value_as_int = try cg.bitCast(field_int_ty, .u1, value_as_int);
        } else if (elem_ty.isInt(zcu)) {
            value_as_int = value_id;
        } else {
            value_as_int = try cg.bitCast(field_int_ty, elem_ty, value_id);
        }

        const extended = blk: {
            if (cg.backingIntBits(elem_bit_size).@"0" == cg.backingIntBits(host_bits).@"0")
                break :blk try cg.bitCast(host_int_ty, field_int_ty, value_as_int);
            const conv = try cg.buildConvert(host_int_ty, .{ .scalar_ty = field_int_ty, .value = .{ .singleton = value_as_int } });
            break :blk try conv.materialize(cg);
        };

        const bit_offset = ptr_info.packed_offset.bit_offset;
        const field_mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - elem_bit_size));
        const host_mask = if (host_bits == 64) @as(u64, std.math.maxInt(u64)) else (@as(u64, 1) << @as(u6, @intCast(host_bits))) - 1;
        const clear_mask = ~(field_mask << @as(u6, @intCast(bit_offset))) & host_mask;
        const clear_mask_id = try cg.constInt(host_int_ty, clear_mask);
        const cleared = try cg.buildBinary(.OpBitwiseAnd, .{ .scalar_ty = host_int_ty, .value = .{ .singleton = host_val } }, .{ .scalar_ty = host_int_ty, .value = .{ .singleton = clear_mask_id } });
        const field_mask_id = try cg.constInt(host_int_ty, field_mask);
        const masked = try cg.buildBinary(
            .OpBitwiseAnd,
            cg.temporary(host_int_ty, extended),
            cg.temporary(host_int_ty, field_mask_id),
        );
        const bit_offset_id = try cg.constInt(host_int_ty, bit_offset);
        const shifted_val = try cg.buildBinary(.OpShiftLeftLogical, masked, .{ .scalar_ty = host_int_ty, .value = .{ .singleton = bit_offset_id } });
        const combined = try cg.buildBinary(.OpBitwiseOr, cleared, shifted_val);
        const combined_id = try combined.materialize(cg);

        try cg.store(host_int_ty, operand_ptr_id, combined_id, .{ .is_volatile = ptr_info.flags.is_volatile });
        return;
    }

    const ptr_id = switch (ptr_info.flags.vector_index) {
        .none => operand_ptr_id,
        else => |index| ptr_id: {
            const elem_ptr_ty_id = try cg.ptrType(
                try cg.resolveType(elem_ty, .indirect),
                cg.storageClass(ptr_info.flags.address_space),
            );
            break :ptr_id try cg.accessChain(elem_ptr_ty_id, operand_ptr_id, &.{@backingInt(index)});
        },
    };

    try cg.store(elem_ty, ptr_id, value_id, .{
        .is_volatile = ptr_info.flags.is_volatile,
        .ptr_address_space = ptr_info.flags.address_space,
    });
}

fn airFloatCast(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    const dest_ty = cg.typeOfIndex(inst);
    const result = try cg.buildConvert(dest_ty, operand);
    return try result.materialize(cg);
}

fn airIntCast(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const src = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    const dst_ty = cg.typeOfIndex(inst);
    const src_info = cg.arithmeticTypeInfo(src.scalar_ty);
    const dst_info = cg.arithmeticTypeInfo(dst_ty);
    const src_composite = src_info.class == .composite_integer;
    const dst_composite = dst_info.class == .composite_integer;

    if (src_composite or dst_composite) {
        const gpa = cg.gpa;
        const scratch_top = cg.id_scratch.items.len;
        defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);

        if (src_composite and dst_composite) {
            const src_id = try src.materialize(cg);
            const limb_bits = cg.bigIntBits();
            const limb_ty = cg.limbType();
            const limb_ty_id = try cg.limbTypeId();
            const src_n: u16 = src_info.backing_bits / limb_bits;
            const dst_n: u16 = dst_info.backing_bits / limb_bits;
            const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, dst_n);
            const min_n = @min(src_n, dst_n);
            for (0..min_n) |i| {
                result_limbs[i] = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = result_limbs[i],
                    .composite = src_id,
                    .indexes = &.{@as(u32, @intCast(i))},
                });
            }
            if (dst_n > src_n) {
                const fill = if (src_info.signedness == .signed) blk: {
                    const signed_limb_ty: Type = if (limb_bits == 64) .i64 else .i32;
                    const signed_limb_ty_id = try cg.resolveType(signed_limb_ty, .direct);
                    const msb = result_limbs[src_n - 1];
                    const msb_signed = cg.allocId();
                    try cg.body.emit(gpa, .OpBitcast, .{
                        .id_result_type = signed_limb_ty_id,
                        .id_result = msb_signed,
                        .operand = msb,
                    });
                    const shift_amt = try cg.constInt(signed_limb_ty, @as(u64, limb_bits - 1));
                    const sign_ext = cg.allocId();
                    try cg.body.emit(gpa, .OpShiftRightArithmetic, .{
                        .id_result_type = signed_limb_ty_id,
                        .id_result = sign_ext,
                        .base = msb_signed,
                        .shift = shift_amt,
                    });
                    const back = cg.allocId();
                    try cg.body.emit(gpa, .OpBitcast, .{
                        .id_result_type = limb_ty_id,
                        .id_result = back,
                        .operand = sign_ext,
                    });
                    break :blk back;
                } else try cg.constInt(limb_ty, @as(u64, 0));
                for (min_n..dst_n) |i| {
                    result_limbs[i] = fill;
                }
            }
            const ci = CompositeInt.fromLimbs(cg, result_limbs, dst_info);
            const normalized = try ci.normalize();
            return try normalized.materialize(dst_ty);
        } else if (src_composite and !dst_composite) {
            const src_id = try src.materialize(cg);
            const limb_bits = cg.bigIntBits();
            const limb_ty = cg.limbType();
            const limb_ty_id = try cg.limbTypeId();
            if (dst_info.backing_bits <= limb_bits) {
                const limb0 = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = limb0,
                    .composite = src_id,
                    .indexes = &.{@as(u32, 0)},
                });
                const tmp: Temporary = .init(limb_ty, limb0);
                const converted = try cg.buildConvert(dst_ty, tmp);
                const result = if (dst_info.bits < src_info.bits)
                    try cg.normalize(converted, dst_info)
                else
                    converted;
                return try result.materialize(cg);
            } else {
                assert(limb_bits == 32); // dst > 64 while limbs are 64 shouldn't happen — dst fits in one 64-bit limb.
                const limb0 = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = limb0,
                    .composite = src_id,
                    .indexes = &.{@as(u32, 0)},
                });
                const limb1 = cg.allocId();
                try cg.body.emit(gpa, .OpCompositeExtract, .{
                    .id_result_type = limb_ty_id,
                    .id_result = limb1,
                    .composite = src_id,
                    .indexes = &.{@as(u32, 1)},
                });
                const u64_ty_id = try cg.resolveType(.u64, .direct);
                const lo = cg.allocId();
                try cg.body.emit(gpa, .OpUConvert, .{
                    .id_result_type = u64_ty_id,
                    .id_result = lo,
                    .unsigned_value = limb0,
                });
                const hi = cg.allocId();
                try cg.body.emit(gpa, .OpUConvert, .{
                    .id_result_type = u64_ty_id,
                    .id_result = hi,
                    .unsigned_value = limb1,
                });
                const shift32 = try cg.constInt(.u64, @as(u64, 32));
                const hi_shifted = cg.allocId();
                try cg.body.emit(gpa, .OpShiftLeftLogical, .{
                    .id_result_type = u64_ty_id,
                    .id_result = hi_shifted,
                    .base = hi,
                    .shift = shift32,
                });
                const combined = cg.allocId();
                try cg.body.emit(gpa, .OpBitwiseOr, .{
                    .id_result_type = u64_ty_id,
                    .id_result = combined,
                    .operand_1 = lo,
                    .operand_2 = hi_shifted,
                });
                const tmp: Temporary = .init(.u64, combined);
                const converted = try cg.buildConvert(dst_ty, tmp);
                const result = if (dst_info.bits < src_info.bits)
                    try cg.normalize(converted, dst_info)
                else
                    converted;
                return try result.materialize(cg);
            }
        } else {
            const limb_bits = cg.bigIntBits();
            const limb_ty = cg.limbType();
            const limb_ty_id = try cg.limbTypeId();
            const dst_n: u16 = dst_info.backing_bits / limb_bits;
            const result_limbs = try cg.id_scratch.addManyAsSlice(gpa, dst_n);

            if (src_info.backing_bits <= limb_bits) {
                const converted = try cg.buildConvert(limb_ty, src);
                result_limbs[0] = try converted.materialize(cg);
            } else {
                const src_as_u64 = try cg.buildConvert(.u64, src);
                const src_id = try src_as_u64.materialize(cg);
                result_limbs[0] = cg.allocId();
                try cg.body.emit(gpa, .OpUConvert, .{
                    .id_result_type = limb_ty_id,
                    .id_result = result_limbs[0],
                    .unsigned_value = src_id,
                });
                const u64_ty_id = try cg.resolveType(.u64, .direct);
                const shift32 = try cg.constInt(.u64, @as(u64, 32));
                const hi = cg.allocId();
                try cg.body.emit(gpa, .OpShiftRightLogical, .{
                    .id_result_type = u64_ty_id,
                    .id_result = hi,
                    .base = src_id,
                    .shift = shift32,
                });
                result_limbs[1] = cg.allocId();
                try cg.body.emit(gpa, .OpUConvert, .{
                    .id_result_type = limb_ty_id,
                    .id_result = result_limbs[1],
                    .unsigned_value = hi,
                });
            }
            // Sign/zero-extend remaining limbs.
            const fill_start: u16 = if (src_info.backing_bits <= limb_bits) 1 else 2;
            const fill = if (src_info.signedness == .signed) blk: {
                const signed_limb_ty: Type = if (limb_bits == 64) .i64 else .i32;
                const signed_limb_ty_id = try cg.resolveType(signed_limb_ty, .direct);
                const msb = result_limbs[fill_start - 1];
                const msb_signed = cg.allocId();
                try cg.body.emit(gpa, .OpBitcast, .{
                    .id_result_type = signed_limb_ty_id,
                    .id_result = msb_signed,
                    .operand = msb,
                });
                const shift_amt = try cg.constInt(signed_limb_ty, @as(u64, limb_bits - 1));
                const sign_ext = cg.allocId();
                try cg.body.emit(gpa, .OpShiftRightArithmetic, .{
                    .id_result_type = signed_limb_ty_id,
                    .id_result = sign_ext,
                    .base = msb_signed,
                    .shift = shift_amt,
                });
                const back = cg.allocId();
                try cg.body.emit(gpa, .OpBitcast, .{
                    .id_result_type = limb_ty_id,
                    .id_result = back,
                    .operand = sign_ext,
                });
                break :blk back;
            } else try cg.constInt(limb_ty, @as(u64, 0));
            for (fill_start..dst_n) |i| {
                result_limbs[i] = fill;
            }
            const ci = CompositeInt.fromLimbs(cg, result_limbs, dst_info);
            const normalized = try ci.normalize();
            return try normalized.materialize(dst_ty);
        }
    }

    const converted = try cg.buildConvert(dst_ty, src);

    // Make sure to normalize the result if shrinking.
    // Because strange ints are sign extended in their backing
    // type, we don't need to normalize when growing the type. The
    // representation is already the same.
    const result = if (dst_info.bits < src_info.bits)
        try cg.normalize(converted, dst_info)
    else
        converted;

    return try result.materialize(cg);
}

fn airUnwrapOptional(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_id = try cg.resolve(ty_op.operand);
    const optional_ty = cg.typeOf(ty_op.operand);
    const payload_ty = cg.typeOfIndex(inst);

    if (!payload_ty.hasRuntimeBits(zcu)) return null;

    if (optional_ty.optionalReprIsPayload(zcu)) {
        return operand_id;
    }

    return try cg.extractField(payload_ty, operand_id, 0);
}

fn unionInit(
    cg: *CodeGen,
    ty: Type,
    active_field: u32,
    payload: ?Id,
) !Id {
    // To initialize a union, generate a temporary variable with the
    // union type, then get the field pointer and pointer-cast it to the
    // right type to store it. Finally load the entire union.

    // Note: The result here is not cached, because it generates runtime code.

    const pt = cg.pt;
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    const union_ty = zcu.typeToUnion(ty).?;
    const tag_ty: Type = .fromInterned(union_ty.enum_tag_type);

    const layout = cg.unionLayout(ty);
    const payload_ty: Type = .fromInterned(union_ty.field_types.get(ip)[active_field]);

    assert(union_ty.layout != .@"bitpack");
    if (union_ty.layout == .auto) {
        if (ty.unionHasAllZeroBitFieldTypes(zcu)) {
            const runtime_tag_ty = ty.unionTagTypeRuntime(zcu).?;
            const tag_val = try pt.enumValueFieldIndex(runtime_tag_ty, active_field);
            return try cg.constant(runtime_tag_ty, tag_val, .indirect);
        }
        const ty_id = try cg.resolveType(ty, .indirect);
        const tmp_id = try cg.alloc(ty_id, null);
        if (payload) |payload_id| {
            const payload_ty_id = try cg.resolveType(payload_ty, .indirect);
            const ptr_ty_id = try cg.ptrType(payload_ty_id, .function);
            const payload_ptr_id = try cg.accessChain(ptr_ty_id, tmp_id, &.{active_field});
            try cg.store(payload_ty, payload_ptr_id, payload_id, .{});
        }
        if (ty.unionTagTypeRuntime(zcu)) |runtime_tag_ty| {
            const tag_val = try pt.enumValueFieldIndex(runtime_tag_ty, active_field);
            const tag_id = try cg.constant(runtime_tag_ty, tag_val, .indirect);
            const tag_ptr_ty_id = try cg.ptrType(try cg.resolveType(runtime_tag_ty, .indirect), .function);
            const tag_ptr_id = try cg.accessChain(tag_ptr_ty_id, tmp_id, &.{union_ty.field_types.len});
            try cg.store(runtime_tag_ty, tag_ptr_id, tag_id, .{});
        }
        return try cg.load(ty, tmp_id, .{});
    }

    const tag_int = if (layout.tag_size != 0) blk: {
        const tag_val = try pt.enumValueFieldIndex(tag_ty, active_field);
        const tag_int_val = tag_val.backingInt(zcu);
        break :blk tag_int_val.toUnsignedInt(zcu);
    } else 0;

    if (!layout.has_payload) {
        return try cg.constInt(tag_ty, tag_int);
    }

    const ty_id = try cg.resolveType(ty, .indirect);
    const tmp_id = try cg.alloc(ty_id, null);

    if (layout.tag_size != 0) {
        const tag_ty_id = try cg.resolveType(tag_ty, .indirect);
        const tag_ptr_ty_id = try cg.ptrType(tag_ty_id, .function);
        const ptr_id = try cg.accessChain(tag_ptr_ty_id, tmp_id, &.{@as(u32, @intCast(layout.tag_index))});
        const tag_id = try cg.constInt(tag_ty, tag_int);
        try cg.store(tag_ty, ptr_id, tag_id, .{});
    }

    if (payload_ty.hasRuntimeBits(zcu)) {
        const layout_payload_ty_id = try cg.resolveType(layout.payload_ty, .indirect);
        const pl_ptr_ty_id = try cg.ptrType(layout_payload_ty_id, .function);
        const pl_ptr_id = try cg.accessChain(pl_ptr_ty_id, tmp_id, &.{layout.payload_index});
        const active_pl_ptr_id = if (!layout.payload_ty.eql(payload_ty)) blk: {
            const payload_ty_id = try cg.resolveType(payload_ty, .indirect);
            const active_pl_ptr_ty_id = try cg.ptrType(payload_ty_id, .function);
            const active_pl_ptr_id = cg.allocId();
            try cg.body.emit(cg.gpa, .OpBitcast, .{
                .id_result_type = active_pl_ptr_ty_id,
                .id_result = active_pl_ptr_id,
                .operand = pl_ptr_id,
            });
            break :blk active_pl_ptr_id;
        } else pl_ptr_id;

        try cg.store(payload_ty, active_pl_ptr_id, payload.?, .{});
    } else {
        assert(payload == null);
    }

    // Just leave the padding fields uninitialized...
    // TODO: Or should we initialize them with undef explicitly?

    return try cg.load(ty, tmp_id, .{});
}

fn airUnwrapOptionalPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_id = try cg.resolve(ty_op.operand);
    const operand_ty = cg.typeOf(ty_op.operand);
    const optional_ty = operand_ty.childType(zcu);
    const payload_ty = optional_ty.optionalChild(zcu);
    const result_ty = cg.typeOfIndex(inst);
    const result_ty_id = try cg.resolveType(result_ty, .direct);

    if (!payload_ty.hasRuntimeBits(zcu)) {
        // There is no payload, but we still need to return a valid pointer.
        // We can just return anything here, so just return a pointer to the operand.
        return try cg.bitCast(result_ty, operand_ty, operand_id);
    }

    if (optional_ty.optionalReprIsPayload(zcu)) {
        // They are the same value.
        return try cg.bitCast(result_ty, operand_ty, operand_id);
    }

    return try cg.accessChain(result_ty_id, operand_id, &.{0});
}

fn airSetOptionalPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;

    const ptr_ty = cg.typeOf(ty_op.operand);
    const ptr_id = try cg.resolve(ty_op.operand);

    const optional_ty = ptr_ty.childType(zcu);
    const payload_ty = optional_ty.optionalChild(zcu);
    const result_ty = cg.typeOfIndex(inst);

    if (optional_ty.optionalReprIsPayload(zcu)) {
        return try cg.bitCast(result_ty, ptr_ty, ptr_id);
    }

    const storage_class = cg.storageClass(ptr_ty.ptrAddressSpace(zcu));
    const bool_indirect_ty_id = try cg.resolveType(.bool, .indirect);
    const bool_ptr_ty_id = try cg.ptrType(bool_indirect_ty_id, storage_class);
    const result_ty_id = try cg.resolveType(result_ty, .direct);

    const bool_ptr_id, const ret = switch (payload_ty.hasRuntimeBits(zcu)) {
        true => .{
            try cg.accessChain(bool_ptr_ty_id, ptr_id, &.{1}),
            try cg.accessChain(result_ty_id, ptr_id, &.{0}),
        },
        false => .{ ptr_id, try cg.bitCast(result_ty, ptr_ty, ptr_id) },
    };

    try cg.store(.bool, bool_ptr_id, try cg.constBool(true, .direct), .{});

    return ret;
}

fn airWrapOptional(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const payload_ty = cg.typeOf(ty_op.operand);

    assert(payload_ty.hasRuntimeBits(zcu));

    const operand_id = try cg.resolve(ty_op.operand);

    const optional_ty = cg.typeOfIndex(inst);
    if (optional_ty.optionalReprIsPayload(zcu)) {
        return operand_id;
    }

    const payload_id = try cg.convertToIndirect(payload_ty, operand_id);
    const members = [_]Id{ payload_id, try cg.constBool(true, .indirect) };
    const optional_ty_id = try cg.resolveType(optional_ty, .direct);
    return try cg.constructComposite(optional_ty_id, &members);
}

fn structFieldPtr(
    cg: *CodeGen,
    as: std.lang.AddressSpace,
    result_ptr_ty_id: Id,
    field_ty: Type,
    object_ty: Type,
    object_ptr: Id,
    field_index: u32,
) !Id {
    const zcu = cg.zcu;
    switch (object_ty.zigTypeTag(zcu)) {
        .pointer => {
            assert(object_ty.isSlice(zcu));
            return cg.accessChain(result_ptr_ty_id, object_ptr, &.{field_index});
        },
        .@"struct" => switch (object_ty.containerLayout(zcu)) {
            .@"bitpack" => return object_ptr,
            .auto, .@"extern" => {
                const member_index = cg.memberIndex(object_ty, field_index);
                return try cg.accessChain(result_ptr_ty_id, object_ptr, &.{member_index});
            },
        },
        .@"union" => switch (object_ty.containerLayout(zcu)) {
            .@"bitpack" => return cg.todo("implement field access for bitpack unions", .{}),
            .auto => {
                if (!field_ty.hasRuntimeBits(zcu)) return try cg.constUndef(result_ptr_ty_id);
                return try cg.accessChain(result_ptr_ty_id, object_ptr, &.{field_index});
            },
            .@"extern" => {
                const layout = cg.unionLayout(object_ty);
                if (!layout.has_payload) {
                    // Asked to get a pointer to a zero-sized field. Just lower this
                    // to undefined, there is no reason to make it be a valid pointer.
                    return try cg.constUndef(result_ptr_ty_id);
                }

                const storage_class = cg.storageClass(as);
                if (field_ty.toIntern() == layout.payload_ty.toIntern()) {
                    if (object_ty.containerLayout(zcu) == .@"bitpack") return object_ptr;
                    return try cg.accessChain(result_ptr_ty_id, object_ptr, &.{layout.payload_index});
                }

                if (target_util.addrSpaceIsLogical(zcu.getTarget(), as)) {
                    // Logical addressing forbids OpBitcast on pointers. If the field
                    // type is structurally identical to the payload type (dedup will
                    // unify them) the access chain typed as the field type is valid.
                    if (object_ty.containerLayout(zcu) == .@"bitpack") return object_ptr;
                    return try cg.accessChain(result_ptr_ty_id, object_ptr, &.{layout.payload_index});
                }

                const layout_payload_ty_id = try cg.resolveType(layout.payload_ty, .indirect);
                const pl_ptr_ty_id = try cg.ptrType(layout_payload_ty_id, storage_class);
                const pl_ptr_id = blk: {
                    if (object_ty.containerLayout(zcu) == .@"bitpack") break :blk object_ptr;
                    break :blk try cg.accessChain(pl_ptr_ty_id, object_ptr, &.{layout.payload_index});
                };

                const active_pl_ptr_id = cg.allocId();
                try cg.body.emit(cg.gpa, .OpBitcast, .{
                    .id_result_type = result_ptr_ty_id,
                    .id_result = active_pl_ptr_id,
                    .operand = pl_ptr_id,
                });
                return active_pl_ptr_id;
            },
        },
        else => unreachable,
    }
}

fn memberIndex(cg: *CodeGen, struct_ty: Type, field_index: u32) u32 {
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    var index: u32 = 0;
    switch (ip.indexToKey(struct_ty.toIntern())) {
        .tuple_type => |tuple| {
            const types = tuple.types.get(ip)[0..field_index];
            for (types, tuple.values.get(ip)[0..field_index]) |field_ty_index, field_val| {
                const field_ty: Type = .fromInterned(field_ty_index);
                if (field_val != .none or !field_ty.hasRuntimeBits(zcu)) continue;
                index += 1;
            }
        },
        .struct_type => {
            const struct_type = ip.loadStructType(struct_ty.toIntern());
            var it = struct_type.iterateRuntimeOrder(ip);
            while (it.next()) |i| {
                if (i == field_index) break;
                const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[i]);
                if (field_ty.hasRuntimeBits(zcu)) index += 1;
            }
        },
        else => unreachable,
    }
    return index;
}

fn airErrUnionPayload(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_id = try cg.resolve(ty_op.operand);
    const payload_ty = cg.typeOfIndex(inst);
    const eu_layout = cg.errorUnionLayout(payload_ty);

    if (!eu_layout.payload_has_bits) {
        return null; // No error possible.
    }

    return try cg.extractField(payload_ty, operand_id, eu_layout.payloadFieldIndex());
}

fn airErrUnionErr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_id = try cg.resolve(ty_op.operand);
    const err_union_ty = cg.typeOf(ty_op.operand);
    const err_ty_id = try cg.resolveType(.anyerror, .direct);

    if (err_union_ty.errorUnionSet(zcu).errorSetIsEmpty(zcu)) {
        // No error possible, so just return undefined.
        return try cg.constUndef(err_ty_id);
    }

    const payload_ty = err_union_ty.errorUnionPayload(zcu);
    const eu_layout = cg.errorUnionLayout(payload_ty);

    if (!eu_layout.payload_has_bits) {
        // If no payload, error union is represented by error set.
        return operand_id;
    }

    return try cg.extractField(.anyerror, operand_id, eu_layout.errorFieldIndex());
}

fn alloc(cg: *CodeGen, ty_id: Id, initializer: ?Id) !Id {
    const ptr_ty_id = try cg.ptrType(ty_id, .function);
    const result_id = cg.allocId();
    try cg.prologue.emit(cg.gpa, .OpVariable, .{
        .id_result_type = ptr_ty_id,
        .id_result = result_id,
        .storage_class = .function,
        .initializer = initializer,
    });
    return result_id;
}

fn airWrapErrUnionPayload(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const err_union_ty = cg.typeOfIndex(inst);
    const operand_id = try cg.resolve(ty_op.operand);
    const payload_ty = cg.typeOf(ty_op.operand);
    const eu_layout = cg.errorUnionLayout(payload_ty);

    if (!eu_layout.payload_has_bits) {
        return try cg.constInt(.anyerror, 0);
    }

    var members: [2]Id = undefined;
    members[eu_layout.errorFieldIndex()] = try cg.constInt(.anyerror, 0);
    members[eu_layout.payloadFieldIndex()] = try cg.convertToIndirect(payload_ty, operand_id);

    var types: [2]Type = undefined;
    types[eu_layout.errorFieldIndex()] = .anyerror;
    types[eu_layout.payloadFieldIndex()] = payload_ty;

    const err_union_ty_id = try cg.resolveType(err_union_ty, .direct);
    return try cg.constructComposite(err_union_ty_id, &members);
}

fn airWrapErrUnionErr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const err_union_ty = cg.typeOfIndex(inst);
    const payload_ty = err_union_ty.errorUnionPayload(zcu);
    const operand_id = try cg.resolve(ty_op.operand);
    const eu_layout = cg.errorUnionLayout(payload_ty);

    if (!eu_layout.payload_has_bits) {
        return operand_id;
    }

    const payload_ty_id = try cg.resolveType(payload_ty, .indirect);

    var members: [2]Id = undefined;
    members[eu_layout.errorFieldIndex()] = operand_id;
    members[eu_layout.payloadFieldIndex()] = try cg.constUndef(payload_ty_id);

    var types: [2]Type = undefined;
    types[eu_layout.errorFieldIndex()] = .anyerror;
    types[eu_layout.payloadFieldIndex()] = payload_ty;

    const err_union_ty_id = try cg.resolveType(err_union_ty, .direct);
    return try cg.constructComposite(err_union_ty_id, &members);
}

/// Given a slice of incoming block connections, returns the block-id of the next
/// block to jump to. This function emits instructions, so it should be emitted
/// inside the merge block of the block.
/// This function should only be called with structured control flow generation.
fn structuredNextBlock(cg: *CodeGen, incoming: []const Block.Incoming) !Id {
    const result_id = cg.allocId();
    const block_id_ty_id = try cg.resolveType(.u32, .direct);
    try cg.body.emitRaw(cg.gpa, .OpPhi, @intCast(2 + incoming.len * 2)); // result type + result + variable/parent...
    cg.body.writeOperand(Id, block_id_ty_id);
    cg.body.writeOperand(Id, result_id);

    for (incoming) |incoming_block| {
        cg.body.writeOperand(spec.PairIdRefIdRef, .{ incoming_block.next_block, incoming_block.src_label });
    }

    return result_id;
}

/// Jumps to the block with the target block-id. This function must only be called when
/// terminating a body, there should be no instructions after it.
/// This function should only be called with structured control flow generation.
fn structuredBreak(cg: *CodeGen, target_block: Id) !void {
    if (cg.block_terminated) return;

    const gpa = cg.gpa;
    const sblock = cg.block_stack.last().?;
    const merge_block = switch (sblock.*) {
        .selection => |*merge| blk: {
            const merge_label = cg.allocId();
            try merge.merge_stack.append(gpa, .{
                .incoming = .{
                    .src_label = cg.block_label,
                    .next_block = target_block,
                },
                .merge_block = merge_label,
            });
            break :blk merge_label;
        },
        // Loop blocks do not end in a break. Not through a direct break,
        // and also not through another instruction like cond_br or unreachable (these
        // situations are replaced by `cond_br` in sema, or there is a `block` instruction
        // placed around them).
        .loop => unreachable,
    };

    try cg.body.emit(gpa, .OpBranch, .{ .target_label = merge_block });
}

/// Generate a body in a way that exits the body using only structured constructs.
/// Returns the block-id of the next block to jump to. After this function, a jump
/// should still be emitted to the block that should follow this structured body.
/// This function should only be called with structured control flow generation.
fn genStructuredBody(
    cg: *CodeGen,
    /// This parameter defines the method that this structured body is exited with.
    block_merge_type: union(enum) {
        /// Using selection; early exits from this body are surrounded with
        /// if() statements.
        selection,
        /// Using loops; loops can be early exited by jumping to the merge block at
        /// any time.
        loop: struct {
            merge_label: Id,
            continue_label: Id,
        },
    },
    body: []const Air.Inst.Index,
) !Id {
    const gpa = cg.gpa;

    var sblock: Block = switch (block_merge_type) {
        .loop => |merge| .{ .loop = .{
            .merge_block = merge.merge_label,
        } },
        .selection => .{ .selection = .{} },
    };
    defer sblock.deinit(gpa);

    {
        try cg.block_stack.append(gpa, &sblock);
        defer _ = cg.block_stack.pop();
        for (body) |inst| try cg.genInst(inst);
    }

    switch (sblock) {
        .selection => |merge| {
            // Now generate the merge block for all merges that
            // still need to be performed.
            const merge_stack = merge.merge_stack.items;

            // If no merges on the stack, this block didn't generate any jumps (all paths
            // ended with a return or an unreachable). In that case, we don't need to do
            // any merging.
            if (merge_stack.len == 0) {
                // We still need to return a value of a next block to jump to.
                // For example, if we have code like
                //  if (x) {
                //    if (y) return else return;
                //  } else {}
                // then we still need the outer to have an OpSelectionMerge and consequently
                // a phi node. In that case we can just return bogus, since we know that its
                // path will never be taken.

                // Make sure that we are still in a block when exiting the function.
                // TODO: Can we get rid of that?
                try cg.beginSpvBlock(cg.allocId());
                const block_id_ty_id = try cg.resolveType(.u32, .direct);
                return try cg.constUndef(block_id_ty_id);
            }

            // The top-most merge actually only has a single source, the
            // final jump of the block, or the merge block of a sub-block, cond_br,
            // or loop. Therefore we just need to generate a block with a jump to the
            // next merge block.
            try cg.beginSpvBlock(merge_stack[merge_stack.len - 1].merge_block);

            // Now generate a merge ladder for the remaining merges in the stack.
            var incoming: Block.Incoming = .{
                .src_label = cg.block_label,
                .next_block = merge_stack[merge_stack.len - 1].incoming.next_block,
            };
            var i = merge_stack.len - 1;
            while (i > 0) {
                i -= 1;
                const step = merge_stack[i];

                try cg.body.emit(gpa, .OpBranch, .{ .target_label = step.merge_block });
                try cg.beginSpvBlock(step.merge_block);
                const next_block = try cg.structuredNextBlock(&.{ incoming, step.incoming });
                incoming = .{
                    .src_label = step.merge_block,
                    .next_block = next_block,
                };
            }

            return incoming.next_block;
        },
        .loop => |merge| {
            // Close the loop by jumping to the continue label

            try cg.body.emit(gpa, .OpBranch, .{ .target_label = block_merge_type.loop.continue_label });
            // For blocks we must simple merge all the incoming blocks to get the next block.
            try cg.beginSpvBlock(merge.merge_block);
            return try cg.structuredNextBlock(merge.merges.items);
        },
    }
}

fn airStructFieldPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const struct_field = cg.air.extraData(Air.StructField, ty_pl.payload).data;
    const struct_ptr = try cg.resolve(struct_field.struct_operand);
    const struct_ptr_ty = cg.typeOf(struct_field.struct_operand);
    const result_ptr_ty = cg.typeOfIndex(inst);
    return try cg.structFieldPtr(
        struct_ptr_ty.ptrAddressSpace(cg.zcu),
        try cg.resolveType(result_ptr_ty, .direct),
        result_ptr_ty.childType(cg.zcu),
        struct_ptr_ty.childType(cg.zcu),
        struct_ptr,
        struct_field.field_index,
    );
}

fn lowerBlock(cg: *CodeGen, inst: Air.Inst.Index, body: []const Air.Inst.Index) !?Id {
    // In AIR, a block doesn't really define an entry point like a block, but
    // more like a scope that breaks can jump out of and "return" a value from.
    // This cannot be directly modelled in SPIR-V, so in a block instruction,
    // we're going to split up the current block by first generating the code
    // of the block, then a label, and then generate the rest of the current
    // ir.Block in a different SPIR-V block.

    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const ty = cg.typeOfIndex(inst);
    const have_block_result = ty.hasRuntimeBits(zcu);

    const maybe_block_result_var_id = if (have_block_result) blk: {
        const ty_id = try cg.resolveType(ty, .indirect);
        const block_result_var_id = try cg.alloc(ty_id, null);
        try cg.block_results.putNoClobber(gpa, inst, block_result_var_id);
        break :blk block_result_var_id;
    } else null;
    defer if (have_block_result) assert(cg.block_results.remove(inst));

    const next_block = try cg.genStructuredBody(.selection, body);

    // When encountering a block instruction, we are always at least in the function's scope,
    // so there always has to be another entry.
    assert(cg.block_stack.items.len > 0);

    // Check if the target of the branch was this current block.
    const this_block = try cg.constInt(.u32, @backingInt(inst));
    const jump_to_this_block_id = cg.allocId();
    const bool_ty_id = try cg.resolveType(.bool, .direct);
    try cg.body.emit(gpa, .OpIEqual, .{
        .id_result_type = bool_ty_id,
        .id_result = jump_to_this_block_id,
        .operand_1 = next_block,
        .operand_2 = this_block,
    });

    const sblock = cg.block_stack.last().?;

    if (ty.isNoReturn(zcu)) {
        // If this block is noreturn, this instruction is the last of a block,
        // and we must simply jump to the block's merge unconditionally.
        try cg.structuredBreak(next_block);
    } else {
        switch (sblock.*) {
            .selection => |*merge| {
                // To jump out of a selection block, push a new entry onto its merge stack and
                // generate a conditional branch to there and to the instructions following this block.
                const merge_label = cg.allocId();
                const then_label = cg.allocId();
                try cg.body.emit(gpa, .OpSelectionMerge, .{
                    .merge_block = merge_label,
                    .selection_control = .{},
                });
                try cg.body.emit(gpa, .OpBranchConditional, .{
                    .condition = jump_to_this_block_id,
                    .true_label = then_label,
                    .false_label = merge_label,
                });
                try merge.merge_stack.append(gpa, .{
                    .incoming = .{
                        .src_label = cg.block_label,
                        .next_block = next_block,
                    },
                    .merge_block = merge_label,
                });

                try cg.beginSpvBlock(then_label);
            },
            .loop => |*merge| {
                // To jump out of a loop block, generate a conditional that exits the block
                // to the loop merge if the target ID is not the one of this block.
                const continue_label = cg.allocId();
                try cg.body.emit(gpa, .OpBranchConditional, .{
                    .condition = jump_to_this_block_id,
                    .true_label = continue_label,
                    .false_label = merge.merge_block,
                });
                try merge.merges.append(gpa, .{
                    .src_label = cg.block_label,
                    .next_block = next_block,
                });
                try cg.beginSpvBlock(continue_label);
            },
        }
    }

    if (maybe_block_result_var_id) |block_result_var_id| {
        return try cg.load(ty, block_result_var_id, .{});
    }

    return null;
}

fn airStructFieldPtrIndex(cg: *CodeGen, inst: Air.Inst.Index, field_index: u32) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const struct_ptr = try cg.resolve(ty_op.operand);
    const struct_ptr_ty = cg.typeOf(ty_op.operand);
    const result_ptr_ty = cg.typeOfIndex(inst);
    return try cg.structFieldPtr(
        struct_ptr_ty.ptrAddressSpace(cg.zcu),
        try cg.resolveType(result_ptr_ty, .direct),
        result_ptr_ty.childType(cg.zcu),
        struct_ptr_ty.childType(cg.zcu),
        struct_ptr,
        field_index,
    );
}

fn airAggFieldVal(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const pt = cg.pt;
    const zcu = cg.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const struct_field = cg.air.extraData(Air.StructField, ty_pl.payload).data;

    const object_ty = cg.typeOf(struct_field.struct_operand);
    const object_id = try cg.resolve(struct_field.struct_operand);
    const field_index = struct_field.field_index;
    const field_ty = object_ty.fieldType(field_index, zcu);

    assert(field_ty.hasRuntimeBits(zcu));

    switch (object_ty.zigTypeTag(zcu)) {
        .@"struct" => switch (object_ty.containerLayout(zcu)) {
            .@"bitpack" => {
                const struct_ty = zcu.typeToBitpackStruct(object_ty).?;
                const struct_backing_int_bits = cg.backingIntBits(@intCast(object_ty.bitSize(zcu))).@"0";
                const bit_offset = zcu.structPackedFieldBitOffset(struct_ty, field_index);
                // We use the same int type the bitpack struct is backed by, because even though it would
                // be valid SPIR-V to use an smaller type like u16, some implementations like PoCL will complain.
                const bit_offset_id = try cg.constInt(object_ty, bit_offset);
                const signedness = if (field_ty.isInt(zcu)) field_ty.intInfo(zcu).signedness else .unsigned;
                const field_bit_size: u16 = @intCast(field_ty.bitSize(zcu));
                const field_int_ty = try pt.intType(signedness, field_bit_size);
                const shift_lhs: Temporary = .{ .scalar_ty = object_ty, .value = .{ .singleton = object_id } };
                const shift = try cg.buildBinary(.OpShiftRightLogical, shift_lhs, .{ .scalar_ty = object_ty, .value = .{ .singleton = bit_offset_id } });
                const mask_id = try cg.constInt(object_ty, (@as(u64, 1) << @as(u6, @intCast(field_bit_size))) - 1);
                const masked = try cg.buildBinary(.OpBitwiseAnd, shift, .{ .scalar_ty = object_ty, .value = .{ .singleton = mask_id } });
                const result_id = blk: {
                    if (cg.backingIntBits(field_bit_size).@"0" == struct_backing_int_bits)
                        break :blk try cg.bitCast(field_int_ty, object_ty, try masked.materialize(cg));
                    const trunc = try cg.buildConvert(field_int_ty, masked);
                    break :blk try trunc.materialize(cg);
                };
                if (field_ty.ip_index == .bool_type) return try cg.convertToDirect(.bool, result_id);
                if (field_ty.isInt(zcu)) return result_id;
                return try cg.bitCast(field_ty, field_int_ty, result_id);
            },
            else => return try cg.extractField(field_ty, object_id, cg.memberIndex(object_ty, field_index)),
        },
        .@"union" => switch (object_ty.containerLayout(zcu)) {
            .@"bitpack" => {
                const backing_int_ty = try pt.intType(.unsigned, @intCast(object_ty.bitSize(zcu)));
                const signedness = if (field_ty.isInt(zcu)) field_ty.intInfo(zcu).signedness else .unsigned;
                const field_bit_size: u16 = @intCast(field_ty.bitSize(zcu));
                const int_ty = try pt.intType(signedness, field_bit_size);
                const mask_id = try cg.constInt(backing_int_ty, (@as(u64, 1) << @as(u6, @intCast(field_bit_size))) - 1);
                const masked = try cg.buildBinary(
                    .OpBitwiseAnd,
                    .{ .scalar_ty = backing_int_ty, .value = .{ .singleton = object_id } },
                    .{ .scalar_ty = backing_int_ty, .value = .{ .singleton = mask_id } },
                );
                const result_id = blk: {
                    if (cg.backingIntBits(field_bit_size).@"0" == cg.backingIntBits(@intCast(backing_int_ty.bitSize(zcu))).@"0")
                        break :blk try cg.bitCast(int_ty, backing_int_ty, try masked.materialize(cg));
                    const trunc = try cg.buildConvert(int_ty, masked);
                    break :blk try trunc.materialize(cg);
                };
                if (field_ty.ip_index == .bool_type) return try cg.convertToDirect(.bool, result_id);
                if (field_ty.isInt(zcu)) return result_id;
                return try cg.bitCast(field_ty, int_ty, result_id);
            },
            .auto => return try cg.extractField(field_ty, object_id, field_index),
            .@"extern" => {
                // Store, ptr-elem-ptr, pointer-cast, load
                const layout = cg.unionLayout(object_ty);
                assert(layout.has_payload);

                const object_ty_id = try cg.resolveType(object_ty, .indirect);
                const tmp_id = try cg.alloc(object_ty_id, null);
                try cg.store(object_ty, tmp_id, object_id, .{});

                const layout_payload_ty_id = try cg.resolveType(layout.payload_ty, .indirect);
                const pl_ptr_ty_id = try cg.ptrType(layout_payload_ty_id, .function);
                const pl_ptr_id = try cg.accessChain(pl_ptr_ty_id, tmp_id, &.{layout.payload_index});

                if (field_ty.toIntern() == layout.payload_ty.toIntern()) {
                    return try cg.load(field_ty, pl_ptr_id, .{});
                }

                if (target_util.addrSpaceIsLogical(zcu.getTarget(), .local)) {
                    // Logical addressing forbids OpBitcast on pointers. Load the
                    // payload as its type and bitcast the value instead.
                    const payload_id = try cg.load(layout.payload_ty, pl_ptr_id, .{});
                    return try cg.bitCast(field_ty, layout.payload_ty, payload_id);
                }

                const field_ty_id = try cg.resolveType(field_ty, .indirect);
                const active_pl_ptr_ty_id = try cg.ptrType(field_ty_id, .function);
                const active_pl_ptr_id = cg.allocId();
                try cg.body.emit(cg.gpa, .OpBitcast, .{
                    .id_result_type = active_pl_ptr_ty_id,
                    .id_result = active_pl_ptr_id,
                    .operand = pl_ptr_id,
                });
                return try cg.load(field_ty, active_pl_ptr_id, .{});
            },
        },
        else => unreachable,
    }
}

fn airSetUnionTag(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const zcu = cg.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const un_ptr_ty = cg.typeOf(bin_op.lhs);
    const un_ty = un_ptr_ty.childType(zcu);
    const tag_ty = un_ty.unionTagTypeRuntime(zcu) orelse return;
    const tag_ty_id = try cg.resolveType(tag_ty, .indirect);
    const tag_ptr_ty_id = try cg.ptrType(tag_ty_id, cg.storageClass(un_ptr_ty.ptrAddressSpace(zcu)));
    const union_ptr_id = try cg.resolve(bin_op.lhs);
    const new_tag_id = try cg.resolve(bin_op.rhs);
    const ptr_id = if (un_ty.unionHasAllZeroBitFieldTypes(zcu))
        union_ptr_id
    else
        try cg.accessChain(tag_ptr_ty_id, union_ptr_id, &.{zcu.typeToUnion(un_ty).?.field_types.len});
    try cg.store(tag_ty, ptr_id, new_tag_id, .{ .is_volatile = un_ptr_ty.isVolatilePtr(zcu) });
}

fn airGetUnionTag(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const un_ty = cg.typeOf(ty_op.operand);
    const tag_ty = un_ty.unionTagTypeRuntime(zcu) orelse return null;
    const union_handle = try cg.resolve(ty_op.operand);
    if (un_ty.unionHasAllZeroBitFieldTypes(zcu)) return union_handle;
    const tag_member = zcu.typeToUnion(un_ty).?.field_types.len;
    return try cg.extractField(tag_ty, union_handle, tag_member);
}

fn airSlice(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const ptr_id = try cg.resolve(bin_op.lhs);
    const len_id = try cg.resolve(bin_op.rhs);
    const slice_ty = cg.typeOfIndex(inst);
    const slice_ty_id = try cg.resolveType(slice_ty, .direct);
    return try cg.constructComposite(slice_ty_id, &.{ ptr_id, len_id });
}

fn airSliceField(cg: *CodeGen, inst: Air.Inst.Index, field: u32) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const field_ty = cg.typeOfIndex(inst);
    const operand_id = try cg.resolve(ty_op.operand);
    return try cg.extractField(field_ty, operand_id, field);
}

fn airArrayElemVal(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const array_ty = cg.typeOf(bin_op.lhs);
    const elem_ty = array_ty.childType(zcu);
    const array_id = try cg.resolve(bin_op.lhs);
    const index_id = try cg.resolve(bin_op.rhs);

    // SPIR-V doesn't have an array indexing function for some damn reason.
    // For now, just generate a temporary and use that.
    // TODO: This backend probably also should use isByRef from llvm...

    const is_vector = array_ty.isVector(zcu);
    const elem_repr: Repr = if (is_vector) .direct else .indirect;
    const array_ty_id = try cg.resolveType(array_ty, .direct);
    const elem_ty_id = try cg.resolveType(elem_ty, elem_repr);
    const ptr_array_ty_id = try cg.ptrType(array_ty_id, .function);
    const ptr_elem_ty_id = try cg.ptrType(elem_ty_id, .function);

    const tmp_id = cg.allocId();
    try cg.prologue.emit(gpa, .OpVariable, .{
        .id_result_type = ptr_array_ty_id,
        .id_result = tmp_id,
        .storage_class = .function,
    });

    try cg.body.emit(gpa, .OpStore, .{
        .pointer = tmp_id,
        .object = array_id,
    });

    const elem_ptr_id = try cg.accessChainId(ptr_elem_ty_id, tmp_id, &.{index_id});

    const result_id = cg.allocId();
    try cg.body.emit(gpa, .OpLoad, .{
        .id_result_type = try cg.resolveType(elem_ty, elem_repr),
        .id_result = result_id,
        .pointer = elem_ptr_id,
    });

    if (is_vector) {
        // Result is already in direct representation
        return result_id;
    }

    // This is an array type; the elements are stored in indirect representation.
    // We have to convert the type to direct.

    return try cg.convertToDirect(elem_ty, result_id);
}

fn airSliceElemVal(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const slice_ty = cg.typeOf(bin_op.lhs);
    if (!slice_ty.isVolatilePtr(zcu) and cg.liveness.isUnused(inst)) return null;

    const slice_id = try cg.resolve(bin_op.lhs);
    const index_id = try cg.resolve(bin_op.rhs);

    const ptr_ty = slice_ty.slicePtrFieldType(zcu);
    const ptr_ty_id = try cg.resolveType(ptr_ty, .direct);

    const slice_ptr = try cg.extractField(ptr_ty, slice_id, 0);
    const elem_ptr = try cg.ptrAccessChain(ptr_ty.ptrAddressSpace(zcu), ptr_ty_id, slice_ptr, index_id, &.{});
    return try cg.load(slice_ty.childType(zcu), elem_ptr, .{ .is_volatile = slice_ty.isVolatilePtr(zcu) });
}

fn airSliceElemPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const slice_ty = cg.typeOf(bin_op.lhs);
    if (!slice_ty.isVolatilePtr(zcu) and cg.liveness.isUnused(inst)) return null;

    const slice_id = try cg.resolve(bin_op.lhs);
    const index_id = try cg.resolve(bin_op.rhs);

    const ptr_ty = cg.typeOfIndex(inst);
    const ptr_ty_id = try cg.resolveType(ptr_ty, .direct);

    const slice_ptr = try cg.extractField(ptr_ty, slice_id, 0);
    return try cg.ptrAccessChain(ptr_ty.ptrAddressSpace(zcu), ptr_ty_id, slice_ptr, index_id, &.{});
}

fn airPtrElemVal(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const ptr_ty = cg.typeOf(bin_op.lhs);
    const elem_ty = cg.typeOfIndex(inst);
    const ptr_id = try cg.resolve(bin_op.lhs);
    const index_id = try cg.resolve(bin_op.rhs);
    const elem_ptr_id = try cg.ptrElemPtr(
        if (ptr_ty.isSinglePointer(zcu)) .single_array_ptr else .many_ptr,
        ptr_ty.ptrAddressSpace(zcu),
        elem_ty,
        ptr_id,
        index_id,
    );
    return try cg.load(elem_ty, elem_ptr_id, .{ .is_volatile = ptr_ty.isVolatilePtr(zcu) });
}

fn airPtrElemPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const bin_op = cg.air.extraData(Air.Bin, ty_pl.payload).data;
    const src_ptr_ty = cg.typeOf(bin_op.lhs);
    const elem_ty = src_ptr_ty.indexableElem(zcu);
    const ptr_id = try cg.resolve(bin_op.lhs);

    assert(elem_ty.hasRuntimeBits(zcu) or elem_ty.zigTypeTag(zcu) == .spirv);

    const index_id = try cg.resolve(bin_op.rhs);
    return try cg.ptrElemPtr(
        if (src_ptr_ty.isSinglePointer(zcu)) .single_array_ptr else .many_ptr,
        src_ptr_ty.ptrAddressSpace(zcu),
        elem_ty,
        ptr_id,
        index_id,
    );
}

fn airArrayToSlice(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const array_ptr_ty = cg.typeOf(ty_op.operand);
    const array_ty = array_ptr_ty.childType(zcu);
    const slice_ty = cg.typeOfIndex(inst);
    const elem_ptr_ty = slice_ty.slicePtrFieldType(zcu);

    const elem_ptr_ty_id = try cg.resolveType(elem_ptr_ty, .direct);

    const array_ptr_id = try cg.resolve(ty_op.operand);
    const len_id = try cg.constInt(.usize, array_ty.arrayLen(zcu));

    const elem_ptr_id = if (!array_ty.hasRuntimeBits(zcu))
        // Note: The pointer is something like *opaque{}, so we need to bitcast it to the element type.
        try cg.bitCast(elem_ptr_ty, array_ptr_ty, array_ptr_id)
    else
        // Convert the pointer-to-array to a pointer to the first element.
        try cg.accessChain(elem_ptr_ty_id, array_ptr_id, &.{0});

    const slice_ty_id = try cg.resolveType(slice_ty, .direct);
    return try cg.constructComposite(slice_ty_id, &.{ elem_ptr_id, len_id });
}

fn airIntFromFloat(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    const result_ty = cg.typeOfIndex(inst);
    const result = try cg.buildConvert(result_ty, operand);
    return try result.materialize(cg);
}

fn airFloatFromInt(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand = cg.temporary(cg.typeOf(ty_op.operand), try cg.resolve(ty_op.operand));
    const result_ty = cg.typeOfIndex(inst);
    const result = try cg.buildConvert(result_ty, operand);
    return try result.materialize(cg);
}

fn airReduce(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const reduce = cg.air.instructions.items(.data)[@backingInt(inst)].reduce;
    const operand = try cg.resolve(reduce.operand);
    const operand_ty = cg.typeOf(reduce.operand);
    const scalar_ty = operand_ty.scalarType(zcu);
    const info = cg.arithmeticTypeInfo(operand_ty);
    const len = operand_ty.vectorLen(zcu);
    const first = try cg.extractVectorComponent(scalar_ty, operand, 0);

    switch (reduce.operation) {
        .Min, .Max => |op| {
            var result: Temporary = .init(scalar_ty, first);
            const cmp_op: MinMax = switch (op) {
                .Max => .max,
                .Min => .min,
                else => unreachable,
            };
            for (1..len) |i| {
                const lhs = result;
                const rhs_id = try cg.extractVectorComponent(scalar_ty, operand, @intCast(i));
                const rhs: Temporary = .init(scalar_ty, rhs_id);

                result = try cg.minMax(lhs, rhs, cmp_op);
            }

            return try result.materialize(cg);
        },
        else => {},
    }

    const opcode: Opcode = switch (info.class) {
        .bool => switch (reduce.operation) {
            .And => .OpLogicalAnd,
            .Or => .OpLogicalOr,
            .Xor => .OpLogicalNotEqual,
            else => unreachable,
        },
        .strange_integer, .integer => switch (reduce.operation) {
            .And => .OpBitwiseAnd,
            .Or => .OpBitwiseOr,
            .Xor => .OpBitwiseXor,
            .Add => .OpIAdd,
            .Mul => .OpIMul,
            else => unreachable,
        },
        .float => switch (reduce.operation) {
            .Add => .OpFAdd,
            .Mul => .OpFMul,
            else => unreachable,
        },
        .composite_integer => return cg.todo("@reduce for composite integers", .{}),
    };

    const needs_normalize = info.class == .strange_integer and
        (reduce.operation == .Add or reduce.operation == .Mul);

    var result: Temporary = .init(scalar_ty, first);
    for (1..len) |i| {
        const rhs_id = try cg.extractVectorComponent(scalar_ty, operand, @intCast(i));
        const rhs: Temporary = .init(scalar_ty, rhs_id);
        const stepped = try cg.buildBinary(opcode, result, rhs);
        result = if (needs_normalize) try cg.normalize(stepped, info) else stepped;
    }

    return try result.materialize(cg);
}

fn airSplat(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const gpa = cg.gpa;
    const zcu = cg.zcu;
    const ty_op = cg.air.instructions.items(.data)[@backingInt(inst)].ty_op;
    const operand_id = try cg.resolve(ty_op.operand);
    const result_ty = cg.typeOfIndex(inst);

    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
    const constituents = try cg.id_scratch.addManyAsSlice(gpa, @intCast(result_ty.arrayLen(zcu)));
    @memset(constituents, operand_id);
    return try cg.constructComposite(try cg.resolveType(result_ty, .direct), constituents);
}

fn airShuffleOne(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const gpa = zcu.gpa;

    const unwrapped = cg.air.unwrapShuffleOne(zcu, inst);
    const mask = unwrapped.mask;
    const result_ty = unwrapped.result_ty;
    const elem_ty = result_ty.childType(zcu);
    const operand = try cg.resolve(unwrapped.operand);

    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
    const constituents = try cg.id_scratch.addManyAsSlice(gpa, mask.len);

    for (constituents, mask) |*id, mask_elem| {
        id.* = switch (mask_elem.unwrap()) {
            .elem => |idx| try cg.extractVectorComponent(elem_ty, operand, idx),
            .value => |val| try cg.constant(elem_ty, .fromInterned(val), .direct),
        };
    }

    const result_ty_id = try cg.resolveType(result_ty, .direct);
    return try cg.constructComposite(result_ty_id, constituents);
}

fn airShuffleTwo(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const gpa = zcu.gpa;

    const unwrapped = cg.air.unwrapShuffleTwo(zcu, inst);
    const mask = unwrapped.mask;
    const result_ty = unwrapped.result_ty;
    const elem_ty = result_ty.childType(zcu);
    const elem_ty_id = try cg.resolveType(elem_ty, .direct);
    const operand_a = try cg.resolve(unwrapped.operand_a);
    const operand_b = try cg.resolve(unwrapped.operand_b);

    const scratch_top = cg.id_scratch.items.len;
    defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
    const constituents = try cg.id_scratch.addManyAsSlice(gpa, mask.len);

    for (constituents, mask) |*id, mask_elem| {
        id.* = switch (mask_elem.unwrap()) {
            .a_elem => |idx| try cg.extractVectorComponent(elem_ty, operand_a, idx),
            .b_elem => |idx| try cg.extractVectorComponent(elem_ty, operand_b, idx),
            .undef => try cg.constUndef(elem_ty_id),
        };
    }

    const result_ty_id = try cg.resolveType(result_ty, .direct);
    return try cg.constructComposite(result_ty_id, constituents);
}

fn airSelect(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = cg.air.extraData(Air.Bin, pl_op.payload).data;
    const pred = cg.temporary(cg.typeOf(pl_op.operand), try cg.resolve(pl_op.operand));
    const a = cg.temporary(cg.typeOf(extra.lhs), try cg.resolve(extra.lhs));
    const b = cg.temporary(cg.typeOf(extra.rhs), try cg.resolve(extra.rhs));
    const result = try cg.buildSelect(pred, a, b);
    return try result.materialize(cg);
}

fn airMemcpy(cg: *CodeGen, inst: Air.Inst.Index) !void {
    const bin_op = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dest_slice = try cg.resolve(bin_op.lhs);
    const src_slice = try cg.resolve(bin_op.rhs);
    const dest_ty = cg.typeOf(bin_op.lhs);
    const src_ty = cg.typeOf(bin_op.rhs);
    const dest_ptr = try cg.sliceOrArrayPtr(dest_slice, dest_ty);
    const src_ptr = try cg.sliceOrArrayPtr(src_slice, src_ty);
    const len = switch (dest_ty.ptrSize(cg.zcu)) {
        .slice => try cg.extractField(.usize, dest_slice, 1),
        .one => len: {
            const array_ty = dest_ty.childType(cg.zcu);
            const elem_ty = array_ty.childType(cg.zcu);
            const size = array_ty.arrayLenIncludingSentinel(cg.zcu) * elem_ty.abiSize(cg.zcu);
            break :len try cg.constInt(.usize, size);
        },
        .many, .c => unreachable,
    };
    try cg.body.emit(cg.gpa, .OpCopyMemorySized, .{
        .target = dest_ptr,
        .source = src_ptr,
        .size = len,
    });
}

fn airMemmove(cg: *CodeGen, inst: Air.Inst.Index) !void {
    _ = inst;
    return cg.fail("TODO implement airMemcpy for spirv", .{});
}

fn airAggregateInit(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const gpa = cg.gpa;
    const pt = cg.pt;
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    const target = cg.zcu.getTarget();
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const result_ty = cg.typeOfIndex(inst);
    const len: usize = @intCast(result_ty.arrayLen(zcu));
    const elements: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[ty_pl.payload..][0..len]);

    switch (result_ty.zigTypeTag(zcu)) {
        .@"struct" => {
            if (zcu.typeToBitpackStruct(result_ty)) |struct_type| {
                comptime assert(Type.bitpack_struct_layout_version == 2);
                const backing_int_ty: Type = .fromInterned(struct_type.bitpack_backing_int_type);
                var running_int_id = try cg.constInt(backing_int_ty, 0);
                var running_bits: u16 = 0;
                for (struct_type.field_types.get(ip), elements) |field_ty_ip, element| {
                    const field_ty: Type = .fromInterned(field_ty_ip);
                    if (!field_ty.hasRuntimeBits(zcu)) continue;
                    const field_id = try cg.resolve(element);
                    const ty_bit_size: u16 = @intCast(field_ty.bitSize(zcu));
                    const field_int_ty = try cg.pt.intType(.unsigned, ty_bit_size);
                    const field_int_id = blk: {
                        if (field_ty.isPtrAtRuntime(zcu)) {
                            assert(target.cpu.arch == .spirv64 and
                                field_ty.ptrAddressSpace(zcu) == .storage_buffer);
                            break :blk try cg.intFromPtr(field_id);
                        }
                        break :blk try cg.bitCast(field_int_ty, field_ty, field_id);
                    };
                    const shift_rhs = try cg.constInt(backing_int_ty, running_bits);
                    const extended_int_conv = try cg.buildConvert(backing_int_ty, .{
                        .scalar_ty = field_int_ty,
                        .value = .{ .singleton = field_int_id },
                    });
                    const shifted = try cg.buildBinary(.OpShiftLeftLogical, extended_int_conv, .{
                        .scalar_ty = backing_int_ty,
                        .value = .{ .singleton = shift_rhs },
                    });
                    const running_int_tmp = try cg.buildBinary(
                        .OpBitwiseOr,
                        .{ .scalar_ty = backing_int_ty, .value = .{ .singleton = running_int_id } },
                        shifted,
                    );
                    running_int_id = try running_int_tmp.materialize(cg);
                    running_bits += ty_bit_size;
                }
                return running_int_id;
            }

            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const constituents = try cg.id_scratch.addManyAsSlice(gpa, elements.len);

            const types = try gpa.alloc(Type, elements.len);
            defer gpa.free(types);

            var index: usize = 0;

            switch (ip.indexToKey(result_ty.toIntern())) {
                .tuple_type => |tuple| {
                    for (tuple.types.get(ip), elements, 0..) |field_ty, element, i| {
                        if ((try result_ty.structFieldValueComptime(pt, i)) != null) continue;
                        assert(Type.fromInterned(field_ty).hasRuntimeBits(zcu));

                        const id = try cg.resolve(element);
                        types[index] = .fromInterned(field_ty);
                        constituents[index] = try cg.convertToIndirect(.fromInterned(field_ty), id);
                        index += 1;
                    }
                },
                .struct_type => {
                    const struct_type = ip.loadStructType(result_ty.toIntern());
                    var it = struct_type.iterateRuntimeOrder(ip);
                    for (elements, 0..) |element, i| {
                        const field_index = it.next().?;
                        if ((try result_ty.structFieldValueComptime(pt, i)) != null) continue;
                        const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                        assert(field_ty.hasRuntimeBits(zcu));

                        const id = try cg.resolve(element);
                        types[index] = field_ty;
                        constituents[index] = try cg.convertToIndirect(field_ty, id);
                        index += 1;
                    }
                },
                else => unreachable,
            }

            const result_ty_id = try cg.resolveType(result_ty, .direct);
            return try cg.constructComposite(result_ty_id, constituents[0..index]);
        },
        .vector => {
            const n_elems = result_ty.vectorLen(zcu);
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const elem_ids = try cg.id_scratch.addManyAsSlice(gpa, n_elems);

            for (elements, 0..) |element, i| {
                elem_ids[i] = try cg.resolve(element);
            }

            const result_ty_id = try cg.resolveType(result_ty, .direct);
            return try cg.constructComposite(result_ty_id, elem_ids);
        },
        .array => {
            const array_info = result_ty.arrayInfo(zcu);
            const n_elems: usize = @intCast(result_ty.arrayLenIncludingSentinel(zcu));
            const scratch_top = cg.id_scratch.items.len;
            defer cg.id_scratch.shrinkRetainingCapacity(scratch_top);
            const elem_ids = try cg.id_scratch.addManyAsSlice(gpa, n_elems);

            for (elements, 0..) |element, i| {
                const id = try cg.resolve(element);
                elem_ids[i] = try cg.convertToIndirect(array_info.elem_type, id);
            }

            if (array_info.sentinel) |sentinel_val| {
                elem_ids[n_elems - 1] = try cg.constant(array_info.elem_type, sentinel_val, .indirect);
            }

            const result_ty_id = try cg.resolveType(result_ty, .direct);
            return try cg.constructComposite(result_ty_id, elem_ids);
        },
        else => unreachable,
    }
}

fn airUnionInit(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const ip = &zcu.intern_pool;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.UnionInit, ty_pl.payload).data;
    const ty = cg.typeOfIndex(inst);

    const union_obj = zcu.typeToUnion(ty).?;
    const field_ty: Type = .fromInterned(union_obj.field_types.get(ip)[extra.field_index]);
    const payload = if (field_ty.hasRuntimeBits(zcu))
        try cg.resolve(extra.init)
    else
        null;
    return try cg.unionInit(ty, extra.field_index, payload);
}

fn airMulAdd(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const extra = cg.air.extraData(Air.Bin, pl_op.payload).data;

    const a = cg.temporary(cg.typeOf(extra.lhs), try cg.resolve(extra.lhs));
    const b = cg.temporary(cg.typeOf(extra.rhs), try cg.resolve(extra.rhs));
    const c = cg.temporary(cg.typeOf(pl_op.operand), try cg.resolve(pl_op.operand));

    const result_ty = cg.typeOfIndex(inst);
    const info = cg.arithmeticTypeInfo(result_ty);
    assert(info.class == .float); // .mul_add is only emitted for floats

    const zcu = cg.zcu;
    const target = zcu.getTarget();

    var result = a;
    const ops = result.instructionCount();
    const results = cg.allocIds(ops);
    const op_result_ty_id = try cg.temporaryType(result.scalar_ty, if (result.shape == .unrolled) .scalar else result.shape);
    const op_a = try a.transform(cg, result.shape);
    const op_b = try b.transform(cg, result.shape);
    const op_c = try c.transform(cg, result.shape);

    const set = try cg.importExtendedSet();
    const opcode: u32 = switch (target.os.tag) {
        .opencl => @backingInt(spec.OpenClOpcode.fma),
        // NOTE: Vulkan's FMA does not meet Zig's nor OpenCL's precision guarantees and needs
        // to be emulated.
        .vulkan, .opengl => @backingInt(spec.GlslOpcode.Fma),
        else => unreachable,
    };

    for (0..ops) |i| {
        try cg.body.emit(cg.gpa, .OpExtInst, .{
            .id_result_type = op_result_ty_id,
            .id_result = results.at(i),
            .set = set,
            .instruction = .{ .inst = opcode },
            .id_ref_4 = &.{ op_a.at(i), op_b.at(i), op_c.at(i) },
        });
    }

    result.value = switch (result.shape) {
        .scalar, .vector => .{ .singleton = results.at(0) },
        .unrolled => .{ .exploded_vector = results },
    };
    return try result.materialize(cg);
}

fn airFieldParentPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const zcu = cg.zcu;
    const target = zcu.getTarget();
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.FieldParentPtr, ty_pl.payload).data;

    const parent_ptr_ty = ty_pl.ty;
    const parent_ty = parent_ptr_ty.childType(zcu);
    const result_ty_id = try cg.resolveType(parent_ptr_ty, .indirect);

    const field_ptr = try cg.resolve(extra.field_ptr);
    const field_ptr_ty = cg.typeOf(extra.field_ptr);
    const field_ptr_int = try cg.intFromPtr(field_ptr);
    const field_offset = parent_ty.structFieldOffset(extra.field_index, zcu);

    const base_ptr_int = base_ptr_int: {
        if (field_offset == 0) break :base_ptr_int field_ptr_int;

        const field_offset_id = try cg.constInt(.usize, field_offset);
        const field_ptr_tmp: Temporary = .init(.usize, field_ptr_int);
        const field_offset_tmp: Temporary = .init(.usize, field_offset_id);
        const result = try cg.buildBinary(.OpISub, field_ptr_tmp, field_offset_tmp);
        break :base_ptr_int try result.materialize(cg);
    };

    if (target_util.addrSpaceIsLogical(target, field_ptr_ty.ptrAddressSpace(zcu))) {
        return cg.fail(
            "cannot cast integer to pointer with address space '{s}'",
            .{@tagName(field_ptr_ty.ptrAddressSpace(zcu))},
        );
    }

    const base_ptr = cg.allocId();
    try cg.body.emit(cg.gpa, .OpConvertUToPtr, .{
        .id_result_type = result_ty_id,
        .id_result = base_ptr,
        .integer_value = base_ptr_int,
    });

    return base_ptr;
}

fn airRuntimeNavPtr(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const ty_nav = cg.air.instructions.items(.data)[@backingInt(inst)].ty_nav;
    return try cg.resolveNav(ty_nav.nav);
}

fn airSpirvRuntimeArrayLen(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    const gpa = cg.gpa;
    const ty_pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
    const extra = cg.air.extraData(Air.StructField, ty_pl.payload).data;
    const struct_ptr_id = try cg.resolve(extra.struct_operand);
    const u32_ty_id = try cg.intType(.unsigned, 32);
    const result_id = cg.allocId();
    try cg.body.emit(gpa, .OpArrayLength, .{
        .id_result_type = u32_ty_id,
        .id_result = result_id,
        .structure = struct_ptr_id,
        .array_member = extra.field_index,
    });
    return result_id;
}

fn builtin3D(
    cg: *CodeGen,
    result_ty: Type,
    built_in: spec.BuiltIn,
    dimension: u32,
    out_of_range_value: anytype,
) !Id {
    const gpa = cg.gpa;
    if (dimension >= 3) return try cg.constInt(result_ty, out_of_range_value);
    const u32_ty_id = try cg.intType(.unsigned, 32);
    const vec_ty_id = try cg.vectorType(3, u32_ty_id);
    const ptr_ty_id = try cg.ptrType(vec_ty_id, .input);
    const builtins_gop = try cg.builtins.getOrPut(gpa, .{ built_in, .input });
    if (!builtins_gop.found_existing) {
        builtins_gop.value_ptr.* = cg.allocId();
        try cg.module.emit(gpa, .OpVariable, .{
            .id_result_type = ptr_ty_id,
            .id_result = builtins_gop.value_ptr.*,
            .storage_class = .input,
        });
        try cg.decorate(builtins_gop.value_ptr.*, .{ .built_in = .{ .built_in = built_in } });
    }
    const ptr_id = builtins_gop.value_ptr.*;
    const vec_id = cg.allocId();
    try cg.body.emit(gpa, .OpLoad, .{
        .id_result_type = vec_ty_id,
        .id_result = vec_id,
        .pointer = ptr_id,
    });
    return try cg.extractVectorComponent(result_ty, vec_id, dimension);
}

fn airWorkItemId(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    if (cg.liveness.isUnused(inst)) return null;
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const dimension = pl_op.payload;
    return try cg.builtin3D(.u32, .local_invocation_id, dimension, 0);
}

// TODO: this must be an OpConstant/OpSpec but even then the driver crashes.
fn airWorkGroupSize(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    if (cg.liveness.isUnused(inst)) return null;
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const dimension = pl_op.payload;
    return try cg.builtin3D(.u32, .workgroup_size, dimension, 0);
}

fn airWorkGroupId(cg: *CodeGen, inst: Air.Inst.Index) !?Id {
    if (cg.liveness.isUnused(inst)) return null;
    const pl_op = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    const dimension = pl_op.payload;
    return try cg.builtin3D(.u32, .workgroup_id, dimension, 0);
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const Target = std.Target;
const Signedness = std.lang.Signedness;
const assert = std.debug.assert;
const log = std.log.scoped(.codegen);

const builtin = @import("builtin");
const link = @import("../../link.zig");
const codegen = @import("../../codegen.zig");
const target_util = @import("../../target.zig");
const Zcu = @import("../../Zcu.zig");
const Type = @import("../../Type.zig");
const Value = @import("../../Value.zig");
const Air = @import("../../Air.zig");
const InternPool = @import("../../InternPool.zig");
const Section = @import("Section.zig");
const Assembler = @import("Assembler.zig");
const Mir = @import("Mir.zig");

const spec = @import("spec.zig");
const Opcode = spec.Opcode;
const Word = spec.Word;
const Id = spec.Id;
const IdRange = spec.IdRange;
const StorageClass = spec.StorageClass;

const CodeGen = @This();
