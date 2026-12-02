const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const DW = std.dwarf;
const Builder = std.zig.llvm.Builder;
const builtin = @import("builtin");
const build_options = @import("build_options");

const Air = @import("../Air.zig");
const codegen = @import("../codegen.zig");
const Compilation = @import("../Compilation.zig");
const InternPool = @import("../InternPool.zig");
const link = @import("../link.zig");
const Module = @import("../Module.zig");
const target_util = @import("../target.zig");
const Type = @import("../Type.zig");
const Value = @import("../Value.zig");
const Zcu = @import("../Zcu.zig");
const aarch64_c_abi = @import("aarch64/abi.zig");
const FuncGen = @import("llvm/FuncGen.zig");
const isByRef = FuncGen.isByRef;
const fnReturnStrat = FuncGen.fnReturnStrat;
const iterateParamTypes = FuncGen.iterateParamTypes;
const ccAbiPromoteInt = FuncGen.ccAbiPromoteInt;

const log = std.log.scoped(.codegen);

pub fn legalizeFeatures(target: *const std.Target) ?*const Air.Legalize.Features {
    // LLVM miscompiles reductions and bitcasts of bool vectors on Hexagon, so do them one element at a time.
    // https://github.com/llvm/llvm-project/issues/237727
    if (target.cpu.arch == .hexagon) return comptime &.init(.{
        .expand_int_from_float_safe = true,
        .expand_int_from_float_optimized_safe = true,
        .scalarize_bit_cast_array = true,

        .expand_int_cast_safe = true,
        .scalarize_bit_cast_vector_non_elementwise = true,
        .scalarize_reduce = true,
    });
    return switch (target.cpu.arch.endian()) {
        inline else => |endian| comptime &.init(.{
            .expand_int_from_float_safe = true,
            .expand_int_from_float_optimized_safe = true,

            .scalarize_bit_cast_array = true,
            // LLVM's `bitcast` on vectors places element 0 in the least significant bits on
            // little-endian targets, which matches our semantics; but it does the opposite on
            // big-endian targets, so in that case we need to scalarize.
            .scalarize_bit_cast_vector_non_elementwise = endian != .little,
        }),
    };
}

pub fn supportsTailCall(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .wasm32, .wasm64 => target.cpu.has(.wasm, .tail_call),
        // Although these ISAs support tail calls, LLVM does not support tail calls on them.
        else => !(target.cpu.arch.isMips() or target.cpu.arch.isPowerpc()),
    };
}

const CodeModel = enum {
    default,
    tiny,
    small,
    kernel,
    medium,
    large,
};

pub fn codeModel(model: std.lang.CodeModel, target: *const std.Target) CodeModel {
    // Roughly match Clang's mapping of GCC code models to LLVM code models.
    return switch (model) {
        .default => .default,
        .extreme, .large => .large,
        .kernel => .kernel,
        .medany => if (target.cpu.arch.isRiscv()) .medium else .large,
        .medium => .medium,
        .medmid => .medium,
        .normal, .medlow, .small => .small,
        .tiny => .tiny,
    };
}

pub const Object = struct {
    gpa: Allocator,
    builder: Builder,

    /// This pool contains only types (and not `@as(type, undefined)`). It has two purposes:
    ///
    /// * Lazily tracking ABI alignment of types, so that `@"align"` attributes can be set to a
    ///   type's ABI alignment before that type is fully resolved. Each type in the pool has a
    ///   corresponding entry in `lazy_abi_aligns`.
    ///
    /// * If `!Object.builder.strip`, lazily tracking debug information types, so that debug
    ///   information can handle indirect self-reference (and so that debug information works
    ///   correctly across incremental updates). Each type has a corresponding entry in
    ///   `debug_types`, provided that `Object.builder.strip` is `false`.
    type_pool: link.ConstPool,

    /// Keyed on `link.ConstPool.Index`.
    lazy_abi_aligns: std.ArrayList(Builder.Alignment.Lazy),

    debug_compile_unit: Builder.Metadata.Optional,

    debug_enums_fwd_ref: Builder.Metadata.Optional,
    debug_globals_fwd_ref: Builder.Metadata.Optional,

    debug_enums: std.ArrayList(Builder.Metadata),
    debug_globals: std.ArrayList(Builder.Metadata),

    debug_file_map: std.AutoHashMapUnmanaged(Zcu.File.Index, Builder.Metadata),

    /// Keyed on `link.ConstPool.Index`.
    debug_types: std.ArrayList(Builder.Metadata),
    /// Initially `.none`, set if the type `anyerror` is lowered to a debug type. The type will not
    /// actually be created until `emit`, which must resolve this reference with an appropriate enum
    /// type from the global error set.
    debug_anyerror_fwd_ref: Builder.Metadata.Optional,

    zcu: *Zcu,
    /// Maps a `Nav` to the corresponding LLVM global.
    nav_map: std.AutoHashMapUnmanaged(InternPool.Nav.Index, Builder.Global.Index),
    /// Same as `nav_map` but for UAVs (which are always global constants).
    uav_map: std.AutoHashMapUnmanaged(struct {
        val: InternPool.Index,
        @"addrspace": std.lang.AddressSpace,
    }, Builder.Variable.Index),
    /// Same as `uav_map` but for llvm values not originating from the frontend.
    const_map: std.AutoHashMapUnmanaged(Builder.Constant, Builder.Variable.Index),
    /// Maps enum types to their corresponding LLVM functions for implementing the `tag_name` instruction.
    enum_tag_name_map: std.AutoHashMapUnmanaged(InternPool.Index, Builder.Function.Index),
    /// Serves the same purpose as `enum_tag_name_map` but for the `is_named_enum_value` instruction.
    named_enum_map: std.AutoHashMapUnmanaged(InternPool.Index, Builder.Function.Index),
    /// Maps Zig types to LLVM types. The table memory is backed by the GPA of
    /// the compiler.
    /// TODO when InternPool garbage collection is implemented, this map needs
    /// to be garbage collected as well.
    type_map: TypeMap,
    /// The LLVM global table which holds the names corresponding to Zig errors.
    /// Note that the values are not added until `emit`, when all errors in
    /// the compilation are known.
    error_name_table: Builder.Variable.Index,
    /// Constant variable whose value is the number of errors in the Zcu.
    ///
    /// Initially `.none`---populated lazily by `getErrorsLen`.
    ///
    /// If this is not `.none`, the variable's initializer is set in `emit`.
    errors_len_variable: Builder.Variable.Index,

    /// Values for `@llvm.used`.
    used: std.ArrayList(Builder.Constant),

    /// Whether any function has the `minsize` attribute.
    any_minsize: bool,

    pub const Ptr = if (@import("../dev.zig").env.supports(.llvm_backend)) *Object else noreturn;

    const TypeMap = std.AutoHashMapUnmanaged(InternPool.Index, Builder.Type);

    pub fn create(arena: Allocator, zcu: *Zcu) !Ptr {
        const comp = zcu.comp;
        const gpa = comp.gpa;
        const target = zcu.getTarget();

        var builder = try Builder.init(.{
            .allocator = gpa,
            .strip = comp.config.debug_format == .strip,
            .name = comp.root_name,
            .target = target,
        });
        errdefer builder.deinit();

        const debug_compile_unit, const debug_enums_fwd_ref, const debug_globals_fwd_ref =
            if (!builder.strip) debug_info: {
                // We fully resolve all paths at this point to avoid lack of
                // source line info in stack traces or lack of debugging
                // information which, if relative paths were used, would be
                // very location dependent.
                // TODO: the only concern I have with this is WASI as either host or target, should
                // we leave the paths as relative then?
                // TODO: This is totally wrong. In dwarf, paths are encoded as relative to
                // a particular directory, and then the directory path is specified elsewhere.
                // In the compiler frontend we have it stored correctly in this
                // way already, but here we throw all that sweet information
                // into the garbage can by converting into absolute paths. What
                // a terrible tragedy.
                const compile_unit_dir = try zcu.main_mod.root.toAbsolute(&comp.dirs, arena);

                const debug_file = try builder.debugFile(
                    try builder.metadataString(comp.root_name),
                    try builder.metadataString(compile_unit_dir),
                );

                const debug_enums_fwd_ref = try builder.debugForwardReference();
                const debug_globals_fwd_ref = try builder.debugForwardReference();

                const debug_compile_unit = try builder.debugCompileUnit(
                    debug_file,
                    // Don't use the version string here; LLVM misparses it when it
                    // includes the git revision.
                    try builder.metadataStringFmt("zig {d}.{d}.{d}", .{
                        build_options.semver.major,
                        build_options.semver.minor,
                        build_options.semver.patch,
                    }),
                    debug_enums_fwd_ref,
                    debug_globals_fwd_ref,
                    .{ .optimized = comp.root_mod.optimize_mode != .debug },
                );

                try builder.addNamedMetadata(try builder.string("llvm.dbg.cu"), &.{debug_compile_unit});
                break :debug_info .{
                    debug_compile_unit.toOptional(),
                    debug_enums_fwd_ref.toOptional(),
                    debug_globals_fwd_ref.toOptional(),
                };
            } else .{
                Builder.Metadata.Optional.none,
                Builder.Metadata.Optional.none,
                Builder.Metadata.Optional.none,
            };

        const obj = try arena.create(Object);
        obj.* = .{
            .gpa = gpa,
            .builder = builder,
            .type_pool = .empty,
            .lazy_abi_aligns = .empty,
            .debug_compile_unit = debug_compile_unit,
            .debug_enums_fwd_ref = debug_enums_fwd_ref,
            .debug_globals_fwd_ref = debug_globals_fwd_ref,
            .debug_enums = .empty,
            .debug_globals = .empty,
            .debug_file_map = .empty,
            .debug_types = .empty,
            .debug_anyerror_fwd_ref = .none,
            .zcu = zcu,
            .nav_map = .empty,
            .uav_map = .empty,
            .const_map = .empty,
            .enum_tag_name_map = .empty,
            .named_enum_map = .empty,
            .type_map = .empty,
            .error_name_table = .none,
            .errors_len_variable = .none,
            .used = .empty,
            .any_minsize = false,
        };
        return obj;
    }

    pub fn deinit(o: *Object) void {
        const gpa = o.gpa;
        o.type_pool.deinit(gpa);
        o.lazy_abi_aligns.deinit(gpa);
        o.debug_enums.deinit(gpa);
        o.debug_globals.deinit(gpa);
        o.debug_file_map.deinit(gpa);
        o.debug_types.deinit(gpa);
        o.nav_map.deinit(gpa);
        o.uav_map.deinit(gpa);
        o.const_map.deinit(gpa);
        o.enum_tag_name_map.deinit(gpa);
        o.named_enum_map.deinit(gpa);
        o.type_map.deinit(gpa);
        o.builder.deinit();
        o.* = undefined;
    }

    fn genErrorNameTable(o: *Object) Allocator.Error!void {
        // If o.error_name_table is null, then it was not referenced by any instructions.
        if (o.error_name_table == .none) return;

        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const error_name_list = ip.global_error_set.getNamesFromMainThread();
        const llvm_errors = try zcu.gpa.alloc(Builder.Constant, 1 + error_name_list.len);
        defer zcu.gpa.free(llvm_errors);

        // TODO: Address space
        const slice_ty = Type.slice_const_u8_sentinel_0;
        const llvm_usize_ty = try o.lowerType(.usize, .in_memory);
        const llvm_slice_ty = try o.lowerType(slice_ty, .in_memory);
        const llvm_table_ty = try o.builder.arrayType(1 + error_name_list.len, llvm_slice_ty);

        llvm_errors[0] = try o.builder.undefConst(llvm_slice_ty);
        for (llvm_errors[1..], error_name_list) |*llvm_error, name| {
            const name_string = try o.builder.stringNull(name.toSlice(ip));
            const name_init = try o.builder.stringConst(name_string);
            const name_llvm_variable = try o.builder.addVariable(.empty, name_init.typeOf(&o.builder), .default);
            try name_llvm_variable.setInitializer(name_init, &o.builder);
            name_llvm_variable.setMutability(.constant, &o.builder);
            name_llvm_variable.setAlignment(comptime .fromByteUnits(1), &o.builder);
            const llvm_global = name_llvm_variable.ptrConst(&o.builder).global;
            llvm_global.setLinkage(.private, &o.builder);
            llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);

            llvm_error.* = try o.builder.structConst(llvm_slice_ty, &.{
                name_llvm_variable.toConst(&o.builder),
                try o.builder.intConst(llvm_usize_ty, name_string.slice(&o.builder).?.len - 1),
            });
        }

        try o.error_name_table.setInitializer(
            try o.builder.arrayConst(llvm_table_ty, llvm_errors),
            &o.builder,
        );
    }

    fn genModuleLevelAssembly(object: *Object) Allocator.Error!void {
        const b = &object.builder;
        const gpa = b.gpa;
        b.module_asm.clearRetainingCapacity();
        for (object.zcu.global_assembly.values()) |assembly| {
            try b.module_asm.ensureUnusedCapacity(gpa, assembly.len + 1);
            b.module_asm.appendSliceAssumeCapacity(assembly);
            b.module_asm.appendAssumeCapacity('\n');
        }
        if (b.module_asm.last()) |last| {
            if (last != '\n') try b.module_asm.append(gpa, '\n');
        }
    }

    pub const FlushOptions = struct {
        ir_out_path: ?std.Build.Cache.Path,
        bc_out_path: ?std.Build.Cache.Path,
        want_bitcode: bool,
    };
    /// Returns `&.{}` if `options.want_bitcode` is `false`. Otherwise, the returned bitcode slice
    /// is owned by the caller and is allocated using `o.zcu.comp.gpa`.
    pub fn flush(o: *Object, pt: Zcu.PerThread, options: FlushOptions) link.Error![]const u32 {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const gpa = o.gpa;
        const io = comp.io;
        const diags = &comp.link_diags;
        const target = &comp.root_mod.resolved_target.result;

        {
            if (o.errors_len_variable != .none) {
                const errors_len = zcu.intern_pool.global_error_set.getNamesFromMainThread().len;
                const init_val = try o.builder.intConst(try o.errorIntType(.in_memory), errors_len);
                try o.errors_len_variable.setInitializer(init_val, &o.builder);
            }
            try o.genErrorNameTable();
            try o.genModuleLevelAssembly();

            if (o.used.items.len > 0) {
                const array_llvm_ty = try o.builder.arrayType(o.used.items.len, .ptr);
                const init_val = try o.builder.arrayConst(array_llvm_ty, o.used.items);
                const compiler_used_variable = try o.builder.addVariable(
                    try o.builder.strtabString("llvm.used"),
                    array_llvm_ty,
                    .default,
                );
                try compiler_used_variable.setInitializer(init_val, &o.builder);
                compiler_used_variable.setSection(try o.builder.string("llvm.metadata"), &o.builder);
                compiler_used_variable.ptrConst(&o.builder).global.setLinkage(.appending, &o.builder);
            }

            if (!o.builder.strip) {
                if (o.debug_anyerror_fwd_ref.unwrap()) |fwd_ref| {
                    const debug_anyerror_type = try o.lowerDebugAnyerrorType();
                    o.builder.resolveDebugForwardReference(fwd_ref, debug_anyerror_type);
                }

                try o.flushTypePool(pt);

                o.builder.resolveDebugForwardReference(
                    o.debug_enums_fwd_ref.unwrap().?,
                    try o.builder.metadataTuple(o.debug_enums.items),
                );

                o.builder.resolveDebugForwardReference(
                    o.debug_globals_fwd_ref.unwrap().?,
                    try o.builder.metadataTuple(o.debug_globals.items),
                );
            }
        }

        {
            var module_flags: std.ArrayList(Builder.Metadata) = try .initCapacity(o.gpa, 11);
            defer module_flags.deinit(o.gpa);

            const behavior_error = try o.builder.metadataConstant(try o.builder.intConst(.i32, 1));
            const behavior_warning = try o.builder.metadataConstant(try o.builder.intConst(.i32, 2));
            const behavior_max = try o.builder.metadataConstant(try o.builder.intConst(.i32, 7));
            const behavior_min = try o.builder.metadataConstant(try o.builder.intConst(.i32, 8));

            if (target_util.llvmMachineAbi(target)) |abi| {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_error,
                    (try o.builder.metadataString("target-abi")).toMetadata(),
                    (try o.builder.metadataString(abi)).toMetadata(),
                }));
            }

            const pic_level = target_util.picLevel(target);
            if (comp.config.pic) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_min,
                    (try o.builder.metadataString("PIC Level")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, pic_level)),
                }));
            }

            if (comp.config.pie) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_max,
                    (try o.builder.metadataString("PIE Level")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, pic_level)),
                }));
            }

            if (comp.root_mod.code_model != .default) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_error,
                    (try o.builder.metadataString("Code Model")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, @as(
                        i32,
                        switch (codeModel(comp.root_mod.code_model, target)) {
                            .default => unreachable,
                            .tiny => 0,
                            .small => 1,
                            .kernel => 2,
                            .medium => 3,
                            .large => 4,
                        },
                    ))),
                }));
            }

            if (!o.builder.strip) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_warning,
                    (try o.builder.metadataString("Debug Info Version")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, 3)),
                }));

                switch (comp.config.debug_format) {
                    .strip => unreachable,
                    .nsdi => {},
                    .dwarf => |f| {
                        module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                            behavior_max,
                            (try o.builder.metadataString("Dwarf Version")).toMetadata(),
                            try o.builder.metadataConstant(try o.builder.intConst(.i32, 4)),
                        }));

                        if (f == .@"64") {
                            module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                                behavior_max,
                                (try o.builder.metadataString("DWARF64")).toMetadata(),
                                try o.builder.metadataConstant(.@"1"),
                            }));
                        }
                    },
                    .code_view => {
                        module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                            behavior_warning,
                            (try o.builder.metadataString("CodeView")).toMetadata(),
                            try o.builder.metadataConstant(.@"1"),
                        }));
                    },
                }
            }

            if (target.os.tag == .windows and (target.cpu.arch == .x86_64 or target.cpu.arch == .x86)) {
                // Add the "RegCallv4" flag so that any functions using `x86_regcallcc` use regcall
                // v4, which is essentially a requirement on Windows. See corresponding logic in
                // `toLlvmCallConvTag`.
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_max,
                    (try o.builder.metadataString("RegCallv4")).toMetadata(),
                    try o.builder.metadataConstant(.@"1"),
                }));
            }

            // The frontend should eventually offer options to control these.
            if (target.cpu.arch.isAarch64() and (target.os.tag == .openbsd or target.abi.isAndroid())) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_min,
                    (try o.builder.metadataString("branch-target-enforcement")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, 2)),
                }));
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_min,
                    (try o.builder.metadataString("sign-return-address")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, 2)),
                }));
            }

            try o.builder.addNamedMetadata(try o.builder.string("llvm.module.flags"), module_flags.items);
        }

        {
            var p: Builder.Print = .{ .name = comp.root_name, .builder = &o.builder, .err = null };
            std.log.scoped(.@"llvm-ir").debug("{f}", .{&p});
            if (p.err) |err| return err;
        }

        if (options.ir_out_path) |path| {
            o.builder.printToFilePath(io, path.root_dir.handle, path.sub_path) catch |err| {
                return diags.fail("failed emitting LLVM module to {qf}: {t}", .{ path, err });
            };
        }

        if (!options.want_bitcode and options.bc_out_path == null) {
            return &.{};
        }

        const bitcode = try o.builder.toBitcode(gpa, .{
            .name = "zig",
            .version = build_options.semver,
        });
        errdefer gpa.free(bitcode);

        if (options.bc_out_path) |path| {
            var file = path.root_dir.handle.createFile(io, path.sub_path, .{}) catch |err|
                return diags.fail("failed to create {qf}: {t}", .{ path, err });
            defer file.close(io);
            file.writeStreamingAll(io, @ptrCast(bitcode)) catch |err|
                return diags.fail("failed to write to {qf}: {t}", .{ path, err });
        }

        if (options.want_bitcode) {
            return bitcode;
        } else {
            gpa.free(bitcode);
            return &.{};
        }
    }

    pub fn updateFunc(
        o: *Object,
        pt: Zcu.PerThread,
        func_index: InternPool.Index,
        air: *const Air,
        liveness: *const ?Air.Liveness,
    ) Zcu.CodegenFailError!void {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const gpa = comp.gpa;
        const ip = &zcu.intern_pool;
        const func = zcu.funcInfo(func_index);
        const nav = ip.getNav(func.owner_nav);
        const file_scope = zcu.navFileScopeIndex(func.owner_nav);
        const owner_mod = zcu.fileByIndex(file_scope).mod.?;
        const fn_ty = Type.fromInterned(func.ty);
        const fn_info = zcu.typeToFunc(fn_ty).?;
        const target = &owner_mod.resolved_target.result;

        const gop = try o.nav_map.getOrPut(gpa, func.owner_nav);
        if (!gop.found_existing) {
            errdefer assert(o.nav_map.remove(func.owner_nav));
            // First time lowering this NAV! Create a fresh global.
            const llvm_name = try o.builder.strtabString(nav.fqn.toSlice(ip));
            gop.value_ptr.* = try o.builder.addGlobal(llvm_name, .{
                .type = .void, // placeholder; populated below
                .kind = .{ .alias = .none }, // placeholder; populated below
            });
        }
        const llvm_global = gop.value_ptr.*;

        const llvm_function: Builder.Function.Index = switch (llvm_global.ptrConst(&o.builder).kind) {
            .function => |function| function, // re-use existing `Builder.Function`
            .replaced, .alias, .variable => try llvm_global.toNewFunction(&o.builder),
        };
        {
            const global = llvm_function.ptrConst(&o.builder).global.ptr(&o.builder);
            global.type = try o.lowerType(fn_ty, .in_memory);
            global.addr_space = toLlvmAddressSpace(nav.resolved.?.@"addrspace", target);
            global.linkage = if (o.builder.strip) .private else .internal;
            global.visibility = .default;
            global.dll_storage_class = .default;
            global.unnamed_addr = .unnamed_addr;
        }
        llvm_function.setAlignment(nav.resolved.?.@"align".toLlvm(), &o.builder);
        llvm_function.setSection(s: {
            const section = nav.resolved.?.@"linksection".toSlice(ip) orelse break :s .none;
            break :s try o.builder.string(section);
        }, &o.builder);

        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);

        // Function attributes that are independent of analysis results of the function body.
        try o.addCommonFnAttributes(
            &attributes,
            owner_mod,
            // Some backends don't respect the `naked` attribute in `TargetFrameLowering::hasFP()`,
            // so for these backends, LLVM will happily emit code that accesses the stack through
            // the frame pointer. This is nonsensical since what the `naked` attribute does is
            // suppress generation of the prologue and epilogue, and the prologue is where the
            // frame pointer normally gets set up. At time of writing, this is the case for at
            // least x86 and RISC-V.
            owner_mod.omit_frame_pointer or fn_info.cc == .naked,
        );

        try o.addCallingConventionFnAttributes(pt, llvm_function, &attributes, if (nav.getExtern(ip)) |@"extern"| .{
            .name = nav.name.toSlice(ip),
            .lib_name = @"extern".lib_name.toSlice(ip),
        } else null, .fromIntern(fn_info, ip));

        const func_analysis = func.analysisUnordered(ip);
        if (func_analysis.is_noinline) {
            try attributes.addFnAttr(.@"noinline", &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.@"noinline");
        }

        if (func_analysis.branch_hint == .cold) {
            try attributes.addFnAttr(.cold, &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.cold);
        }

        if (owner_mod.sanitize_thread and !func_analysis.disable_instrumentation) {
            try attributes.addFnAttr(.sanitize_thread, &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.sanitize_thread);
        }
        const is_naked = fn_info.cc == .naked;
        if (!func_analysis.disable_instrumentation and !is_naked) {
            if (owner_mod.fuzz) {
                try attributes.addFnAttr(.optforfuzzing, &o.builder);
            }
            _ = try attributes.removeFnAttr(.skipprofile);
            _ = try attributes.removeFnAttr(.nosanitize_coverage);
        } else {
            _ = try attributes.removeFnAttr(.optforfuzzing);
            try attributes.addFnAttr(.skipprofile, &o.builder);
            try attributes.addFnAttr(.nosanitize_coverage, &o.builder);
        }

        const disable_intrinsics = func_analysis.disable_intrinsics or owner_mod.no_builtin;
        if (disable_intrinsics) {
            // The intent here is for compiler-rt and libc functions to not generate
            // infinite recursion. For example, if we are compiling the memcpy function,
            // and llvm detects that the body is equivalent to memcpy, it may replace the
            // body of memcpy with a call to memcpy, which would then cause a stack
            // overflow instead of performing memcpy.
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("no-builtins"),
                .value = .empty,
            } }, &o.builder);
        }

        // TODO: disable this if safety is off for the function scope
        const ssp_buf_size = owner_mod.stack_protector;
        if (ssp_buf_size != 0) {
            try attributes.addFnAttr(.sspstrong, &o.builder);
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("stack-protector-buffer-size"),
                .value = try o.builder.fmt("{d}", .{ssp_buf_size}),
            } }, &o.builder);
        }

        // TODO: disable this if safety is off for the function scope
        if (owner_mod.stack_check) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("probe-stack"),
                .value = try o.builder.string("__zig_probe_stack"),
            } }, &o.builder);
        } else if (target.os.tag == .uefi) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("no-stack-arg-probe"),
                .value = .empty,
            } }, &o.builder);
        }

        const file, const subprogram = if (!owner_mod.strip) debug_info: {
            const file = try o.getDebugFile(file_scope);

            const line_number = zcu.navSrcLine(func.owner_nav) + 1;
            const is_internal_linkage = ip.indexToKey(nav.resolved.?.value) != .@"extern";
            const debug_decl_type = try o.getDebugType(pt, fn_ty);

            const subprogram = try o.builder.debugSubprogram(
                file,
                try o.builder.metadataString(nav.name.toSlice(ip)),
                try o.builder.metadataString(nav.fqn.toSlice(ip)),
                line_number,
                line_number + func.lbrace_line,
                debug_decl_type,
                .{
                    .di_flags = .{
                        .StaticMember = true,
                        .NoReturn = fn_info.return_type == .noreturn_type,
                    },
                    .sp_flags = .{
                        .Optimized = owner_mod.optimize_mode != .debug,
                        .Definition = true,
                        .LocalToUnit = is_internal_linkage,
                    },
                },
                o.debug_compile_unit.unwrap().?,
            );
            llvm_function.setSubprogram(subprogram, &o.builder);
            break :debug_info .{ file, subprogram };
        } else .{ undefined, undefined };

        const fuzz: ?FuncGen.Fuzz = f: {
            if (!owner_mod.fuzz) break :f null;
            if (func_analysis.disable_instrumentation) break :f null;
            if (is_naked) break :f null;
            if (comp.config.san_cov_trace_pc_guard) break :f null;

            // The void type used here is a placeholder to be replaced with an
            // array of the appropriate size after the POI count is known.

            // Due to error "members of llvm.compiler.used must be named", this global needs a name.
            const anon_name = try o.builder.strtabStringFmt("__sancov_gen_.{d}", .{o.used.items.len});
            const counters_variable = try o.builder.addVariable(anon_name, .void, .default);
            try o.used.append(gpa, counters_variable.toConst(&o.builder));
            counters_variable.ptrConst(&o.builder).global.setLinkage(.private, &o.builder);
            counters_variable.setAlignment(comptime .fromByteUnits(1), &o.builder);

            if (target.ofmt == .macho) {
                counters_variable.setSection(try o.builder.string("__DATA,__sancov_cntrs"), &o.builder);
            } else {
                counters_variable.setSection(try o.builder.string("__sancov_cntrs"), &o.builder);
            }

            break :f .{
                .counters_variable = counters_variable,
                .pcs = .empty,
            };
        };

        var fg: FuncGen = .{
            .object = o,
            .nav_index = func.owner_nav,
            .pt = pt,
            .gpa = gpa,
            .air = air.*,
            .liveness = liveness.*.?,
            .wip = try .init(&o.builder, .{
                .function = llvm_function,
                .strip = owner_mod.strip,
            }),
            .is_naked = fn_info.cc == .naked,
            .fuzz = fuzz,
            .arg_index = 0,
            .arg_inline_index = 0,
            .func_inst_table = .empty,
            .blocks = .empty,
            .loops = .empty,
            .switch_dispatch_info = .empty,
            .sync_scope = if (owner_mod.single_threaded) .singlethread else .system,
            .file = file,
            .scope = subprogram,
            .inlined_at = .none,
            .base_line = zcu.navSrcLine(func.owner_nav),
            .prev_dbg_line = 0,
            .prev_dbg_column = 0,
            .disable_intrinsics = disable_intrinsics,
            .allowzero_access = false,

            .ret_ptr = undefined, // populated by `genMainBody`
            .err_ret_trace = undefined, // populated by `genMainBody`
            .args = undefined, // populated by `genMainBody`
        };
        defer fg.deinit();

        fg.wip.cursor = .{ .block = try fg.wip.block(0, "Entry") };

        try fg.genMainBody();

        // If we saw any loads or stores involving `allowzero` pointers, we need to mark the whole
        // function as considering null pointers valid so that LLVM's optimizers don't remove these
        // operations on the assumption that they're undefined behavior.
        if (fg.allowzero_access) {
            try attributes.addFnAttr(.null_pointer_is_valid, &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.null_pointer_is_valid);
        }

        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);

        if (fg.fuzz) |*f| {
            {
                const array_llvm_ty = try o.builder.arrayType(f.pcs.items.len, .i8);
                f.counters_variable.ptrConst(&o.builder).global.ptr(&o.builder).type = array_llvm_ty;
                const zero_init = try o.builder.zeroInitConst(array_llvm_ty);
                try f.counters_variable.setInitializer(zero_init, &o.builder);
            }

            const array_llvm_ty = try o.builder.arrayType(f.pcs.items.len, .ptr);
            const init_val = try o.builder.arrayConst(array_llvm_ty, f.pcs.items);
            // Due to error "members of llvm.compiler.used must be named", this global needs a name.
            const anon_name = try o.builder.strtabStringFmt("__sancov_gen_.{d}", .{o.used.items.len});
            const pcs_variable = try o.builder.addVariable(anon_name, array_llvm_ty, .default);
            try pcs_variable.setInitializer(init_val, &o.builder);
            pcs_variable.setMutability(.constant, &o.builder);
            pcs_variable.setSection(switch (target.ofmt) {
                .macho => try o.builder.string("__DATA,__sancov_pcs1"),
                else => try o.builder.string("__sancov_pcs1"),
            }, &o.builder);
            pcs_variable.setAlignment(Type.usize.abiAlignment(zcu).toLlvm(), &o.builder);
            const pcs_global = pcs_variable.ptrConst(&o.builder).global;
            pcs_global.setLinkage(.private, &o.builder);
            try o.used.append(gpa, pcs_global.toConst());
        }

        try fg.wip.finish();

        // We don't use `builtin.test_functions` for running the SPIR-V tests so here is
        // a workaround to not optimize away test functions from the final module.
        if (target.cpu.arch.isSpirv() and zcu.test_functions.contains(func.owner_nav)) {
            try o.used.append(gpa, llvm_function.ptrConst(&o.builder).global.toConst());
        }

        try o.flushTypePool(pt);
    }

    pub fn updateNav(o: *Object, pt: Zcu.PerThread, nav_id: InternPool.Nav.Index) !void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const comp = zcu.comp;
        const gpa = comp.gpa;
        const arch = comp.root_mod.resolved_target.result.cpu.arch;

        const nav = ip.getNav(nav_id);
        const resolved = nav.resolved.?;

        const opt_extern: ?InternPool.Key.Extern = switch (ip.indexToKey(resolved.value)) {
            .@"extern" => |@"extern"| @"extern",
            else => null,
        };
        const nav_ty: Type = .fromInterned(resolved.type);

        // Workaround for SPIR-V not supporting references to global constants.
        // Our choices here are only between bad (defaulting constant globals
        // address space to .private) and ugly (this). I went with ugly since
        // it's scoped and doesn't break anything for other targets.
        if (arch.isSpirv() and resolved.@"const" and opt_extern == null and nav_ty.zigTypeTag(zcu) != .@"fn") {
            if (o.nav_map.get(nav_id)) |llvm_global| {
                const llvm_ref = try o.lowerNavRef(nav_id);
                try llvm_global.replace(llvm_ref.unwrap().global, &o.builder);
            }
            return;
        }

        const llvm_ty: Builder.Type = if (opt_extern != null) ty: {
            // We *must* lower this declaration no matter what. If it has a type we can't actually
            // represent (because it doesn't have runtime bits), we instead lower as the zero-size
            // type `[0 x i8]`. I don't think the type on an extern declaration actually does much
            // anyway.
            if (nav_ty.isRuntimeFnOrHasRuntimeBits(zcu)) break :ty try o.lowerType(nav_ty, .in_memory);
            break :ty try o.builder.arrayType(0, .i8);
        } else if (nav_ty.hasRuntimeBits(zcu)) ty: {
            break :ty try o.lowerType(nav_ty, .in_memory);
        } else {
            // This is a non-extern zero-bit `Nav`---we're not interested in it.
            // TODO: we might need to rethink this a little under incremental compilation. If a
            // declaration becomes zero-bit, we can't just leave its old value there, because it
            // might now be ill-formed.
            return;
        };

        const gop = try o.nav_map.getOrPut(gpa, nav_id);
        if (!gop.found_existing) {
            errdefer assert(o.nav_map.remove(nav_id));
            // First time lowering this NAV! Create a fresh global.
            const llvm_name = try o.builder.strtabString(nav.fqn.toSlice(ip));
            gop.value_ptr.* = try o.builder.addGlobal(llvm_name, .{
                .type = .void, // placeholder; populated below
                .kind = .{ .alias = .none }, // placeholder; populated below
            });
        }
        const llvm_global = gop.value_ptr.*;

        llvm_global.ptr(&o.builder).type = llvm_ty;
        llvm_global.ptr(&o.builder).addr_space = toLlvmAddressSpace(resolved.@"addrspace", zcu.getTarget());

        if (opt_extern) |@"extern"| {
            const name = name: {
                const name_slice = nav.name.toSlice(ip);
                if (zcu.getTarget().cpu.arch.isWasm() and nav_ty.zigTypeTag(zcu) == .@"fn") {
                    if (@"extern".lib_name.toSlice(ip)) |lib_name_slice| {
                        if (!std.mem.eql(u8, lib_name_slice, "c")) {
                            break :name try o.builder.strtabStringFmt("{s}|{s}", .{ name_slice, lib_name_slice });
                        }
                    }
                }
                break :name try o.builder.strtabString(name_slice);
            };
            if (o.builder.getGlobal(name)) |other_global| {
                if (other_global != llvm_global) {
                    // Another global already has this name; just use it in place of this global.
                    try llvm_global.replace(other_global, &o.builder);
                    return;
                }
            }
            try llvm_global.rename(name, &o.builder);
            llvm_global.ptr(&o.builder).unnamed_addr = .default;
            llvm_global.ptr(&o.builder).dll_storage_class = switch (@"extern".is_dll_import) {
                true => .dllimport,
                false => .default,
            };
            llvm_global.ptr(&o.builder).linkage = switch (@"extern".linkage) {
                .strong => .external,
                .weak => .extern_weak,
            };
            llvm_global.ptr(&o.builder).visibility = .fromSymbolVisibility(@"extern".visibility);
        } else {
            llvm_global.ptr(&o.builder).linkage = if (o.builder.strip) .private else .internal;
            llvm_global.ptr(&o.builder).visibility = .default;
            llvm_global.ptr(&o.builder).dll_storage_class = .default;
            llvm_global.ptr(&o.builder).unnamed_addr = .unnamed_addr;
        }

        const llvm_section: Builder.String = if (resolved.@"linksection".toSlice(ip)) |section| s: {
            break :s try o.builder.string(section);
        } else .none;

        // Actual function bodies with AIR go through `updateFunc` instead, so the only functions we
        // can see are extern functions or other comptime function body values (e.g. undefined). Of
        // these, only extern functions need to be lowered to LLVM functions.
        if (opt_extern != null and nav_ty.zigTypeTag(zcu) == .@"fn" and nav_ty.fnHasRuntimeBits(zcu)) {
            const fn_info = zcu.typeToFunc(nav_ty).?;
            const llvm_function: Builder.Function.Index = switch (llvm_global.ptrConst(&o.builder).kind) {
                .function => |function| function, // re-use existing `Builder.Function`
                .replaced, .alias, .variable => try llvm_global.toNewFunction(&o.builder),
            };
            llvm_function.setAlignment(resolved.@"align".toLlvm(), &o.builder);
            llvm_function.setSection(llvm_section, &o.builder);
            var attributes: Builder.FunctionAttributes.Wip = .{};
            defer attributes.deinit(&o.builder);
            try o.addCallingConventionFnAttributes(pt, llvm_function, &attributes, .{
                .name = nav.name.toSlice(ip),
                .lib_name = opt_extern.?.lib_name.toSlice(ip),
            }, .fromIntern(fn_info, ip));
            llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);
        } else {
            const file_scope = nav.srcInst(ip).resolveFile(ip);
            const mod = zcu.fileByIndex(file_scope).mod.?;

            const llvm_variable: Builder.Variable.Index = switch (llvm_global.ptrConst(&o.builder).kind) {
                .variable => |variable| variable, // re-use existing `Builder.Variable`
                .replaced, .alias, .function => try llvm_global.toNewVariable(&o.builder),
            };
            llvm_variable.setAlignment(switch (resolved.@"align") {
                .none => nav_ty.abiAlignment(zcu).toLlvm(),
                else => |a| a.toLlvm(),
            }, &o.builder);
            llvm_variable.setSection(llvm_section, &o.builder);
            llvm_variable.setMutability(if (resolved.@"const") .constant else .global, &o.builder);
            try llvm_variable.setInitializer(if (opt_extern != null) .no_init else try o.lowerValue(resolved.value, .in_memory), &o.builder);
            llvm_variable.setThreadLocal(tl: {
                if (resolved.@"threadlocal" and !mod.single_threaded) break :tl .generaldynamic;
                break :tl .default;
            }, &o.builder);

            if (!mod.strip) {
                const debug_file = try o.getDebugFile(file_scope);
                const debug_global_var_expr = try o.builder.debugGlobalVarExpression(
                    try o.builder.debugGlobalVar(
                        try o.builder.metadataString(nav.name.toSlice(ip)), // Name
                        try o.builder.metadataString(nav.fqn.toSlice(ip)), // Linkage name
                        debug_file, // File
                        debug_file, // Scope
                        zcu.navSrcLine(nav_id) + 1,
                        try o.getDebugType(pt, nav_ty),
                        llvm_variable,
                        .{ .local = llvm_global.ptrConst(&o.builder).linkage == .internal },
                    ),
                    try o.builder.debugExpression(&.{}),
                );
                llvm_variable.setGlobalVariableExpression(debug_global_var_expr, &o.builder);
                try o.debug_globals.append(o.gpa, debug_global_var_expr);
            }
        }
    }

    fn flushTypePool(o: *Object, pt: Zcu.PerThread) link.Error!void {
        try o.type_pool.flushPending(pt, .{ .llvm = o });
    }

    pub fn updateExports(
        o: *Object,
        export_indices: []const Zcu.Export.Index,
    ) link.Error!void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        for (export_indices) |export_index| {
            const ty: Type, const llvm_ptr: Builder.Constant = switch (export_index.ptr(zcu).exported) {
                .nav => |nav| exp: {
                    const nav_ty: Type = .fromInterned(ip.getNav(nav).resolved.?.type);
                    const nav_ref = try o.lowerNavRef(nav);
                    break :exp .{ nav_ty, nav_ref };
                },
                .uav => |uav| exp: {
                    const uav_ty = Value.fromInterned(uav).typeOf(zcu);
                    const uav_ref = try o.lowerUavRef(
                        uav,
                        uav_ty.abiAlignment(zcu).toLlvm(),
                        target_util.defaultAddressSpace(zcu.getTarget(), .global_constant),
                    );
                    break :exp .{ uav_ty, uav_ref };
                },
            };
            switch (llvm_ptr.unwrap()) {
                .global => |global| try o.addGlobalExport(global, ty, export_index),
                .constant => @panic("LLVM TODO: export zero-bit value"),
            }
        }
    }

    fn addGlobalExport(
        o: *Object,
        llvm_global: Builder.Global.Index,
        ty: Type,
        export_index: Zcu.Export.Index,
    ) link.Error!void {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const ip = &zcu.intern_pool;

        const exp = export_index.ptr(zcu);

        // If we're on COFF and linking with LLD, the linker cares about our exports to determine the subsystem in use.
        coff_export_flags: {
            const lf = comp.bin_file orelse break :coff_export_flags;
            const lld = lf.cast(.lld) orelse break :coff_export_flags;
            const coff = switch (lld.ofmt) {
                .elf, .wasm => break :coff_export_flags,
                .coff => |*coff| coff,
            };
            if (ty.zigTypeTag(zcu) != .@"fn") break :coff_export_flags;
            const flags = &coff.lld_export_flags;
            if (exp.opts.name.eqlSlice("main", ip)) flags.c_main = true;
            if (exp.opts.name.eqlSlice("WinMain", ip)) flags.winmain = true;
            if (exp.opts.name.eqlSlice("wWinMain", ip)) flags.wwinmain = true;
            if (exp.opts.name.eqlSlice("WinMainCRTStartup", ip)) flags.winmain_crt_startup = true;
            if (exp.opts.name.eqlSlice("wWinMainCRTStartup", ip)) flags.wwinmain_crt_startup = true;
            if (exp.opts.name.eqlSlice("DllMainCRTStartup", ip)) flags.dllmain_crt_startup = true;
            if (exp.opts.name.eqlSlice("_DllMainCRTStartup", ip)) flags.dllmain_crt_startup = true;
        }

        // If the export specifies a linksection, set the exported variable's section to that one.
        // This is kind of a hack because `std.lang.ExportOptions.section` doesn't actually make
        // much sense: the linksection should be associated with the declaration itself rather than
        // some particular symbol it is exported as!
        if (exp.opts.section.toSlice(ip)) |section_slice| {
            const variable = &llvm_global.ptrConst(&o.builder).kind.variable;
            variable.setSection(try o.builder.string(section_slice), &o.builder);
        }

        const arch = comp.root_mod.resolved_target.result.cpu.arch;
        const workaround_alias_bugs = arch == .amdgcn or arch == .nvptx or arch == .nvptx64;

        const llvm_global_ty = llvm_global.typeOf(&o.builder);

        // All exports are represented as aliases to the original global.

        // TODO: we currently do not delete old exports. To do that we'll need to track which
        // globals actually *are* exports.

        const exp_name = try o.builder.strtabString(exp.opts.name.toSlice(ip));

        // Our goal is to make an alias with the name `exp_name`, but if that name is already
        // taken by some existing global, we need to figure out what to do with that existing
        // global.
        //
        // The name, aliasee, and type will be set within this block. Other properties of the
        // alias will be set below.
        const alias_global: Builder.Global.Index = global: {
            // WORKAROUND (see https://github.com/llvm/llvm-project/issues/213504, https://github.com/llvm/llvm-project/issues/214835)
            // For NVPTX, LLVM throws "NVPTX aliasee must be a non-kernel function definition" if we try to alias a kernel
            // On AMDGCN, LLVM does not generate an alias for the kernel descriptor symbol on associated functions
            // To solve these, we rename the global
            if (workaround_alias_bugs) {
                try llvm_global.rename(exp_name, &o.builder);
                break :global llvm_global;
            }

            const existing_global = o.builder.getGlobal(exp_name) orelse {
                // There is no existing global with this name, so make a new alias.
                const alias = try o.builder.addAlias(
                    exp_name,
                    llvm_global_ty,
                    llvm_global.ptrConst(&o.builder).addr_space,
                    llvm_global.toConst(),
                );
                break :global alias.ptrConst(&o.builder).global;
            };
            // There is an existing global with this name, so we can't just create an alias. We
            // need to figure out what to do with the existing global instead.
            const alias: Builder.Alias.Index = switch (existing_global.ptrConst(&o.builder).kind) {
                .alias => |alias| alias: {
                    // The existing alias is from an earlier export, so if `exp` is weak, ignore it.
                    if (exp.opts.linkage == .weak) return;
                    // But otherwise, we can just repurpose the existing alias.
                    break :alias alias;
                },
                .variable, .function => alias: {
                    // This is an extern which our export resolves, so we can simply convert this
                    // global into the alias we want.
                    break :alias try existing_global.toNewAlias(&o.builder);
                },
                .replaced => unreachable, // a replaced global would have lost the name `exp_name`
            };
            alias.setAliasee(llvm_global.toConst(), &o.builder);
            alias.ptrConst(&o.builder).global.ptr(&o.builder).type = llvm_global_ty;
            alias.ptrConst(&o.builder).global.ptr(&o.builder).addr_space = llvm_global.ptrConst(&o.builder).addr_space;
            break :global existing_global;
        };

        // We need the alias to *not* be `unnamed_addr` to ensure that the alias address equals
        // the address of the original global.
        alias_global.setUnnamedAddr(.default, &o.builder);

        if (comp.config.dll_export_fns and exp.opts.visibility != .hidden)
            alias_global.setDllStorageClass(.dllexport, &o.builder);
        alias_global.setLinkage(switch (exp.opts.linkage) {
            .strong => .external,
            .weak => .weak_odr,
        }, &o.builder);
        alias_global.setVisibility(switch (exp.opts.visibility) {
            .default => .default,
            .hidden => .hidden,
            .protected => .protected,
        }, &o.builder);
    }

    pub fn updateContainerType(o: *Object, pt: Zcu.PerThread, ty: InternPool.Index, success: bool) link.Error!void {
        _ = o.type_map.remove(ty);
        try o.type_pool.updateContainerType(pt, .{ .llvm = o }, ty, success);
        if (o.named_enum_map.get(ty)) |llvm_function| {
            try o.updateIsNamedEnumValueFunction(.fromInterned(ty), llvm_function);
        }
        if (o.enum_tag_name_map.get(ty)) |llvm_function| {
            try o.updateEnumTagNameFunction(.fromInterned(ty), llvm_function);
        }
    }

    /// Should only be called by the `link.ConstPool` implementation.
    ///
    /// `val` is always a type because `o.type_pool` only contains types.
    pub fn addConst(o: *Object, pt: Zcu.PerThread, index: link.ConstPool.Index, val: InternPool.Index) Allocator.Error!void {
        _ = pt;
        const zcu = o.zcu;
        const gpa = zcu.comp.gpa;
        assert(zcu.intern_pool.typeOf(val) == .type_type);

        {
            assert(@backingInt(index) == o.lazy_abi_aligns.items.len);
            try o.lazy_abi_aligns.ensureUnusedCapacity(gpa, 1);
            const fwd_ref = try o.builder.alignmentForwardReference();
            o.lazy_abi_aligns.appendAssumeCapacity(fwd_ref);
        }

        if (!o.builder.strip) {
            assert(@backingInt(index) == o.debug_types.items.len);
            try o.debug_types.ensureUnusedCapacity(gpa, 1);
            const fwd_ref = try o.builder.debugForwardReference();
            o.debug_types.appendAssumeCapacity(fwd_ref);
            if (val == .anyerror_type) {
                assert(o.debug_anyerror_fwd_ref.is_none);
                o.debug_anyerror_fwd_ref = fwd_ref.toOptional();
            }
        }
    }
    /// Should only be called by the `link.ConstPool` implementation.
    ///
    /// `val` is always a type because `o.type_pool` only contains types.
    pub fn updateConstIncomplete(o: *Object, pt: Zcu.PerThread, index: link.ConstPool.Index, val: InternPool.Index) Allocator.Error!void {
        _ = pt;
        const zcu = o.zcu;
        assert(zcu.intern_pool.typeOf(val) == .type_type);

        const ty: Type = .fromInterned(val);

        {
            const fwd_ref = o.lazy_abi_aligns.items[@backingInt(index)];
            o.builder.resolveAlignmentForwardReference(fwd_ref, .fromByteUnits(1));
        }

        if (!o.builder.strip) {
            assert(val != .anyerror_type);
            const fwd_ref = o.debug_types.items[@backingInt(index)];
            const name_str = try o.builder.metadataStringFmt("{f}", .{ty.fmt(zcu)});
            // If `ty` is a function, use a dummy *function* type to prevent existing debug
            // subprograms from becoming ill-formed.
            const debug_incomplete_type = switch (ty.zigTypeTag(zcu)) {
                .@"fn" => try o.builder.debugSubroutineType(null),
                else => try o.builder.debugSignedType(name_str, 0),
            };
            o.builder.resolveDebugForwardReference(fwd_ref, debug_incomplete_type);
        }
    }
    /// Should only be called by the `link.ConstPool` implementation.
    ///
    /// `val` is always a type because `o.type_pool` only contains types.
    pub fn updateConst(o: *Object, pt: Zcu.PerThread, index: link.ConstPool.Index, val: InternPool.Index) Allocator.Error!void {
        const zcu = o.zcu;
        assert(zcu.intern_pool.typeOf(val) == .type_type);

        const ty: Type = .fromInterned(val);

        {
            const fwd_ref = o.lazy_abi_aligns.items[@backingInt(index)];
            o.builder.resolveAlignmentForwardReference(fwd_ref, ty.abiAlignment(zcu).toLlvm());
        }

        if (!o.builder.strip) {
            const fwd_ref = o.debug_types.items[@backingInt(index)];
            if (val == .anyerror_type) {
                // Don't lower this now; it will be populated in `emit` instead.
                assert(o.debug_anyerror_fwd_ref == fwd_ref.toOptional());
            } else {
                const debug_type = try o.lowerDebugType(pt, ty, fwd_ref);
                o.builder.resolveDebugForwardReference(fwd_ref, debug_type);
            }
        }
    }

    pub fn getDebugFile(o: *Object, file_index: Zcu.File.Index) Allocator.Error!Builder.Metadata {
        const gpa = o.gpa;
        const gop = try o.debug_file_map.getOrPut(gpa, file_index);
        errdefer assert(o.debug_file_map.remove(file_index));
        if (gop.found_existing) return gop.value_ptr.*;

        const dirs = o.zcu.comp.dirs;
        const path = o.zcu.fileByIndex(file_index).path;
        const root_path: ?[]const u8 = switch (path.root) {
            .zig_lib => dirs.zig_lib.path,
            .global_cache => dirs.global_cache.path,
            .local_cache => dirs.local_cache.path,
            .build_root => dirs.build_root.path,
            .none => null,
        };

        const file = if (root_path) |root|
            try o.builder.debugFile(
                try o.builder.metadataString(path.sub_path),
                try o.builder.metadataString(root),
            )
        else blk: {
            const relative = try std.fs.path.relative(gpa, dirs.cwd, null, dirs.cwd, path.sub_path);
            defer gpa.free(relative);
            break :blk try o.builder.debugFile(
                try o.builder.metadataString(relative),
                try o.builder.metadataString(dirs.cwd),
            );
        };

        gop.value_ptr.* = file;
        return file;
    }

    pub fn getDebugType(o: *Object, pt: Zcu.PerThread, ty: Type) Allocator.Error!Builder.Metadata {
        assert(!o.builder.strip);
        const index = o.type_pool.get(pt, .{ .llvm = o }, ty.toIntern()) catch |err| return @errorCast(err);
        return o.debug_types.items[@backingInt(index)];
    }

    /// In codegen logic, instead of calling this directly, use `getDebugType` to get a forward
    /// reference which will be populated only when all necessary type resolution is complete.
    fn lowerDebugType(
        o: *Object,
        pt: Zcu.PerThread,
        ty: Type,
        ty_fwd_ref: Builder.Metadata,
    ) Allocator.Error!Builder.Metadata {
        assert(!o.builder.strip);

        const gpa = o.gpa;
        const zcu = o.zcu;
        const target = zcu.getTarget();
        const ip = &zcu.intern_pool;

        const name = try o.builder.metadataStringFmt("{f}", .{ty.fmt(zcu)});

        // lldb cannot handle non-byte-sized types, so in the logic below, bit sizes are padded up.
        // For instance, `bool` is considered to be 8 bits, and `u60` is considered to be 64 bits.

        // I tried using variants (DW_TAG_variant_part + DW_TAG_variant) to encode error unions,
        // tagged unions, etc; this would have told debuggers which field was active, which could
        // improve UX significantly. GDB handles this perfectly fine, but unfortunately, LLDB has no
        // handling for variants at all, and will never print fields in them, so I opted not to use
        // them for now.

        switch (ty.zigTypeTag(zcu)) {
            .void,
            .noreturn,
            .comptime_int,
            .comptime_float,
            .type,
            .undefined,
            .null,
            .enum_literal,
            .spirv,
            => return o.builder.debugSignedType(name, 0),

            .float => return o.builder.debugFloatType(name, ty.floatBits(target)),

            .bool => return o.builder.debugBoolType(name, 8),

            .int => {
                const info = ty.intInfo(zcu);
                const bits = ty.abiSize(zcu) * 8;
                return switch (info.signedness) {
                    .signed => try o.builder.debugSignedType(name, bits),
                    .unsigned => try o.builder.debugUnsignedType(name, bits),
                };
            },

            .pointer => {
                const ptr_size = Type.ptrAbiSize(zcu.getTarget());
                const ptr_align = Type.ptrAbiAlignment(zcu.getTarget());

                if (ty.isSlice(zcu)) {
                    const debug_ptr_type = try o.builder.debugMemberType(
                        try o.builder.metadataString("ptr"),
                        null, // file
                        ty_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, ty.slicePtrFieldType(zcu)),
                        ptr_size * 8,
                        ptr_align.toByteUnits().? * 8,
                        0, // offset
                    );

                    const debug_len_type = try o.builder.debugMemberType(
                        try o.builder.metadataString("len"),
                        null, // file
                        ty_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, .usize),
                        ptr_size * 8,
                        ptr_align.toByteUnits().? * 8,
                        ptr_size * 8,
                    );

                    return o.builder.debugStructType(
                        name,
                        null, // file
                        o.debug_compile_unit.unwrap().?, // scope
                        0, // line
                        null, // underlying type
                        ptr_size * 2 * 8,
                        ptr_align.toByteUnits().? * 8,
                        try o.builder.metadataTuple(&.{
                            debug_ptr_type,
                            debug_len_type,
                        }),
                    );
                }

                return o.builder.debugPointerType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    try o.getDebugType(pt, ty.childType(zcu)),
                    ptr_size * 8,
                    ptr_align.toByteUnits().? * 8,
                    0, // offset
                );
            },
            .array => return o.builder.debugArrayType(
                name,
                null, // file
                o.debug_compile_unit.unwrap().?, // scope
                0, // line
                try o.getDebugType(pt, ty.childType(zcu)),
                ty.abiSize(zcu) * 8,
                ty.abiAlignment(zcu).toByteUnits().? * 8,
                try o.builder.metadataTuple(&.{
                    try o.builder.debugSubrange(
                        try o.builder.metadataConstant(try o.builder.intConst(.i64, 0)),
                        try o.builder.metadataConstant(try o.builder.intConst(.i64, ty.arrayLen(zcu))),
                    ),
                }),
            ),
            .vector => {
                const elem_ty = ty.childType(zcu);
                // Vector elements cannot be padded since that would make
                // @bitSizeOf(elem) * len > @bitSizOf(vec).
                // Neither gdb nor lldb seem to be able to display non-byte sized
                // vectors properly.
                const debug_elem_type = switch (elem_ty.zigTypeTag(zcu)) {
                    .int => blk: {
                        const info = elem_ty.intInfo(zcu);
                        break :blk switch (info.signedness) {
                            .signed => try o.builder.debugSignedType(name, info.bits),
                            .unsigned => try o.builder.debugUnsignedType(name, info.bits),
                        };
                    },
                    .bool => try o.builder.debugBoolType(try o.builder.metadataString("bool"), 1),
                    // We don't pad pointers or floats, so we can lower those normally.
                    .pointer, .optional, .float => try o.getDebugType(pt, elem_ty),
                    else => unreachable,
                };

                return o.builder.debugVectorType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    debug_elem_type,
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&.{
                        try o.builder.debugSubrange(
                            try o.builder.metadataConstant(try o.builder.intConst(.i64, 0)),
                            try o.builder.metadataConstant(try o.builder.intConst(.i64, ty.vectorLen(zcu))),
                        ),
                    }),
                );
            },
            .optional => {
                const payload_ty = ty.optionalChild(zcu);
                if (ty.optionalReprIsPayload(zcu)) {
                    return o.builder.debugTypedefType(
                        name,
                        null, // file
                        o.debug_compile_unit.unwrap().?, // scope
                        0, // line
                        try o.getDebugType(pt, payload_ty),
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        0, // offset
                    );
                }

                const payload_size = payload_ty.abiSize(zcu);

                const non_null_ty = Type.u8;
                const non_null_size = non_null_ty.abiSize(zcu);
                const non_null_align = non_null_ty.abiAlignment(zcu);
                const non_null_offset = non_null_align.forward(payload_size);

                const debug_payload_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("payload"),
                    null, // file
                    ty_fwd_ref, // scope
                    0, // line
                    try o.getDebugType(pt, payload_ty),
                    payload_size * 8,
                    payload_ty.abiAlignment(zcu).toByteUnits().? * 8,
                    0, // offset
                );

                const debug_some_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("some"),
                    null,
                    ty_fwd_ref,
                    0,
                    try o.getDebugType(pt, non_null_ty),
                    non_null_size * 8,
                    non_null_align.toByteUnits().? * 8,
                    non_null_offset * 8,
                );

                return o.builder.debugStructType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    null, // underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&.{
                        debug_payload_type,
                        debug_some_type,
                    }),
                );
            },
            .error_union => {
                const error_ty = ty.errorUnionSet(zcu);
                const payload_ty = ty.errorUnionPayload(zcu);

                const error_size = error_ty.abiSize(zcu);
                const error_align = error_ty.abiAlignment(zcu);
                const payload_size = payload_ty.abiSize(zcu);
                const payload_align = payload_ty.abiAlignment(zcu);

                const error_offset: u64, const payload_offset: u64 = offsets: {
                    if (error_align.compare(.gt, payload_align)) {
                        break :offsets .{ 0, payload_align.forward(error_size) };
                    } else {
                        break :offsets .{ error_align.forward(payload_size), 0 };
                    }
                };

                const error_field = try o.builder.debugMemberType(
                    try o.builder.metadataString("error"),
                    null, // file
                    ty_fwd_ref,
                    0, // line
                    try o.getDebugType(pt, error_ty),
                    error_size * 8,
                    error_align.toByteUnits().? * 8,
                    error_offset * 8,
                );
                const payload_field = try o.builder.debugMemberType(
                    try o.builder.metadataString("payload"),
                    null, // file
                    ty_fwd_ref, // scope
                    0, // line
                    try o.getDebugType(pt, payload_ty),
                    payload_size * 8,
                    payload_align.toByteUnits().? * 8,
                    payload_offset * 8,
                );

                return o.builder.debugStructType(
                    name,
                    null, // File
                    o.debug_compile_unit.unwrap().?, // Scope
                    0, // Line
                    null, // Underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&.{ error_field, payload_field }),
                );
            },
            .error_set => {
                assert(ty.toIntern() != .anyerror_type); // handled specially in `updateConst`; will be populated by `emit` instead
                // Error sets are just named wrappers around `anyerror`.
                return o.builder.debugTypedefType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    try o.getDebugType(pt, .anyerror),
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    0, // offset
                );
            },
            .@"fn" => {
                if (!ty.fnHasRuntimeBits(zcu)) {
                    // Use a dummy *function* type to prevent existing debug subprograms from
                    // becoming ill-formed.
                    return o.builder.debugSubroutineType(null);
                }

                const fn_info = zcu.typeToFunc(ty).?;

                var debug_param_types: std.ArrayList(Builder.Metadata) = try .initCapacity(gpa, 3 + fn_info.param_types.len);
                defer debug_param_types.deinit(gpa);

                // Return type goes first.
                if (try fnReturnStrat(o, fn_info.cc, .fromInterned(fn_info.return_type)) == .sret) {
                    // Actual return type is void, then first arg is the sret pointer.
                    const ptr_ty = try pt.singleMutPtrType(.fromInterned(fn_info.return_type));
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, .void));
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, ptr_ty));
                } else {
                    const ret_ty: Type = .fromInterned(fn_info.return_type);
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, ret_ty));
                }

                if (fn_info.cc == .auto and zcu.comp.config.any_error_tracing) {
                    // Stack trace pointer.
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, .ptr_usize));
                }

                for (fn_info.param_types.get(ip)) |param_ty_ip| {
                    const param_ty: Type = .fromInterned(param_ty_ip);
                    if (!param_ty.hasRuntimeBits(zcu)) continue;
                    if (isByRef(param_ty, zcu)) {
                        const ptr_ty = try pt.singleConstPtrType(param_ty);
                        debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, ptr_ty));
                    } else {
                        debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, param_ty));
                    }
                }

                return o.builder.debugSubroutineType(
                    try o.builder.metadataTuple(debug_param_types.items),
                );
            },
            .@"struct" => {
                if (ty.isTuple(zcu)) {
                    const tuple = ip.indexToKey(ty.toIntern()).tuple_type;
                    var fields: std.ArrayList(Builder.Metadata) = .empty;
                    defer fields.deinit(gpa);

                    try fields.ensureUnusedCapacity(gpa, tuple.types.len);

                    comptime assert(struct_layout_version == 2);
                    var offset: u64 = 0;

                    for (tuple.types.get(ip), tuple.values.get(ip), 0..) |field_ty_ip, field_val, i| {
                        const field_ty: Type = .fromInterned(field_ty_ip);
                        if (field_val != .none or !field_ty.hasRuntimeBits(zcu)) continue;

                        const field_size = field_ty.abiSize(zcu);
                        const field_align = field_ty.abiAlignment(zcu);
                        const field_offset = field_align.forward(offset);
                        offset = field_offset + field_size;

                        fields.appendAssumeCapacity(try o.builder.debugMemberType(
                            try o.builder.metadataStringFmt("{d}", .{i}),
                            null, // file
                            ty_fwd_ref,
                            0, // line
                            try o.getDebugType(pt, field_ty),
                            field_size * 8,
                            field_align.toByteUnits().? * 8,
                            field_offset * 8,
                        ));
                    }

                    return o.builder.debugStructType(
                        name,
                        null, // file
                        o.debug_compile_unit.unwrap().?,
                        0, // line
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        (ty.abiAlignment(zcu).toByteUnits() orelse 0) * 8,
                        try o.builder.metadataTuple(fields.items),
                    );
                }

                const struct_type = zcu.typeToStruct(ty).?;

                const file = try o.getDebugFile(struct_type.zir_index.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                var fields: std.ArrayList(Builder.Metadata) = .empty;
                defer fields.deinit(gpa);

                switch (struct_type.layout) {
                    .@"bitpack" => {
                        try fields.ensureTotalCapacityPrecise(gpa, 1);
                        fields.appendAssumeCapacity(try o.builder.debugMemberType(
                            try o.builder.metadataString("bits"),
                            null, // file
                            ty_fwd_ref,
                            0, // line
                            try o.getDebugType(pt, .fromInterned(struct_type.bitpack_backing_int_type)),
                            ty.abiSize(zcu) * 8,
                            ty.abiAlignment(zcu).toByteUnits().? * 8,
                            0, // offset
                        ));
                    },
                    .auto, .@"extern" => {
                        comptime assert(struct_layout_version == 2);
                        try fields.ensureTotalCapacityPrecise(gpa, struct_type.field_types.len);
                        var it = struct_type.iterateRuntimeOrder(ip);
                        while (it.next()) |field_index| {
                            const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                            if (!field_ty.hasRuntimeBits(zcu)) continue;
                            const field_size = field_size: {
                                if (field_ty.isSpirvRuntimeArray(zcu)) {
                                    assert(field_index == it.fields_len - 1);
                                    break :field_size 0;
                                }
                                break :field_size field_ty.abiSize(zcu);
                            };
                            const field_align = switch (ty.explicitFieldAlignment(field_index, zcu)) {
                                .none => field_ty.abiAlignment(zcu),
                                else => |a| a,
                            };
                            const field_offset = struct_type.field_offsets.get(ip)[field_index];
                            const field_name = struct_type.field_names.get(ip)[field_index];
                            fields.appendAssumeCapacity(try o.builder.debugMemberType(
                                try o.builder.metadataString(field_name.toSlice(ip)),
                                null, // file
                                ty_fwd_ref,
                                0, // line
                                try o.getDebugType(pt, field_ty),
                                field_size * 8,
                                field_align.toByteUnits().? * 8,
                                field_offset * 8,
                            ));
                        }
                    },
                }

                return o.builder.debugStructType(
                    name,
                    file,
                    scope,
                    line,
                    null, // underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(fields.items),
                );
            },
            .@"union" => {
                const union_type = ip.loadUnionType(ty.toIntern());

                const file = try o.getDebugFile(union_type.zir_index.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                const enum_tag_ty: Type = .fromInterned(union_type.enum_tag_type);

                if (union_type.layout == .@"bitpack") {
                    const bitpack_field = try o.builder.debugMemberType(
                        try o.builder.metadataString("bits"),
                        null, // file
                        ty_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, .fromInterned(union_type.bitpack_backing_int_type)),
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        0, // offset
                    );
                    return o.builder.debugStructType(
                        name,
                        file,
                        scope,
                        line,
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        try o.builder.metadataTuple(&.{bitpack_field}),
                    );
                }

                const layout = Type.getUnionLayout(union_type, zcu);

                if (layout.payload_size == 0) {
                    const fields_tuple: ?Builder.Metadata = fields: {
                        if (layout.tag_size == 0) break :fields null;
                        break :fields try o.builder.metadataTuple(&.{
                            try o.builder.debugMemberType(
                                try o.builder.metadataString("tag"),
                                null, // file
                                ty_fwd_ref,
                                0, // line
                                try o.getDebugType(pt, enum_tag_ty),
                                layout.tag_size * 8,
                                layout.tag_align.toByteUnits().? * 8,
                                0, // offset
                            ),
                        });
                    };
                    return o.builder.debugStructType(
                        name,
                        file,
                        scope,
                        line,
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        fields_tuple,
                    );
                }

                var fields: std.ArrayList(Builder.Metadata) = try .initCapacity(gpa, union_type.field_types.len);
                defer fields.deinit(gpa);

                const payload_fwd_ref = if (layout.tag_size == 0)
                    ty_fwd_ref
                else
                    try o.builder.debugForwardReference();

                for (0..union_type.field_types.len) |field_index| {
                    const field_ty = union_type.field_types.get(ip)[field_index];

                    const field_size = Type.fromInterned(field_ty).abiSize(zcu);
                    const field_align: InternPool.Alignment = ty.explicitFieldAlignment(field_index, zcu);

                    const field_name = enum_tag_ty.enumFieldName(field_index, zcu);
                    fields.appendAssumeCapacity(try o.builder.debugMemberType(
                        try o.builder.metadataString(field_name.toSlice(ip)),
                        null, // file
                        payload_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, .fromInterned(field_ty)),
                        field_size * 8,
                        (field_align.toByteUnits() orelse 0) * 8,
                        0, // offset
                    ));
                }

                const debug_payload_type = try o.builder.debugUnionType(
                    payload_name: {
                        if (layout.tag_size == 0) break :payload_name name;
                        break :payload_name try o.builder.metadataStringFmt("{f}:Payload", .{ty.fmt(zcu)});
                    },
                    file,
                    scope,
                    line,
                    null, // underlying type
                    layout.payload_size * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(fields.items),
                );

                if (layout.tag_size == 0) {
                    return debug_payload_type;
                }

                o.builder.resolveDebugForwardReference(payload_fwd_ref, debug_payload_type);

                const tag_offset: u64, const payload_offset: u64 = offsets: {
                    if (layout.tag_align.compare(.gte, layout.payload_align)) {
                        break :offsets .{ 0, layout.payload_align.forward(layout.tag_size) };
                    } else {
                        break :offsets .{ layout.tag_align.forward(layout.payload_size), 0 };
                    }
                };

                const tag_member_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("tag"),
                    null, // file
                    ty_fwd_ref,
                    0, // line
                    try o.getDebugType(pt, enum_tag_ty),
                    layout.tag_size * 8,
                    layout.tag_align.toByteUnits().? * 8,
                    tag_offset * 8,
                );

                const payload_member_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("payload"),
                    null, // file
                    ty_fwd_ref,
                    0, // line
                    debug_payload_type,
                    layout.payload_size * 8,
                    layout.payload_align.toByteUnits().? * 8,
                    payload_offset * 8,
                );

                const full_fields: [2]Builder.Metadata =
                    if (layout.tag_align.compare(.gte, layout.payload_align))
                        .{ tag_member_type, payload_member_type }
                    else
                        .{ payload_member_type, tag_member_type };

                return o.builder.debugStructType(
                    name,
                    file,
                    scope,
                    line,
                    null, // underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&full_fields),
                );
            },
            .@"enum" => {
                const file = try o.getDebugFile(ty.typeDeclInstAllowGeneratedTag(zcu).?.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                if (!ty.hasRuntimeBits(zcu)) {
                    return o.builder.debugStructType(
                        name,
                        file,
                        scope,
                        line,
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        null, // fields
                    );
                }

                const enum_type = ip.loadEnumType(ty.toIntern());
                const enumerators = try gpa.alloc(Builder.Metadata, enum_type.field_names.len);
                defer gpa.free(enumerators);

                const int_ty: Type = .fromInterned(enum_type.int_tag_type);
                const int_info = ty.intInfo(zcu);
                assert(int_info.bits != 0);

                for (enumerators, enum_type.field_names.get(ip), 0..) |*out, field_name, field_index| {
                    var space: Value.BigIntSpace = undefined;
                    const field_val: std.math.big.int.Const = switch (enum_type.field_values.len) {
                        0 => std.math.big.int.Mutable.init(&space.limbs, field_index).toConst(),
                        else => Value.fromInterned(enum_type.field_values.get(ip)[field_index]).toBigInt(&space, zcu),
                    };
                    out.* = try o.builder.debugEnumerator(
                        try o.builder.metadataString(field_name.toSlice(ip)),
                        int_info.signedness == .unsigned,
                        int_info.bits,
                        field_val,
                    );
                }

                const debug_enum_type = try o.builder.debugEnumerationType(
                    name,
                    file,
                    scope,
                    line,
                    try o.getDebugType(pt, int_ty),
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(enumerators),
                );
                try o.debug_enums.append(gpa, debug_enum_type);
                return debug_enum_type;
            },
            .@"opaque" => {
                if (ty.toIntern() == .anyopaque_type) {
                    return o.builder.debugSignedType(name, 0);
                }

                const file = try o.getDebugFile(ty.typeDeclInstAllowGeneratedTag(zcu).?.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                return o.builder.debugStructType(
                    name,
                    file,
                    scope,
                    line,
                    null, // underlying type
                    0, // size
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    null, // fields
                );
            },
            .frame => @panic("TODO implement lowerDebugType for Frame types"),
            .@"anyframe" => @panic("TODO implement lowerDebugType for AnyFrame types"),
        }
    }

    /// Called in `emit` so that the global error set is fully populated.
    fn lowerDebugAnyerrorType(o: *Object) Allocator.Error!Builder.Metadata {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const gpa = zcu.comp.gpa;

        const error_set_bits = zcu.errorSetBits();
        const error_names = ip.global_error_set.getNamesFromMainThread();

        const enumerators = try gpa.alloc(Builder.Metadata, error_names.len + 1);
        defer gpa.free(enumerators);

        // The value 0 means "no error" in optionals and error unions.
        enumerators[0] = try o.builder.debugEnumerator(
            try o.builder.metadataString("null"),
            true, // unsigned,
            error_set_bits,
            .{ .limbs = &.{0}, .positive = true }, // zero
        );

        for (enumerators[1..], error_names, 1..) |*out, error_name, error_value| {
            var space: Value.BigIntSpace = undefined;
            var bigint: std.math.big.int.Mutable = .init(&space.limbs, error_value);
            out.* = try o.builder.debugEnumerator(
                try o.builder.metadataStringFmt("error.{f}", .{error_name.fmtId(ip)}),
                true, // unsigned
                error_set_bits,
                bigint.toConst(),
            );
        }

        const debug_enum_type = try o.builder.debugEnumerationType(
            try o.builder.metadataString("anyerror"),
            null, // file
            o.debug_compile_unit.unwrap().?, // scope
            0, // line
            try o.builder.debugUnsignedType(null, error_set_bits),
            Type.anyerror.abiSize(zcu) * 8,
            Type.anyerror.abiAlignment(zcu).toByteUnits().? * 8,
            try o.builder.metadataTuple(enumerators),
        );
        try o.debug_enums.append(gpa, debug_enum_type);
        return debug_enum_type;
    }

    fn namespaceToDebugScope(o: *Object, pt: Zcu.PerThread, namespace_index: InternPool.NamespaceIndex) !Builder.Metadata {
        const zcu = o.zcu;
        const namespace = zcu.namespacePtr(namespace_index);
        if (namespace.parent == .none) return o.getDebugFile(namespace.file_scope);
        return o.getDebugType(pt, .fromInterned(namespace.owner_type));
    }

    fn addCommonFnAttributes(
        o: *Object,
        attributes: *Builder.FunctionAttributes.Wip,
        owner_mod: *Module,
        omit_frame_pointer: bool,
    ) Allocator.Error!void {
        if (!owner_mod.red_zone) {
            try attributes.addFnAttr(.noredzone, &o.builder);
        }
        if (omit_frame_pointer) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("frame-pointer"),
                .value = try o.builder.string("none"),
            } }, &o.builder);
        } else {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("frame-pointer"),
                .value = try o.builder.string("all"),
            } }, &o.builder);
        }
        try attributes.addFnAttr(.nounwind, &o.builder);
        if (owner_mod.unwind_tables != .none) {
            try attributes.addFnAttr(
                .{ .uwtable = if (owner_mod.unwind_tables == .async) .async else .sync },
                &o.builder,
            );
        }
        if (owner_mod.optimize_mode == .small) {
            try attributes.addFnAttr(.minsize, &o.builder);
            try attributes.addFnAttr(.optsize, &o.builder);
            o.any_minsize = true;
        }
        const target = &owner_mod.resolved_target.result;
        if (target.cpu.model.llvm_name) |s| {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("target-cpu"),
                .value = try o.builder.string(s),
            } }, &o.builder);
        }
        if (owner_mod.llvm_cpu_features) |s| {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("target-features"),
                .value = try o.builder.string(s),
            } }, &o.builder);
        }

        if (owner_mod.patchable_function_entry > 0) {
            const count = owner_mod.patchable_function_entry;
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("patchable-function-entry"),
                .value = try o.builder.fmt("{d}", .{count}),
            } }, &o.builder);
        }

        // ARM and CSKY support `softfp` mode, so don't emit `use-soft-float` for them.
        if (target.abi.float() == .soft and !(target.cpu.arch.isArm() or target.cpu.arch == .csky)) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("use-soft-float"),
                .value = try o.builder.string("true"),
            } }, &o.builder);
        }

        // The frontend should eventually offer options to control these.
        if (target.cpu.arch.isAarch64() and (target.os.tag == .openbsd or target.abi.isAndroid())) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("branch-target-enforcement"),
                .value = try o.builder.string(""),
            } }, &o.builder);
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("sign-return-address"),
                .value = try o.builder.string("non-leaf"),
            } }, &o.builder);
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("sign-return-address-key"),
                .value = try o.builder.string("a_key"),
            } }, &o.builder);
        }
    }

    pub fn addCallingConventionFnAttributes(
        o: *Object,
        pt: Zcu.PerThread,
        llvm_function: Builder.Function.Index,
        attributes: *Builder.FunctionAttributes.Wip,
        opt_extern: ?struct {
            name: []const u8,
            lib_name: ?[]const u8 = null,
        },
        fn_info: FuncInfo,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        const target = zcu.getTarget();

        if (fn_info.cc == .async) {
            @panic("TODO: LLVM backend lower async function");
        }

        if (target.cpu.arch.isWasm()) if (opt_extern) |@"extern"| {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("wasm-import-name"),
                .value = try o.builder.string(@"extern".name),
            } }, &o.builder);
            if (@"extern".lib_name) |lib_name| {
                if (!std.mem.eql(u8, lib_name, "c")) try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string("wasm-import-module"),
                    .value = try o.builder.string(lib_name),
                } }, &o.builder);
            }
        };

        const cc_info = toLlvmCallConv(fn_info.cc, target).?;

        llvm_function.setCallConv(cc_info.llvm_cc, &o.builder);

        if (cc_info.align_stack) {
            try attributes.addFnAttr(.{ .string = .{ .kind = try o.builder.string("stackrealign"), .value = .empty } }, &o.builder);
        }

        if (cc_info.naked) {
            try attributes.addFnAttr(.naked, &o.builder);
        }

        switch (fn_info.cc) {
            inline .riscv64_interrupt,
            .riscv32_interrupt,
            .mips_interrupt,
            .mips64_interrupt,
            => |info| {
                try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string("interrupt"),
                    .value = try o.builder.string(@tagName(info.mode)),
                } }, &o.builder);
            },
            .arm_interrupt,
            => |info| {
                try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string("interrupt"),
                    .value = try o.builder.string(switch (info.type) {
                        .generic => "",
                        .irq => "IRQ",
                        .fiq => "FIQ",
                        .swi => "SWI",
                        .abort => "ABORT",
                        .undef => "UNDEF",
                    }),
                } }, &o.builder);
            },
            // these function attributes serve as a backup against any mistakes LLVM makes.
            // clang sets both the function's calling convention and the function attributes
            // in its backend, so future patches to the AVR backend could end up checking only one,
            // possibly breaking our support. it's safer to just emit both.
            .avr_interrupt, .avr_signal, .csky_interrupt => {
                try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string(switch (fn_info.cc) {
                        .avr_interrupt,
                        .csky_interrupt,
                        => "interrupt",
                        .avr_signal => "signal",
                        else => unreachable,
                    }),
                    .value = .empty,
                } }, &o.builder);
            },
            else => {},
        }

        if (fn_info.return_type == .noreturn_type) try attributes.addFnAttr(.noreturn, &o.builder);

        const ret_strat = try fnReturnStrat(o, fn_info.cc, .fromInterned(fn_info.return_type));
        var it = iterateParamTypes(o, fn_info.cc, fn_info.param_types, ret_strat);
        if (ret_strat == .sret) {
            try o.addSRetFnAttributes(
                attributes,
                try o.lowerType(.fromInterned(fn_info.return_type), .in_memory),
                Type.fromInterned(fn_info.return_type).abiAlignment(zcu).toLlvm(),
                .declaration,
            );
        } else if (ccAbiPromoteInt(fn_info.cc, zcu, Type.fromInterned(fn_info.return_type))) |s| switch (s) {
            .signed => try attributes.addRetAttr(.signext, &o.builder),
            .unsigned => try attributes.addRetAttr(.zeroext, &o.builder),
        };

        if (it.errorReturnTraceIndex()) |i| try attributes.addParamAttr(i, .nonnull, &o.builder);

        var remaining_inreg_int = cc_info.inreg_int_params;
        var remaining_inreg_float = cc_info.inreg_float_params;

        while (try it.next()) |lowering| switch (lowering) {
            .byval => {
                const param_index = it.zig_index - 1;
                const param_ty: Type = .fromInterned(fn_info.param_types[param_index]);
                if (!isByRef(param_ty, zcu)) {
                    try o.addByValParamAttrs(pt, attributes, param_ty, param_index, fn_info, it.llvm_index - 1);
                }

                if (remaining_inreg_int > 0 and
                    (param_ty.isPtrAtRuntime(zcu) or
                        (param_ty.isAbiInt(zcu) and param_ty.abiSize(zcu) <= Type.usize.abiSize(zcu))))
                {
                    try attributes.addParamAttr(it.llvm_index - 1, .inreg, &o.builder);
                    remaining_inreg_int -= 1;
                }

                if (remaining_inreg_float > 0 and
                    param_ty.zigTypeTag(zcu) == .float)
                {
                    try attributes.addParamAttr(it.llvm_index - 1, .inreg, &o.builder);
                    remaining_inreg_float -= 1;
                }
            },
            .byref => {
                const param_ty: Type = .fromInterned(fn_info.param_types[it.zig_index - 1]);
                try o.addByRefParamAttrs(attributes, it.llvm_index - 1, it.byval_attr, param_ty);
            },
            .byref_mut => try attributes.addParamAttr(it.llvm_index - 1, .noundef, &o.builder),
            .slice => {
                const param_ty: Type = .fromInterned(fn_info.param_types[it.zig_index - 1]);
                const ptr_info = param_ty.ptrInfo(zcu);
                const llvm_ptr_index = it.llvm_index - 2;
                if (std.math.cast(u5, it.zig_index - 1)) |i| {
                    if (@as(u1, @truncate(fn_info.noalias_bits >> i)) != 0) {
                        try attributes.addParamAttr(llvm_ptr_index, .@"noalias", &o.builder);
                    }
                }
                if (param_ty.zigTypeTag(zcu) != .optional and
                    !ptr_info.flags.is_allowzero and
                    ptr_info.flags.address_space == .generic)
                {
                    try attributes.addParamAttr(llvm_ptr_index, .nonnull, &o.builder);
                }
                if (ptr_info.flags.is_const) {
                    try attributes.addParamAttr(llvm_ptr_index, .readonly, &o.builder);
                }
                const elem_align: Builder.Alignment.Lazy = switch (ptr_info.flags.alignment) {
                    else => |a| .wrap(a.toLlvm()),
                    .none => try o.lazyAbiAlignment(pt, .fromInterned(ptr_info.child)),
                };
                try attributes.addParamAttr(llvm_ptr_index, .{ .@"align" = elem_align }, &o.builder);
            },
            // No attributes needed for these.
            .no_bits,
            .abi_sized_int,
            .multiple_llvm_types,
            .float_array,
            .i32_array,
            .i64_array,
            .i128_array,
            => continue,
        };
    }

    pub fn addSRetFnAttributes(
        o: *Object,
        attributes: *Builder.FunctionAttributes.Wip,
        ret_ty: Builder.Type,
        ret_align: Builder.Alignment,
        location: enum { declaration, callsite },
    ) Allocator.Error!void {
        try attributes.addParamAttr(0, .dead_on_unwind, &o.builder);
        switch (location) {
            .declaration => try attributes.addParamAttr(0, .@"noalias", &o.builder),
            .callsite => {},
        }
        try attributes.addParamAttr(0, .writeonly, &o.builder);
        try attributes.addParamAttr(0, .{ .captures = .none }, &o.builder);
        try attributes.addParamAttr(0, .{ .sret = ret_ty }, &o.builder);
        try attributes.addParamAttr(0, .{ .@"align" = .wrap(ret_align) }, &o.builder);
    }

    pub const TypeRepr = enum {
        /// The representation of the type when it is being manipulated as a value in a function.
        /// e.g. Zig `u90` -> LLVM `i90`
        as_value,
        /// The representation of the type when it is loaded from or stored to memory.
        /// e.g. Zig `u90` -> LLVM `i96`
        memory_access,
        /// The representation of the type when it is in memory.
        /// e.g. Zig `u90` -> LLVM `[12 x i8]`
        in_memory,
    };

    pub fn intType(o: *Object, bits: u16, repr: TypeRepr) Allocator.Error!Builder.Type {
        switch (repr) {
            .as_value => return o.builder.intType(bits),
            .memory_access, .in_memory => {},
        }
        const target = o.zcu.getTarget();
        const abi_size = std.zig.target.intByteSize(target, bits);
        const llvm_bit_width = @as(u20, 8) * abi_size;
        switch (repr) {
            .as_value => unreachable,
            .memory_access => {},
            .in_memory => {
                const zig_align = std.zig.target.intAlignment(target, bits);
                const llvm_align = o.builder.data_layout.getIntegerSpec(.{ .fixed = llvm_bit_width }).abi_align;
                if (zig_align < llvm_align.toByteUnits().?) return o.builder.arrayType(abi_size, .i8);
            },
        }
        return o.builder.intType(llvm_bit_width);
    }

    pub fn errorIntType(o: *Object, repr: TypeRepr) Allocator.Error!Builder.Type {
        return o.intType(o.zcu.errorSetBits(), repr);
    }

    pub const SoftF80Layout = struct {
        alignment: InternPool.Alignment,
        /// byte offset of u64 field
        mantissa_offset: u64,
        /// byte offset of u16 field
        exponent_offset: u64,
        llvm_fields_len: u32,

        pub const LlvmFieldTag = enum { mantissa, exponent, padding };
    };
    pub fn softF80Layout(o: *Object, opts: struct {
        llvm_field_tags_buf: []SoftF80Layout.LlvmFieldTag = &.{},
        llvm_field_types_buf: []Builder.Type = &.{},
    }) Allocator.Error!SoftF80Layout {
        const zcu = o.zcu;
        const target = zcu.getTarget();
        assert(std.zig.target.compilerRtFloatAbi(target, 80) == .soft);
        // Current compiler rt soft abi, which is not yet affected by endianness for simplicity:
        //
        //     typedef struct { uint64_t mantissa; uint16_t exponent; } f80;
        //
        var layout: SoftF80Layout = .{
            .alignment = Type.f80.abiAlignment(zcu),
            .mantissa_offset = undefined,
            .exponent_offset = undefined,
            .llvm_fields_len = 0,
        };
        var offset: u64 = 0;
        for ([2]SoftF80Layout.LlvmFieldTag{ .mantissa, .exponent }, [2]Type{ .u64, .u16 }) |field_tag, field_type| {
            const field_align = field_type.abiAlignment(zcu);
            assert(field_align.compareStrict(.lte, layout.alignment));
            const field_offset = field_align.forward(offset);
            switch (field_offset - offset) {
                0 => {},
                else => |padding| {
                    if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                        opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                    if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                        opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                    layout.llvm_fields_len += 1;
                },
            }
            switch (field_tag) {
                .mantissa => layout.mantissa_offset = field_offset,
                .exponent => layout.exponent_offset = field_offset,
                .padding => unreachable,
            }
            if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                opts.llvm_field_tags_buf[layout.llvm_fields_len] = field_tag;
            if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.lowerType(field_type, .in_memory);
            layout.llvm_fields_len += 1;
            offset = field_offset + field_type.abiSize(zcu);
        }
        const end = layout.alignment.forward(offset);
        assert(end == Type.f80.abiSize(zcu));
        switch (end - offset) {
            0 => {},
            else => |padding| {
                if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                    opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                    opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                layout.llvm_fields_len += 1;
            },
        }
        return layout;
    }

    pub const SoftF128Layout = struct {
        alignment: InternPool.Alignment,
        /// byte offset of u64 field
        lo_offset: u64,
        /// byte offset of u64 field
        hi_offset: u64,
        llvm_fields_len: u32,

        pub const LlvmFieldTag = enum { lo, hi, padding };
    };
    pub fn softF128Layout(o: *Object, opts: struct {
        llvm_field_tags_buf: []SoftF128Layout.LlvmFieldTag = &.{},
        llvm_field_types_buf: []Builder.Type = &.{},
    }) Allocator.Error!SoftF128Layout {
        const zcu = o.zcu;
        const target = zcu.getTarget();
        assert(std.zig.target.compilerRtFloatAbi(target, 128) == .soft);
        // Current compiler rt soft abi:
        //
        //     #if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        //     typedef struct { uint64_t hi, lo; } f128;
        //     #else
        //     typedef struct { uint64_t lo, hi; } f128;
        //     #endif
        //
        var layout: SoftF128Layout = .{
            .alignment = Type.f128.abiAlignment(zcu),
            .lo_offset = undefined,
            .hi_offset = undefined,
            .llvm_fields_len = 0,
        };
        var offset: u64 = 0;
        for (@as([2]SoftF128Layout.LlvmFieldTag, switch (target.cpu.arch.endian()) {
            .big => .{ .hi, .lo },
            .little => .{ .lo, .hi },
        }), [2]Type{ .u64, .u64 }) |field_tag, field_type| {
            const field_align = field_type.abiAlignment(zcu);
            assert(field_align.compareStrict(.lte, layout.alignment));
            const field_offset = field_align.forward(offset);
            switch (field_offset - offset) {
                0 => {},
                else => |padding| {
                    if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                        opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                    if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                        opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                    layout.llvm_fields_len += 1;
                },
            }
            switch (field_tag) {
                .lo => layout.lo_offset = field_offset,
                .hi => layout.hi_offset = field_offset,
                .padding => unreachable,
            }
            if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                opts.llvm_field_tags_buf[layout.llvm_fields_len] = field_tag;
            if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.lowerType(field_type, .in_memory);
            layout.llvm_fields_len += 1;
            offset = field_offset + field_type.abiSize(zcu);
        }
        const end = layout.alignment.forward(offset);
        assert(end == Type.f128.abiSize(zcu));
        switch (end - offset) {
            0 => {},
            else => |padding| {
                if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                    opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                    opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                layout.llvm_fields_len += 1;
            },
        }
        return layout;
    }

    pub fn structType(o: *Object, fields: []const Builder.Type) Allocator.Error!Builder.Type {
        const kind: Builder.Type.Structure.Kind = kind: {
            var offset: u64 = 0;
            var struct_align: Builder.Alignment = .fromByteUnits(1);
            for (fields) |field| {
                const field_align = field.alignment(.abi, &o.builder);
                if (!field_align.check(offset)) break :kind .@"bitpack";
                struct_align = struct_align.max(field_align);
                offset += field.allocSize(&o.builder).fixed;
            }
            break :kind if (struct_align.check(offset)) .normal else .@"bitpack";
        };
        return o.builder.structType(kind, fields);
    }

    pub fn lowerType(o: *Object, t: Type, repr: TypeRepr) Allocator.Error!Builder.Type {
        const zcu = o.zcu;
        const target = zcu.getTarget();
        const ip = &zcu.intern_pool;

        switch (repr) {
            .as_value => assert(!isByRef(t, zcu)), // by-ref types must only be manipulated in memory
            .memory_access, .in_memory => {},
        }

        return switch (t.toIntern()) {
            .u0_type => unreachable, // no runtime bits
            .u1_type, .bool_type => try o.intType(1, repr),
            .u8_type, .i8_type => try o.intType(8, repr),
            .u16_type, .i16_type => try o.intType(16, repr),
            .u29_type => try o.intType(29, repr),
            .u32_type, .i32_type => try o.intType(32, repr),
            .u64_type, .i64_type => try o.intType(64, repr),
            .u80_type => try o.intType(80, repr),
            .u128_type, .i128_type => try o.intType(128, repr),
            .usize_type, .isize_type => try o.intType(target.ptrBitWidth(), repr),
            .c_char_type => try o.intType(target.cTypeBitSize(.char).?, repr),
            .c_short_type => try o.intType(target.cTypeBitSize(.short).?, repr),
            .c_ushort_type => try o.intType(target.cTypeBitSize(.ushort).?, repr),
            .c_int_type => try o.intType(target.cTypeBitSize(.int).?, repr),
            .c_uint_type => try o.intType(target.cTypeBitSize(.uint).?, repr),
            .c_long_type => try o.intType(target.cTypeBitSize(.long).?, repr),
            .c_ulong_type => try o.intType(target.cTypeBitSize(.ulong).?, repr),
            .c_longlong_type => try o.intType(target.cTypeBitSize(.longlong).?, repr),
            .c_ulonglong_type => try o.intType(target.cTypeBitSize(.ulonglong).?, repr),
            .c_longdouble_type,
            .f16_type,
            .f32_type,
            .f64_type,
            .f80_type,
            .f128_type,
            => switch (t.floatBits(target)) {
                16 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .half,
                    .soft => .i16,
                },
                32 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .float,
                    .soft => .i32,
                },
                64 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .double,
                    .soft => .i64,
                },
                80 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .x86_fp80,
                    .soft => {
                        var llvm_field_types_buf: [5]Builder.Type = undefined;
                        const f80_layout = try o.softF80Layout(.{
                            .llvm_field_types_buf = &llvm_field_types_buf,
                        });
                        return o.builder.structType(
                            .normal,
                            llvm_field_types_buf[0..f80_layout.llvm_fields_len],
                        );
                    },
                },
                128 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .fp128,
                    .soft => {
                        var llvm_field_types_buf: [5]Builder.Type = undefined;
                        const f128_layout = try o.softF128Layout(.{
                            .llvm_field_types_buf = &llvm_field_types_buf,
                        });
                        return o.builder.structType(
                            .normal,
                            llvm_field_types_buf[0..f128_layout.llvm_fields_len],
                        );
                    },
                },
                else => unreachable,
            },
            .anyopaque_type => {
                // This is unreachable except when used as the type for an extern global.
                // For example: `@extern(*anyopaque, .{ .name = "foo"})` should produce
                // @foo = external global i8
                return .i8;
            },
            .anyerror_type => try o.errorIntType(repr),
            .void_type => unreachable, // no runtime bits
            .type_type => unreachable, // no runtime bits
            .comptime_int_type => unreachable, // no runtime bits
            .comptime_float_type => unreachable, // no runtime bits
            .noreturn_type => unreachable, // no runtime bits
            .null_type => unreachable, // no runtime bits
            .undefined_type => unreachable, // no runtime bits
            .enum_literal_type => unreachable, // no runtime bits
            .optional_noreturn_type => unreachable, // no runtime bits
            .empty_tuple_type => unreachable, // no runtime bits
            .anyframe_type => @panic("TODO implement lowerType for AnyFrame types"),
            .ptr_usize_type,
            .ptr_const_comptime_int_type,
            .manyptr_u8_type,
            .manyptr_const_u8_type,
            .manyptr_const_u8_sentinel_0_type,
            => .ptr,
            .slice_const_u8_type,
            .slice_const_u8_sentinel_0_type,
            => try o.builder.structType(.normal, &.{ .ptr, try o.lowerType(.usize, repr) }),
            .anyerror_void_error_union_type,
            .adhoc_inferred_error_set_type,
            => try o.errorIntType(repr),
            .generic_poison_type => unreachable,
            // values, not types
            .undef,
            .undef_bool,
            .undef_usize,
            .undef_u1,
            .zero,
            .zero_usize,
            .zero_u1,
            .zero_u8,
            .one,
            .one_usize,
            .one_u1,
            .one_u8,
            .four_u8,
            .negative_one,
            .void_value,
            .unreachable_value,
            .null_value,
            .bool_true,
            .bool_false,
            .empty_tuple,
            .none,
            => unreachable,
            else => switch (ip.indexToKey(t.toIntern())) {
                .int_type => |int_type| o.intType(int_type.bits, repr),
                .ptr_type => |ptr_type| type: {
                    const ptr_ty = try o.builder.ptrType(
                        toLlvmAddressSpace(ptr_type.flags.address_space, target),
                    );
                    break :type switch (ptr_type.flags.size) {
                        .one, .many, .c => ptr_ty,
                        .slice => try o.builder.structType(.normal, &.{
                            ptr_ty,
                            try o.lowerType(.usize, repr),
                        }),
                    };
                },
                .array_type => |array_type| o.builder.arrayType(
                    array_type.lenIncludingSentinel(),
                    try o.lowerType(.fromInterned(array_type.child), repr),
                ),
                .vector_type => |vector_type| if (isByRef(t, zcu)) {
                    const child_llvm_ty = try o.lowerType(.fromInterned(vector_type.child), repr);
                    return o.builder.arrayType(vector_type.len, child_llvm_ty);
                } else {
                    const child_llvm_ty = try o.lowerType(.fromInterned(vector_type.child), .as_value);
                    return o.builder.vectorType(.normal, vector_type.len, child_llvm_ty);
                },
                .opt_type => |child_ty| {
                    // Must stay in sync with `opt_payload` logic in `lowerPtr`.
                    switch (Type.fromInterned(child_ty).classify(zcu)) {
                        .no_possible_value, .fully_comptime => unreachable,
                        .one_possible_value => return .i8,
                        .runtime, .partially_comptime => {},
                    }

                    if (t.optionalReprIsPayload(zcu)) {
                        return o.lowerType(.fromInterned(child_ty), repr);
                    }

                    const payload_ty = try o.lowerType(.fromInterned(child_ty), repr);

                    comptime assert(optional_layout_version == 3);
                    var fields: [3]Builder.Type = .{ payload_ty, .i8, undefined };
                    var fields_len: usize = 2;
                    const offset = Type.fromInterned(child_ty).abiSize(zcu) + 1;
                    const abi_size = t.abiSize(zcu);
                    const padding_len = abi_size - offset;
                    if (padding_len > 0) {
                        fields[2] = try o.builder.arrayType(padding_len, .i8);
                        fields_len = 3;
                    }
                    return o.structType(fields[0..fields_len]);
                },
                .anyframe_type => @panic("TODO implement lowerType for AnyFrame types"),
                .error_union_type => |error_union_type| {
                    // Must stay in sync with `codegen.errUnionPayloadOffset`.
                    // See logic in `lowerPtr`.
                    const error_type = try o.errorIntType(repr);

                    switch (Type.fromInterned(error_union_type.payload_type).classify(zcu)) {
                        .fully_comptime => unreachable,
                        .no_possible_value, .one_possible_value => return error_type,
                        .runtime, .partially_comptime => {},
                    }

                    const payload_type = try o.lowerType(.fromInterned(error_union_type.payload_type), repr);

                    const payload_align = Type.fromInterned(error_union_type.payload_type).abiAlignment(zcu);
                    const error_align: InternPool.Alignment = .fromByteUnits(std.zig.target.intAlignment(target, zcu.errorSetBits()));

                    const payload_size = Type.fromInterned(error_union_type.payload_type).abiSize(zcu);
                    const error_size = std.zig.target.intByteSize(target, zcu.errorSetBits());

                    var fields: [3]Builder.Type = undefined;
                    var fields_len: usize = 2;
                    const padding_len = if (error_align.compare(.gt, payload_align)) pad: {
                        fields[0] = error_type;
                        fields[1] = payload_type;
                        const payload_end =
                            payload_align.forward(error_size) +
                            payload_size;
                        const abi_size = error_align.forward(payload_end);
                        break :pad abi_size - payload_end;
                    } else pad: {
                        fields[0] = payload_type;
                        fields[1] = error_type;
                        const error_end =
                            error_align.forward(payload_size) +
                            error_size;
                        const abi_size = payload_align.forward(error_end);
                        break :pad abi_size - error_end;
                    };
                    if (padding_len > 0) {
                        fields[2] = try o.builder.arrayType(padding_len, .i8);
                        fields_len = 3;
                    }
                    return o.structType(fields[0..fields_len]);
                },
                .simple_type => unreachable,
                .struct_type => {
                    const struct_type = ip.loadStructType(t.toIntern());

                    if (struct_type.layout == .@"bitpack") {
                        return o.lowerType(.fromInterned(struct_type.bitpack_backing_int_type), repr);
                    }

                    if (o.type_map.get(t.toIntern())) |value| return value;

                    // @SpirvType() can create opaque types which are zero-sized but cannot be ignored here.
                    assert(struct_type.size > 0 or target.cpu.arch.isSpirv());

                    var llvm_field_types: std.ArrayList(Builder.Type) = .empty;
                    defer llvm_field_types.deinit(o.gpa);
                    // Although we can estimate how much capacity to add, these cannot be
                    // relied upon because of the recursive calls to lowerType below.
                    try llvm_field_types.ensureUnusedCapacity(o.gpa, struct_type.field_types.len);

                    comptime assert(struct_layout_version == 2);
                    var offset: u64 = 0;
                    // When we encounter a zero-bit field, we place it here so we know to map it to the next non-zero-bit field (if any).
                    var it = struct_type.iterateRuntimeOrder(ip);
                    while (it.next()) |field_index| {
                        const field_ty = Type.fromInterned(struct_type.field_types.get(ip)[field_index]);

                        const prev_offset = offset;
                        offset = struct_type.field_offsets.get(ip)[field_index];

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );

                        if (!field_ty.hasRuntimeBits(zcu)) continue;

                        try llvm_field_types.append(o.gpa, try o.lowerType(field_ty, repr));

                        if (field_ty.isSpirvRuntimeArray(zcu)) {
                            assert(field_index == it.fields_len - 1);
                        } else {
                            offset += field_ty.abiSize(zcu);
                        }
                    }
                    {
                        const prev_offset = offset;
                        offset = struct_type.alignment.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );
                    }

                    const ty = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
                    try o.type_map.put(o.gpa, t.toIntern(), ty);

                    o.builder.namedTypeSetBody(
                        ty,
                        try o.structType(llvm_field_types.items),
                    );
                    return ty;
                },
                .tuple_type => |tuple_type| {
                    var llvm_field_types: std.ArrayList(Builder.Type) = .empty;
                    defer llvm_field_types.deinit(o.gpa);
                    // Although we can estimate how much capacity to add, these cannot be
                    // relied upon because of the recursive calls to lowerType below.
                    try llvm_field_types.ensureUnusedCapacity(o.gpa, tuple_type.types.len);

                    comptime assert(struct_layout_version == 2);
                    var offset: u64 = 0;
                    var big_align: InternPool.Alignment = .@"1";

                    for (
                        tuple_type.types.get(ip),
                        tuple_type.values.get(ip),
                    ) |field_ty, field_val| {
                        if (field_val != .none) continue;

                        const field_align = Type.fromInterned(field_ty).abiAlignment(zcu);
                        big_align = big_align.max(field_align);
                        const prev_offset = offset;
                        offset = field_align.forward(offset);

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );
                        if (!Type.fromInterned(field_ty).hasRuntimeBits(zcu)) {
                            continue;
                        }
                        try llvm_field_types.append(o.gpa, try o.lowerType(.fromInterned(field_ty), repr));

                        offset += Type.fromInterned(field_ty).abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = big_align.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );
                    }
                    assert(offset > 0);
                    return o.structType(llvm_field_types.items);
                },
                .union_type => {
                    const union_obj = ip.loadUnionType(t.toIntern());

                    if (union_obj.layout == .@"bitpack") {
                        return o.lowerType(.fromInterned(union_obj.bitpack_backing_int_type), repr);
                    }

                    const layout = Type.getUnionLayout(union_obj, zcu);

                    if (layout.payload_size == 0) {
                        return o.lowerType(.fromInterned(union_obj.enum_tag_type), repr);
                    }

                    if (o.type_map.get(t.toIntern())) |value| return value;

                    assert(union_obj.size > 0);

                    const aligned_field_ty = Type.fromInterned(union_obj.field_types.get(ip)[layout.most_aligned_field]);
                    const aligned_field_llvm_ty = try o.lowerType(aligned_field_ty, repr);

                    const payload_ty = ty: {
                        const padding_len = if (layout.tag_size == 0)
                            layout.abi_size - layout.most_aligned_field_size
                        else
                            layout.payload_size - layout.most_aligned_field_size;
                        if (padding_len == 0) {
                            break :ty aligned_field_llvm_ty;
                        }
                        break :ty try o.builder.structType(.@"bitpack", &.{
                            aligned_field_llvm_ty,
                            try o.builder.arrayType(padding_len, .i8),
                        });
                    };

                    if (layout.tag_size == 0) {
                        const ty = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
                        try o.type_map.put(o.gpa, t.toIntern(), ty);

                        o.builder.namedTypeSetBody(
                            ty,
                            try o.structType(&.{payload_ty}),
                        );
                        return ty;
                    }
                    const enum_tag_ty = try o.lowerType(.fromInterned(union_obj.enum_tag_type), repr);

                    // Put the tag before or after the payload depending on which one's
                    // alignment is greater.
                    var llvm_fields: [3]Builder.Type = undefined;
                    var llvm_fields_len: usize = 2;

                    if (layout.tag_align.compare(.gte, layout.payload_align)) {
                        llvm_fields = .{ enum_tag_ty, payload_ty, .none };
                    } else {
                        llvm_fields = .{ payload_ty, enum_tag_ty, .none };
                    }

                    // Insert padding to make the LLVM struct ABI size match the Zig union ABI size.
                    if (layout.padding != 0) {
                        llvm_fields[llvm_fields_len] = try o.builder.arrayType(layout.padding, .i8);
                        llvm_fields_len += 1;
                    }

                    const ty = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
                    try o.type_map.put(o.gpa, t.toIntern(), ty);

                    o.builder.namedTypeSetBody(
                        ty,
                        try o.structType(llvm_fields[0..llvm_fields_len]),
                    );
                    return ty;
                },
                .opaque_type => unreachable,
                .spirv_type => try o.lowerSpirvType(t),
                .enum_type => try o.intType(t.backingIntType(zcu).intInfo(zcu).bits, repr),
                .func_type => |func_type| {
                    assert(t.fnHasRuntimeBits(zcu));
                    return o.lowerFnType(.fromIntern(func_type, ip));
                },
                .error_set_type, .inferred_error_set_type => try o.errorIntType(repr),
                // values, not types
                .undef,
                .simple_value,
                .@"extern",
                .func,
                .int,
                .err,
                .error_union,
                .enum_literal,
                .enum_tag,
                .float,
                .ptr,
                .slice,
                .opt,
                .aggregate,
                .un,
                .@"bitpack",
                // memoization, not types
                .memoized_call,
                => unreachable,
            },
        };
    }

    fn lowerSpirvType(o: *Object, t: Type) Allocator.Error!Builder.Type {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const os_tag = zcu.comp.root_mod.resolved_target.result.os.tag;

        const spirv_ty = ip.loadSpirvType(t.toIntern());
        switch (spirv_ty.flags.tag) {
            .sampler => return o.builder.targetType(try o.builder.string("spirv.Sampler"), &.{}, &.{}),
            .image, .sampled_image => {
                const image_ty = if (spirv_ty.flags.tag == .image) spirv_ty else ip.loadSpirvType(spirv_ty.ty);
                const sampled_ty = sampled_ty: {
                    if (image_ty.ty == .void_type) break :sampled_ty .void;
                    break :sampled_ty try o.lowerType(.fromInterned(image_ty.ty), .in_memory);
                };
                const image_flags = image_ty.flags;
                const ints = [_]u32{
                    switch (image_flags.dim) {
                        .@"1d" => 0,
                        .@"2d" => 1,
                        .@"3d" => 2,
                        .cube => 3,
                    },
                    switch (image_flags.depth) {
                        .not_depth => 0,
                        .depth => 1,
                        .unknown => 2,
                    },
                    @intFromBool(image_flags.is_arrayed),
                    @intFromBool(image_flags.is_multisampled),
                    switch (image_flags.usage) {
                        .unknown => 0,
                        .sampled => 1,
                        .storage => 2,
                    },
                    switch (image_flags.format) {
                        .unknown => 0,
                        .rgba32f => 1,
                        .rgba16f => 2,
                        .r32f => 3,
                        .rgba8unorm => 4,
                        .rgba8snorm => 5,
                        .rgba32i => 21,
                        .rgba16i => 22,
                        .rgba8i => 23,
                        .r32i => 24,
                        .rgba32u => 30,
                        .rgba16u => 31,
                        .rgba8u => 32,
                        .r32u => 33,
                    },
                    switch (image_flags.access) {
                        .unknown => 0,
                        .read_only => 0,
                        .write_only => 1,
                        .read_write => 2,
                    },
                };
                const name = if (spirv_ty.flags.tag == .image) "spirv.Image" else "spirv.SampledImage";
                const ints_len: usize = if (os_tag == .opencl) 7 else 6;
                return o.builder.targetType(try o.builder.string(name), &.{sampled_ty}, ints[0..ints_len]);
            },
            .runtime_array => {
                const elem_ty = try o.lowerType(.fromInterned(spirv_ty.ty), .in_memory);
                return o.builder.arrayType(0, elem_ty);
            },
            // these don't have first-class LLVM support but can be constructed directly from their opcodes
            .acceleration_structure => return o.builder.targetType(try o.builder.string("spirv.Type"), &.{}, &.{ 5341, 0, 0 }),
            .ray_query => return o.builder.targetType(try o.builder.string("spirv.Type"), &.{}, &.{ 4472, 0, 0 }),
        }
    }

    pub const FuncInfo = struct {
        cc: std.lang.CallingConvention,
        noalias_bits: u32 = 0,
        param_types: []const InternPool.Index,
        return_type: InternPool.Index = .void_type,
        is_var_args: bool = false,

        pub fn fromIntern(fn_info: InternPool.Key.FuncType, ip: *InternPool) FuncInfo {
            return .{
                .cc = fn_info.cc,
                .noalias_bits = fn_info.noalias_bits,
                .param_types = fn_info.param_types.get(ip),
                .return_type = fn_info.return_type,
                .is_var_args = fn_info.is_var_args,
            };
        }
    };
    pub fn lowerFnType(o: *Object, fn_info: FuncInfo) Allocator.Error!Builder.Type {
        const zcu = o.zcu;
        const target = zcu.getTarget();

        const ret_strat = try fnReturnStrat(o, fn_info.cc, .fromInterned(fn_info.return_type));

        var llvm_params: std.ArrayList(Builder.Type) = .empty;
        defer llvm_params.deinit(o.gpa);

        var it = iterateParamTypes(o, fn_info.cc, fn_info.param_types, ret_strat);
        if (it.sretIndex() != null) try llvm_params.append(o.gpa, .ptr);
        if (it.errorReturnTraceIndex() != null) {
            // First parameter is a pointer to `std.lang.StackTrace`.
            const llvm_ptr_ty = try o.builder.ptrType(toLlvmAddressSpace(.generic, target));
            try llvm_params.append(o.gpa, llvm_ptr_ty);
        }

        while (try it.next()) |lowering| switch (lowering) {
            .no_bits => continue,
            .byval => {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                try llvm_params.append(o.gpa, try o.lowerType(param_ty, if (isByRef(param_ty, zcu)) .memory_access else .as_value));
            },
            .byref, .byref_mut => {
                try llvm_params.append(o.gpa, .ptr);
            },
            .abi_sized_int => {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                try llvm_params.append(o.gpa, try o.builder.intType(
                    @intCast(param_ty.abiSize(zcu) * 8),
                ));
            },
            .slice => {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                try llvm_params.appendSlice(o.gpa, &.{
                    try o.builder.ptrType(toLlvmAddressSpace(param_ty.ptrAddressSpace(zcu), target)),
                    try o.lowerType(.usize, .as_value),
                });
            },
            .multiple_llvm_types => {
                try llvm_params.appendSlice(o.gpa, it.types_buffer[0..it.types_len]);
            },
            .float_array => |count| {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                const float_ty = try o.lowerType(aarch64_c_abi.getFloatArrayType(param_ty, zcu).?, .memory_access);
                try llvm_params.append(o.gpa, try o.builder.arrayType(count, float_ty));
            },
            .i32_array, .i64_array, .i128_array => |arr_len| {
                try llvm_params.append(o.gpa, try o.builder.arrayType(arr_len, switch (lowering) {
                    .i32_array => .i32,
                    .i64_array => .i64,
                    .i128_array => .i128,
                    else => unreachable,
                }));
            },
        };

        const llvm_ret_ty: Builder.Type = switch (ret_strat) {
            .void, .sret => .void,
            .by_val => try o.lowerType(.fromInterned(fn_info.return_type), .as_value),
            .mem_cast => |llvm_ret_ty| llvm_ret_ty,
        };
        const llvm_fn_kind: Builder.Type.Function.Kind = switch (fn_info.is_var_args) {
            true => .vararg,
            false => .normal,
        };
        return o.builder.fnType(llvm_ret_ty, llvm_params.items, llvm_fn_kind);
    }

    pub fn lowerValue(o: *Object, arg_val: InternPool.Index, repr: TypeRepr) Allocator.Error!Builder.Constant {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const target = zcu.getTarget();

        const val: Value = .fromInterned(arg_val);
        const val_key = ip.indexToKey(val.toIntern());

        const ty: Type = .fromInterned(val_key.typeOf());
        ty.assertHasLayout(zcu);
        assert(ty.hasRuntimeBits(zcu));

        return switch (val_key) {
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

            .undef => return o.builder.undefConst(try o.lowerType(ty, repr)),
            .simple_value => |simple_value| switch (simple_value) {
                .void => unreachable, // non-runtime value
                .null => unreachable, // non-runtime value
                .@"unreachable" => unreachable, // non-runtime value

                .false => switch (repr) {
                    .as_value => .false,
                    .in_memory, .memory_access => try o.builder.intConst(.i8, 0),
                },
                .true => switch (repr) {
                    .as_value => .true,
                    .in_memory, .memory_access => try o.builder.intConst(.i8, 1),
                },
            },
            .enum_literal => unreachable, // non-runtime value
            .@"extern" => unreachable, // non-runtime value
            .func => unreachable, // non-runtime value
            .int => {
                var bigint_space: Value.BigIntSpace = undefined;
                const bigint = val.toBigInt(&bigint_space, zcu);
                const llvm_int_ty = try o.lowerType(ty, repr);
                if (llvm_int_ty.isInteger(&o.builder))
                    return o.builder.bigIntConst(llvm_int_ty, bigint);
                const buffer = try o.gpa.alloc(u8, llvm_int_ty.aggregateLen(&o.builder));
                defer o.gpa.free(buffer);
                bigint.writeTwosComplement(buffer, target.cpu.arch.endian());
                return o.builder.stringConst(try o.builder.string(buffer));
            },
            .err => |err| {
                const int = zcu.intern_pool.getErrorValueIfExists(err.name).?;
                return o.builder.intConst(try o.errorIntType(repr), int);
            },
            .error_union => |error_union| {
                const llvm_error_ty = try o.errorIntType(repr);
                const llvm_error_value = switch (error_union.val) {
                    .err_name => |name| try o.builder.intConst(
                        llvm_error_ty,
                        zcu.intern_pool.getErrorValueIfExists(name).?,
                    ),
                    .payload => try o.builder.intConst(llvm_error_ty, 0),
                };

                const payload_type = ty.errorUnionPayload(zcu);
                if (!payload_type.hasRuntimeBits(zcu)) {
                    // We use the error type directly as the type.
                    return llvm_error_value;
                }

                const payload_align = payload_type.abiAlignment(zcu);
                const error_align = Type.errorAbiAlignment(zcu);
                const llvm_payload_value = switch (error_union.val) {
                    .err_name => try o.builder.undefConst(try o.lowerType(payload_type, repr)),
                    .payload => |payload| try o.lowerValue(payload, repr),
                };

                var fields: [3]Builder.Type = undefined;
                var vals: [3]Builder.Constant = undefined;
                if (error_align.compare(.gt, payload_align)) {
                    vals[0] = llvm_error_value;
                    vals[1] = llvm_payload_value;
                } else {
                    vals[0] = llvm_payload_value;
                    vals[1] = llvm_error_value;
                }
                fields[0] = vals[0].typeOf(&o.builder);
                fields[1] = vals[1].typeOf(&o.builder);

                const llvm_ty = try o.lowerType(ty, repr);
                const llvm_ty_fields = llvm_ty.structFields(&o.builder);
                if (llvm_ty_fields.len > 2) {
                    assert(llvm_ty_fields.len == 3);
                    fields[2] = llvm_ty_fields[2];
                    vals[2] = try o.builder.undefConst(fields[2]);
                }
                return o.builder.structConst(
                    try o.structType(fields[0..llvm_ty_fields.len]),
                    vals[0..llvm_ty_fields.len],
                );
            },
            .enum_tag => |enum_tag| o.lowerValue(enum_tag.int, repr),
            .float => switch (ty.floatBits(target)) {
                else => unreachable,
                16 => try o.f16Const(val.toFloat(f16, zcu)),
                32 => try o.f32Const(val.toFloat(f32, zcu)),
                64 => try o.f64Const(val.toFloat(f64, zcu)),
                80 => try o.f80Const(val.toFloat(f80, zcu)),
                128 => try o.f128Const(val.toFloat(f128, zcu)),
            },
            .ptr => try o.lowerPtr(arg_val, 0),
            .slice => |slice| return o.builder.structConst(try o.lowerType(ty, repr), &.{
                try o.lowerValue(slice.ptr, repr),
                try o.lowerValue(slice.len, repr),
            }),
            .opt => |opt| {
                comptime assert(optional_layout_version == 3);
                const payload_ty = ty.optionalChild(zcu);

                const non_null_bit = try o.builder.intConst(.i8, @intFromBool(opt.val != .none));
                if (!payload_ty.hasRuntimeBits(zcu)) {
                    return non_null_bit;
                }
                const llvm_ty = try o.lowerType(ty, repr);
                if (ty.optionalReprIsPayload(zcu)) return switch (opt.val) {
                    .none => switch (llvm_ty.tag(&o.builder)) {
                        .integer => try o.builder.intConst(llvm_ty, 0),
                        .pointer => try o.builder.nullConst(llvm_ty),
                        .structure => try o.builder.zeroInitConst(llvm_ty),
                        else => unreachable,
                    },
                    else => |payload| try o.lowerValue(payload, repr),
                };
                assert(payload_ty.zigTypeTag(zcu) != .@"fn");

                var fields: [3]Builder.Type = undefined;
                var vals: [3]Builder.Constant = undefined;
                vals[0] = switch (opt.val) {
                    .none => try o.builder.undefConst(try o.lowerType(payload_ty, repr)),
                    else => |payload| try o.lowerValue(payload, repr),
                };
                vals[1] = non_null_bit;
                fields[0] = vals[0].typeOf(&o.builder);
                fields[1] = vals[1].typeOf(&o.builder);

                const llvm_ty_fields = llvm_ty.structFields(&o.builder);
                if (llvm_ty_fields.len > 2) {
                    assert(llvm_ty_fields.len == 3);
                    fields[2] = llvm_ty_fields[2];
                    vals[2] = try o.builder.undefConst(fields[2]);
                }
                return o.builder.structConst(
                    try o.structType(fields[0..llvm_ty_fields.len]),
                    vals[0..llvm_ty_fields.len],
                );
            },
            .@"bitpack" => |@"bitpack"| return o.lowerValue(@"bitpack".backing_int_val, repr),
            .aggregate => |aggregate| switch (ip.indexToKey(ty.toIntern())) {
                .array_type => |array_type| switch (aggregate.storage) {
                    .bytes => |bytes| try o.builder.stringConst(try o.builder.string(
                        bytes.toSlice(array_type.lenIncludingSentinel(), ip),
                    )),
                    .elems => |elems| {
                        const array_ty = try o.lowerType(ty, repr);
                        const elem_ty = array_ty.childType(&o.builder);
                        assert(elems.len == array_ty.aggregateLen(&o.builder));

                        const ExpectedContents = extern struct {
                            vals: [Builder.expected_fields_len]Builder.Constant,
                            fields: [Builder.expected_fields_len]Builder.Type,
                        };
                        var bfa_buf: ExpectedContents = undefined;
                        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                        const allocator = bfa.allocator();
                        const vals = try allocator.alloc(Builder.Constant, elems.len);
                        defer allocator.free(vals);
                        const fields = try allocator.alloc(Builder.Type, elems.len);
                        defer allocator.free(fields);

                        var need_unnamed = false;
                        for (vals, fields, elems) |*result_val, *result_field, elem| {
                            result_val.* = try o.lowerValue(elem, repr);
                            result_field.* = result_val.typeOf(&o.builder);
                            if (result_field.* != elem_ty) need_unnamed = true;
                        }
                        return if (need_unnamed) try o.builder.structConst(
                            try o.structType(fields),
                            vals,
                        ) else try o.builder.arrayConst(array_ty, vals);
                    },
                    .repeated_elem => |elem| {
                        const len: usize = @intCast(array_type.len);
                        const len_including_sentinel: usize = @intCast(array_type.lenIncludingSentinel());
                        const array_ty = try o.lowerType(ty, repr);
                        const elem_ty = array_ty.childType(&o.builder);

                        const ExpectedContents = extern struct {
                            vals: [Builder.expected_fields_len]Builder.Constant,
                            fields: [Builder.expected_fields_len]Builder.Type,
                        };
                        var bfa_buf: ExpectedContents = undefined;
                        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                        const allocator = bfa.allocator();
                        const vals = try allocator.alloc(Builder.Constant, len_including_sentinel);
                        defer allocator.free(vals);
                        const fields = try allocator.alloc(Builder.Type, len_including_sentinel);
                        defer allocator.free(fields);

                        var need_unnamed = false;
                        @memset(vals[0..len], try o.lowerValue(elem, repr));
                        @memset(fields[0..len], vals[0].typeOf(&o.builder));
                        if (fields[0] != elem_ty) need_unnamed = true;

                        if (array_type.sentinel != .none) {
                            vals[len] = try o.lowerValue(array_type.sentinel, repr);
                            fields[len] = vals[len].typeOf(&o.builder);
                            if (fields[len] != elem_ty) need_unnamed = true;
                        }

                        return if (need_unnamed) try o.builder.structConst(
                            try o.builder.structType(.@"bitpack", fields),
                            vals,
                        ) else try o.builder.arrayConst(array_ty, vals);
                    },
                },
                .vector_type => |vector_type| {
                    const vector_ty = try o.lowerType(ty, repr);
                    const ExpectedContents = [Builder.expected_fields_len]Builder.Constant;
                    var bfa_buf: ExpectedContents = undefined;
                    var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                    const allocator = bfa.allocator();
                    const is_by_ref = isByRef(ty, zcu);
                    switch (aggregate.storage) {
                        .bytes, .elems => {
                            const vals = try allocator.alloc(Builder.Constant, vector_type.len);
                            defer allocator.free(vals);

                            switch (aggregate.storage) {
                                .bytes => |bytes| for (vals, bytes.toSlice(vector_type.len, ip)) |*result_val, byte| {
                                    result_val.* = try o.builder.intConst(.i8, byte);
                                },
                                .elems => |elems| for (vals, elems) |*result_val, elem| {
                                    result_val.* = try o.lowerValue(elem, if (is_by_ref) repr else .as_value);
                                },
                                .repeated_elem => unreachable,
                            }
                            return if (is_by_ref)
                                o.builder.arrayConst(vector_ty, vals)
                            else
                                o.builder.vectorConst(vector_ty, vals);
                        },
                        .repeated_elem => |elem| if (is_by_ref) {
                            const vals = try allocator.alloc(Builder.Constant, vector_type.len);
                            defer allocator.free(vals);
                            @memset(vals, try o.lowerValue(elem, repr));
                            return o.builder.arrayConst(vector_ty, vals);
                        } else return o.builder.splatConst(vector_ty, try o.lowerValue(elem, .as_value)),
                    }
                },
                .tuple_type => |tuple| {
                    const struct_ty = try o.lowerType(ty, repr);
                    const llvm_len = struct_ty.aggregateLen(&o.builder);

                    const ExpectedContents = extern struct {
                        vals: [Builder.expected_fields_len]Builder.Constant,
                        fields: [Builder.expected_fields_len]Builder.Type,
                    };
                    var bfa_buf: ExpectedContents = undefined;
                    var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                    const allocator = bfa.allocator();
                    const vals = try allocator.alloc(Builder.Constant, llvm_len);
                    defer allocator.free(vals);
                    const fields = try allocator.alloc(Builder.Type, llvm_len);
                    defer allocator.free(fields);

                    comptime assert(struct_layout_version == 2);
                    var llvm_index: usize = 0;
                    var offset: u64 = 0;
                    var big_align: InternPool.Alignment = .@"1";
                    var need_unnamed = false;
                    for (
                        tuple.types.get(ip),
                        tuple.values.get(ip),
                        0..,
                    ) |field_ty, field_comptime_val, field_index| {
                        if (field_comptime_val != .none) continue;
                        if (!Type.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;

                        const field_align = Type.fromInterned(field_ty).abiAlignment(zcu);
                        big_align = big_align.max(field_align);
                        const prev_offset = offset;
                        offset = field_align.forward(offset);

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            // TODO make this and all other padding elsewhere in debug
                            // builds be 0xaa not undef.
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] == struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }

                        vals[llvm_index] = switch (aggregate.storage) {
                            .bytes => |bytes| try o.builder.intConst(.i8, bytes.at(field_index, ip)),
                            .elems => |elems| try o.lowerValue(elems[field_index], repr),
                            .repeated_elem => |elem| try o.lowerValue(elem, repr),
                        };
                        fields[llvm_index] = vals[llvm_index].typeOf(&o.builder);
                        if (fields[llvm_index] != struct_ty.structFields(&o.builder)[llvm_index])
                            need_unnamed = true;
                        llvm_index += 1;

                        offset += Type.fromInterned(field_ty).abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = big_align.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] == struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }
                    }
                    assert(llvm_index == llvm_len);

                    return o.builder.structConst(if (need_unnamed)
                        try o.structType(fields)
                    else
                        struct_ty, vals);
                },
                .struct_type => {
                    const struct_type = ip.loadStructType(ty.toIntern());
                    const struct_ty = try o.lowerType(ty, repr);
                    assert(struct_type.layout != .@"bitpack");
                    const llvm_len = struct_ty.aggregateLen(&o.builder);

                    const ExpectedContents = extern struct {
                        vals: [Builder.expected_fields_len]Builder.Constant,
                        fields: [Builder.expected_fields_len]Builder.Type,
                    };
                    var bfa_buf: ExpectedContents = undefined;
                    var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                    const allocator = bfa.allocator();
                    const vals = try allocator.alloc(Builder.Constant, llvm_len);
                    defer allocator.free(vals);
                    const fields = try allocator.alloc(Builder.Type, llvm_len);
                    defer allocator.free(fields);

                    comptime assert(struct_layout_version == 2);
                    var llvm_index: usize = 0;
                    var offset: u64 = 0;
                    var need_unnamed = false;
                    var field_it = struct_type.iterateRuntimeOrder(ip);
                    while (field_it.next()) |field_index| {
                        const field_ty = Type.fromInterned(struct_type.field_types.get(ip)[field_index]);
                        const prev_offset = offset;
                        offset = struct_type.field_offsets.get(ip)[field_index];

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            // TODO make this and all other padding elsewhere in debug
                            // builds be 0xaa not undef.
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] ==
                                struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }

                        if (!field_ty.hasRuntimeBits(zcu)) {
                            // This is a zero-bit field - we only needed it for the alignment.
                            continue;
                        }

                        vals[llvm_index] = switch (aggregate.storage) {
                            .bytes => |bytes| try o.builder.intConst(.i8, bytes.at(field_index, ip)),
                            .elems => |elems| try o.lowerValue(elems[field_index], repr),
                            .repeated_elem => |elem| try o.lowerValue(elem, repr),
                        };
                        fields[llvm_index] = vals[llvm_index].typeOf(&o.builder);
                        if (fields[llvm_index] != struct_ty.structFields(&o.builder)[llvm_index])
                            need_unnamed = true;
                        llvm_index += 1;

                        offset += field_ty.abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = struct_type.alignment.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] == struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }
                    }
                    assert(llvm_index == llvm_len);

                    return o.builder.structConst(if (need_unnamed)
                        try o.structType(fields)
                    else
                        struct_ty, vals);
                },
                else => unreachable,
            },
            .un => |un| {
                const union_ty = try o.lowerType(ty, repr);
                const layout = ty.unionGetLayout(zcu);
                if (layout.payload_size == 0) return o.lowerValue(un.tag, repr);

                const union_obj = zcu.typeToUnion(ty).?;
                const container_layout = union_obj.layout;
                assert(container_layout != .@"bitpack");

                var need_unnamed = false;
                const payload = if (un.tag != .none) p: {
                    const field_index = zcu.unionTagFieldIndex(union_obj, Value.fromInterned(un.tag)).?;
                    const field_ty = Type.fromInterned(union_obj.field_types.get(ip)[field_index]);
                    const field_size = field_ty.abiSize(zcu);
                    const padding_len = if (layout.tag_size == 0)
                        layout.abi_size - field_size
                    else
                        layout.payload_size - field_size;

                    // Sometimes we must make an unnamed struct because LLVM does
                    // not support bitcasting our payload struct to the true union payload type.
                    // Instead we use an unnamed struct and every reference to the global
                    // must pointer cast to the expected type before accessing the union.
                    need_unnamed = layout.most_aligned_field != field_index;

                    if (!field_ty.hasRuntimeBits(zcu)) {
                        break :p try o.builder.undefConst(try o.builder.arrayType(padding_len, .i8));
                    }
                    const payload = try o.lowerValue(un.val, repr);
                    const payload_ty = payload.typeOf(&o.builder);
                    if (payload_ty != union_ty.structFields(&o.builder)[
                        @intFromBool(layout.tag_size > 0 and layout.tag_align.compare(.gte, layout.payload_align))
                    ]) need_unnamed = true;
                    if (padding_len == 0) break :p payload;
                    const padding_ty = try o.builder.arrayType(padding_len, .i8);
                    break :p try o.builder.structConst(
                        try o.builder.structType(.@"bitpack", &.{ payload_ty, padding_ty }),
                        &.{ payload, try o.builder.undefConst(padding_ty) },
                    );
                } else p: {
                    assert(layout.tag_size == 0);
                    const union_val = try o.lowerValue(un.val, repr);
                    need_unnamed = true;
                    break :p union_val;
                };

                const payload_ty = payload.typeOf(&o.builder);
                if (layout.tag_size == 0) return o.builder.structConst(if (need_unnamed)
                    try o.structType(&.{payload_ty})
                else
                    union_ty, &.{payload});
                const tag = try o.lowerValue(un.tag, repr);
                const tag_ty = tag.typeOf(&o.builder);
                var fields: [3]Builder.Type = undefined;
                var vals: [3]Builder.Constant = undefined;
                var len: usize = 2;
                if (layout.tag_align.compare(.gte, layout.payload_align)) {
                    fields = .{ tag_ty, payload_ty, undefined };
                    vals = .{ tag, payload, undefined };
                } else {
                    fields = .{ payload_ty, tag_ty, undefined };
                    vals = .{ payload, tag, undefined };
                }
                if (layout.padding != 0) {
                    fields[2] = try o.builder.arrayType(layout.padding, .i8);
                    vals[2] = try o.builder.undefConst(fields[2]);
                    len = 3;
                }
                return o.builder.structConst(if (need_unnamed)
                    try o.structType(fields[0..len])
                else
                    union_ty, vals[0..len]);
            },
            .memoized_call => unreachable,
        };
    }

    pub fn f16Const(o: *Object, val: f16) Allocator.Error!Builder.Constant {
        return switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 16)) {
            .hard => o.builder.halfConst(val),
            .soft => o.builder.intConst(.i16, @as(u16, @bitCast(val))),
        };
    }

    pub fn f32Const(o: *Object, val: f32) Allocator.Error!Builder.Constant {
        return switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 32)) {
            .hard => o.builder.floatConst(val),
            .soft => o.builder.intConst(.i32, @as(u32, @bitCast(val))),
        };
    }

    pub fn f64Const(o: *Object, val: f64) Allocator.Error!Builder.Constant {
        return switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 64)) {
            .hard => o.builder.doubleConst(val),
            .soft => o.builder.intConst(.i64, @as(u64, @bitCast(val))),
        };
    }

    pub fn f80Const(o: *Object, val: f80) Allocator.Error!Builder.Constant {
        switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 80)) {
            .hard => return o.builder.x86_fp80Const(val),
            .soft => {},
        }
        var llvm_field_tags_buf: [5]SoftF80Layout.LlvmFieldTag = undefined;
        var llvm_field_types_buf: [5]Builder.Type = undefined;
        const f80_layout = try o.softF80Layout(.{
            .llvm_field_tags_buf = &llvm_field_tags_buf,
            .llvm_field_types_buf = &llvm_field_types_buf,
        });
        const llvm_field_types = llvm_field_types_buf[0..f80_layout.llvm_fields_len];
        const f80_llvm_ty = try o.builder.structType(.normal, llvm_field_types);
        const f80_repr: bitpack struct { mantissa: u64, exponent: u16 } = @bitCast(val);
        var llvm_field_vals_buf: [5]Builder.Constant = undefined;
        const llvm_field_vals = llvm_field_vals_buf[0..f80_layout.llvm_fields_len];
        for (
            llvm_field_vals,
            llvm_field_tags_buf[0..f80_layout.llvm_fields_len],
            llvm_field_types,
        ) |*llvm_field_val, llvm_field_tag, llvm_field_type|
            llvm_field_val.* = switch (llvm_field_tag) {
                .mantissa => try o.builder.intConst(llvm_field_type, f80_repr.mantissa),
                .exponent => try o.builder.intConst(llvm_field_type, f80_repr.exponent),
                .padding => try o.builder.undefConst(llvm_field_type),
            };
        return o.builder.structConst(f80_llvm_ty, llvm_field_vals);
    }

    pub fn f128Const(o: *Object, val: f128) Allocator.Error!Builder.Constant {
        switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 128)) {
            .hard => return o.builder.fp128Const(val),
            .soft => {},
        }
        var llvm_field_tags_buf: [5]SoftF128Layout.LlvmFieldTag = undefined;
        var llvm_field_types_buf: [5]Builder.Type = undefined;
        const f128_layout = try o.softF128Layout(.{
            .llvm_field_tags_buf = &llvm_field_tags_buf,
            .llvm_field_types_buf = &llvm_field_types_buf,
        });
        const llvm_field_types = llvm_field_types_buf[0..f128_layout.llvm_fields_len];
        const f128_llvm_ty = try o.builder.structType(.normal, llvm_field_types);
        const f128_repr: bitpack struct { lo: u64, hi: u64 } = @bitCast(val);
        var llvm_field_vals_buf: [5]Builder.Constant = undefined;
        const llvm_field_vals = llvm_field_vals_buf[0..f128_layout.llvm_fields_len];
        for (
            llvm_field_vals,
            llvm_field_tags_buf[0..f128_layout.llvm_fields_len],
            llvm_field_types,
        ) |*llvm_field_val, llvm_field_tag, llvm_field_type|
            llvm_field_val.* = switch (llvm_field_tag) {
                .lo => try o.builder.intConst(llvm_field_type, f128_repr.lo),
                .hi => try o.builder.intConst(llvm_field_type, f128_repr.hi),
                .padding => try o.builder.undefConst(llvm_field_type),
            };
        return o.builder.structConst(f128_llvm_ty, llvm_field_vals);
    }

    pub fn lowerConstRef(
        o: *Object,
        constant: Builder.Constant,
        @"align": Builder.Alignment,
    ) Allocator.Error!Builder.Constant {
        assert(@"align" != .default);
        const zcu = o.zcu;
        const gpa = zcu.comp.gpa;
        const gop = try o.const_map.getOrPut(gpa, constant);
        if (gop.found_existing) {
            // Keep the greater of the two alignments.
            const llvm_variable = gop.value_ptr.*;
            const llvm_old_align = llvm_variable.getAlignment(&o.builder);
            const llvm_new_align = llvm_old_align.max(@"align");
            llvm_variable.setAlignment(llvm_new_align, &o.builder);
            return llvm_variable.ptrConst(&o.builder).global.toConst();
        }
        errdefer assert(o.const_map.remove(constant));

        const llvm_ty = constant.typeOf(&o.builder);
        const llvm_addrspace = toLlvmAddressSpace(.generic, zcu.getTarget());
        const llvm_variable = try o.builder.addVariable(.empty, llvm_ty, llvm_addrspace);
        gop.value_ptr.* = llvm_variable;
        try llvm_variable.setInitializer(constant, &o.builder);
        llvm_variable.setMutability(.constant, &o.builder);
        llvm_variable.setAlignment(@"align", &o.builder);
        const llvm_global = llvm_variable.ptrConst(&o.builder).global;
        llvm_global.setLinkage(.private, &o.builder);
        llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);
        return llvm_global.toConst();
    }

    fn lowerPtr(
        o: *Object,
        ptr_val: InternPool.Index,
        prev_offset: u64,
    ) Allocator.Error!Builder.Constant {
        const zcu = o.zcu;
        const ptr = zcu.intern_pool.indexToKey(ptr_val).ptr;
        const offset: u64 = prev_offset + ptr.byte_offset;
        return switch (ptr.base_addr) {
            .nav => |nav| {
                const base_ptr = try o.lowerNavRef(nav);
                return o.builder.gepConst(.inbounds, .i8, base_ptr, null, &.{
                    try o.builder.intConst(.i64, offset),
                });
            },
            .uav => |uav| {
                const orig_ptr_ty: Type = .fromInterned(uav.orig_ty);
                const base_ptr = try o.lowerUavRef(
                    uav.val,
                    orig_ptr_ty.ptrAlignment(zcu).toLlvm(),
                    orig_ptr_ty.ptrAddressSpace(zcu),
                );
                return o.builder.gepConst(.inbounds, .i8, base_ptr, null, &.{
                    try o.builder.intConst(.i64, offset),
                });
            },
            .int => try o.builder.castConst(
                .inttoptr,
                try o.builder.intConst(try o.lowerType(.usize, .as_value), offset),
                try o.lowerType(.fromInterned(ptr.ty), .as_value),
            ),
            .eu_payload => |eu_ptr| try o.lowerPtr(
                eu_ptr,
                offset + codegen.errUnionPayloadOffset(
                    Value.fromInterned(eu_ptr).typeOf(zcu).childType(zcu),
                    zcu,
                ),
            ),
            .opt_payload => |opt_ptr| try o.lowerPtr(opt_ptr, offset),
            .field => |field| {
                const agg_ty = Value.fromInterned(field.base).typeOf(zcu).childType(zcu);
                const field_off: u64 = switch (agg_ty.zigTypeTag(zcu)) {
                    .pointer => off: {
                        assert(agg_ty.isSlice(zcu));
                        break :off switch (field.index) {
                            Value.slice_ptr_index => 0,
                            Value.slice_len_index => @divExact(zcu.getTarget().ptrBitWidth(), 8),
                            else => unreachable,
                        };
                    },
                    .@"struct", .@"union" => switch (agg_ty.containerLayout(zcu)) {
                        .auto => agg_ty.structFieldOffset(@intCast(field.index), zcu),
                        .@"extern", .@"bitpack" => unreachable,
                    },
                    else => unreachable,
                };
                return o.lowerPtr(field.base, offset + field_off);
            },
            .arr_elem => |arr_elem| {
                const base_ptr_ty = Value.fromInterned(arr_elem.base).typeOf(zcu);
                assert(base_ptr_ty.ptrSize(zcu) == .many);
                const elem_size = base_ptr_ty.childType(zcu).abiSize(zcu);
                return o.lowerPtr(arr_elem.base, offset + elem_size * arr_elem.index);
            },
            .comptime_field => unreachable,
            .comptime_alloc => unreachable,
        };
    }

    pub fn lowerPtrToVoid(
        o: *Object,
        /// Must not be `.default`.
        @"align": Builder.Alignment,
        @"addrspace": std.lang.AddressSpace,
    ) Allocator.Error!Builder.Constant {
        const addr: u64 = @"align".toByteUnits().?;
        const llvm_usize = try o.lowerType(.usize, .as_value);
        const llvm_addr = try o.builder.intConst(llvm_usize, addr);
        const llvm_ptr_ty = try o.builder.ptrType(toLlvmAddressSpace(@"addrspace", o.zcu.getTarget()));
        return o.builder.castConst(.inttoptr, llvm_addr, llvm_ptr_ty);
    }

    pub fn lowerUavRef(
        o: *Object,
        uav_val: InternPool.Index,
        /// Must not be `.default`.
        @"align": Builder.Alignment,
        @"addrspace": std.lang.AddressSpace,
    ) Allocator.Error!Builder.Constant {
        assert(@"align" != .default);

        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const gpa = zcu.comp.gpa;

        const uav_ty: Type = .fromInterned(ip.typeOf(uav_val));

        switch (ip.indexToKey(uav_val)) {
            .func => unreachable, // should be using a Nav ref
            .@"extern" => unreachable, // should be using a Nav ref
            else => {},
        }

        if (!uav_ty.hasRuntimeBits(zcu)) {
            return o.lowerPtrToVoid(@"align", @"addrspace");
        }

        const llvm_addrspace = toLlvmAddressSpace(@"addrspace", zcu.getTarget());

        const gop = try o.uav_map.getOrPut(gpa, .{ .val = uav_val, .@"addrspace" = @"addrspace" });
        if (gop.found_existing) {
            // Keep the greater of the two alignments.
            const llvm_variable = gop.value_ptr.*;
            const llvm_old_align = llvm_variable.getAlignment(&o.builder);
            const llvm_new_align = llvm_old_align.max(@"align");
            llvm_variable.setAlignment(llvm_new_align, &o.builder);
            return llvm_variable.ptrConst(&o.builder).global.toConst();
        }
        errdefer assert(o.uav_map.remove(.{ .val = uav_val, .@"addrspace" = @"addrspace" }));

        const llvm_name = try o.builder.strtabStringFmt("__anon_{d}", .{@backingInt(uav_val)});
        const llvm_variable = try o.builder.addVariable(llvm_name, .void, llvm_addrspace);
        gop.value_ptr.* = llvm_variable;
        try llvm_variable.setInitializer(try o.lowerValue(uav_val, .in_memory), &o.builder);
        llvm_variable.setMutability(.constant, &o.builder);
        llvm_variable.setAlignment(@"align", &o.builder);
        const llvm_global = llvm_variable.ptrConst(&o.builder).global;
        llvm_global.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);
        return llvm_global.toConst();
    }

    pub fn lowerNavRef(o: *Object, nav_id: InternPool.Nav.Index) Allocator.Error!Builder.Constant {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const gpa = zcu.comp.gpa;
        const target = &zcu.comp.root_mod.resolved_target.result;

        const nav = ip.getNav(nav_id);
        const nav_ty: Type = .fromInterned(nav.resolved.?.type);
        if (!nav_ty.isRuntimeFnOrHasRuntimeBits(zcu) and nav.getExtern(ip) == null) {
            const nav_align = switch (nav.resolved.?.@"align") {
                .none => nav_ty.abiAlignment(zcu),
                else => |a| a,
            };
            return o.lowerPtrToVoid(nav_align.toLlvm(), nav.resolved.?.@"addrspace");
        }

        // Workaround for SPIR-V not supporting references to global constants.
        if (target.cpu.arch.isSpirv() and nav.resolved.?.@"const" and nav.getExtern(ip) == null and
            nav_ty.zigTypeTag(zcu) != .@"fn" and nav.resolved.?.value != .none)
        {
            const nav_align = switch (nav.resolved.?.@"align") {
                .none => nav_ty.abiAlignment(zcu),
                else => |a| a,
            };
            return o.lowerUavRef(nav.resolved.?.value, nav_align.toLlvm(), nav.resolved.?.@"addrspace");
        }

        const gop = try o.nav_map.getOrPut(gpa, nav_id);
        if (!gop.found_existing) {
            errdefer assert(o.nav_map.remove(nav_id));
            // The NAV hasn't been lowered yet, so generate a placeholder global whose details will
            // be filled in later.
            const llvm_name = try o.builder.strtabString(nav.fqn.toSlice(ip));
            gop.value_ptr.* = try o.builder.addGlobal(llvm_name, .{
                .type = .void, // placeholder; populated by `updateNav`/`updateFunc`
                .kind = .{ .alias = .none }, // placeholder; populated by `updateNav`/`updateFunc`
            });
        }
        const llvm_global = gop.value_ptr.*;

        // We need to make sure the global's address space is up to date, because that affects the
        // type of a pointer to this global. But everything else about the global will be populated
        // by `updateNav` or `updateFunc`.
        llvm_global.ptr(&o.builder).addr_space = toLlvmAddressSpace(nav.resolved.?.@"addrspace", target);
        return llvm_global.toConst();
    }

    pub fn addByValParamAttrs(
        o: *Object,
        pt: Zcu.PerThread,
        attributes: *Builder.FunctionAttributes.Wip,
        param_ty: Type,
        param_index: u32,
        fn_info: FuncInfo,
        llvm_arg_i: u32,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        if (param_ty.isPtrAtRuntime(zcu)) {
            const ptr_info = param_ty.ptrInfo(zcu);
            if (std.math.cast(u5, param_index)) |i| {
                if (@as(u1, @truncate(fn_info.noalias_bits >> i)) != 0) {
                    try attributes.addParamAttr(llvm_arg_i, .@"noalias", &o.builder);
                }
            }
            if (!param_ty.isPtrLikeOptional(zcu) and
                !ptr_info.flags.is_allowzero and
                ptr_info.flags.address_space == .generic)
            {
                try attributes.addParamAttr(llvm_arg_i, .nonnull, &o.builder);
            }
            switch (fn_info.cc) {
                else => {},
                .x86_64_interrupt,
                .x86_interrupt,
                => {
                    const child_type = try o.lowerType(.fromInterned(ptr_info.child), .in_memory);
                    try attributes.addParamAttr(llvm_arg_i, .{ .byval = child_type }, &o.builder);
                },
            }
            if (ptr_info.flags.is_const) {
                try attributes.addParamAttr(llvm_arg_i, .readonly, &o.builder);
            }
            const elem_align: Builder.Alignment.Lazy = switch (ptr_info.flags.alignment) {
                else => |a| .wrap(a.toLlvm()),
                .none => try o.lazyAbiAlignment(pt, .fromInterned(ptr_info.child)),
            };
            try attributes.addParamAttr(llvm_arg_i, .{ .@"align" = elem_align }, &o.builder);
        } else if (ccAbiPromoteInt(fn_info.cc, zcu, param_ty)) |s| switch (s) {
            .signed => try attributes.addParamAttr(llvm_arg_i, .signext, &o.builder),
            .unsigned => try attributes.addParamAttr(llvm_arg_i, .zeroext, &o.builder),
        };
    }

    pub const Byval = struct { alignment: InternPool.Alignment = .none };
    pub fn addByRefParamAttrs(
        o: *Object,
        attributes: *Builder.FunctionAttributes.Wip,
        llvm_arg_i: u32,
        maybe_byval: ?Byval,
        param_ty: Type,
    ) Allocator.Error!void {
        const llvm_param_ty = try o.lowerType(param_ty, .in_memory);
        try attributes.addParamAttr(llvm_arg_i, .readonly, &o.builder);
        try attributes.addParamAttr(llvm_arg_i, .nonnull, &o.builder);
        try attributes.addParamAttr(llvm_arg_i, .noundef, &o.builder);
        const alignment = if (maybe_byval) |byval| alignment: {
            try attributes.addParamAttr(llvm_arg_i, .{ .byval = llvm_param_ty }, &o.builder);
            break :alignment byval.alignment;
        } else .none;
        try attributes.addParamAttr(llvm_arg_i, .{ .@"align" = .wrap(switch (alignment) {
            .none => param_ty.abiAlignment(o.zcu),
            else => alignment,
        }.toLlvm()) }, &o.builder);
    }

    pub fn getErrorNameTable(o: *Object) Allocator.Error!Builder.Variable.Index {
        if (o.error_name_table != .none) return o.error_name_table;

        const name = try o.builder.strtabString("__zig_error_name_table");
        // TODO: Address space
        const llvm_variable = try o.builder.addVariable(name, .ptr, .default);
        llvm_variable.setMutability(.constant, &o.builder);
        llvm_variable.setAlignment(
            Type.slice_const_u8_sentinel_0.abiAlignment(o.zcu).toLlvm(),
            &o.builder,
        );
        const llvm_global = llvm_variable.ptrConst(&o.builder).global;
        llvm_global.setLinkage(.private, &o.builder);
        llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);

        o.error_name_table = llvm_variable;
        return llvm_variable;
    }

    pub fn getErrorsLen(o: *Object) Allocator.Error!Builder.Variable.Index {
        const builder = &o.builder;
        if (o.errors_len_variable == .none) {
            const llvm_err_int_ty = try o.errorIntType(.in_memory);
            const name = try builder.strtabString("__zig_errors_len");
            const llvm_variable = try builder.addVariable(name, llvm_err_int_ty, .default);
            llvm_variable.setMutability(.constant, builder);
            llvm_variable.setAlignment(Type.errorAbiAlignment(o.zcu).toLlvm(), builder);
            const llvm_global = llvm_variable.ptrConst(&o.builder).global;
            llvm_global.setLinkage(.private, builder);
            llvm_global.setUnnamedAddr(.unnamed_addr, builder);
            o.errors_len_variable = llvm_variable;
        }
        return o.errors_len_variable;
    }

    pub fn getEnumTagNameFunction(o: *Object, enum_ty: Type) Allocator.Error!Builder.Function.Index {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const gop = try o.enum_tag_name_map.getOrPut(o.gpa, enum_ty.toIntern());
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer assert(o.enum_tag_name_map.remove(enum_ty.toIntern()));
        const llvm_function = try o.builder.addFunction(
            // Dummy function type; `updateEnumTagNameFunction` will replace it with the correct type.
            // TODO: change the builder API so we don't need to do this.
            try o.builder.fnType(.void, &.{}, .normal),
            try o.builder.strtabStringFmt("__zig_tag_name_{f}", .{enum_ty.containerTypeName(ip).fqn.fmt(ip)}),
            toLlvmAddressSpace(.generic, zcu.getTarget()),
        );
        gop.value_ptr.* = llvm_function;
        try o.updateEnumTagNameFunction(enum_ty, llvm_function);
        return llvm_function;
    }
    fn updateEnumTagNameFunction(
        o: *Object,
        enum_ty: Type,
        llvm_function: Builder.Function.Index,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const loaded_enum = ip.loadEnumType(enum_ty.toIntern());

        const llvm_usize_ty = try o.lowerType(.usize, .as_value);
        const llvm_ret_ty = try o.lowerType(.slice_const_u8_sentinel_0, .as_value);
        const llvm_int_ty = try o.lowerType(.fromInterned(loaded_enum.int_tag_type), .as_value);

        llvm_function.ptrConst(&o.builder).global.ptr(&o.builder).type =
            try o.builder.fnType(llvm_ret_ty, &.{llvm_int_ty}, .normal);

        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);
        try o.addCommonFnAttributes(&attributes, zcu.root_mod, zcu.root_mod.omit_frame_pointer);

        llvm_function.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        llvm_function.setCallConv(.fastcc, &o.builder);
        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);

        var wip = try Builder.WipFunction.init(&o.builder, .{
            .function = llvm_function,
            .strip = true,
        });
        defer wip.deinit();
        wip.cursor = .{ .block = try wip.block(0, "Entry") };

        const bad_value_block = try wip.block(1, "BadValue");
        const tag_int_value = wip.arg(0);
        var wip_switch = try wip.@"switch"(
            tag_int_value,
            bad_value_block,
            @intCast(loaded_enum.field_names.len),
            .none,
        );
        defer wip_switch.finish(&wip);

        for (0..loaded_enum.field_names.len) |field_index| {
            const name = try o.builder.stringNull(loaded_enum.field_names.get(ip)[field_index].toSlice(ip));
            const name_init = try o.builder.stringConst(name);
            const name_llvm_variable = try o.builder.addVariable(.empty, name_init.typeOf(&o.builder), .default);
            try name_llvm_variable.setInitializer(name_init, &o.builder);
            name_llvm_variable.setMutability(.constant, &o.builder);
            name_llvm_variable.setAlignment(comptime .fromByteUnits(1), &o.builder);
            const name_llvm_global = name_llvm_variable.ptrConst(&o.builder).global;
            name_llvm_global.setLinkage(.private, &o.builder);
            name_llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);

            const name_val = try o.builder.structValue(llvm_ret_ty, &.{
                name_llvm_global.toConst(),
                try o.builder.intConst(llvm_usize_ty, name.slice(&o.builder).?.len - 1),
            });

            const return_block = try wip.block(1, "Name");
            const llvm_tag_val = switch (loaded_enum.field_values.getOrNone(ip, field_index)) {
                .none => try o.builder.intConst(llvm_int_ty, field_index), // auto-numbered
                else => |tag_val_ip| try o.lowerValue(tag_val_ip, .as_value),
            };
            try wip_switch.addCase(llvm_tag_val, return_block, &wip);

            wip.cursor = .{ .block = return_block };
            _ = try wip.ret(name_val);
        }

        wip.cursor = .{ .block = bad_value_block };
        _ = try wip.@"unreachable"();

        try wip.finish();
    }

    pub fn lazyAbiAlignment(o: *Object, pt: Zcu.PerThread, ty: Type) Allocator.Error!Builder.Alignment.Lazy {
        const index = o.type_pool.get(pt, .{ .llvm = o }, ty.toIntern()) catch |err| return @errorCast(err);
        return o.lazy_abi_aligns.items[@backingInt(index)];
    }

    pub fn getIsNamedEnumValueFunction(o: *Object, enum_ty: Type) Allocator.Error!Builder.Function.Index {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const gop = try o.named_enum_map.getOrPut(o.gpa, enum_ty.toIntern());
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer assert(o.named_enum_map.remove(enum_ty.toIntern()));
        const llvm_function = try o.builder.addFunction(
            // Dummy function type; `updateIsNamedEnumValue` will replace it with the correct type.
            // TODO: change the builder API so we don't need to do this.
            try o.builder.fnType(.void, &.{}, .normal),
            try o.builder.strtabStringFmt("__zig_is_named_enum_value_{f}", .{enum_ty.containerTypeName(ip).fqn.fmt(ip)}),
            toLlvmAddressSpace(.generic, zcu.getTarget()),
        );
        gop.value_ptr.* = llvm_function;
        try o.updateIsNamedEnumValueFunction(enum_ty, llvm_function);
        return llvm_function;
    }
    fn updateIsNamedEnumValueFunction(
        o: *Object,
        enum_ty: Type,
        llvm_function: Builder.Function.Index,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const loaded_enum = ip.loadEnumType(enum_ty.toIntern());

        const llvm_int_ty = try o.lowerType(.fromInterned(loaded_enum.int_tag_type), .as_value);
        llvm_function.ptrConst(&o.builder).global.ptr(&o.builder).type =
            try o.builder.fnType(.i1, &.{llvm_int_ty}, .normal);

        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);
        try o.addCommonFnAttributes(&attributes, zcu.root_mod, zcu.root_mod.omit_frame_pointer);

        llvm_function.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        llvm_function.setCallConv(.fastcc, &o.builder);
        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);

        var wip: Builder.WipFunction = try .init(&o.builder, .{
            .function = llvm_function,
            .strip = true,
        });
        defer wip.deinit();
        wip.cursor = .{ .block = try wip.block(0, "Entry") };

        const named_block = try wip.block(@intCast(loaded_enum.field_names.len), "Named");
        const unnamed_block = try wip.block(1, "Unnamed");
        const tag_int_value = wip.arg(0);
        var wip_switch = try wip.@"switch"(tag_int_value, unnamed_block, @intCast(loaded_enum.field_names.len), .none);
        defer wip_switch.finish(&wip);

        if (loaded_enum.field_values.len > 0) {
            for (loaded_enum.field_values.get(ip)) |tag_val_ip| {
                const llvm_tag_val = try o.lowerValue(tag_val_ip, .as_value);
                try wip_switch.addCase(llvm_tag_val, named_block, &wip);
            }
        } else {
            // Auto-numbered.
            for (0..loaded_enum.field_names.len) |field_index| {
                const llvm_tag_val = try o.builder.intConst(llvm_int_ty, field_index);
                try wip_switch.addCase(llvm_tag_val, named_block, &wip);
            }
        }

        wip.cursor = .{ .block = named_block };
        _ = try wip.ret(.true);

        wip.cursor = .{ .block = unnamed_block };
        _ = try wip.ret(.false);

        try wip.finish();
    }

    pub fn getLibcFunction(
        o: *Object,
        pt: Zcu.PerThread,
        fn_name: Builder.StrtabString,
        fn_info: FuncInfo,
    ) Allocator.Error!Builder.Function.Index {
        if (o.builder.getGlobal(fn_name)) |global| return switch (global.ptrConst(&o.builder).kind) {
            .alias => |alias| alias.getAliasee(&o.builder).ptrConst(&o.builder).kind.function,
            .function => |function| function,
            .variable, .replaced => unreachable,
        };
        const llvm_function = try o.builder.addFunction(
            try o.lowerFnType(fn_info),
            fn_name,
            toLlvmAddressSpace(.generic, o.zcu.getTarget()),
        );
        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);
        try o.addCallingConventionFnAttributes(pt, llvm_function, &attributes, .{
            .name = fn_name.slice(&o.builder).?,
        }, fn_info);
        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);
        return llvm_function;
    }
};

const CallingConventionInfo = struct {
    /// The LLVM calling convention to use.
    llvm_cc: Builder.CallConv,
    /// Whether to use an `alignstack` attribute to forcibly re-align the stack pointer in the function's prologue.
    align_stack: bool,
    /// Whether the function needs a `naked` attribute.
    naked: bool,
    /// How many leading register-sized integer parameters to apply the `inreg` attribute to.
    inreg_int_params: u2 = 0,
    /// How many leading floating-point parameters to apply the `inreg` attribute to.
    inreg_float_params: u3 = 0,
};

pub fn toLlvmCallConv(cc: std.lang.CallingConvention, target: *const std.Target) ?CallingConventionInfo {
    const llvm_cc = toLlvmCallConvTag(cc, target) orelse return null;
    const incoming_stack_alignment: ?u64, const inreg_int_params: u2, const inreg_float_params: u3 = switch (cc) {
        .x86_fastcall => |opts| .{ opts.incoming_stack_alignment, 2, 0 },
        .x86_vectorcall => |opts| .{ opts.incoming_stack_alignment, 2, 6 },
        inline else => |pl| switch (@TypeOf(pl)) {
            void => .{ null, 0, 0 },
            std.lang.CallingConvention.ArcInterruptOptions,
            std.lang.CallingConvention.ArmInterruptOptions,
            std.lang.CallingConvention.RiscvInterruptOptions,
            std.lang.CallingConvention.ShInterruptOptions,
            std.lang.CallingConvention.MicroblazeInterruptOptions,
            std.lang.CallingConvention.MipsInterruptOptions,
            std.lang.CallingConvention.CommonOptions,
            => .{ pl.incoming_stack_alignment, 0, 0 },
            std.lang.CallingConvention.X86RegparmOptions => .{ pl.incoming_stack_alignment, pl.register_params, 0 },
            std.lang.CallingConvention.SpirvKernelOptions,
            std.lang.CallingConvention.SpirvFragmentOptions,
            std.lang.CallingConvention.SpirvMeshOptions,
            => .{ null, 0, 0 },
            else => @compileError("TODO: toLlvmCallConv(." ++ @tagName(pl) ++ ")"),
        },
    };
    return .{
        .llvm_cc = llvm_cc,
        .align_stack = if (incoming_stack_alignment) |a| need_align: {
            const normal_stack_align = target.stackAlignment();
            break :need_align a < normal_stack_align;
        } else false,
        .naked = cc == .naked,
        .inreg_int_params = inreg_int_params,
        .inreg_float_params = inreg_float_params,
    };
}
pub fn toLlvmCallConvTag(cc_tag: std.lang.CallingConvention.Tag, target: *const std.Target) ?Builder.CallConv {
    if (target.cCallingConvention()) |default_c| {
        if (cc_tag == default_c) {
            return .ccc;
        }
    }
    return switch (cc_tag) {
        .@"inline" => unreachable,
        .auto, .async => .fastcc,
        .naked => .ccc,
        .x86_64_sysv => .x86_64_sysvcc,
        .x86_64_win => .win64cc,
        .x86_64_regcall_v3_sysv => if (target.cpu.arch == .x86_64 and target.os.tag != .windows)
            .x86_regcallcc
        else
            null,
        .x86_64_regcall_v4_win => if (target.cpu.arch == .x86_64 and target.os.tag == .windows)
            .x86_regcallcc // we use the "RegCallv4" module flag to make this correct
        else
            null,
        .x86_64_vectorcall => .x86_vectorcallcc,
        .x86_64_interrupt => .x86_intrcc,
        .x86_64_preserve_none => .preserve_nonecc,
        .x86_64_preserve_most => .preserve_mostcc,
        .x86_stdcall => .x86_stdcallcc,
        .x86_fastcall => .x86_fastcallcc,
        .x86_thiscall => .x86_thiscallcc,
        .x86_regcall_v3 => if (target.cpu.arch.isX86_32() and target.os.tag != .windows)
            .x86_regcallcc
        else
            null,
        .x86_regcall_v4_win => if (target.cpu.arch.isX86_32() and target.os.tag == .windows)
            .x86_regcallcc // we use the "RegCallv4" module flag to make this correct
        else
            null,
        .x86_vectorcall => .x86_vectorcallcc,
        .x86_interrupt => .x86_intrcc,
        .aarch64_vfabi => .aarch64_vector_pcs,
        .aarch64_vfabi_sve => .aarch64_sve_vector_pcs,
        .aarch64_preserve_none => .preserve_nonecc,
        .aarch64_preserve_most => .preserve_mostcc,
        .arm_aapcs => .arm_aapcscc,
        .arm_aapcs_vfp => .arm_aapcs_vfpcc,
        .riscv64_lp64_v => .riscv_vectorcallcc,
        .riscv32_ilp32_v => .riscv_vectorcallcc,
        .avr_builtin => .avr_builtincc,
        .avr_signal => .avr_signalcc,
        .avr_interrupt => .avr_intrcc,
        .m68k_rtd => .m68k_rtdcc,
        .m68k_interrupt => .m68k_intrcc,
        .msp430_interrupt => .msp430_intrcc,
        .amdgcn_kernel => .amdgpu_kernel,
        .amdgcn_cs => .amdgpu_cs,
        .nvptx_device => .ptx_device,
        .nvptx_kernel => .ptx_kernel,
        .loongarch32_preserve_none => .preserve_nonecc,
        .loongarch64_preserve_none => .preserve_nonecc,
        .riscv32_preserve_most => .preserve_mostcc,
        .riscv64_preserve_most => .preserve_mostcc,
        .loongarch32_preserve_most => .preserve_mostcc,
        .loongarch64_preserve_most => .preserve_mostcc,

        // Calling conventions which LLVM uses function attributes for.
        .riscv64_interrupt,
        .riscv32_interrupt,
        .arm_interrupt,
        .mips64_interrupt,
        .mips_interrupt,
        .csky_interrupt,
        => .ccc,

        // All the calling conventions which LLVM does not have a general representation for.
        // Note that these are often still supported through the `cCallingConvention` path above via `ccc`.
        .x86_16_cdecl,
        .x86_16_stdcall,
        .x86_16_regparmcall,
        .x86_16_interrupt,
        .x86_sysv,
        .x86_win,
        .x86_mingw,
        .x86_thiscall_mingw,
        .x86_64_x32,
        .aarch64_aapcs,
        .aarch64_aapcs_darwin,
        .aarch64_aapcs_win,
        .alpha_osf,
        .microblaze_std,
        .microblaze_interrupt,
        .mips64_n64,
        .mips64_n32,
        .mips_o32,
        .riscv64_lp64,
        .riscv32_ilp32,
        .sparc64_sysv,
        .sparc_sysv,
        .powerpc64_elf,
        .powerpc64_elf_altivec,
        .powerpc64_elf_v2,
        .powerpc_sysv,
        .powerpc_sysv_altivec,
        .powerpc_aix,
        .powerpc_aix_altivec,
        .wasm_mvp,
        .arc_sysv,
        .arc_interrupt,
        .avr_gnu,
        .bpf_std,
        .csky_sysv,
        .z80_cet,
        .z80_tiflags,
        .ez80_cet,
        .ez80_tiflags,
        .hexagon_sysv,
        .hexagon_sysv_hvx,
        .hppa_elf,
        .hppa64_elf,
        .kvx_lp64,
        .kvx_ilp32,
        .lanai_sysv,
        .loongarch64_lp64,
        .loongarch32_ilp32,
        .m68k_sysv,
        .m68k_gnu,
        .m88k_sysv,
        .msp430_eabi,
        .or1k_sysv,
        .propeller_sysv,
        .s390x_sysv,
        .s390x_sysv_vx,
        .sh_gnu,
        .sh_renesas,
        .sh_interrupt,
        .ve_sysv,
        .xcore_xs1,
        .xcore_xs2,
        .xtensa_call0,
        .xtensa_windowed,
        .amdgcn_device,
        .spirv_device,
        .spirv_kernel,
        .spirv_fragment,
        .spirv_vertex,
        .spirv_task,
        .spirv_mesh,
        .spork8,
        => null,
    };
}

/// Convert a zig-address space to an llvm address space.
pub fn toLlvmAddressSpace(address_space: std.lang.AddressSpace, target: *const std.Target) Builder.AddrSpace {
    return switch (target.cpu.arch) {
        .amdgcn => switch (address_space) {
            .generic => Builder.AddrSpace.amdgpu.flat,
            .global => Builder.AddrSpace.amdgpu.global,
            .shared => Builder.AddrSpace.amdgpu.local,
            .constant => Builder.AddrSpace.amdgpu.constant,
            .local => Builder.AddrSpace.amdgpu.private,
            else => unreachable,
        },
        .avr => switch (address_space) {
            .generic => Builder.AddrSpace.avr.data,
            .flash => Builder.AddrSpace.avr.program,
            .flash1 => Builder.AddrSpace.avr.program1,
            .flash2 => Builder.AddrSpace.avr.program2,
            .flash3 => Builder.AddrSpace.avr.program3,
            .flash4 => Builder.AddrSpace.avr.program4,
            .flash5 => Builder.AddrSpace.avr.program5,
            else => unreachable,
        },
        .nvptx, .nvptx64 => switch (address_space) {
            .generic => Builder.AddrSpace.nvptx.generic,
            .global => Builder.AddrSpace.nvptx.global,
            .constant => Builder.AddrSpace.nvptx.constant,
            .param => Builder.AddrSpace.nvptx.entry_param,
            .shared => Builder.AddrSpace.nvptx.shared,
            .local => Builder.AddrSpace.nvptx.local,
            else => unreachable,
        },
        .spirv32, .spirv64 => switch (address_space) {
            .generic, .local => Builder.AddrSpace.spirv.function,
            .global => Builder.AddrSpace.spirv.cross_workgroup,
            .constant => Builder.AddrSpace.spirv.uniform_constant,
            .shared => Builder.AddrSpace.spirv.workgroup,
            .private => Builder.AddrSpace.spirv.private,
            .input => Builder.AddrSpace.spirv.input,
            .output => Builder.AddrSpace.spirv.output,
            .storage_buffer => Builder.AddrSpace.spirv.storage_buffer,
            .uniform => Builder.AddrSpace.spirv.uniform,
            .push_constant => Builder.AddrSpace.spirv.push_constant,
            else => unreachable,
        },
        .x86, .x86c16, .x86_64 => switch (address_space) {
            .generic => .default,
            .gs => Builder.AddrSpace.x86.gs,
            .fs => Builder.AddrSpace.x86.fs,
            .ss => Builder.AddrSpace.x86.ss,
            else => unreachable,
        },
        else => switch (address_space) {
            .generic => .default,
            else => unreachable,
        },
    };
}

/// We need to insert extra padding if LLVM's isn't enough.
/// However we don't want to ever call LLVMABIAlignmentOfType or
/// LLVMABISizeOfType because these functions will trip assertions
/// when using them for self-referential types. So our strategy is
/// to use non-packed llvm structs but to emit all padding explicitly.
/// We can do this because for all types, Zig ABI alignment >= LLVM ABI
/// alignment.
const struct_layout_version = 2;

// TODO: Restore the non_null field to i1 once
//       https://github.com/llvm/llvm-project/issues/56585/ is fixed
pub const optional_layout_version = 3;
