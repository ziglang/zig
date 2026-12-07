//! User-specified settings that have all the defaults resolved into concrete
//! values. These values are observable before calling Compilation.create for
//! the benefit of Module creation API, which needs access to these details in
//! order to resolve per-Module defaults.

have_zcu: bool,
output_mode: std.lang.OutputMode,
link_mode: std.lang.LinkMode,
link_libc: bool,
link_libcpp: bool,
link_libunwind: bool,
/// True if and only if the c_source_files field will have nonzero length when
/// calling Compilation.create.
any_c_source_files: bool,
/// This is `true` if any `Module` has `unwind_tables` set explicitly to a
/// value other than `.none`. Until `Compilation.create()` is called, it is
/// possible for this to be `false` while in fact all `Module` instances have
/// `unwind_tables != .none` due to the default. After `Compilation.create()` is
/// called, this will also take into account the default setting, making this
/// value `true` if and only if any `Module` has `unwind_tables != .none`.
any_unwind_tables: bool,
/// This is true if any Module has single_threaded set explicitly to false. Until
/// Compilation.create is called, it is possible for this to be false while in
/// fact all Module instances have single_threaded=false due to the default
/// being non-single-threaded. After Compilation.create is called this will
/// also take into account the default setting, making this value true if and
/// only if any Module has single_threaded set to false.
any_non_single_threaded: bool,
/// This is true if and only if any Module has error_tracing set to true.
/// Function types and function calling convention depend on this global value,
/// however, other kinds of error tracing are omitted depending on the
/// per-Module setting.
any_error_tracing: bool,
any_sanitize_thread: bool,
any_sanitize_c: std.zig.SanitizeC,
any_fuzz: bool,
/// If this is true then linker code is responsible for making an LLVM IR
/// Module, outputting it to an object file, and then linking that together
/// with link options and other objects. Otherwise (depending on `use_lld`)
/// linker code directly outputs and updates the final binary.
use_llvm: bool,
/// Whether or not the LLVM library API will be used by the LLVM backend.
use_lib_llvm: bool,
/// If this is true then linker code is responsible for outputting an object
/// file and then using LLD to link it together with the link options and other
/// objects. Otherwise (depending on `use_llvm`) linker code directly outputs
/// and updates the final binary.
use_lld: bool,
c_frontend: CFrontend,
use_new_linker: bool,
pic: bool,
pie: bool,
lto: std.zig.LtoMode,
incremental: bool,
/// WASI-only. Type of WASI execution model ("command" or "reactor").
/// Always set to `command` for non-WASI targets.
wasi_exec_model: std.lang.WasiExecModel,
import_memory: bool,
export_memory: bool,
shared_memory: bool,
is_test: bool,
legalize_all: bool,
debug_format: DebugFormat,
root_optimize_mode: std.lang.Optimize,
root_strip: bool,
root_error_tracing: bool,
dll_export_fns: bool,
rdynamic: bool,
san_cov_trace_pc_guard: bool,
function_sections: bool,
data_sections: bool,
icf: Icf,

pub const Icf = enum { none, safe, all };

pub const CFrontend = enum { clang, aro };

pub const DebugFormat = union(enum) {
    strip,
    dwarf: std.dwarf.Format,
    code_view,
    /// Non-semantic Shader Debug Info
    nsdi,
};

pub const Options = struct {
    output_mode: std.lang.OutputMode,
    resolved_target: Module.ResolvedTarget,
    is_test: bool,
    have_zcu: bool,
    emit_bin: bool,
    root_optimize_mode: ?std.lang.Optimize = null,
    root_strip: ?bool = null,
    root_error_tracing: ?bool = null,
    link_mode: ?std.lang.LinkMode = null,
    ensure_libc_on_non_freestanding: bool = false,
    ensure_libcpp_on_non_freestanding: bool = false,
    any_non_single_threaded: bool = false,
    any_sanitize_thread: bool = false,
    any_sanitize_c: std.zig.SanitizeC = .off,
    any_fuzz: bool = false,
    any_unwind_tables: bool = false,
    any_dyn_libs: bool = false,
    any_c_source_files: bool = false,
    any_non_stripped: bool = false,
    any_error_tracing: bool = false,
    emit_llvm_ir: bool = false,
    emit_llvm_bc: bool = false,
    link_libc: ?bool = null,
    link_libcpp: ?bool = null,
    link_libunwind: ?bool = null,
    use_llvm: ?bool = null,
    use_lib_llvm: ?bool = null,
    use_lld: ?bool = null,
    use_clang: ?bool = null,
    use_new_linker: ?bool = null,
    pic: ?bool = null,
    pie: ?bool = null,
    lto: ?std.zig.LtoMode = null,
    legalize_all: bool = false,
    incremental: bool = false,
    /// WASI-only. Type of WASI execution model ("command" or "reactor").
    wasi_exec_model: ?std.lang.WasiExecModel = null,
    import_memory: ?bool = null,
    export_memory: ?bool = null,
    shared_memory: ?bool = null,
    debug_format: ?DebugFormat = null,
    dll_export_fns: ?bool = null,
    rdynamic: ?bool = null,
    san_cov_trace_pc_guard: bool = false,
    function_sections: ?bool = null,
    data_sections: ?bool = null,
    icf: ?Icf = null,
};

pub const ResolveError = error{
    WasiExecModelRequiresWasi,
    SharedMemoryIsWasmOnly,
    ObjectFilesCannotShareMemory,
    SharedMemoryRequiresAtomicsAndBulkMemory,
    ThreadsRequireSharedMemory,
    EmittingLlvmModuleRequiresLlvmBackend,
    LlvmLacksTargetSupport,
    ZigLacksTargetSupport,
    EmittingBinaryRequiresLlvmLibrary,
    LldIncompatibleObjectFormat,
    LldIncompatibleWithSelfHostedBackend,
    LtoRequiresLld,
    SanitizeThreadRequiresLibCpp,
    LibCRequiresLibUnwind,
    LibCppRequiresLibUnwind,
    LibCppRequiresLibC,
    LibUnwindRequiresLibC,
    TargetCannotDynamicLink,
    TargetCannotStaticLinkExecutables,
    LibCRequiresDynamicLinking,
    SharedLibrariesRequireDynamicLinking,
    DynamicLinkingWithLldRequiresSharedLibraries,
    ExportMemoryAndDynamicIncompatible,
    TargetRequiresPic,
    PieRequiresPic,
    DynamicLinkingRequiresPic,
    DynamicLibraryPrecludesPie,
    TargetRequiresPie,
    SanitizeThreadRequiresPie,
    SanitizeThreadRequiresLlvmBackend,
    FuzzRequiresLlvmBackend,
    BackendLacksErrorTracing,
    LlvmLibraryUnavailable,
    LldUnavailable,
    ClangUnavailable,
    DllExportFnsRequiresWindows,
    NewLinkerIncompatibleWithLld,
    NewLinkerIncompatibleObjectFormat,
    LegalizeAllRequiresLlvm,
};

pub fn resolve(options: Options) ResolveError!Config {
    const target = &options.resolved_target.result;

    // WASI-only. Resolve the optional exec-model option, defaults to command.
    if (target.os.tag != .wasi and options.wasi_exec_model != null)
        return error.WasiExecModelRequiresWasi;
    const wasi_exec_model = options.wasi_exec_model orelse .command;

    const shared_memory = b: {
        if (!target.cpu.arch.isWasm()) {
            if (options.shared_memory == true) return error.SharedMemoryIsWasmOnly;
            break :b false;
        }
        if (options.output_mode == .Obj) {
            if (options.shared_memory == true) return error.ObjectFilesCannotShareMemory;
            break :b false;
        }
        if (!target.cpu.hasAll(.wasm, &.{ .atomics, .bulk_memory })) {
            if (options.shared_memory == true)
                return error.SharedMemoryRequiresAtomicsAndBulkMemory;
            break :b false;
        }
        if (options.any_non_single_threaded) {
            if (options.shared_memory == false)
                return error.ThreadsRequireSharedMemory;
            break :b true;
        }
        break :b options.shared_memory orelse false;
    };

    // *If* the LLVM backend were to be selected, should Zig use the LLVM
    // library to build the LLVM module?
    const use_lib_llvm = b: {
        if (!build_options.have_llvm or target.ofmt == .llvmbc or target.ofmt == .llvmir) {
            if (options.use_lib_llvm == true) return error.LlvmLibraryUnavailable;
            break :b false;
        }
        break :b options.use_lib_llvm orelse true;
    };

    const root_optimize_mode = options.root_optimize_mode orelse
        @as(std.lang.Optimize, if (options.any_fuzz) .safe else .debug);

    const icf: Icf = icf: {
        if (options.icf) |icf| break :icf icf;
        break :icf switch (root_optimize_mode) {
            .debug => .none,
            .fast, .small => .all,
            .safe => .safe,
        };
    };

    // Make a decision on whether to use Clang or Aro for translate-c and compiling C files.
    const c_frontend: CFrontend = b: {
        if (!build_options.have_llvm) {
            if (options.use_clang == true) return error.ClangUnavailable;
            break :b .aro;
        }
        if (options.use_clang) |clang| {
            break :b if (clang) .clang else .aro;
        }
        break :b .clang;
    };

    const link_libcpp = b: {
        if (options.link_libcpp == true) break :b true;
        if (options.any_sanitize_thread) {
            // TSAN is (for now...) implemented in C++ so it requires linking libc++.
            if (options.link_libcpp == false) return error.SanitizeThreadRequiresLibCpp;
            break :b true;
        }
        if (options.ensure_libcpp_on_non_freestanding and target.os.tag != .freestanding)
            break :b true;

        break :b false;
    };

    const link_libc = b: {
        if (link_libcpp) {
            if (options.link_libc == false) return error.LibCppRequiresLibC;
            break :b true;
        }
        if (options.link_libunwind == true) {
            if (options.link_libc == false) return error.LibUnwindRequiresLibC;
            break :b true;
        }
        if (options.link_libc) |x| break :b x;
        if (options.ensure_libc_on_non_freestanding and target.os.tag != .freestanding)
            break :b true;

        break :b std.os.targetRequiresLibC(target);
    };

    const link_mode = b: {
        const explicitly_exe_or_dyn_lib = switch (options.output_mode) {
            .Obj => false,
            .Lib => (options.link_mode orelse .static) == .dynamic,
            .Exe => true,
        };

        if (!target_util.canDynamicLink(target)) {
            if (options.link_mode == .dynamic) return error.TargetCannotDynamicLink;
            break :b .static;
        }
        if (!target_util.canStaticLinkExe(target) and options.output_mode == .Exe) {
            if (options.link_mode == .static) return error.TargetCannotStaticLinkExecutables;
            break :b .dynamic;
        }
        if (explicitly_exe_or_dyn_lib and link_libc and
            (target.requiresLibC() or
                // For these libcs, Zig can only provide dynamic libc when cross-compiling.
                ((target.isGnuLibC() or target.isFreeBSDLibC() or target.isNetBSDLibC() or target.isOpenBSDLibC()) and
                    !options.resolved_target.is_native_abi)))
        {
            if (options.link_mode == .static) return error.LibCRequiresDynamicLinking;
            break :b .dynamic;
        }

        if (options.link_mode) |link_mode| break :b link_mode;

        if (options.any_dyn_libs) break :b .dynamic;

        if (explicitly_exe_or_dyn_lib and link_libc) {
            // When using the native libc ABI, dynamic linking is usually what people want.
            if (options.resolved_target.is_native_abi and
                (target.isGnuLibC() or target.isMuslLibC() or (target.os.tag == .linux and target.abi.isOpenHarmony())))
            {
                break :b .dynamic;
            }

            // We only bundle a single version of static musl, so if the user specified an explicit
            // musl version, they almost certainly want dynamic linking.
            if (target.isMuslLibC() and options.resolved_target.is_explicit_musl_version) {
                break :b .dynamic;
            }

            // When targeting systems where the kernel and libc are developed alongside each other,
            // dynamic linking is the better default; static libc may contain code that requires
            // the very latest kernel version.
            if (target.isFreeBSDLibC() or target.isNetBSDLibC() or target.isOpenBSDLibC()) {
                break :b .dynamic;
            }
        }

        // Static is generally a better default. Fight me.
        break :b .static;
    };

    const link_libunwind = b: {
        if (options.output_mode == .Exe and link_libc and target_util.libCNeedsLibUnwind(target, link_mode)) {
            if (options.link_libunwind == false) return error.LibCRequiresLibUnwind;
            break :b true;
        }
        if (link_libcpp and target_util.libCxxNeedsLibUnwind(target)) {
            if (options.link_libunwind == false) return error.LibCppRequiresLibUnwind;
            break :b true;
        }
        break :b options.link_libunwind orelse false;
    };

    const import_memory = options.import_memory orelse (options.output_mode == .Obj);
    const export_memory = b: {
        if (link_mode == .dynamic) {
            if (options.export_memory == true) return error.ExportMemoryAndDynamicIncompatible;
            break :b false;
        }
        if (options.export_memory) |x| break :b x;
        break :b !import_memory;
    };

    const is_dyn_lib = switch (options.output_mode) {
        .Obj, .Exe => false,
        .Lib => link_mode == .dynamic,
    };

    // Make a decision on whether to use LLVM backend for machine code generation.
    // Note that using the LLVM backend does not necessarily mean using LLVM libraries.
    // For example, Zig can emit .bc and .ll files directly, and this is still considered
    // using "the LLVM backend".
    const use_llvm = b: {
        // If we have no zig code to compile, no need for LLVM.
        if (!options.have_zcu) break :b false;

        // If emitting to LLVM bitcode object format, must use LLVM backend.
        if (target.ofmt == .llvmbc or target.ofmt == .llvmir or options.emit_llvm_bc or options.emit_llvm_ir) {
            if (options.use_llvm == false)
                return error.EmittingLlvmModuleRequiresLlvmBackend;
            if (!target_util.hasLlvmSupport(target, target.ofmt))
                return error.LlvmLacksTargetSupport;

            break :b true;
        }

        // If LLVM does not support the target, then we can't use it.
        if (!target_util.hasLlvmSupport(target, target.ofmt)) {
            if (options.use_llvm == true) return error.LlvmLacksTargetSupport;
            break :b false;
        }

        // If Zig does not support the target, then we can't use it.
        if (std.zig.compilerBackend(target, false) == .other) {
            if (options.use_llvm == false) return error.ZigLacksTargetSupport;
            break :b true;
        }

        if (options.any_sanitize_thread) {
            // Thread sanitization instrumentation requires the LLVM backend.
            if (options.use_llvm == false) return error.SanitizeThreadRequiresLlvmBackend;
            break :b true;
        }

        if (options.any_fuzz) {
            // Fuzzing instrumentation requires the LLVM backend.
            if (options.use_llvm == false) return error.FuzzRequiresLlvmBackend;
            break :b true;
        }

        if (options.use_llvm) |x| break :b x;

        // If we cannot use LLVM libraries, then our own backends will be a
        // better default since the LLVM backend can only produce bitcode
        // and not an object file or executable.
        if (!use_lib_llvm and options.emit_bin) break :b false;

        // Prefer LLVM for release builds.
        if (root_optimize_mode != .debug) break :b true;

        // load_dynamic_library standalone test not passing on this combination
        // https://github.com/ziglang/zig/issues/24080
        if (target.os.tag.isDarwin() and is_dyn_lib) break :b true;

        // At this point we would prefer to use our own self-hosted backend,
        // because the compilation speed is better than LLVM. But only do it if
        // we are confident in the robustness of the backend.
        break :b !target_util.selfHostedBackendIsAsRobustAsLlvm(target);
    };
    const backend = std.zig.compilerBackend(target, use_llvm);

    if (options.emit_bin and options.have_zcu) {
        if (target.ofmt != .llvmbc and target.ofmt != .llvmir and !use_lib_llvm and use_llvm) {
            // Explicit request to use LLVM to produce an object file, but without
            // using LLVM libraries. Impossible.
            return error.EmittingBinaryRequiresLlvmLibrary;
        }

        if (backend == .other) {
            // There is no compiler backend available for this target.
            return error.ZigLacksTargetSupport;
        }

        if (options.legalize_all and !use_llvm) {
            return error.LegalizeAllRequiresLlvm;
        }
    }

    // Make a decision on whether to use LLD or our own linker.
    const use_lld = b: {
        if (!target_util.hasLldSupport(target.ofmt)) {
            if (options.use_lld == true) return error.LldIncompatibleObjectFormat;
            break :b false;
        }

        if (!build_options.have_llvm) {
            if (options.use_lld == true) return error.LldUnavailable;
            break :b false;
        }

        if (options.lto != null and options.lto != .none) {
            if (options.use_lld == false) return error.LtoRequiresLld;
            break :b true;
        }

        // If we have Zig code (i.e. a ZCU) and are compiling with a self-hosted backend, then we
        // also need to use a self-hosted linker.
        if (options.have_zcu and !use_llvm) {
            if (options.use_lld == true) return error.LldIncompatibleWithSelfHostedBackend;
            break :b false;
        }

        if (options.use_lld) |x| break :b x;

        // If the user didn't specify whether to use LLD but did specify to use the new linker,
        // assume no LLD.
        if (options.use_new_linker == true) break :b false;

        if (options.use_new_linker == null and
            target_util.preferNewLinkerOverLld(target))
        {
            break :b false;
        }

        // If we have no zig code to compile, no need for the self-hosted linker.
        if (!options.have_zcu) break :b true;

        // If we do have zig code, match the decision for whether to use the llvm backend,
        // so that the llvm backend defaults to lld and the self-hosted backends do not.
        break :b use_llvm;
    };

    switch (options.output_mode) {
        .Exe => if (options.any_dyn_libs) {
            // When creating a executable that links to system libraries, we
            // require dynamic linking, but we must not link static libraries
            // or object files dynamically!
            if (link_mode == .static) return error.SharedLibrariesRequireDynamicLinking;
        } else if (use_lld and !link_libc and !link_libcpp and !link_libunwind) {
            // Lld does not support creating dynamic executables when not
            // linking to any shared libraries.
            if (link_mode == .dynamic) return error.DynamicLinkingWithLldRequiresSharedLibraries;
        },
        .Lib, .Obj => {},
    }

    const use_new_linker = b: {
        if (use_lld) {
            if (options.use_new_linker == true) return error.NewLinkerIncompatibleWithLld;
            break :b false;
        }

        if (!target_util.hasNewLinker(target.ofmt)) {
            if (options.use_new_linker == true) return error.NewLinkerIncompatibleObjectFormat;
            break :b false;
        }

        if (options.use_new_linker) |x| break :b x;

        if (target_util.preferNewLinkerOverLld(target)) break :b true;

        // Legacy ELF linker does not support LoongArch
        if (target.cpu.arch.isLoongarch() and target.ofmt == .elf) break :b true;

        break :b options.incremental;
    };

    const pie = b: {
        switch (options.output_mode) {
            .Exe => if (target_util.requiresPie(target, link_mode)) {
                if (options.pie == false) return error.TargetRequiresPie;
                break :b true;
            },
            .Lib => if (link_mode == .dynamic) {
                if (options.pie == true) return error.DynamicLibraryPrecludesPie;
                break :b false;
            },
            .Obj => {},
        }
        if (options.any_sanitize_thread) {
            if (options.pie == false) return error.SanitizeThreadRequiresPie;
            break :b true;
        }
        if (options.pie) |pie| break :b pie;
        break :b if (options.output_mode == .Exe) target_util.defaultPie(target) else false;
    };

    const pic = b: {
        if (target_util.requiresPic(target)) {
            if (options.pic == false)
                return error.TargetRequiresPic;
            break :b true;
        }
        if (pie) {
            if (options.pic == false)
                return error.PieRequiresPic;
            break :b true;
        }
        if (link_mode == .dynamic and
            target_util.requiresPicForDynamicLink(target, options.output_mode))
        {
            if (options.pic == false)
                return error.DynamicLinkingRequiresPic;
            break :b true;
        }
        if (options.pic) |x| break :b x;

        // Default to PIC for objects and static libraries to make the common
        // cases of linking those into a PIE or a shared library just work.
        break :b options.output_mode != .Exe;
    };

    const lto: std.zig.LtoMode = b: {
        if (!use_lld) {
            // zig ld LTO support is tracked by
            // https://github.com/ziglang/zig/issues/8680
            if (options.lto != null and options.lto != .none) return error.LtoRequiresLld;
            break :b .none;
        }

        if (options.lto) |x| break :b x;

        break :b .none;
    };

    const root_strip = b: {
        if (options.root_strip) |x| break :b x;
        if (root_optimize_mode == .small) break :b true;
        if (!target_util.hasDebugInfo(target)) break :b true;
        break :b false;
    };

    const debug_format: DebugFormat = b: {
        if (root_strip and !options.any_non_stripped) break :b .strip;
        if (options.debug_format) |x| break :b x;
        break :b switch (target.ofmt) {
            .elf, .macho, .wasm => .{ .dwarf = .@"32" },
            .coff => .code_view,
            .c, .llvmbc, .llvmir => switch (target.os.tag) {
                .windows, .uefi => .code_view,
                else => .{ .dwarf = .@"32" },
            },
            .spirv => .nsdi,
            .hex, .raw, .plan9 => .strip,
        };
    };

    const backend_supports_error_tracing = target_util.backendSupportsFeature(backend, .error_return_trace);

    const root_error_tracing = b: {
        if (options.root_error_tracing) |x| break :b x;
        if (root_strip) break :b false;
        if (!backend_supports_error_tracing) break :b false;
        break :b switch (root_optimize_mode) {
            .debug => true,
            .safe, .fast, .small => false,
        };
    };

    const any_error_tracing = root_error_tracing or options.any_error_tracing;
    if (any_error_tracing and !backend_supports_error_tracing)
        return error.BackendLacksErrorTracing;

    const rdynamic = options.rdynamic orelse false;

    const dll_export_fns = b: {
        if (target.os.tag != .windows) {
            if (options.dll_export_fns == true)
                return error.DllExportFnsRequiresWindows;
            break :b false;
        }
        if (options.dll_export_fns) |x| break :b x;
        if (rdynamic) break :b true;
        break :b switch (options.output_mode) {
            .Obj, .Exe => false,
            .Lib => link_mode == .dynamic,
        };
    };

    const function_sections = b: {
        if (options.function_sections) |x| break :b x;

        // Xtensa *really* wants per-function literal pools or branches will start to break once the
        // program grows past 256 KiB. This can only be accomplished with function sections.
        if (target.cpu.arch.isXtensa()) break :b true;

        break :b switch (backend) {
            // LLVM uses short branches on these targets and is not capable of intelligently using
            // long branches when the output object grows big enough. So on these targets, it makes
            // for a better user experience to enable function sections by default.
            //
            // Rule of thumb: If a target needs thunks to reach +/- 2 GiB, it belongs on this list.
            .stage2_llvm => switch (target.cpu.arch) {
                // +/- 128 MiB
                .aarch64,
                .aarch64be,
                // +/- 32 MiB
                .arm,
                .armeb,
                // +/- 8 MiB
                .hexagon,
                // +/- 32 KiB
                .m68k,
                // +/- 32 MiB
                .powerpc,
                .powerpcle,
                .powerpc64,
                .powerpc64le,
                // +/- 4 MiB (Thumb-1), 16 MiB (Thumb-2)
                .thumb,
                .thumbeb,
                => true,
                else => target.cpu.arch.isMips(), // 256 MiB region
            },
            else => false,
        };
    };

    const data_sections = b: {
        if (options.data_sections) |x| break :b x;
        break :b false;
    };

    return .{
        .output_mode = options.output_mode,
        .have_zcu = options.have_zcu,
        .is_test = options.is_test,
        .legalize_all = options.legalize_all,
        .link_mode = link_mode,
        .link_libc = link_libc,
        .link_libcpp = link_libcpp,
        .link_libunwind = link_libunwind,
        .any_unwind_tables = options.any_unwind_tables,
        .any_c_source_files = options.any_c_source_files,
        .any_non_single_threaded = options.any_non_single_threaded,
        .any_error_tracing = any_error_tracing,
        .any_sanitize_thread = options.any_sanitize_thread,
        .any_sanitize_c = options.any_sanitize_c,
        .any_fuzz = options.any_fuzz,
        .san_cov_trace_pc_guard = options.san_cov_trace_pc_guard,
        .root_error_tracing = root_error_tracing,
        .use_new_linker = use_new_linker,
        .pic = pic,
        .pie = pie,
        .lto = lto,
        .incremental = options.incremental,
        .import_memory = import_memory,
        .export_memory = export_memory,
        .shared_memory = shared_memory,
        .c_frontend = c_frontend,
        .use_llvm = use_llvm,
        .use_lib_llvm = use_lib_llvm,
        .use_lld = use_lld,
        .wasi_exec_model = wasi_exec_model,
        .debug_format = debug_format,
        .root_optimize_mode = root_optimize_mode,
        .root_strip = root_strip,
        .dll_export_fns = dll_export_fns,
        .rdynamic = rdynamic,
        .function_sections = function_sections,
        .data_sections = data_sections,
        .icf = icf,
    };
}

const std = @import("std");
const Module = @import("../Module.zig");
const Config = @This();
const target_util = @import("../target.zig");
const build_options = @import("build_options");
