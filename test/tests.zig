const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const mem = std.mem;
const OptimizeMode = std.builtin.Optimize;
const Step = std.Build.Step;

// Cases
const libc = @import("libc.zig");
const link = @import("link.zig");

// Implementations
pub const LibcContext = @import("src/Libc.zig");
pub const LinkContext = @import("src/Link.zig");

const ModuleTestTarget = struct {
    linkage: ?std.builtin.LinkMode = null,
    target: std.Target.Query = .{},
    optimize_mode: std.builtin.Optimize = .debug,
    link_libc: ?bool = null,
    single_threaded: ?bool = null,
    use_llvm: ?bool = null,
    use_lld: ?bool = null,
    new_linker: ?bool = null,
    pic: ?bool = null,
    strip: ?bool = null,
    function_sections: ?bool = null,
    data_sections: ?bool = null,
    skip_modules: []const []const u8 = &.{},
    /// When this is set, module tests with `.no_builtin = true` are skipped, because `-fno-builtin`
    /// is likely to conflict with some IR legalizations (e.g. those which convert operations to
    /// compiler_rt calls).
    legalize_all: bool = false,

    // This is intended for targets that, for any reason, shouldn't be run as part of a normal test
    // invocation. This could be because of a slow backend, requiring a newer LLVM version, being
    // too niche, etc.
    extra_target: bool = false,

    /// Required for SPIR-V targets.
    spirv_driver: ?SpirvDriver = null,
};

pub const SpirvDriver = enum {
    anv,
    lavapipe,
    nvidia,
    radv,

    fn platform(driver: SpirvDriver) []const u8 {
        return switch (driver) {
            .anv => "Intel",
            .lavapipe => "llvmpipe",
            .nvidia => "NVIDIA",
            .radv => "radv",
        };
    }

    fn icd(driver: SpirvDriver) []const u8 {
        return switch (driver) {
            .anv => "*intel_icd*",
            .lavapipe => "*lvp_icd*",
            .nvidia => "*nvidia_icd*",
            .radv => "*radeon_icd*",
        };
    }
};

const module_test_targets = blk: {
    // getBaselineCpuFeatures calls populateDependencies which has a O(N ^ 2) algorithm
    // (where N is roughly 160, which technically makes it O(1), but it adds up to a
    // lot of branches)
    @setEvalBranchQuota(80_000);
    break :blk [_]ModuleTestTarget{
        // Native Targets

        .{}, // 0 index must be all defaults
        .{
            .link_libc = true,
        },
        .{
            .single_threaded = true,
        },

        .{
            .optimize_mode = .fast,
        },
        .{
            .link_libc = true,
            .optimize_mode = .fast,
        },
        .{
            .optimize_mode = .fast,
            .single_threaded = true,
        },

        .{
            .optimize_mode = .safe,
        },
        .{
            .link_libc = true,
            .optimize_mode = .safe,
        },
        .{
            .optimize_mode = .safe,
            .single_threaded = true,
        },

        .{
            .optimize_mode = .small,
        },
        .{
            .link_libc = true,
            .optimize_mode = .small,
        },
        .{
            .optimize_mode = .small,
            .single_threaded = true,
        },

        .{
            .target = .{
                .ofmt = .c,
            },
            .link_libc = true,
        },

        // FreeBSD Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .freebsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .freebsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpc64,
                .os_tag = .freebsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpc64le,
                .os_tag = .freebsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .freebsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .freebsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        // Linux Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        // Disabled due to https://codeberg.org/ziglang/zig/pulls/30232#issuecomment-9203351
        //.{
        //    .target = .{
        //        .cpu_arch = .aarch64,
        //        .os_tag = .linux,
        //        .abi = .none,
        //    },
        //    .use_llvm = false,
        //    .use_lld = false,
        //    .optimize_mode = .fast,
        //    .strip = true,
        //    .skip_modules = &.{"std"}, // TODO get these passing
        //},
        //.{
        //    .target = .{
        //        .cpu_arch = .aarch64,
        //        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.neoverse_n1 },
        //        .os_tag = .linux,
        //        .abi = .none,
        //    },
        //    .use_llvm = false,
        //    .use_lld = false,
        //    .optimize_mode = .fast,
        //    .strip = true,
        //    .skip_modules = &.{"std"}, // TODO get these passing
        //},

        .{
            .target = .{
                .cpu_arch = .aarch64be,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .aarch64be,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .aarch64be,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .aarch64be,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .musl,
                .ofmt = .c,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .muslsf,
                .ofmt = .c,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .musl,
                .ofmt = .c,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .muslsf,
                .ofmt = .c,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .hexagon,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .hexagon,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .hexagon,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .loongarch32,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .loongarch32,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch32,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch32,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        // https://github.com/llvm/llvm-project/pull/209362
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32,
        //         .os_tag = .linux,
        //         .abi = .none,
        //     },
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32,
        //         .os_tag = .linux,
        //         .abi = .gnu,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },

        // https://github.com/llvm/llvm-project/pull/209362
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32el,
        //         .os_tag = .linux,
        //         .abi = .none,
        //     },
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32el,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32el,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32el,
        //         .os_tag = .linux,
        //         .abi = .gnu,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },

        .{
            .target = .{
                .cpu_arch = .mipsf64,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mipsf64el,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64el,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mipsf64n8,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64n8,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64n8,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64n8,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mipsf64n8el,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64n8el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64n8el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsf64n8el,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsn8el,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        // https://github.com/llvm/llvm-project/pull/226838
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .none,
        //     },
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .f32,
        //     },
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .sf,
        //     },
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .gnu,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6,
        //         .os_tag = .linux,
        //         .abi = .gnusf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },

        // https://github.com/llvm/llvm-project/pull/226838
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .none,
        //     },
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .f32,
        //     },
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .sf,
        //     },
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .gnu,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsr6el,
        //         .os_tag = .linux,
        //         .abi = .gnusf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },

        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .n32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .n32f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .n32sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .gnun32,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .gnun32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .n32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .n32f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .n32sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .gnun32,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .gnun32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .n32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .n32f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .n32sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .gnun32,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8,
                .os_tag = .linux,
                .abi = .gnun32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .none,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .n32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .n32f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .n32sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .musln32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .gnun32,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64n8el,
                .os_tag = .linux,
                .abi = .gnun32sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        // https://github.com/llvm/llvm-project/pull/226838
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .none,
        //     },
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .sf,
        //     },
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .n32,
        //     },
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .n32f32,
        //     },
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .n32sf,
        //     },
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .musln32,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .musln32,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .musln32sf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .musln32sf,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .gnu,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .gnusf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .gnun32,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6,
        //         .os_tag = .linux,
        //         .abi = .gnun32sf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },

        // https://github.com/llvm/llvm-project/pull/226838
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .none,
        //     },
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .sf,
        //     },
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .n32,
        //     },
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .n32f32,
        //     },
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .n32sf,
        //     },
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .musl,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .muslsf,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .musln32,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .musln32,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .musln32sf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .musln32sf,
        //     },
        //     .linkage = .dynamic,
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        //     .extra_target = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .gnu,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .gnusf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .gnun32,
        //     },
        //     .link_libc = true,
        // },
        // .{
        //     .target = .{
        //         .cpu_arch = .mips64r6el,
        //         .os_tag = .linux,
        //         .abi = .gnun32sf,
        //     },
        //     .link_libc = true,
        //     .skip_modules = &.{"std"},
        // },

        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpcle,
                .os_tag = .linux,
                .abi = .none,
            },
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpcle,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpc64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64le,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64le,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64le,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64le,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .muslf32,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .muslf32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        // TODO implement codegen airFieldParentPtr
        // TODO implement airMemmove for riscv64
        //.{
        //    .target = std.Target.Query.parse(.{
        //        .arch_os_abi = "riscv64-linux-none",
        //        .cpu_features = "baseline+v+zbb",
        //    }) catch unreachable,
        //    .use_llvm = false,
        //    .use_lld = false,
        //},
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .f32,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .muslf32,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .muslf32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .gnusf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
            .extra_target = true,
        },

        .{
            .target = .{
                .cpu_arch = .s390x,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .s390x,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .s390x,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .s390x,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .sparc64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .sparc64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .thumb,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .thumb,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .thumb,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .thumb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .thumbeb,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .thumbeb,
                .os_tag = .linux,
                .abi = .sf,
            },
            .skip_modules = &.{"std"},
        },
        .{
            .target = .{
                .cpu_arch = .thumbeb,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .thumbeb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .linux,
                .abi = .musl,
                .ofmt = .c,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .none,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
                .os_tag = .linux,
                .abi = .none,
            },
            .pic = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
                .os_tag = .linux,
                .abi = .none,
            },
            .strip = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .none,
            },
            .use_llvm = true,
            .use_lld = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .x32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .use_llvm = true,
            .use_lld = false,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .muslx32,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .muslx32,
            },
            .linkage = .dynamic,
            .link_libc = true,
            .extra_target = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .gnux32,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
            },
            .new_linker = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .new_linker = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .new_linker = true,
        },

        // Darwin Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .maccatalyst,
                .abi = .none,
            },
        },

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .macos,
                .abi = .none,
            },
        },

        // Disabled due to https://codeberg.org/ziglang/zig/pulls/30232#issuecomment-9203351
        //.{
        //    .target = .{
        //        .cpu_arch = .aarch64,
        //        .os_tag = .macos,
        //        .abi = .none,
        //    },
        //    .use_llvm = false,
        //    .use_lld = false,
        //    .optimize_mode = .fast,
        //    .strip = true,
        //},

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .maccatalyst,
                .abi = .none,
            },
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .macos,
                .abi = .none,
            },
            .use_llvm = false,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .macos,
                .abi = .none,
            },
        },

        // NetBSD Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .aarch64be,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .netbsd,
                .abi = .sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .netbsd,
                .abi = .sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .netbsd,
                .abi = .sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .netbsd,
                .abi = .sf,
            },
            .link_libc = true,
            .skip_modules = &.{"std"},
        },

        // https://github.com/llvm/llvm-project/pull/209362
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32,
        //         .os_tag = .netbsd,
        //         .abi = .none,
        //     },
        //     .link_libc = true,
        //     .extra_target = true,
        // },

        // https://github.com/llvm/llvm-project/pull/209362
        // .{
        //     .target = .{
        //         .cpu_arch = .mipsf32el,
        //         .os_tag = .netbsd,
        //         .abi = .none,
        //     },
        //     .link_libc = true,
        //     .extra_target = true,
        // },

        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .netbsd,
                .abi = .sf,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .netbsd,
                .abi = .n32sf,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .netbsd,
                .abi = .sf,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .netbsd,
                .abi = .n32sf,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .netbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        // OpenBSD Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .openbsd,
                .abi = .sf,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .powerpc64,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .sparc64,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .openbsd,
                .abi = .none,
            },
            .link_libc = true,
        },

        // SPIR-V Targets

        .{
            .target = std.Target.Query.parse(.{
                .arch_os_abi = "spirv64-vulkan",
                .cpu_features = "vulkan_v1_2+variable_pointers+float16+float64+int8+int16+int64",
            }) catch unreachable,
            .spirv_driver = .anv,
            .use_llvm = false,
            .use_lld = false,
            .skip_modules = &.{ "compiler-rt", "libc", "std" },
        },
        .{
            .target = std.Target.Query.parse(.{
                .arch_os_abi = "spirv64-vulkan",
                .cpu_features = "vulkan_v1_2+variable_pointers+float16+float64+int8+int16+int64",
            }) catch unreachable,
            .spirv_driver = .lavapipe,
            .use_llvm = false,
            .use_lld = false,
            .skip_modules = &.{ "compiler-rt", "libc", "std" },
        },
        .{
            .target = std.Target.Query.parse(.{
                .arch_os_abi = "spirv64-vulkan",
                .cpu_features = "vulkan_v1_2+variable_pointers+float16+float64+int8+int16+int64",
            }) catch unreachable,
            .spirv_driver = .nvidia,
            .use_llvm = false,
            .use_lld = false,
            .skip_modules = &.{ "compiler-rt", "libc", "std" },
        },
        .{
            .target = std.Target.Query.parse(.{
                .arch_os_abi = "spirv64-vulkan",
                .cpu_features = "vulkan_v1_2+variable_pointers+float16+float64+int8+int16+int64",
            }) catch unreachable,
            .spirv_driver = .radv,
            .use_llvm = false,
            .use_lld = false,
            .skip_modules = &.{ "compiler-rt", "libc", "std" },
        },

        // WASI Targets

        .{
            .target = .{
                .cpu_arch = .wasm32,
                .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
                .os_tag = .wasi,
                .abi = .none,
            },
            .use_llvm = false,
            .use_lld = false,
        },
        .{
            .target = .{
                .cpu_arch = .wasm32,
                .cpu_model = .{ .explicit = &std.Target.wasm.cpu.lime1 },
                .os_tag = .wasi,
                .abi = .none,
            },
            .use_llvm = false,
            .use_lld = false,
        },
        .{
            .target = .{
                .cpu_arch = .wasm32,
                .cpu_model = .{ .explicit = &std.Target.wasm.cpu.v3_0 },
                .os_tag = .wasi,
                .abi = .none,
            },
            .use_llvm = false,
            .use_lld = false,
        },
        .{
            .target = .{
                .cpu_arch = .wasm32,
                .os_tag = .wasi,
                .abi = .none,
            },
        },

        // Windows Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .windows,
                .abi = .msvc,
            },
        },
        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .windows,
                .abi = .gnu,
            },
        },
        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .windows,
                .abi = .msvc,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .windows,
                .abi = .gnu,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .windows,
                .abi = .gnu,
                .ofmt = .c,
            },
            .link_libc = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .use_llvm = false,
            .use_lld = false,
            // https://codeberg.org/ziglang/zig/issues/35537
            .skip_modules = &.{"behavior"},
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = false,
            .use_lld = false,
            // https://codeberg.org/ziglang/zig/issues/35537
            .skip_modules = &.{"behavior"},
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .link_libc = true,
        },

        // Targets with `.legalize_all = true`, to test the compiler's IR legalization passes
        //
        // Running these tests is likely to be significantly slower than the corresponding target
        // without `-flegalize-all`, so avoid adding entries here without good reason. It's useful
        // to have coverage for both big-endian and little-endian though.
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .none,
            },
            .use_llvm = true,
            .legalize_all = true,
        },
        .{
            .target = .{
                .cpu_arch = .s390x,
                .os_tag = .linux,
                .abi = .none,
            },
            .use_llvm = true,
            .legalize_all = true,
        },
    };
};

const CAbiTarget = struct {
    target: std.Target.Query = .{},
    use_llvm: ?bool = null,
    use_lld: ?bool = null,
    pic: ?bool = null,
    strip: ?bool = null,
    c_defines: []const []const u8 = &.{},
};

const c_abi_targets = blk: {
    @setEvalBranchQuota(30000);
    break :blk [_]CAbiTarget{
        // Native Targets

        .{
            .use_llvm = true,
        },

        // Linux Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .musl,
            },
        },

        .{
            .target = .{
                .cpu_arch = .aarch64be,
                .os_tag = .linux,
                .abi = .musl,
            },
        },

        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .armeb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .hexagon,
                .os_tag = .linux,
                .abi = .musl,
            },
        },

        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        // .{
        //     .target = .{
        //         .cpu_arch = .loongarch64,
        //         .os_tag = .linux,
        //         .abi = .muslf32,
        //     },
        // },
        .{
            .target = .{
                .cpu_arch = .loongarch64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mipsel,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musln32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musln32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .mips64el,
                .os_tag = .linux,
                .abi = .musln32sf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .powerpc,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .powerpc64,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .powerpc64le,
                .os_tag = .linux,
                .abi = .musl,
            },
        },

        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .muslf32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .riscv32,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .muslf32,
            },
        },
        .{
            .target = .{
                .cpu_arch = .riscv64,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .s390x,
                .os_tag = .linux,
                .abi = .musl,
            },
        },

        .{
            .target = .{
                .cpu_arch = .thumb,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .thumb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .thumbeb,
                .os_tag = .linux,
                .abi = .musl,
            },
        },
        .{
            .target = .{
                .cpu_arch = .thumbeb,
                .os_tag = .linux,
                .abi = .muslsf,
            },
        },

        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .linux,
                .abi = .musl,
            },
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .use_llvm = false,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
                .os_tag = .linux,
                .abi = .musl,
            },
            .use_llvm = false,
            .strip = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
                .os_tag = .linux,
                .abi = .musl,
            },
            .use_llvm = false,
            .pic = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .use_llvm = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .muslx32,
            },
        },

        // Windows Targets

        .{
            .target = .{
                .cpu_arch = .aarch64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = true,
        },

        .{
            .target = .{
                .cpu_arch = .x86,
                .os_tag = .windows,
                .abi = .gnu,
            },
        },

        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = false,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = false,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = false,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = true,
        },
    };
};

const LinkTarget = struct {
    target: std.Target.Query = .{},
    optimize_mode: std.builtin.Optimize = .debug,
    link_libc: bool = false,
    use_llvm: bool = false,
    use_lld: bool = false,
    use_new_linker: bool = false,
};

const link_targets = blk: {
    @setEvalBranchQuota(30000);
    break :blk [_]LinkTarget{
        // Windows
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .use_llvm = true,
            .use_lld = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            },
            .link_libc = true,
            .use_llvm = true,
            .use_lld = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .link_libc = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .use_llvm = true,
            .use_lld = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .msvc,
            },
            .link_libc = true,
            .use_llvm = true,
            .use_lld = true,
        },

        // Linux
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .none,
            },
            .use_llvm = false,
            .use_new_linker = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            },
            .link_libc = true,
            .use_llvm = false,
            .use_new_linker = true,
        },
        .{
            .target = .{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .gnu,
            },
            .link_libc = true,
            .use_llvm = false,
            .use_new_linker = true,
        },
    };
};

pub fn addStandaloneTests(
    b: *std.Build,
    optimize_modes: []const OptimizeMode,
    skip_non_native: bool,
    enable_macos_sdk: bool,
    enable_ios_sdk: bool,
    enable_symlinks_windows: bool,
) *Step {
    const step = b.step("test-standalone", "Run the standalone tests");
    const test_cases_dep_name = "standalone_test_cases";
    const test_cases_dep = b.dependency(test_cases_dep_name, .{
        .enable_ios_sdk = enable_ios_sdk,
        .enable_macos_sdk = enable_macos_sdk,
        .enable_symlinks_windows = enable_symlinks_windows,
        .simple_skip_debug = mem.findScalar(OptimizeMode, optimize_modes, .debug) == null,
        .simple_skip_release_safe = mem.findScalar(OptimizeMode, optimize_modes, .safe) == null,
        .simple_skip_release_fast = mem.findScalar(OptimizeMode, optimize_modes, .fast) == null,
        .simple_skip_release_small = mem.findScalar(OptimizeMode, optimize_modes, .small) == null,
        .skip_non_native = skip_non_native,
    });
    const test_cases_dep_step = test_cases_dep.package.default_step;
    test_cases_dep_step.name = test_cases_dep_name;
    step.dependOn(test_cases_dep.package.default_step);
    return step;
}

pub fn addCliTests(b: *std.Build) *Step {
    const step = b.step("test-cli", "Test the command line interface");
    const s = std.fs.path.sep_str;

    {
        // Test that all JIT'd commands compile.
        for (&[_][]const u8{
            "libc",
            "objcopy",
            "objdump",
            "rc",
            "reduce",
            "doc",
        }) |cmd| {
            const run_help = b.addSystemCommand(&.{ b.graph.zig_exe, cmd, "--help" });
            run_help.setName(b.fmt("zig {s} --help", .{cmd}));
            run_help.expectStdErrEqual("");
            run_help.expectExitCode(0);
            step.dependOn(&run_help.step);
        }
    }

    {
        // Test `zig init`.
        const tmp_path = b.tmpPath();
        const init_exe = b.addSystemCommand(&.{ b.graph.zig_exe, "init" });
        init_exe.setCwd(tmp_path);
        init_exe.setName("zig init");
        init_exe.expectStdOutEqual("");
        init_exe.expectStdErrEqual("info: created build.zig\n" ++
            "info: created build.zig.zon\n" ++
            "info: created src" ++ s ++ "main.zig\n" ++
            "info: created src" ++ s ++ "root.zig\n" ++
            "info: see `zig build --help` for a menu of options\n");

        // Test missing output path.
        const bad_out_arg = "-femit-bin=does" ++ s ++ "not" ++ s ++ "exist" ++ s ++ "foo.exe";
        const ok_src_arg = "src" ++ s ++ "main.zig";
        const es = if (builtin.os.tag == .windows) "\\\\" else "/";
        const expected = "error: unable to open output directory \"does" ++ es ++ "not" ++ es ++ "exist\": FileNotFound\n";
        const run_bad = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", ok_src_arg, bad_out_arg });
        run_bad.setName("zig build-exe error message for bad -femit-bin arg");
        run_bad.expectExitCode(1);
        run_bad.expectStdErrEqual(expected);
        run_bad.expectStdOutEqual("");
        run_bad.step.dependOn(&init_exe.step);

        const run_test = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test" });
        run_test.setCwd(tmp_path);
        run_test.setName("zig build test");
        run_test.expectStdOutEqual("");
        run_test.step.dependOn(&init_exe.step);

        const run_run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run" });
        run_run.setCwd(tmp_path);
        run_run.setName("zig build run");
        run_run.expectStdOutEqual("Run `zig build test` to run the tests.\n");
        run_run.expectStdErrMatch("All your codebase are belong to us.\n");
        run_run.step.dependOn(&init_exe.step);

        step.dependOn(&run_test.step);
        step.dependOn(&run_run.step);
        step.dependOn(&run_bad.step);
    }

    {
        // Test `zig init -m`.
        const tmp_path = b.tmpPath();
        const init_exe = b.addSystemCommand(&.{ b.graph.zig_exe, "init", "-m" });
        init_exe.setCwd(tmp_path);
        init_exe.setName("zig init -m");
        init_exe.expectStdOutEqual("");
        init_exe.expectStdErrEqual("info: successfully populated 'build.zig.zon' and 'build.zig'\n");
    }

    // Test Godbolt API
    if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
        const tmp_path = b.tmpPath();

        const example_zig = b.addWriteFiles().add("example.zig",
            \\// Type your code here, or load an example.
            \\export fn square(num: i32) i32 {
            \\    return num * num;
            \\}
            \\extern fn zig_panic() noreturn;
            \\pub fn panic(msg: []const u8, error_return_trace: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
            \\    _ = msg;
            \\    _ = error_return_trace;
            \\    zig_panic();
            \\}
        );

        // This is intended to be the exact CLI usage used by godbolt.org.
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build-obj", "--cache-dir" });
        run.addDirectoryArg(tmp_path);
        run.addArgs(&.{ "--name", "example", "-fno-emit-bin", "-fno-emit-h", "-fstrip", "-Ofast" });
        run.addFileArg(example_zig);
        const example_s = run.addPrefixedOutputFileArg("-femit-asm=", "example.s");

        const checkfile = b.addCheckFile(example_s, .{
            .expected_matches = &.{
                "square:",
                "mov\teax, edi",
                "imul\teax, edi",
            },
        });
        checkfile.setName("check godbolt.org CLI usage generating valid asm");

        step.dependOn(&checkfile.step);
    }

    {
        // Test `zig fmt`.
        // This test must use a temporary directory rather than a cache
        // directory because this test will be mutating the files. The cache
        // system relies on cache directories being mutated only by their
        // owners.
        const tmp_wf = b.addTempFiles();
        const unformatted_code = "    // no reason for indent";

        _ = tmp_wf.add("fmt1.zig", unformatted_code);
        _ = tmp_wf.add("fmt2.zig", unformatted_code);
        _ = tmp_wf.add("subdir/fmt3.zig", unformatted_code);

        const tmp_path = tmp_wf.getDirectory();

        // Test zig fmt affecting only the appropriate files.
        const run1 = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "fmt1.zig" });
        run1.setName("run zig fmt one file");
        run1.setCwd(tmp_path);
        run1.has_side_effects = true;
        // stdout should be file path + \n
        run1.expectStdOutEqual("fmt1.zig\n");

        // Test excluding files and directories from a run
        const run2 = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--exclude", "fmt2.zig", "--exclude", "subdir", "." });
        run2.setName("run zig fmt on directory with exclusions");
        run2.setCwd(tmp_path);
        run2.has_side_effects = true;
        run2.expectStdOutEqual("");
        run2.step.dependOn(&run1.step);

        // Test excluding non-existent file
        const run3 = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--exclude", "fmt2.zig", "--exclude", "nonexistent.zig", "." });
        run3.setName("run zig fmt on directory with non-existent exclusion");
        run3.setCwd(tmp_path);
        run3.has_side_effects = true;
        run3.expectStdOutEqual("." ++ s ++ "subdir" ++ s ++ "fmt3.zig\n");
        run3.step.dependOn(&run2.step);

        // running it on the dir, only the new file should be changed
        const run4 = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "." });
        run4.setName("run zig fmt the directory");
        run4.setCwd(tmp_path);
        run4.has_side_effects = true;
        run4.expectStdOutEqual("." ++ s ++ "fmt2.zig\n");
        run4.step.dependOn(&run3.step);

        // both files have been formatted, nothing should change now
        const run5 = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "." });
        run5.setName("run zig fmt with nothing to do");
        run5.setCwd(tmp_path);
        run5.has_side_effects = true;
        run5.expectStdOutEqual("");
        run5.step.dependOn(&run4.step);

        const unformatted_code_utf16 = "\xff\xfe \x00 \x00 \x00 \x00/\x00/\x00 \x00n\x00o\x00 \x00r\x00e\x00a\x00s\x00o\x00n\x00";
        const write6 = b.addMutateFiles(tmp_path);
        const fmt6_path = write6.add("fmt6.zig", unformatted_code_utf16);
        write6.step.dependOn(&run5.step);

        // Test `zig fmt` handling UTF-16 decoding.
        const run6 = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "." });
        run6.setName("run zig fmt convert UTF-16 to UTF-8");
        run6.setCwd(tmp_path);
        run6.has_side_effects = true;
        run6.expectStdOutEqual("." ++ s ++ "fmt6.zig\n");
        run6.step.dependOn(&write6.step);

        // TODO change this to an exact match
        const check6 = b.addCheckFile(fmt6_path, .{
            .expected_matches = &.{
                "// no reason",
            },
        });
        check6.step.dependOn(&run6.step);

        step.dependOn(&check6.step);
    }

    {
        const run_test = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build",
            "test",
            "-Dbool_true",
            "-Dbool_false=false",
            "-Dint=1234",
            "-De=two",
            "-Dstring=hello",
        });
        run_test.addArg("--build-file");
        run_test.addFileArg(b.path("test/cli/options/build.zig"));

        run_test.addArg("--cache-dir");
        run_test.addFileArg(.cache_root);

        run_test.setName("test build options");

        step.dependOn(&run_test.step);
    }

    {
        // Test (cross-)compiling for Linux using `-l` syntax. The build system only uses `-l` for
        // system libraries (and therefore only for native builds), but it is possible and legal to
        // use it when cross-compiling.
        const tmp_path = b.tmpPath();

        const build_libfoo = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build-lib",
            "-target",
            "x86_64-linux",
            "-dynamic",
        });
        const libfoo = build_libfoo.addOutputFileArg2("libfoo.so", .{ .prefix = "-femit-bin=" });

        build_libfoo.setCwd(tmp_path);
        build_libfoo.setName("zig build-lib libfoo.so");
        build_libfoo.expectStdOutEqual("");
        build_libfoo.expectStdErrEqual("");

        const build_libbar = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build-lib",
            "-target",
            "x86_64-linux",
            "-dynamic",
        });
        build_libbar.addDirectoryArg2(libfoo.dirname(), .{ .prefix = "-L" });
        build_libbar.addArg("-lfoo");
        const libbar = build_libbar.addOutputFileArg2("libbar.so", .{ .prefix = "-femit-bin=" });

        build_libbar.setCwd(tmp_path);
        build_libbar.setName("zig build-lib libbar.so");
        build_libbar.expectStdOutEqual("");
        build_libbar.expectStdErrEqual("");

        // We mainly just want to make sure the build commands complete successfully, but we may as
        // well double-check that the output is a valid ELF file.
        const check_libbar = b.addCheckFile(libbar, .{
            .expected_matches = &.{"\x7fELF"},
        });

        step.dependOn(&check_libbar.step);
    }

    return step;
}

pub const ModuleTestOptions = struct {
    test_filters: []const []const u8,
    test_target_filters: []const []const u8,
    test_extra_targets: bool,
    root_src: []const u8,
    name: []const u8,
    desc: []const u8,
    optimize_modes: []const OptimizeMode,
    include_paths: []const []const u8,
    test_only: ?TestOnly,
    skip_single_threaded: bool,
    skip_non_native: bool,
    skip_spirv: bool,
    skip_wasm: bool,
    skip_freebsd: bool,
    skip_netbsd: bool,
    skip_openbsd: bool,
    skip_windows: bool,
    skip_darwin: bool,
    skip_linux: bool,
    skip_llvm: bool,
    skip_cbe: bool,
    skip_libc: bool,
    max_rss: u64 = 0,
    no_builtin: bool = false,
    sanitize_thread: ?bool = null,
    build_options: ?*Step.Options = null,
    spirv_test_executor: ?std.Build.LazyPath = null,
    spirv_test_drivers: []const SpirvDriver = &.{},
    spirv_test_lock_dir: ?[]const u8 = null,

    pub const TestOnly = union(enum) {
        default,
        legalize,
        fuzz: OptimizeMode,
    };
};

pub fn addModuleTests(b: *std.Build, options: ModuleTestOptions) *Step {
    const step = b.step(b.fmt("test-{s}", .{options.name}), options.desc);

    const only_legalize: bool = if (options.test_only) |test_only| only_legalize: {
        const test_target: ModuleTestTarget = switch (test_only) {
            .default => .{
                .link_libc = if (std.mem.eql(u8, options.name, "libc")) true else null,
            },
            .legalize => break :only_legalize true,
            .fuzz => |optimize| .{
                .optimize_mode = optimize,
                .use_llvm = true,
            },
        };
        const resolved_target = b.resolveTargetQuery(test_target.target);
        const triple_txt = resolved_target.query.zigTriple(b.allocator) catch @panic("OOM");
        addOneModuleTest(b, step, test_target, &resolved_target, triple_txt, options);

        return step;
    } else false;

    for_targets: for (module_test_targets) |test_target| {
        if (test_target.skip_modules.len > 0) {
            for (test_target.skip_modules) |skip_mod| {
                if (std.mem.eql(u8, options.name, skip_mod)) continue :for_targets;
            }
        }

        const resolved_target = b.resolveTargetQuery(test_target.target);

        if (!options.test_extra_targets and test_target.extra_target) continue;

        if (test_target.spirv_driver) |driver| {
            for (options.spirv_test_drivers) |enabled| {
                if (enabled == driver) break;
            } else continue;
        }

        const target = &resolved_target.result;

        // SPIR-V tests are native if there's an executor available.
        if (options.skip_non_native and
            !(target.cpu.arch.isSpirv() and options.spirv_test_executor != null) and
            !std.zig.target.isNative(&resolved_target.query, target, &b.graph.host.result))
            continue;

        if (target.cpu.arch.isAarch64() and target.os.tag == .openbsd and target.ofmt == .c) {
            continue; // https://codeberg.org/ziglang/zig/issues/36766
        }

        if (std.mem.eql(u8, options.name, "libc")) {
            // The libc API tests obviously need to link libc. So for test
            // target entries where we wouldn't link libc by default, skip the
            // libc API tests.
            if (test_target.link_libc == null and !std.os.targetRequiresLibC(target)) continue;
        }

        if (options.skip_spirv and target.cpu.arch.isSpirv()) continue;
        if (options.skip_wasm and target.cpu.arch.isWasm()) continue;

        if (options.skip_freebsd and target.os.tag == .freebsd) continue;
        if (options.skip_netbsd and target.os.tag == .netbsd) continue;
        if (options.skip_openbsd and target.os.tag == .openbsd) continue;
        if (options.skip_windows and target.os.tag == .windows) continue;
        if (options.skip_darwin and target.os.tag.isDarwin()) continue;
        if (options.skip_linux and target.os.tag == .linux) continue;

        const would_use_llvm = wouldUseLlvm(test_target.use_llvm, test_target.target, test_target.optimize_mode);
        if (options.skip_llvm and would_use_llvm) continue;
        if (options.skip_cbe and target.ofmt == .c) continue;

        const triple_txt = resolved_target.query.zigTriple(b.allocator) catch @panic("OOM");

        if (options.test_target_filters.len > 0) {
            for (options.test_target_filters) |filter| {
                if (std.mem.find(u8, triple_txt, filter) != null) break;
            } else continue;
        }

        if (options.skip_libc and (test_target.link_libc == true or std.os.targetRequiresLibC(target)))
            continue;

        // We can't provide MSVC libc when cross-compiling.
        if (target.abi == .msvc and test_target.link_libc == true and builtin.os.tag != .windows)
            continue;

        if (options.skip_single_threaded and test_target.single_threaded == true)
            continue;

        if (options.no_builtin and test_target.legalize_all) {
            // `-flegalize-all` is likely to conflict with `-fno-builtin`, due to e.g. legalization
            // passes which convert arithmetic operations to compiler_rt calls.
            continue;
        }

        if (only_legalize and !test_target.legalize_all) {
            continue;
        }

        const want_this_mode = for (options.optimize_modes) |m| {
            if (m == test_target.optimize_mode) break true;
        } else false;
        if (!want_this_mode) continue;

        addOneModuleTest(b, step, test_target, &resolved_target, triple_txt, options);
    }
    return step;
}

fn addOneModuleTest(
    b: *std.Build,
    step: *Step,
    test_target: ModuleTestTarget,
    resolved_target: *const std.Build.ResolvedTarget,
    triple_txt: []const u8,
    options: ModuleTestOptions,
) void {
    const target = &resolved_target.result;
    const libc_suffix = if (test_target.link_libc == true) "-libc" else "";
    const model_txt = target.cpu.model.name;

    const these_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(options.root_src),
            .optimize = test_target.optimize_mode,
            .target = resolved_target.*,
            .link_libc = test_target.link_libc,
            .pic = test_target.pic,
            .strip = test_target.strip,
            .sanitize_thread = options.sanitize_thread,
            .single_threaded = test_target.single_threaded,
        }),
        .max_rss = options.max_rss,
        .filters = options.test_filters,
        .use_llvm = test_target.use_llvm,
        .use_lld = test_target.use_lld,
        .zig_lib_dir = b.path("lib"),
    });
    these_tests.linkage = test_target.linkage;
    these_tests.use_new_linker = test_target.new_linker;
    // https://github.com/llvm/llvm-project/issues/195561
    if (target.cpu.arch.isPowerpc()) {
        these_tests.root_module.stack_protector = false;
    }
    if (options.build_options) |build_options| {
        these_tests.root_module.addOptions("build_options", build_options);
    }
    if (test_target.function_sections) |fs| these_tests.function_sections = fs;
    if (test_target.data_sections) |ds| these_tests.data_sections = ds;
    these_tests.legalize_all = test_target.legalize_all;
    const single_threaded_suffix = if (test_target.single_threaded == true) "-single" else "";
    const backend_suffix = if (test_target.use_llvm == true)
        "-llvm"
    else if (target.ofmt == .c)
        "-cbe"
    else if (test_target.use_llvm == false)
        "-selfhosted"
    else
        "";
    const linker_suffix: []const u8 = s: {
        if (test_target.new_linker == true) break :s "-new-linker";
        if (test_target.use_lld == false) break :s "-no-lld";
        break :s "";
    };
    const linkage_name = if (test_target.linkage) |linkage| switch (linkage) {
        inline else => |t| "-" ++ @tagName(t),
    } else "";
    const use_pic = if (test_target.pic == true) "-pic" else "";
    const spirv_driver_suffix = if (test_target.spirv_driver) |driver| b.fmt("-{t}", .{driver}) else "";

    for (options.include_paths) |include_path| these_tests.root_module.addIncludePath(b.path(include_path));

    const qualified_name = b.fmt("{s}-{s}-{s}-{t}{s}{s}{s}{s}{s}{s}{s}", .{
        options.name,
        triple_txt,
        model_txt,
        test_target.optimize_mode,
        libc_suffix,
        single_threaded_suffix,
        backend_suffix,
        linker_suffix,
        linkage_name,
        use_pic,
        spirv_driver_suffix,
    });

    if (target.ofmt == .c) {
        var altered_query = test_target.target;
        altered_query.ofmt = null;

        const compile_c = b.createModule(.{
            .root_source_file = null,
            .link_libc = test_target.link_libc,
            .target = b.resolveTargetQuery(altered_query),
        });
        const compile_c_exe = b.addExecutable(.{
            .name = qualified_name,
            .root_module = compile_c,
            .zig_lib_dir = b.path("lib"),
        });

        compile_c.addCSourceFile(.{
            .file = these_tests.getEmittedBin(),
            .flags = blk: {
                const invariant_cflags: []const []const u8 = &.{
                    // Tracking issue for making the C backend generate C89 compatible code:
                    // https://github.com/ziglang/zig/issues/19468
                    "-std=c99",
                    "-Werror",

                    "-Wall",
                    "-Wembedded-directive",
                    "-Wempty-translation-unit",
                    "-Wextra",
                    "-Wgnu",
                    "-Winvalid-utf8",
                    "-Wkeyword-macro",
                    "-Woverlength-strings",

                    // Tracking issue for making the C backend generate code
                    // that does not trigger warnings:
                    // https://github.com/ziglang/zig/issues/19467

                    // spotted everywhere
                    "-Wno-builtin-requires-header",

                    // spotted on linux
                    "-Wno-braced-scalar-init",
                    "-Wno-excess-initializers",
                    "-Wno-incompatible-pointer-types-discards-qualifiers",
                    "-Wno-unused",
                    "-Wno-unused-parameter",

                    // spotted on darwin
                    "-Wno-incompatible-pointer-types",

                    // https://github.com/llvm/llvm-project/issues/153314
                    "-Wno-unterminated-string-initialization",

                    // In both Zig and C it is legal to return a pointer to a
                    // local. The C backend lowers such thing directly, so the
                    // corresponding warning in C must be disabled.
                    "-Wno-return-stack-address",
                };

                const function_data_sections = switch (target.cpu.arch) {
                    .arm,
                    .armeb,
                    .thumb,
                    .thumbeb,
                    .hexagon,
                    .powerpc,
                    .powerpcle,
                    .powerpc64,
                    .powerpc64le,
                    => true,
                    else => false,
                };

                break :blk if (function_data_sections) invariant_cflags ++ &[_][]const u8{
                    "-ffunction-sections",
                    "-fdata-sections",
                } else invariant_cflags;
            },
        });
        compile_c.addIncludePath(b.path("lib")); // for zig.h
        if (target.os.tag == .windows) {
            if (true) {
                // Unfortunately this requires about 8G of RAM for clang to compile
                // and our Windows CI runners do not have this much.
                // TODO This is not an appropriate way to work around this problem.
                step.dependOn(&these_tests.step);
                return;
            }
            if (test_target.link_libc == false) {
                compile_c_exe.subsystem = .Console;
                compile_c.linkSystemLibrary("kernel32", .{});
                compile_c.linkSystemLibrary("ntdll", .{});
            }
            if (mem.eql(u8, options.name, "std")) {
                if (test_target.link_libc == false) {
                    compile_c.linkSystemLibrary("shell32", .{});
                    compile_c.linkSystemLibrary("advapi32", .{});
                }
                compile_c.linkSystemLibrary("crypt32", .{});
                compile_c.linkSystemLibrary("ole32", .{});
            }
        }

        const run = b.addRunArtifact(compile_c_exe);
        run.skip_foreign_checks = true;
        run.enableTestRunnerMode();
        run.setName(b.fmt("run test {s}", .{qualified_name}));

        step.dependOn(&run.step);
    } else if (target.cpu.arch.isSpirv()) {
        if (options.spirv_test_executor) |executor| {
            const driver = test_target.spirv_driver.?;
            const run = b.addRunFile(executor);
            run.addArgs(&.{ "--platform", driver.platform() });
            if (options.spirv_test_lock_dir) |lock_dir| run.addArgs(&.{ "--lock-dir", lock_dir });
            run.addFileArg(these_tests.getEmittedBin());
            run.setEnvironmentVariable("VK_LOADER_DRIVERS_SELECT", driver.icd());
            run.setEnvironmentVariable("MESA_VK_IGNORE_CONFORMANCE_WARNING", "1");
            run.enableProtocolMode(.{
                // We may be competing with other CI jobs for a particular
                // device, so add some slack.
                .test_timeout_scale = 5,
            });
            run.setName(b.fmt("run test {s}", .{qualified_name}));
            step.dependOn(&run.step);
        } else {
            _ = these_tests.getEmittedBin();
            step.dependOn(&these_tests.step);
        }
    } else if (target.cpu.arch == .x86_64 and target.os.tag.isDarwin()) {
        // https://codeberg.org/ziglang/zig/issues/35267
        _ = these_tests.getEmittedBin();
        step.dependOn(&these_tests.step);
    } else {
        const run = b.addRunArtifact(these_tests);
        run.skip_foreign_checks = true;
        run.setName(b.fmt("run test {s}", .{qualified_name}));

        step.dependOn(&run.step);
    }
}

pub fn wouldUseLlvm(use_llvm: ?bool, query: std.Target.Query, optimize_mode: OptimizeMode) bool {
    if (comptime builtin.cpu.arch.endian() == .big) return true; // https://github.com/ziglang/zig/issues/25961
    if (use_llvm) |x| return x;
    if (query.ofmt == .c) return false;
    switch (optimize_mode) {
        .debug => {},
        else => return true,
    }
    const cpu_arch = query.cpu_arch orelse builtin.cpu.arch;
    const os_tag = query.os_tag orelse builtin.os.tag;
    const ofmt: std.Target.ObjectFormat = query.ofmt orelse .default(os_tag, cpu_arch);
    switch (cpu_arch) {
        .x86_64 => {
            if (std.Target.ptrBitWidth_arch_abi(cpu_arch, query.abi orelse .none) != 64) return true;
            if (os_tag == .illumos) return true;
            switch (os_tag) {
                .dragonfly,
                .freebsd,
                .netbsd,
                .openbsd,
                => return true,
                else => {},
            }
            return switch (ofmt) {
                .elf => return false,
                .macho => return true, // https://codeberg.org/ziglang/zig/issues/35267
                else => return true,
            };
        },
        .spirv32, .spirv64 => return false,
        else => return true,
    }
}

const CAbiTestOptions = struct {
    test_target_filters: []const []const u8,
    optimize_modes: []const OptimizeMode,
    skip_non_native: bool,
    skip_wasm: bool,
    skip_freebsd: bool,
    skip_netbsd: bool,
    skip_openbsd: bool,
    skip_windows: bool,
    skip_darwin: bool,
    skip_linux: bool,
    skip_llvm: bool,
    skip_cbe: bool,
    max_rss: u64 = 0,
};

pub fn addCAbiTests(b: *std.Build, options: CAbiTestOptions) *Step {
    const step = b.step("test-c-abi", "Run the C ABI tests");

    for (c_abi_targets) |c_abi_target| {
        if (options.skip_wasm and c_abi_target.target.cpu_arch != null and c_abi_target.target.cpu_arch.?.isWasm()) continue;

        if (options.skip_freebsd and c_abi_target.target.os_tag == .freebsd) continue;
        if (options.skip_netbsd and c_abi_target.target.os_tag == .netbsd) continue;
        if (options.skip_openbsd and c_abi_target.target.os_tag == .openbsd) continue;
        if (options.skip_windows and c_abi_target.target.os_tag == .windows) continue;
        if (options.skip_darwin and c_abi_target.target.os_tag != null and c_abi_target.target.os_tag.?.isDarwin()) continue;
        if (options.skip_linux and c_abi_target.target.os_tag == .linux) continue;

        const resolved_target = b.resolveTargetQuery(c_abi_target.target);
        const triple_txt = resolved_target.query.zigTriple(b.allocator) catch @panic("OOM");
        const target = &resolved_target.result;

        if (options.skip_non_native and !std.zig.target.isNative(&resolved_target.query, &resolved_target.result, &b.graph.host.result))
            continue;

        if (options.test_target_filters.len > 0) {
            for (options.test_target_filters) |filter| {
                if (std.mem.find(u8, triple_txt, filter) != null) break;
            } else continue;
        }

        for (options.optimize_modes) |optimize_mode| {
            const would_use_llvm = wouldUseLlvm(c_abi_target.use_llvm, c_abi_target.target, optimize_mode);
            if (options.skip_llvm and would_use_llvm) continue;
            if (options.skip_cbe and target.ofmt == .c) continue;

            const test_mod = b.createModule(.{
                .root_source_file = b.path("test/c_abi/main.zig"),
                .target = resolved_target,
                .optimize = optimize_mode,
                .link_libc = true,
                .pic = c_abi_target.pic,
                .strip = c_abi_target.strip,
            });
            test_mod.addCSourceFile(.{
                .file = b.path("test/c_abi/cfuncs.c"),
                .flags = &.{"-std=c99"},
            });
            for (c_abi_target.c_defines) |define| test_mod.addCMacro(define, "1");

            const test_step = b.addTest(.{
                .name = b.fmt("test-c-abi-{s}-{s}-{s}{s}{s}{s}", .{
                    triple_txt,
                    target.cpu.model.name,
                    @tagName(optimize_mode),
                    if (c_abi_target.use_llvm == true)
                        "-llvm"
                    else if (target.ofmt == .c)
                        "-cbe"
                    else if (c_abi_target.use_llvm == false)
                        "-selfhosted"
                    else
                        "",
                    if (c_abi_target.use_lld == false) "-no-lld" else "",
                    if (c_abi_target.pic == true) "-pic" else "",
                }),
                .root_module = test_mod,
                .use_llvm = c_abi_target.use_llvm,
                .use_lld = c_abi_target.use_lld,
                .max_rss = options.max_rss,
            });

            // https://github.com/llvm/llvm-project/issues/195561
            if (target.cpu.arch.isPowerpc()) {
                test_step.root_module.stack_protector = false;
            }

            // This test is intentionally trying to check if the external ABI is
            // done properly. LTO would be a hindrance to this.
            test_step.lto = .none;

            const run = b.addRunArtifact(test_step);
            run.skip_foreign_checks = true;
            step.dependOn(&run.step);
        }
    }
    return step;
}

const LinkTestOptions = struct {
    test_target_filters: []const []const u8,
    test_filters: []const []const u8,
    optimize_modes: []const OptimizeMode,
    skip_non_native: bool,
    skip_freebsd: bool,
    skip_netbsd: bool,
    skip_openbsd: bool,
    skip_windows: bool,
    skip_darwin: bool,
    skip_linux: bool,
    skip_llvm: bool,
    skip_libc: bool,
    max_rss: usize,
};

pub fn addLinkTests(b: *std.Build, options: LinkTestOptions) *Step {
    const step = b.step("test-link", "Run the linker tests");
    const update_snapshots = b.option(
        bool,
        "link-snapshot-update",
        "Update linker test snapshots in-place instead of testing against them",
    ) orelse false;

    for (link_targets) |link_target| {
        const resolved_target = b.resolveTargetQuery(link_target.target);

        if (options.skip_non_native and !std.zig.target.isNative(&resolved_target.query, &resolved_target.result, &b.graph.host.result))
            continue;

        const target = &resolved_target.result;

        if (options.skip_freebsd and target.os.tag == .freebsd) continue;
        if (options.skip_netbsd and target.os.tag == .netbsd) continue;
        if (options.skip_openbsd and target.os.tag == .openbsd) continue;
        if (options.skip_windows and target.os.tag == .windows) continue;
        if (options.skip_darwin and target.os.tag.isDarwin()) continue;
        if (options.skip_linux and target.os.tag == .linux) continue;

        const triple_txt = resolved_target.query.zigTriple(b.allocator) catch @panic("OOM");

        if (options.test_target_filters.len > 0) {
            for (options.test_target_filters) |filter| {
                if (std.mem.find(u8, triple_txt, filter) != null) break;
            } else continue;
        }

        if (options.skip_libc and (link_target.link_libc == true or std.os.targetRequiresLibC(target)))
            continue;

        // We can't provide MSVC libc when cross-compiling.
        if (target.abi == .msvc and link_target.link_libc == true and builtin.os.tag != .windows)
            continue;

        for (options.optimize_modes) |optimize_mode| {
            if (link_target.optimize_mode != optimize_mode) continue;
            const would_use_llvm = wouldUseLlvm(link_target.use_llvm, link_target.target, optimize_mode);
            if (options.skip_llvm and would_use_llvm) continue;

            const opt_update_step = if (update_snapshots) update: {
                const update_step = Step.UpdateSourceFiles.create(b);
                step.dependOn(&update_step.step);
                break :update update_step;
            } else null;

            var context: LinkContext = .{
                .b = b,
                .step = step,
                .optimize = optimize_mode,
                .target = resolved_target,

                .target_desc = b.allocator.print("{s}-{t}{s}{s}{s}{s}", .{
                    target.zigTriple(b.allocator) catch @panic("OOM"),
                    optimize_mode,
                    if (link_target.use_llvm) "-llvm" else "",
                    if (link_target.use_lld) "-lld" else "",
                    if (link_target.use_new_linker) "-new-linker" else "",
                    if (link_target.link_libc) "-libc" else "",
                }) catch @panic("OOM"),
                .use_llvm = link_target.use_llvm,
                .use_lld = link_target.use_lld,
                .use_new_linker = link_target.use_new_linker,
                .link_libc = link_target.link_libc,
                .test_filters = options.test_filters,
                .update_step = opt_update_step,
                .updated_snapshots = .empty,
                .max_rss = options.max_rss,
            };

            link.addCases(&context);
        }
    }
    return step;
}

pub const RunnerTarget = @import("Runner/Target.zig");
pub const RunnerOptions = struct {
    test_filters: []const []const u8,
    test_target_filters: []const []const u8,
    test_extra_targets: bool,
    skip_non_native: bool,
    skip_wasm: bool,
    skip_freebsd: bool,
    skip_netbsd: bool,
    skip_openbsd: bool,
    skip_windows: bool,
    skip_darwin: bool,
    skip_linux: bool,
    skip_llvm: bool,
    skip_cbe: bool,
    llvm_has_m68k: bool,
    llvm_has_csky: bool,
    llvm_has_arc: bool,
    llvm_has_xtensa: bool,
    gdb: ?[]const u8,
    lldb: ?[]const u8,

    no_batch: bool,
};
pub fn addRunnerTests(
    b: *std.Build,
    runner: *std.Build.Step.Compile,
    tests_step: *Step,
    tests: []const u8,
    matrix: []const RunnerTarget,
    options: RunnerOptions,
) !void {
    const tests_path = b.path(tests);
    b.dependOnDirectoryContents(tests_path);

    var tests_dir = try b.root().openDir(b.graph.io, tests, .{ .iterate = true });
    defer tests_dir.close(b.graph.io);
    var test_it = tests_dir.iterate();
    while (try test_it.next(b.graph.io)) |@"test"| {
        switch (@"test".kind) {
            else => continue,
            .file => {
                if (std.mem.eql(u8, @"test".name, "matrix.zon")) continue;
                if (isEditorFileName(@"test".name)) continue;
            },
            .directory => {},
        }

        for (options.test_filters) |filter| {
            if (std.mem.find(u8, @"test".name, filter) != null) break;
        } else if (options.test_filters.len > 0) continue;

        // Manually batch the matrix until unit test concurrency is implemented.
        const batch_len = if (options.no_batch) 1 else @divCeil(matrix.len, 100);
        for (0..batch_len, 1..) |batch_index, batch_number| {
            const run = b.addRunArtifact(runner);
            run.setName(if (batch_len > 1) b.fmt("[{d}/{d}] {s}", .{
                batch_number, batch_len, @"test".name,
            }) else @"test".name);
            run.enableProtocolMode(.{
                // We need more time to compile an entire program than an individual unit test needs.
                .test_timeout_scale = 5,
            });
            run.addArg("--log=err"); // don't fill stderr telling us about skipped tests etc

            const test_path = tests_path.path(b, @"test".name);
            switch (@"test".kind) {
                else => unreachable,
                .file => run.addFileArg(test_path),
                .directory => run.addDirectoryArg(test_path),
            }
            run.addPrefixedFileArg("--zig=", .zig_exe);
            run.addPrefixedDirectoryArg("--lib=", .zig_lib);
            run.addPrefixedDirectoryArg("--src=", b.tmpPath());

            run.addArg(b.fmt("--batch={d}/{d}", .{ batch_index, batch_len }));
            for (matrix) |test_target| {
                const target_str = b.fmt("{f}", .{test_target});

                const skip = skip: {
                    const resolved_target = b.resolveTargetQuery(test_target.toQuery());

                    if (!options.test_extra_targets and test_target.extra) break :skip true;

                    if (options.skip_non_native and !std.zig.target.isNative(
                        &resolved_target.query,
                        &resolved_target.result,
                        &b.graph.host.result,
                    )) break :skip true;

                    const target = &resolved_target.result;

                    if (options.skip_wasm and target.cpu.arch.isWasm()) break :skip true;

                    if (options.skip_freebsd and target.os.tag == .freebsd) break :skip true;
                    if (options.skip_netbsd and target.os.tag == .netbsd) break :skip true;
                    if (options.skip_openbsd and target.os.tag == .openbsd) break :skip true;
                    if (options.skip_windows and target.os.tag == .windows) break :skip true;
                    if (options.skip_darwin and target.os.tag.isDarwin()) break :skip true;
                    if (options.skip_linux and target.os.tag == .linux) break :skip true;

                    if (test_target.backend == .llvm) {
                        if (options.skip_llvm) break :skip true;
                        switch (target.cpu.arch) {
                            else => {},
                            .m68k => if (!options.llvm_has_m68k) break :skip true,
                            .csky => if (!options.llvm_has_csky) break :skip true,
                            .arc => if (!options.llvm_has_arc) break :skip true,
                            .xtensa => if (!options.llvm_has_xtensa) break :skip true,
                        }
                    }
                    if (test_target.backend == .cbe) {
                        if (options.skip_cbe) break :skip true;
                    }

                    // We can't provide MSVC libc when cross-compiling.
                    if (target.abi == .msvc and test_target.link_libc == .lc and
                        builtin.os.tag != .windows) break :skip true;

                    for (options.test_target_filters) |filter| {
                        if (std.mem.find(u8, target_str, filter) != null) break;
                    } else if (options.test_target_filters.len > 0) break :skip true;

                    break :skip false;
                };

                run.addArgs(&.{ if (skip) "--skipped-target" else "--target", target_str });
            }

            run.addPrefixedDirectoryArg("--libc-runtimes=", .{ .relative = .{ .base = .libc_runtimes } });
            run.addThirdPartyEnabledArgDarling(.{ .enabled = "-fdarling" });
            run.addThirdPartyEnabledArgQemu(.{ .enabled = "-fqemu" });
            run.addThirdPartyEnabledArgRosetta(.{ .enabled = "-frosetta" });
            run.addThirdPartyEnabledArgWasmtime(.{ .enabled = "-fwasmtime" });
            run.addThirdPartyEnabledArgWine(.{ .enabled = "-fwine" });

            if (options.gdb) |gdb| run.addPrefixedFileArg("--gdb=", b.graph.cwdRelativePath(gdb));
            if (options.lldb) |lldb| run.addPrefixedFileArg("--lldb=", b.graph.cwdRelativePath(lldb));

            tests_step.dependOn(&run.step);
        }
    }
}

fn isEditorFileName(name: []const u8) bool {
    return (std.mem.startsWith(u8, name, "#") and std.mem.endsWith(u8, name, "#")) or
        std.mem.endsWith(u8, name, "~") or std.mem.endsWith(u8, name, ".swp");
}

const libc_test_nsz_targets: []const std.Target.Query = &.{
    .{
        .cpu_arch = .arm,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .arm,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .armeb,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .armeb,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .thumb,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .thumb,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .thumbeb,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .thumbeb,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .aarch64be,
        .os_tag = .linux,
        .abi = .musl,
    },
    // .{
    //     .cpu_arch = .hexagon,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    .{
        .cpu_arch = .loongarch64,
        .os_tag = .linux,
        .abi = .musl,
    },
    // .{
    //     .cpu_arch = .loongarch64,
    //     .os_tag = .linux,
    //     .abi = .muslf32,
    // },
    .{
        .cpu_arch = .loongarch64,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    // .{
    //     .cpu_arch = .mips,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mipsel,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsel,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mipsf32,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsf32el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsf64,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsf64el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsf64n8,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsf64n8el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsn8,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsn8,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mipsn8el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsn8el,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mipsr6,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsr6,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mipsr6el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mipsr6el,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips64,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64,
    //     .os_tag = .linux,
    //     .abi = .musln32,
    // },
    // .{
    //     .cpu_arch = .mips64,
    //     .os_tag = .linux,
    //     .abi = .musln32sf,
    // },
    // .{
    //     .cpu_arch = .mips64el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips64el,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64el,
    //     .os_tag = .linux,
    //     .abi = .musln32,
    // },
    // .{
    //     .cpu_arch = .mips64el,
    //     .os_tag = .linux,
    //     .abi = .musln32sf,
    // },
    // .{
    //     .cpu_arch = .mips64n8,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips64n8,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64n8,
    //     .os_tag = .linux,
    //     .abi = .musln32,
    // },
    // .{
    //     .cpu_arch = .mips64n8,
    //     .os_tag = .linux,
    //     .abi = .musln32sf,
    // },
    // .{
    //     .cpu_arch = .mips64n8el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips64n8el,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64n8el,
    //     .os_tag = .linux,
    //     .abi = .musln32,
    // },
    // .{
    //     .cpu_arch = .mips64n8el,
    //     .os_tag = .linux,
    //     .abi = .musln32sf,
    // },
    // .{
    //     .cpu_arch = .mips64r6,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips64r6,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64r6,
    //     .os_tag = .linux,
    //     .abi = .musln32,
    // },
    // .{
    //     .cpu_arch = .mips64r6,
    //     .os_tag = .linux,
    //     .abi = .musln32sf,
    // },
    // .{
    //     .cpu_arch = .mips64r6el,
    //     .os_tag = .linux,
    //     .abi = .musl,
    // },
    // .{
    //     .cpu_arch = .mips64r6el,
    //     .os_tag = .linux,
    //     .abi = .muslsf,
    // },
    // .{
    //     .cpu_arch = .mips64r6el,
    //     .os_tag = .linux,
    //     .abi = .musln32,
    // },
    // .{
    //     .cpu_arch = .mips64r6el,
    //     .os_tag = .linux,
    //     .abi = .musln32sf,
    // },
    .{
        .cpu_arch = .powerpc,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .powerpc,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .powerpc64,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .powerpc64le,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .riscv32,
        .os_tag = .linux,
        .abi = .musl,
    },
    // .{
    //     .cpu_arch = .riscv32,
    //     .os_tag = .linux,
    //     .abi = .muslf32,
    // },
    .{
        .cpu_arch = .riscv32,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .riscv64,
        .os_tag = .linux,
        .abi = .musl,
    },
    // .{
    //     .cpu_arch = .riscv64,
    //     .os_tag = .linux,
    //     .abi = .muslf32,
    // },
    .{
        .cpu_arch = .riscv64,
        .os_tag = .linux,
        .abi = .muslsf,
    },
    .{
        .cpu_arch = .s390x,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .x86,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .musl,
    },
    .{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .muslx32,
    },
};

pub fn addLibcTestNszTests(b: *std.Build, options: LibcContext.Options) ?*Step {
    const step = b.step("test-libc-nsz", "Run external libc-test test cases");
    const opt_libc_test_path = b.option(std.Build.LazyPath, "libc-test-path", "path to libc-test source directory");
    if (opt_libc_test_path) |libc_test_path| {
        var context: LibcContext = .{
            .b = b,
            .options = options,
            .root_step = step,
            .libc_test_src_path = libc_test_path.path(b, "src"),
        };

        libc.addCases(&context);

        for (libc_test_nsz_targets) |target_query| {
            const target = b.resolveTargetQuery(target_query);
            context.addTarget(target);
        }

        return step;
    } else {
        step.dependOn(&b.addFail("The -Dlibc-test-path=... option is required for this step").step);
        return null;
    }
}
