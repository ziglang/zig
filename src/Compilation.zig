const Compilation = @This();
const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const Writer = std.Io.Writer;
const fs = std.fs;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const log = std.log.scoped(.compilation);
const Target = std.Target;
const ErrorBundle = std.zig.ErrorBundle;
const fatal = std.process.fatal;

const Value = @import("Value.zig");
const Type = @import("Type.zig");
const target_util = @import("target.zig");
const link = @import("link.zig");
const tracy = @import("tracy.zig");
const trace = tracy.trace;
const build_options = @import("build_options");
const LibCInstallation = std.zig.LibCInstallation;
const glibc = @import("libs/glibc.zig");
const musl = @import("libs/musl.zig");
const freebsd = @import("libs/freebsd.zig");
const netbsd = @import("libs/netbsd.zig");
const openbsd = @import("libs/openbsd.zig");
const mingw = @import("libs/mingw.zig");
const libunwind = @import("libs/libunwind.zig");
const libcxx = @import("libs/libcxx.zig");
const clangMain = @import("main.zig").clangMain;
const Zcu = @import("Zcu.zig");
const Sema = @import("Sema.zig");
const InternPool = @import("InternPool.zig");
const Cache = std.Build.Cache;
const c_codegen = @import("codegen/c.zig");
const libtsan = @import("libs/libtsan.zig");
const Zir = std.zig.Zir;
const Builtin = @import("Builtin.zig");
const dev = @import("dev.zig");
const Module = @import("Module.zig");
const libllvm = @import("codegen/llvm/lib.zig");
const debugLogScopeEnabled = @import("main.zig").debugLogScopeEnabled;

pub const Config = @import("Compilation/Config.zig");

/// General-purpose allocator. Used for both temporary and long-term storage.
gpa: Allocator,
/// Arena-allocated memory, mostly used during initialization. However, it can
/// be used for other things requiring the same lifetime as the `Compilation`.
/// Not thread-safe - lock `mutex` if potentially accessing from multiple
/// threads at once.
arena: Allocator,
io: Io,
environ_map: *const std.process.Environ.Map,
thread_limit: usize,
/// Not every Compilation compiles .zig code! For example you could do `zig build-exe foo.o`.
zcu: ?*Zcu,
/// Contains different state depending on the `CacheMode` used by this `Compilation`.
cache_use: CacheUse,
/// All compilations have a root module because this is where some important
/// settings are stored, such as target and optimization mode. This module
/// might not have any .zig code associated with it, however.
root_mod: *Module,

/// User-specified settings that have all the defaults resolved into concrete values.
config: Config,

/// The main output file.
/// In `CacheMode.whole`, this is null except for during the body of `update`.
/// In `CacheMode.none` and `CacheMode.incremental`, this is long-lived.
/// Regardless of cache mode, this is `null` when `-fno-emit-bin` is used.
bin_file: ?*link.File,

/// The root path for the dynamic linker and system libraries (as well as frameworks on Darwin)
sysroot: ?[]const u8,
root_name: [:0]const u8,
compiler_rt_strat: RtStrat,
ubsan_rt_strat: RtStrat,
zigc_strat: RtStrat,
/// Resolved into known paths, any GNU ld scripts already resolved.
link_inputs: []const link.Input,
/// Needed only for passing -F args to clang.
framework_dirs: []const Cache.Directory,
/// These are only for DLLs dependencies fulfilled by the `.def` files shipped
/// with Zig. Static libraries are provided as `link.Input` values.
windows_libs: std.array_hash_map.String(void),
/// The number of items in `windows_libs` which we have already built. All items at or after this
/// index will be built in `performAllTheWork`.
windows_libs_num_done: u32,
version: ?std.SemanticVersion,
libc_installation: ?*const LibCInstallation,
skip_linker_dependencies: bool,
link_eh_frame_hdr: bool,
native_system_include_paths: []const []const u8,
/// List of symbols forced as undefined in the symbol table
/// thus forcing their resolution by the linker.
/// Corresponds to `-u <symbol>` for ELF/MachO and `/include:<symbol>` for COFF/PE.
force_undefined_symbols: std.array_hash_map.String(void),

c_objects: std.ArrayList(*CObject) = .empty,
win32_resources: if (dev.env.supports(.win32_resource)) std.ArrayList(*Win32Resource) else struct {
    items: [0]*struct {},
    pub const empty: @This() = .{ .items = .{} };
    pub fn deinit(_: @This(), _: Allocator) void {}
} = .empty,

link_diags: link.Diags,
link_queue: link.Queue = .empty,

/// This is populated during `Compilation.create` with a set of prelink tasks which need to be
/// queued on the first update. In `update`, we will send these tasks to the linker, and clear
/// them from this list.
///
/// Allocated into `gpa`.
oneshot_prelink_tasks: std.ArrayList(link.PrelinkTask),

/// This is populated during `Compilation.create`.
oneshot_queued_jobs: QueuedJobs,

/// Set of work that can be represented by only flags to determine whether the
/// work is queued or not.
queued_jobs: QueuedJobs,

/// These jobs are to invoke the Clang compiler to create an object file, which
/// gets linked with the Compilation.
c_object_work_queue: std.Deque(*CObject),

/// These jobs are to invoke the RC compiler to create a compiled resource file (.res), which
/// gets linked with the Compilation.
win32_resource_work_queue: if (dev.env.supports(.win32_resource)) std.Deque(*Win32Resource) else struct {
    pub const empty: @This() = .{};
    pub fn ensureUnusedCapacity(_: @This(), _: Allocator, _: u0) error{}!void {}
    pub fn popFront(_: @This()) ?noreturn {
        return null;
    }
    pub fn deinit(_: @This(), _: Allocator) void {}
},

/// The ErrorMsg memory is owned by the `CObject`, using Compilation's general purpose allocator.
/// This data is accessed by multiple threads and is protected by `mutex`.
failed_c_objects: std.array_hash_map.Auto(*CObject, *CObject.Diag.Bundle) = .empty,

/// The ErrorBundle memory is owned by the `Win32Resource`, using Compilation's general purpose allocator.
/// This data is accessed by multiple threads and is protected by `mutex`.
failed_win32_resources: if (dev.env.supports(.win32_resource)) std.array_hash_map.Auto(*Win32Resource, ErrorBundle) else struct {
    pub fn values(_: @This()) [0]void {
        return .{};
    }
    pub fn clearRetainingCapacity(_: @This()) void {}
    pub fn deinit(_: @This(), _: Allocator) void {}
} = .{},

/// Miscellaneous things that can fail.
misc_failures: std.array_hash_map.Auto(MiscTask, MiscError) = .empty,

/// When this is `true` it means invoking clang as a sub-process is expected to inherit
/// stdin, stdout, stderr, and if it returns non success, to forward the exit code.
/// Otherwise we attempt to parse the error messages and expose them via the Compilation API.
/// This is `true` for `zig cc`, `zig c++`, and `zig translate-c`.
clang_passthrough_mode: bool,
clang_preprocessor_mode: ClangPreprocessorMode,
/// Whether to print clang argvs to stdout.
verbose_cc: bool,
verbose_link: bool,
link_depfile: ?[]const u8,
disable_c_depfile: bool,
stack_report: bool,
debug_compiler_runtime_libs: ?std.lang.Optimize,
debug_compile_errors: bool,
/// Do not check this field directly. Instead, use the `debugIncremental` wrapper function.
debug_incremental: bool,
alloc_failure_occurred: bool = false,
last_update_was_cache_hit: bool = false,

c_source_files: []const CSourceFile,
rc_source_files: []const RcSourceFile,
global_cc_argv: []const []const u8,
cache_parent: *Cache,
/// Populated when a sub-Compilation is created during the `update` of its parent.
/// In this case the child must additionally add file system inputs to this object.
parent_whole_cache: ?ParentWholeCache,
/// Path to own executable for invoking `zig clang`.
self_exe_path: ?[]const u8,
/// Owned by the caller of `Compilation.create`.
dirs: std.zig.Directories,
libc_include_dir_list: []const []const u8,
libc_framework_dir_list: []const []const u8,
rc_includes: std.zig.RcIncludes,
mingw_unicode_entry_point: bool,

/// Populated when we build the libc++ static library. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
libcxx_static_lib: ?CrtFile = null,
/// Populated when we build the libc++abi static library. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
libcxxabi_static_lib: ?CrtFile = null,
/// Populated when we build the libunwind static library. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
libunwind_static_lib: ?CrtFile = null,
/// Populated when we build the TSAN library. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
tsan_lib: ?CrtFile = null,
/// Populated when we build the UBSAN library. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
ubsan_rt_lib: ?CrtFile = null,
/// Populated when we build the UBSAN object. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
ubsan_rt_obj: ?CrtFile = null,
/// Populated when we build the libc static library. A Job to build this is placed in the queue
/// and resolved before calling linker.flush().
zigc_static_lib: ?CrtFile = null,
/// Populated when we build the libcompiler_rt static library. A Job to build this is indicated
/// by setting `queued_jobs.compiler_rt_lib` and resolved before calling linker.flush().
compiler_rt_lib: ?CrtFile = null,
/// Populated when we build the compiler_rt_obj object. A Job to build this is indicated
/// by setting `queued_jobs.compiler_rt_obj` and resolved before calling linker.flush().
compiler_rt_obj: ?CrtFile = null,
/// Populated when we build the libfuzzer static library. A Job to build this
/// is indicated by setting `queued_jobs.fuzzer_lib` and resolved before
/// calling linker.flush().
fuzzer_lib: ?CrtFile = null,

glibc_so_files: ?glibc.BuiltSharedObjects = null,
freebsd_so_files: ?freebsd.BuiltSharedObjects = null,
netbsd_so_files: ?netbsd.BuiltSharedObjects = null,
openbsd_so_files: ?openbsd.BuiltSharedObjects = null,

/// For example `Scrt1.o` and `libc_nonshared.a`. These are populated after building libc from source,
/// The set of needed CRT (C runtime) files differs depending on the target and compilation settings.
/// The key is the basename, and the value is the absolute path to the completed build artifact.
crt_files: std.StringHashMapUnmanaged(CrtFile) = .empty,

/// How many lines of reference trace should be included per compile error.
/// Null means only show snippet on first error.
reference_trace: ?u32 = null,

/// This mutex guards all `Compilation` mutable state.
mutex: std.Io.Mutex = .init,

link_prog_node: std.Progress.Node = .none,

llvm_opt_bisect_limit: c_int,

time_report: ?TimeReport,

file_system_inputs: ?*std.ArrayList(u8),

/// This is the digest of the cache for the current compilation.
/// This digest will be known after update() is called.
digest: ?[Cache.bin_digest_len]u8 = null,

/// Non-`null` iff we are emitting a binary.
/// Does not change for the lifetime of this `Compilation`.
/// Cwd-relative if `cache_use == .none`. Otherwise, relative to our subdirectory in the cache.
emit_bin: ?[]const u8,
/// Non-`null` iff we are emitting assembly.
/// Does not change for the lifetime of this `Compilation`.
/// Cwd-relative if `cache_use == .none`. Otherwise, relative to our subdirectory in the cache.
emit_asm: ?[]const u8,
/// Non-`null` iff we are emitting an implib.
/// Does not change for the lifetime of this `Compilation`.
/// Cwd-relative if `cache_use == .none`. Otherwise, relative to our subdirectory in the cache.
emit_implib: ?[]const u8,
/// Non-`null` iff we are emitting LLVM IR.
/// Does not change for the lifetime of this `Compilation`.
/// Cwd-relative if `cache_use == .none`. Otherwise, relative to our subdirectory in the cache.
emit_llvm_ir: ?[]const u8,
/// Non-`null` iff we are emitting LLVM bitcode.
/// Does not change for the lifetime of this `Compilation`.
/// Cwd-relative if `cache_use == .none`. Otherwise, relative to our subdirectory in the cache.
emit_llvm_bc: ?[]const u8,
/// Non-`null` iff we are emitting documentation.
/// Does not change for the lifetime of this `Compilation`.
/// Cwd-relative if `cache_use == .none`. Otherwise, relative to our subdirectory in the cache.
emit_docs: ?[]const u8,

const QueuedJobs = struct {
    compiler_rt_lib: bool,
    compiler_rt_obj: bool,
    ubsan_rt_lib: bool,
    ubsan_rt_obj: bool,
    fuzzer_lib: bool,
    musl_crt_file: [@typeInfo(musl.CrtFile).@"enum".field_names.len]bool,
    glibc_crt_file: [@typeInfo(glibc.CrtFile).@"enum".field_names.len]bool,
    freebsd_crt_file: [@typeInfo(freebsd.CrtFile).@"enum".field_names.len]bool,
    netbsd_crt_file: [@typeInfo(netbsd.CrtFile).@"enum".field_names.len]bool,
    openbsd_crt_file: [@typeInfo(openbsd.CrtFile).@"enum".field_names.len]bool,
    /// one of the mingw-w64 static objects
    mingw_crt_file: [@typeInfo(mingw.CrtFile).@"enum".field_names.len]bool,
    /// all of the glibc shared objects
    glibc_shared_objects: bool,
    freebsd_shared_objects: bool,
    netbsd_shared_objects: bool,
    openbsd_shared_objects: bool,
    /// libunwind.a, usually needed when linking libc
    libunwind: bool,
    libcxx: bool,
    libcxxabi: bool,
    libtsan: bool,
    zigc_lib: bool,

    const none: QueuedJobs = .{
        .compiler_rt_lib = false,
        .compiler_rt_obj = false,
        .ubsan_rt_lib = false,
        .ubsan_rt_obj = false,
        .fuzzer_lib = false,
        .musl_crt_file = @splat(false),
        .glibc_crt_file = @splat(false),
        .freebsd_crt_file = @splat(false),
        .netbsd_crt_file = @splat(false),
        .openbsd_crt_file = @splat(false),
        .mingw_crt_file = @splat(false),
        .glibc_shared_objects = false,
        .freebsd_shared_objects = false,
        .netbsd_shared_objects = false,
        .openbsd_shared_objects = false,
        .libunwind = false,
        .libcxx = false,
        .libcxxabi = false,
        .libtsan = false,
        .zigc_lib = false,
    };
};

pub const Timer = union(enum) {
    unused,
    active: struct {
        start: Io.Timestamp,
        saved_ns: u64,
    },
    paused: u64,
    stopped,

    pub fn pause(t: *Timer, io: Io) void {
        switch (t.*) {
            .unused => return,
            .active => |a| {
                const current: Io.Timestamp = .now(io, .awake);
                const new_ns: u64 = @intCast(current.nanoseconds -| a.start.nanoseconds);
                t.* = .{ .paused = a.saved_ns + new_ns };
            },
            .paused => unreachable,
            .stopped => unreachable,
        }
    }
    pub fn @"resume"(t: *Timer, io: Io) void {
        switch (t.*) {
            .unused => return,
            .active => unreachable,
            .paused => |saved_ns| t.* = .{ .active = .{
                .start = .now(io, .awake),
                .saved_ns = saved_ns,
            } },
            .stopped => unreachable,
        }
    }
    pub fn finish(t: *Timer, io: Io) ?u64 {
        defer t.* = .stopped;
        switch (t.*) {
            .unused => return null,
            .active => |a| {
                const current: Io.Timestamp = .now(io, .awake);
                const new_ns: u64 = @intCast(current.nanoseconds -| a.start.nanoseconds);
                return a.saved_ns + new_ns;
            },
            .paused => |ns| return ns,
            .stopped => unreachable,
        }
    }
};

/// Starts a timer for measuring a `--time-report` value. If `comp.time_report` is `null`, the
/// returned timer does nothing. When the thing being timed is done, call `Timer.finish`. If that
/// function returns non-`null`, then the value is a number of nanoseconds, and `comp.time_report`
/// is set.
pub fn startTimer(comp: *Compilation) Timer {
    if (comp.time_report == null) return .unused;
    const io = comp.io;
    const now: Io.Timestamp = .now(io, .awake);
    return .{ .active = .{
        .start = now,
        .saved_ns = 0,
    } };
}

/// A filesystem path, represented relative to one of a few specific directories where possible.
/// Every path (considering symlinks as distinct paths) has a canonical representation in this form.
/// This abstraction allows us to:
/// * always open files relative to a consistent root on the filesystem
/// * detect when two paths correspond to the same file, e.g. for deduplicating `@import`s
pub const Path = struct {
    root: Root,
    /// This path is always in a normalized form, where:
    /// * All components are separated by `fs.path.sep`
    /// * There are no repeated separators (like "foo//bar")
    /// * There are no "." or ".." components
    /// * There is no trailing path separator
    ///
    /// There is a leading separator iff `root` is `.none` *and* `builtin.target.os.tag != .wasi`.
    ///
    /// If this `Path` exactly represents a `Root`, the sub path is "", not ".".
    sub_path: []u8,

    const Root = enum {
        /// `sub_path` is relative to the Zig lib directory on `Compilation`.
        zig_lib,
        /// `sub_path` is relative to the global cache directory on `Compilation`.
        global_cache,
        /// `sub_path` is relative to the local cache directory on `Compilation`.
        local_cache,
        build_root,
        /// `sub_path` is not relative to any of the roots listed above.
        /// It is resolved starting with `Directories.cwd`; so it is an absolute path on most
        /// targets, but cwd-relative on WASI. We do not make it cwd-relative on other targets
        /// so that `Path.digest` gives hashes which can be stored in the Zig cache (as they
        /// don't depend on a specific compiler instance).
        none,
    };

    /// In general, we can only construct canonical `Path`s at runtime, because weird nesting might
    /// mean that e.g. a sub path inside zig/lib/ is actually in the global cache. However, because
    /// `Directories` guarantees that `zig_lib` is a distinct path from both cache directories, it's
    /// okay for us to construct this path, and only this path, as a comptime constant.
    pub const zig_lib_root: Path = .{ .root = .zig_lib, .sub_path = "" };

    pub fn deinit(p: Path, gpa: Allocator) void {
        gpa.free(p.sub_path);
    }

    /// The added data is relocatable across any compiler process using the same lib and cache
    /// directories; it does not depend on cwd.
    pub fn addToHasher(p: Path, h: *Cache.Hasher) void {
        h.update(&.{@backingInt(p.root)});
        h.update(p.sub_path);
    }

    /// Small convenience wrapper around `addToHasher`.
    pub fn digest(p: Path) Cache.BinDigest {
        var h = Cache.hasher_init;
        p.addToHasher(&h);
        return h.finalResult();
    }

    /// Given a `Path`, returns the directory handle and sub path to be used to open the path.
    pub fn openInfo(p: Path, dirs: *const std.zig.Directories) struct { Io.Dir, []const u8 } {
        const dir = switch (p.root) {
            .none => {
                const cwd_sub_path = absToCwdRelative(p.sub_path, dirs.cwd);
                return .{ Io.Dir.cwd(), if (cwd_sub_path.len == 0) "." else cwd_sub_path };
            },
            .zig_lib => dirs.zig_lib.handle,
            .global_cache => dirs.global_cache.handle,
            .local_cache => dirs.local_cache.handle,
            .build_root => dirs.build_root.handle,
        };
        if (p.sub_path.len == 0) return .{ dir, "." };
        assert(!fs.path.isAbsolute(p.sub_path));
        return .{ dir, p.sub_path };
    }

    pub const format = unreachable; // do not format direcetly
    pub fn fmt(p: Path, comp: *Compilation) Formatter {
        return .{ .p = p, .comp = comp };
    }
    const Formatter = struct {
        p: Path,
        comp: *Compilation,
        pub fn format(f: Formatter, w: *Writer) Writer.Error!void {
            const root_path: []const u8 = switch (f.p.root) {
                .zig_lib => f.comp.dirs.zig_lib.path orelse "",
                .global_cache => f.comp.dirs.global_cache.path orelse "",
                .local_cache => f.comp.dirs.local_cache.path orelse "",
                .build_root => f.comp.dirs.build_root.path orelse "",
                .none => {
                    try w.writeAll(absToCwdRelative(f.p.sub_path, f.comp.dirs.cwd));
                    return;
                },
            };
            try w.writeAll(root_path);
            if (f.p.sub_path.len > 0) {
                if (root_path.len != 0) try w.writeByte(fs.path.sep);
                try w.writeAll(f.p.sub_path);
            }
        }
    };

    /// Given the `sub_path` of a `Path` with `Path.root == .none`, attempts to convert
    /// the (absolute) path to a cwd-relative path. Otherwise, returns the absolute path
    /// unmodified. The returned string is never "."; empty string will be returned instead.
    fn absToCwdRelative(sub_path: []const u8, cwd_path: []const u8) []const u8 {
        if (builtin.target.os.tag == .wasi) {
            if (sub_path.len == 0) return "";
            assert(!fs.path.isAbsolute(sub_path));
            return sub_path;
        }
        assert(fs.path.isAbsolute(sub_path));
        if (!std.mem.startsWith(u8, sub_path, cwd_path)) return sub_path;
        if (sub_path.len == cwd_path.len) return ""; // the strings are equal
        const path_sep_index = path_sep_index: {
            // cwd is just a root, e.g. / or C:\
            if (cwd_path[cwd_path.len - 1] == fs.path.sep) break :path_sep_index cwd_path.len - 1;
            if (sub_path[cwd_path.len] != fs.path.sep) return sub_path; // last component before cwd differs
            break :path_sep_index cwd_path.len;
        };
        return sub_path[path_sep_index + 1 ..]; // remove '/path/to/cwd/' prefix
    }

    /// From an unresolved path (which can be made of multiple not-yet-joined strings), construct a
    /// canonical `Path`.
    pub fn fromUnresolved(gpa: Allocator, dirs: *const std.zig.Directories, unresolved_parts: []const []const u8) Allocator.Error!Path {
        const resolved = try std.zig.resolvePath(gpa, dirs.cwd, unresolved_parts);
        errdefer gpa.free(resolved);

        // If, for instance, `dirs.local_cache.path` is within the lib dir, it must take priority,
        // so that we prefer `.root = .local_cache` over `.root = .zig_lib`. The easiest way to do
        // this is simply to prioritize the longest root path.
        const PathAndRoot = struct { ?[]const u8, Root };
        var roots: [4]PathAndRoot = .{
            .{ dirs.zig_lib.path, .zig_lib },
            .{ dirs.global_cache.path, .global_cache },
            .{ dirs.local_cache.path, .local_cache },
            .{ dirs.build_root.path, .build_root },
        };
        // This must be a stable sort, because the global and local cache directories may be the same, in
        // which case we need to make a consistent choice.
        std.mem.sort(PathAndRoot, &roots, {}, struct {
            fn lessThan(_: void, lhs: PathAndRoot, rhs: PathAndRoot) bool {
                const lhs_path_len = if (lhs[0]) |p| p.len else 0;
                const rhs_path_len = if (rhs[0]) |p| p.len else 0;
                return lhs_path_len > rhs_path_len; // '>' instead of '<' to sort descending
            }
        }.lessThan);

        for (roots) |path_and_root| {
            const opt_root_path, const root = path_and_root;
            const root_path = opt_root_path orelse {
                // This root is the cwd.
                if (!fs.path.isAbsolute(resolved)) {
                    return .{
                        .root = root,
                        .sub_path = resolved,
                    };
                }
                continue;
            };
            if (!mem.startsWith(u8, resolved, root_path)) continue;
            const sub: []const u8 = if (resolved.len != root_path.len) sub: {
                // Check the trailing slash, so that we don't match e.g. `/foo/bar` with `/foo/barren`
                if (resolved[root_path.len] != fs.path.sep) continue;
                break :sub resolved[root_path.len + 1 ..];
            } else "";
            const duped = try gpa.dupe(u8, sub);
            gpa.free(resolved);
            return .{ .root = root, .sub_path = duped };
        }

        // We're not relative to any root, so we will use an absolute path (on targets where they are available).

        if (builtin.target.os.tag == .wasi or fs.path.isAbsolute(resolved)) {
            // `resolved` is already absolute (or we're on WASI, where absolute paths don't really exist).
            return .{ .root = .none, .sub_path = resolved };
        }

        if (resolved.len == 0) {
            // We just need the cwd path, no trailing separator. Note that `gpa.free(resolved)` would be a nop.
            return .{ .root = .none, .sub_path = try gpa.dupe(u8, dirs.cwd) };
        }

        // We need to make an absolute path. Because `resolved` came from `introspect.resolvePath`, we can just
        // join the paths with a simple format string.
        const abs_path = try gpa.print("{s}{c}{s}", .{ dirs.cwd, fs.path.sep, resolved });
        gpa.free(resolved);
        return .{ .root = .none, .sub_path = abs_path };
    }

    /// Constructs a canonical `Path` representing `sub_path` relative to `root`.
    ///
    /// If `sub_path` is resolved, this is almost like directly constructing a `Path`, but this
    /// function also canonicalizes the result, which matters because `sub_path` may move us into
    /// a different root.
    ///
    /// For instance, if the Zig lib directory is inside the global cache, passing `root` as
    /// `.global_cache` could still end up returning a `Path` with `Path.root == .zig_lib`.
    pub fn fromRoot(gpa: Allocator, dirs: *const std.zig.Directories, root: Path.Root, sub_path: []const u8) Allocator.Error!Path {
        // Currently, this just wraps `fromUnresolved` for simplicity. A more efficient impl is
        // probably possible if this function ever ends up impacting performance somehow.
        return .fromUnresolved(gpa, dirs, &.{
            switch (root) {
                .zig_lib => dirs.zig_lib.path orelse "",
                .global_cache => dirs.global_cache.path orelse "",
                .local_cache => dirs.local_cache.path orelse "",
                .build_root => dirs.build_root.path orelse "",
                .none => "",
            },
            sub_path,
        });
    }

    /// Given a `Path` and an (unresolved) sub path relative to it, construct a `Path` representing
    /// the joined path `p/sub_path`. Note that, like with `fromRoot`, the `sub_path` might cause us
    /// to move into a different `Path.Root`.
    pub fn join(p: Path, gpa: Allocator, dirs: *const std.zig.Directories, sub_path: []const u8) Allocator.Error!Path {
        // Currently, this just wraps `fromUnresolved` for simplicity. A more efficient impl is
        // probably possible if this function ever ends up impacting performance somehow.
        return .fromUnresolved(gpa, dirs, &.{
            switch (p.root) {
                .zig_lib => dirs.zig_lib.path orelse "",
                .global_cache => dirs.global_cache.path orelse "",
                .local_cache => dirs.local_cache.path orelse "",
                .build_root => dirs.build_root.path orelse "",
                .none => "",
            },
            p.sub_path,
            sub_path,
        });
    }

    /// Like `join`, but `sub_path` is relative to the dirname of `p` instead of `p` itself.
    pub fn upJoin(p: Path, gpa: Allocator, dirs: *const std.zig.Directories, sub_path: []const u8) Allocator.Error!Path {
        return .fromUnresolved(gpa, dirs, &.{
            switch (p.root) {
                .zig_lib => dirs.zig_lib.path orelse "",
                .global_cache => dirs.global_cache.path orelse "",
                .local_cache => dirs.local_cache.path orelse "",
                .build_root => dirs.build_root.path orelse "",
                .none => "",
            },
            p.sub_path,
            "..",
            sub_path,
        });
    }

    pub fn toCachePath(p: Path, dirs: *const std.zig.Directories) Cache.Path {
        const root_dir: Cache.Directory = switch (p.root) {
            .zig_lib => dirs.zig_lib,
            .global_cache => dirs.global_cache,
            .local_cache => dirs.local_cache,
            .build_root => dirs.build_root,
            else => {
                const cwd_sub_path = absToCwdRelative(p.sub_path, dirs.cwd);
                return .{
                    .root_dir = .cwd(),
                    .sub_path = if (cwd_sub_path.len == 0) null else cwd_sub_path,
                };
            },
        };
        assert(!fs.path.isAbsolute(p.sub_path));
        return .{
            .root_dir = root_dir,
            .sub_path = p.sub_path,
        };
    }

    /// This should not be used for most of the compiler pipeline, but is useful when emitting
    /// paths from the compilation (e.g. in debug info), because they will not depend on the cwd.
    /// The returned path is owned by the caller and allocated into `gpa`.
    pub fn toAbsolute(p: Path, dirs: *const std.zig.Directories, gpa: Allocator) Allocator.Error![]u8 {
        const root_path: []const u8 = switch (p.root) {
            .zig_lib => dirs.zig_lib.path orelse "",
            .global_cache => dirs.global_cache.path orelse "",
            .local_cache => dirs.local_cache.path orelse "",
            .build_root => dirs.build_root.path orelse "",
            .none => "",
        };
        return fs.path.resolve(gpa, &.{ dirs.cwd, root_path, p.sub_path });
    }

    pub fn isNested(inner: Path, outer: Path) union(enum) {
        /// Value is the sub path, which is a sub-slice of `inner.sub_path`.
        yes: []const u8,
        no,
        different_roots,
    } {
        if (inner.root != outer.root) return .different_roots;
        if (!mem.startsWith(u8, inner.sub_path, outer.sub_path)) return .no;
        if (inner.sub_path.len == outer.sub_path.len) return .no;
        if (outer.sub_path.len == 0) return .{ .yes = inner.sub_path };
        const path_sep_index = path_sep_index: {
            // outer is just a root, e.g. / or C:\
            if (outer.sub_path[outer.sub_path.len - 1] == fs.path.sep) break :path_sep_index outer.sub_path.len - 1;
            if (inner.sub_path[outer.sub_path.len] != fs.path.sep) return .no;
            break :path_sep_index outer.sub_path.len;
        };
        return .{ .yes = inner.sub_path[path_sep_index + 1 ..] };
    }

    /// Returns whether this `Path` is illegal to have as a user-imported `Zcu.File` (including
    /// as the root of a module). Such paths exist in directories which the Zig compiler treats
    /// specially, like 'global_cache/b/', which stores 'builtin.zig' files.
    pub fn isIllegalZigImport(p: Path, gpa: Allocator, dirs: *const std.zig.Directories) Allocator.Error!bool {
        const zig_builtin_dir: Path = try .fromRoot(gpa, dirs, .global_cache, "b");
        defer zig_builtin_dir.deinit(gpa);
        return switch (p.isNested(zig_builtin_dir)) {
            .yes => true,
            .no, .different_roots => false,
        };
    }

    pub fn addToCacheManifestAsDiscovered(
        p: Path,
        man: *Cache.Manifest,
        dirs: *const std.zig.Directories,
        contents: ?[]const u8,
        stat: ?Cache.Manifest.Stat,
    ) !void {
        comptime assert(0 == @backingInt(std.zig.Server.Message.PathPrefix.cwd));
        comptime assert(1 == @backingInt(std.zig.Server.Message.PathPrefix.zig_lib));
        comptime assert(2 == @backingInt(std.zig.Server.Message.PathPrefix.local_cache));
        comptime assert(3 == @backingInt(std.zig.Server.Message.PathPrefix.global_cache));
        comptime assert(4 == @backingInt(std.zig.Server.Message.PathPrefix.build_root));
        comptime assert(@typeInfo(std.zig.Server.Message.PathPrefix).@"enum".field_names.len == 5);
        try man.addDiscoveredPath(.{
            .discovered_path = .{ .prefixed = .{
                .prefix = switch (p.root) {
                    .none => {
                        const gpa = man.cache.gpa;
                        const path = try p.toAbsolute(dirs, gpa);
                        defer gpa.free(path);
                        return man.addDiscoveredPath(.{
                            .discovered_path = .{ .unresolved = .initCwd(path) },
                            .contents = contents,
                            .stat = stat,
                        });
                    },
                    .zig_lib => 1,
                    .local_cache => 2,
                    .global_cache => 3,
                    .build_root => 4,
                },
                .sub_path = p.sub_path,
            } },
            .contents = contents,
            .stat = stat,
        });
    }
};

/// This small wrapper function just checks whether debug extensions are enabled before checking
/// `comp.debug_incremental`. It is inline so that comptime-known `false` propagates to the caller,
/// preventing debugging features from making it into release builds of the compiler.
pub inline fn debugIncremental(comp: *const Compilation) bool {
    if (!build_options.enable_debug_extensions or builtin.single_threaded) return false;
    return comp.debug_incremental;
}

pub const TimeReport = struct {
    stats: std.Build.abi.time_report.CompileResult.Stats,

    /// Allocated into `gpa`. The pass time statistics emitted by LLVM's "time-passes" option.
    /// LLVM provides this data in ASCII form as a table, which can be directly shown to users.
    ///
    /// Ideally, we would be able to use `printAllJSONValues` to get *structured* data which we can
    /// then display more nicely. Unfortunately, that function seems to trip an assertion on one of
    /// the pass timer names at the time of writing.
    llvm_pass_timings: []u8,

    /// Key is a ZIR `declaration` instruction; value is the number of nanoseconds spent analyzing
    /// it. This is the total across all instances of the generic parent namespace, and (if this is
    /// a function) all generic instances of this function. It also includes time spent analyzing
    /// function bodies if this is a function (generic or otherwise).
    /// An entry not existing means the declaration has not been analyzed (so far).
    decl_sema_info: std.array_hash_map.Auto(InternPool.TrackedInst.Index, struct {
        ns: u64,
        count: u32,
    }),

    /// Key is a ZIR `declaration` instruction which is a function or test; value is the number of
    /// nanoseconds spent running codegen on it. As above, this is the total across all generic
    /// instances, both of this function itself and of its parent namespace.
    /// An entry not existing means the declaration has not been codegenned (so far).
    /// Every key in `decl_codegen_ns` is also in `decl_sema_ns`.
    decl_codegen_ns: std.array_hash_map.Auto(InternPool.TrackedInst.Index, u64),

    /// Key is a ZIR `declaration` instruction which is anything other than a `comptime` decl; value
    /// is the number of nanoseconds spent linking it into the binary. As above, this is the total
    /// across all generic instances.
    /// An entry not existing means the declaration has not been linked (so far).
    /// Every key in `decl_link_ns` is also in `decl_sema_ns`.
    decl_link_ns: std.array_hash_map.Auto(InternPool.TrackedInst.Index, u64),

    pub fn deinit(tr: *TimeReport, gpa: Allocator) void {
        tr.stats = undefined;
        gpa.free(tr.llvm_pass_timings);
        tr.decl_sema_info.deinit(gpa);
        tr.decl_codegen_ns.deinit(gpa);
        tr.decl_link_ns.deinit(gpa);
    }

    pub const init: TimeReport = .{
        .stats = .init,
        .llvm_pass_timings = &.{},
        .decl_sema_info = .empty,
        .decl_codegen_ns = .empty,
        .decl_link_ns = .empty,
    };
};

pub const default_stack_protector_buffer_size = target_util.default_stack_protector_buffer_size;
pub const SemaError = Zcu.SemaError;

pub const CrtFile = struct {
    lock: Cache.Lock,
    full_object_path: Cache.Path,

    pub fn deinit(self: *CrtFile, gpa: Allocator, io: Io) void {
        self.lock.release(io);
        gpa.free(self.full_object_path.sub_path);
        self.* = undefined;
    }
};

/// For passing to a C compiler.
pub const CSourceFile = struct {
    /// Many C compiler flags are determined by settings contained in the owning Module.
    owner: *Module,
    src_path: []const u8,
    extra_flags: []const []const u8 = &.{},
    /// Same as extra_flags except they are not added to the Cache hash.
    cache_exempt_flags: []const []const u8 = &.{},
    /// This field is non-null if and only if the language was explicitly set
    /// with "-x lang".
    ext: ?FileExt = null,
};

/// For passing to resinator.
pub const RcSourceFile = struct {
    owner: *Module,
    src_path: []const u8,
    extra_flags: []const []const u8 = &.{},
};

pub const CObject = struct {
    /// Relative to cwd. Owned by arena.
    src: CSourceFile,
    status: union(enum) {
        new,
        success: struct {
            /// The outputted result. `sub_path` owned by gpa.
            object_path: Cache.Path,
            /// This is a file system lock on the cache hash manifest representing this
            /// object. It prevents other invocations of the Zig compiler from interfering
            /// with this object until released.
            lock: Cache.Lock,
        },
        /// There will be a corresponding ErrorMsg in Compilation.failed_c_objects.
        failure,
        /// A transient failure happened when trying to compile the C Object; it may
        /// succeed if we try again. There may be a corresponding ErrorMsg in
        /// Compilation.failed_c_objects. If there is not, the failure is out of memory.
        failure_retryable,
    },

    pub const Diag = struct {
        level: u32 = 0,
        category: u32 = 0,
        msg: []const u8 = &.{},
        src_loc: SrcLoc = .{},
        src_ranges: []const SrcRange = &.{},
        sub_diags: []const Diag = &.{},

        pub const SrcLoc = struct {
            file: u32 = 0,
            line: u32 = 0,
            column: u32 = 0,
            offset: u32 = 0,
        };

        pub const SrcRange = struct {
            start: SrcLoc = .{},
            end: SrcLoc = .{},
        };

        pub fn deinit(diag: *Diag, gpa: Allocator) void {
            gpa.free(diag.msg);
            gpa.free(diag.src_ranges);
            for (diag.sub_diags) |sub_diag| {
                var sub_diag_mut = sub_diag;
                sub_diag_mut.deinit(gpa);
            }
            gpa.free(diag.sub_diags);
            diag.* = undefined;
        }

        pub fn count(diag: *const Diag) u32 {
            var total: u32 = 1;
            for (diag.sub_diags) |sub_diag| total += sub_diag.count();
            return total;
        }

        pub fn addToErrorBundle(diag: *const Diag, io: Io, eb: *ErrorBundle.Wip, bundle: Bundle, note: *u32) !void {
            const err_msg = try eb.addErrorMessage(try diag.toErrorMessage(io, eb, bundle, 0));
            eb.extra.items[note.*] = @backingInt(err_msg);
            note.* += 1;
            for (diag.sub_diags) |sub_diag| try sub_diag.addToErrorBundle(io, eb, bundle, note);
        }

        pub fn toErrorMessage(
            diag: *const Diag,
            io: Io,
            eb: *ErrorBundle.Wip,
            bundle: Bundle,
            notes_len: u32,
        ) !ErrorBundle.ErrorMessage {
            var start = diag.src_loc.offset;
            var end = diag.src_loc.offset;
            for (diag.src_ranges) |src_range| {
                if (src_range.start.file == diag.src_loc.file and
                    src_range.start.line == diag.src_loc.line)
                {
                    start = @min(src_range.start.offset, start);
                }
                if (src_range.end.file == diag.src_loc.file and
                    src_range.end.line == diag.src_loc.line)
                {
                    end = @max(src_range.end.offset, end);
                }
            }

            const file_name = bundle.file_names.get(diag.src_loc.file) orelse "";
            const source_line = source_line: {
                if (diag.src_loc.offset == 0 or diag.src_loc.column == 0) break :source_line 0;

                const file = Io.Dir.cwd().openFile(io, file_name, .{}) catch break :source_line 0;
                defer file.close(io);
                var buffer: [1024]u8 = undefined;
                var file_reader = file.reader(io, &buffer);
                file_reader.seekTo(diag.src_loc.offset + 1 - diag.src_loc.column) catch break :source_line 0;
                var aw: Writer.Allocating = .init(eb.gpa);
                defer aw.deinit();
                _ = file_reader.interface.streamDelimiterEnding(&aw.writer, '\n') catch break :source_line 0;
                break :source_line try eb.addString(aw.written());
            };

            return .{
                .msg = try eb.addString(diag.msg),
                .src_loc = try eb.addSourceLocation(.{
                    .src_path = try eb.addString(file_name),
                    .line = diag.src_loc.line -| 1,
                    .column = diag.src_loc.column -| 1,
                    .span_start = start,
                    .span_main = diag.src_loc.offset,
                    .span_end = end + 1,
                    .source_line = source_line,
                }),
                .notes_len = notes_len,
            };
        }

        pub const Bundle = struct {
            file_names: std.array_hash_map.Auto(u32, []const u8) = .empty,
            category_names: std.array_hash_map.Auto(u32, []const u8) = .empty,
            diags: []Diag = &.{},

            pub fn destroy(bundle: *Bundle, gpa: Allocator) void {
                for (bundle.file_names.values()) |file_name| gpa.free(file_name);
                bundle.file_names.deinit(gpa);
                for (bundle.category_names.values()) |category_name| gpa.free(category_name);
                bundle.category_names.deinit(gpa);
                for (bundle.diags) |*diag| diag.deinit(gpa);
                gpa.free(bundle.diags);
                gpa.destroy(bundle);
            }

            pub fn parse(gpa: Allocator, io: Io, path: []const u8) !*Bundle {
                const BlockId = enum(u32) {
                    Meta = 8,
                    Diag,
                    _,
                };
                const RecordId = enum(u32) {
                    Version = 1,
                    DiagInfo,
                    SrcRange,
                    DiagFlag,
                    CatName,
                    FileName,
                    FixIt,
                    _,
                };
                const WipDiag = struct {
                    level: u32 = 0,
                    category: u32 = 0,
                    msg: []const u8 = &.{},
                    src_loc: SrcLoc = .{},
                    src_ranges: std.ArrayList(SrcRange) = .empty,
                    sub_diags: std.ArrayList(Diag) = .empty,

                    fn deinit(wip_diag: *@This(), allocator: Allocator) void {
                        allocator.free(wip_diag.msg);
                        wip_diag.src_ranges.deinit(allocator);
                        for (wip_diag.sub_diags.items) |*sub_diag| sub_diag.deinit(allocator);
                        wip_diag.sub_diags.deinit(allocator);
                        wip_diag.* = undefined;
                    }
                };

                var buffer: [1024]u8 = undefined;
                const file = try Io.Dir.cwd().openFile(io, path, .{});
                defer file.close(io);
                var file_reader = file.reader(io, &buffer);
                var bc = std.zig.llvm.BitcodeReader.init(gpa, .{ .reader = &file_reader.interface });
                defer bc.deinit();

                var file_names: std.array_hash_map.Auto(u32, []const u8) = .empty;
                errdefer {
                    for (file_names.values()) |file_name| gpa.free(file_name);
                    file_names.deinit(gpa);
                }

                var category_names: std.array_hash_map.Auto(u32, []const u8) = .empty;
                errdefer {
                    for (category_names.values()) |category_name| gpa.free(category_name);
                    category_names.deinit(gpa);
                }

                var stack: std.ArrayList(WipDiag) = .empty;
                defer {
                    for (stack.items) |*wip_diag| wip_diag.deinit(gpa);
                    stack.deinit(gpa);
                }
                try stack.append(gpa, .{});

                try bc.checkMagic("DIAG");
                while (try bc.next()) |item| switch (item) {
                    .start_block => |block| switch (@as(BlockId, @fromBackingInt(@intCast(block.id)))) {
                        .Meta => if (stack.items.len > 0) try bc.skipBlock(block),
                        .Diag => try stack.append(gpa, .{}),
                        _ => try bc.skipBlock(block),
                    },
                    .record => |record| switch (@as(RecordId, @fromBackingInt(@intCast(record.id)))) {
                        .Version => if (record.operands[0] != 2) return error.InvalidVersion,
                        .DiagInfo => {
                            const top = &stack.items[stack.items.len - 1];
                            top.level = @intCast(record.operands[0]);
                            top.src_loc = .{
                                .file = @intCast(record.operands[1]),
                                .line = @intCast(record.operands[2]),
                                .column = @intCast(record.operands[3]),
                                .offset = @intCast(record.operands[4]),
                            };
                            top.category = @intCast(record.operands[5]);
                            top.msg = try gpa.dupe(u8, record.blob);
                        },
                        .SrcRange => try stack.items[stack.items.len - 1].src_ranges.append(gpa, .{
                            .start = .{
                                .file = @intCast(record.operands[0]),
                                .line = @intCast(record.operands[1]),
                                .column = @intCast(record.operands[2]),
                                .offset = @intCast(record.operands[3]),
                            },
                            .end = .{
                                .file = @intCast(record.operands[4]),
                                .line = @intCast(record.operands[5]),
                                .column = @intCast(record.operands[6]),
                                .offset = @intCast(record.operands[7]),
                            },
                        }),
                        .DiagFlag => {},
                        .CatName => {
                            try category_names.ensureUnusedCapacity(gpa, 1);
                            category_names.putAssumeCapacity(
                                @intCast(record.operands[0]),
                                try gpa.dupe(u8, record.blob),
                            );
                        },
                        .FileName => {
                            try file_names.ensureUnusedCapacity(gpa, 1);
                            file_names.putAssumeCapacity(
                                @intCast(record.operands[0]),
                                try gpa.dupe(u8, record.blob),
                            );
                        },
                        .FixIt => {},
                        _ => {},
                    },
                    .end_block => |block| switch (@as(BlockId, @fromBackingInt(@intCast(block.id)))) {
                        .Meta => {},
                        .Diag => {
                            try stack.items[stack.items.len - 2].sub_diags.ensureUnusedCapacity(gpa, 1);
                            try stack.items[stack.items.len - 1].src_ranges.shrinkToLen(gpa);
                            try stack.items[stack.items.len - 1].sub_diags.shrinkToLen(gpa);

                            var wip_diag = stack.pop().?;

                            stack.items[stack.items.len - 1].sub_diags.appendAssumeCapacity(.{
                                .level = wip_diag.level,
                                .category = wip_diag.category,
                                .msg = wip_diag.msg,
                                .src_loc = wip_diag.src_loc,
                                .src_ranges = wip_diag.src_ranges.toOwnedSliceAssert(),
                                .sub_diags = wip_diag.sub_diags.toOwnedSliceAssert(),
                            });
                        },
                        _ => {},
                    },
                };
                assert(stack.items.len == 1);
                try stack.items[0].sub_diags.shrinkToLen(gpa);

                const bundle = try gpa.create(Bundle);
                bundle.* = .{
                    .file_names = file_names,
                    .category_names = category_names,
                    .diags = stack.items[0].sub_diags.toOwnedSliceAssert(),
                };
                return bundle;
            }

            pub fn addToErrorBundle(bundle: Bundle, io: Io, eb: *ErrorBundle.Wip) !void {
                for (bundle.diags) |diag| {
                    const notes_len = diag.count() - 1;
                    try eb.addRootErrorMessage(try diag.toErrorMessage(io, eb, bundle, notes_len));
                    if (notes_len > 0) {
                        var note = try eb.reserveNotes(notes_len);
                        for (diag.sub_diags) |sub_diag|
                            try sub_diag.addToErrorBundle(io, eb, bundle, &note);
                    }
                }
            }
        };
    };

    /// Returns if there was failure.
    pub fn clearStatus(self: *CObject, gpa: Allocator, io: Io) bool {
        switch (self.status) {
            .new => return false,
            .failure, .failure_retryable => {
                self.status = .new;
                return true;
            },
            .success => |*success| {
                gpa.free(success.object_path.sub_path);
                success.lock.release(io);
                self.status = .new;
                return false;
            },
        }
    }

    pub fn destroy(self: *CObject, gpa: Allocator, io: Io) void {
        _ = self.clearStatus(gpa, io);
        gpa.destroy(self);
    }
};

pub const Win32Resource = struct {
    /// Relative to cwd. Owned by arena.
    src: union(enum) {
        rc: RcSourceFile,
        manifest: []const u8,
    },
    status: union(enum) {
        new,
        success: struct {
            /// The outputted result. Owned by gpa.
            res_path: []u8,
            /// This is a file system lock on the cache hash manifest representing this
            /// object. It prevents other invocations of the Zig compiler from interfering
            /// with this object until released.
            lock: Cache.Lock,
        },
        /// There will be a corresponding ErrorMsg in Compilation.failed_win32_resources.
        failure,
        /// A transient failure happened when trying to compile the resource file; it may
        /// succeed if we try again. There may be a corresponding ErrorMsg in
        /// Compilation.failed_win32_resources. If there is not, the failure is out of memory.
        failure_retryable,
    },

    /// Returns true if there was failure.
    pub fn clearStatus(self: *Win32Resource, gpa: Allocator, io: Io) bool {
        switch (self.status) {
            .new => return false,
            .failure, .failure_retryable => {
                self.status = .new;
                return true;
            },
            .success => |*success| {
                gpa.free(success.res_path);
                success.lock.release(io);
                self.status = .new;
                return false;
            },
        }
    }

    pub fn destroy(self: *Win32Resource, gpa: Allocator, io: Io) void {
        _ = self.clearStatus(gpa, io);
        gpa.destroy(self);
    }
};

pub const MiscTask = enum {
    open_output,
    write_builtin_zig,
    rename_results,
    check_whole_cache,
    glibc_crt_file,
    glibc_shared_objects,
    musl_crt_file,
    freebsd_crt_file,
    freebsd_shared_objects,
    netbsd_crt_file,
    netbsd_shared_objects,
    openbsd_crt_file,
    openbsd_shared_objects,
    mingw_crt_file,
    windows_import_lib,
    libunwind,
    libcxx,
    libcxxabi,
    libtsan,
    libubsan,
    libfuzzer,
    compiler_rt,
    libzigc,
    link_depfile,
    docs_copy,
    docs_wasm,

    @"musl crt1.o",
    @"musl rcrt1.o",
    @"musl Scrt1.o",
    @"musl libc.a",
    @"musl libc.so",

    @"glibc Scrt1.o",
    @"glibc libc_nonshared.a",
    @"glibc shared object",

    @"freebsd libc Scrt1.o",
    @"freebsd libc shared object",

    @"netbsd libc Scrt0.o",
    @"netbsd libc shared object",

    @"openbsd libc Scrt0.o",
    @"openbsd libc shared object",

    @"mingw-w64 crt2.o",
    @"mingw-w64 dllcrt2.o",
    @"mingw-w64 libmingw32.lib",
};

pub const MiscError = struct {
    /// Allocated with gpa.
    msg: []u8,
    children: ?ErrorBundle = null,

    pub fn deinit(misc_err: *MiscError, gpa: Allocator) void {
        gpa.free(misc_err.msg);
        if (misc_err.children) |*children| {
            children.deinit(gpa);
        }
        misc_err.* = undefined;
    }
};

pub const cache_helpers = struct {
    pub fn addModule(hh: *Cache.HashHelper, mod: *const Module) void {
        addResolvedTarget(hh, mod.resolved_target);
        hh.add(mod.optimize_mode);
        hh.add(mod.code_model);
        hh.add(mod.single_threaded);
        hh.add(mod.error_tracing);
        hh.add(mod.valgrind);
        hh.add(mod.strip);
        hh.add(mod.omit_frame_pointer);
        hh.add(mod.stack_check);
        hh.add(mod.stack_protector);
        hh.add(mod.red_zone);
        hh.add(mod.sanitize_c);
        hh.add(mod.sanitize_thread);
        hh.add(mod.fuzz);
        hh.add(mod.unwind_tables);
        hh.add(mod.no_builtin);
        hh.add(mod.patchable_function_entry);
        hh.addListOfBytes(mod.cc_argv);
    }

    pub fn addResolvedTarget(
        hh: *Cache.HashHelper,
        resolved_target: Module.ResolvedTarget,
    ) void {
        const target = &resolved_target.result;
        hh.add(target.cpu.arch);
        hh.addBytes(target.cpu.model.name);
        hh.add(target.cpu.features.ints);
        hh.add(target.os.tag);
        hh.add(target.os.versionRange());
        hh.add(target.abi);
        hh.add(target.ofmt);
        hh.add(resolved_target.is_native_os);
        hh.add(resolved_target.is_native_abi);
        hh.add(resolved_target.is_explicit_musl_version);
        hh.add(resolved_target.is_explicit_dynamic_linker);
    }

    pub fn addOptionalDebugFormat(hh: *Cache.HashHelper, x: ?Config.DebugFormat) void {
        hh.add(x != null);
        addDebugFormat(hh, x orelse return);
    }

    pub fn addDebugFormat(hh: *Cache.HashHelper, x: Config.DebugFormat) void {
        const tag: @typeInfo(Config.DebugFormat).@"union".tag_type.? = x;
        hh.add(tag);
        switch (x) {
            .strip, .code_view, .nsdi => {},
            .dwarf => |f| hh.add(f),
        }
    }

    pub fn hashCSource(man: *Cache.Manifest, c_source: CSourceFile) Allocator.Error!void {
        _ = try man.addInputPath(.initCwd(c_source.src_path), .{});
        // Hash the extra flags, with special care to call addFile for file parameters.
        // TODO this logic can likely be improved by utilizing clang_options_data.zig.
        const file_args = [_][]const u8{"-include"};
        var arg_i: usize = 0;
        while (arg_i < c_source.extra_flags.len) : (arg_i += 1) {
            const arg = c_source.extra_flags[arg_i];
            man.hash.addBytes(arg);
            for (file_args) |file_arg| {
                if (mem.eql(u8, file_arg, arg) and arg_i + 1 < c_source.extra_flags.len) {
                    arg_i += 1;
                    _ = try man.addInputPath(.initCwd(c_source.extra_flags[arg_i]), .{});
                }
            }
        }
    }
};

pub const ClangPreprocessorMode = enum {
    no,
    /// This means we are doing `zig cc -E -o <path>`.
    yes,
    /// This means we are doing `zig cc -E`.
    stdout,
    /// precompiled C header
    pch,
    /// `--version`
    version,
};

pub const SystemLib = link.SystemLib;

pub const CacheMode = enum {
    /// The results of this compilation are not cached. The compilation is always performed, and the
    /// results are emitted directly to their output locations. Temporary files will be placed in a
    /// temporary directory in the cache, but deleted after the compilation is done, unless they are
    /// needed for the output binary to work correctly.
    ///
    /// This mode is typically used for direct CLI invocations like `zig build-exe`, because such
    /// processes are typically low-level usages which would not make efficient use of the cache.
    none,
    /// The compilation is cached based only on the options given when creating the `Compilation`.
    /// In particular, Zig source file contents are not included in the cache manifest. This mode
    /// allows incremental compilation, because the old cached compilation state can be restored
    /// and the old binary patched up with the changes. All files, including temporary files, are
    /// stored in the cache directory like '<cache>/o/<hash>/'. Temporary files are not deleted.
    ///
    /// At the time of writing, incremental compilation is only supported with the `-fincremental`
    /// command line flag, so this mode is rarely used. However, it is required in order to use
    /// incremental compilation.
    incremental,
    /// The compilation is cached based on the `Compilation` options and every input, including Zig
    /// source files, linker inputs, and `@embedFile` targets. If any of them change, we will see a
    /// cache miss, and the entire compilation will be re-run. On a cache miss, we initially write
    /// all output files to a directory under '<cache>/tmp/', because we don't know the final
    /// manifest digest until the update is almost done. Once we can compute the final digest, this
    /// directory is moved to '<cache>/o/<hash>/'. Temporary files are not deleted.
    ///
    /// At the time of writing, this is the most commonly used cache mode: it is used by the build
    /// system (and any other parent using `--listen`) unless incremental compilation is enabled.
    /// Once incremental compilation is more mature, it will be replaced by `incremental` in many
    /// cases, but still has use cases, such as for release binaries, particularly globally cached
    /// artifacts like compiler_rt.
    whole,
};

pub const ParentWholeCache = struct {
    manifest: *Cache.Manifest,
    mutex: *std.Io.Mutex,
    prefix_map: [5]u8,
};

const CacheUse = union(CacheMode) {
    none: *None,
    incremental: *Incremental,
    whole: *Whole,

    const None = struct {
        /// User-requested artifacts are written directly to their output path in this cache mode.
        /// However, if we need to emit any temporary files, they are placed in this directory.
        /// We will recursively delete this directory at the end of this update if possible. This
        /// field is non-`null` only inside `update`.
        tmp_artifact_directory: ?Cache.Directory,
    };

    const Incremental = struct {
        /// All output files, including artifacts and incremental compilation metadata, are placed
        /// in this directory, which is some 'o/<hash>' in a cache directory.
        artifact_directory: Cache.Directory,
    };

    const Whole = struct {
        /// Since we don't open the output file until `update`, we must save these options for then.
        lf_open_opts: link.File.OpenOptions,
        /// This is a pointer to a local variable inside `update`.
        cache_manifest: ?*Cache.Manifest,
        cache_manifest_mutex: std.Io.Mutex,
        /// This is non-`null` for most of the body of `update`. It is the temporary directory which
        /// we initially emit our artifacts to. After the main part of the update is done, it will
        /// be closed and moved to its final location, and this field set to `null`.
        tmp_artifact_directory: ?Cache.Directory,
        /// Prevents other processes from clobbering files in the output directory.
        lock: ?Cache.Lock,

        fn releaseLock(whole: *Whole, io: Io) void {
            if (whole.lock) |*lock| {
                lock.release(io);
                whole.lock = null;
            }
        }

        fn moveLock(whole: *Whole) Cache.Lock {
            const result = whole.lock.?;
            whole.lock = null;
            return result;
        }
    };

    fn deinit(cu: CacheUse, io: Io) void {
        switch (cu) {
            .none => |none| {
                assert(none.tmp_artifact_directory == null);
            },
            .incremental => |incremental| {
                incremental.artifact_directory.handle.close(io);
            },
            .whole => |whole| {
                assert(whole.tmp_artifact_directory == null);
                whole.releaseLock(io);
            },
        }
    }
};

pub const CreateOptions = struct {
    dirs: std.zig.Directories,
    thread_limit: usize,
    self_exe_path: ?[]const u8 = null,

    /// Options that have been resolved by calling `resolveDefaults`.
    config: Compilation.Config,

    root_mod: *Module,
    /// Normally, `main_mod` and `root_mod` are the same. The exception is `zig
    /// test`, in which `root_mod` is the test runner, and `main_mod` is the
    /// user's source file which has the tests.
    main_mod: ?*Module = null,
    /// This is provided so that the API user has a chance to tweak the
    /// per-module settings of the standard library.
    /// When this is null, a default configuration of the std lib is created
    /// based on the settings of root_mod.
    std_mod: ?*Module = null,
    root_name: []const u8,
    sysroot: ?[]const u8 = null,
    cache_mode: CacheMode,
    emit_h: Emit = .no,
    emit_bin: Emit,
    emit_asm: Emit = .no,
    emit_implib: Emit = .no,
    emit_llvm_ir: Emit = .no,
    emit_llvm_bc: Emit = .no,
    emit_docs: Emit = .no,
    /// This field is intended to be removed.
    /// The ELF implementation no longer uses this data, however the MachO and COFF
    /// implementations still do.
    lib_directories: []const Cache.Directory = &.{},
    framework_directories: []const Cache.Directory = &.{},
    rpath_list: []const []const u8 = &[0][]const u8{},
    symbol_wrap_set: std.array_hash_map.String(void) = .empty,
    c_source_files: []const CSourceFile = &.{},
    rc_source_files: []const RcSourceFile = &.{},
    manifest_file: ?[]const u8 = null,
    rc_includes: std.zig.RcIncludes = .any,
    link_inputs: []const link.Input = &.{},
    windows_lib_names: []const []const u8 = &.{},
    /// This means that if the output mode is an executable it will be a
    /// Position Independent Executable. If the output mode is not an
    /// executable this field is ignored.
    want_compiler_rt: ?bool = null,
    want_ubsan_rt: ?bool = null,
    time_report: bool = false,
    stack_report: bool = false,
    link_eh_frame_hdr: bool = false,
    link_emit_relocs: bool = false,
    linker_script: ?Cache.Path = null,
    version_script: ?Cache.Path = null,
    linker_allow_undefined_version: bool = false,
    linker_enable_new_dtags: ?bool = null,
    soname: ?[]const u8 = null,
    linker_gc_sections: ?bool = null,
    linker_repro: ?bool = null,
    linker_allow_shlib_undefined: ?bool = null,
    linker_bind_global_refs_locally: ?bool = null,
    linker_import_symbols: bool = false,
    linker_import_table: bool = false,
    linker_export_table: bool = false,
    linker_growable_table: bool = false,
    linker_initial_memory: ?u64 = null,
    linker_max_memory: ?u64 = null,
    linker_global_base: ?u64 = null,
    linker_export_symbol_names: []const []const u8 = &.{},
    linker_print_gc_sections: bool = false,
    linker_print_icf_sections: bool = false,
    linker_print_map: bool = false,
    linker_nmagic: bool = false,
    linker_fatal_warnings: bool = false,
    llvm_opt_bisect_limit: i32 = -1,
    build_id: ?std.zig.BuildId = null,
    disable_c_depfile: bool = false,
    linker_z_nodelete: bool = false,
    linker_z_notext: bool = false,
    linker_z_defs: bool = false,
    linker_z_origin: bool = false,
    linker_z_now: bool = true,
    linker_z_relro: bool = true,
    linker_z_nocopyreloc: bool = false,
    linker_z_common_page_size: ?u64 = null,
    linker_z_max_page_size: ?u64 = null,
    linker_tsaware: bool = false,
    linker_nxcompat: bool = false,
    linker_dynamicbase: bool = true,
    linker_compress_debug_sections: ?std.zig.CompressDebugSections = null,
    linker_module_definition_file: ?[]const u8 = null,
    linker_sort_section: ?link.File.Lld.Elf.SortSection = null,
    major_subsystem_version: ?u16 = null,
    minor_subsystem_version: ?u16 = null,
    clang_passthrough_mode: bool = false,
    verbose_cc: bool = false,
    verbose_link: bool = false,
    link_depfile: ?[]const u8 = null,
    debug_compiler_runtime_libs: ?std.lang.Optimize = null,
    debug_compile_errors: bool = false,
    debug_incremental: bool = false,
    /// Normally when you create a `Compilation`, Zig will automatically build
    /// and link in required dependencies, such as compiler-rt and libc. When
    /// building such dependencies themselves, this flag must be set to avoid
    /// infinite recursion.
    skip_linker_dependencies: bool = false,
    hash_style: link.File.Lld.Elf.HashStyle = .both,
    entry: Entry = .default,
    force_undefined_symbols: std.array_hash_map.String(void) = .empty,
    stack_size: ?u64 = null,
    image_base: ?u64 = null,
    version: ?std.SemanticVersion = null,
    compatibility_version: ?std.SemanticVersion = null,
    libc_installation: ?*const LibCInstallation = null,
    native_system_include_paths: []const []const u8 = &.{},
    clang_preprocessor_mode: ClangPreprocessorMode = .no,
    reference_trace: ?u32 = null,
    test_filters: []const []const u8 = &.{},
    test_runner_path: ?[]const u8 = null,
    subsystem: ?std.zig.Subsystem = null,
    mingw_unicode_entry_point: bool = false,
    /// (Zig compiler development) Enable dumping linker's state as JSON.
    enable_link_snapshots: bool = false,
    /// (Darwin) Install name of the dylib
    install_name: ?[]const u8 = null,
    /// (Darwin) Path to entitlements file
    entitlements: ?Cache.Path = null,
    /// (Darwin) size of the __PAGEZERO segment
    pagezero_size: ?u64 = null,
    /// (Darwin) set minimum space for future expansion of the load commands
    headerpad_size: ?u32 = null,
    /// (Darwin) set enough space as if all paths were MATPATHLEN
    headerpad_max_install_names: bool = false,
    /// (Darwin) remove dylibs that are unreachable by the entry point or exported symbols
    dead_strip_dylibs: bool = false,
    /// (Darwin) Force load all members of static archives that implement an Objective-C class or category
    force_load_objc: bool = false,
    /// Whether local symbols should be discarded from the symbol table.
    discard_local_symbols: bool = false,
    /// (Windows) PDB source path prefix to instruct the linker how to resolve relative
    /// paths when consolidating CodeView streams into a single PDB file.
    pdb_source_path: ?[]const u8 = null,
    /// (Windows) PDB output path
    pdb_out_path: ?[]const u8 = null,
    error_limit: ?Zcu.ErrorInt = null,
    global_cc_argv: []const []const u8 = &.{},

    /// Tracks all files that can cause the Compilation to be invalidated and need a rebuild.
    file_system_inputs: ?*std.ArrayList(u8) = null,

    parent_whole_cache: ?ParentWholeCache = null,

    environ_map: *const std.process.Environ.Map,

    pub const Entry = link.File.OpenOptions.Entry;

    /// Which fields are valid depends on the `cache_mode` given.
    pub const Emit = union(enum) {
        /// Do not emit this file. Always valid.
        no,
        /// Emit this file into its default name in the cache directory.
        /// Requires `cache_mode` to not be `.none`.
        yes_cache,
        /// Emit this file to the given path (absolute or cwd-relative).
        /// Requires `cache_mode` to be `.none`.
        yes_path: []const u8,

        fn resolve(emit: Emit, arena: Allocator, opts: *const CreateOptions, ea: std.zig.EmitArtifact) Allocator.Error!?[]const u8 {
            switch (emit) {
                .no => return null,
                .yes_cache => {
                    assert(opts.cache_mode != .none);
                    const target = &opts.root_mod.resolved_target.result;
                    return try ea.cacheName(arena, .{
                        .root_name = opts.root_name,
                        .cpu_arch = target.cpu.arch,
                        .os_tag = target.os.tag,
                        .ofmt = target.ofmt,
                        .abi = target.abi,
                        .output_mode = opts.config.output_mode,
                        .link_mode = opts.config.link_mode,
                        .version = opts.version,
                    });
                },
                .yes_path => |path| {
                    assert(opts.cache_mode == .none);
                    return try arena.dupe(u8, path);
                },
            }
        }
    };
};

const RtStrat = enum { none, lib, obj, zcu };

pub const CreateDiagnostic = union(enum) {
    export_table_import_table_conflict,
    emit_h_without_zcu,
    cross_libc_unavailable,
    find_native_libc: std.zig.LibCInstallation.FindError,
    libc_installation_missing_cc_dir,
    libc_installation_missing_crt_dir,
    create_cache_path: CreateCachePath,
    open_output_bin: link.File.OpenError,
    pub const CreateCachePath = struct {
        which: enum { local, global },
        sub: []const u8,
        err: (Io.Dir.CreateDirError || Io.Dir.OpenError || Io.Dir.StatFileError),
    };
    pub fn format(diag: CreateDiagnostic, w: *Writer) Writer.Error!void {
        switch (diag) {
            .export_table_import_table_conflict => try w.writeAll("'--import-table' and '--export-table' cannot be used together"),
            .emit_h_without_zcu => try w.writeAll("cannot emit C header with no Zig source files"),
            .cross_libc_unavailable => try w.writeAll("unable to provide libc for this target"),
            .find_native_libc => |err| try w.print("failed to find libc installation: {t}", .{err}),
            .libc_installation_missing_cc_dir => try w.writeAll("libc installation is missing cc directory"),
            .libc_installation_missing_crt_dir => try w.writeAll("libc installation is missing crt directory"),
            .create_cache_path => |cache| try w.print("failed to create path '{s}' in {t} cache directory: {t}", .{
                cache.sub,
                cache.which,
                cache.err,
            }),
            .open_output_bin => |err| try w.print("failed to open output binary: {t}", .{err}),
        }
    }

    fn fail(out: *CreateDiagnostic, result: CreateDiagnostic) error{CreateFail} {
        out.* = result;
        return error.CreateFail;
    }
};

pub const CreateError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    /// An error has been stored to `diag`.
    CreateFail,
};

pub fn create(gpa: Allocator, arena: Allocator, io: Io, diag: *CreateDiagnostic, options: CreateOptions) CreateError!*Compilation {
    const output_mode = options.config.output_mode;
    const is_dyn_lib = switch (output_mode) {
        .Obj, .Exe => false,
        .Lib => options.config.link_mode == .dynamic,
    };
    const is_exe_or_dyn_lib = switch (output_mode) {
        .Obj => false,
        .Lib => is_dyn_lib,
        .Exe => true,
    };

    if (options.linker_export_table and options.linker_import_table) {
        return diag.fail(.export_table_import_table_conflict);
    }

    const have_zcu = options.config.have_zcu;
    const use_llvm = options.config.use_llvm;
    const target = &options.root_mod.resolved_target.result;

    const comp = comp: {
        // We put the `Compilation` itself in the arena. Freeing the arena will free the module.
        // It's initialized later after we prepare the initialization options.
        const root_name = try arena.dupeSentinel(u8, options.root_name, 0);

        // The "any" values provided by resolved config only account for
        // explicitly-provided settings. We now make them additionally account
        // for default setting resolution.
        const any_unwind_tables = options.config.any_unwind_tables or options.root_mod.unwind_tables != .none;
        const any_non_single_threaded = options.config.any_non_single_threaded or !options.root_mod.single_threaded;
        const any_sanitize_thread = options.config.any_sanitize_thread or options.root_mod.sanitize_thread;
        const any_sanitize_c: std.zig.SanitizeC = switch (options.config.any_sanitize_c) {
            .off => options.root_mod.sanitize_c,
            .trap => if (options.root_mod.sanitize_c == .full)
                .full
            else
                .trap,
            .full => .full,
        };
        const any_fuzz = options.config.any_fuzz or options.root_mod.fuzz;

        const link_eh_frame_hdr = options.link_eh_frame_hdr or any_unwind_tables;
        const build_id = options.build_id orelse .none;

        const link_libc = options.config.link_libc;

        const libc_dirs = std.zig.LibCDirs.detect(
            arena,
            io,
            .{ .root_dir = options.dirs.zig_lib },
            target,
            options.root_mod.resolved_target.is_native_abi,
            link_libc,
            options.libc_installation,
            options.environ_map,
        ) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // Every other error is specifically related to finding the native installation
            else => |e| return diag.fail(.{ .find_native_libc = e }),
        };

        const sysroot = options.sysroot orelse libc_dirs.sysroot;

        const compiler_rt_strat: RtStrat = s: {
            if (options.skip_linker_dependencies) break :s .none;
            const want = options.want_compiler_rt orelse is_exe_or_dyn_lib;
            if (!want) break :s .none;
            const need_llvm = switch (target_util.canBuildLibCompilerRt(target)) {
                .no => break :s .none, // impossible to build
                .yes => false,
                .llvm_only => true,
            };
            if (have_zcu and (!need_llvm or use_llvm)) {
                if (output_mode == .Obj) break :s .zcu;
            }
            if (need_llvm and !build_options.have_llvm) break :s .none; // impossible to build without llvm
            if (is_exe_or_dyn_lib) break :s .lib;
            break :s .obj;
        };

        if (compiler_rt_strat == .zcu) {
            // For objects, this mechanism relies on essentially `_ = @import("compiler-rt");`
            // injected into the object.
            const compiler_rt_mod = Module.create(arena, .{
                .paths = .{
                    .root = .zig_lib_root,
                    .root_src_path = "compiler_rt.zig",
                },
                .fully_qualified_name = "compiler_rt",
                .cc_argv = &.{},
                .inherited = .{
                    .stack_check = false,
                    .stack_protector = 0,
                    .no_builtin = true,
                },
                .global = options.config,
                .parent = options.root_mod,
            }) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                // None of these are possible because the configuration matches the root module
                // which already passed these checks.
                error.ValgrindUnsupportedOnTarget => unreachable,
                error.TargetRequiresSingleThreaded => unreachable,
                error.BackendRequiresSingleThreaded => unreachable,
                error.TargetHasNoRedZone => unreachable,
                error.PatchableFunctionEntryUnsupportedByBackend => unreachable,
                // These are not possible because are explicitly *not* requesting these things.
                error.StackCheckUnsupportedByTarget => unreachable,
                error.StackProtectorUnsupportedByTarget => unreachable,
                error.StackProtectorUnavailableWithoutLibC => unreachable,
            };
            try options.root_mod.deps.putNoClobber(arena, "compiler_rt", compiler_rt_mod);
        }

        // unlike compiler_rt, we always want to go through the `_ = @import("ubsan-rt")`
        // approach if possible, since the ubsan runtime uses quite a lot of the standard
        // library and this reduces unnecessary bloat.
        const ubsan_rt_strat: RtStrat = s: {
            if (options.skip_linker_dependencies) break :s .none;
            const want = options.want_ubsan_rt orelse (any_sanitize_c == .full and is_exe_or_dyn_lib);
            if (!want) break :s .none;
            const need_llvm = switch (target_util.canBuildLibUbsanRt(target)) {
                .no => break :s .none, // impossible to build
                .yes => false,
                .llvm_only => true,
                .llvm_lld_only => if (!options.config.use_lld) {
                    break :s .none; // only LLD can handle ubsan-rt for this target
                } else true,
            };
            if (have_zcu and (!need_llvm or use_llvm)) {
                // ubsan-rt's exports use hidden visibility. If we're building a Windows DLL and
                // exported functions are going to be dllexported, LLVM will complain that
                // dllexported functions must use default or protected visibility. So we can't use
                // the ZCU strategy in this case.
                if (options.config.dll_export_fns) break :s .lib;
                break :s .zcu;
            }
            if (need_llvm and !build_options.have_llvm) break :s .none; // impossible to build without llvm
            if (is_exe_or_dyn_lib) break :s .lib;
            break :s .obj;
        };

        if (ubsan_rt_strat == .zcu) {
            const ubsan_rt_mod = Module.create(arena, .{
                .paths = .{
                    .root = .zig_lib_root,
                    .root_src_path = "ubsan_rt.zig",
                },
                .fully_qualified_name = "ubsan_rt",
                .cc_argv = &.{},
                .inherited = .{},
                .global = options.config,
                .parent = options.root_mod,
            }) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                // None of these are possible because the configuration matches the root module
                // which already passed these checks.
                error.ValgrindUnsupportedOnTarget => unreachable,
                error.TargetRequiresSingleThreaded => unreachable,
                error.BackendRequiresSingleThreaded => unreachable,
                error.TargetHasNoRedZone => unreachable,
                error.StackCheckUnsupportedByTarget => unreachable,
                error.StackProtectorUnsupportedByTarget => unreachable,
                error.StackProtectorUnavailableWithoutLibC => unreachable,
                error.PatchableFunctionEntryUnsupportedByBackend => unreachable,
            };
            try options.root_mod.deps.putNoClobber(arena, "ubsan_rt", ubsan_rt_mod);
        }

        // Like with ubsan_rt we want to go through the `_ = @import("zigc")`
        // approach if possible since it uses even more of the standard library
        // and can thus reduce further unnecesary bloat.
        const zigc_strat: RtStrat = s: {
            if (options.skip_linker_dependencies) break :s .none;
            if (target.ofmt == .c) break :s .none;
            if (!link_libc or !is_exe_or_dyn_lib) break :s .none;
            if (!target_util.wantsZigC(target, options.config.link_mode)) break :s .none;
            if (have_zcu) break :s .zcu;
            break :s .lib;
        };

        if (zigc_strat == .zcu) {
            const zigc_mod = Module.create(arena, .{
                .paths = .{
                    .root = .zig_lib_root,
                    .root_src_path = "c.zig",
                },
                .fully_qualified_name = "zigc",
                .cc_argv = &.{},
                .inherited = .{
                    .stack_check = false,
                    .stack_protector = 0,
                    .no_builtin = true,
                },
                .global = options.config,
                .parent = options.root_mod,
            }) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                // None of these are possible because the configuration matches the root module
                // which already passed these checks.
                error.ValgrindUnsupportedOnTarget => unreachable,
                error.TargetRequiresSingleThreaded => unreachable,
                error.BackendRequiresSingleThreaded => unreachable,
                error.TargetHasNoRedZone => unreachable,
                error.StackCheckUnsupportedByTarget => unreachable,
                error.StackProtectorUnsupportedByTarget => unreachable,
                error.StackProtectorUnavailableWithoutLibC => unreachable,
                error.PatchableFunctionEntryUnsupportedByBackend => unreachable,
            };
            try options.root_mod.deps.putNoClobber(arena, "zigc", zigc_mod);
        }

        const error_limit = options.error_limit orelse (std.math.maxInt(u16) - 1);
        const main_mod = options.main_mod orelse options.root_mod;

        // We put everything into the cache hash that *cannot be modified
        // during an incremental update*. For example, one cannot change the
        // target between updates, but one can change source files, so the
        // target goes into the cache hash, but source files do not. This is so
        // that we can find the same binary and incrementally update it even if
        // there are modified source files. We do this even if outputting to
        // the current directory because we need somewhere to store incremental
        // compilation metadata.
        const cache = try arena.create(Cache);
        cache.* = .{
            .gpa = gpa,
            .io = io,
            .manifest_dir = options.dirs.local_cache.handle.createDirPathOpen(io, "h", .{}) catch |err| {
                return diag.fail(.{ .create_cache_path = .{ .which = .local, .sub = "h", .err = err } });
            },
            .cwd = options.dirs.cwd,
            // This is mainly expected to benefit C/C++ compilations where the
            // same headers may be included many times across objects.
            .memoize_digests = true,
        };
        comptime assert(0 == @backingInt(std.zig.Server.Message.PathPrefix.cwd));
        comptime assert(1 == @backingInt(std.zig.Server.Message.PathPrefix.zig_lib));
        comptime assert(2 == @backingInt(std.zig.Server.Message.PathPrefix.local_cache));
        comptime assert(3 == @backingInt(std.zig.Server.Message.PathPrefix.global_cache));
        comptime assert(4 == @backingInt(std.zig.Server.Message.PathPrefix.build_root));
        comptime assert(@typeInfo(std.zig.Server.Message.PathPrefix).@"enum".field_names.len == 5);
        cache.addPrefix(.{ .path = null, .handle = Io.Dir.cwd() });
        cache.addPrefix(options.dirs.zig_lib);
        cache.addPrefix(options.dirs.local_cache);
        cache.addPrefix(options.dirs.global_cache);
        cache.addPrefix(options.dirs.build_root);
        errdefer cache.manifest_dir.close(io);

        // This is shared hasher state common to zig source and all C source files.
        cache.hash.addBytes(build_options.version);
        cache.hash.add(builtin.zig_backend);
        cache.hash.add(options.config.pic);
        cache.hash.add(options.config.pie);
        cache.hash.add(options.config.lto);
        cache.hash.add(options.config.link_mode);
        cache.hash.add(options.config.any_unwind_tables);
        cache.hash.add(options.config.any_non_single_threaded);
        cache.hash.add(options.config.any_sanitize_thread);
        cache.hash.add(options.config.any_sanitize_c);
        cache.hash.add(options.config.any_fuzz);
        cache.hash.add(options.config.function_sections);
        cache.hash.add(options.config.data_sections);
        cache.hash.add(link_libc);
        cache.hash.add(options.config.link_libcpp);
        cache.hash.add(options.config.link_libunwind);
        cache.hash.add(output_mode);
        cache_helpers.addDebugFormat(&cache.hash, options.config.debug_format);
        cache.hash.addBytes(options.root_name);
        cache.hash.add(options.config.wasi_exec_model);
        cache.hash.add(options.config.san_cov_trace_pc_guard);
        cache.hash.add(options.debug_compiler_runtime_libs != null);
        if (options.debug_compiler_runtime_libs) |mode| cache.hash.add(mode);
        // The actual emit paths don't matter. They're only user-specified if we aren't using the
        // cache! However, it does matter whether the files are emitted at all.
        cache.hash.add(options.emit_bin != .no);
        cache.hash.add(options.emit_asm != .no);
        cache.hash.add(options.emit_implib != .no);
        cache.hash.add(options.emit_llvm_ir != .no);
        cache.hash.add(options.emit_llvm_bc != .no);
        cache.hash.add(options.emit_docs != .no);
        // TODO audit this and make sure everything is in it

        const comp = try arena.create(Compilation);
        const opt_zcu = if (have_zcu) blk: {
            // Pre-open the directory handles for cached ZIR code so that it does not need
            // to redundantly happen for each AstGen operation.
            const zir_sub_dir = "z";

            var local_zir_dir = options.dirs.local_cache.handle.createDirPathOpen(io, zir_sub_dir, .{}) catch |err| {
                return diag.fail(.{ .create_cache_path = .{ .which = .local, .sub = zir_sub_dir, .err = err } });
            };
            errdefer local_zir_dir.close(io);
            const local_zir_cache: Cache.Directory = .{
                .handle = local_zir_dir,
                .path = try options.dirs.local_cache.join(arena, &.{zir_sub_dir}),
            };
            var global_zir_dir = options.dirs.global_cache.handle.createDirPathOpen(io, zir_sub_dir, .{}) catch |err| {
                return diag.fail(.{ .create_cache_path = .{ .which = .global, .sub = zir_sub_dir, .err = err } });
            };
            errdefer global_zir_dir.close(io);
            const global_zir_cache: Cache.Directory = .{
                .handle = global_zir_dir,
                .path = try options.dirs.global_cache.join(arena, &.{zir_sub_dir}),
            };

            const std_mod = options.std_mod orelse (Module.create(arena, .{
                .paths = .{
                    .root = try .fromRoot(arena, &options.dirs, .zig_lib, "std"),
                    .root_src_path = "std.zig",
                },
                .fully_qualified_name = "std",
                .cc_argv = &.{},
                .inherited = .{},
                .global = options.config,
                .parent = options.root_mod,
            }) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                // None of these are possible because the configuration matches the root module
                // which already passed these checks.
                error.ValgrindUnsupportedOnTarget => unreachable,
                error.TargetRequiresSingleThreaded => unreachable,
                error.BackendRequiresSingleThreaded => unreachable,
                error.TargetHasNoRedZone => unreachable,
                error.StackCheckUnsupportedByTarget => unreachable,
                error.StackProtectorUnsupportedByTarget => unreachable,
                error.StackProtectorUnavailableWithoutLibC => unreachable,
                error.PatchableFunctionEntryUnsupportedByBackend => unreachable,
            });

            const zcu = try arena.create(Zcu);
            zcu.* = .{
                .gpa = gpa,
                .comp = comp,
                .llvm_object = null,
                .llvm_object_basename = null,

                .root_mod = options.root_mod,
                .main_mod = main_mod,
                .std_mod = std_mod,
                .sema_prog_node = .none,
                .codegen_prog_node = .none,
                .pending_codegen_jobs = .init(0),

                .cur_sema_prog_node = .none,

                .global_zir_cache = global_zir_cache,
                .local_zir_cache = local_zir_cache,

                .all_exports = .empty,
                .free_exports = .empty,
                .single_exports = .empty,
                .multi_exports = .empty,

                .module_roots = .empty,
                .builtin_modules = .empty,

                .import_table = .empty,
                .alive_files = .empty,
                .embed_table = .empty,

                .intern_pool = .empty,

                .compile_logs = .empty,
                .compile_log_lines = .empty,
                .free_compile_log_lines = .empty,

                .illegal_module_root = null,
                .multi_module_err = null,
                .failed_imports = .empty,
                .failed_files = .empty,
                .skip_analysis_this_update = false,
                .analysis_in_progress = .empty,
                .failed_analysis = .empty,
                .transitive_failed_analysis = .empty,
                .dependency_loops = .empty,
                .dependency_loop_nodes = .empty,
                .failed_codegen = .empty,
                .failed_types = .empty,
                .failed_exports = .empty,

                .error_limit = error_limit,

                .outdated_lock = if (std.debug.runtime_safety) .init,
                .potentially_outdated = .empty,
                .outdated = .empty,
                .outdated_ready = .{
                    .funcs = .empty,
                    .other = .empty,
                },
                .retryable_failures = .empty,

                .analysis_roots_buffer = undefined,
                .analysis_roots_len = 0,
                .resolved_references = null,

                .test_filters = options.test_filters,
                .test_functions = .empty,

                .global_assembly = .empty,

                .reference_table = .empty,
                .all_references = .empty,
                .free_references = .empty,

                .inline_reference_frames = .empty,
                .free_inline_reference_frames = .empty,

                .type_reference_table = .empty,
                .all_type_references = .empty,
                .free_type_references = .empty,

                .std_lang_decl_values = .initFill(.none),

                .incremental_debug_state = if (build_options.enable_debug_extensions) .init,

                .cur_analysis_timer = null,

                .codegen_task_pool = try .init(arena),

                .generation = 0,

                .anon_name_counter = 0,
            };
            break :blk zcu;
        } else blk: {
            if (options.emit_h != .no) return diag.fail(.emit_h_without_zcu);
            break :blk null;
        };
        errdefer if (opt_zcu) |zcu| zcu.deinit();

        comp.* = .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .thread_limit = options.thread_limit,
            .zcu = opt_zcu,
            .cache_use = undefined, // populated below
            .bin_file = null, // populated below if necessary
            .root_mod = options.root_mod,
            .config = options.config,
            .dirs = options.dirs,
            .c_object_work_queue = .empty,
            .win32_resource_work_queue = .empty,
            .c_source_files = options.c_source_files,
            .rc_source_files = options.rc_source_files,
            .cache_parent = cache,
            .self_exe_path = options.self_exe_path,
            .libc_include_dir_list = libc_dirs.libc_include_dir_list,
            .libc_framework_dir_list = libc_dirs.libc_framework_dir_list,
            .rc_includes = options.rc_includes,
            .mingw_unicode_entry_point = options.mingw_unicode_entry_point,
            .clang_passthrough_mode = options.clang_passthrough_mode,
            .clang_preprocessor_mode = options.clang_preprocessor_mode,
            .verbose_cc = options.verbose_cc,
            .verbose_link = options.verbose_link,
            .link_depfile = options.link_depfile,
            .disable_c_depfile = options.disable_c_depfile,
            .reference_trace = options.reference_trace,
            .time_report = if (options.time_report) .init else null,
            .stack_report = options.stack_report,
            .debug_compiler_runtime_libs = options.debug_compiler_runtime_libs,
            .debug_compile_errors = options.debug_compile_errors,
            .debug_incremental = options.debug_incremental,
            .root_name = root_name,
            .sysroot = sysroot,
            .windows_libs = .empty,
            .windows_libs_num_done = 0,
            .version = options.version,
            .libc_installation = libc_dirs.libc_installation,
            .compiler_rt_strat = compiler_rt_strat,
            .ubsan_rt_strat = ubsan_rt_strat,
            .zigc_strat = zigc_strat,
            .link_inputs = options.link_inputs,
            .framework_dirs = options.framework_directories,
            .llvm_opt_bisect_limit = options.llvm_opt_bisect_limit,
            .skip_linker_dependencies = options.skip_linker_dependencies,
            .oneshot_queued_jobs = .none,
            .queued_jobs = .none,
            .native_system_include_paths = options.native_system_include_paths,
            .force_undefined_symbols = options.force_undefined_symbols,
            .link_eh_frame_hdr = link_eh_frame_hdr,
            .global_cc_argv = options.global_cc_argv,
            .file_system_inputs = options.file_system_inputs,
            .parent_whole_cache = options.parent_whole_cache,
            .link_diags = .init(gpa, io),
            .oneshot_prelink_tasks = .empty,
            .emit_bin = try options.emit_bin.resolve(arena, &options, .bin),
            .emit_asm = try options.emit_asm.resolve(arena, &options, .@"asm"),
            .emit_implib = try options.emit_implib.resolve(arena, &options, .implib),
            .emit_llvm_ir = try options.emit_llvm_ir.resolve(arena, &options, .llvm_ir),
            .emit_llvm_bc = try options.emit_llvm_bc.resolve(arena, &options, .llvm_bc),
            .emit_docs = try options.emit_docs.resolve(arena, &options, .docs),
            .environ_map = options.environ_map,
        };

        errdefer {
            for (comp.windows_libs.keys()) |windows_lib| gpa.free(windows_lib);
            comp.windows_libs.deinit(gpa);
        }
        try comp.windows_libs.ensureUnusedCapacity(gpa, options.windows_lib_names.len);
        for (options.windows_lib_names) |windows_lib| comp.windows_libs.putAssumeCapacity(try gpa.dupe(u8, windows_lib), {});

        // Prevent some footguns by making the "any" fields of config reflect
        // the default Module settings.
        comp.config.any_unwind_tables = any_unwind_tables;
        comp.config.any_non_single_threaded = any_non_single_threaded;
        comp.config.any_sanitize_thread = any_sanitize_thread;
        comp.config.any_sanitize_c = any_sanitize_c;
        comp.config.any_fuzz = any_fuzz;

        // Initialize the `zcu` after the fields on `comp` have been initialized.
        if (opt_zcu) |zcu| zcu.init();

        const lf_open_opts: link.File.OpenOptions = .{
            .linker_script = options.linker_script,
            .z_nodelete = options.linker_z_nodelete,
            .z_notext = options.linker_z_notext,
            .z_defs = options.linker_z_defs,
            .z_origin = options.linker_z_origin,
            .z_nocopyreloc = options.linker_z_nocopyreloc,
            .z_now = options.linker_z_now,
            .z_relro = options.linker_z_relro,
            .z_common_page_size = options.linker_z_common_page_size,
            .z_max_page_size = options.linker_z_max_page_size,
            .lib_directories = options.lib_directories,
            .rpath_list = options.rpath_list,
            .symbol_wrap_set = options.symbol_wrap_set,
            .repro = options.linker_repro orelse (options.root_mod.optimize_mode != .debug),
            .allow_shlib_undefined = options.linker_allow_shlib_undefined,
            .bind_global_refs_locally = options.linker_bind_global_refs_locally orelse false,
            .compress_debug_sections = options.linker_compress_debug_sections orelse .none,
            .module_definition_file = options.linker_module_definition_file,
            .sort_section = options.linker_sort_section,
            .import_symbols = options.linker_import_symbols,
            .import_table = options.linker_import_table,
            .export_table = options.linker_export_table,
            .growable_table = options.linker_growable_table,
            .initial_memory = options.linker_initial_memory,
            .max_memory = options.linker_max_memory,
            .global_base = options.linker_global_base,
            .export_symbol_names = options.linker_export_symbol_names,
            .print_gc_sections = options.linker_print_gc_sections,
            .print_icf_sections = options.linker_print_icf_sections,
            .print_map = options.linker_print_map,
            .nmagic = options.linker_nmagic,
            .fatal_warnings = options.linker_fatal_warnings,
            .tsaware = options.linker_tsaware,
            .nxcompat = options.linker_nxcompat,
            .dynamicbase = options.linker_dynamicbase,
            .major_subsystem_version = options.major_subsystem_version,
            .minor_subsystem_version = options.minor_subsystem_version,
            .entry = options.entry,
            .stack_size = options.stack_size,
            .image_base = options.image_base,
            .version_script = options.version_script,
            .allow_undefined_version = options.linker_allow_undefined_version,
            .enable_new_dtags = options.linker_enable_new_dtags,
            .gc_sections = options.linker_gc_sections,
            .emit_relocs = options.link_emit_relocs,
            .soname = options.soname,
            .compatibility_version = options.compatibility_version,
            .build_id = build_id,
            .subsystem = options.subsystem,
            .hash_style = options.hash_style,
            .enable_link_snapshots = options.enable_link_snapshots,
            .install_name = options.install_name,
            .entitlements = options.entitlements,
            .pagezero_size = options.pagezero_size,
            .headerpad_size = options.headerpad_size,
            .headerpad_max_install_names = options.headerpad_max_install_names,
            .dead_strip_dylibs = options.dead_strip_dylibs,
            .force_load_objc = options.force_load_objc,
            .discard_local_symbols = options.discard_local_symbols,
            .pdb_source_path = options.pdb_source_path,
            .pdb_out_path = options.pdb_out_path,
            .entry_addr = null, // CLI does not expose this option (yet?)
            .object_host_name = "env",
        };

        switch (options.cache_mode) {
            .none => {
                const none = try arena.create(CacheUse.None);
                none.* = .{ .tmp_artifact_directory = null };
                comp.cache_use = .{ .none = none };
                if (comp.emit_bin) |path| {
                    comp.bin_file = link.File.open(arena, comp, .{
                        .root_dir = .cwd(),
                        .sub_path = path,
                    }, lf_open_opts) catch |err| {
                        return diag.fail(.{ .open_output_bin = err });
                    };
                }
            },
            .incremental => {
                // Options that are specific to zig source files, that cannot be
                // modified between incremental updates.
                var hash = cache.hash;

                // Synchronize with other matching comments: ZigOnlyHashStuff
                hash.add(use_llvm);
                hash.add(options.config.use_lib_llvm);
                hash.add(options.config.use_lld);
                hash.add(options.config.use_new_linker);
                hash.add(options.config.dll_export_fns);
                hash.add(options.config.is_test);
                hash.addListOfBytes(options.test_filters);
                hash.add(options.skip_linker_dependencies);
                //hash.add(options.emit_h != .no);
                hash.add(error_limit);

                try comp.addModuleTableToCacheHash(&hash);

                // In the case of incremental cache mode, this `artifact_directory`
                // is computed based on a hash of non-linker inputs, and it is where all
                // build artifacts are stored (even while in-progress).
                comp.digest = hash.peekBin();
                const digest = hash.final();

                const artifact_sub_dir = "o" ++ fs.path.sep_str ++ digest;
                var artifact_dir = options.dirs.local_cache.handle.createDirPathOpen(io, artifact_sub_dir, .{}) catch |err| {
                    return diag.fail(.{ .create_cache_path = .{ .which = .local, .sub = artifact_sub_dir, .err = err } });
                };
                errdefer artifact_dir.close(io);
                const artifact_directory: Cache.Directory = .{
                    .handle = artifact_dir,
                    .path = try options.dirs.local_cache.join(arena, &.{artifact_sub_dir}),
                };

                const incremental = try arena.create(CacheUse.Incremental);
                incremental.* = .{
                    .artifact_directory = artifact_directory,
                };
                comp.cache_use = .{ .incremental = incremental };

                if (comp.emit_bin) |cache_rel_path| {
                    const emit: Cache.Path = .{
                        .root_dir = artifact_directory,
                        .sub_path = cache_rel_path,
                    };
                    comp.bin_file = link.File.open(arena, comp, emit, lf_open_opts) catch |err| {
                        return diag.fail(.{ .open_output_bin = err });
                    };
                }
            },
            .whole => {
                // For whole cache mode, we don't know where to put outputs from the linker until
                // the final cache hash, which is available after the compilation is complete.
                //
                // Therefore, `comp.bin_file` is left `null` (already done) until `update`, where
                // it may find a cache hit, or else will use a temporary directory to hold output
                // artifacts.
                const whole = try arena.create(CacheUse.Whole);
                whole.* = .{
                    .lf_open_opts = lf_open_opts,
                    .cache_manifest = null,
                    .cache_manifest_mutex = .init,
                    .tmp_artifact_directory = null,
                    .lock = null,
                };
                comp.cache_use = .{ .whole = whole };
            },
        }
        break :comp comp;
    };
    errdefer comp.destroy();

    if (target.ofmt == .c) return comp;

    // Add a `CObject` for each `c_source_files`.
    try comp.c_objects.ensureTotalCapacity(gpa, options.c_source_files.len);
    for (options.c_source_files) |c_source_file| {
        const c_object = try gpa.create(CObject);
        errdefer gpa.destroy(c_object);

        c_object.* = .{
            .status = .{ .new = {} },
            .src = c_source_file,
        };
        comp.c_objects.appendAssumeCapacity(c_object);
    }

    // Add a `Win32Resource` for each `rc_source_files` and one for `manifest_file`.
    const win32_resource_count =
        options.rc_source_files.len + @intFromBool(options.manifest_file != null);
    if (win32_resource_count > 0) {
        dev.check(.win32_resource);
        try comp.win32_resources.ensureTotalCapacity(gpa, win32_resource_count);
        for (options.rc_source_files) |rc_source_file| {
            const win32_resource = try gpa.create(Win32Resource);
            errdefer gpa.destroy(win32_resource);

            win32_resource.* = .{
                .status = .{ .new = {} },
                .src = .{ .rc = rc_source_file },
            };
            comp.win32_resources.appendAssumeCapacity(win32_resource);
        }

        if (options.manifest_file) |manifest_path| {
            const win32_resource = try gpa.create(Win32Resource);
            errdefer gpa.destroy(win32_resource);

            win32_resource.* = .{
                .status = .{ .new = {} },
                .src = .{ .manifest = manifest_path },
            };
            comp.win32_resources.appendAssumeCapacity(win32_resource);
        }
    }

    if (comp.emit_bin != null) {
        if (!comp.skip_linker_dependencies) {
            // If we need to build libc for the target, add work items for it.
            // We go through the work queue so that building can be done in parallel.
            // If linking against host libc installation, instead queue up jobs
            // for loading those files in the linker.
            if (comp.config.link_libc and is_exe_or_dyn_lib) {
                if (comp.libc_installation) |lci| {
                    const basenames = LibCInstallation.CrtBasenames.get(.{
                        .target = target,
                        .link_libc = comp.config.link_libc,
                        .output_mode = comp.config.output_mode,
                        .link_mode = comp.config.link_mode,
                        .pie = comp.config.pie,
                    });
                    const paths = lci.resolveCrtPaths(arena, basenames, target) catch |err| switch (err) {
                        error.OutOfMemory => |e| return e,
                        error.LibCInstallationMissingCcDir => return diag.fail(.libc_installation_missing_cc_dir),
                        error.LibCInstallationMissingCrtDir => return diag.fail(.libc_installation_missing_crt_dir),
                    };

                    const field_names = @typeInfo(@TypeOf(paths)).@"struct".field_names;
                    try comp.oneshot_prelink_tasks.ensureUnusedCapacity(gpa, field_names.len + 1);
                    inline for (field_names) |field_name| {
                        if (@field(paths, field_name)) |path| {
                            comp.oneshot_prelink_tasks.appendAssumeCapacity(.{ .load_object = path });
                        }
                    }
                    // Loads the libraries provided by `target_util.libcFullLinkFlags(target)`.
                    comp.oneshot_prelink_tasks.appendAssumeCapacity(.load_host_libc);
                } else if (target.isDarwinLibC()) {
                    try comp.oneshot_prelink_tasks.appendSlice(gpa, &.{
                        .{ .load_tbd = .{
                            .root_dir = comp.dirs.zig_lib,
                            .sub_path = "libc" ++ fs.path.sep_str ++ "darwin" ++ fs.path.sep_str ++ "libSystem.tbd",
                        } },
                        .{ .load_darwin_sdk_settings = .{
                            .root_dir = comp.dirs.zig_lib,
                            .sub_path = "libc" ++ fs.path.sep_str ++ "darwin" ++ fs.path.sep_str ++ "SDKSettings.json",
                        } },
                    });
                    // TODO delete logic from MachO flush() and queue up tasks here instead.
                } else if (target.isMuslLibC()) {
                    if (!std.zig.target.canBuildLibC(target)) return diag.fail(.cross_libc_unavailable);

                    if (musl.needsCrt0(comp.config.output_mode, comp.config.link_mode, comp.config.pie)) |f| {
                        comp.oneshot_queued_jobs.musl_crt_file[@backingInt(f)] = true;
                    }
                    switch (comp.config.link_mode) {
                        .static => comp.oneshot_queued_jobs.musl_crt_file[@backingInt(musl.CrtFile.libc_a)] = true,
                        .dynamic => comp.oneshot_queued_jobs.musl_crt_file[@backingInt(musl.CrtFile.libc_so)] = true,
                    }
                } else if (target.isGnuLibC()) {
                    if (!std.zig.target.canBuildLibC(target)) return diag.fail(.cross_libc_unavailable);

                    if (glibc.needsCrt0(comp.config.output_mode)) |f| {
                        comp.oneshot_queued_jobs.glibc_crt_file[@backingInt(f)] = true;
                    }
                    comp.oneshot_queued_jobs.glibc_shared_objects = true;

                    comp.oneshot_queued_jobs.glibc_crt_file[@backingInt(glibc.CrtFile.libc_nonshared_a)] = true;
                } else if (target.isFreeBSDLibC()) {
                    if (!std.zig.target.canBuildLibC(target)) return diag.fail(.cross_libc_unavailable);

                    if (freebsd.needsCrt0(comp.config.output_mode)) |f| {
                        comp.oneshot_queued_jobs.freebsd_crt_file[@backingInt(f)] = true;
                    }

                    comp.oneshot_queued_jobs.freebsd_shared_objects = true;
                } else if (target.isNetBSDLibC()) {
                    if (!std.zig.target.canBuildLibC(target)) return diag.fail(.cross_libc_unavailable);

                    if (netbsd.needsCrt0(comp.config.output_mode)) |f| {
                        comp.oneshot_queued_jobs.netbsd_crt_file[@backingInt(f)] = true;
                    }

                    comp.oneshot_queued_jobs.netbsd_shared_objects = true;
                } else if (target.isOpenBSDLibC()) {
                    if (!std.zig.target.canBuildLibC(target)) return diag.fail(.cross_libc_unavailable);

                    if (openbsd.needsCrt0(comp.config.output_mode)) |f| {
                        comp.oneshot_queued_jobs.openbsd_crt_file[@backingInt(f)] = true;
                    }

                    comp.oneshot_queued_jobs.openbsd_shared_objects = true;
                } else if (target.isMinGW()) {
                    if (!std.zig.target.canBuildLibC(target)) return diag.fail(.cross_libc_unavailable);

                    const main_crt_file: mingw.CrtFile = if (is_dyn_lib) .dllcrt2_o else .crt2_o;
                    comp.oneshot_queued_jobs.mingw_crt_file[@backingInt(main_crt_file)] = true;
                    comp.oneshot_queued_jobs.mingw_crt_file[@backingInt(mingw.CrtFile.libmingw32_lib)] = true;

                    // When linking mingw-w64 there are some import libs we always need.
                    try comp.windows_libs.ensureUnusedCapacity(gpa, mingw.always_link_libs.len);
                    for (mingw.always_link_libs) |name| comp.windows_libs.putAssumeCapacity(try gpa.dupe(u8, name), {});
                } else {
                    return diag.fail(.cross_libc_unavailable);
                }
            }

            if (comp.wantBuildLibUnwindFromSource()) {
                comp.oneshot_queued_jobs.libunwind = true;
            }
            if (build_options.have_llvm and is_exe_or_dyn_lib and comp.config.link_libcpp) {
                comp.oneshot_queued_jobs.libcxx = true;
                comp.oneshot_queued_jobs.libcxxabi = true;
            }
            if (build_options.have_llvm and is_exe_or_dyn_lib and comp.config.any_sanitize_thread) {
                comp.oneshot_queued_jobs.libtsan = true;
            }

            switch (comp.compiler_rt_strat) {
                .none, .zcu => {},
                .lib => {
                    log.debug("queuing a job to build compiler_rt_lib", .{});
                    comp.oneshot_queued_jobs.compiler_rt_lib = true;
                },
                .obj => {
                    log.debug("queuing a job to build compiler_rt_obj", .{});
                    comp.oneshot_queued_jobs.compiler_rt_obj = true;
                },
            }

            switch (comp.ubsan_rt_strat) {
                .none, .zcu => {},
                .lib => {
                    log.debug("queuing a job to build ubsan_rt_lib", .{});
                    comp.oneshot_queued_jobs.ubsan_rt_lib = true;
                },
                .obj => {
                    log.debug("queuing a job to build ubsan_rt_obj", .{});
                    comp.oneshot_queued_jobs.ubsan_rt_obj = true;
                },
            }

            switch (comp.zigc_strat) {
                .none, .zcu => {},
                .lib => {
                    log.debug("queuing a job to build libzigc", .{});
                    comp.oneshot_queued_jobs.zigc_lib = true;
                },
                .obj => unreachable, // only available as a static library or inside an existing ZCU
            }

            if (is_exe_or_dyn_lib and comp.config.any_fuzz) {
                log.debug("queuing a job to build libfuzzer", .{});
                comp.oneshot_queued_jobs.fuzzer_lib = true;
            }
        }

        try comp.oneshot_prelink_tasks.append(gpa, .load_explicitly_provided);
    }
    log.debug("queued oneshot prelink tasks: {d}", .{comp.oneshot_prelink_tasks.items.len});
    return comp;
}

pub fn destroy(comp: *Compilation) void {
    const gpa = comp.gpa;
    const io = comp.io;

    if (comp.bin_file) |lf| lf.destroy();
    if (comp.zcu) |zcu| zcu.deinit();
    comp.cache_use.deinit(io);

    comp.c_object_work_queue.deinit(gpa);
    comp.win32_resource_work_queue.deinit(gpa);

    for (comp.windows_libs.keys()) |windows_lib| gpa.free(windows_lib);
    comp.windows_libs.deinit(gpa);

    {
        var it = comp.crt_files.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa, io);
        }
        comp.crt_files.deinit(gpa);
    }
    if (comp.libcxx_static_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.libcxxabi_static_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.libunwind_static_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.tsan_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.ubsan_rt_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.ubsan_rt_obj) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.zigc_static_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.compiler_rt_lib) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.compiler_rt_obj) |*crt_file| crt_file.deinit(gpa, io);
    if (comp.fuzzer_lib) |*crt_file| crt_file.deinit(gpa, io);

    if (comp.glibc_so_files) |*glibc_file| {
        glibc_file.deinit(gpa, io);
    }

    if (comp.freebsd_so_files) |*freebsd_file| {
        freebsd_file.deinit(gpa, io);
    }

    if (comp.netbsd_so_files) |*netbsd_file| {
        netbsd_file.deinit(gpa, io);
    }

    if (comp.openbsd_so_files) |*openbsd_file| {
        openbsd_file.deinit(gpa, io);
    }

    for (comp.c_objects.items) |c_object| {
        c_object.destroy(gpa, io);
    }
    comp.c_objects.deinit(gpa);

    for (comp.failed_c_objects.values()) |bundle| {
        bundle.destroy(gpa);
    }
    comp.failed_c_objects.deinit(gpa);

    for (comp.win32_resources.items) |win32_resource| {
        win32_resource.destroy(gpa, io);
    }
    comp.win32_resources.deinit(gpa);

    for (comp.failed_win32_resources.values()) |*bundle| {
        bundle.deinit(gpa);
    }
    comp.failed_win32_resources.deinit(gpa);

    if (comp.time_report) |*tr| tr.deinit(gpa);

    comp.link_diags.deinit();
    comp.oneshot_prelink_tasks.deinit(gpa);

    comp.clearMiscFailures();

    comp.cache_parent.deinit();
    comp.cache_parent.manifest_dir.close(io);
}

pub fn clearMiscFailures(comp: *Compilation) void {
    comp.alloc_failure_occurred = false;
    comp.link_diags.flags = .{};
    for (comp.misc_failures.values()) |*value| {
        value.deinit(comp.gpa);
    }
    comp.misc_failures.deinit(comp.gpa);
    comp.misc_failures = .{};
}

pub fn getTarget(comp: *const Compilation) *const Target {
    return &comp.root_mod.resolved_target.result;
}

/// Only legal to call when cache mode is incremental and a link file is present.
pub fn hotCodeSwap(
    comp: *Compilation,
    prog_node: std.Progress.Node,
    pid: std.process.Child.Id,
) !void {
    const lf = comp.bin_file.?;
    lf.child_pid = pid;
    try lf.makeWritable();
    try comp.update(prog_node);
    try lf.makeExecutable();
}

fn reset(comp: *Compilation, arena: std.mem.Allocator) Allocator.Error!void {
    const gpa = comp.gpa;
    const io = comp.io;

    comp.clearMiscFailures();
    comp.last_update_was_cache_hit = false;
    if (comp.time_report) |*tr| {
        tr.deinit(gpa);
        tr.* = .init;
    }
    if (comp.file_system_inputs) |file_system_inputs| file_system_inputs.clearRetainingCapacity();

    if (comp.zcu) |zcu| {
        zcu.skip_analysis_this_update = false;
        if (zcu.generation > 0) return;
        try zcu.reset(arena);
    }

    comp.windows_libs_num_done = 0;

    comp.queued_jobs = comp.oneshot_queued_jobs;

    {
        var it = comp.crt_files.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa, io);
        }
        comp.crt_files.clearRetainingCapacity();
    }
    if (comp.libcxx_static_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.libcxx_static_lib = null;
    }
    if (comp.libcxxabi_static_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.libcxxabi_static_lib = null;
    }
    if (comp.libunwind_static_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.libunwind_static_lib = null;
    }
    if (comp.tsan_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.tsan_lib = null;
    }
    if (comp.ubsan_rt_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.ubsan_rt_lib = null;
    }
    if (comp.ubsan_rt_obj) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.ubsan_rt_obj = null;
    }
    if (comp.zigc_static_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.zigc_static_lib = null;
    }
    if (comp.compiler_rt_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.compiler_rt_lib = null;
    }
    if (comp.compiler_rt_obj) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.compiler_rt_obj = null;
    }
    if (comp.fuzzer_lib) |*crt_file| {
        crt_file.deinit(gpa, io);
        comp.fuzzer_lib = null;
    }
    if (comp.glibc_so_files) |*glibc_file| {
        glibc_file.deinit(gpa, io);
        comp.glibc_so_files = null;
    }
    if (comp.freebsd_so_files) |*freebsd_file| {
        freebsd_file.deinit(gpa, io);
        comp.freebsd_so_files = null;
    }
    if (comp.netbsd_so_files) |*netbsd_file| {
        netbsd_file.deinit(gpa, io);
        comp.netbsd_so_files = null;
    }
    if (comp.openbsd_so_files) |*openbsd_file| {
        openbsd_file.deinit(gpa, io);
        comp.openbsd_so_files = null;
    }
    for (comp.failed_c_objects.values()) |bundle| bundle.destroy(comp.gpa);
    comp.failed_c_objects.clearRetainingCapacity();
    for (comp.failed_win32_resources.values()) |*bundle| bundle.deinit(comp.gpa);
    comp.failed_win32_resources.clearRetainingCapacity();
}

fn cleanupAfterUpdate(comp: *Compilation, tmp_dir_rand_int: u64) void {
    const io = comp.io;

    if (comp.bin_file) |lf| {
        lf.endProgress();
        comp.link_prog_node.end();
        comp.link_prog_node = .none;
        switch (comp.cache_use) {
            .none, .whole => {
                lf.destroy();
                comp.bin_file = null;
            },
            .incremental => {},
        }
    }
    switch (comp.cache_use) {
        .none => |none| if (none.tmp_artifact_directory) |*tmp_dir| {
            tmp_dir.handle.close(io);
            none.tmp_artifact_directory = null;
            if (dev.env == .bootstrap) {
                // zig1 uses `CacheMode.none`, but it doesn't need to know how to delete
                // temporary directories; it doesn't have a real cache directory anyway.
                return;
            }
            // Usually, we want to delete the temporary directory. However, if we are emitting
            // an unstripped Mach-O binary with the LLVM backend, then the temporary directory
            // contains the ZCU object file emitted by LLVM, which contains debug symbols not
            // replicated in the output binary (the output instead contains a reference to that
            // file which debug tooling can look through). So, in that particular case, we need
            // to keep this directory around so that the output binary can be debugged.
            if (comp.bin_file == null or comp.getTarget().ofmt != .macho or comp.config.debug_format == .strip) {
                const tmp_dir_sub_path = "tmp" ++ fs.path.sep_str ++ std.fmt.hex(tmp_dir_rand_int);
                comp.dirs.local_cache.handle.deleteTree(io, tmp_dir_sub_path) catch |err| {
                    log.warn("failed to delete temporary directory '{s}{c}{s}': {t}", .{
                        comp.dirs.local_cache.path orelse ".", fs.path.sep, tmp_dir_sub_path, err,
                    });
                };
            }
        },
        .incremental => {},
        .whole => |whole| {
            if (whole.cache_manifest) |man| {
                man.deinit();
                whole.cache_manifest = null;
            }
            if (whole.tmp_artifact_directory) |*tmp_dir| {
                tmp_dir.handle.close(io);
                whole.tmp_artifact_directory = null;
                const tmp_dir_sub_path = "tmp" ++ fs.path.sep_str ++ std.fmt.hex(tmp_dir_rand_int);
                comp.dirs.local_cache.handle.deleteTree(io, tmp_dir_sub_path) catch |err| {
                    log.warn("failed to delete temporary directory '{s}{c}{s}': {t}", .{
                        comp.dirs.local_cache.path orelse ".", fs.path.sep, tmp_dir_sub_path, err,
                    });
                };
            }
        },
    }
    if (!comp.config.incremental) {
        if (comp.zcu) |zcu| {
            if (zcu.llvm_object) |llvm_object| {
                llvm_object.deinit();
                zcu.llvm_object = null;
            }
        }
    }
}

pub const UpdateError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
};

/// Detect changes to source files, perform semantic analysis, and update the output files.
pub fn update(comp: *Compilation, main_progress_node: std.Progress.Node) UpdateError!void {
    const tracy_frame = tracy.namedFrame(comp.root_name);
    defer tracy_frame.end();

    const gpa = comp.gpa;
    const io = comp.io;

    // This arena is scoped to this one update.
    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    try comp.reset(arena);

    var tmp_dir_rand_int: u64 = undefined;
    var man: Cache.Manifest = undefined;
    defer cleanupAfterUpdate(comp, tmp_dir_rand_int);

    // If using the whole caching strategy, we check for *everything* up front, including
    // C source files.
    log.debug("Compilation.update for {s}, CacheMode.{t}", .{ comp.root_name, comp.cache_use });
    switch (comp.cache_use) {
        .none => |none| {
            assert(none.tmp_artifact_directory == null);
            none.tmp_artifact_directory = d: {
                io.random(@ptrCast(&tmp_dir_rand_int));
                const tmp_dir_sub_path = "tmp" ++ fs.path.sep_str ++ std.fmt.hex(tmp_dir_rand_int);
                const path = try comp.dirs.local_cache.join(arena, &.{tmp_dir_sub_path});
                const handle = comp.dirs.local_cache.handle.createDirPathOpen(io, tmp_dir_sub_path, .{}) catch |err| {
                    return comp.setMiscFailure(.open_output, "failed to create output directory {q}: {t}", .{
                        path, err,
                    });
                };
                break :d .{ .path = path, .handle = handle };
            };
        },
        .incremental => {},
        .whole => |whole| {
            assert(comp.bin_file == null);
            // We are about to obtain this lock, so here we give other processes a chance first.
            whole.releaseLock(io);

            man = comp.cache_parent.obtain();
            whole.cache_manifest = &man;
            try addNonIncrementalStuffToCacheManifest(comp, &man);

            // Under `--time-report`, ignore cache hits; do the work anyway for those juicy numbers.
            const ignore_hit = comp.time_report != null;

            if (ignore_hit) {
                // We're going to do the work regardless of whether this is a hit or a miss.
                man.want_shared_lock = false;
            }

            var diag: Cache.Manifest.CheckDiagnostic = undefined;
            const status = man.check(&diag, main_progress_node) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                error.CacheCheckFailed => {
                    return comp.setMiscFailure(.check_whole_cache, "checking cache failed: {f}", .{diag.fmt(&man)});
                },
            };
            log.debug("{s} whole cache {f} ignore_hit={}", .{ comp.root_name, status.fmt(&man), ignore_hit });
            if (status == .hit and !ignore_hit) {
                // In this case the cache hit contains the full set of file system inputs. Nice!
                if (comp.file_system_inputs) |buf| try man.populateFileSystemInputs(buf);
                if (comp.parent_whole_cache) |pwc| {
                    try pwc.mutex.lock(io);
                    defer pwc.mutex.unlock(io);
                    try pwc.manifest.addDiscoveredManifest(&man, pwc.prefix_map);
                }

                comp.last_update_was_cache_hit = true;
                const bin_digest = man.hitDigest();

                comp.digest = bin_digest;

                assert(whole.lock == null);
                whole.lock = man.toOwnedLock();
                return;
            }

            if (ignore_hit) {
                // Okay, now set this back so that `Manifest.finalize` will downgrade our lock later.
                man.want_shared_lock = true;
            }

            // Compile the artifacts to a temporary directory.
            whole.tmp_artifact_directory = d: {
                io.random(@ptrCast(&tmp_dir_rand_int));
                const tmp_dir_sub_path = "tmp" ++ fs.path.sep_str ++ std.fmt.hex(tmp_dir_rand_int);
                const path = try comp.dirs.local_cache.join(arena, &.{tmp_dir_sub_path});
                const handle = comp.dirs.local_cache.handle.createDirPathOpen(io, tmp_dir_sub_path, .{}) catch |err| {
                    return comp.setMiscFailure(.open_output, "failed to create output directory '{s}': {t}", .{ path, err });
                };
                break :d .{ .path = path, .handle = handle };
            };
            if (comp.emit_bin) |sub_path| {
                const emit: Cache.Path = .{
                    .root_dir = whole.tmp_artifact_directory.?,
                    .sub_path = sub_path,
                };
                comp.bin_file = link.File.createEmpty(arena, comp, emit, whole.lf_open_opts) catch |err| {
                    return comp.setMiscFailure(.open_output, "failed to open output file '{f}': {t}", .{ emit, err });
                };
            }
        },
    }

    // From this point we add a preliminary set of file system inputs that
    // affects both incremental and whole cache mode. For incremental cache
    // mode, the long-lived compiler state will track additional file system
    // inputs discovered after this point. For whole cache mode, we rely on
    // these inputs to make it past AstGen, and once there, we can rely on
    // learning file system inputs from the Cache object.

    // For compiling C objects, we rely on the cache hash system to avoid duplicating work.
    // Add a Job for each C object.
    if (comp.bin_file != null and comp.bin_file.?.post_prelink) {
        assert(comp.config.incremental);
        // TODO: this indicates that we are using incremental compilation and this is not the first
        // incremental update. The incremental linkers do not (currently?) support updating C inputs
        // incrementally. The frontend needs to learn to trigger a full rebuild if a C link input
        // changes. For now, to avoid crashing the linker in this case, don't kick off C object
        // updates if we've done prelink already. https://codeberg.org/ziglang/zig/issues/32081
    } else {
        try comp.c_object_work_queue.ensureUnusedCapacity(gpa, comp.c_objects.items.len);
        for (comp.c_objects.items) |c_object| {
            comp.c_object_work_queue.pushBackAssumeCapacity(c_object);
            try comp.appendFileSystemInput(try .fromUnresolved(arena, &comp.dirs, &.{c_object.src.src_path}));
        }
    }

    for (comp.link_inputs) |input| {
        const path = input.path();
        try comp.appendFileSystemInput(try .fromUnresolved(arena, &comp.dirs, &.{
            path.root_dir.path orelse ".",
            path.sub_path,
        }));
    }

    // For compiling Win32 resources, we rely on the cache hash system to avoid duplicating work.
    // Add a Job for each Win32 resource file.
    try comp.win32_resource_work_queue.ensureUnusedCapacity(gpa, comp.win32_resources.items.len);
    for (comp.win32_resources.items) |win32_resource| {
        comp.win32_resource_work_queue.pushBackAssumeCapacity(win32_resource);
        switch (win32_resource.src) {
            .rc => |f| {
                try comp.appendFileSystemInput(try .fromUnresolved(arena, &comp.dirs, &.{f.src_path}));
            },
            .manifest => {},
        }
    }

    if (comp.zcu) |zcu| {
        assert(zcu.cur_analysis_timer == null);

        // TODO: doing this in `resolveReferences` later could avoid adding inputs for dead embedfiles. Investigate!
        for (zcu.embed_table.keys()) |embed_file| {
            try comp.appendFileSystemInput(embed_file.path);
        }
    }

    // The linker progress node is set up here instead of in `performAllTheWork`, because
    // we also want it around during `flush`.
    if (comp.bin_file) |lf| {
        // mirrors logic in `Compilation.flush`:
        // Always: linker flush
        var initial_estimated_total: usize = 1;
        const llvm = if (comp.zcu) |zcu| zcu.llvm_object != null else false;
        // For llvm: "LLVM Emit Object" and "Parse Object" with the zcu object
        if (llvm) {
            initial_estimated_total += 2;
        }
        // Prelink
        if (!lf.post_prelink or llvm) {
            initial_estimated_total += 1;
        }

        comp.link_prog_node = main_progress_node.start("Linking", initial_estimated_total);
        lf.startProgress(comp.link_prog_node);
    }

    try comp.performAllTheWork(main_progress_node, arena);

    if (comp.zcu) |zcu| {
        const active = zcu.acquire();
        defer active.release();
        const pt = active.pt;

        assert(zcu.cur_analysis_timer == null);

        if (!zcu.skip_analysis_this_update) {
            if (comp.config.is_test) {
                // The `test_functions` decl has been intentionally postponed until now,
                // at which point we must populate it with the list of test functions that
                // have been discovered and not filtered out.
                try pt.populateTestFunctions();
            }

            link.updateErrorData(pt);

            try pt.processExports();
        }

        try zcu.dumpStats(arena);
    }

    if (comp.link_depfile) |depfile_path| if (comp.bin_file) |lf| {
        assert(comp.file_system_inputs != null);
        comp.createDepFile(depfile_path, lf.emit) catch |err|
            comp.setMiscFailure(.link_depfile, "writing linker dependency file failed: {t}", .{err});
    };

    if (comp.anyErrors()) {
        // Skip flushing and keep source files loaded for error reporting.
        return;
    }

    if (comp.zcu == null and comp.config.output_mode == .Obj and comp.c_objects.items.len == 1) {
        // This is `zig build-obj foo.c`. We can emit asm and LLVM IR/bitcode.
        const c_obj_path = comp.c_objects.items[0].status.success.object_path;
        if (comp.emit_asm) |path| try comp.emitFromCObject(arena, c_obj_path, ".s", path);
        if (comp.emit_llvm_ir) |path| try comp.emitFromCObject(arena, c_obj_path, ".ll", path);
        if (comp.emit_llvm_bc) |path| try comp.emitFromCObject(arena, c_obj_path, ".bc", path);
    }

    switch (comp.cache_use) {
        .none, .incremental => try comp.flush(arena),
        .whole => |whole| {
            if (comp.file_system_inputs) |buf| try man.populateFileSystemInputs(buf);
            if (comp.parent_whole_cache) |pwc| {
                try pwc.mutex.lock(io);
                defer pwc.mutex.unlock(io);
                try pwc.manifest.addDiscoveredManifest(&man, pwc.prefix_map);
            }

            const bin_digest = man.missDigest();
            const hex_digest = Cache.binToHex(bin_digest);

            // Work around windows `AccessDenied` if any files within this
            // directory are open by closing and reopening the file handles.
            const need_writable_dance: enum { no, lf_only, lf_and_debug } = w: {
                if (builtin.os.tag == .windows) {
                    if (comp.bin_file) |lf| {
                        // We cannot just call `makeExecutable` as it makes a false
                        // assumption that we have a file handle open only when linking
                        // an executable file. This used to be true when our linkers
                        // were incapable of emitting relocatables and static archive.
                        // Now that they are capable, we need to unconditionally close
                        // the file handle and re-open it in the follow up call to
                        // `makeWritable`.
                        if (lf.file) |f| {
                            f.close(io);
                            lf.file = null;

                            if (lf.closeDebugInfo()) break :w .lf_and_debug;
                            break :w .lf_only;
                        }
                    }
                }
                break :w .no;
            };

            // Rename the temporary directory into place.
            // Close tmp dir and link.File to avoid open handle during rename.
            whole.tmp_artifact_directory.?.handle.close(io);
            whole.tmp_artifact_directory = null;
            const s = fs.path.sep_str;
            const tmp_dir_sub_path = "tmp" ++ s ++ std.fmt.hex(tmp_dir_rand_int);
            const o_sub_path = "o" ++ s ++ hex_digest;
            renameTmpIntoCache(io, comp.dirs.local_cache, tmp_dir_sub_path, o_sub_path) catch |err| {
                return comp.setMiscFailure(
                    .rename_results,
                    "failed to rename compilation results ('{f}{s}') into local cache ('{f}{s}'): {t}",
                    .{
                        comp.dirs.local_cache, tmp_dir_sub_path,
                        comp.dirs.local_cache, o_sub_path,
                        err,
                    },
                );
            };
            comp.digest = bin_digest;

            // The linker flush functions need to know the final output path
            // for debug info purposes because executable debug info contains
            // references object file paths.
            if (comp.bin_file) |lf| {
                lf.emit = .{
                    .root_dir = comp.dirs.local_cache,
                    .sub_path = try fs.path.join(arena, &.{ o_sub_path, comp.emit_bin.? }),
                };
                const result: (link.File.OpenError || error{HotSwapUnavailableOnHostOperatingSystem})!void = switch (need_writable_dance) {
                    .no => {},
                    .lf_only => lf.makeWritable(),
                    .lf_and_debug => res: {
                        lf.makeWritable() catch |err| break :res err;
                        lf.reopenDebugInfo() catch |err| break :res err;
                    },
                };
                result catch |err| {
                    return comp.setMiscFailure(
                        .rename_results,
                        "failed to re-open renamed compilation results ('{f}{s}'): {t}",
                        .{ comp.dirs.local_cache, o_sub_path, err },
                    );
                };
            }

            try comp.flush(arena);

            // Calling `flush` may have produced errors, in which case the
            // cache manifest must not be written.
            if (comp.anyErrors()) return;

            // Release the lock and close the file before writing the manifest.
            // This avoids the potential of another process getting a cache hit and
            // trying to spawn a process with it while there's still an open fd to it.
            if (comp.bin_file) |lf| {
                lf.releaseLock();
                if (lf.file) |f| {
                    f.close(io);
                    lf.file = null;
                }
            }

            // Failure here only means an unnecessary cache miss.
            man.finalize() catch |err| log.warn("failed to write cache manifest: {t}", .{err});

            assert(whole.lock == null);
            whole.lock = man.toOwnedLock();
        },
    }
}

/// Thread-safe. Assumes that `comp.mutex` is *not* already held by the caller.
pub fn appendFileSystemInput(comp: *Compilation, path: Compilation.Path) Allocator.Error!void {
    const gpa = comp.gpa;
    const io = comp.io;
    const fsi = comp.file_system_inputs orelse return;
    const prefixes = comp.cache_parent.prefixes();

    const want_prefix_dir: Cache.Directory = switch (path.root) {
        .zig_lib => comp.dirs.zig_lib,
        .global_cache => comp.dirs.global_cache,
        .local_cache => comp.dirs.local_cache,
        .build_root => comp.dirs.build_root,
        .none => .cwd(),
    };
    const prefix: u8 = for (prefixes, 1..) |prefix_dir, i| {
        if (prefix_dir.eql(want_prefix_dir)) {
            break @intCast(i);
        }
    } else std.debug.panic(
        "missing prefix directory {t} ('{f}') for {q}",
        .{ path.root, want_prefix_dir, path.sub_path },
    );

    // There may be concurrent calls to this function from C object workers and/or the main thread.
    comp.mutex.lockUncancelable(io);
    defer comp.mutex.unlock(io);

    try fsi.ensureUnusedCapacity(gpa, path.sub_path.len + 3);
    if (fsi.items.len > 0) fsi.appendAssumeCapacity(0);
    fsi.appendAssumeCapacity(prefix);
    fsi.appendSliceAssumeCapacity(path.sub_path);
}

fn resolveEmitPath(comp: *Compilation, path: []const u8) Cache.Path {
    return .{
        .root_dir = switch (comp.cache_use) {
            .none => .cwd(),
            .incremental => |i| i.artifact_directory,
            .whole => |w| w.tmp_artifact_directory.?,
        },
        .sub_path = path,
    };
}
/// Like `resolveEmitPath`, but for calling during `flush`. The returned `Cache.Path` may reference
/// memory from `arena`, and may reference `path` itself.
/// If `kind == .temp`, then the returned path will be in a temporary or cache directory. This is
/// useful for intermediate files, such as the ZCU object file emitted by the LLVM backend.
pub fn resolveEmitPathFlush(
    comp: *Compilation,
    arena: Allocator,
    kind: enum { temp, artifact },
    path: []const u8,
) Allocator.Error!Cache.Path {
    switch (comp.cache_use) {
        .none => |none| return .{
            .root_dir = switch (kind) {
                .temp => none.tmp_artifact_directory.?,
                .artifact => .cwd(),
            },
            .sub_path = path,
        },
        .incremental, .whole => return .{
            .root_dir = comp.dirs.local_cache,
            .sub_path = try fs.path.join(arena, &.{
                "o",
                &Cache.binToHex(comp.digest.?),
                path,
            }),
        },
    }
}

fn flush(comp: *Compilation, arena: Allocator) (Io.Cancelable || Allocator.Error)!void {
    const io = comp.io;
    const gpa = comp.gpa;
    const tid: Zcu.PerThread.Id = .acquire(io);
    defer tid.release(io);
    if (comp.zcu) |zcu| {
        if (zcu.llvm_object) |llvm_object| {
            const want_libllvm_emit: bool =
                zcu.llvm_object_basename != null or
                comp.emit_asm != null or
                comp.emit_llvm_ir != null or
                comp.emit_llvm_bc != null or
                debugLogScopeEnabled("opt-llvm-ir");

            // `var` so that we can set it to `&.{}` later if we free the bitcode early.
            var llvm_bitcode: []const u32 = bitcode: {
                const active = zcu.activate(tid);
                defer active.deactivate();
                break :bitcode llvm_object.flush(active.pt, .{
                    .ir_out_path = if (comp.getTarget().ofmt == .llvmir) comp.bin_file.?.emit else null,
                    .bc_out_path = if (comp.getTarget().ofmt == .llvmbc) comp.bin_file.?.emit else null,
                    .want_bitcode = want_libllvm_emit,
                }) catch |err| switch (err) {
                    error.AlreadyReported => return,
                    else => |e| return e,
                };
            };
            defer gpa.free(llvm_bitcode);

            const llvm_triple: [:0]u8 = triple: {
                const slice = llvm_object.builder.target_triple.slice(&llvm_object.builder).?;
                break :triple try gpa.dupeSentinel(u8, slice, 0);
            };
            defer gpa.free(llvm_triple);

            // At this point we've emitted the IR/bitcode, so unless we're using incremental (where
            // we need to preserve state for future updates), we are allowed to free `llvm_object`.
            // We want to do this if possible because it can sometimes significantly reduce peak RSS
            // during LLVM emit.
            if (!comp.config.incremental) {
                llvm_object.deinit();
                zcu.llvm_object = null;
            }

            if (!want_libllvm_emit) return;

            if (!build_options.have_llvm or !comp.config.use_lib_llvm) {
                comp.link_diags.addError("emitting without libllvm not implemented", .{});
                return;
            }

            const sub_prog_node = comp.link_prog_node.start("LLVM Emit Object", 0);
            defer sub_prog_node.end();

            var timer = comp.startTimer();
            defer if (timer.finish(io)) |ns| {
                comp.mutex.lockUncancelable(io);
                defer comp.mutex.unlock(io);
                comp.time_report.?.stats.real_ns_llvm_emit = ns;
            };

            const llvm_context, const llvm_module = libllvm.loadGeneratedBitcode(
                comp,
                llvm_bitcode,
            ) catch |err| switch (err) {
                error.AlreadyReported => return,
                else => |e| return e,
            };
            defer llvm_context.dispose();

            // At this point we're done with the raw bitcode, so free it now. Like before, we are
            // doing this to minimize peak RSS during LLVM emit.
            gpa.free(llvm_bitcode);
            llvm_bitcode = &.{};

            const zcu_obj_path: ?Cache.Path = if (zcu.llvm_object_basename) |basename| path: {
                break :path try comp.resolveEmitPathFlush(arena, .temp, basename);
            } else null;

            libllvm.emit(comp, llvm_context, llvm_module, .{
                .llvm_triple = llvm_triple,
                .bin_path = p: {
                    const p = zcu_obj_path orelse break :p null;
                    break :p try p.toStringZ(arena);
                },
                .asm_path = p: {
                    const raw = comp.emit_asm orelse break :p null;
                    const p = try comp.resolveEmitPathFlush(arena, .artifact, raw);
                    break :p try p.toStringZ(arena);
                },
                .opt_ir_path = p: {
                    const raw = comp.emit_llvm_ir orelse break :p null;
                    const p = try comp.resolveEmitPathFlush(arena, .artifact, raw);
                    break :p try p.toStringZ(arena);
                },
                .opt_bc_path = p: {
                    const raw = comp.emit_llvm_bc orelse break :p null;
                    const p = try comp.resolveEmitPathFlush(arena, .artifact, raw);
                    break :p try p.toStringZ(arena);
                },
            }) catch |err| switch (err) {
                error.AlreadyReported => return,
                else => |e| return e,
            };

            if (zcu_obj_path) |path| {
                // Tell the linker backend about the ZCU object emitted by LLVM.
                link.doPrelinkTask(comp, .{ .load_object = path });
                // `link.Queue` has not called `prelink` because it knew we would want to send that
                // final link input. It is *our* responsibility to call `prelink` now we're done.
                comp.bin_file.?.prelink() catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    error.AlreadyReported => return,
                };
            } else {
                return;
            }
        }
    }
    if (comp.bin_file) |lf| {
        var timer = comp.startTimer();
        defer if (timer.finish(io)) |ns| {
            comp.mutex.lockUncancelable(io);
            defer comp.mutex.unlock(io);
            comp.time_report.?.stats.real_ns_link_flush = ns;
        };
        // This is needed before reading the error flags.
        lf.flush(arena, tid, comp.link_prog_node) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            error.AlreadyReported => return,
        };
    }
}

/// This function is called by the frontend before flush(). It communicates that
/// `options.bin_file.emit` directory needs to be renamed from
/// `[zig-cache]/tmp/[random]` to `[zig-cache]/o/[digest]`.
/// The frontend would like to simply perform a file system rename, however,
/// some linker backends care about the file paths of the objects they are linking.
/// So this function call tells linker backends to rename the paths of object files
/// to observe the new directory path.
/// Linker backends which do not have this requirement can fall back to the simple
/// implementation at the bottom of this function.
/// This function is only called when CacheMode is `whole`.
fn renameTmpIntoCache(
    io: Io,
    cache_directory: Cache.Directory,
    tmp_dir_sub_path: []const u8,
    o_sub_path: []const u8,
) !void {
    var seen_eaccess = false;
    while (true) {
        Io.Dir.rename(
            cache_directory.handle,
            tmp_dir_sub_path,
            cache_directory.handle,
            o_sub_path,
            io,
        ) catch |err| switch (err) {
            // On Windows, rename fails with `AccessDenied` rather than `PathAlreadyExists`.
            // See https://github.com/ziglang/zig/issues/8362
            error.AccessDenied => switch (builtin.os.tag) {
                .windows => {
                    if (seen_eaccess) return error.AccessDenied;
                    seen_eaccess = true;
                    try cache_directory.handle.deleteTree(io, o_sub_path);
                    continue;
                },
                else => return error.AccessDenied,
            },
            error.DirNotEmpty => {
                try cache_directory.handle.deleteTree(io, o_sub_path);
                continue;
            },
            error.FileNotFound => {
                try cache_directory.handle.createDirPath(io, "o");
                continue;
            },
            else => |e| return e,
        };
        break;
    }
}

/// This is only observed at compile-time and used to emit a compile error
/// to remind the programmer to update multiple related pieces of code that
/// are in different locations. Bump this number when adding or deleting
/// anything from the link cache manifest.
pub const link_hash_implementation_version = 14;

fn addModuleTableToCacheHash(comp: *Compilation, hash: *Cache.HashHelper) Allocator.Error!void {
    const gpa = comp.gpa;
    var mods: std.array_hash_map.Auto(*Module, void) = .empty;
    defer mods.deinit(gpa);

    try mods.putNoClobber(gpa, comp.root_mod, {});
    if (comp.zcu) |zcu| try mods.put(gpa, zcu.main_mod, {});

    var mod_index: usize = 0;
    while (mod_index < mods.count()) : (mod_index += 1) {
        const mod = mods.keys()[mod_index];

        // No need to hash the actual file contents here because it is
        // redundant with the logic in `PerThread.update` which iterates over
        // `zcu.alive_files` and adds those files discovered via `@import` to
        // the whole cache manifest.
        cache_helpers.addModule(hash, mod);
        hash.add(mod.root.root);
        hash.addBytes(mod.root.sub_path);
        hash.addBytes(mod.root_src_path);
        hash.addListOfBytes(mod.deps.keys());

        for (mod.deps.values()) |dep_mod| try mods.put(gpa, dep_mod, {});
    }
}

fn addNonIncrementalStuffToCacheManifest(comp: *Compilation, man: *Cache.Manifest) !void {
    comptime assert(link_hash_implementation_version == 14);

    try comp.addModuleTableToCacheHash(&man.hash);

    if (comp.zcu) |zcu| {
        // Synchronize with other matching comments: ZigOnlyHashStuff
        man.hash.addListOfBytes(zcu.test_filters);
        //man.hash.add(zcu.emit_h != .no);
        man.hash.add(zcu.error_limit);
    }

    try link.hashInputs(man, comp.link_inputs);

    for (comp.c_objects.items) |c_object| {
        _ = try man.addInputPath(.initCwd(c_object.src.src_path), .{});
        man.hash.addOptional(c_object.src.ext);
        man.hash.addListOfBytes(c_object.src.extra_flags);
    }

    for (comp.win32_resources.items) |win32_resource| {
        switch (win32_resource.src) {
            .rc => |rc_src| {
                _ = try man.addInputPath(.initCwd(rc_src.src_path), .{});
                man.hash.addListOfBytes(rc_src.extra_flags);
            },
            .manifest => |manifest_path| {
                _ = try man.addInputPath(.initCwd(manifest_path), .{});
            },
        }
    }

    man.hash.add(comp.config.use_llvm);
    man.hash.add(comp.config.use_lib_llvm);
    man.hash.add(comp.config.use_lld);
    man.hash.add(comp.config.use_new_linker);
    man.hash.add(comp.config.is_test);
    man.hash.add(comp.config.import_memory);
    man.hash.add(comp.config.export_memory);
    man.hash.add(comp.config.shared_memory);
    man.hash.add(comp.config.dll_export_fns);
    man.hash.add(comp.config.rdynamic);

    man.hash.addOptionalBytes(comp.sysroot);
    man.hash.addOptional(comp.version);
    man.hash.add(comp.link_eh_frame_hdr);
    man.hash.add(comp.skip_linker_dependencies);
    man.hash.add(comp.compiler_rt_strat);
    man.hash.add(comp.ubsan_rt_strat);
    man.hash.add(comp.zigc_strat);
    man.hash.add(comp.rc_includes);
    man.hash.addListOfBytes(comp.force_undefined_symbols.keys());
    man.hash.add(comp.framework_dirs.len);
    for (comp.framework_dirs) |framework_dir| {
        man.hash.addBytes(framework_dir.path orelse ".");
    }
    man.hash.addListOfBytes(comp.windows_libs.keys());

    man.hash.addListOfBytes(comp.global_cc_argv);

    const opts = comp.cache_use.whole.lf_open_opts;

    try man.addInputPathOptional(opts.linker_script, .{});
    try man.addInputPathOptional(opts.version_script, .{});
    man.hash.add(opts.allow_undefined_version);
    man.hash.addOptional(opts.enable_new_dtags);

    man.hash.addOptional(opts.stack_size);
    man.hash.addOptional(opts.image_base);
    man.hash.addOptional(opts.gc_sections);
    man.hash.add(opts.emit_relocs);
    const target = &comp.root_mod.resolved_target.result;
    if (target.ofmt == .macho or target.ofmt == .coff) {
        // TODO remove this, libraries need to be resolved by the frontend. this is already
        // done by ELF.
        for (opts.lib_directories) |lib_directory| man.hash.addOptionalBytes(lib_directory.path);
    }
    man.hash.addListOfBytes(opts.rpath_list);
    man.hash.addListOfBytes(opts.symbol_wrap_set.keys());
    if (comp.config.link_libc) {
        LibCInstallation.addToHash(comp.libc_installation, &man.hash, target.abi);
        man.hash.addOptionalBytes(target.dynamic_linker.get());
    }
    man.hash.add(opts.repro);
    man.hash.addOptional(opts.allow_shlib_undefined);
    man.hash.add(opts.bind_global_refs_locally);

    const EntryTag = @typeInfo(link.File.OpenOptions.Entry).@"union".tag_type.?;
    man.hash.add(@as(EntryTag, opts.entry));
    switch (opts.entry) {
        .default, .disabled, .enabled => {},
        .named => |name| man.hash.addBytes(name),
    }

    // ELF specific stuff
    man.hash.add(opts.z_nodelete);
    man.hash.add(opts.z_notext);
    man.hash.add(opts.z_defs);
    man.hash.add(opts.z_origin);
    man.hash.add(opts.z_nocopyreloc);
    man.hash.add(opts.z_now);
    man.hash.add(opts.z_relro);
    man.hash.add(opts.z_common_page_size orelse 0);
    man.hash.add(opts.z_max_page_size orelse 0);
    man.hash.add(opts.hash_style);
    man.hash.add(opts.compress_debug_sections);
    man.hash.addOptional(opts.sort_section);
    man.hash.addOptionalBytes(opts.soname);
    man.hash.add(opts.build_id);

    // WASM specific stuff
    man.hash.addOptional(opts.initial_memory);
    man.hash.addOptional(opts.max_memory);
    man.hash.addOptional(opts.global_base);
    man.hash.addListOfBytes(opts.export_symbol_names);
    man.hash.add(opts.import_symbols);
    man.hash.add(opts.import_table);
    man.hash.add(opts.export_table);
    man.hash.add(opts.growable_table);

    // Mach-O specific stuff
    try man.addInputPathOptional(opts.entitlements, .{});
    man.hash.addOptional(opts.pagezero_size);
    man.hash.addOptional(opts.headerpad_size);
    man.hash.add(opts.headerpad_max_install_names);
    man.hash.add(opts.dead_strip_dylibs);
    man.hash.add(opts.force_load_objc);
    man.hash.add(opts.discard_local_symbols);
    man.hash.addOptional(opts.compatibility_version);
    man.hash.addOptionalBytes(opts.install_name);

    // COFF specific stuff
    man.hash.addOptional(opts.subsystem);
    man.hash.add(opts.tsaware);
    man.hash.add(opts.nxcompat);
    man.hash.add(opts.dynamicbase);
    man.hash.addOptional(opts.major_subsystem_version);
    man.hash.addOptional(opts.minor_subsystem_version);
    man.hash.addOptionalBytes(opts.pdb_source_path);
    man.hash.addOptionalBytes(opts.module_definition_file);
}

fn emitFromCObject(
    comp: *Compilation,
    arena: Allocator,
    c_obj_path: Cache.Path,
    new_ext: []const u8,
    unresolved_emit_path: []const u8,
) Allocator.Error!void {
    const io = comp.io;
    // The dirname and stem (i.e. everything but the extension), of the sub path of the C object.
    // We'll append `new_ext` to it to get the path to the right thing (asm, LLVM IR, etc).
    const c_obj_dir_and_stem: []const u8 = p: {
        const p = c_obj_path.sub_path;
        const ext_len = fs.path.extension(p).len;
        break :p p[0 .. p.len - ext_len];
    };
    const src_path: Cache.Path = .{
        .root_dir = c_obj_path.root_dir,
        .sub_path = try arena.print("{s}{s}", .{ c_obj_dir_and_stem, new_ext }),
    };
    const emit_path = comp.resolveEmitPath(unresolved_emit_path);

    Io.Dir.copyFile(
        src_path.root_dir.handle,
        src_path.sub_path,
        emit_path.root_dir.handle,
        emit_path.sub_path,
        io,
        .{},
    ) catch |err| log.err("unable to copy '{f}' to '{f}': {t}", .{ src_path, emit_path, err });
}

/// Having the file open for writing is problematic as far as executing the
/// binary is concerned. This will remove the write flag, or close the file,
/// or whatever is needed so that it can be executed.
/// After this, one must call `makeFileWritable` before calling `update`.
pub fn makeBinFileExecutable(comp: *Compilation) !void {
    if (!dev.env.supports(.make_executable)) return;
    const lf = comp.bin_file orelse return;
    return lf.makeExecutable();
}

pub fn makeBinFileWritable(comp: *Compilation) !void {
    const lf = comp.bin_file orelse return;
    if (lf.canMakeExecutable())
        try lf.makeWritable();
}

const Header = extern struct {
    intern_pool: extern struct {
        thread_count: u32,
        src_hash_deps_len: u32,
        nav_val_deps_len: u32,
        nav_ty_deps_len: u32,
        type_layout_deps_len: u32,
        struct_defaults_deps_len: u32,
        func_ies_deps_len: u32,
        source_file_deps_len: u32,
        embed_file_deps_len: u32,
        namespace_deps_len: u32,
        namespace_name_deps_len: u32,
        first_dependency_len: u32,
        dep_entries_len: u32,
        free_dep_entries_len: u32,
    },

    const PerThread = extern struct {
        intern_pool: extern struct {
            items_len: u32,
            extra_len: u32,
            limbs_len: u32,
            strings_len: u32,
            string_bytes_len: u32,
            tracked_insts_len: u32,
            files_len: u32,
        },
    };
};

/// Note that all state that is included in the cache hash namespace is *not*
/// saved, such as the target and most CLI flags. A cache hit will only occur
/// when subsequent compiler invocations use the same set of flags.
pub fn saveState(comp: *Compilation) !void {
    dev.check(.incremental);

    const lf = comp.bin_file orelse return;

    const gpa = comp.gpa;
    const io = comp.io;

    var bufs: std.ArrayList([]const u8) = .empty;
    defer bufs.deinit(gpa);

    var pt_headers: std.ArrayList(Header.PerThread) = .empty;
    defer pt_headers.deinit(gpa);

    if (comp.zcu) |zcu| {
        const ip = &zcu.intern_pool;
        const header: Header = .{
            .intern_pool = .{
                .thread_count = @intCast(ip.locals.len),
                .src_hash_deps_len = @intCast(ip.src_hash_deps.count()),
                .nav_val_deps_len = @intCast(ip.nav_val_deps.count()),
                .nav_ty_deps_len = @intCast(ip.nav_ty_deps.count()),
                .type_layout_deps_len = @intCast(ip.type_layout_deps.count()),
                .struct_defaults_deps_len = @intCast(ip.struct_defaults_deps.count()),
                .func_ies_deps_len = @intCast(ip.func_ies_deps.count()),
                .source_file_deps_len = @intCast(ip.source_file_deps.count()),
                .embed_file_deps_len = @intCast(ip.embed_file_deps.count()),
                .namespace_deps_len = @intCast(ip.namespace_deps.count()),
                .namespace_name_deps_len = @intCast(ip.namespace_name_deps.count()),
                .first_dependency_len = @intCast(ip.first_dependency.count()),
                .dep_entries_len = @intCast(ip.dep_entries.items.len),
                .free_dep_entries_len = @intCast(ip.free_dep_entries.items.len),
            },
        };

        try pt_headers.ensureTotalCapacityPrecise(gpa, header.intern_pool.thread_count);
        for (ip.locals) |*local| pt_headers.appendAssumeCapacity(.{
            .intern_pool = .{
                .items_len = @intCast(local.mutate.items.len),
                .extra_len = @intCast(local.mutate.extra.len),
                .limbs_len = @intCast(local.mutate.limbs.len),
                .strings_len = @intCast(local.mutate.strings.len),
                .string_bytes_len = @intCast(local.mutate.string_bytes.len),
                .tracked_insts_len = @intCast(local.mutate.tracked_insts.len),
                .files_len = @intCast(local.mutate.files.len),
            },
        });

        try bufs.ensureTotalCapacityPrecise(gpa, 26 + 9 * pt_headers.items.len);
        addBuf(&bufs, mem.asBytes(&header));
        addBuf(&bufs, @ptrCast(pt_headers.items));

        addBuf(&bufs, @ptrCast(ip.src_hash_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.src_hash_deps.values()));
        addBuf(&bufs, @ptrCast(ip.nav_val_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.nav_val_deps.values()));
        addBuf(&bufs, @ptrCast(ip.nav_ty_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.nav_ty_deps.values()));
        addBuf(&bufs, @ptrCast(ip.type_layout_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.type_layout_deps.values()));
        addBuf(&bufs, @ptrCast(ip.struct_defaults_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.struct_defaults_deps.values()));
        addBuf(&bufs, @ptrCast(ip.func_ies_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.func_ies_deps.values()));
        addBuf(&bufs, @ptrCast(ip.source_file_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.source_file_deps.values()));
        addBuf(&bufs, @ptrCast(ip.embed_file_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.embed_file_deps.values()));
        addBuf(&bufs, @ptrCast(ip.namespace_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.namespace_deps.values()));
        addBuf(&bufs, @ptrCast(ip.namespace_name_deps.keys()));
        addBuf(&bufs, @ptrCast(ip.namespace_name_deps.values()));

        addBuf(&bufs, @ptrCast(ip.first_dependency.keys()));
        addBuf(&bufs, @ptrCast(ip.first_dependency.values()));
        addBuf(&bufs, @ptrCast(ip.dep_entries.items));
        addBuf(&bufs, @ptrCast(ip.free_dep_entries.items));

        for (ip.locals, pt_headers.items) |*local, pt_header| {
            if (pt_header.intern_pool.limbs_len > 0) {
                addBuf(&bufs, @ptrCast(local.shared.limbs.view().items(.@"0")[0..pt_header.intern_pool.limbs_len]));
            }
            if (pt_header.intern_pool.extra_len > 0) {
                addBuf(&bufs, @ptrCast(local.shared.extra.view().items(.@"0")[0..pt_header.intern_pool.extra_len]));
            }
            if (pt_header.intern_pool.items_len > 0) {
                addBuf(&bufs, @ptrCast(local.shared.items.view().items(.data)[0..pt_header.intern_pool.items_len]));
                addBuf(&bufs, @ptrCast(local.shared.items.view().items(.tag)[0..pt_header.intern_pool.items_len]));
            }
            if (pt_header.intern_pool.strings_len > 0) {
                addBuf(&bufs, @ptrCast(local.shared.strings.view().items(.@"0")[0..pt_header.intern_pool.strings_len]));
            }
            if (pt_header.intern_pool.string_bytes_len > 0) {
                addBuf(&bufs, local.shared.string_bytes.view().items(.@"0")[0..pt_header.intern_pool.string_bytes_len]);
            }
            if (pt_header.intern_pool.tracked_insts_len > 0) {
                addBuf(&bufs, @ptrCast(local.shared.tracked_insts.view().items(.@"0")[0..pt_header.intern_pool.tracked_insts_len]));
            }
            if (pt_header.intern_pool.files_len > 0) {
                addBuf(&bufs, @ptrCast(local.shared.files.view().items(.bin_digest)[0..pt_header.intern_pool.files_len]));
                addBuf(&bufs, @ptrCast(local.shared.files.view().items(.root_type)[0..pt_header.intern_pool.files_len]));
            }
        }

        //// TODO: compilation errors
        //// TODO: namespaces
        //// TODO: decls
    }

    // linker state
    switch (lf.tag) {
        .elf => {},
        .elf2 => {
            const elf = lf.cast(.elf2).?;
            try bufs.ensureUnusedCapacity(gpa, 3);
            addBuf(&bufs, @ptrCast(elf.mf.nodes.items));
            addBuf(&bufs, @ptrCast(&elf.mf.free_ni));
            addBuf(&bufs, @ptrCast(elf.mf.large.items));
        },
        .wasm => {
            const wasm = lf.cast(.wasm).?;
            const is_obj = comp.config.output_mode == .Obj;
            try bufs.ensureUnusedCapacity(gpa, 85);
            addBuf(&bufs, wasm.string_bytes.items);
            // TODO make it well-defined memory layout
            //addBuf(&bufs, @ptrCast(wasm.objects.items));
            addBuf(&bufs, @ptrCast(wasm.func_types.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_function_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_function_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.object_functions.items));
            addBuf(&bufs, @ptrCast(wasm.object_global_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_global_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.object_globals.items));
            addBuf(&bufs, @ptrCast(wasm.object_table_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_table_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.object_tables.items));
            addBuf(&bufs, @ptrCast(wasm.object_memory_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_memory_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.object_memories.items));
            addBuf(&bufs, @ptrCast(wasm.object_relocations.items(.tag)));
            addBuf(&bufs, @ptrCast(wasm.object_relocations.items(.offset)));
            // TODO handle the union safety field
            //addBuf(&bufs, @ptrCast(wasm.object_relocations.items(.pointee)));
            addBuf(&bufs, @ptrCast(wasm.object_relocations.items(.addend)));
            addBuf(&bufs, @ptrCast(wasm.object_init_funcs.items));
            addBuf(&bufs, @ptrCast(wasm.object_data_segments.items));
            addBuf(&bufs, @ptrCast(wasm.object_datas.items));
            addBuf(&bufs, @ptrCast(wasm.object_data_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_data_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.object_custom_segments.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_custom_segments.values()));
            // TODO make it well-defined memory layout
            // addBuf(&bufs, @ptrCast(wasm.object_comdats.items));
            addBuf(&bufs, @ptrCast(wasm.object_relocations_table.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_relocations_table.values()));
            addBuf(&bufs, @ptrCast(wasm.object_comdat_symbols.items(.kind)));
            addBuf(&bufs, @ptrCast(wasm.object_comdat_symbols.items(.index)));
            addBuf(&bufs, @ptrCast(wasm.zcu_relocations.items(.tag)));
            addBuf(&bufs, @ptrCast(wasm.zcu_relocations.items(.offset)));
            // TODO handle the union safety field
            //addBuf(&bufs, @ptrCast(wasm.zcu_relocations.items(.pointee)));
            addBuf(&bufs, @ptrCast(wasm.zcu_relocations.items(.addend)));
            addBuf(&bufs, @ptrCast(wasm.uav_fixups.items));
            addBuf(&bufs, @ptrCast(wasm.nav_fixups.items));
            addBuf(&bufs, @ptrCast(wasm.func_table_fixups.items));
            if (is_obj) {
                addBuf(&bufs, @ptrCast(wasm.navs_obj.keys()));
                addBuf(&bufs, @ptrCast(wasm.navs_obj.values()));
                addBuf(&bufs, @ptrCast(wasm.uavs_obj.keys()));
                addBuf(&bufs, @ptrCast(wasm.uavs_obj.values()));
            } else {
                addBuf(&bufs, @ptrCast(wasm.navs_exe.keys()));
                addBuf(&bufs, @ptrCast(wasm.navs_exe.values()));
                addBuf(&bufs, @ptrCast(wasm.uavs_exe.keys()));
                addBuf(&bufs, @ptrCast(wasm.uavs_exe.values()));
            }
            addBuf(&bufs, @ptrCast(wasm.overaligned_uavs.keys()));
            addBuf(&bufs, @ptrCast(wasm.overaligned_uavs.values()));
            addBuf(&bufs, @ptrCast(wasm.zcu_funcs.keys()));
            // TODO handle the union safety field
            // addBuf(&bufs, @ptrCast(wasm.zcu_funcs.values()));
            addBuf(&bufs, @ptrCast(wasm.nav_exports.keys()));
            addBuf(&bufs, @ptrCast(wasm.nav_exports.values()));
            addBuf(&bufs, @ptrCast(wasm.uav_exports.keys()));
            addBuf(&bufs, @ptrCast(wasm.uav_exports.values()));
            addBuf(&bufs, @ptrCast(wasm.imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.missing_exports.keys()));
            addBuf(&bufs, @ptrCast(wasm.function_exports.keys()));
            addBuf(&bufs, @ptrCast(wasm.function_exports.values()));
            addBuf(&bufs, @ptrCast(wasm.hidden_function_exports.keys()));
            addBuf(&bufs, @ptrCast(wasm.hidden_function_exports.values()));
            addBuf(&bufs, @ptrCast(wasm.global_exports.items));
            addBuf(&bufs, @ptrCast(wasm.functions.keys()));
            addBuf(&bufs, @ptrCast(wasm.function_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.function_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.data_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.data_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.data_segments.keys()));
            addBuf(&bufs, @ptrCast(wasm.globals.keys()));
            addBuf(&bufs, @ptrCast(wasm.global_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.global_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.tables.keys()));
            addBuf(&bufs, @ptrCast(wasm.table_imports.keys()));
            addBuf(&bufs, @ptrCast(wasm.table_imports.values()));
            addBuf(&bufs, @ptrCast(wasm.zcu_indirect_function_set.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_indirect_function_import_set.keys()));
            addBuf(&bufs, @ptrCast(wasm.object_indirect_function_set.keys()));
            addBuf(&bufs, @ptrCast(wasm.mir_instructions.items(.tag)));
            // TODO handle the union safety field
            //addBuf(&bufs, @ptrCast(wasm.mir_instructions.items(.data)));
            addBuf(&bufs, @ptrCast(wasm.mir_extra.items));
            addBuf(&bufs, @ptrCast(wasm.mir_locals.items));
            addBuf(&bufs, @ptrCast(wasm.tag_name_bytes.items));
            addBuf(&bufs, @ptrCast(wasm.tag_name_offs.items));

            // TODO add as header fields
            // entry_resolution: FunctionImport.Resolution
            // function_exports_len: u32
            // global_exports_len: u32
            // functions_end_prelink: u32
            // globals_end_prelink: u32
            // error_name_table_ref_count: u32
            // tag_name_table_ref_count: u32
            // any_tls_relocs: bool
            // any_passive_inits: bool
        },
        else => log.err("TODO implement saving linker state for {s}", .{@tagName(lf.tag)}),
    }

    var basename_buf: [255]u8 = undefined;
    const basename = std.mem.print(&basename_buf, "{s}.zcs", .{
        comp.root_name,
    }) catch o: {
        basename_buf[basename_buf.len - 4 ..].* = ".zcs".*;
        break :o &basename_buf;
    };

    // Using an atomic file prevents a crash or power failure from corrupting
    // the previous incremental compilation state.
    var af = try lf.emit.root_dir.handle.createFileAtomic(io, basename, .{ .replace = true });
    defer af.deinit(io);

    var write_buffer: [1024]u8 = undefined;
    var file_writer = af.file.writer(io, &write_buffer);
    try file_writer.interface.writeVecAll(bufs.items);
    try file_writer.interface.flush();
    try af.replace(io);
}

fn addBuf(list: *std.ArrayList([]const u8), buf: []const u8) void {
    if (buf.len == 0) return;
    list.appendAssumeCapacity(buf);
}

/// This function is temporally single-threaded.
pub fn getAllErrorsAlloc(comp: *Compilation) Allocator.Error!ErrorBundle {
    const gpa = comp.gpa;
    const io = comp.io;

    var bundle: ErrorBundle.Wip = try .init(gpa);
    defer bundle.deinit();

    for (comp.failed_c_objects.values()) |diag_bundle| {
        try diag_bundle.addToErrorBundle(io, &bundle);
    }

    for (comp.failed_win32_resources.values()) |error_bundle| {
        try bundle.addBundleAsRoots(error_bundle);
    }

    for (comp.link_diags.lld.items) |lld_error| {
        const notes_len = @as(u32, @intCast(lld_error.context_lines.len));

        try bundle.addRootErrorMessage(.{
            .msg = try bundle.addString(lld_error.msg),
            .notes_len = notes_len,
        });
        const notes_start = try bundle.reserveNotes(notes_len);
        for (notes_start.., lld_error.context_lines) |note, context_line| {
            bundle.extra.items[note] = @backingInt(bundle.addErrorMessageAssumeCapacity(.{
                .msg = try bundle.addString(context_line),
            }));
        }
    }
    for (comp.misc_failures.values()) |*value| {
        try bundle.addRootErrorMessage(.{
            .msg = try bundle.addString(value.msg),
            .notes_len = if (value.children) |b| b.errorMessageCount() else 0,
        });
        if (value.children) |b| try bundle.addBundleAsNotes(b);
    }
    if (comp.alloc_failure_occurred or comp.link_diags.flags.alloc_failure_occurred) {
        try bundle.addRootErrorMessage(.{
            .msg = try bundle.addString("memory allocation failure"),
        });
    }

    if (comp.zcu) |zcu| zcu_errors: {
        if (zcu.illegal_module_root) |mod| {
            try bundle.addRootErrorMessage(.{
                .msg = try bundle.printString(
                    "this compiler implementation does not support using '{f}/{s}' as the root of module '{s}'",
                    .{ mod.root.fmt(comp), mod.root_src_path, mod.fully_qualified_name },
                ),
                .notes_len = 0,
            });
        }
        if (zcu.multi_module_err != null) {
            try zcu.addFileInMultipleModulesError(&bundle);
            break :zcu_errors;
        }
        for (zcu.failed_imports.items) |failed| {
            assert(zcu.alive_files.contains(failed.file_index)); // otherwise it wouldn't have been added
            const file = zcu.fileByIndex(failed.file_index);
            const tree = file.getTree(zcu) catch |err| {
                try unableToLoadZcuFile(zcu, &bundle, file, err);
                continue;
            };
            const start = tree.tokenStart(failed.import_token);
            const end = start + tree.tokenSlice(failed.import_token).len;
            const loc = std.zig.findLineColumn(tree.source, start);
            try bundle.addRootErrorMessage(.{
                .msg = switch (failed.kind) {
                    .file_outside_module_root => try bundle.addString("import of file outside module path"),
                    .illegal_zig_import => try bundle.addString("this compiler implementation does not allow importing files from this directory"),
                },
                .src_loc = try bundle.addSourceLocation(.{
                    .src_path = try bundle.printString("{f}", .{file.path.fmt(comp)}),
                    .span_start = start,
                    .span_main = start,
                    .span_end = @intCast(end),
                    .line = @intCast(loc.line),
                    .column = @intCast(loc.column),
                    .source_line = try bundle.addString(loc.source_line),
                }),
                .notes_len = 0,
            });
        }

        // Before iterating `failed_files`, we need to sort it into a consistent order so that error
        // messages appear consistently despite different ordering from the AstGen worker pool. File
        // paths are a great key for this sort! We are using sorting the `ArrayHashMap` itself to
        // make sure it reindexes; that's important because these entries need to be retained for
        // future updates.
        const FileSortCtx = struct {
            zcu: *Zcu,
            failed_files_keys: []const Zcu.File.Index,
            pub fn lessThan(ctx: @This(), lhs_index: usize, rhs_index: usize) bool {
                const lhs_path = ctx.zcu.fileByIndex(ctx.failed_files_keys[lhs_index]).path;
                const rhs_path = ctx.zcu.fileByIndex(ctx.failed_files_keys[rhs_index]).path;
                if (lhs_path.root != rhs_path.root) return @backingInt(lhs_path.root) < @backingInt(rhs_path.root);
                return std.mem.order(u8, lhs_path.sub_path, rhs_path.sub_path).compare(.lt);
            }
        };
        zcu.failed_files.sort(@as(FileSortCtx, .{
            .zcu = zcu,
            .failed_files_keys = zcu.failed_files.keys(),
        }));

        for (zcu.failed_files.keys(), zcu.failed_files.values()) |file_index, error_msg| {
            if (!zcu.alive_files.contains(file_index)) continue;
            const file = zcu.fileByIndex(file_index);
            const is_retryable = switch (file.status) {
                .retryable_failure => true,
                .success, .astgen_failure => false,
                .never_loaded => unreachable,
            };
            if (error_msg) |msg| {
                assert(is_retryable);
                try addWholeFileError(zcu, &bundle, file_index, msg);
            } else {
                assert(!is_retryable);
                // AstGen/ZoirGen succeeded with errors. Note that this may include AST errors.
                // Tree must be loaded.
                _ = file.getTree(zcu) catch |err| {
                    try unableToLoadZcuFile(zcu, &bundle, file, err);
                    continue;
                };
                const path = try gpa.print("{f}", .{file.path.fmt(comp)});
                defer gpa.free(path);
                if (file.zir != null) {
                    try bundle.addZirErrorMessages(file.zir.?, file.tree.?, file.source.?, path);
                } else if (file.zoir != null) {
                    try bundle.addZoirErrorMessages(file.zoir.?, file.tree.?, file.source.?, path);
                } else {
                    // Either Zir or Zoir must have been loaded.
                    unreachable;
                }
            }
        }
        if (zcu.skip_analysis_this_update) break :zcu_errors;
        var sorted_failed_analysis: std.array_hash_map.Auto(InternPool.AnalUnit, *Zcu.ErrorMsg).DataList.Slice = s: {
            const SortOrder = struct {
                zcu: *Zcu,
                errors: []const *Zcu.ErrorMsg,
                pub fn lessThan(ctx: @This(), lhs_index: usize, rhs_index: usize) bool {
                    return Zcu.ErrorMsg.order(
                        ctx.errors[lhs_index],
                        ctx.errors[rhs_index],
                        ctx.zcu,
                    ).compare(.lt);
                }
            };

            // We can't directly sort `zcu.failed_analysis.entries`, because that would leave the map
            // in an invalid state, and we need it intact for future incremental updates. The amount
            // of data here is only as large as the number of analysis errors, so just dupe it all.
            var entries = try zcu.failed_analysis.entries.clone(gpa);
            errdefer entries.deinit(gpa);

            entries.sort(SortOrder{
                .zcu = zcu,
                .errors = entries.items(.value),
            });
            break :s entries.slice();
        };
        defer sorted_failed_analysis.deinit(gpa);
        var added_any_analysis_error = false;
        for (sorted_failed_analysis.items(.key), sorted_failed_analysis.items(.value)) |anal_unit, error_msg| {
            if (comp.config.incremental) {
                const refs = try zcu.resolveReferences();
                if (!refs.contains(anal_unit)) continue;
            }

            std.log.scoped(.zcu).debug("analysis error '{s}' reported from unit '{f}'", .{
                error_msg.msg, zcu.fmtAnalUnit(anal_unit),
            });

            try addModuleErrorMsg(zcu, &bundle, error_msg.*, added_any_analysis_error);
            added_any_analysis_error = true;
        }
        try zcu.addDependencyLoopErrors(&bundle);
        for (zcu.failed_codegen.values()) |error_msg| {
            try addModuleErrorMsg(zcu, &bundle, error_msg.*, false);
        }
        for (zcu.failed_types.values()) |error_msg| {
            try addModuleErrorMsg(zcu, &bundle, error_msg.*, false);
        }
        for (zcu.failed_exports.values()) |value| {
            try addModuleErrorMsg(zcu, &bundle, value.*, false);
        }

        const actual_error_count = zcu.intern_pool.global_error_set.getNamesFromMainThread().len;
        if (actual_error_count > zcu.error_limit) {
            try bundle.addRootErrorMessage(.{
                .msg = try bundle.printString("ZCU used more errors than possible: used {d}, max {d}", .{
                    actual_error_count, zcu.error_limit,
                }),
                .notes_len = 1,
            });
            const notes_start = try bundle.reserveNotes(1);
            bundle.extra.items[notes_start] = @backingInt(bundle.addErrorMessageAssumeCapacity(.{
                .msg = try bundle.printString("use '--error-limit {d}' to increase limit", .{
                    actual_error_count,
                }),
            }));
        }
    }

    if (bundle.root_list.items.len == 0) {
        if (comp.link_diags.flags.no_entry_point_found) {
            try bundle.addRootErrorMessage(.{
                .msg = try bundle.addString("no entry point found"),
            });
        }
    }

    if (comp.link_diags.flags.missing_libc) {
        try bundle.addRootErrorMessage(.{
            .msg = try bundle.addString("libc not available"),
            .notes_len = 2,
        });
        const notes_start = try bundle.reserveNotes(2);
        bundle.extra.items[notes_start + 0] = @backingInt(bundle.addErrorMessageAssumeCapacity(.{
            .msg = try bundle.addString("run 'zig libc -h' to learn about libc installations"),
        }));
        bundle.extra.items[notes_start + 1] = @backingInt(bundle.addErrorMessageAssumeCapacity(.{
            .msg = try bundle.addString("run 'zig targets' to see the targets for which zig can always provide libc"),
        }));
    }

    try comp.link_diags.addMessagesToBundle(&bundle, comp.bin_file);

    const compile_log_text: []const u8 = compile_log_text: {
        const zcu = comp.zcu orelse break :compile_log_text "";
        if (zcu.skip_analysis_this_update) break :compile_log_text "";
        if (zcu.compile_logs.count() == 0) break :compile_log_text "";

        // If there are no other errors, we include a "found compile log statement" error.
        // Otherwise, we just show the compile log output, with no error.
        const include_compile_log_sources = bundle.root_list.items.len == 0;

        const refs = try zcu.resolveReferences();

        var messages: std.ArrayList(Zcu.ErrorMsg) = .empty;
        defer messages.deinit(gpa);
        for (zcu.compile_logs.keys(), zcu.compile_logs.values()) |logging_unit, compile_log| {
            if (!refs.contains(logging_unit)) continue;
            try messages.append(gpa, .{
                .src_loc = compile_log.src(),
                .msg = "", // populated later, but must be valid for `sort` call below
                .notes = &.{},
                // We actually clear this later for most of these, but we populate
                // this field for now to avoid having to allocate more data to track
                // which compile log text this corresponds to.
                .reference_trace_root = logging_unit.toOptional(),
            });
        }

        if (messages.items.len == 0) break :compile_log_text "";

        // Okay, there *are* referenced compile logs. Sort them into a consistent order.

        std.mem.sort(Zcu.ErrorMsg, messages.items, zcu, struct {
            fn lessThan(zcu_inner: *Zcu, lhs: Zcu.ErrorMsg, rhs: Zcu.ErrorMsg) bool {
                return Zcu.ErrorMsg.order(&lhs, &rhs, zcu_inner).compare(.lt);
            }
        }.lessThan);

        var log_text: std.ArrayList(u8) = .empty;
        defer log_text.deinit(gpa);

        // Index 0 will be the root message; the rest will be notes.
        // Only the actual message, i.e. index 0, will retain its reference trace.
        try appendCompileLogLines(&log_text, zcu, messages.items[0].reference_trace_root.unwrap().?);
        messages.items[0].notes = messages.items[1..];
        messages.items[0].msg = "found compile log statement";
        for (messages.items[1..]) |*note| {
            try appendCompileLogLines(&log_text, zcu, note.reference_trace_root.unwrap().?);
            note.reference_trace_root = .none; // notes don't have reference traces
            note.msg = "also here";
        }

        // We don't actually include the error here if `!include_compile_log_sources`.
        // The sorting above was still necessary, though, to get `log_text` in the right order.
        if (include_compile_log_sources) {
            try addModuleErrorMsg(zcu, &bundle, messages.items[0], false);
        }

        break :compile_log_text try log_text.toOwnedSlice(gpa);
    };
    defer gpa.free(compile_log_text);

    // TODO: eventually, this should be behind `std.debug.runtime_safety`. But right now, this is a
    // very common way for incremental compilation bugs to manifest, so let's always check it.
    if (comp.zcu) |zcu| if (comp.config.incremental and bundle.root_list.items.len == 0) {
        for (zcu.transitive_failed_analysis.keys()) |failed_unit| {
            const refs = try zcu.resolveReferences();
            var ref = refs.get(failed_unit) orelse continue;
            // This AU is referenced and has a transitive compile error, meaning it referenced something with a compile error.
            // However, we haven't reported any such error.
            // This is a compiler bug.
            print_ctx: {
                const stderr = std.debug.lockStderr(&.{}).terminal();
                defer std.debug.unlockStderr();
                const w = stderr.writer;
                w.writeAll("referenced transitive analysis errors, but none actually emitted\n") catch break :print_ctx;
                w.print("{f} [transitive failure]\n", .{zcu.fmtAnalUnit(failed_unit)}) catch break :print_ctx;
                while (ref) |r| {
                    w.print("referenced by: {f}{s}\n", .{
                        zcu.fmtAnalUnit(r.referencer),
                        if (zcu.transitive_failed_analysis.contains(r.referencer)) " [transitive failure]" else "",
                    }) catch break :print_ctx;
                    ref = refs.get(r.referencer).?;
                }
            }
            if (comp.debugIncremental()) {
                std.debug.print("skipping compiler panic to allow incremental debug server usage", .{});
                try bundle.addRootErrorMessage(.{
                    .msg = try bundle.addString("compiler bug: referenced transitive analysis errors, but none actually emitted"),
                });
            } else {
                @panic("referenced transitive analysis errors, but none actually emitted");
            }
        }
    };

    return bundle.toOwnedBundle(compile_log_text);
}

/// Writes all compile log lines belonging to `logging_unit` into `log_text` using `zcu.gpa`.
fn appendCompileLogLines(log_text: *std.ArrayList(u8), zcu: *Zcu, logging_unit: InternPool.AnalUnit) Allocator.Error!void {
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    var opt_line_idx = zcu.compile_logs.get(logging_unit).?.first_line.toOptional();
    while (opt_line_idx.unwrap()) |line_idx| {
        const line = line_idx.get(zcu).*;
        opt_line_idx = line.next;
        const line_slice = line.data.toSlice(ip);
        try log_text.ensureUnusedCapacity(gpa, line_slice.len + 1);
        log_text.appendSliceAssumeCapacity(line_slice);
        log_text.appendAssumeCapacity('\n');
    }
}

pub fn anyErrors(comp: *Compilation) bool {
    var errors = comp.getAllErrorsAlloc() catch return true;
    defer errors.deinit(comp.gpa);
    return errors.errorMessageCount() > 0;
}

pub const ErrorNoteHashContext = struct {
    eb: *const ErrorBundle.Wip,

    pub fn hash(ctx: ErrorNoteHashContext, key: ErrorBundle.ErrorMessage) u32 {
        var hasher = std.hash.Wyhash.init(0);
        const eb = ctx.eb.tmpBundle();

        hasher.update(eb.nullTerminatedString(key.msg));
        if (key.src_loc != .none) {
            const src = eb.getSourceLocation(key.src_loc);
            hasher.update(eb.nullTerminatedString(src.src_path));
            std.hash.autoHash(&hasher, src.line);
            std.hash.autoHash(&hasher, src.column);
            std.hash.autoHash(&hasher, src.span_main);
        }

        return @as(u32, @truncate(hasher.final()));
    }

    pub fn eql(
        ctx: ErrorNoteHashContext,
        a: ErrorBundle.ErrorMessage,
        b: ErrorBundle.ErrorMessage,
        b_index: usize,
    ) bool {
        _ = b_index;
        const eb = ctx.eb.tmpBundle();
        const msg_a = eb.nullTerminatedString(a.msg);
        const msg_b = eb.nullTerminatedString(b.msg);
        if (!mem.eql(u8, msg_a, msg_b)) return false;

        if (a.src_loc == .none and b.src_loc == .none) return true;
        if (a.src_loc == .none or b.src_loc == .none) return false;
        const src_a = eb.getSourceLocation(a.src_loc);
        const src_b = eb.getSourceLocation(b.src_loc);

        const src_path_a = eb.nullTerminatedString(src_a.src_path);
        const src_path_b = eb.nullTerminatedString(src_b.src_path);

        return mem.eql(u8, src_path_a, src_path_b) and
            src_a.line == src_b.line and
            src_a.column == src_b.column and
            src_a.span_main == src_b.span_main;
    }
};

const default_reference_trace_len = 2;
pub fn addModuleErrorMsg(
    zcu: *Zcu,
    eb: *ErrorBundle.Wip,
    module_err_msg: Zcu.ErrorMsg,
    /// If `-freference-trace` is not specified, we only want to show the one reference trace.
    /// So, this is whether we have already emitted an error with a reference trace.
    already_added_error: bool,
) Allocator.Error!void {
    const gpa = eb.gpa;
    const err_src_loc = module_err_msg.src_loc.upgrade(zcu);
    const err_source = err_src_loc.file_scope.getSource(zcu) catch |err| {
        return unableToLoadZcuFile(zcu, eb, err_src_loc.file_scope, err);
    };
    const err_span = err_src_loc.span(zcu) catch |err| {
        return unableToLoadZcuFile(zcu, eb, err_src_loc.file_scope, err);
    };
    const err_loc = std.zig.findLineColumn(err_source, err_span.main);

    var ref_traces: std.ArrayList(ErrorBundle.ReferenceTrace) = .empty;
    defer ref_traces.deinit(gpa);

    if (module_err_msg.reference_trace_root.unwrap()) |root| {
        const frame_limit: u32 = zcu.comp.reference_trace orelse refs: {
            if (already_added_error) break :refs 0;
            break :refs default_reference_trace_len;
        };
        try zcu.populateReferenceTrace(root, frame_limit, eb, &ref_traces);
    }

    const src_loc = try eb.addSourceLocation(.{
        .src_path = try eb.printString("{f}", .{err_src_loc.file_scope.path.fmt(zcu.comp)}),
        .span_start = err_span.start,
        .span_main = err_span.main,
        .span_end = err_span.end,
        .line = @intCast(err_loc.line),
        .column = @intCast(err_loc.column),
        .source_line = try eb.addString(err_loc.source_line),
        .reference_trace_len = @intCast(ref_traces.items.len),
    });

    for (ref_traces.items) |rt| {
        try eb.addReferenceTrace(rt);
    }

    // De-duplicate error notes. The main use case in mind for this is
    // too many "note: called from here" notes when eval branch quota is reached.
    var notes: std.array_hash_map.Custom(ErrorBundle.ErrorMessage, void, ErrorNoteHashContext, true) = .empty;
    defer notes.deinit(gpa);

    var last_note_loc: ?std.zig.Loc = null;
    for (module_err_msg.notes) |module_note| {
        const note_src_loc = module_note.src_loc.upgrade(zcu);
        const source = note_src_loc.file_scope.getSource(zcu) catch |err| {
            return unableToLoadZcuFile(zcu, eb, note_src_loc.file_scope, err);
        };
        const span = note_src_loc.span(zcu) catch |err| {
            return unableToLoadZcuFile(zcu, eb, note_src_loc.file_scope, err);
        };
        const loc = std.zig.findLineColumn(source, span.main);

        const omit_source_line = loc.eql(err_loc) or (last_note_loc != null and loc.eql(last_note_loc.?));
        last_note_loc = loc;

        const gop = try notes.getOrPutContext(gpa, .{
            .msg = try eb.addString(module_note.msg),
            .src_loc = try eb.addSourceLocation(.{
                .src_path = try eb.printString("{f}", .{note_src_loc.file_scope.path.fmt(zcu.comp)}),
                .span_start = span.start,
                .span_main = span.main,
                .span_end = span.end,
                .line = @intCast(loc.line),
                .column = @intCast(loc.column),
                .source_line = if (omit_source_line) 0 else try eb.addString(loc.source_line),
            }),
        }, .{ .eb = eb });
        if (gop.found_existing) {
            gop.key_ptr.count += 1;
        }
    }

    const notes_len: u32 = @intCast(notes.entries.len);

    try eb.addRootErrorMessage(.{
        .msg = try eb.addString(module_err_msg.msg),
        .src_loc = src_loc,
        .notes_len = notes_len,
    });

    const notes_start = try eb.reserveNotes(notes_len);

    for (notes_start.., notes.keys()) |i, note| {
        eb.extra.items[i] = @backingInt(eb.addErrorMessageAssumeCapacity(note));
    }
}

fn addWholeFileError(
    zcu: *Zcu,
    eb: *ErrorBundle.Wip,
    file_index: Zcu.File.Index,
    msg: []const u8,
) Allocator.Error!void {
    // note: "file imported here" on the import reference token
    const imported_note: ?ErrorBundle.MessageIndex = switch (zcu.alive_files.get(file_index).?) {
        .analysis_root => null,
        .import => |import| note: {
            const file = zcu.fileByIndex(import.importer);
            // `errorBundleTokenSrc` expects the tree to be loaded
            _ = file.getTree(zcu) catch |err| {
                return unableToLoadZcuFile(zcu, eb, file, err);
            };
            break :note try eb.addErrorMessage(.{
                .msg = try eb.addString("file imported here"),
                .src_loc = try file.errorBundleTokenSrc(import.tok, zcu, eb),
            });
        },
    };

    try eb.addRootErrorMessage(.{
        .msg = try eb.addString(msg),
        .src_loc = try zcu.fileByIndex(file_index).errorBundleWholeFileSrc(zcu, eb),
        .notes_len = if (imported_note != null) 1 else 0,
    });
    if (imported_note) |n| {
        const note_idx = try eb.reserveNotes(1);
        eb.extra.items[note_idx] = @backingInt(n);
    }
}

/// Adds an error to `eb` that the contents of `file` could not be loaded due to `err`. This is
/// useful if `Zcu.File.getSource`/`Zcu.File.getTree` fails while lowering compile errors.
pub fn unableToLoadZcuFile(
    zcu: *const Zcu,
    eb: *ErrorBundle.Wip,
    file: *Zcu.File,
    err: Zcu.File.GetSourceError,
) Allocator.Error!void {
    const msg = switch (err) {
        error.OutOfMemory => |e| return e,
        error.FileChanged => try eb.addString("file contents changed during update"),
        else => |e| try eb.printString("unable to load: {t}", .{e}),
    };
    try eb.addRootErrorMessage(.{
        .msg = msg,
        .src_loc = try file.errorBundleWholeFileSrc(zcu, eb),
    });
}

fn performAllTheWork(
    comp: *Compilation,
    main_progress_node: std.Progress.Node,
    update_arena: Allocator,
) (Allocator.Error || Io.Cancelable)!void {
    const io = comp.io;

    // This is awkward: we don't want to start the timer until later, but we won't want to stop it
    // until the wait groups finish. That means we need do do this.
    var decl_work_timer: ?Timer = null;
    defer commit_timer: {
        const t = &(decl_work_timer orelse break :commit_timer);
        const ns = t.finish(io) orelse break :commit_timer;
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        comp.time_report.?.stats.real_ns_decls = ns;
    }

    var misc_group: Io.Group = .init;
    defer misc_group.cancel(io);

    try comp.link_queue.start(comp, update_arena);
    defer comp.link_queue.cancel(io);

    misc_group.concurrent(io, dispatchPrelinkWork, .{ comp, main_progress_node }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => {
            // Do it immediately so that the link queue isn't blocked
            dispatchPrelinkWork(comp, main_progress_node);
        },
    };

    if (comp.emit_docs != null) {
        dev.check(.docs_emit);
        misc_group.async(io, workerDocsCopy, .{comp});
        misc_group.async(io, workerDocsWasm, .{ comp, main_progress_node });
    }

    defer if (comp.zcu) |zcu| zcu.codegen_task_pool.cancel(zcu);
    if (comp.zcu) |zcu| {
        // Regardless of errors, `comp.zcu` needs to update its generation number.
        defer if (comp.config.incremental) {
            zcu.generation += 1;
        };
        const active = zcu.acquire();
        defer active.release();
        try active.pt.update(main_progress_node, &decl_work_timer);
    }

    comp.link_queue.finishZcuQueue(comp);

    // Main thread work is all done, now just wait for all async work.
    try misc_group.await(io);

    // This has to happen again after the main semantic analysis loop because it is possible for Sema to
    // call `addLinkLib` and hence add more items to `comp.windows_libs`.
    for (comp.windows_libs.keys()[comp.windows_libs_num_done..]) |lib_name|
        misc_group.async(io, buildMingwImportLib, .{ comp, lib_name, false, main_progress_node });
    comp.windows_libs_num_done = @intCast(comp.windows_libs.count());
    try misc_group.await(io);

    try comp.link_queue.wait(io);
}

fn dispatchPrelinkWork(comp: *Compilation, main_progress_node: std.Progress.Node) void {
    const io = comp.io;

    // TODO should this function be cancelable?
    const prev_cancel_prot = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev_cancel_prot);

    var prelink_group: Io.Group = .init;
    defer prelink_group.cancel(io);

    comp.queuePrelinkTasks(comp.oneshot_prelink_tasks.items) catch |err| switch (err) {
        error.Canceled => unreachable, // see swapCancelProtection above
    };
    if (comp.config.incremental) comp.oneshot_prelink_tasks.clearRetainingCapacity();

    // In case it failed last time, try again. `clearMiscFailures` was already
    // called at the start of `update`.
    if (comp.queued_jobs.compiler_rt_lib and comp.compiler_rt_lib == null) {
        // LLVM disables LTO for its compiler-rt and we've had various issues with LTO of our
        // compiler-rt due to LLD bugs as well, e.g.:
        //
        // https://github.com/llvm/llvm-project/issues/43698#issuecomment-2542660611
        prelink_group.async(io, buildRt, .{
            comp,
            "compiler_rt.zig",
            "compiler_rt",
            .Lib,
            .static,
            .compiler_rt,
            main_progress_node,
            RtOptions{
                .checks_valgrind = true,
                .allow_lto = false,
            },
            &comp.compiler_rt_lib,
        });
    }

    if (comp.queued_jobs.compiler_rt_obj and comp.compiler_rt_obj == null) {
        prelink_group.async(io, buildRt, .{
            comp,
            "compiler_rt.zig",
            "compiler_rt",
            .Obj,
            .static,
            .compiler_rt,
            main_progress_node,
            RtOptions{
                .checks_valgrind = true,
                .allow_lto = false,
            },
            &comp.compiler_rt_obj,
        });
    }

    if (comp.queued_jobs.fuzzer_lib and comp.fuzzer_lib == null) {
        prelink_group.async(io, buildRt, .{
            comp,
            "fuzzer.zig",
            "fuzzer",
            .Lib,
            .static,
            .libfuzzer,
            main_progress_node,
            RtOptions{},
            &comp.fuzzer_lib,
        });
    }

    if (comp.queued_jobs.ubsan_rt_lib and comp.ubsan_rt_lib == null) {
        prelink_group.async(io, buildRt, .{
            comp,
            "ubsan_rt.zig",
            "ubsan_rt",
            .Lib,
            .static,
            .libubsan,
            main_progress_node,
            RtOptions{
                .allow_lto = false,
            },
            &comp.ubsan_rt_lib,
        });
    }

    if (comp.queued_jobs.ubsan_rt_obj and comp.ubsan_rt_obj == null) {
        prelink_group.async(io, buildRt, .{
            comp,
            "ubsan_rt.zig",
            "ubsan_rt",
            .Obj,
            .static,
            .libubsan,
            main_progress_node,
            RtOptions{
                .allow_lto = false,
            },
            &comp.ubsan_rt_obj,
        });
    }

    if (comp.queued_jobs.glibc_shared_objects) {
        prelink_group.async(io, buildGlibcSharedObjects, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.freebsd_shared_objects) {
        prelink_group.async(io, buildFreeBSDSharedObjects, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.netbsd_shared_objects) {
        prelink_group.async(io, buildNetBSDSharedObjects, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.openbsd_shared_objects) {
        prelink_group.async(io, buildOpenBSDSharedObjects, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.libunwind) {
        prelink_group.async(io, buildLibUnwind, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.libcxx) {
        prelink_group.async(io, buildLibCxx, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.libcxxabi) {
        prelink_group.async(io, buildLibCxxAbi, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.libtsan) {
        prelink_group.async(io, buildLibTsan, .{ comp, main_progress_node });
    }

    if (comp.queued_jobs.zigc_lib and comp.zigc_static_lib == null) {
        prelink_group.async(io, buildLibZigC, .{ comp, main_progress_node });
    }

    for (0..@typeInfo(musl.CrtFile).@"enum".field_names.len) |i| {
        if (comp.queued_jobs.musl_crt_file[i]) {
            const tag: musl.CrtFile = @fromBackingInt(@intCast(i));
            prelink_group.async(io, buildMuslCrtFile, .{ comp, tag, main_progress_node });
        }
    }

    for (0..@typeInfo(glibc.CrtFile).@"enum".field_names.len) |i| {
        if (comp.queued_jobs.glibc_crt_file[i]) {
            const tag: glibc.CrtFile = @fromBackingInt(@intCast(i));
            prelink_group.async(io, buildGlibcCrtFile, .{ comp, tag, main_progress_node });
        }
    }

    for (0..@typeInfo(freebsd.CrtFile).@"enum".field_names.len) |i| {
        if (comp.queued_jobs.freebsd_crt_file[i]) {
            const tag: freebsd.CrtFile = @fromBackingInt(@intCast(i));
            prelink_group.async(io, buildFreeBSDCrtFile, .{ comp, tag, main_progress_node });
        }
    }

    for (0..@typeInfo(netbsd.CrtFile).@"enum".field_names.len) |i| {
        if (comp.queued_jobs.netbsd_crt_file[i]) {
            const tag: netbsd.CrtFile = @fromBackingInt(@intCast(i));
            prelink_group.async(io, buildNetBSDCrtFile, .{ comp, tag, main_progress_node });
        }
    }

    for (0..@typeInfo(openbsd.CrtFile).@"enum".field_names.len) |i| {
        if (comp.queued_jobs.openbsd_crt_file[i]) {
            const tag: openbsd.CrtFile = @fromBackingInt(@intCast(i));
            prelink_group.async(io, buildOpenBSDCrtFile, .{ comp, tag, main_progress_node });
        }
    }

    for (0..@typeInfo(mingw.CrtFile).@"enum".field_names.len) |i| {
        if (comp.queued_jobs.mingw_crt_file[i]) {
            const tag: mingw.CrtFile = @fromBackingInt(@intCast(i));
            prelink_group.async(io, buildMingwCrtFile, .{ comp, tag, main_progress_node });
        }
    }

    while (comp.c_object_work_queue.popFront()) |c_object| {
        prelink_group.async(io, workerUpdateCObject, .{
            comp, c_object, main_progress_node,
        });
    }

    while (comp.win32_resource_work_queue.popFront()) |win32_resource| {
        prelink_group.async(io, workerUpdateWin32Resource, .{
            comp, win32_resource, main_progress_node,
        });
    }

    while (comp.windows_libs_num_done < comp.windows_libs.count()) {
        prelink_group.async(io, buildMingwImportLib, .{
            comp,
            comp.windows_libs.keys()[comp.windows_libs_num_done],
            true,
            main_progress_node,
        });
        comp.windows_libs_num_done += 1;
    }

    prelink_group.await(io) catch |err| switch (err) {
        error.Canceled => unreachable, // see swapCancelProtection above
    };
    comp.link_queue.finishPrelinkQueue(comp) catch |err| switch (err) {
        error.Canceled => unreachable, // see swapCancelProtection above
    };
}

fn createDepFile(comp: *Compilation, dep_file: []const u8, bin_file: Cache.Path) anyerror!void {
    const io = comp.io;

    var af = try Io.Dir.cwd().createFileAtomic(io, dep_file, .{ .replace = true });
    defer af.deinit(io);

    var buf: [4096]u8 = undefined;
    var file_writer = af.file.writer(io, &buf);

    comp.writeDepFile(bin_file, &file_writer.interface) catch |err| switch (err) {
        error.WriteFailed => return file_writer.err.?,
    };
    try file_writer.flush();
    try af.replace(io);
}

fn writeDepFile(
    comp: *Compilation,
    bin_file: Cache.Path,
    w: *std.Io.Writer,
) std.Io.Writer.Error!void {
    const prefixes = comp.cache_parent.prefixes();
    const fsi = comp.file_system_inputs.?.items;

    try w.print("{f}:", .{bin_file});

    if (fsi.len > 0) {
        var it = std.mem.splitScalar(u8, fsi, 0);
        while (it.next()) |input| try w.print(" \\\n {f}{s}", .{ prefixes[input[0] - 1], input[1..] });
    }

    if (fsi.len > 0) {
        var it = std.mem.splitScalar(u8, fsi, 0);
        while (it.next()) |input| try w.print("\n\n{f}{s}:", .{ prefixes[input[0] - 1], input[1..] });
    }

    try w.writeByte('\n');
}

fn workerDocsCopy(comp: *Compilation) void {
    docsCopyFallible(comp) catch |err| return comp.lockAndSetMiscFailure(
        .docs_copy,
        "unable to copy autodocs artifacts: {s}",
        .{@errorName(err)},
    );
}

fn docsCopyFallible(comp: *Compilation) anyerror!void {
    const zcu = comp.zcu orelse return comp.lockAndSetMiscFailure(.docs_copy, "no Zig code to document", .{});
    const io = comp.io;

    const docs_path = comp.resolveEmitPath(comp.emit_docs.?);
    var out_dir = docs_path.root_dir.handle.createDirPathOpen(io, docs_path.sub_path, .{}) catch |err| {
        return comp.lockAndSetMiscFailure(
            .docs_copy,
            "unable to create output directory '{f}': {s}",
            .{ docs_path, @errorName(err) },
        );
    };
    defer out_dir.close(io);

    for (&[_][]const u8{ "docs/main.js", "docs/index.html" }) |sub_path| {
        const basename = fs.path.basename(sub_path);
        comp.dirs.zig_lib.handle.copyFile(sub_path, out_dir, basename, io, .{}) catch |err|
            return comp.lockAndSetMiscFailure(.docs_copy, "unable to copy {s}: {t}", .{ sub_path, err });
    }

    var tar_file = out_dir.createFile(io, "sources.tar", .{}) catch |err| {
        return comp.lockAndSetMiscFailure(
            .docs_copy,
            "unable to create '{f}/sources.tar': {s}",
            .{ docs_path, @errorName(err) },
        );
    };
    defer tar_file.close(io);

    var buffer: [1024]u8 = undefined;
    var tar_file_writer = tar_file.writer(io, &buffer);

    var seen_table: std.array_hash_map.Auto(*Module, []const u8) = .empty;
    defer seen_table.deinit(comp.gpa);

    try seen_table.put(comp.gpa, zcu.main_mod, comp.root_name);
    try seen_table.put(comp.gpa, zcu.std_mod, zcu.std_mod.fully_qualified_name);

    var i: usize = 0;
    while (i < seen_table.count()) : (i += 1) {
        const mod = seen_table.keys()[i];
        try comp.docsCopyModule(mod, seen_table.values()[i], &tar_file_writer);

        const deps = mod.deps.values();
        try seen_table.ensureUnusedCapacity(comp.gpa, deps.len);
        for (deps) |dep| seen_table.putAssumeCapacity(dep, dep.fully_qualified_name);
    }

    tar_file_writer.end() catch |err| {
        return comp.lockAndSetMiscFailure(
            .docs_copy,
            "unable to write '{f}/sources.tar': {t}",
            .{ docs_path, err },
        );
    };
}

fn docsCopyModule(
    comp: *Compilation,
    module: *Module,
    name: []const u8,
    tar_file_writer: *Io.File.Writer,
) !void {
    const io = comp.io;
    const root = module.root;
    var mod_dir = d: {
        const root_dir, const sub_path = root.openInfo(&comp.dirs);
        break :d root_dir.openDir(io, sub_path, .{ .iterate = true });
    } catch |err| {
        return comp.lockAndSetMiscFailure(.docs_copy, "unable to open directory '{f}': {t}", .{ root.fmt(comp), err });
    };
    defer mod_dir.close(io);

    var walker = try mod_dir.walk(comp.gpa);
    defer walker.deinit(io);

    var archiver: std.tar.Writer = .{ .underlying_writer = &tar_file_writer.interface };
    archiver.prefix = name;

    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(comp.gpa);

    var buffer: [1024]u8 = undefined;

    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .file => {
                if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
                if (std.mem.eql(u8, entry.basename, "test.zig")) continue;
                if (std.mem.endsWith(u8, entry.basename, "_test.zig")) continue;
            },
            else => continue,
        }
        var file = mod_dir.openFile(io, entry.path, .{}) catch |err| {
            return comp.lockAndSetMiscFailure(.docs_copy, "unable to open {f}{s}: {t}", .{
                root.fmt(comp), entry.path, err,
            });
        };
        defer file.close(io);
        const stat = try file.stat(io);
        var file_reader: Io.File.Reader = .initSize(file, io, &buffer, stat.size);

        const posix_path = if (comptime std.fs.path.sep == std.fs.path.sep_posix)
            entry.path
        else blk: {
            path_buf.clearRetainingCapacity();
            try path_buf.appendSlice(comp.gpa, entry.path);
            std.mem.replaceScalar(u8, path_buf.items, std.fs.path.sep, std.fs.path.sep_posix);
            break :blk path_buf.items;
        };

        archiver.writeFileTimestamp(posix_path, &file_reader, stat.mtime) catch |err| {
            return comp.lockAndSetMiscFailure(.docs_copy, "unable to archive {f}{s}: {t}", .{
                root.fmt(comp), entry.path, err,
            });
        };
    }
}

fn workerDocsWasm(comp: *Compilation, parent_prog_node: std.Progress.Node) void {
    const prog_node = parent_prog_node.start("Compile Autodocs", 0);
    defer prog_node.end();

    workerDocsWasmFallible(comp, prog_node) catch |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.docs_wasm, "unable to build autodocs: {t}", .{err}),
    };
}

fn workerDocsWasmFallible(comp: *Compilation, prog_node: std.Progress.Node) SubUpdateError!void {
    const gpa = comp.gpa;
    const io = comp.io;

    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const optimize_mode: std.lang.Optimize = .small;
    const output_mode = std.lang.OutputMode.Exe;
    var target_diags: std.zig.system.ResolveTargetDiagnostics = .none;
    const resolved_target: Module.ResolvedTarget = .{
        .result = std.zig.system.resolveTargetQuery(io, arena, .{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
            .cpu_features_add = std.Target.wasm.featureSet(&.{
                .atomics,
                // .extended_const, not supported by Safari
                .reference_types,
                //.relaxed_simd, not supported by Firefox or Safari
                // observed to cause Error occured during wast conversion :
                // Unknown operator: 0xfd058 in Firefox 117
                //.simd128,
                // .tail_call, not supported by Safari
            }),
        }, &target_diags) catch unreachable,

        .is_native_os = false,
        .is_native_abi = false,
        .is_explicit_musl_version = false,
        .is_explicit_dynamic_linker = false,
    };
    assert(target_diags.isEmpty());

    const config = Config.resolve(.{
        .output_mode = output_mode,
        .resolved_target = resolved_target,
        .is_test = false,
        .have_zcu = true,
        .emit_bin = true,
        .root_optimize_mode = optimize_mode,
        .link_libc = false,
        .rdynamic = true,
    }) catch |err| {
        comp.lockAndSetMiscFailure(.docs_wasm, "sub-compilation of docs_wasm failed: failed to resolve compilation config: {t}", .{err});
        return error.AlreadyReported;
    };

    const src_basename = "main.zig";
    const root_name = fs.path.stem(src_basename);

    const dirs = comp.dirs.withoutLocalCache();

    const root_mod = Module.create(arena, .{
        .paths = .{
            .root = try .fromRoot(arena, &dirs, .zig_lib, "docs/wasm"),
            .root_src_path = src_basename,
        },
        .fully_qualified_name = root_name,
        .inherited = .{
            .resolved_target = resolved_target,
            .optimize_mode = optimize_mode,
        },
        .global = config,
        .cc_argv = &.{},
        .parent = null,
    }) catch |err| {
        comp.lockAndSetMiscFailure(.docs_wasm, "sub-compilation of docs_wasm failed: failed to create root module: {t}", .{err});
        return error.AlreadyReported;
    };
    const walk_mod = Module.create(arena, .{
        .paths = .{
            .root = try .fromRoot(arena, &dirs, .zig_lib, "docs/wasm"),
            .root_src_path = "Walk.zig",
        },
        .fully_qualified_name = "Walk",
        .inherited = .{
            .resolved_target = resolved_target,
            .optimize_mode = optimize_mode,
        },
        .global = config,
        .cc_argv = &.{},
        .parent = root_mod,
    }) catch |err| {
        comp.lockAndSetMiscFailure(.docs_wasm, "sub-compilation of docs_wasm failed: failed to create 'Walk' module: {t}", .{err});
        return error.AlreadyReported;
    };
    try root_mod.deps.put(arena, "Walk", walk_mod);

    var sub_create_diag: CreateDiagnostic = undefined;
    const sub_compilation = Compilation.create(gpa, arena, io, &sub_create_diag, .{
        .thread_limit = comp.thread_limit,
        .dirs = dirs,
        .self_exe_path = comp.self_exe_path,
        .config = config,
        .root_mod = root_mod,
        .entry = .disabled,
        .cache_mode = .whole,
        .root_name = root_name,
        .libc_installation = comp.libc_installation,
        .emit_bin = .yes_cache,
        .verbose_cc = comp.verbose_cc,
        .verbose_link = comp.verbose_link,
        .environ_map = comp.environ_map,
    }) catch |err| switch (err) {
        error.CreateFail => {
            comp.lockAndSetMiscFailure(.docs_wasm, "sub-compilation of docs_wasm failed: {f}", .{sub_create_diag});
            return error.AlreadyReported;
        },
        else => |e| return e,
    };
    defer sub_compilation.destroy();

    try comp.updateSubCompilation(sub_compilation, .docs_wasm, prog_node);

    var crt_file = try sub_compilation.toCrtFile();
    defer crt_file.deinit(gpa, io);

    const docs_bin_file = crt_file.full_object_path;
    assert(docs_bin_file.sub_path.len > 0); // emitted binary is not a directory

    const docs_path = comp.resolveEmitPath(comp.emit_docs.?);
    var out_dir = docs_path.root_dir.handle.createDirPathOpen(io, docs_path.sub_path, .{}) catch |err| {
        comp.lockAndSetMiscFailure(
            .docs_copy,
            "unable to create output directory '{f}': {t}",
            .{ docs_path, err },
        );
        return error.AlreadyReported;
    };
    defer out_dir.close(io);

    Io.Dir.copyFile(
        crt_file.full_object_path.root_dir.handle,
        crt_file.full_object_path.sub_path,
        out_dir,
        "main.wasm",
        io,
        .{},
    ) catch |err| {
        comp.lockAndSetMiscFailure(.docs_copy, "unable to copy '{f}' to '{f}': {t}", .{
            crt_file.full_object_path, docs_path, err,
        });
        return error.AlreadyReported;
    };
}

pub fn obtainCObjectCacheManifest(
    comp: *const Compilation,
    owner_mod: *Module,
) Cache.Manifest {
    var man = comp.cache_parent.obtain();

    // Only things that need to be added on top of the base hash, and only
    // things that apply to compiling C objects. No linking stuff here!
    // Also nothing that applies only to compiling .zig code.
    cache_helpers.addModule(&man.hash, owner_mod);
    man.hash.addListOfBytes(comp.global_cc_argv);
    man.hash.add(comp.config.link_libcpp);

    // When libc_installation is null it means that Zig generated this dir list
    // based on the zig library directory alone. The zig lib directory file
    // path is purposefully either in the cache or not in the cache. The
    // decision should not be overridden here.
    if (comp.libc_installation != null) {
        man.hash.addListOfBytes(comp.libc_include_dir_list);
    }

    return man;
}

pub fn obtainWin32ResourceCacheManifest(comp: *const Compilation) Cache.Manifest {
    var man = comp.cache_parent.obtain();

    man.hash.add(comp.rc_includes);

    return man;
}

pub const TranslateCResult = struct {
    // Only valid if `errors` is not empty
    digest: [Cache.bin_digest_len]u8,
    cache_hit: bool,
    errors: std.zig.ErrorBundle,

    pub fn deinit(result: *TranslateCResult, gpa: mem.Allocator) void {
        result.errors.deinit(gpa);
    }
};

pub fn translateC(
    comp: *Compilation,
    arena: Allocator,
    man: *Cache.Manifest,
    ext: FileExt,
    source_path: []const u8,
    translated_basename: []const u8,
    owner_mod: *Module,
    prog_node: std.Progress.Node,
    environ_map: *const std.process.Environ.Map,
) !TranslateCResult {
    dev.check(.translate_c_command);

    const gpa = comp.gpa;
    const io = comp.io;
    const tmp_basename = r: {
        var x: u64 = undefined;
        io.random(@ptrCast(&x));
        break :r std.fmt.hex(x);
    };
    const tmp_sub_path = "tmp" ++ fs.path.sep_str ++ tmp_basename;
    const cache_dir = comp.dirs.local_cache.handle;
    var cache_tmp_dir = try cache_dir.createDirPathOpen(io, tmp_sub_path, .{});
    defer cache_tmp_dir.close(io);

    const translated_path = try comp.dirs.local_cache.join(arena, &.{ tmp_sub_path, translated_basename });

    const out_dep_path: ?[]const u8 = blk: {
        if (comp.disable_c_depfile) break :blk null;
        const c_src_basename = fs.path.basename(source_path);
        const dep_basename = try arena.print("{s}.d", .{c_src_basename});
        const out_dep_path = try comp.dirs.local_cache.join(arena, &.{ tmp_sub_path, dep_basename });
        break :blk out_dep_path;
    };

    var argv: std.ArrayList([]const u8) = .empty;
    {
        const target = &owner_mod.resolved_target.result;
        const zig_lib = try arena.print("--zig-lib={f}", .{comp.dirs.zig_lib});
        try argv.appendSlice(arena, &.{ "--zig-integration", zig_lib, "--", "-x", "c" });

        const resource_path = try comp.dirs.zig_lib.join(arena, &.{ "compiler", "aro", "include" });
        try argv.appendSlice(arena, &.{ "-isystem", resource_path });
        try comp.addCommonCCArgs(arena, &argv, ext, out_dep_path, owner_mod, .aro);
        try argv.appendSlice(arena, &.{ "-target", try target.zigTriple(arena) });

        const mcpu = mcpu: {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);

            try buf.print(gpa, "-mcpu={s}", .{target.cpu.model.name});

            // TODO better serialization https://github.com/ziglang/zig/issues/4584
            const all_features_list = target.cpu.arch.allFeaturesList();
            for (all_features_list, 0..) |feature, index_usize| {
                const index = @as(std.Target.Cpu.Feature.Set.Index, @intCast(index_usize));
                const is_enabled = target.cpu.features.isEnabled(index);

                const plus_or_minus = "-+"[@intFromBool(is_enabled)];
                try buf.print(gpa, "{c}{s}", .{ plus_or_minus, feature.name });
            }
            break :mcpu try arena.dupe(u8, buf.items);
        };
        try argv.append(arena, mcpu);

        try argv.appendSlice(arena, comp.global_cc_argv);
        try argv.appendSlice(arena, owner_mod.cc_argv);
        try argv.appendSlice(arena, &.{ source_path, "-o", translated_path });
    }

    var stdout: []u8 = undefined;
    try @import("main.zig").translateC(gpa, arena, io, argv.items, environ_map, prog_node, comp.thread_limit, &stdout);

    if (out_dep_path) |dep_file_path| add_deps: {
        var diagnostic: Cache.Manifest.AddDiscoveredDepFileDiagnostic = undefined;
        const dep_basename = fs.path.basename(dep_file_path);
        // Add the files depended on to the cache system, if a dep file was emitted
        man.addDiscoveredDepFile(.{
            .root_dir = .{ .handle = cache_tmp_dir, .path = tmp_sub_path },
            .sub_path = dep_basename,
        }, &diagnostic) catch |err| switch (err) {
            error.FileNotFound => break :add_deps,
            else => |e| return e,
        };

        switch (comp.cache_use) {
            .whole => |whole| if (whole.cache_manifest) |whole_cache_manifest| {
                try whole.cache_manifest_mutex.lock(io);
                defer whole.cache_manifest_mutex.unlock(io);
                try whole_cache_manifest.addDiscoveredDepFile(.{
                    .root_dir = .{ .handle = cache_tmp_dir, .path = tmp_sub_path },
                    .sub_path = dep_basename,
                }, &diagnostic);
            },
            .incremental, .none => {},
        }

        // Just to save disk space, we delete the file because it is never needed again.
        cache_tmp_dir.deleteFile(io, dep_basename) catch |err| {
            log.warn("failed to delete dep file {q}: {t}", .{ dep_file_path, err });
        };
    }

    if (stdout.len > 0) {
        var reader: std.Io.Reader = .fixed(stdout);
        const MessageHeader = std.zig.Server.Message.Header;
        const header = reader.takeStruct(MessageHeader, .little) catch |err|
            fatal("unable to read translate-c MessageHeader: {t}", .{err});
        const body = reader.take(header.bytes_len) catch |err|
            fatal("unable to read {d}-byte translate-c message body: {t}", .{ header.bytes_len, err });
        switch (header.tag) {
            .error_bundle => {
                const error_bundle = try std.zig.Server.allocErrorBundle(gpa, body);
                return .{
                    .digest = undefined,
                    .cache_hit = false,
                    .errors = error_bundle,
                };
            },
            else => fatal("unexpected message type received from translate-c: {t}", .{header.tag}),
        }
    }

    const bin_digest = man.missDigest();
    const hex_digest = Cache.binToHex(bin_digest);
    const o_sub_path = "o" ++ fs.path.sep_str ++ hex_digest;

    try renameTmpIntoCache(io, comp.dirs.local_cache, tmp_sub_path, o_sub_path);

    return .{
        .digest = bin_digest,
        .cache_hit = false,
        .errors = ErrorBundle.empty,
    };
}

fn workerUpdateCObject(
    comp: *Compilation,
    c_object: *CObject,
    progress_node: std.Progress.Node,
) Io.Cancelable!void {
    comp.updateCObject(c_object, progress_node) catch |err| switch (err) {
        error.OutOfMemory => switch (comp.failCObjRetryable(c_object, "failed to update C object: out of memory", .{})) {
            // Swallowing this error is OK because it's implied to be OOM when
            // there is a missing failed_c_objects error message.
            error.OutOfMemory => return,
            error.AlreadyReported => return,
        },
        error.Canceled => |e| return e,
        error.AlreadyReported => return,
    };
}

fn workerUpdateWin32Resource(
    comp: *Compilation,
    win32_resource: *Win32Resource,
    progress_node: std.Progress.Node,
) void {
    comp.updateWin32Resource(win32_resource, progress_node) catch |err| switch (err) {
        error.AlreadyReported => return,
        else => {
            comp.reportRetryableWin32ResourceError(win32_resource, err) catch |oom| switch (oom) {
                // Swallowing this error is OK because it's implied to be OOM when
                // there is a missing failed_win32_resources error message.
                error.OutOfMemory => {},
            };
        },
    };
}

pub const RtOptions = struct {
    checks_valgrind: bool = false,
    allow_lto: bool = true,
};

fn buildRt(
    comp: *Compilation,
    root_source_name: []const u8,
    root_name: []const u8,
    output_mode: std.lang.OutputMode,
    link_mode: std.lang.LinkMode,
    misc_task: MiscTask,
    prog_node: std.Progress.Node,
    options: RtOptions,
    out: *?CrtFile,
) void {
    comp.buildOutputFromZig(
        root_source_name,
        root_name,
        output_mode,
        link_mode,
        misc_task,
        prog_node,
        options,
        out,
    ) catch |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(misc_task, "unable to build {s}: {s}", .{
            @tagName(misc_task), @errorName(err),
        }),
    };
}

fn buildMuslCrtFile(comp: *Compilation, crt_file: musl.CrtFile, prog_node: std.Progress.Node) void {
    if (musl.buildCrtFile(comp, crt_file, prog_node)) {
        comp.queued_jobs.musl_crt_file[@backingInt(crt_file)] = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.musl_crt_file, "unable to build musl {s}: {s}", .{
            @tagName(crt_file), @errorName(err),
        }),
    }
}

fn buildGlibcCrtFile(comp: *Compilation, crt_file: glibc.CrtFile, prog_node: std.Progress.Node) void {
    if (glibc.buildCrtFile(comp, crt_file, prog_node)) {
        comp.queued_jobs.glibc_crt_file[@backingInt(crt_file)] = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.glibc_crt_file, "unable to build glibc {s}: {s}", .{
            @tagName(crt_file), @errorName(err),
        }),
    }
}

fn buildGlibcSharedObjects(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (glibc.buildSharedObjects(comp, prog_node)) {
        // The job should no longer be queued up since it succeeded.
        comp.queued_jobs.glibc_shared_objects = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.glibc_shared_objects, "unable to build glibc shared objects: {t}", .{err}),
    }
}

fn buildFreeBSDCrtFile(comp: *Compilation, crt_file: freebsd.CrtFile, prog_node: std.Progress.Node) void {
    if (freebsd.buildCrtFile(comp, crt_file, prog_node)) {
        comp.queued_jobs.freebsd_crt_file[@backingInt(crt_file)] = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.freebsd_crt_file, "unable to build FreeBSD {s}: {s}", .{
            @tagName(crt_file), @errorName(err),
        }),
    }
}

fn buildFreeBSDSharedObjects(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (freebsd.buildSharedObjects(comp, prog_node)) {
        // The job should no longer be queued up since it succeeded.
        comp.queued_jobs.freebsd_shared_objects = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.freebsd_shared_objects, "unable to build FreeBSD libc shared objects: {s}", .{
            @errorName(err),
        }),
    }
}

fn buildNetBSDCrtFile(comp: *Compilation, crt_file: netbsd.CrtFile, prog_node: std.Progress.Node) void {
    if (netbsd.buildCrtFile(comp, crt_file, prog_node)) {
        comp.queued_jobs.netbsd_crt_file[@backingInt(crt_file)] = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.netbsd_crt_file, "unable to build NetBSD {s}: {s}", .{
            @tagName(crt_file), @errorName(err),
        }),
    }
}

fn buildNetBSDSharedObjects(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (netbsd.buildSharedObjects(comp, prog_node)) {
        // The job should no longer be queued up since it succeeded.
        comp.queued_jobs.netbsd_shared_objects = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.netbsd_shared_objects, "unable to build NetBSD libc shared objects: {s}", .{
            @errorName(err),
        }),
    }
}

fn buildOpenBSDCrtFile(comp: *Compilation, crt_file: openbsd.CrtFile, prog_node: std.Progress.Node) void {
    if (openbsd.buildCrtFile(comp, crt_file, prog_node)) {
        comp.queued_jobs.openbsd_crt_file[@backingInt(crt_file)] = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.openbsd_crt_file, "unable to build OpenBSD {s}: {s}", .{
            @tagName(crt_file), @errorName(err),
        }),
    }
}

fn buildOpenBSDSharedObjects(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (openbsd.buildSharedObjects(comp, prog_node)) {
        // The job should no longer be queued up since it succeeded.
        comp.queued_jobs.openbsd_shared_objects = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.openbsd_shared_objects, "unable to build OpenBSD libc shared objects: {s}", .{
            @errorName(err),
        }),
    }
}

fn buildMingwCrtFile(comp: *Compilation, crt_file: mingw.CrtFile, prog_node: std.Progress.Node) void {
    if (mingw.buildCrtFile(comp, crt_file, prog_node)) {
        comp.queued_jobs.mingw_crt_file[@backingInt(crt_file)] = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.mingw_crt_file, "unable to build mingw-w64 {s}: {s}", .{
            @tagName(crt_file), @errorName(err),
        }),
    }
}

fn buildMingwImportLib(comp: *Compilation, lib_name: []const u8, is_prelink: bool, prog_node: std.Progress.Node) void {
    const crt_file_path = mingw.buildImportLib(comp, lib_name, prog_node) catch |err| switch (err) {
        error.AlreadyReported => return,
        // TODO: This isn't actually true for self-hosted
        // In the non-prelink case we will end up putting foo.lib onto the linker line and letting the linker
        // use its library paths to look for libraries and report any problems.
        error.DefNotFound => return if (is_prelink) {
            comp.lockAndSetMiscFailure(
                .windows_import_lib,
                "definition not found for required mingw DLL import .lib {s}",
                .{lib_name},
            );
        },
        // TODO Surface more error details.
        else => |e| return comp.lockAndSetMiscFailure(
            .windows_import_lib,
            "generating mingw DLL import .lib file for {s} failed: {t}",
            .{ lib_name, e },
        ),
    };

    if (is_prelink)
        comp.queuePrelinkTasks(&.{.{
            .load_archive = .{
                .path = crt_file_path,
                .must_link = false,
            },
        }}) catch |err| comp.lockAndSetMiscFailure(
            .windows_import_lib,
            "unable to queue prelink task for mingw import lib {f}: {t}",
            .{ crt_file_path, err },
        );
}

fn buildLibUnwind(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (libunwind.buildStaticLib(comp, prog_node)) {
        comp.queued_jobs.libunwind = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.libunwind, "unable to build libunwind: {s}", .{@errorName(err)}),
    }
}

fn buildLibCxx(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (libcxx.buildLibCxx(comp, prog_node)) {
        comp.queued_jobs.libcxx = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.libcxx, "unable to build libcxx: {s}", .{@errorName(err)}),
    }
}

fn buildLibCxxAbi(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (libcxx.buildLibCxxAbi(comp, prog_node)) {
        comp.queued_jobs.libcxxabi = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.libcxxabi, "unable to build libcxxabi: {s}", .{@errorName(err)}),
    }
}

fn buildLibTsan(comp: *Compilation, prog_node: std.Progress.Node) void {
    if (libtsan.buildTsan(comp, prog_node)) {
        comp.queued_jobs.libtsan = false;
    } else |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.libtsan, "unable to build TSAN library: {s}", .{@errorName(err)}),
    }
}

fn buildLibZigC(comp: *Compilation, prog_node: std.Progress.Node) void {
    comp.buildOutputFromZig(
        "c.zig",
        "zigc",
        .Lib,
        .static,
        .libzigc,
        prog_node,
        .{},
        &comp.zigc_static_lib,
    ) catch |err| switch (err) {
        error.AlreadyReported => return,
        else => comp.lockAndSetMiscFailure(.libzigc, "unable to build libzigc: {s}", .{@errorName(err)}),
    };
}

fn reportRetryableWin32ResourceError(
    comp: *Compilation,
    win32_resource: *Win32Resource,
    err: anyerror,
) error{OutOfMemory}!void {
    const io = comp.io;

    win32_resource.status = .failure_retryable;

    var bundle: ErrorBundle.Wip = try .init(comp.gpa);
    errdefer bundle.deinit();
    try bundle.addRootErrorMessage(.{
        .msg = try bundle.printString("{s}", .{@errorName(err)}),
        .src_loc = try bundle.addSourceLocation(.{
            .src_path = try bundle.addString(switch (win32_resource.src) {
                .rc => |rc_src| rc_src.src_path,
                .manifest => |manifest_src| manifest_src,
            }),
            .line = 0,
            .column = 0,
            .span_start = 0,
            .span_main = 0,
            .span_end = 0,
        }),
    });
    const finished_bundle = try bundle.toOwnedBundle("");
    {
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        try comp.failed_win32_resources.putNoClobber(comp.gpa, win32_resource, finished_bundle);
    }
}

fn updateCObject(
    comp: *Compilation,
    c_object: *CObject,
    c_obj_prog_node: std.Progress.Node,
) (Allocator.Error || Io.Cancelable || error{AlreadyReported})!void {
    if (comp.config.c_frontend == .aro) {
        return comp.failCObj(c_object, "aro does not support compiling C objects yet", .{});
    }
    if (!build_options.have_llvm) {
        return comp.failCObj(c_object, "clang not available: compiler built without LLVM extensions", .{});
    }
    const self_exe_path = comp.self_exe_path orelse
        return comp.failCObj(c_object, "clang compilation disabled", .{});

    const tracy_trace = trace(@src());
    defer tracy_trace.end();

    log.debug("updating C object: {s}", .{c_object.src.src_path});

    const gpa = comp.gpa;
    const io = comp.io;

    if (c_object.clearStatus(gpa, io)) {
        // There was previous failure.
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        // If the failure was OOM, there will not be an entry here, so we do
        // not assert discard.
        _ = comp.failed_c_objects.swapRemove(c_object);
    }

    var man = comp.obtainCObjectCacheManifest(c_object.src.owner);
    defer man.deinit();

    man.hash.add(comp.clang_preprocessor_mode);
    man.hash.addOptionalBytes(comp.emit_asm);
    man.hash.addOptionalBytes(comp.emit_llvm_ir);
    man.hash.addOptionalBytes(comp.emit_llvm_bc);

    try cache_helpers.hashCSource(&man, c_object.src);

    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const c_source_basename = fs.path.basename(c_object.src.src_path);

    const child_progress_node = c_obj_prog_node.start(c_source_basename, 0);
    defer child_progress_node.end();

    // Special case when doing build-obj for just one C file. When there are more than one object
    // file and building an object we need to link them together, but with just one it should go
    // directly to the output file.
    const direct_o = comp.c_source_files.len == 1 and comp.zcu == null and
        comp.config.output_mode == .Obj and !link.anyObjectInputs(comp.link_inputs);
    const o_basename_noext = if (direct_o)
        comp.root_name
    else
        c_source_basename[0 .. c_source_basename.len - fs.path.extension(c_source_basename).len];

    const target = comp.getTarget();
    assert(target.ofmt != .c);
    const o_ext = target.ofmt.fileExt(target.cpu.arch);
    const digest = d: {
        if (!comp.disable_c_depfile) {
            var diagnostic: Cache.Manifest.CheckDiagnostic = undefined;
            const status = man.check(&diagnostic, child_progress_node) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                error.CacheCheckFailed => {
                    return comp.failCObj(c_object, "checking cache failed: {f}", .{diagnostic.fmt(&man)});
                },
            };
            log.debug("C object {q} cache {f}", .{ c_object.src.src_path, status.fmt(&man) });
            if (status == .hit) break :d man.hitDigestHex();
        }
        var argv: std.ArrayList([]const u8) = .empty;

        // In case we are doing passthrough mode, we need to detect -S and -emit-llvm.
        const out_ext = e: {
            if (!comp.clang_passthrough_mode)
                break :e o_ext;
            if (comp.emit_asm != null)
                break :e ".s";
            if (comp.emit_llvm_ir != null)
                break :e ".ll";
            if (comp.emit_llvm_bc != null)
                break :e ".bc";

            break :e o_ext;
        };
        const o_basename = try arena.print("{s}{s}", .{ o_basename_noext, out_ext });
        const ext = c_object.src.ext orelse classifyFileExt(c_object.src.src_path);

        try argv.appendSlice(arena, &.{ self_exe_path, "clang" });
        // if "ext" is explicit, add "-x <lang>". Otherwise let clang do its thing.
        if (c_object.src.ext != null or ext.clangNeedsLanguageOverride()) {
            try argv.appendSlice(arena, &.{ "-x", switch (ext) {
                .assembly => "assembler",
                .assembly_with_cpp => "assembler-with-cpp",
                .c => "c",
                .h => "c-header",
                .cpp => "c++",
                .hpp => "c++-header",
                .m => "objective-c",
                .hm => "objective-c-header",
                .mm => "objective-c++",
                .hmm => "objective-c++-header",
                else => fatal("language '{s}' is unsupported in this context", .{@tagName(ext)}),
            } });
        }
        try argv.append(arena, c_object.src.src_path);

        // When all these flags are true, it means that the entire purpose of
        // this compilation is to perform a single zig cc operation. This means
        // that we could "tail call" clang by doing an execve, and any use of
        // the caching system would actually be problematic since the user is
        // presumably doing their own caching by using dep file flags.
        if (std.process.can_replace and direct_o and
            comp.disable_c_depfile and comp.clang_passthrough_mode)
        {
            try comp.addCCArgs(arena, &argv, ext, null, c_object.src.owner);
            try argv.appendSlice(arena, c_object.src.extra_flags);
            try argv.appendSlice(arena, c_object.src.cache_exempt_flags);

            const out_obj_path = if (comp.bin_file) |lf|
                try lf.emit.root_dir.join(arena, &.{lf.emit.sub_path})
            else
                "/dev/null";

            try argv.ensureUnusedCapacity(arena, 6);
            switch (comp.clang_preprocessor_mode) {
                .no => argv.appendSliceAssumeCapacity(&.{ "-c", "-o", out_obj_path }),
                .yes => argv.appendSliceAssumeCapacity(&.{ "-E", "-o", out_obj_path }),
                .pch => argv.appendSliceAssumeCapacity(&.{ "-Xclang", "-emit-pch", "-o", out_obj_path }),
                .stdout => argv.appendAssumeCapacity("-E"),
                .version => argv.appendAssumeCapacity("--version"),
            }

            if (comp.emit_asm != null) {
                argv.appendAssumeCapacity("-S");
            } else if (comp.emit_llvm_ir != null) {
                argv.appendSliceAssumeCapacity(&.{ "-emit-llvm", "-S" });
            } else if (comp.emit_llvm_bc != null) {
                argv.appendAssumeCapacity("-emit-llvm");
            }

            if (comp.verbose_cc) {
                try dumpArgv(io, argv.items);
            }

            const err = std.process.replace(io, .{ .argv = argv.items });
            fatal("unable to replace process with clang: {t}", .{err});
        }

        // We can't know the digest until we do the C compiler invocation,
        // so we need a temporary filename.
        const out_obj_path = try comp.tmpFilePath(arena, o_basename);
        var zig_cache_tmp_dir = comp.dirs.local_cache.handle.createDirPathOpen(io, "tmp", .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return comp.failCObjRetryable(
                c_object,
                "failed to open '{f}{c}tmp': {t}",
                .{ comp.dirs.local_cache, fs.path.sep, e },
            ),
        };
        defer zig_cache_tmp_dir.close(io);

        const out_diag_path = if (comp.clang_passthrough_mode or !ext.clangSupportsDiagnostics())
            null
        else
            try arena.print("{s}.diag", .{out_obj_path});
        const out_dep_path = if (comp.disable_c_depfile or !ext.clangSupportsDepFile())
            null
        else
            try arena.print("{s}.d", .{out_obj_path});

        try comp.addCCArgs(arena, &argv, ext, out_dep_path, c_object.src.owner);
        try argv.appendSlice(arena, c_object.src.extra_flags);
        try argv.appendSlice(arena, c_object.src.cache_exempt_flags);

        try argv.ensureUnusedCapacity(arena, 6);
        switch (comp.clang_preprocessor_mode) {
            .no => argv.appendSliceAssumeCapacity(&.{ "-c", "-o", out_obj_path }),
            .yes => argv.appendSliceAssumeCapacity(&.{ "-E", "-o", out_obj_path }),
            .pch => argv.appendSliceAssumeCapacity(&.{ "-Xclang", "-emit-pch", "-o", out_obj_path }),
            .stdout => argv.appendAssumeCapacity("-E"),
            .version => argv.appendAssumeCapacity("--version"),
        }
        if (out_diag_path) |diag_file_path| {
            argv.appendSliceAssumeCapacity(&.{ "--serialize-diagnostics", diag_file_path });
        } else if (comp.clang_passthrough_mode) {
            if (comp.emit_asm != null) {
                argv.appendAssumeCapacity("-S");
            } else if (comp.emit_llvm_ir != null) {
                argv.appendSliceAssumeCapacity(&.{ "-emit-llvm", "-S" });
            } else if (comp.emit_llvm_bc != null) {
                argv.appendAssumeCapacity("-emit-llvm");
            }
        }

        if (comp.verbose_cc) {
            try dumpArgv(io, argv.items);
        }

        // Just to save disk space, we delete the files that are never needed again.
        defer if (out_diag_path) |diag_file_path| zig_cache_tmp_dir.deleteFile(io, fs.path.basename(diag_file_path)) catch |err| switch (err) {
            error.FileNotFound => {}, // the file wasn't created due to an error we reported
            else => log.warn("failed to delete {q}: {t}", .{ diag_file_path, err }),
        };
        defer if (out_dep_path) |dep_file_path| zig_cache_tmp_dir.deleteFile(io, fs.path.basename(dep_file_path)) catch |err| switch (err) {
            error.FileNotFound => {}, // the file wasn't created due to an error we reported
            else => log.warn("failed to delete {q}: {t}", .{ dep_file_path, err }),
        };
        if (std.process.can_spawn) {
            var diags: EvalZigLlvmProcessDiagnostics = undefined;
            const result = comp.evalZigLlvmProcess(arena, &diags, argv.items) catch |err| switch (err) {
                else => |e| return e,
                error.EvalZigLlvmFail => return comp.failCObj(
                    c_object,
                    "failed to evaluate zig clang '{s}': {f}",
                    .{ argv.items[0], diags },
                ),
            };

            if (comp.clang_passthrough_mode) {
                switch (result.term) {
                    .exited => |code| {
                        if (code != 0) {
                            std.process.exit(code);
                        }
                        switch (comp.clang_preprocessor_mode) {
                            .stdout, .version => std.process.exit(0),
                            else => {},
                        }
                    },
                    else => std.process.abort(),
                }
            } else {
                switch (result.term) {
                    .exited => |code| if (code != 0) if (out_diag_path) |diag_file_path| {
                        const bundle = CObject.Diag.Bundle.parse(gpa, io, diag_file_path) catch |err| {
                            log.err("{}: failed to parse clang diagnostics: {s}", .{ err, result.stderr });
                            return comp.failCObj(c_object, "clang exited with code {d}", .{code});
                        };
                        return comp.failCObjWithOwnedDiagBundle(c_object, bundle);
                    } else {
                        log.err("clang failed with stderr: {s}", .{result.stderr});
                        return comp.failCObj(c_object, "clang exited with code {d}", .{code});
                    },
                    .signal => |sig| {
                        log.err("clang failed with stderr: {s}", .{result.stderr});
                        return comp.failCObj(c_object, "clang terminated with signal {t}", .{sig});
                    },
                    .stopped => |sig| {
                        log.err("clang failed with stderr: {s}", .{result.stderr});
                        return comp.failCObj(c_object, "clang stopped with signal {t}", .{sig});
                    },
                    .unknown => {
                        log.err("clang terminated with stderr: {s}", .{result.stderr});
                        return comp.failCObj(c_object, "clang terminated unexpectedly", .{});
                    },
                }
            }
        } else {
            const exit_code = try clangMain(arena, argv.items);
            if (exit_code != 0) {
                if (comp.clang_passthrough_mode) {
                    std.process.exit(exit_code);
                } else {
                    return comp.failCObj(c_object, "clang exited with code {d}", .{exit_code});
                }
            }
            if (comp.clang_passthrough_mode) switch (comp.clang_preprocessor_mode) {
                .stdout, .version => std.process.exit(0),
                else => {},
            };
        }

        if (out_dep_path) |raw_dep_file_path| {
            const dep_file_path: std.Build.Cache.Path = .{
                .root_dir = .{
                    .handle = zig_cache_tmp_dir,
                    .path = "tmp",
                },
                .sub_path = fs.path.basename(raw_dep_file_path),
            };

            if (comp.file_system_inputs != null) {
                // TODO instead of this rely on passing the manifest contents directly

                // Use the same file size limit as the cache code does for dependency files.
                const dep_file_contents = dep_file_path.root_dir.handle.readFileAlloc(io, dep_file_path.sub_path, gpa, .unlimited) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    else => |e| return comp.failCObjRetryable(
                        c_object,
                        "failed to read '{f}': {t}",
                        .{ dep_file_path, e },
                    ),
                };
                defer gpa.free(dep_file_contents);

                var str_buf: std.ArrayList(u8) = .empty;
                defer str_buf.deinit(gpa);

                var it: std.Build.Cache.DepTokenizer = .{ .bytes = dep_file_contents };
                while (it.next()) |token| {
                    const input_path: Compilation.Path = switch (token) {
                        .target, .target_must_resolve => continue,
                        .prereq => |file_path| try .fromUnresolved(arena, &comp.dirs, &.{file_path}),
                        .prereq_must_resolve => p: {
                            try token.resolve(gpa, &str_buf);
                            break :p try .fromUnresolved(arena, &comp.dirs, &.{str_buf.items});
                        },
                        else => |err_token| return comp.failCObjRetryable(
                            c_object,
                            "failed parsing '{f}': {f}",
                            .{ dep_file_path, err_token },
                        ),
                    };
                    try comp.appendFileSystemInput(input_path);
                }
            }

            // Add the files depended on to the cache system.
            var diags: Cache.Manifest.AddDiscoveredDepFileDiagnostic = undefined;
            man.addDiscoveredDepFile(dep_file_path, &diags) catch |err| switch (err) {
                error.OutOfMemory,
                error.Canceled,
                => |e| return e,

                error.InvalidDepFile => return comp.failCObjRetryable(
                    c_object,
                    "failed to parse '{f}': {f}",
                    .{ dep_file_path, diags.dep_tokenizer },
                ),
                error.FileSystemFailure => return comp.failCObjRetryable(
                    c_object,
                    "failed to parse '{f}': {f}",
                    .{ dep_file_path, diags.add_discovered_path },
                ),
                else => |e| return comp.failCObjRetryable(
                    c_object,
                    "failed to read '{f}': {t}",
                    .{ dep_file_path, e },
                ),
            };
            switch (comp.cache_use) {
                .whole => |whole| {
                    if (whole.cache_manifest) |whole_cache_manifest| {
                        try whole.cache_manifest_mutex.lock(io);
                        defer whole.cache_manifest_mutex.unlock(io);
                        whole_cache_manifest.addDiscoveredDepFile(dep_file_path, &diags) catch |err| switch (err) {
                            error.OutOfMemory,
                            error.Canceled,
                            => |e| return e,

                            error.InvalidDepFile => return comp.failCObjRetryable(
                                c_object,
                                "failed to parse '{f}': {f}",
                                .{ dep_file_path, diags.dep_tokenizer },
                            ),
                            error.FileSystemFailure => return comp.failCObjRetryable(
                                c_object,
                                "failed to parse '{f}': {f}",
                                .{ dep_file_path, diags.add_discovered_path },
                            ),
                            else => |e| return comp.failCObjRetryable(
                                c_object,
                                "failed to read '{f}': {t}",
                                .{ dep_file_path, e },
                            ),
                        };
                    }
                },
                .incremental, .none => {},
            }
        }

        // We don't actually care whether it's a cache hit or miss; we just need the digest and the lock.
        const digest = inner: {
            if (comp.disable_c_depfile) {
                var diagnostic: Cache.Manifest.CheckDiagnostic = undefined;
                const status = man.check(&diagnostic, child_progress_node) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => |e| return e,
                    error.CacheCheckFailed => {
                        return comp.failCObj(c_object, "checking cache failed: {f}", .{diagnostic.fmt(&man)});
                    },
                };
                log.debug("ignored C object cache {f}", .{status.fmt(&man)});
                if (status == .hit) break :inner man.hitDigestHex();
            }
            break :inner man.missDigestHex();
        };

        // Rename into place.
        const o_sub_path = try fs.path.join(arena, &.{ "o", &digest });
        var o_dir = comp.dirs.local_cache.handle.createDirPathOpen(io, o_sub_path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return comp.failCObjRetryable(
                c_object,
                "failed to create '{f}{c}{s}': {t}",
                .{ comp.dirs.local_cache, fs.path.sep, o_sub_path, e },
            ),
        };
        defer o_dir.close(io);
        const tmp_basename = fs.path.basename(out_obj_path);
        Io.Dir.rename(zig_cache_tmp_dir, tmp_basename, o_dir, o_basename, io) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return comp.failCObjRetryable(
                c_object,
                "failed to rename 'tmp{c}{s}' into '{f}{c}{s}{c}{s}': {t}",
                .{
                    fs.path.sep,
                    tmp_basename,
                    comp.dirs.local_cache,
                    fs.path.sep,
                    o_sub_path,
                    fs.path.sep,
                    o_basename,
                    e,
                },
            ),
        };
        break :d digest;
    };

    if (man.have_exclusive_lock) {
        // Write the updated manifest. This is a no-op if the manifest is not dirty. Note that it is
        // possible we had a hit and the manifest is dirty, for example if the file mtime changed but
        // the contents were the same, we hit the cache but the manifest is dirty and we need to update
        // it to prevent doing a full file content comparison the next time around.
        man.finalize() catch |err|
            log.warn("failed to write cache manifest when compiling {q}: {t}", .{ c_object.src.src_path, err });
    }

    const o_basename = try arena.print("{s}{s}", .{ o_basename_noext, o_ext });

    c_object.status = .{
        .success = .{
            .object_path = .{
                .root_dir = comp.dirs.local_cache,
                .sub_path = try fs.path.join(gpa, &.{ "o", &digest, o_basename }),
            },
            .lock = man.toOwnedLock(),
        },
    };

    try comp.queuePrelinkTasks(&.{.{ .load_object = c_object.status.success.object_path }});
}

fn updateWin32Resource(comp: *Compilation, win32_resource: *Win32Resource, win32_resource_prog_node: std.Progress.Node) !void {
    if (!std.process.can_spawn) {
        return comp.failWin32Resource(win32_resource, "{s} does not support spawning a child process", .{@tagName(builtin.os.tag)});
    }

    const self_exe_path = comp.self_exe_path orelse
        return comp.failWin32Resource(win32_resource, "unable to find self exe path", .{});

    const tracy_trace = trace(@src());
    defer tracy_trace.end();

    const src_path = switch (win32_resource.src) {
        .rc => |rc_src| rc_src.src_path,
        .manifest => |src_path| src_path,
    };
    const src_basename = fs.path.basename(src_path);

    log.debug("updating win32 resource: {s}", .{src_path});

    const io = comp.io;

    var arena_allocator = std.heap.ArenaAllocator.init(comp.gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    if (win32_resource.clearStatus(comp.gpa, io)) {
        // There was previous failure.
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        // If the failure was OOM, there will not be an entry here, so we do
        // not assert discard.
        _ = comp.failed_win32_resources.swapRemove(win32_resource);
    }

    const child_progress_node = win32_resource_prog_node.start(src_basename, 0);
    defer child_progress_node.end();

    var man = comp.obtainWin32ResourceCacheManifest();
    defer man.deinit();

    // For .manifest files, we ultimately just want to generate a .res with
    // the XML data as a RT_MANIFEST resource. This means we can skip preprocessing,
    // include paths, CLI options, etc.
    if (win32_resource.src == .manifest) {
        _ = try man.addInputPath(.initCwd(src_path), .{});

        const rc_basename = try arena.print("{s}.rc", .{src_basename});
        const res_basename = try arena.print("{s}.res", .{src_basename});

        var diag: Cache.Manifest.CheckDiagnostic = undefined;
        const status = man.check(&diag, child_progress_node) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.CacheCheckFailed => return comp.failWin32Resource(win32_resource, "checking cache failed: {f}", .{
                diag.fmt(&man),
            }),
        };
        log.debug("win32 resource cache {f}", .{status.fmt(&man)});
        const digest = if (status == .hit) man.hitDigestHex() else miss: {
            // The digest only depends on the .manifest file, so we can
            // get the digest now and write the .res directly to the cache
            const digest = man.missDigestHex();

            const o_sub_path = try fs.path.join(arena, &.{ "o", &digest });
            var o_dir = try comp.dirs.local_cache.handle.createDirPathOpen(io, o_sub_path, .{});
            defer o_dir.close(io);

            const in_rc_path = try comp.dirs.local_cache.join(comp.gpa, &.{
                o_sub_path, rc_basename,
            });
            const out_res_path = try comp.dirs.local_cache.join(comp.gpa, &.{
                o_sub_path, res_basename,
            });

            // In .rc files, a " within a quoted string is escaped as ""
            const fmtRcEscape = struct {
                fn formatRcEscape(bytes: []const u8, writer: *Writer) Writer.Error!void {
                    for (bytes) |byte| switch (byte) {
                        '"' => try writer.writeAll("\"\""),
                        '\\' => try writer.writeAll("\\\\"),
                        else => try writer.writeByte(byte),
                    };
                }

                pub fn fmtRcEscape(bytes: []const u8) std.fmt.Alt([]const u8, formatRcEscape) {
                    return .{ .data = bytes };
                }
            }.fmtRcEscape;

            // https://learn.microsoft.com/en-us/windows/win32/sbscs/using-side-by-side-assemblies-as-a-resource
            // WinUser.h defines:
            // CREATEPROCESS_MANIFEST_RESOURCE_ID to 1, which is the default
            // ISOLATIONAWARE_MANIFEST_RESOURCE_ID to 2, which must be used for .dlls
            const resource_id: u32 = if (comp.config.output_mode == .Lib and comp.config.link_mode == .dynamic) 2 else 1;

            // 24 is RT_MANIFEST
            const resource_type = 24;

            const input = try arena.print("{d} {d} \"{f}\"", .{
                resource_id, resource_type, fmtRcEscape(src_path),
            });

            try o_dir.writeFile(io, .{ .sub_path = rc_basename, .data = input });

            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(comp.gpa);

            try argv.appendSlice(comp.gpa, &.{
                self_exe_path,
                "rc",
                "--zig-integration",
                "/:target",
                @tagName(comp.getTarget().cpu.arch),
                "/:no-preprocess",
                "/x", // ignore INCLUDE environment variable
                "/c65001", // UTF-8 codepage
                "/:auto-includes",
                "none",
            });
            try argv.appendSlice(comp.gpa, &.{ "--", in_rc_path, out_res_path });

            try spawnZigRc(comp, win32_resource, arena, argv.items, child_progress_node);

            break :miss digest;
        };

        if (man.have_exclusive_lock) {
            man.finalize() catch |err|
                log.warn("failed to write cache manifest when compiling {q}: {t}", .{ src_path, err });
        }

        win32_resource.status = .{
            .success = .{
                .res_path = try comp.dirs.local_cache.join(comp.gpa, &.{
                    "o", &digest, res_basename,
                }),
                .lock = man.toOwnedLock(),
            },
        };
        return;
    }

    // We now know that we're compiling an .rc file
    const rc_src = win32_resource.src.rc;

    _ = try man.addInputPath(.initCwd(rc_src.src_path), .{});
    man.hash.addListOfBytes(rc_src.extra_flags);

    const rc_basename_noext = src_basename[0 .. src_basename.len - fs.path.extension(src_basename).len];

    var diagnostic: Cache.Manifest.CheckDiagnostic = undefined;
    const status = man.check(&diagnostic, child_progress_node) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.CacheCheckFailed => return comp.failWin32Resource(win32_resource, "checking cache failed: {f}", .{
            diagnostic.fmt(&man),
        }),
    };
    log.debug("win32 resource cache {f}", .{status.fmt(&man)});
    const digest = if (status == .hit) man.hitDigestHex() else miss: {
        var zig_cache_tmp_dir = try comp.dirs.local_cache.handle.createDirPathOpen(io, "tmp", .{});
        defer zig_cache_tmp_dir.close(io);

        const res_filename = try arena.print("{s}.res", .{rc_basename_noext});

        // We can't know the digest until we do the compilation,
        // so we need a temporary filename.
        const out_res_path = try comp.tmpFilePath(arena, res_filename);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(comp.gpa);

        const depfile_filename = try arena.print("{s}.d.json", .{rc_basename_noext});
        const out_dep_path = try comp.tmpFilePath(arena, depfile_filename);
        try argv.appendSlice(comp.gpa, &.{
            self_exe_path,
            "rc",
            "--zig-integration",
            "/:target",
            @tagName(comp.getTarget().cpu.arch),
            "/:depfile",
            out_dep_path,
            "/:depfile-fmt",
            "json",
            "/x", // ignore INCLUDE environment variable
            "/:auto-includes",
            @tagName(comp.rc_includes),
        });
        // While these defines are not normally present when calling rc.exe directly,
        // them being defined matches the behavior of how MSVC calls rc.exe which is the more
        // relevant behavior in this case.
        switch (rc_src.owner.optimize_mode) {
            .debug, .safe => {},
            .fast, .small => try argv.append(comp.gpa, "-DNDEBUG"),
        }
        try argv.appendSlice(comp.gpa, rc_src.extra_flags);
        try argv.appendSlice(comp.gpa, &.{ "--", rc_src.src_path, out_res_path });

        try spawnZigRc(comp, win32_resource, arena, argv.items, child_progress_node);

        // Read depfile and update cache manifest
        {
            const dep_basename = fs.path.basename(out_dep_path);
            const dep_file_contents = try zig_cache_tmp_dir.readFileAlloc(io, dep_basename, arena, .limited(50 * 1024 * 1024));
            defer arena.free(dep_file_contents);

            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, dep_file_contents, .{});
            if (value != .array) {
                return comp.failWin32Resource(win32_resource, "depfile from zig rc has unexpected format", .{});
            }

            for (value.array.items) |element| {
                if (element != .string) {
                    return comp.failWin32Resource(win32_resource, "depfile from zig rc has unexpected format", .{});
                }
                const dep_file_path = element.string;
                try man.addDiscoveredPath(.{ .discovered_path = .{ .unresolved = .initCwd(dep_file_path) } });
                switch (comp.cache_use) {
                    .whole => |whole| if (whole.cache_manifest) |whole_cache_manifest| {
                        try whole.cache_manifest_mutex.lock(io);
                        defer whole.cache_manifest_mutex.unlock(io);
                        try whole_cache_manifest.addDiscoveredPath(.{
                            .discovered_path = .{ .unresolved = .initCwd(dep_file_path) },
                        });
                    },
                    .incremental, .none => {},
                }
            }
        }

        // Rename into place.
        const digest = man.missDigestHex();
        const o_sub_path = try fs.path.join(arena, &[_][]const u8{ "o", &digest });
        var o_dir = try comp.dirs.local_cache.handle.createDirPathOpen(io, o_sub_path, .{});
        defer o_dir.close(io);
        const tmp_basename = fs.path.basename(out_res_path);
        try Io.Dir.rename(zig_cache_tmp_dir, tmp_basename, o_dir, res_filename, io);
        break :miss digest;
    };

    if (man.have_exclusive_lock) {
        // Write the updated manifest. This is a no-op if the manifest is not dirty. Note that it is
        // possible we had a hit and the manifest is dirty, for example if the file mtime changed but
        // the contents were the same, we hit the cache but the manifest is dirty and we need to update
        // it to prevent doing a full file content comparison the next time around.
        man.finalize() catch |err| {
            log.warn("failed to write cache manifest when compiling {q}: {t}", .{ rc_src.src_path, err });
        };
    }

    const res_basename = try arena.print("{s}.res", .{rc_basename_noext});

    win32_resource.status = .{
        .success = .{
            .res_path = try comp.dirs.local_cache.join(comp.gpa, &[_][]const u8{
                "o", &digest, res_basename,
            }),
            .lock = man.toOwnedLock(),
        },
    };
}

fn spawnZigRc(
    comp: *Compilation,
    win32_resource: *Win32Resource,
    arena: Allocator,
    argv: []const []const u8,
    child_progress_node: std.Progress.Node,
) !void {
    const io = comp.io;
    const gpa = comp.gpa;
    var node_name: std.ArrayList(u8) = .empty;
    defer node_name.deinit(arena);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .progress_node = child_progress_node,
    }) catch |err| return comp.failWin32Resource(win32_resource, "unable to spawn {s} rc: {t}", .{
        argv[0], err,
    });
    defer child.kill(io);

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout = multi_reader.reader(0);

    var eos_err: error{EndOfStream}!void = {};

    var client: std.zig.Client = .{
        .in = stdout,
        .out = undefined,
    };

    while (true) {
        const header = client.receiveMessageWithMultiReader(&multi_reader, .none) catch |err| switch (err) {
            error.Timeout => unreachable,
            error.EndOfStream => |e| {
                if (client.in.bufferedLen() == 0) break;
                // Better to report the crash with stderr below, but we set
                // this in case the child exits successfully while violating
                // this protocol.
                eos_err = e;
                break;
            },
            else => |e| return e,
        };
        const body = client.in.take(header.bytes_len) catch unreachable;

        switch (header.tag) {
            // We expect exactly one ErrorBundle, and if any error_bundle header is
            // sent then it's a fatal error.
            .error_bundle => {
                const error_bundle = try std.zig.Server.allocErrorBundle(gpa, body);
                return comp.failWin32ResourceWithOwnedBundle(win32_resource, error_bundle);
            },
            else => {}, // ignore other messages
        }
    }

    try multi_reader.fillRemaining(.none);

    // Just in case there's a failure that didn't send an ErrorBundle (e.g. an error return trace)
    const term = child.wait(io) catch |err| {
        return comp.failWin32Resource(win32_resource, "unable to wait for {s} rc: {t}", .{ argv[0], err });
    };

    const stderr = multi_reader.reader(1).buffered();

    switch (term) {
        .exited => |code| {
            if (code != 0) {
                log.err("zig rc failed with stderr:\n{s}", .{stderr});
                return comp.failWin32Resource(win32_resource, "zig rc exited with code {d}", .{code});
            }
        },
        .signal => |sig| {
            log.err("zig rc signaled {t} with stderr:\n{s}", .{ sig, stderr });
            return comp.failWin32Resource(win32_resource, "zig rc terminated unexpectedly", .{});
        },
        .stopped => |sig| {
            log.err("zig rc stopped {t} with stderr:\n{s}", .{ sig, stderr });
            return comp.failWin32Resource(win32_resource, "zig rc terminated unexpectedly", .{});
        },
        .unknown => {
            log.err("zig rc terminated with stderr:\n{s}", .{stderr});
            return comp.failWin32Resource(win32_resource, "zig rc terminated unexpectedly", .{});
        },
    }

    try eos_err;
}

pub fn tmpFilePath(comp: Compilation, ally: Allocator, suffix: []const u8) error{OutOfMemory}![]const u8 {
    const io = comp.io;
    const rand_int = r: {
        var x: u64 = undefined;
        io.random(@ptrCast(&x));
        break :r x;
    };
    const s = fs.path.sep_str;
    if (comp.dirs.local_cache.path) |p| {
        return ally.print("{s}" ++ s ++ "tmp" ++ s ++ "{x}-{s}", .{ p, rand_int, suffix });
    } else {
        return ally.print("tmp" ++ s ++ "{x}-{s}", .{ rand_int, suffix });
    }
}

/// Add common C compiler args between translate-c and C object compilation.
fn addCommonCCArgs(
    comp: *const Compilation,
    arena: Allocator,
    /// Uses `arena` as its allocator
    argv: *std.ArrayList([]const u8),
    ext: FileExt,
    out_dep_path: ?[]const u8,
    mod: *Module,
    c_frontend: Config.CFrontend,
) !void {
    const target = &mod.resolved_target.result;
    const is_clang = c_frontend == .clang;

    if (target_util.supports_fpic(target)) {
        // PIE needs to go before PIC because Clang interprets `-fno-PIE` to imply `-fno-PIC`, which
        // we don't necessarily want.
        try argv.append(arena, if (comp.config.pie) "-fPIE" else "-fno-PIE");
        try argv.append(arena, if (comp.config.pic) "-fPIC" else "-fno-PIC");
    }

    switch (target.os.tag) {
        .ios, .maccatalyst, .macos, .tvos, .watchos => |os| if (is_clang) {
            try argv.ensureUnusedCapacity(arena, 2);
            // Pass the proper -m<os>-version-min argument for darwin.
            const ver = target.os.version_range.semver.min;
            argv.appendAssumeCapacity(try arena.print("-m{s}{s}-version-min={d}.{d}.{d}", .{
                switch (os) {
                    .maccatalyst => "ios",
                    else => @tagName(os),
                },
                switch (target.abi) {
                    .simulator => "-simulator",
                    else => "",
                },
                ver.major,
                ver.minor,
                ver.patch,
            }));
            // This avoids a warning that sometimes occurs when
            // providing both a -target argument that contains a
            // version as well as the -mmacosx-version-min argument.
            // Zig provides the correct value in both places, so it
            // doesn't matter which one gets overridden.
            argv.appendAssumeCapacity("-Wno-overriding-option");
        },
        else => {},
    }

    if (comp.mingw_unicode_entry_point) {
        try argv.append(arena, "-municode");
    }

    try argv.ensureUnusedCapacity(arena, 2);
    switch (comp.config.debug_format) {
        .strip => {},
        .nsdi => argv.appendAssumeCapacity("-g"),
        .code_view => {
            // -g is required here because -gcodeview doesn't trigger debug info
            // generation, it only changes the type of information generated.
            argv.appendSliceAssumeCapacity(&.{ "-g", "-gcodeview" });
        },
        .dwarf => |f| {
            argv.appendAssumeCapacity("-gdwarf-4");
            switch (f) {
                .@"32" => argv.appendAssumeCapacity("-gdwarf32"),
                .@"64" => argv.appendAssumeCapacity("-gdwarf64"),
            }
        },
    }

    switch (comp.config.lto) {
        .none => try argv.append(arena, "-fno-lto"),
        .full => try argv.append(arena, "-flto=full"),
        .thin => try argv.append(arena, "-flto=thin"),
    }

    // This only works for preprocessed files. Guarded by `FileExt.clangSupportsDepFile`.
    if (out_dep_path) |p| {
        try argv.appendSlice(arena, &.{ "-MD", "-MV", "-MF", p });
    }

    // Non-preprocessed assembly files don't support these flags.
    if (ext != .assembly) {
        try argv.append(arena, if (target.os.tag == .freestanding) "-ffreestanding" else "-fhosted");

        try argv.append(arena, "-nostdinc");

        if (ext == .cpp or ext == .hpp) {
            try argv.append(arena, "-nostdinc++");
        }

        // LLVM IR files don't support these flags.
        if (ext != .ll and ext != .bc) {
            switch (mod.optimize_mode) {
                .debug => {},
                .safe => {
                    try argv.append(arena, "-D_FORTIFY_SOURCE=2");
                },
                .fast, .small => {
                    try argv.append(arena, "-DNDEBUG");
                },
            }

            switch (target.os.tag) {
                // LLVM doesn't distinguish between Solaris and illumos, but the illumos GCC fork
                // defines this macro.
                .illumos => try argv.append(arena, "-D__illumos__"),
                // Homebrew targets without LLVM support; use communities's preferred macros.
                .@"3ds" => try argv.append(arena, "-D__3DS__"),
                .wiiu => try argv.append(arena, "-D__WIIU__"),
                .@"switch" => try argv.append(arena, "-D__SWITCH__"),
                .gba => try argv.append(arena, "-D__GBA__"),
                .psx => try argv.append(arena, "-D__psx__"),
                .psp => try argv.append(arena, "-D__PSP__"),
                .vita => try argv.append(arena, "-D__vita__"),
                else => {},
            }

            if (comp.config.link_libc) {
                if (target.isGnuLibC()) {
                    const target_version = target.os.versionRange().gnuLibCVersion().?;
                    const glibc_minor_define = try arena.print("-D__GLIBC_MINOR__={d}", .{
                        target_version.minor,
                    });
                    try argv.append(arena, glibc_minor_define);
                } else if (target.isMinGW()) {
                    try argv.append(arena, "-D__MSVCRT_VERSION__=0xE00"); // use ucrt

                    const minver: u16 = @truncate(@backingInt(target.os.versionRange().windows.min) >> 16);
                    try argv.append(
                        arena,
                        try arena.print("-D_WIN32_WINNT=0x{x:0>4}", .{minver}),
                    );

                    // MinGW-w64's inline functions in headers (e.g. `fabs`), which are emitted with `linkonce_odr`
                    // linkage, sometimes cause duplicate symbol errors due to us providing the same symbols with
                    // `weak` linkage in compiler-rt or libzigc. So just disable them. Besides, they undermine the
                    // goal of moving more libc code to Zig, and they're also just kind of unnecessary since LLVM is
                    // perfectly capable of recognizing and optimizing libcalls.
                    try argv.append(arena, "-D__CRT__NO_INLINE");
                } else if (target.isFreeBSDLibC()) {
                    // https://docs.freebsd.org/en/books/porters-handbook/versions
                    const min_ver = target.os.version_range.semver.min;
                    try argv.append(arena, try arena.print("-D__FreeBSD_version={d}", .{
                        // We don't currently respect the minor and patch components. This wouldn't be particularly
                        // helpful because our abilists file only tracks major FreeBSD releases, so the link-time stub
                        // symbols would be inconsistent with header declarations.
                        min_ver.major * 100_000 + 500,
                    }));
                } else if (target.isNetBSDLibC()) {
                    const min_ver = target.os.version_range.semver.min;
                    try argv.append(arena, try arena.print("-D__NetBSD_Version__={d}", .{
                        // We don't currently respect the patch component. This wouldn't be particularly helpful because
                        // our abilists file only tracks major and minor NetBSD releases, so the link-time stub symbols
                        // would be inconsistent with header declarations.
                        (min_ver.major * 100_000_000) + (min_ver.minor * 1_000_000),
                    }));
                } else if (target.isOpenBSDLibC()) {
                    const min_ver = target.os.version_range.semver.min;
                    // The macro in sys/param.h doesn't have the leading underscores, but we don't want to pollute the
                    // global namespace in all compilation units. So we use leading underscores and modify sys/param.h
                    // to just alias this one.
                    try argv.append(arena, try arena.print("-D___OpenBSD={d}", .{
                        // Brilliantly, OpenBSD defines this macro to the year and month of the release, so we need to
                        // maintain a manual mapping here whenever we update the headers.
                        202510,
                    }));
                    // We can't avoid pollution for this one...
                    try argv.append(arena, try arena.print("-DOpenBSD{d}_{d}", .{
                        min_ver.major,
                        min_ver.minor,
                    }));
                }
            }

            if (comp.config.link_libcpp) {
                try argv.append(arena, "-isystem");
                try argv.append(arena, try fs.path.join(arena, &.{
                    comp.dirs.zig_lib.path.?, "libcxx", "include",
                }));

                try argv.append(arena, "-isystem");
                try argv.append(arena, try fs.path.join(arena, &.{
                    comp.dirs.zig_lib.path.?, "libcxxabi", "include",
                }));

                try libcxx.addCxxArgs(comp, arena, argv);
            }

            // According to Rich Felker libc headers are supposed to go before C language headers.
            // However as noted by @dimenus, appending libc headers before compiler headers breaks
            // intrinsics and other compiler specific items.
            try argv.append(arena, "-isystem");
            try argv.append(arena, try fs.path.join(arena, &.{ comp.dirs.zig_lib.path.?, "include" }));

            try argv.ensureUnusedCapacity(arena, comp.libc_include_dir_list.len * 2);
            for (comp.libc_include_dir_list) |include_dir| {
                argv.appendAssumeCapacity("-isystem");
                argv.appendAssumeCapacity(include_dir);
            }

            if (mod.resolved_target.is_native_os and mod.resolved_target.is_native_abi) {
                try argv.ensureUnusedCapacity(arena, comp.native_system_include_paths.len * 2);
                for (comp.native_system_include_paths) |include_path| {
                    argv.appendAssumeCapacity("-isystem");
                    argv.appendAssumeCapacity(include_path);
                }
            }

            if (comp.config.link_libunwind) {
                try argv.append(arena, "-isystem");
                try argv.append(arena, try fs.path.join(arena, &.{
                    comp.dirs.zig_lib.path.?, "libunwind", "include",
                }));
            }

            try argv.ensureUnusedCapacity(arena, comp.libc_framework_dir_list.len * 2);
            for (comp.libc_framework_dir_list) |framework_dir| {
                argv.appendSliceAssumeCapacity(&.{ "-iframework", framework_dir });
            }

            try argv.ensureUnusedCapacity(arena, comp.framework_dirs.len * 2);
            for (comp.framework_dirs) |framework_dir| {
                argv.appendSliceAssumeCapacity(&.{ "-F", framework_dir.path orelse "." });
            }
        }
    }

    // Only C-family files support these flags.
    switch (ext) {
        .c,
        .h,
        .cpp,
        .hpp,
        .m,
        .hm,
        .mm,
        .hmm,
        => {
            if (is_clang) {
                try argv.append(arena, "-fno-spell-checking");

                if (target.os.tag == .windows and target.abi.isGnu()) {
                    // windows.h has files such as pshpack1.h which do #pragma packing,
                    // triggering a clang warning. So for this target, we disable this warning.
                    try argv.append(arena, "-Wno-pragma-pack");
                }
            }

            if (mod.optimize_mode != .debug) {
                try argv.append(arena, "-Werror=date-time");
            }
        },
        else => {},
    }

    // Only compiled files support these flags.
    switch (ext) {
        .c,
        .h,
        .cpp,
        .hpp,
        .m,
        .hm,
        .mm,
        .hmm,
        .ll,
        .bc,
        => {
            if (mod.code_model != .default) {
                try argv.append(arena, try arena.print("-mcmodel={s}", .{@tagName(mod.code_model)}));
            }

            if (is_clang) {
                var san_arg: std.ArrayList(u8) = .empty;
                const prefix = "-fsanitize=";
                if (mod.sanitize_c != .off) {
                    if (san_arg.items.len == 0) try san_arg.appendSlice(arena, prefix);
                    try san_arg.appendSlice(arena, "undefined,");
                }
                if (mod.sanitize_thread) {
                    if (san_arg.items.len == 0) try san_arg.appendSlice(arena, prefix);
                    try san_arg.appendSlice(arena, "thread,");
                }
                if (mod.fuzz) {
                    if (san_arg.items.len == 0) try san_arg.appendSlice(arena, prefix);
                    try san_arg.appendSlice(arena, "fuzzer-no-link,");
                }
                // Chop off the trailing comma and append to argv.
                if (san_arg.pop()) |_| {
                    try argv.append(arena, san_arg.items);

                    switch (mod.sanitize_c) {
                        .off => {},
                        .trap => {
                            try argv.append(arena, "-fsanitize-trap=undefined");

                            // Same reasoning as below.
                            try argv.append(arena, "-fno-sanitize=function");
                        },
                        .full => {
                            // This check requires implementing the Itanium C++ ABI.
                            // We would make it `-fsanitize-trap=vptr`, however this check requires
                            // a full runtime due to the type hashing involved.
                            try argv.append(arena, "-fno-sanitize=vptr");

                            // It is very common, and well-defined, for a pointer on one side of a C ABI
                            // to have a different but compatible element type. Examples include:
                            // `char*` vs `uint8_t*` on a system with 8-bit bytes
                            // `const char*` vs `char*`
                            // `char*` vs `unsigned char*`
                            // Without this flag, Clang would invoke UBSAN when such an extern
                            // function was called.
                            try argv.append(arena, "-fno-sanitize=function");

                            // This is necessary because, by default, Clang instructs LLVM to embed
                            // a COFF link dependency on `libclang_rt.ubsan_standalone.a` when the
                            // UBSan runtime is used.
                            if (target.os.tag == .windows) {
                                try argv.append(arena, "-fno-rtlib-defaultlib");
                            }
                        },
                    }
                }

                if (comp.config.san_cov_trace_pc_guard) {
                    try argv.append(arena, "-fsanitize-coverage=trace-pc-guard");
                }
            }

            switch (mod.optimize_mode) {
                .debug => {
                    // Clang has -Og for compatibility with GCC, but currently it is just equivalent
                    // to -O1. Besides potentially impairing debugging, -O1/-Og significantly
                    // increases compile times.
                    try argv.append(arena, "-O0");
                },
                .safe => {
                    // See the comment in the BuildModeFastRelease case for why we pass -O2 rather
                    // than -O3 here.
                    try argv.append(arena, "-O2");
                },
                .fast => {
                    // Here we pass -O2 rather than -O3 because, although we do the equivalent of
                    // -O3 in Zig code, the justification for the difference here is that Zig
                    // has better detection and prevention of undefined behavior, so -O3 is safer for
                    // Zig code than it is for C code. Also, C programmers are used to their code
                    // running in -O2 and thus the -O3 path has been tested less.
                    try argv.append(arena, "-O2");
                },
                .small => {
                    try argv.append(arena, "-Os");
                },
            }
        },
        else => {},
    }
}

/// Add common C compiler args and Clang specific args.
pub fn addCCArgs(
    comp: *const Compilation,
    arena: Allocator,
    /// Uses `arena` as its allocator
    argv: *std.ArrayList([]const u8),
    ext: FileExt,
    out_dep_path: ?[]const u8,
    mod: *Module,
) !void {
    const target = &mod.resolved_target.result;

    // As of Clang 16.x, it will by default read extra flags from /etc/clang.
    // I'm sure the person who implemented this means well, but they have a lot
    // to learn about abstractions and where the appropriate boundaries between
    // them are. The road to hell is paved with good intentions. Fortunately it
    // can be disabled.
    try argv.append(arena, "--no-default-config");

    // We don't ever put `-fcolor-diagnostics` or `-fno-color-diagnostics` because in passthrough mode
    // we want Clang to infer it, and in normal mode we always want it off, which will be true since
    // clang will detect stderr as a pipe rather than a terminal.
    if (!comp.clang_passthrough_mode and ext.clangSupportsDiagnostics()) {
        // Make stderr more easily parseable.
        try argv.append(arena, "-fno-caret-diagnostics");
    }

    // We never want clang to invoke the system assembler for anything. So we would want
    // this option always enabled. However, it only matters for some targets. To avoid
    // "unused parameter" warnings, and to keep CLI spam to a minimum, we only put this
    // flag on the command line if it is necessary.
    if (target_util.clangMightShellOutForAssembly(target)) {
        try argv.append(arena, "-integrated-as");
    }

    const llvm_triple = try std.zig.llvm.Builder.tripleForTarget(arena, target);
    try argv.appendSlice(arena, &.{ "-target", llvm_triple });

    if (target.cpu.arch.isThumb()) {
        try argv.append(arena, switch (ext) {
            .assembly, .assembly_with_cpp => "-Wa,-mthumb",
            else => "-mthumb",
        });
    }

    if (target_util.llvmMachineAbi(target)) |mabi| {
        // Clang's integrated Arm assembler doesn't support `-mabi` yet...
        // Clang's FreeBSD driver doesn't support `-mabi` on PPC64 (ELFv2 is used anyway).
        if (!(target.cpu.arch.isArm() and (ext == .assembly or ext == .assembly_with_cpp)) and
            !(target.cpu.arch.isPowerpc64() and target.os.tag == .freebsd))
        {
            try argv.append(arena, try arena.print("-mabi={s}", .{mabi}));
        }
    }

    if (target.cpu.arch.isPowerpc()) {
        // We do not -- and probably never will -- support the IBM 128-bit `long double` format.
        // LLVM and Clang also do not have complete support for it, producing wrong values in some
        // cases. So just enforce IEEE `long double` everywhere - either binary64 or binary128
        // depending on what the OS/ABI requires.
        try argv.appendSlice(arena, &.{
            "-mabi=ieeelongdouble",
            // Clang has some truly goofy logic for emitting warnings about the
            // "current library" not supporting IEEE `long double`.
            "-Wno-unsupported-abi",
        });
    }

    if (target.cpu.arch == .hexagon) {
        try argv.append(arena, "-G0"); // Unsupported by LLD.
    }

    if (target_util.clangSupportsFloatAbiArg(target)) |style| switch (style) {
        .@"-mfloat-abi=" => {
            // TODO: softfp for arm and csky
            try argv.append(
                arena,
                try arena.print("-mfloat-abi={s}", .{if (target.abi.float() != .soft) "hard" else b: {
                    if (target.cpu.has(.arm, .fpregs)) break :b "softfp";
                    if (target.cpu.hasAny(.csky, &.{ .floate1, .float7e60 })) break :b "softfp";
                    break :b "soft";
                }}),
            );

            if (target.cpu.arch.isMips()) {
                switch (target.abi.float()) {
                    .soft => {},
                    .hard32 => {
                        try argv.append(arena, "-msingle-float");
                        if (target.cpu.arch.isMips32()) try argv.append(arena, "-mno-odd-spreg");
                    },
                    .hard64 => try argv.appendSlice(arena, if (target.cpu.arch.isMipsF64())
                        &.{ "-mfp64", "-modd-spreg" }
                    else if (target.cpu.arch.isMipsF32())
                        &.{ "-mfp32", "-mno-odd-spreg" }
                    else
                        &.{ "-mfpxx", "-mno-odd-spreg" }),
                }
            }
        },
        .@"-msoft-float, -mhard-float" => {
            try argv.append(
                arena,
                try arena.print("-m{s}-float", .{if (target.abi.float() == .soft) "soft" else "hard"}),
            );
        },
    };

    if (target.cpu.arch.isX86() and target.abi.float() == .soft) {
        // This is necessary to get the effects of the `soft-float` backend
        // subtarget feature in the frontend as well.
        try argv.append(arena, "-mgeneral-regs-only");
    }

    if (mod.patchable_function_entry > 0) {
        const pf = mod.patchable_function_entry;
        try argv.append(arena, try arena.print("-fpatchable-function-entry={}", .{pf}));
    }

    if (target.cpu.arch.isMips()) {
        try argv.append(arena, if (comp.config.pic) "-mabicalls" else "-mno-abicalls");
    }

    try comp.addCommonCCArgs(arena, argv, ext, out_dep_path, mod, comp.config.c_frontend);

    // Non-preprocessed assembly files don't support these flags.
    if (ext != .assembly) {
        // Ensure that Clang emits the `use-soft-float` function attribute. ARM and CSKY support
        // `softfp` mode, so don't emit `use-soft-float` for them.
        if (target.abi.float() == .soft and !(target.cpu.arch.isArm() or target.cpu.arch == .csky)) {
            try argv.appendSlice(arena, &.{ "-Xclang", "-msoft-float" });
        }

        if (target.cpu.arch.isMips() and !comp.config.pic) {
            try argv.append(arena, "-mno-gpopt");
        }

        if (target_util.hasRedZone(target)) {
            try argv.append(arena, if (mod.red_zone) "-mred-zone" else "-mno-red-zone");
        }

        try argv.append(arena, if (mod.omit_frame_pointer) "-fomit-frame-pointer" else "-fno-omit-frame-pointer");
        if (target.cpu.arch == .s390x) {
            try argv.append(arena, if (mod.omit_frame_pointer) "-mno-backchain" else "-mbackchain");
        }

        const ssp_buf_size = mod.stack_protector;
        if (ssp_buf_size != 0) {
            try argv.appendSlice(arena, &.{
                "-fstack-protector-strong",
                "--param",
                try arena.print("ssp-buffer-size={d}", .{ssp_buf_size}),
            });
        } else {
            try argv.append(arena, "-fno-stack-protector");
        }

        try argv.append(arena, if (mod.no_builtin) "-fno-builtin" else "-fbuiltin");

        try argv.append(arena, if (comp.config.function_sections) "-ffunction-sections" else "-fno-function-sections");
        try argv.append(arena, if (comp.config.data_sections) "-fdata-sections" else "-fno-data-sections");

        switch (mod.unwind_tables) {
            .none => {
                try argv.append(arena, "-fno-unwind-tables");
                try argv.append(arena, "-fno-asynchronous-unwind-tables");
            },
            .sync => {
                // Need to override Clang's convoluted default logic.
                try argv.append(arena, "-fno-asynchronous-unwind-tables");
                try argv.append(arena, "-funwind-tables");
            },
            .async => try argv.append(arena, "-fasynchronous-unwind-tables"),
        }
    }

    // Only compiled files support these flags.
    switch (ext) {
        .assembly,
        .assembly_with_cpp,
        .c,
        .h,
        .cpp,
        .hpp,
        .m,
        .hm,
        .mm,
        .hmm,
        .ll,
        .bc,
        => {
            const xclang_flags: []const []const u8 = switch (ext) {
                .assembly => &.{"-Xclangas"},
                .assembly_with_cpp => &.{ "-Xclang", "-Xclangas" }, // preprocessor needs the features too
                else => &.{"-Xclang"},
            };

            if (target_util.clangSupportsTargetCpuArg(target)) {
                if (target.cpu.model.llvm_name) |llvm_name| {
                    for (xclang_flags) |xclang| {
                        try argv.appendSlice(arena, &.{
                            xclang, "-target-cpu", xclang, llvm_name,
                        });
                    }
                }
            }

            // It would be really nice if there was a more compact way to communicate this info to Clang.
            const all_features_list = target.cpu.arch.allFeaturesList();
            try argv.ensureUnusedCapacity(arena, all_features_list.len * xclang_flags.len * 4);
            // Append disabled features after enabled ones, so that their effects aren't overwritten.
            var disabled_features: std.ArrayList([]const u8) = try .initCapacity(arena, all_features_list.len);
            for (all_features_list) |feature| {
                if (feature.llvm_name) |llvm_name| {
                    if (target.cpu.features.isEnabled(feature.index)) {
                        const arg = try arena.print("+{s}", .{llvm_name});
                        for (xclang_flags) |xclang| {
                            argv.appendSliceAssumeCapacity(&.{ xclang, "-target-feature", xclang, arg });
                        }
                    } else {
                        disabled_features.appendAssumeCapacity(llvm_name);
                    }
                }
            }
            for (disabled_features.items) |llvm_name| {
                const arg = try std.fmt.allocPrint(arena, "-{s}", .{llvm_name});
                for (xclang_flags) |xclang| {
                    argv.appendSliceAssumeCapacity(&.{ xclang, "-target-feature", xclang, arg });
                }
            }

            if (target.cpu.arch.isMips()) {
                for (xclang_flags) |xclang| {
                    try argv.appendSlice(arena, &.{
                        xclang,
                        "-target-feature",
                        xclang,
                        if (target.cpu.arch.isMipsN8()) "+nan2008" else "-nan2008",
                    });

                    if (!target.cpu.arch.isMipsF64()) try argv.appendSlice(arena, &.{
                        xclang,
                        "-target-feature",
                        xclang,
                        "-msa",
                    });
                }
            }

            if (target.cpu.arch.isPowerpc32()) {
                // https://github.com/llvm/llvm-project/issues/235393
                for (xclang_flags) |xclang| try argv.appendSlice(arena, &.{
                    xclang,
                    "-target-feature",
                    xclang,
                    "-crbits",
                });
            }

            if (target.cpu.arch == .x86c16) {
                for (xclang_flags) |xclang| for ([_][]const u8{ "+16bit-mode", "-32bit-mode" }) |feature| try argv.appendSlice(arena, &.{
                    xclang,
                    "-target-feature",
                    xclang,
                    feature,
                });
            }

            if (target.cpu.arch.isXtensa()) {
                // LLVM does not currently support specifying windowed vs call0 ABI any other way than
                // disabling all windowed instructions altogether. That's kind of silly because a
                // windowed core can do call0 just fine.
                for (xclang_flags) |xclang| try argv.appendSlice(arena, &.{
                    xclang,
                    "-target-feature",
                    xclang,
                    if (target.abi == .call0) "-windowed" else "+windowed",
                });
            }
        },
        else => {},
    }

    try argv.appendSlice(arena, comp.global_cc_argv);
    try argv.appendSlice(arena, mod.cc_argv);
}

fn failCObjRetryable(
    comp: *Compilation,
    c_object: *CObject,
    comptime format: []const u8,
    args: anytype,
) error{ OutOfMemory, AlreadyReported } {
    defer c_object.status = .failure_retryable;
    return comp.failCObj(c_object, format, args);
}

fn failCObj(
    comp: *Compilation,
    c_object: *CObject,
    comptime format: []const u8,
    args: anytype,
) error{ OutOfMemory, AlreadyReported } {
    @branchHint(.cold);
    const diag_bundle = blk: {
        const diag_bundle = try comp.gpa.create(CObject.Diag.Bundle);
        diag_bundle.* = .{};
        errdefer diag_bundle.destroy(comp.gpa);

        try diag_bundle.file_names.ensureTotalCapacity(comp.gpa, 1);
        diag_bundle.file_names.putAssumeCapacity(1, try comp.gpa.dupe(u8, c_object.src.src_path));

        diag_bundle.diags = try comp.gpa.alloc(CObject.Diag, 1);
        diag_bundle.diags[0] = .{};
        diag_bundle.diags[0].level = 3;
        diag_bundle.diags[0].msg = try comp.gpa.print(format, args);
        diag_bundle.diags[0].src_loc.file = 1;
        break :blk diag_bundle;
    };
    return comp.failCObjWithOwnedDiagBundle(c_object, diag_bundle);
}

fn failCObjWithOwnedDiagBundle(
    comp: *Compilation,
    c_object: *CObject,
    diag_bundle: *CObject.Diag.Bundle,
) error{ OutOfMemory, AlreadyReported } {
    @branchHint(.cold);
    assert(diag_bundle.diags.len > 0);
    {
        const io = comp.io;
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        {
            errdefer diag_bundle.destroy(comp.gpa);
            try comp.failed_c_objects.ensureUnusedCapacity(comp.gpa, 1);
        }
        comp.failed_c_objects.putAssumeCapacityNoClobber(c_object, diag_bundle);
    }
    c_object.status = .failure;
    return error.AlreadyReported;
}

fn failWin32Resource(comp: *Compilation, win32_resource: *Win32Resource, comptime format: []const u8, args: anytype) error{ OutOfMemory, AlreadyReported } {
    @branchHint(.cold);
    var bundle: ErrorBundle.Wip = try .init(comp.gpa);
    errdefer bundle.deinit();
    try bundle.addRootErrorMessage(.{
        .msg = try bundle.printString(format, args),
        .src_loc = try bundle.addSourceLocation(.{
            .src_path = try bundle.addString(switch (win32_resource.src) {
                .rc => |rc_src| rc_src.src_path,
                .manifest => |manifest_src| manifest_src,
            }),
            .line = 0,
            .column = 0,
            .span_start = 0,
            .span_main = 0,
            .span_end = 0,
        }),
    });
    const finished_bundle = try bundle.toOwnedBundle("");
    return comp.failWin32ResourceWithOwnedBundle(win32_resource, finished_bundle);
}

fn failWin32ResourceWithOwnedBundle(
    comp: *Compilation,
    win32_resource: *Win32Resource,
    err_bundle: ErrorBundle,
) error{ OutOfMemory, AlreadyReported } {
    @branchHint(.cold);
    {
        const io = comp.io;
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        try comp.failed_win32_resources.putNoClobber(comp.gpa, win32_resource, err_bundle);
    }
    win32_resource.status = .failure;
    return error.AlreadyReported;
}

pub const FileExt = enum {
    c,
    cpp,
    h,
    hpp,
    hm,
    hmm,
    m,
    mm,
    ll,
    bc,
    assembly,
    assembly_with_cpp,
    shared_library,
    object,
    static_library,
    zig,
    def,
    rc,
    res,
    manifest,
    unknown,

    pub fn clangNeedsLanguageOverride(ext: FileExt) bool {
        return switch (ext) {
            .h,
            .hpp,
            .hm,
            .hmm,
            => true,

            .c,
            .cpp,
            .m,
            .mm,
            .ll,
            .bc,
            .assembly,
            .assembly_with_cpp,
            .shared_library,
            .object,
            .static_library,
            .zig,
            .def,
            .rc,
            .res,
            .manifest,
            .unknown,
            => false,
        };
    }

    pub fn clangSupportsDiagnostics(ext: FileExt) bool {
        return switch (ext) {
            .c, .cpp, .h, .hpp, .hm, .hmm, .m, .mm, .ll, .bc => true,

            .assembly,
            .assembly_with_cpp,
            .shared_library,
            .object,
            .static_library,
            .zig,
            .def,
            .rc,
            .res,
            .manifest,
            .unknown,
            => false,
        };
    }

    pub fn clangSupportsDepFile(ext: FileExt) bool {
        return switch (ext) {
            .assembly_with_cpp, .c, .cpp, .h, .hpp, .hm, .hmm, .m, .mm => true,

            .ll,
            .bc,
            .assembly,
            .shared_library,
            .object,
            .static_library,
            .zig,
            .def,
            .rc,
            .res,
            .manifest,
            .unknown,
            => false,
        };
    }

    pub fn canonicalName(ext: FileExt, target: *const Target) [:0]const u8 {
        return switch (ext) {
            .c => ".c",
            .cpp => ".cpp",
            .h => ".h",
            .hpp => ".hpp",
            .hm => ".hm",
            .hmm => ".hmm",
            .m => ".m",
            .mm => ".mm",
            .ll => ".ll",
            .bc => ".bc",
            .assembly => ".s",
            .assembly_with_cpp => ".S",
            .shared_library => target.dynamicLibSuffix(),
            .object => target.ofmt.fileExt(target.cpu.arch),
            .static_library => target.staticLibSuffix(),
            .zig => ".zig",
            .def => ".def",
            .rc => ".rc",
            .res => ".res",
            .manifest => ".manifest",
            .unknown => "",
        };
    }

    /// The value accepted by "zig clang -x <lang>" and passed to "clang -x <lang>".
    pub fn toLang(ext: FileExt) ?[]const u8 {
        return switch (ext) {
            else => null,
            .c => "c",
            .h => "c-header",
            .cpp => "c++",
            .hpp => "c++-header",
            .m => "objective-c",
            .hm => "objective-c-header",
            .mm => "objective-c++",
            .hmm => "objective-c++-header",
            .assembly => "assembler",
            .assembly_with_cpp => "assembler-with-cpp",
        };
    }

    /// Supported languages for "zig clang -x <lang>".
    /// Loosely based on llvm-project/clang/include/clang/Driver/Types.def
    pub const from_lang = std.StaticStringMap(FileExt).initComptime(init: {
        var init: []const struct { []const u8, FileExt } = &.{};
        for (std.enums.values(FileExt)) |file_ext| if (file_ext.toLang()) |lang| {
            init = init ++ .{.{ lang, file_ext }};
        };
        break :init init;
    });
};

pub fn hasObjectExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".o") or
        mem.endsWith(u8, filename, ".lo") or
        mem.endsWith(u8, filename, ".obj") or
        mem.endsWith(u8, filename, ".rmeta") or
        mem.endsWith(u8, filename, ".spv");
}

pub fn hasStaticLibraryExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".a") or
        mem.endsWith(u8, filename, ".lib") or
        mem.endsWith(u8, filename, ".rlib");
}

pub fn hasCExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".c");
}

pub fn hasCHExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".h");
}

pub fn hasCppExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".C") or
        mem.endsWith(u8, filename, ".cc") or
        mem.endsWith(u8, filename, ".cp") or
        mem.endsWith(u8, filename, ".CPP") or
        mem.endsWith(u8, filename, ".cpp") or
        mem.endsWith(u8, filename, ".cxx") or
        mem.endsWith(u8, filename, ".c++");
}

pub fn hasCppHExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".hh") or
        mem.endsWith(u8, filename, ".hpp") or
        mem.endsWith(u8, filename, ".hxx");
}

pub fn hasObjCExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".m");
}

pub fn hasObjCHExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".hm");
}

pub fn hasObjCppExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".M") or
        mem.endsWith(u8, filename, ".mm");
}

pub fn hasObjCppHExt(filename: []const u8) bool {
    return mem.endsWith(u8, filename, ".hmm");
}

pub fn hasSharedLibraryExt(filename: []const u8) bool {
    if (mem.endsWith(u8, filename, ".so") or
        mem.endsWith(u8, filename, ".dll") or
        mem.endsWith(u8, filename, ".dylib") or
        mem.endsWith(u8, filename, ".tbd"))
    {
        return true;
    }
    // Look for .so.X, .so.X.Y, .so.X.Y.Z.*
    var it = mem.splitScalar(u8, filename, '.');
    _ = it.first();
    var so_txt = it.next() orelse return false;
    while (!mem.eql(u8, so_txt, "so")) {
        so_txt = it.next() orelse return false;
    }
    const n1 = it.next() orelse return false;
    const n2 = it.next();
    const n3 = it.next();

    _ = std.fmt.parseInt(u32, n1, 10) catch return false;
    if (n2) |x| _ = std.fmt.parseInt(u32, x, 10) catch return false;
    if (n3) |x| _ = std.fmt.parseInt(u32, x, 10) catch return false;

    return true;
}

pub fn classifyFileExt(filename: []const u8) FileExt {
    if (hasCExt(filename)) {
        return .c;
    } else if (hasCHExt(filename)) {
        return .h;
    } else if (hasCppExt(filename)) {
        return .cpp;
    } else if (hasCppHExt(filename)) {
        return .hpp;
    } else if (hasObjCExt(filename)) {
        return .m;
    } else if (hasObjCHExt(filename)) {
        return .hm;
    } else if (hasObjCppExt(filename)) {
        return .mm;
    } else if (hasObjCppHExt(filename)) {
        return .hmm;
    } else if (mem.endsWith(u8, filename, ".ll")) {
        return .ll;
    } else if (mem.endsWith(u8, filename, ".bc")) {
        return .bc;
    } else if (mem.endsWith(u8, filename, ".s")) {
        return .assembly;
    } else if (mem.endsWith(u8, filename, ".S")) {
        return .assembly_with_cpp;
    } else if (mem.endsWith(u8, filename, ".zig")) {
        return .zig;
    } else if (hasStaticLibraryExt(filename)) {
        return .static_library;
    } else if (hasObjectExt(filename)) {
        return .object;
    } else if (mem.endsWith(u8, filename, ".def")) {
        return .def;
    } else if (std.ascii.endsWithIgnoreCase(filename, ".rc")) {
        return .rc;
    } else if (std.ascii.endsWithIgnoreCase(filename, ".res")) {
        return .res;
    } else if (std.ascii.endsWithIgnoreCase(filename, ".manifest")) {
        return .manifest;
    } else if (hasSharedLibraryExt(filename)) { // currently the only check that doesn't only look at the end, thus goes last
        return .shared_library;
    } else {
        return .unknown;
    }
}

test "classifyFileExt" {
    try std.testing.expectEqual(FileExt.cpp, classifyFileExt("foo.cc"));
    try std.testing.expectEqual(FileExt.m, classifyFileExt("foo.m"));
    try std.testing.expectEqual(FileExt.mm, classifyFileExt("foo.mm"));
    try std.testing.expectEqual(FileExt.unknown, classifyFileExt("foo.nim"));
    try std.testing.expectEqual(FileExt.shared_library, classifyFileExt("foo.so"));
    try std.testing.expectEqual(FileExt.shared_library, classifyFileExt("foo.so.1"));
    try std.testing.expectEqual(FileExt.shared_library, classifyFileExt("foo.so.1.2"));
    try std.testing.expectEqual(FileExt.shared_library, classifyFileExt("foo.so.1.2.3"));
    try std.testing.expectEqual(FileExt.shared_library, classifyFileExt("foo.so.1.2.3.4"));
    try std.testing.expectEqual(FileExt.shared_library, classifyFileExt("foo.so.1.2.3.dev4"));
    try std.testing.expectEqual(FileExt.static_library, classifyFileExt("foo.so.1.a"));
    try std.testing.expectEqual(FileExt.zig, classifyFileExt("foo.zig"));
}

fn get_libc_crt_file(comp: *Compilation, arena: Allocator, basename: []const u8) !Cache.Path {
    return (try crtFilePath(&comp.crt_files, basename)) orelse {
        const lci = comp.libc_installation orelse return error.LibCInstallationNotAvailable;
        const crt_dir_path = lci.crt_dir orelse return error.LibCInstallationMissingCrtDir;
        const full_path = try fs.path.join(arena, &[_][]const u8{ crt_dir_path, basename });
        return Cache.Path.initCwd(full_path);
    };
}

pub fn crtFileAsString(comp: *Compilation, arena: Allocator, basename: []const u8) ![]const u8 {
    const path = try get_libc_crt_file(comp, arena, basename);
    return path.toString(arena);
}

fn crtFilePath(crt_files: *std.StringHashMapUnmanaged(CrtFile), basename: []const u8) Allocator.Error!?Cache.Path {
    const crt_file = crt_files.get(basename) orelse return null;
    return crt_file.full_object_path;
}

fn wantBuildLibUnwindFromSource(comp: *Compilation) bool {
    const is_exe_or_dyn_lib = switch (comp.config.output_mode) {
        .Obj => false,
        .Lib => comp.config.link_mode == .dynamic,
        .Exe => true,
    };
    const ofmt = comp.root_mod.resolved_target.result.ofmt;
    return is_exe_or_dyn_lib and comp.config.link_libunwind and ofmt != .c;
}

pub fn setAllocFailure(comp: *Compilation) void {
    @branchHint(.cold);
    log.debug("memory allocation failure", .{});
    comp.alloc_failure_occurred = true;
}

/// Assumes that Compilation mutex is locked.
/// See also `lockAndSetMiscFailure`.
pub fn setMiscFailure(
    comp: *Compilation,
    tag: MiscTask,
    comptime format: []const u8,
    args: anytype,
) void {
    comp.misc_failures.ensureUnusedCapacity(comp.gpa, 1) catch return comp.setAllocFailure();
    const msg = comp.gpa.print(format, args) catch return comp.setAllocFailure();
    const gop = comp.misc_failures.getOrPutAssumeCapacity(tag);
    if (gop.found_existing) {
        gop.value_ptr.deinit(comp.gpa);
    }
    gop.value_ptr.* = .{ .msg = msg };
}

/// See also `setMiscFailure`.
pub fn lockAndSetMiscFailure(
    comp: *Compilation,
    tag: MiscTask,
    comptime format: []const u8,
    args: anytype,
) void {
    const io = comp.io;
    comp.mutex.lockUncancelable(io);
    defer comp.mutex.unlock(io);
    return setMiscFailure(comp, tag, format, args);
}

pub fn dumpArgv(io: Io, argv: []const []const u8) Io.Cancelable!void {
    var buffer: [64]u8 = undefined;
    const stderr = try io.lockStderr(&buffer, null);
    defer io.unlockStderr();
    const w = &stderr.file_writer.interface;
    return dumpArgvWriter(w, argv) catch |err| switch (err) {
        error.WriteFailed => switch (stderr.file_writer.err.?) {
            error.Canceled => |e| return e,
            else => return,
        },
    };
}

fn dumpArgvWriter(w: *Io.Writer, argv: []const []const u8) Io.Writer.Error!void {
    for (argv, 0..) |arg, i| {
        if (i != 0) try w.writeByte(' ');
        try w.writeAll(arg);
    }
    try w.writeByte('\n');
}

pub fn getZigBackend(comp: Compilation) std.lang.CompilerBackend {
    const target = &comp.root_mod.resolved_target.result;
    return std.zig.compilerBackend(target, comp.config.use_llvm);
}

pub const SubUpdateError = UpdateError || error{AlreadyReported};
pub fn updateSubCompilation(
    parent_comp: *Compilation,
    sub_comp: *Compilation,
    misc_task: MiscTask,
    prog_node: std.Progress.Node,
) SubUpdateError!void {
    {
        const sub_node = prog_node.start(@tagName(misc_task), 0);
        defer sub_node.end();

        try sub_comp.update(sub_node);
    }

    // Look for compilation errors in this sub compilation
    const gpa = parent_comp.gpa;

    var errors = try sub_comp.getAllErrorsAlloc();
    defer errors.deinit(gpa);

    if (errors.errorMessageCount() > 0) {
        parent_comp.mutex.lockUncancelable(parent_comp.io);
        defer parent_comp.mutex.unlock(parent_comp.io);
        try parent_comp.misc_failures.ensureUnusedCapacity(gpa, 1);
        parent_comp.misc_failures.putAssumeCapacityNoClobber(misc_task, .{
            .msg = try gpa.print("sub-compilation of {t} failed", .{misc_task}),
            .children = errors,
        });
        errors = .empty; // ownership moved to the failures map
        return error.AlreadyReported;
    }
}

fn buildOutputFromZig(
    comp: *Compilation,
    src_basename: []const u8,
    root_name: []const u8,
    output_mode: std.lang.OutputMode,
    link_mode: std.lang.LinkMode,
    misc_task_tag: MiscTask,
    prog_node: std.Progress.Node,
    options: RtOptions,
    out: *?CrtFile,
) SubUpdateError!void {
    const tracy_trace = trace(@src());
    defer tracy_trace.end();

    const gpa = comp.gpa;
    const io = comp.io;
    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    assert(output_mode != .Exe);

    const strip = comp.compilerRtStrip();
    const optimize_mode = comp.compilerRtOptMode();

    const config = Config.resolve(.{
        .output_mode = output_mode,
        .link_mode = link_mode,
        .resolved_target = comp.root_mod.resolved_target,
        .is_test = false,
        .have_zcu = true,
        .emit_bin = true,
        .root_optimize_mode = optimize_mode,
        .root_strip = strip,
        .link_libc = comp.config.link_libc,
        .any_unwind_tables = comp.root_mod.unwind_tables != .none,
        .any_error_tracing = false,
        .root_error_tracing = false,
        .pic = comp.config.pic,
        .lto = if (options.allow_lto) comp.config.lto else .none,
        .function_sections = true,
        .data_sections = true,
    }) catch |err| {
        comp.lockAndSetMiscFailure(misc_task_tag, "sub-compilation of {t} failed: failed to resolve compilation config: {t}", .{ misc_task_tag, err });
        return error.AlreadyReported;
    };

    const root_mod = Module.create(arena, .{
        .paths = .{
            .root = .zig_lib_root,
            .root_src_path = src_basename,
        },
        .fully_qualified_name = "root",
        .inherited = .{
            .resolved_target = comp.root_mod.resolved_target,
            .strip = strip,
            .stack_check = false,
            .stack_protector = 0,
            .red_zone = comp.root_mod.red_zone,
            .omit_frame_pointer = comp.root_mod.omit_frame_pointer,
            .unwind_tables = comp.root_mod.unwind_tables,
            .optimize_mode = optimize_mode,
            .no_builtin = true,
            .code_model = comp.root_mod.code_model,
            .error_tracing = false,
            .valgrind = if (options.checks_valgrind) comp.root_mod.valgrind else null,
        },
        .global = config,
        .cc_argv = &.{},
        .parent = null,
    }) catch |err| {
        comp.lockAndSetMiscFailure(misc_task_tag, "sub-compilation of {t} failed: failed to create module: {t}", .{ misc_task_tag, err });
        return error.AlreadyReported;
    };

    const parent_whole_cache: ?ParentWholeCache = switch (comp.cache_use) {
        .whole => |whole| .{
            .manifest = whole.cache_manifest.?,
            .mutex = &whole.cache_manifest_mutex,
            .prefix_map = .{
                0, // cwd is the same
                1, // zig lib dir is the same
                3, // local cache is mapped to global cache
                3, // global cache is the same
                0, // build root is not provided
            },
        },
        .incremental, .none => null,
    };

    var sub_create_diag: CreateDiagnostic = undefined;
    const sub_compilation = Compilation.create(gpa, arena, io, &sub_create_diag, .{
        .thread_limit = comp.thread_limit,
        .dirs = comp.dirs.withoutLocalCache(),
        .cache_mode = .whole,
        .parent_whole_cache = parent_whole_cache,
        .self_exe_path = comp.self_exe_path,
        .config = config,
        .root_mod = root_mod,
        .root_name = root_name,
        .libc_installation = comp.libc_installation,
        .emit_bin = .yes_cache,
        .verbose_cc = comp.verbose_cc,
        .verbose_link = comp.verbose_link,
        .clang_passthrough_mode = comp.clang_passthrough_mode,
        .skip_linker_dependencies = true,
        .environ_map = comp.environ_map,
    }) catch |err| switch (err) {
        error.CreateFail => {
            comp.lockAndSetMiscFailure(misc_task_tag, "sub-compilation of {t} failed: {f}", .{ misc_task_tag, sub_create_diag });
            return error.AlreadyReported;
        },
        else => |e| return e,
    };
    defer sub_compilation.destroy();

    try comp.updateSubCompilation(sub_compilation, misc_task_tag, prog_node);

    const crt_file = try sub_compilation.toCrtFile();
    assert(out.* == null);
    out.* = crt_file;

    try comp.queuePrelinkTaskMode(crt_file.full_object_path, false, &config);
}

pub const CrtFileOptions = struct {
    function_sections: bool = true,
    data_sections: bool = true,
    pic: ?bool = null,
    no_builtin: ?bool = null,

    allow_lto: bool = true,
};

pub fn build_crt_file(
    comp: *Compilation,
    root_name: []const u8,
    output_mode: std.lang.OutputMode,
    misc_task_tag: MiscTask,
    prog_node: std.Progress.Node,
    /// These elements have to get mutated to add the owner module after it is
    /// created within this function.
    c_source_files: []CSourceFile,
    options: CrtFileOptions,
) SubUpdateError!void {
    const tracy_trace = trace(@src());
    defer tracy_trace.end();

    const gpa = comp.gpa;
    const io = comp.io;
    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const target = &comp.root_mod.resolved_target.result;

    const basename = try std.zig.binNameAlloc(gpa, .{
        .root_name = root_name,
        .cpu_arch = target.cpu.arch,
        .os_tag = target.os.tag,
        .ofmt = target.ofmt,
        .abi = target.abi,
        .output_mode = output_mode,
    });

    const config = Config.resolve(.{
        .output_mode = output_mode,
        .resolved_target = comp.root_mod.resolved_target,
        .is_test = false,
        .have_zcu = false,
        .emit_bin = true,
        .root_optimize_mode = comp.compilerRtOptMode(),
        .root_strip = comp.compilerRtStrip(),
        .link_libc = false,
        .any_unwind_tables = comp.root_mod.unwind_tables != .none,
        // Some CRT objects (e.g. musl's rcrt1.o and Scrt1.o) are opinionated about PIC.
        .pic = options.pic orelse comp.config.pic,
        .lto = switch (output_mode) {
            .Lib => if (options.allow_lto) comp.config.lto else .none,
            .Obj, .Exe => .none,
        },
        .function_sections = options.function_sections,
        .data_sections = options.data_sections,
    }) catch |err| {
        comp.lockAndSetMiscFailure(misc_task_tag, "sub-compilation of {t} failed: failed to resolve compilation config: {t}", .{ misc_task_tag, err });
        return error.AlreadyReported;
    };
    const root_mod = Module.create(arena, .{
        .paths = .{
            .root = .zig_lib_root,
            .root_src_path = "",
        },
        .fully_qualified_name = "root",
        .inherited = .{
            .resolved_target = comp.root_mod.resolved_target,
            .strip = comp.compilerRtStrip(),
            .stack_check = false,
            .stack_protector = 0,
            .sanitize_c = .off,
            .sanitize_thread = false,
            .red_zone = comp.root_mod.red_zone,
            .omit_frame_pointer = comp.root_mod.omit_frame_pointer,
            .valgrind = false,
            .unwind_tables = comp.root_mod.unwind_tables,
            .optimize_mode = comp.compilerRtOptMode(),
            // Some libcs (e.g. musl) are opinionated about -fno-builtin.
            .no_builtin = options.no_builtin orelse comp.root_mod.no_builtin,
            .code_model = comp.root_mod.code_model,
        },
        .global = config,
        .cc_argv = &.{},
        .parent = null,
    }) catch |err| {
        comp.lockAndSetMiscFailure(misc_task_tag, "sub-compilation of {t} failed: failed to create module: {t}", .{ misc_task_tag, err });
        return error.AlreadyReported;
    };

    for (c_source_files) |*item| {
        item.owner = root_mod;
    }

    var sub_create_diag: CreateDiagnostic = undefined;
    const sub_compilation = Compilation.create(gpa, arena, io, &sub_create_diag, .{
        .thread_limit = comp.thread_limit,
        .dirs = comp.dirs.withoutLocalCache(),
        .self_exe_path = comp.self_exe_path,
        .cache_mode = .whole,
        .config = config,
        .root_mod = root_mod,
        .root_name = root_name,
        .libc_installation = comp.libc_installation,
        .emit_bin = .yes_cache,
        .c_source_files = c_source_files,
        .verbose_cc = comp.verbose_cc,
        .verbose_link = comp.verbose_link,
        .clang_passthrough_mode = comp.clang_passthrough_mode,
        .skip_linker_dependencies = true,
        .environ_map = comp.environ_map,
    }) catch |err| switch (err) {
        error.CreateFail => {
            comp.lockAndSetMiscFailure(misc_task_tag, "sub-compilation of {t} failed: {f}", .{ misc_task_tag, sub_create_diag });
            return error.AlreadyReported;
        },
        else => |e| return e,
    };
    defer sub_compilation.destroy();

    try comp.updateSubCompilation(sub_compilation, misc_task_tag, prog_node);

    const crt_file = try sub_compilation.toCrtFile();
    try comp.queuePrelinkTaskMode(crt_file.full_object_path, false, &config);

    {
        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        try comp.crt_files.ensureUnusedCapacity(gpa, 1);
        comp.crt_files.putAssumeCapacityNoClobber(basename, crt_file);
    }
}

/// If `must_link` is set, then static library inputs will have all member objects linked into the
/// output, instead of only those required to resolve symbol references.
pub fn queuePrelinkTaskMode(comp: *Compilation, path: Cache.Path, must_link: bool, config: *const Compilation.Config) Io.Cancelable!void {
    try comp.queuePrelinkTasks(switch (config.output_mode) {
        .Exe => unreachable,
        .Obj => &.{.{ .load_object = path }},
        .Lib => &.{switch (config.link_mode) {
            .static => .{ .load_archive = .{ .path = path, .must_link = must_link } },
            .dynamic => .{ .load_dso = path },
        }},
    });
}

/// Only valid to call during `update`.
pub fn queuePrelinkTasks(comp: *Compilation, tasks: []const link.PrelinkTask) Io.Cancelable!void {
    if (tasks.len > 0) {
        if (comp.bin_file) |lf| assert(!lf.post_prelink);
    }
    comp.link_prog_node.increaseEstimatedTotalItems(tasks.len);
    try comp.link_queue.enqueuePrelink(comp, tasks);
}

pub fn toCrtFile(comp: *Compilation) Allocator.Error!CrtFile {
    return .{
        .full_object_path = .{
            .root_dir = comp.dirs.local_cache,
            .sub_path = try fs.path.join(comp.gpa, &.{
                "o",
                &Cache.binToHex(comp.digest.?),
                comp.emit_bin.?,
            }),
        },
        .lock = comp.cache_use.whole.moveLock(),
    };
}

pub fn getCrtPaths(
    comp: *Compilation,
    arena: Allocator,
) error{ OutOfMemory, LibCInstallationMissingCcDir, LibCInstallationMissingCrtDir }!LibCInstallation.CrtPaths {
    const target = &comp.root_mod.resolved_target.result;
    return getCrtPathsInner(arena, target, comp.config, comp.libc_installation, &comp.crt_files);
}

fn getCrtPathsInner(
    arena: Allocator,
    target: *const std.Target,
    config: Config,
    libc_installation: ?*const LibCInstallation,
    crt_files: *std.StringHashMapUnmanaged(CrtFile),
) error{ OutOfMemory, LibCInstallationMissingCcDir, LibCInstallationMissingCrtDir }!LibCInstallation.CrtPaths {
    const basenames = LibCInstallation.CrtBasenames.get(.{
        .target = target,
        .link_libc = config.link_libc,
        .output_mode = config.output_mode,
        .link_mode = config.link_mode,
        .pie = config.pie,
    });
    if (libc_installation) |lci| return lci.resolveCrtPaths(arena, basenames, target);

    return .{
        .crt0 = if (basenames.crt0) |basename| try crtFilePath(crt_files, basename) else null,
        .crti = if (basenames.crti) |basename| try crtFilePath(crt_files, basename) else null,
        .crtbegin = if (basenames.crtbegin) |basename| try crtFilePath(crt_files, basename) else null,
        .crtend = if (basenames.crtend) |basename| try crtFilePath(crt_files, basename) else null,
        .crtn = if (basenames.crtn) |basename| try crtFilePath(crt_files, basename) else null,
    };
}

pub fn addLinkLib(comp: *Compilation, lib_name: []const u8) !void {
    // Avoid deadlocking on building import libs such as kernel32.lib
    // This can happen when the user uses `build-exe foo.obj -lkernel32` and
    // then when we create a sub-Compilation for zig libc, it also tries to
    // build kernel32.lib.
    if (comp.skip_linker_dependencies) return;
    const target = &comp.root_mod.resolved_target.result;
    if (target.os.tag != .windows or target.ofmt == .c) return;

    // This happens when an `extern "foo"` function is referenced.
    // If we haven't seen this library yet and we're targeting Windows, we need
    // to queue up a work item to produce the DLL import library for this.
    const gop = try comp.windows_libs.getOrPut(comp.gpa, lib_name);
    if (!gop.found_existing) {
        errdefer _ = comp.windows_libs.pop();
        gop.key_ptr.* = try comp.gpa.dupe(u8, lib_name);
    }
}

/// This decides the optimization mode for all zig-provided libraries, including
/// compiler-rt, libcxx, libc, libunwind, etc.
pub fn compilerRtOptMode(comp: Compilation) std.lang.Optimize {
    if (comp.debug_compiler_runtime_libs) |mode| {
        return mode;
    }
    const target = &comp.root_mod.resolved_target.result;
    switch (comp.root_mod.optimize_mode) {
        .debug, .safe => return target_util.defaultCompilerRtOptimizeMode(target),
        .fast => return .fast,
        .small => return .small,
    }
}

/// This decides whether to strip debug info for all zig-provided libraries, including
/// compiler-rt, libcxx, libc, libunwind, etc.
pub fn compilerRtStrip(comp: Compilation) bool {
    return comp.root_mod.strip;
}

pub const EvalZigLlvmProcessDiagnostics = union(enum) {
    spawn_err: std.process.SpawnError,
    read_stderr_err: Io.File.Reader.Error,
    write_rsp_file_err: struct {
        path: []const u8,
        err: (Io.File.OpenError || Io.File.Writer.Error),
    },
    pub fn format(diags: EvalZigLlvmProcessDiagnostics, w: *Writer) Writer.Error!void {
        switch (diags) {
            .spawn_err => |err| try w.print(
                "failed to spawn: {t}",
                .{err},
            ),
            .read_stderr_err => |err| try w.print(
                "failed to read stderr: {t}",
                .{err},
            ),
            .write_rsp_file_err => |write_rsp_file| try w.print(
                "failed to write '{s}': {t}",
                .{ write_rsp_file.path, write_rsp_file.err },
            ),
        }
    }
};
pub const EvalZigLlvmProcessResult = struct {
    term: std.process.Child.Term,
    stderr: []const u8,
};

/// Assumes that `opts.argv` is a Zig LLVM wrapper subcommand (e.g. `zig clang ...`), and attempts
/// to spawn it; first trying to spawn it directly, but upon `error.NameTooLong`, falling back to
/// writing a response file and passing it to the command (e.g. `zig clang @path/to/args.rsp`).
pub fn evalZigLlvmProcess(
    comp: *const Compilation,
    arena: Allocator,
    diags: *EvalZigLlvmProcessDiagnostics,
    argv: []const []const u8,
) error{ EvalZigLlvmFail, OutOfMemory, Canceled }!EvalZigLlvmProcessResult {
    const io = comp.io;

    if (std.process.spawn(io, .{
        .argv = argv,
        .stdin = if (comp.clang_passthrough_mode) .inherit else .ignore,
        .stdout = if (comp.clang_passthrough_mode) .inherit else .ignore,
        .stderr = if (comp.clang_passthrough_mode) .inherit else .pipe,
    })) |child| {
        return comp.finishEvalZigLlvmProcess(arena, child, diags);
    } else |err| switch (err) {
        error.Canceled => |e| return e,
        error.NameTooLong => {}, // fallback logic below
        else => |e| {
            diags.* = .{ .spawn_err = e };
            return error.EvalZigLlvmFail;
        },
    }

    // Main command line was too long; try a response file.
    const rand_int: u64 = r: {
        var x: u64 = undefined;
        io.random(@ptrCast(&x));
        break :r x;
    };
    const rsp_cache_sub_path = "tmp" ++ fs.path.sep_str ++ std.fmt.hex(rand_int) ++ ".rsp";

    const rsp_file = comp.dirs.local_cache.handle.createFile(io, rsp_cache_sub_path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| {
            diags.* = .{ .write_rsp_file_err = .{
                .path = try arena.dupe(u8, rsp_cache_sub_path),
                .err = e,
            } };
            return error.EvalZigLlvmFail;
        },
    };
    defer comp.dirs.local_cache.handle.deleteFile(io, rsp_cache_sub_path) catch |err|
        log.warn("failed to delete response file {s}: {t}", .{ rsp_cache_sub_path, err });

    {
        defer rsp_file.close(io);
        var buf: [1024]u8 = undefined;
        var rsp_fw = rsp_file.writer(io, &buf);
        writeResponseFile(argv[2..], &rsp_fw.interface) catch |err| switch (err) {
            error.WriteFailed => switch (rsp_fw.err.?) {
                error.Canceled => |e| return e,
                else => |e| {
                    diags.* = .{ .write_rsp_file_err = .{
                        .path = try arena.dupe(u8, rsp_cache_sub_path),
                        .err = e,
                    } };
                    return error.EvalZigLlvmFail;
                },
            },
        };
    }

    const rsp_arg = try arena.print("@{s}{c}{s}", .{
        comp.dirs.local_cache.path orelse ".",
        fs.path.sep,
        rsp_cache_sub_path,
    });

    if (std.process.spawn(io, .{
        .argv = &.{ argv[0], argv[1], rsp_arg },
        .stdin = if (comp.clang_passthrough_mode) .inherit else .ignore,
        .stdout = if (comp.clang_passthrough_mode) .inherit else .ignore,
        .stderr = if (comp.clang_passthrough_mode) .inherit else .pipe,
    })) |child| {
        return comp.finishEvalZigLlvmProcess(arena, child, diags);
    } else |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| {
            diags.* = .{ .spawn_err = e };
            return error.EvalZigLlvmFail;
        },
    }
}
fn writeResponseFile(args: []const []const u8, w: *Writer) Writer.Error!void {
    for (args) |arg| {
        try w.writeByte('"');
        for (arg) |c| {
            switch (c) {
                '\"', '\\' => try w.writeByte('\\'),
                else => {},
            }
            try w.writeByte(c);
        }
        try w.writeAll("\"\n");
    }
    try w.flush();
}
fn finishEvalZigLlvmProcess(
    comp: *const Compilation,
    arena: Allocator,
    child_arg: std.process.Child,
    diags: *EvalZigLlvmProcessDiagnostics,
) error{ EvalZigLlvmFail, OutOfMemory, Canceled }!EvalZigLlvmProcessResult {
    const io = comp.io;
    var child = child_arg;
    defer child.kill(io);
    if (comp.clang_passthrough_mode) {
        const term = child.wait(io) catch |err| {
            diags.* = .{ .spawn_err = err };
            return error.EvalZigLlvmFail;
        };
        return .{ .stderr = &.{}, .term = term };
    }
    var stderr_reader = child.stderr.?.readerStreaming(io, &.{});
    const stderr = stderr_reader.interface.allocRemaining(arena, .unlimited) catch |err| switch (err) {
        error.StreamTooLong => unreachable, // unlimited
        error.OutOfMemory => |e| return e,
        error.ReadFailed => {
            diags.* = .{ .read_stderr_err = stderr_reader.err.? };
            return error.EvalZigLlvmFail;
        },
    };
    const term = child.wait(io) catch |err| {
        diags.* = .{ .spawn_err = err };
        return error.EvalZigLlvmFail;
    };
    return .{ .stderr = stderr, .term = term };
}
