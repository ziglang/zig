//! All the details about the machine that will be executing code.
//! Unlike `Query` which might leave some things as "default" or "host", this
//! data is fully resolved into a concrete set of OS versions, CPU features,
//! etc.

cpu: Cpu,
os: Os,
abi: Abi,
ofmt: ObjectFormat,
dynamic_linker: DynamicLinker = DynamicLinker.none,

pub const Query = @import("Target/Query.zig");

pub const Os = struct {
    tag: Tag,
    version_range: VersionRange,

    pub const Tag = enum {
        freestanding,
        other,

        fuchsia,
        managarm,

        haiku,
        hurd,
        illumos,
        linux,
        plan9,
        rtems,
        serenity,

        dragonfly,
        freebsd,
        netbsd,
        openbsd,

        driverkit,
        ios,
        maccatalyst,
        macos,
        tvos,
        visionos,
        watchos,

        windows,
        uefi,

        @"3ds",
        wiiu,
        @"switch",
        gba,

        psx,
        ps3,
        ps4,
        ps5,
        psp,
        vita,

        emscripten,
        wasi,

        amdhsa,
        cuda,
        nvcl,
        opencl,
        opengl,
        vulkan,

        tios,

        ashetos,

        pub inline fn isDarwin(tag: Tag) bool {
            return switch (tag) {
                .driverkit,
                .ios,
                .maccatalyst,
                .macos,
                .tvos,
                .visionos,
                .watchos,
                => true,
                else => false,
            };
        }

        pub const isBSD = @compileError("Deprecated. Check for relevant tags instead");

        pub fn exeFileExt(tag: Tag, arch: Cpu.Arch) [:0]const u8 {
            return switch (tag) {
                .windows => ".exe",
                .uefi => ".efi",
                .plan9 => arch.plan9Ext(),
                else => switch (arch) {
                    .wasm32, .wasm64 => ".wasm",
                    .spork8 => ".bin",
                    else => "",
                },
            };
        }

        pub fn staticLibSuffix(tag: Tag, abi: Abi) [:0]const u8 {
            return switch (abi) {
                .msvc => ".lib",
                else => switch (tag) {
                    .windows, .uefi => ".lib",
                    else => ".a",
                },
            };
        }

        pub fn dynamicLibSuffix(tag: Tag) [:0]const u8 {
            return switch (tag) {
                .windows, .uefi => ".dll",
                .driverkit,
                .ios,
                .maccatalyst,
                .macos,
                .tvos,
                .visionos,
                .watchos,
                => ".dylib",
                else => ".so",
            };
        }

        pub fn libPrefix(tag: Os.Tag, abi: Abi) [:0]const u8 {
            return switch (abi) {
                .msvc => "",
                else => switch (tag) {
                    .windows, .uefi => "",
                    else => "lib",
                },
            };
        }

        pub fn defaultVersionRange(tag: Tag, arch: Cpu.Arch, abi: Abi) Os {
            return .{
                .tag = tag,
                .version_range = .default(arch, tag, abi),
            };
        }

        pub inline fn versionRangeTag(tag: Tag) @typeInfo(TaggedVersionRange).@"union".tag_type.? {
            return switch (tag) {
                .freestanding,
                .other,

                .managarm,

                .haiku,
                .illumos,
                .plan9,
                .serenity,

                .psx,
                .ps3,
                .ps4,
                .ps5,
                .gba,

                .emscripten,

                .ashetos,
                => .none,

                .fuchsia,

                .rtems,

                .dragonfly,
                .freebsd,
                .netbsd,
                .openbsd,

                .driverkit,
                .ios,
                .maccatalyst,
                .macos,
                .tvos,
                .visionos,
                .watchos,

                .uefi,

                .@"3ds",
                .wiiu,
                .@"switch",

                .psp,
                .vita,

                .wasi,

                .amdhsa,
                .cuda,
                .nvcl,
                .opencl,
                .opengl,
                .vulkan,

                .tios,
                => .semver,

                .hurd => .hurd,
                .linux => .linux,

                .windows => .windows,
            };
        }
    };

    /// Based on NTDDI version constants from
    /// https://docs.microsoft.com/en-us/cpp/porting/modifying-winver-and-win32-winnt
    pub const WindowsVersion = enum(u32) {
        nt4 = 0x04000000,
        win2k = 0x05000000,
        xp = 0x05010000,
        ws2003 = 0x05020000,
        vista = 0x06000000,
        win7 = 0x06010000,
        win8 = 0x06020000,
        win8_1 = 0x06030000,
        win10 = 0x0A000000,
        win10_th2 = 0x0A000001,
        win10_rs1 = 0x0A000002,
        win10_rs2 = 0x0A000003,
        win10_rs3 = 0x0A000004,
        win10_rs4 = 0x0A000005,
        win10_rs5 = 0x0A000006,
        win10_19h1 = 0x0A000007,
        win10_vb = 0x0A000008,
        win10_mn = 0x0A000009,
        win10_fe = 0x0A00000A,
        win10_co = 0x0A00000B,
        win10_ni = 0x0A00000C,
        win10_cu = 0x0A00000D,
        win11_zn = 0x0A00000E,
        win11_ga = 0x0A00000F,
        win11_ge = 0x0A000010,
        win11_dt = 0x0A000011,
        win11_br = 0x0A000012,
        win11_kr = 0x0A000013,
        _,

        /// Deprecated; to be removed in 0.19.0.
        pub const latest = WindowsVersion.win11_kr;

        /// Deprecated; to be removed in 0.19.0.
        pub const known_win10_build_numbers = [_]u32{
            10240,
            10586,
            14393,
            15063,
            16299,
            17134,
            17763,
            18362,
            18363,
            19041,
            19042,
            19043,
            19044,
            19045,
            22000,
            22621,
            22631,
            26100,
            26200,
            28000,
        };

        /// Returns whether the first version `ver` is newer (greater) than or equal to the second version `ver`.
        pub inline fn isAtLeast(ver: WindowsVersion, min_ver: WindowsVersion) bool {
            return @backingInt(ver) >= @backingInt(min_ver);
        }

        pub const Range = struct {
            min: WindowsVersion,
            max: WindowsVersion,

            pub inline fn includesVersion(range: Range, ver: WindowsVersion) bool {
                return @backingInt(ver) >= @backingInt(range.min) and
                    @backingInt(ver) <= @backingInt(range.max);
            }

            /// Checks if system is guaranteed to be at least `version` or older than `version`.
            /// Returns `null` if a runtime check is required.
            pub inline fn isAtLeast(range: Range, min_ver: WindowsVersion) ?bool {
                if (@backingInt(range.min) >= @backingInt(min_ver)) return true;
                if (@backingInt(range.max) < @backingInt(min_ver)) return false;
                return null;
            }
        };

        pub fn parse(str: []const u8) !WindowsVersion {
            return std.meta.stringToEnum(WindowsVersion, str) orelse
                @fromBackingInt(@intCast(std.fmt.parseInt(u32, str, 0) catch
                    return error.InvalidOperatingSystemVersion));
        }

        /// This function is defined to serialize a Zig source code representation of this
        /// type, that, when parsed, will deserialize into the same data.
        pub fn format(wv: WindowsVersion, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (std.enums.tagName(WindowsVersion, wv)) |name| {
                var vecs: [2][]const u8 = .{ ".", name };
                return w.writeVecAll(&vecs);
            } else {
                return w.print("@fromBackingInt(0x{X:0>8})", .{wv});
            }
        }
    };

    pub const HurdVersionRange = struct {
        range: std.SemanticVersion.Range,
        glibc: std.SemanticVersion,

        pub inline fn includesVersion(range: HurdVersionRange, ver: std.SemanticVersion) bool {
            return range.range.includesVersion(ver);
        }

        /// Checks if system is guaranteed to be at least `version` or older than `version`.
        /// Returns `null` if a runtime check is required.
        pub inline fn isAtLeast(range: HurdVersionRange, ver: std.SemanticVersion) ?bool {
            return range.range.isAtLeast(ver);
        }
    };

    pub const LinuxVersionRange = struct {
        range: std.SemanticVersion.Range,
        glibc: std.SemanticVersion,
        // TODO: Remove this default field value on the next `zig1.wasm` update.
        musl: std.SemanticVersion = .{ .major = 1, .minor = 2, .patch = 3 },
        /// Android API level.
        android: u32,

        pub inline fn includesVersion(range: LinuxVersionRange, ver: std.SemanticVersion) bool {
            return range.range.includesVersion(ver);
        }

        /// Checks if system is guaranteed to be at least `version` or older than `version`.
        /// Returns `null` if a runtime check is required.
        pub inline fn isAtLeast(range: LinuxVersionRange, ver: std.SemanticVersion) ?bool {
            return range.range.isAtLeast(ver);
        }
    };

    /// The version ranges here represent the minimum OS version to be supported
    /// and the maximum OS version to be supported. The default values represent
    /// the range that the Zig Standard Library bases its abstractions on.
    ///
    /// The minimum version of the range is the main setting to tweak for a target.
    /// Usually, the maximum target OS version will remain the default, which is
    /// the latest released version of the OS.
    ///
    /// To test at compile time if the target is guaranteed to support a given OS feature,
    /// one should check that the minimum version of the range is greater than or equal to
    /// the version the feature was introduced in.
    ///
    /// To test at compile time if the target certainly will not support a given OS feature,
    /// one should check that the maximum version of the range is less than the version the
    /// feature was introduced in.
    ///
    /// If neither of these cases apply, a runtime check should be used to determine if the
    /// target supports a given OS feature.
    ///
    /// Binaries built with a given maximum version will continue to function on newer
    /// operating system versions. However, such a binary may not take full advantage of the
    /// newer operating system APIs.
    ///
    /// See `Os.isAtLeast`.
    pub const VersionRange = union {
        none: void,
        semver: std.SemanticVersion.Range,
        hurd: HurdVersionRange,
        linux: LinuxVersionRange,
        windows: WindowsVersion.Range,

        /// The default `VersionRange` represents the range that the Zig Standard Library
        /// bases its abstractions on.
        pub fn default(arch: Cpu.Arch, tag: Tag, abi: Abi) VersionRange {
            return switch (tag) {
                .freestanding,
                .other,

                .managarm,

                .haiku,
                .illumos,
                .plan9,
                .serenity,

                .psx,
                .ps3,
                .ps4,
                .ps5,
                .gba,

                .emscripten,

                .ashetos,
                => .{ .none = {} },

                .fuchsia => .{
                    .semver = .{
                        .min = .{ .major = 27, .minor = 0, .patch = 0 },
                        .max = .{ .major = 30, .minor = 0, .patch = 0 },
                    },
                },

                .hurd => .{
                    .hurd = .{
                        .range = .{
                            .min = .{ .major = 0, .minor = 9, .patch = 0 },
                            .max = .{ .major = 0, .minor = 9, .patch = 0 },
                        },
                        .glibc = .{ .major = 2, .minor = 31, .patch = 0 },
                    },
                },
                .linux => .{
                    .linux = .{
                        .range = .{
                            .min = blk: {
                                const default_min: std.SemanticVersion = .{ .major = 5, .minor = 10, .patch = 0 };

                                for (std.zig.target.available_libcs) |libc| {
                                    if (libc.arch != arch or libc.os != tag or libc.abi != abi) continue;

                                    if (libc.os_ver) |min| {
                                        if (min.order(default_min) == .gt) break :blk min;
                                    }
                                }

                                break :blk default_min;
                            },
                            .max = .{ .major = 7, .minor = 3, .patch = 0 },
                        },
                        .glibc = blk: {
                            const default_min: std.SemanticVersion = switch (arch) {
                                // For 32-bit targets that traditionally used 32-bit time, we
                                // require 2.34 for full 64-bit time support. For everything else,
                                // we only require 2.31.
                                .arm,
                                .armeb,
                                .csky,
                                .m68k,
                                .mips,
                                .mipsel,
                                .mipsf32,
                                .mipsf32el,
                                .mipsf64,
                                .mipsf64el,
                                .mipsf64n8,
                                .mipsf64n8el,
                                .mipsn8,
                                .mipsn8el,
                                .mipsr6,
                                .mipsr6el,
                                .powerpc,
                                .sparc,
                                .x86,
                                => .{ .major = 2, .minor = 34, .patch = 0 },
                                .mips64,
                                .mips64el,
                                .mips64n8,
                                .mips64n8el,
                                .mips64r6,
                                .mips64r6el,
                                => if (abi.isN32())
                                    .{ .major = 2, .minor = 34, .patch = 0 }
                                else
                                    .{ .major = 2, .minor = 31, .patch = 0 },
                                // We need 2.32 because it was the first version to fully support
                                // IEEE 128-bit `long double` (via `-mabi=ieeelongdouble`).
                                .powerpc64le,
                                => .{ .major = 2, .minor = 32, .patch = 0 },
                                else => .{ .major = 2, .minor = 31, .patch = 0 },
                            };

                            if (abi.isGnu()) for (std.zig.target.available_libcs) |libc| {
                                if (libc.os != tag or libc.arch != arch or libc.abi != abi) continue;

                                if (libc.libc_min) |min| {
                                    if (min.order(default_min) == .gt) break :blk min;
                                }
                            };

                            break :blk default_min;
                        },
                        .musl = blk: {
                            const default_min: std.SemanticVersion = .{ .major = 1, .minor = 2, .patch = 3 };

                            if (abi.isMusl()) for (std.zig.target.available_libcs) |libc| {
                                if (libc.os != tag or libc.arch != arch or libc.abi != abi) continue;

                                if (libc.libc_min) |min| {
                                    if (min.order(default_min) == .gt) break :blk min;
                                }
                            };

                            break :blk default_min;
                        },
                        .android = switch (arch) {
                            .riscv64 => 35,
                            else => 29,
                        },
                    },
                },
                .rtems => .{
                    .semver = .{
                        .min = .{ .major = 5, .minor = 3, .patch = 0 },
                        .max = .{ .major = 6, .minor = 2, .patch = 0 },
                    },
                },

                .dragonfly => .{
                    .semver = .{
                        .min = .{ .major = 6, .minor = 4, .patch = 0 },
                        .max = .{ .major = 6, .minor = 4, .patch = 2 },
                    },
                },
                .freebsd => .{
                    .semver = .{
                        .min = blk: {
                            const default_min: std.SemanticVersion = .{ .major = 14, .minor = 0, .patch = 0 };

                            for (std.zig.target.available_libcs) |libc| {
                                if (libc.arch != arch or libc.os != tag or libc.abi != abi) continue;

                                if (libc.os_ver) |min| {
                                    if (min.order(default_min) == .gt) break :blk min;
                                }
                            }

                            break :blk default_min;
                        },
                        .max = .{ .major = 15, .minor = 1, .patch = 0 },
                    },
                },
                .netbsd => .{
                    .semver = .{
                        .min = blk: {
                            const default_min: std.SemanticVersion = .{ .major = 10, .minor = 1, .patch = 0 };

                            for (std.zig.target.available_libcs) |libc| {
                                if (libc.arch != arch or libc.os != tag or libc.abi != abi) continue;

                                if (libc.os_ver) |min| {
                                    if (min.order(default_min) == .gt) break :blk min;
                                }
                            }

                            break :blk default_min;
                        },
                        .max = .{ .major = 11, .minor = 1, .patch = 0 },
                    },
                },
                .openbsd => .{
                    .semver = .{
                        .min = blk: {
                            const default_min: std.SemanticVersion = .{ .major = 7, .minor = 9, .patch = 0 };

                            for (std.zig.target.available_libcs) |libc| {
                                if (libc.arch != arch or libc.os != tag or libc.abi != abi) continue;

                                if (libc.os_ver) |min| {
                                    if (min.order(default_min) == .gt) break :blk min;
                                }
                            }

                            break :blk default_min;
                        },
                        .max = .{ .major = 8, .minor = 0, .patch = 0 },
                    },
                },

                .driverkit => .{
                    .semver = .{
                        .min = .{ .major = 21, .minor = 0, .patch = 0 },
                        .max = .{ .major = 27, .minor = 2, .patch = 0 },
                    },
                },
                .macos => .{
                    .semver = .{
                        .min = .{ .major = 15, .minor = 0, .patch = 0 },
                        .max = .{ .major = 27, .minor = 2, .patch = 0 },
                    },
                },
                .ios, .maccatalyst => .{
                    .semver = .{
                        .min = .{ .major = 18, .minor = 0, .patch = 0 },
                        .max = .{ .major = 27, .minor = 2, .patch = 0 },
                    },
                },
                .tvos => .{
                    .semver = .{
                        .min = .{ .major = 27, .minor = 0, .patch = 0 },
                        .max = .{ .major = 27, .minor = 2, .patch = 0 },
                    },
                },
                .visionos => .{
                    .semver = .{
                        .min = .{ .major = 27, .minor = 0, .patch = 0 },
                        .max = .{ .major = 27, .minor = 2, .patch = 0 },
                    },
                },
                .watchos => .{
                    .semver = .{
                        .min = .{ .major = 27, .minor = 0, .patch = 0 },
                        .max = .{ .major = 27, .minor = 2, .patch = 0 },
                    },
                },

                .windows => .{
                    .windows = .{
                        .min = .win10_rs5,
                        .max = .win11_kr,
                    },
                },
                .uefi => .{
                    .semver = .{
                        .min = .{ .major = 2, .minor = 0, .patch = 0 },
                        .max = .{ .major = 2, .minor = 11, .patch = 0 },
                    },
                },

                .@"3ds" => .{
                    .semver = .{
                        // These signify release versions (https://www.3dbrew.org/wiki/NCCH/Extended_Header#ARM11_Kernel_Capabilities)
                        // which are different from user-facing system versions (https://www.3dbrew.org/wiki/Home_Menu#System_Versions_List).
                        //
                        // Multiple system versions could refer to the same release version.
                        // The comment indicates the system version that release version was introduced (for minimum) and the latest (for maximum).
                        .min = .{ .major = 2, .minor = 27, .patch = 0 }, // 1.0.0-0
                        .max = .{ .major = 2, .minor = 58, .patch = 0 }, // 11.17.0-50
                    },
                },

                .wiiu => .{
                    .semver = .{
                        .min = .{ .major = 5, .minor = 5, .patch = 5 }, // Latest global release
                        .max = .{ .major = 5, .minor = 5, .patch = 6 }, // Latest US only release
                    },
                },

                .@"switch" => .{
                    .semver = .{
                        .min = .{ .major = 1, .minor = 0, .patch = 0 },
                        .max = .{ .major = 22, .minor = 5, .patch = 0 },
                    },
                },

                .psp => .{
                    .semver = .{
                        // https://www.psdevwiki.com/psp/Official_Firmware_(OFW)#1.XX_Kernel
                        // It appears that the kernel started with semver for 1.XX before later changing to MAJ.MINPATCH in later releases (e.g. 3.60, 6.61)
                        .min = .{ .major = 1, .minor = 0, .patch = 3 },
                        .max = .{ .major = 6, .minor = 61, .patch = 0 },
                    },
                },

                .vita => .{
                    .semver = .{
                        // 1.3 is the first public release
                        .min = .{ .major = 1, .minor = 3, .patch = 0 },
                        .max = .{ .major = 3, .minor = 60, .patch = 0 },
                    },
                },

                .wasi => .{
                    .semver = .{
                        .min = .{ .major = 0, .minor = 1, .patch = 0 },
                        .max = .{ .major = 0, .minor = 3, .patch = 0 },
                    },
                },

                .amdhsa => .{
                    .semver = .{
                        .min = .{ .major = 6, .minor = 1, .patch = 0 },
                        .max = .{ .major = 7, .minor = 2, .patch = 3 },
                    },
                },
                .cuda => .{
                    .semver = .{
                        .min = .{ .major = 12, .minor = 5, .patch = 0 },
                        .max = .{ .major = 13, .minor = 2, .patch = 0 },
                    },
                },
                .nvcl,
                .opencl,
                => .{
                    .semver = .{
                        .min = .{ .major = 2, .minor = 1, .patch = 0 },
                        .max = .{ .major = 3, .minor = 1, .patch = 19 },
                    },
                },
                .opengl => .{
                    .semver = .{
                        .min = .{ .major = 4, .minor = 6, .patch = 0 },
                        .max = .{ .major = 4, .minor = 6, .patch = 0 },
                    },
                },
                .tios => .{
                    .semver = switch (arch) {
                        .z80 => .{
                            .min = .{ .major = 1, .minor = 3, .patch = 0 },
                            .max = .{ .major = 4, .minor = 2, .patch = 0 },
                        },
                        else => .{
                            .min = .{ .major = 5, .minor = 0, .patch = 0 },
                            .max = .{ .major = 5, .minor = 8, .patch = 4 },
                        },
                    },
                },
                .vulkan => .{
                    .semver = .{
                        .min = .{ .major = 1, .minor = 0, .patch = 0 },
                        .max = .{ .major = 1, .minor = 4, .patch = 366 },
                    },
                },
            };
        }
    };

    pub const TaggedVersionRange = union(enum) {
        none: void,
        semver: std.SemanticVersion.Range,
        hurd: HurdVersionRange,
        linux: LinuxVersionRange,
        windows: WindowsVersion.Range,

        pub fn gnuLibCVersion(range: TaggedVersionRange) ?std.SemanticVersion {
            return switch (range) {
                .none, .semver, .windows => null,
                .hurd => |h| h.glibc,
                .linux => |l| l.glibc,
            };
        }

        pub fn muslLibCVersion(range: TaggedVersionRange) ?std.SemanticVersion {
            return switch (range) {
                .none, .semver, .hurd, .windows => null,
                .linux => |l| l.musl,
            };
        }
    };

    /// Provides a tagged union. `Target` does not store the tag because it is
    /// redundant with the OS tag; this function abstracts that part away.
    pub inline fn versionRange(os: Os) TaggedVersionRange {
        return switch (os.tag.versionRangeTag()) {
            .none => .{ .none = {} },
            .semver => .{ .semver = os.version_range.semver },
            .hurd => .{ .hurd = os.version_range.hurd },
            .linux => .{ .linux = os.version_range.linux },
            .windows => .{ .windows = os.version_range.windows },
        };
    }

    /// Checks if system is guaranteed to be at least `version` or older than `version`.
    /// Returns `null` if a runtime check is required.
    pub inline fn isAtLeast(os: Os, comptime tag: Tag, ver: switch (tag.versionRangeTag()) {
        .none => void,
        .semver, .hurd, .linux => std.SemanticVersion,
        .windows => WindowsVersion,
    }) ?bool {
        return if (os.tag != tag) false else switch (tag.versionRangeTag()) {
            .none => true,
            inline .semver,
            .hurd,
            .linux,
            .windows,
            => |field| @field(os.version_range, @tagName(field)).isAtLeast(ver),
        };
    }
};

pub const aarch64 = @import("Target/aarch64.zig");
pub const alpha = @import("Target/alpha.zig");
pub const amdgcn = @import("Target/amdgcn.zig");
pub const arc = @import("Target/arc.zig");
pub const arm = @import("Target/arm.zig");
pub const avr = @import("Target/avr.zig");
pub const bpf = @import("Target/bpf.zig");
pub const csky = @import("Target/csky.zig");
pub const hexagon = @import("Target/hexagon.zig");
pub const hppa = @import("Target/hppa.zig");
pub const kvx = @import("Target/kvx.zig");
pub const lanai = @import("Target/lanai.zig");
pub const loongarch = @import("Target/loongarch.zig");
pub const m68k = @import("Target/m68k.zig");
pub const m88k = @import("Target/m88k.zig");
pub const microblaze = @import("Target/microblaze.zig");
pub const mips = @import("Target/mips.zig");
pub const msp430 = @import("Target/msp430.zig");
pub const nvptx = @import("Target/nvptx.zig");
pub const or1k = @import("Target/or1k.zig");
pub const powerpc = @import("Target/powerpc.zig");
pub const propeller = @import("Target/propeller.zig");
pub const riscv = @import("Target/riscv.zig");
pub const s390x = @import("Target/s390x.zig");
pub const sh = @import("Target/sh.zig");
pub const sparc = @import("Target/sparc.zig");
pub const spirv = @import("Target/spirv.zig");
pub const spork8 = @import("Target/generic.zig");
pub const ve = @import("Target/ve.zig");
pub const wasm = @import("Target/wasm.zig");
pub const x86 = @import("Target/x86.zig");
pub const xcore = @import("Target/xcore.zig");
pub const xtensa = @import("Target/xtensa.zig");
pub const z80 = @import("Target/z80.zig");

pub const Abi = enum {
    none,
    call0,
    f32,
    ilp32,
    msvc,
    n32,
    n32f32,
    n32sf,
    sf,
    simulator,
    x32,
    x32sf,

    android,

    gnu,
    gnuf32,
    gnun32,
    gnun32sf,
    gnusf,
    gnux32,

    musl,
    muslf32,
    musln32,
    musln32sf,
    muslsf,
    muslx32,

    ohos,
    ohossf,

    /// Deprecated; will be removed in 0.19.0. Use `.n32`.
    pub const abin32: Abi = .n32;
    /// Deprecated; will be removed in 0.19.0. Use `.sf`.
    pub const eabi: Abi = .sf;
    /// Deprecated; will be removed in 0.19.0. Use `.none`.
    pub const eabihf: Abi = .none;
    /// Deprecated; will be removed in 0.19.0. Use `.gnu`.
    pub const gnuabi64: Abi = .gnu;
    /// Deprecated; will be removed in 0.19.0. Use `.gnun32`.
    pub const gnuabin32: Abi = .gnun32;
    /// Deprecated; will be removed in 0.19.0. Use `.gnusf`.
    pub const gnueabi: Abi = .gnusf;
    /// Deprecated; will be removed in 0.19.0. Use `.gnu`.
    pub const gnueabihf: Abi = .gnu;
    /// Deprecated; will be removed in 0.19.0. Use `.musl`.
    pub const muslabi64: Abi = .musl;
    /// Deprecated; will be removed in 0.19.0. Use `.musln32`.
    pub const muslabin32: Abi = .musln32;
    /// Deprecated; will be removed in 0.19.0. Use `.muslsf`.
    pub const musleabi: Abi = .muslsf;
    /// Deprecated; will be removed in 0.19.0. Use `.musl`.
    pub const musleabihf: Abi = .musl;

    pub fn default(arch: Cpu.Arch, os_tag: Os.Tag) Abi {
        return switch (os_tag) {
            .freestanding, .other, .ashetos => switch (arch) {
                // Soft float is usually a sane default for freestanding.
                .aarch64,
                .aarch64be,
                .alpha,
                .arm,
                .armeb,
                .csky,
                .hppa,
                .hppa64,
                .loongarch32,
                .loongarch64,
                .m68k,
                .mips,
                .mipsel,
                .mipsf32,
                .mipsf32el,
                .mipsf64,
                .mipsf64el,
                .mipsf64n8,
                .mipsf64n8el,
                .mipsn8,
                .mipsn8el,
                .mipsr6,
                .mipsr6el,
                .mips64,
                .mips64el,
                .mips64n8,
                .mips64n8el,
                .mips64r6,
                .mips64r6el,
                .powerpc,
                .powerpcle,
                .powerpc64,
                .powerpc64le,
                .riscv32,
                .riscv32be,
                .riscv64,
                .riscv64be,
                .s390x,
                .sh,
                .sheb,
                .sparc,
                .sparc64,
                .thumb,
                .thumbeb,
                .x86,
                .x86c16,
                .x86_64,
                => .sf,
                else => .none,
            },
            .hurd => .gnu,
            .linux => switch (arch) {
                // No musl support.
                .alpha,
                .arc,
                .arceb,
                .hppa,
                .loongarch32,
                .sparc,
                .sparc64,
                => .gnu,
                .csky,
                => .gnusf,

                // No glibc or musl support.
                .hppa64,
                .xtensa,
                .xtensaeb,
                => .none,

                else => .musl,
            },
            .rtems => switch (arch) {
                .arm,
                .armeb,
                .thumb,
                .thumbeb,
                => .sf,
                else => .none,
            },
            .netbsd => switch (arch) {
                // Soft float tends to be more common for 64-bit MIPS.
                .mips64,
                .mips64el,
                .sh,
                .sheb,
                => .sf,
                else => .none,
            },
            .openbsd => switch (arch) {
                .arm,
                => .sf,
                else => .none,
            },
            .windows => .gnu,
            .uefi => .msvc, // TODO: should be in the freestanding prong above
            .gba => .sf,
            .psx => .sf,
            .psp => .f32,
            .ps3 => .ilp32,
            .emscripten => .musl,

            .illumos,
            .fuchsia,
            .managarm,
            .haiku,
            .plan9,
            .serenity,
            .dragonfly,
            .freebsd,
            .driverkit,
            .ios,
            .maccatalyst,
            .macos,
            .tvos,
            .visionos,
            .watchos,
            .@"3ds",
            .wiiu,
            .@"switch",
            .vita,
            .ps4,
            .ps5,
            .amdhsa,
            .cuda,
            .nvcl,
            .opencl,
            .opengl,
            .vulkan,
            .tios,
            .wasi,
            => .none,
        };
    }

    pub inline fn isGnu(abi: Abi) bool {
        return switch (abi) {
            .gnu,
            .gnuf32,
            .gnun32,
            .gnun32sf,
            .gnusf,
            .gnux32,
            => true,
            else => false,
        };
    }

    pub inline fn isMusl(abi: Abi) bool {
        return switch (abi) {
            .musl,
            .muslf32,
            .musln32,
            .musln32sf,
            .muslsf,
            .muslx32,
            => true,
            else => false,
        };
    }

    pub inline fn isOpenHarmony(abi: Abi) bool {
        return switch (abi) {
            .ohos,
            .ohossf,
            => true,
            else => false,
        };
    }

    pub inline fn isAndroid(abi: Abi) bool {
        return switch (abi) {
            .android,
            => true,
            else => false,
        };
    }

    pub inline fn isN32(abi: Abi) bool {
        return switch (abi) {
            .gnun32,
            .gnun32sf,
            .musln32,
            .musln32sf,
            .n32,
            .n32f32,
            .n32sf,
            => true,
            else => false,
        };
    }

    pub inline fn isX32(abi: Abi) bool {
        return switch (abi) {
            .gnux32,
            .muslx32,
            .x32,
            .x32sf,
            => true,
            else => false,
        };
    }

    pub inline fn isIlp32(abi: Abi) bool {
        return abi == .ilp32 or abi.isN32() or abi.isX32();
    }

    pub const Float = enum {
        soft,
        hard32,
        hard64,

        /// Deprecated; will be removed in 0.19.0.
        pub const hard: Float = .hard64;
    };

    pub inline fn float(abi: Abi) Float {
        return switch (abi) {
            .gnun32sf,
            .gnusf,
            .musln32sf,
            .muslsf,
            .n32sf,
            .ohossf,
            .sf,
            .x32sf,
            => .soft,
            .f32,
            .gnuf32,
            .n32f32,
            .muslf32,
            => .hard32,
            .android,
            .call0,
            .gnu,
            .gnun32,
            .gnux32,
            .ilp32,
            .msvc,
            .musl,
            .musln32,
            .muslx32,
            .n32,
            .none,
            .ohos,
            .simulator,
            .x32,
            => .hard64,
        };
    }
};

pub const ObjectFormat = enum {
    /// C source code.
    c,
    /// The Common Object File Format used by Windows and UEFI.
    coff,
    /// The Executable and Linkable Format used by many Unixes.
    elf,
    /// The Intel HEX format for storing binary code in ASCII text.
    hex,
    /// LLVM binary intermediate representation.
    llvmbc,
    /// LLVM text intermediate representation.
    llvmir,
    /// The Mach object format used by macOS and other Apple platforms.
    macho,
    /// The a.out format used by Plan 9 from Bell Labs.
    plan9,
    /// Machine code with no metadata.
    raw,
    /// The Khronos Group's Standard Portable Intermediate Representation V.
    spirv,
    /// The WebAssembly binary format.
    wasm,

    pub fn fileExt(of: ObjectFormat, arch: Cpu.Arch) [:0]const u8 {
        return switch (of) {
            .c => ".c",
            .coff => ".obj",
            .elf, .macho, .wasm => ".o",
            .hex => ".ihex",
            .llvmbc => ".bc",
            .llvmir => ".ll",
            .plan9 => arch.plan9Ext(),
            .raw => ".bin",
            .spirv => ".spv",
        };
    }

    pub fn default(os_tag: Os.Tag, arch: Cpu.Arch) ObjectFormat {
        return switch (os_tag) {
            .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => .macho,
            .plan9 => .plan9,
            .uefi, .windows => .coff,
            else => switch (arch) {
                .spirv32, .spirv64 => .spirv,
                .wasm32, .wasm64 => .wasm,
                .spork8 => .raw,
                else => .elf,
            },
        };
    }
};

pub fn toElfMachine(target: *const Target) std.elf.EM {
    return switch (target.cpu.arch) {
        .aarch64, .aarch64be => .AARCH64,
        .alpha => .ALPHA,
        .amdgcn => .AMDGPU,
        .arc, .arceb => .ARC_COMPACT2,
        .arm, .armeb, .thumb, .thumbeb => .ARM,
        .avr => .AVR,
        .bpfeb, .bpfel => .BPF,
        .csky => .CSKY,
        .hexagon => .QDSP6,
        .hppa, .hppa64 => .PARISC,
        .kvx => .KVX,
        .lanai => .LANAI,
        .loongarch32, .loongarch64 => .LOONGARCH,
        .m88k => .@"88K",
        .m68k => .@"68K",
        .microblaze, .microblazeel => .MICROBLAZE,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        => .MIPS,
        .msp430 => .MSP430,
        .or1k => .OR1K,
        .powerpc, .powerpcle => .PPC,
        .powerpc64, .powerpc64le => .PPC64,
        .propeller => .PROPELLER,
        .riscv32, .riscv32be, .riscv64, .riscv64be => .RISCV,
        .s390x => .S390,
        .sh, .sheb => .SH,
        .sparc => .SPARC,
        .sparc64 => .SPARCV9,
        .ve => .VE,
        .x86_16, .x86, .x86c16 => .@"386",
        .x86_64 => .X86_64,
        .xcore => .XCORE,
        .xtensa, .xtensaeb => .XTENSA,
        .z80, .ez80 => .Z80,

        .nvptx,
        .nvptx64,
        .spirv32,
        .spirv64,
        .wasm32,
        .wasm64,
        .spork8,
        => .NONE,
    };
}

pub fn toCoffMachine(target: *const Target) std.coff.IMAGE.FILE.MACHINE {
    return switch (target.cpu.arch) {
        .alpha => .ALPHA64,
        .arm => .ARM,
        .thumb => .ARMNT,
        .aarch64 => .ARM64,
        .loongarch32 => .LOONGARCH32,
        .loongarch64 => .LOONGARCH64,
        .mips, .mipsf32 => .R3000BE,
        .mipsel, .mipsf32el => .R3000,
        .powerpcle => .POWERPC,
        .riscv32 => .RISCV32,
        .riscv64 => .RISCV64,
        .sh => .SH3,
        .x86, .x86c16 => .I386,
        .x86_64 => .AMD64,

        .aarch64be,
        .amdgcn,
        .arc,
        .arceb,
        .armeb,
        .avr,
        .bpfeb,
        .bpfel,
        .csky,
        .ez80,
        .hexagon,
        .hppa,
        .hppa64,
        .kvx,
        .lanai,
        .m88k,
        .m68k,
        .microblaze,
        .microblazeel,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .msp430,
        .nvptx,
        .nvptx64,
        .or1k,
        .powerpc,
        .powerpc64,
        .powerpc64le,
        .propeller,
        .riscv32be,
        .riscv64be,
        .s390x,
        .sheb,
        .sparc,
        .sparc64,
        .spirv32,
        .spirv64,
        .spork8,
        .thumbeb,
        .ve,
        .wasm32,
        .wasm64,
        .x86_16,
        .xcore,
        .xtensa,
        .xtensaeb,
        .z80,
        => .UNKNOWN,
    };
}

pub const Cpu = struct {
    /// Architecture
    arch: Arch,

    /// The CPU model to target. It has a set of features
    /// which are overridden with the `features` field.
    model: *const Model,

    /// An explicit list of the entire CPU feature set. It may differ from the specific CPU model's features.
    features: Feature.Set,

    pub const Feature = struct {
        /// The bit index into `Set`. Has a default value of `undefined` because the canonical
        /// structures are populated via comptime logic.
        index: Set.Index = undefined,

        /// Has a default value of `undefined` because the canonical
        /// structures are populated via comptime logic.
        name: []const u8 = undefined,

        /// If this corresponds to an LLVM-recognized feature, this will be populated;
        /// otherwise null.
        llvm_name: ?[:0]const u8,

        /// Human-friendly UTF-8 text.
        description: []const u8,

        /// Sparse `Set` of features this depends on.
        dependencies: Set,

        /// A bit set of all the features.
        ///
        /// The typed features for a given `Target.Cpu.Arch` can be found in
        /// `@field(Target, @tagName(arch.family()))`.
        pub const Set = struct {
            ints: [usize_count]usize,

            pub const needed_bit_count = 320;
            pub const byte_count = @divCeil(needed_bit_count, 8);
            pub const usize_count = (byte_count + (@sizeOf(usize) - 1)) / @sizeOf(usize);
            pub const Index = std.math.Log2Int(@Int(.unsigned, usize_count * @bitSizeOf(usize)));
            pub const ShiftInt = std.math.Log2Int(usize);

            pub const empty: Set = .{ .ints = @splat(0) };

            pub fn isEmpty(set: Set) bool {
                return for (set.ints) |x| {
                    if (x != 0) break false;
                } else true;
            }

            pub fn count(set: Set) std.math.IntFittingRange(0, needed_bit_count) {
                var sum: usize = 0;
                for (set.ints) |x| sum += @popCount(x);
                return @intCast(sum);
            }

            pub fn isEnabled(set: Set, arch_feature_index: Index) bool {
                const usize_index = arch_feature_index / @bitSizeOf(usize);
                const bit_index: ShiftInt = @intCast(arch_feature_index % @bitSizeOf(usize));
                return (set.ints[usize_index] & (@as(usize, 1) << bit_index)) != 0;
            }

            /// Adds the specified feature but not its dependencies.
            pub fn addFeature(set: *Set, arch_feature_index: Index) void {
                const usize_index = arch_feature_index / @bitSizeOf(usize);
                const bit_index: ShiftInt = @intCast(arch_feature_index % @bitSizeOf(usize));
                set.ints[usize_index] |= @as(usize, 1) << bit_index;
            }

            /// Adds the specified feature set but not its dependencies.
            pub fn addFeatureSet(set: *Set, other_set: Set) void {
                set.ints = @as(@Vector(usize_count, usize), set.ints) | @as(@Vector(usize_count, usize), other_set.ints);
            }

            /// Removes the specified feature but not its dependents.
            pub fn removeFeature(set: *Set, arch_feature_index: Index) void {
                const usize_index = arch_feature_index / @bitSizeOf(usize);
                const bit_index: ShiftInt = @intCast(arch_feature_index % @bitSizeOf(usize));
                set.ints[usize_index] &= ~(@as(usize, 1) << bit_index);
            }

            /// Removes the specified feature but not its dependents.
            pub fn removeFeatureSet(set: *Set, other_set: Set) void {
                set.ints = @as(@Vector(usize_count, usize), set.ints) & ~@as(@Vector(usize_count, usize), other_set.ints);
            }

            pub fn populateDependencies(set: *Set, all_features_list: []const Cpu.Feature) void {
                @setEvalBranchQuota(1000000);

                var old = set.ints;
                while (true) {
                    for (all_features_list, 0..) |feature, index_usize| {
                        const index: Index = @intCast(index_usize);
                        if (set.isEnabled(index)) {
                            set.addFeatureSet(feature.dependencies);
                        }
                    }
                    const nothing_changed = std.mem.eql(usize, &old, &set.ints);
                    if (nothing_changed) return;
                    old = set.ints;
                }
            }

            pub fn populateDependents(set: *Set, all_features_list: []const Cpu.Feature) void {
                @setEvalBranchQuota(1000000);

                var old = set.ints;
                while (true) {
                    for (all_features_list, 0..) |feature, index_usize| {
                        const index: Index = @intCast(index_usize);
                        if (!set.isEnabled(index)) {
                            if (!feature.dependencies.intersectWith(set.*).isEmpty()) {
                                set.addFeature(index);
                            }
                        }
                    }
                    const nothing_changed = std.mem.eql(usize, &old, &set.ints);
                    if (nothing_changed) return;
                    old = set.ints;
                }
            }

            pub fn asBytes(set: *const Set) *const [byte_count]u8 {
                return std.mem.sliceAsBytes(&set.ints)[0..byte_count];
            }

            pub fn eql(set: Set, other_set: Set) bool {
                return std.mem.eql(usize, &set.ints, &other_set.ints);
            }

            pub fn isSuperSetOf(set: Set, other_set: Set) bool {
                const V = @Vector(usize_count, usize);
                const set_v: V = set.ints;
                const other_v: V = other_set.ints;
                return @reduce(.And, (set_v & other_v) == other_v);
            }

            pub fn intersectWith(set: Set, other_set: Set) Set {
                return .{ .ints = @as(@Vector(usize_count, usize), set.ints) & @as(@Vector(usize_count, usize), other_set.ints) };
            }
        };

        pub fn FeatureSetFns(comptime F: type) type {
            return struct {
                /// Populates only the feature bits specified.
                pub fn featureSet(features: []const F) Set {
                    var x = Set.empty;
                    for (features) |feature| {
                        x.addFeature(@backingInt(feature));
                    }
                    return x;
                }

                /// Returns true if the specified feature is enabled.
                pub fn featureSetHas(set: Set, feature: F) bool {
                    return set.isEnabled(@backingInt(feature));
                }

                /// Returns true if any specified feature is enabled.
                pub fn featureSetHasAny(set: Set, features: anytype) bool {
                    inline for (features) |feature| {
                        if (set.isEnabled(@backingInt(@as(F, feature)))) return true;
                    }
                    return false;
                }

                /// Returns true if every specified feature is enabled.
                pub fn featureSetHasAll(set: Set, features: anytype) bool {
                    inline for (features) |feature| {
                        if (!set.isEnabled(@backingInt(@as(F, feature)))) return false;
                    }
                    return true;
                }
            };
        }
    };

    pub const Arch = enum {
        aarch64,
        aarch64be,

        alpha,

        amdgcn,

        arc,
        arceb,

        arm,
        armeb,
        thumb,
        thumbeb,

        avr,

        bpfeb,
        bpfel,

        csky,

        hexagon,

        hppa,
        hppa64,

        kvx,

        lanai,

        loongarch32,
        loongarch64,

        m68k,

        m88k,

        microblaze,
        microblazeel,

        mips,
        mipsel,
        mipsf32,
        mipsf32el,
        mipsf64,
        mipsf64el,
        mipsf64n8,
        mipsf64n8el,
        mipsn8,
        mipsn8el,
        mipsr6,
        mipsr6el,
        mips64,
        mips64el,
        mips64n8,
        mips64n8el,
        mips64r6,
        mips64r6el,

        msp430,

        nvptx,
        nvptx64,

        or1k,

        powerpc,
        powerpcle,
        powerpc64,
        powerpc64le,

        propeller,

        riscv32,
        riscv32be,
        riscv64,
        riscv64be,

        s390x,

        sh,
        sheb,

        sparc,
        sparc64,

        spork8,

        spirv32,
        spirv64,

        ve,

        wasm32,
        wasm64,

        x86_16,
        x86,
        x86c16,
        x86_64,

        xcore,

        xtensa,
        xtensaeb,

        z80,
        ez80,

        /// Deprecated; to be removed in 0.19.0.
        pub const aarch64_be: Arch = .aarch64be;

        /// An architecture family can encompass multiple architectures as represented by `Arch`.
        /// For a given family tag, it is guaranteed that an `std.Target.<tag>` namespace exists
        /// containing CPU model and feature data.
        pub const Family = enum {
            aarch64,
            alpha,
            amdgcn,
            arc,
            arm,
            avr,
            bpf,
            csky,
            hexagon,
            hppa,
            kvx,
            lanai,
            loongarch,
            m68k,
            m88k,
            microblaze,
            mips,
            msp430,
            nvptx,
            or1k,
            powerpc,
            propeller,
            riscv,
            s390x,
            sh,
            sparc,
            spirv,
            ve,
            wasm,
            x86,
            xcore,
            xtensa,
            z80,
            spork8,
        };

        pub inline fn family(arch: Arch) Family {
            return switch (arch) {
                .aarch64, .aarch64be => .aarch64,
                .alpha => .alpha,
                .amdgcn => .amdgcn,
                .arc, .arceb => .arc,
                .arm, .armeb, .thumb, .thumbeb => .arm,
                .avr => .avr,
                .bpfeb, .bpfel => .bpf,
                .csky => .csky,
                .hexagon => .hexagon,
                .hppa, .hppa64 => .hppa,
                .kvx => .kvx,
                .lanai => .lanai,
                .loongarch32, .loongarch64 => .loongarch,
                .m68k => .m68k,
                .m88k => .m88k,
                .microblaze, .microblazeel => .microblaze,
                .mips,
                .mipsel,
                .mipsf32,
                .mipsf32el,
                .mipsf64,
                .mipsf64el,
                .mipsf64n8,
                .mipsf64n8el,
                .mipsn8,
                .mipsn8el,
                .mipsr6,
                .mipsr6el,
                .mips64,
                .mips64el,
                .mips64n8,
                .mips64n8el,
                .mips64r6,
                .mips64r6el,
                => .mips,
                .msp430 => .msp430,
                .or1k => .or1k,
                .nvptx, .nvptx64 => .nvptx,
                .powerpc, .powerpcle, .powerpc64, .powerpc64le => .powerpc,
                .propeller => .propeller,
                .riscv32, .riscv32be, .riscv64, .riscv64be => .riscv,
                .s390x => .s390x,
                .sh, .sheb => .sh,
                .sparc, .sparc64 => .sparc,
                .spirv32, .spirv64 => .spirv,
                .spork8 => .spork8,
                .ve => .ve,
                .wasm32, .wasm64 => .wasm,
                .x86_16, .x86, .x86c16, .x86_64 => .x86,
                .xcore => .xcore,
                .xtensa, .xtensaeb => .xtensa,
                .z80, .ez80 => .z80,
            };
        }

        pub inline fn isX86(arch: Arch) bool {
            return switch (arch) {
                .x86_16, .x86_64 => true,
                else => arch.isX86_32(),
            };
        }

        pub inline fn isX86_32(arch: Arch) bool {
            return switch (arch) {
                .x86, .x86c16 => true,
                else => false,
            };
        }

        /// Note that this includes Thumb.
        pub inline fn isArm(arch: Arch) bool {
            return switch (arch) {
                .arm, .armeb => true,
                else => arch.isThumb(),
            };
        }

        pub inline fn isThumb(arch: Arch) bool {
            return switch (arch) {
                .thumb, .thumbeb => true,
                else => false,
            };
        }

        pub const isAARCH64 = @compileError("Renamed to isAarch64");

        pub inline fn isAarch64(arch: Arch) bool {
            return switch (arch) {
                .aarch64, .aarch64be => true,
                else => false,
            };
        }

        pub inline fn isArc(arch: Arch) bool {
            return switch (arch) {
                .arc, .arceb => true,
                else => false,
            };
        }

        pub inline fn isHppa(arch: Arch) bool {
            return switch (arch) {
                .hppa, .hppa64 => true,
                else => false,
            };
        }

        pub inline fn isWasm(arch: Arch) bool {
            return switch (arch) {
                .wasm32, .wasm64 => true,
                else => false,
            };
        }

        pub const isLoongArch = @compileError("Renamed to isLoongarch");

        pub inline fn isLoongarch(arch: Arch) bool {
            return switch (arch) {
                .loongarch32, .loongarch64 => true,
                else => false,
            };
        }

        pub const isRISCV = @compileError("Renamed to isRiscv");

        pub inline fn isRiscv(arch: Arch) bool {
            return arch.isRiscv32() or arch.isRiscv64();
        }

        pub inline fn isRiscv32(arch: Arch) bool {
            return switch (arch) {
                .riscv32, .riscv32be => true,
                else => false,
            };
        }

        pub inline fn isRiscv64(arch: Arch) bool {
            return switch (arch) {
                .riscv64, .riscv64be => true,
                else => false,
            };
        }

        pub inline fn isMicroblaze(arch: Arch) bool {
            return switch (arch) {
                .microblaze, .microblazeel => true,
                else => false,
            };
        }

        pub const isMIPS = @compileError("Renamed to isMips");

        pub inline fn isMips(arch: Arch) bool {
            return arch.isMips32() or arch.isMips64();
        }

        pub const isMIPS32 = @compileError("Renamed to isMips32");

        pub inline fn isMips32(arch: Arch) bool {
            return switch (arch) {
                .mips,
                .mipsel,
                .mipsf32,
                .mipsf32el,
                .mipsf64,
                .mipsf64el,
                .mipsf64n8,
                .mipsf64n8el,
                .mipsn8,
                .mipsn8el,
                .mipsr6,
                .mipsr6el,
                => true,
                else => false,
            };
        }

        pub const isMIPS64 = @compileError("Renamed to isMips64");

        pub inline fn isMips64(arch: Arch) bool {
            return switch (arch) {
                .mips64,
                .mips64el,
                .mips64n8,
                .mips64n8el,
                .mips64r6,
                .mips64r6el,
                => true,
                else => false,
            };
        }

        pub inline fn isMipsF32(arch: Arch) bool {
            return switch (arch) {
                .mipsf32,
                .mipsf32el,
                => true,
                else => false,
            };
        }

        pub inline fn isMipsF64(arch: Arch) bool {
            return switch (arch) {
                .mipsf64,
                .mipsf64el,
                .mipsf64n8,
                .mipsf64n8el,
                => true,
                else => arch.isMipsR6() or arch.isMips64(),
            };
        }

        pub inline fn isMipsN8(arch: Arch) bool {
            return switch (arch) {
                .mipsf64n8,
                .mipsf64n8el,
                .mipsn8,
                .mipsn8el,
                .mips64n8,
                .mips64n8el,
                => true,
                else => arch.isMipsR6(),
            };
        }

        pub inline fn isMipsR6(arch: Arch) bool {
            return switch (arch) {
                .mipsr6,
                .mipsr6el,
                .mips64r6,
                .mips64r6el,
                => true,
                else => false,
            };
        }

        pub const isPowerPC = @compileError("Renamed to isPowerpc");

        pub inline fn isPowerpc(arch: Arch) bool {
            return arch.isPowerpc32() or arch.isPowerpc64();
        }

        pub const isPowerPC32 = @compileError("Renamed to isPowerpc32");

        pub inline fn isPowerpc32(arch: Arch) bool {
            return switch (arch) {
                .powerpc, .powerpcle => true,
                else => false,
            };
        }

        pub const isPowerPC64 = @compileError("Renamed to isPowerpc64");

        pub inline fn isPowerpc64(arch: Arch) bool {
            return switch (arch) {
                .powerpc64, .powerpc64le => true,
                else => false,
            };
        }

        pub const isSPARC = @compileError("Renamed to isSparc");

        pub inline fn isSparc(arch: Arch) bool {
            return switch (arch) {
                .sparc, .sparc64 => true,
                else => false,
            };
        }

        pub const isSpirV = @compileError("Renamed to isSpirv");

        pub inline fn isSpirv(arch: Arch) bool {
            return switch (arch) {
                .spirv32, .spirv64 => true,
                else => false,
            };
        }

        pub inline fn isSh(arch: Arch) bool {
            return switch (arch) {
                .sh, .sheb => true,
                else => false,
            };
        }

        pub inline fn isBpf(arch: Arch) bool {
            return switch (arch) {
                .bpfel, .bpfeb => true,
                else => false,
            };
        }

        pub inline fn isNvptx(arch: Arch) bool {
            return switch (arch) {
                .nvptx, .nvptx64 => true,
                else => false,
            };
        }

        pub inline fn isXtensa(arch: Arch) bool {
            return switch (arch) {
                .xtensa, .xtensaeb => true,
                else => false,
            };
        }

        pub inline fn isZ80(arch: Arch) bool {
            return switch (arch) {
                .z80, .ez80 => true,
                else => false,
            };
        }

        pub fn parseCpuModel(arch: Arch, cpu_name: []const u8) ?*const Cpu.Model {
            for (arch.allCpuModels()) |cpu| {
                if (std.mem.eql(u8, cpu_name, cpu.name)) {
                    return cpu;
                }
            }
            return null;
        }

        pub fn endian(arch: Arch) std.builtin.Endian {
            return switch (arch) {
                .aarch64,
                .alpha,
                .arm,
                .arc,
                .avr,
                .bpfel,
                .csky,
                .ez80,
                .hexagon,
                .kvx,
                .loongarch32,
                .loongarch64,
                .microblazeel,
                .mipsel,
                .mipsf32el,
                .mipsf64el,
                .mipsf64n8el,
                .mipsn8el,
                .mipsr6el,
                .mips64el,
                .mips64n8el,
                .mips64r6el,
                .msp430,
                .powerpcle,
                .powerpc64le,
                .propeller,
                .riscv32,
                .riscv64,
                .sh,
                .thumb,
                .ve,
                .wasm32,
                .wasm64,
                .x86_16,
                .x86,
                .x86c16,
                .x86_64,
                .xcore,
                .xtensa,
                .z80,
                => .little,

                .aarch64be,
                .arceb,
                .armeb,
                .bpfeb,
                .hppa,
                .hppa64,
                .lanai,
                .m68k,
                .m88k,
                .microblaze,
                .mips,
                .mipsf32,
                .mipsf64,
                .mipsf64n8,
                .mipsn8,
                .mipsr6,
                .mips64,
                .mips64n8,
                .mips64r6,
                .or1k,
                .powerpc,
                .powerpc64,
                .riscv32be,
                .riscv64be,
                .s390x,
                .sheb,
                .thumbeb,
                .sparc,
                .sparc64,
                .xtensaeb,
                .spork8,
                => .big,

                // GPU endianness is opaque. For now, assume little endian.
                .amdgcn,
                .nvptx,
                .nvptx64,
                .spirv32,
                .spirv64,
                => .little,
            };
        }

        /// All CPU features Zig is aware of, sorted lexicographically by name.
        pub fn allFeaturesList(arch: Arch) []const Cpu.Feature {
            return switch (arch.family()) {
                inline else => |f| &@field(Target, @tagName(f)).all_features,
            };
        }

        /// All processors Zig is aware of, sorted lexicographically by name.
        pub fn allCpuModels(arch: Arch) []const *const Cpu.Model {
            return switch (arch.family()) {
                inline else => |f| comptime allCpusFromDecls(@field(Target, @tagName(f)).cpu),
            };
        }

        fn allCpusFromDecls(comptime cpus: type) []const *const Cpu.Model {
            @setEvalBranchQuota(2000);
            const decl_names = @typeInfo(cpus).@"struct".decl_names;
            var array: [decl_names.len]*const Cpu.Model = undefined;
            for (decl_names, 0..) |decl_name, i| {
                array[i] = &@field(cpus, decl_name);
            }
            const finalized = array;
            return &finalized;
        }

        /// 0c spim    little-endian MIPS 3000 family
        /// 1c 68000   Motorola MC68000
        /// 2c 68020   Motorola MC68020
        /// 5c arm     little-endian ARM
        /// 6c amd64   AMD64 and compatibles (e.g., Intel EM64T)
        /// 7c arm64   ARM64 (ARMv8)
        /// 8c 386     Intel x86, i486, Pentium, etc.
        /// kc sparc   Sun SPARC
        /// qc power   Power PC
        /// vc mips    big-endian MIPS 3000 family
        pub fn plan9Ext(arch: Cpu.Arch) [:0]const u8 {
            return switch (arch) {
                .arm => ".5",
                .x86_64 => ".6",
                .aarch64 => ".7",
                .x86 => ".8",
                .sparc => ".k",
                .powerpc, .powerpcle => ".q",
                .mips, .mipsel => ".v",
                // ISAs without designated characters get 'X' for lack of a better option.
                else => ".X",
            };
        }

        /// Returns the array of `Arch` to which a specific `std.builtin.CallingConvention` applies.
        /// Asserts that `cc` is not `.auto`, `.@"async"`, `.naked`, or `.@"inline"`.
        pub fn fromCallingConvention(cc: std.builtin.CallingConvention.Tag) []const Arch {
            return switch (cc) {
                .auto,
                .async,
                .naked,
                .@"inline",
                => unreachable,

                .x86_64_sysv,
                .x86_64_x32,
                .x86_64_win,
                .x86_64_regcall_v3_sysv,
                .x86_64_regcall_v4_win,
                .x86_64_vectorcall,
                .x86_64_interrupt,
                .x86_64_preserve_none,
                .x86_64_preserve_most,
                => &.{.x86_64},

                .x86_sysv,
                .x86_win,
                .x86_mingw,
                .x86_stdcall,
                .x86_fastcall,
                .x86_thiscall,
                .x86_thiscall_mingw,
                .x86_regcall_v3,
                .x86_regcall_v4_win,
                .x86_vectorcall,
                .x86_interrupt,
                => &.{ .x86, .x86c16 },

                .x86_16_cdecl,
                .x86_16_stdcall,
                .x86_16_regparmcall,
                .x86_16_interrupt,
                => &.{.x86_16},

                .aarch64_aapcs,
                .aarch64_aapcs_darwin,
                .aarch64_aapcs_win,
                .aarch64_vfabi,
                .aarch64_vfabi_sve,
                .aarch64_preserve_none,
                .aarch64_preserve_most,
                => &.{ .aarch64, .aarch64be },

                .alpha_osf,
                => &.{.alpha},

                .arm_aapcs,
                .arm_aapcs_vfp,
                .arm_interrupt,
                => &.{ .arm, .armeb, .thumb, .thumbeb },

                .mips64_n64,
                .mips64_n32,
                .mips64_interrupt,
                => &.{
                    .mips64,
                    .mips64el,
                    .mips64n8,
                    .mips64n8el,
                    .mips64r6,
                    .mips64r6el,
                },

                .mips_o32,
                .mips_interrupt,
                => &.{
                    .mips,
                    .mipsel,
                    .mipsf32,
                    .mipsf32el,
                    .mipsf64,
                    .mipsf64el,
                    .mipsf64n8,
                    .mipsf64n8el,
                    .mipsn8,
                    .mipsn8el,
                    .mipsr6,
                    .mipsr6el,
                },

                .riscv64_lp64,
                .riscv64_lp64_v,
                .riscv64_interrupt,
                .riscv64_preserve_most,
                => &.{ .riscv64, .riscv64be },

                .riscv32_ilp32,
                .riscv32_ilp32_v,
                .riscv32_interrupt,
                .riscv32_preserve_most,
                => &.{ .riscv32, .riscv32be },

                .sparc64_sysv,
                => &.{.sparc64},

                .sparc_sysv,
                => &.{.sparc},

                .powerpc64_elf,
                .powerpc64_elf_altivec,
                .powerpc64_elf_v2,
                => &.{ .powerpc64, .powerpc64le },

                .powerpc_sysv,
                .powerpc_sysv_altivec,
                .powerpc_aix,
                .powerpc_aix_altivec,
                => &.{ .powerpc, .powerpcle },

                .wasm_mvp,
                => &.{ .wasm64, .wasm32 },

                .arc_sysv,
                .arc_interrupt,
                => &.{ .arc, .arceb },

                .avr_gnu,
                .avr_builtin,
                .avr_signal,
                .avr_interrupt,
                => &.{.avr},

                .bpf_std,
                => &.{ .bpfel, .bpfeb },

                .csky_sysv,
                .csky_interrupt,
                => &.{.csky},

                .hexagon_sysv,
                .hexagon_sysv_hvx,
                => &.{.hexagon},

                .hppa_elf,
                => &.{.hppa},

                .hppa64_elf,
                => &.{.hppa64},

                .kvx_lp64,
                .kvx_ilp32,
                => &.{.kvx},

                .lanai_sysv,
                => &.{.lanai},

                .loongarch64_lp64,
                .loongarch64_preserve_none,
                .loongarch64_preserve_most,
                => &.{.loongarch64},

                .loongarch32_ilp32,
                .loongarch32_preserve_none,
                .loongarch32_preserve_most,
                => &.{.loongarch32},

                .m68k_sysv,
                .m68k_gnu,
                .m68k_rtd,
                .m68k_interrupt,
                => &.{.m68k},

                .m88k_sysv,
                => &.{.m88k},

                .microblaze_std,
                .microblaze_interrupt,
                => &.{ .microblaze, .microblazeel },

                .msp430_eabi,
                .msp430_interrupt,
                => &.{.msp430},

                .or1k_sysv,
                => &.{.or1k},

                .propeller_sysv,
                => &.{.propeller},

                .s390x_sysv,
                .s390x_sysv_vx,
                => &.{.s390x},

                .sh_gnu,
                .sh_renesas,
                .sh_interrupt,
                => &.{ .sh, .sheb },

                .ve_sysv,
                => &.{.ve},

                .xcore_xs1,
                .xcore_xs2,
                => &.{.xcore},

                .xtensa_call0,
                .xtensa_windowed,
                => &.{ .xtensa, .xtensaeb },

                .amdgcn_device,
                .amdgcn_kernel,
                .amdgcn_cs,
                => &.{.amdgcn},

                .nvptx_device,
                .nvptx_kernel,
                => &.{ .nvptx, .nvptx64 },

                .spirv_device,
                .spirv_kernel,
                .spirv_fragment,
                .spirv_vertex,
                .spirv_task,
                .spirv_mesh,
                => &.{ .spirv32, .spirv64 },

                .spork8,
                => &.{.spork8},

                .z80_cet,
                .z80_tiflags,
                => &.{.z80},

                .ez80_cet,
                .ez80_tiflags,
                => &.{.ez80},
            };
        }
    };

    pub const Model = struct {
        name: []const u8,
        llvm_name: ?[:0]const u8,
        features: Feature.Set,

        pub fn toCpu(model: *const Model, arch: Arch) Cpu {
            var features = model.features;
            features.populateDependencies(arch.allFeaturesList());
            return .{
                .arch = arch,
                .model = model,
                .features = features,
            };
        }

        /// Returns the most bare-bones CPU model that is valid for `arch`. Note that this function
        /// can return CPU models that are understood by LLVM, but *not* understood by Clang. If
        /// Clang compatibility is important, consider using `baseline` instead.
        ///
        /// Returns `null` if `arch` has no meaningful notion of a generic model, e.g. AVR. For such
        /// architectures, an explicit model is always required. Guaranteed to return `null` for the
        /// same `arch` values that `baseline` does.
        pub fn generic(arch: Arch) ?*const Model {
            return switch (arch) {
                .amdgcn,
                .avr,
                => null,

                .aarch64, .aarch64be => &aarch64.cpu.armv8a,
                .alpha => &alpha.cpu.ev4,
                .arc, .arceb => &arc.cpu.arcv2,
                .arm, .armeb => &arm.cpu.armv4,
                .bpfel, .bpfeb => &bpf.cpu.v1,
                .csky => &csky.cpu.e2,
                .hexagon => &hexagon.cpu.hexagonv60,
                .hppa => &hppa.cpu.ts_1,
                .hppa64 => &hppa.cpu.pa_8000,
                .kvx => &kvx.cpu.coolidge_v1,
                .lanai => &lanai.cpu.v11,
                .loongarch32 => &loongarch.cpu.generic_la32,
                .loongarch64 => &loongarch.cpu.generic_la64,
                .m68k => &m68k.cpu.m68000,
                .m88k => &m88k.cpu.m88000,
                .microblaze, .microblazeel => &microblaze.cpu.v2_00,
                .mips, .mipsel => &mips.cpu.mips1,
                .mipsf32, .mipsf32el => &mips.cpu.mips1,
                .mipsf64, .mipsf64el => &mips.cpu.mips3,
                .mipsf64n8, .mipsf64n8el, .mipsn8, .mipsn8el => &mips.cpu.mips32r2,
                .mipsr6, .mipsr6el => &mips.cpu.mips32r6,
                .mips64, .mips64el => &mips.cpu.mips3,
                .mips64n8, .mips64n8el => &mips.cpu.mips64r2,
                .mips64r6, .mips64r6el => &mips.cpu.mips64r6,
                .msp430 => &msp430.cpu.msp430,
                .nvptx, .nvptx64 => &nvptx.cpu.sm_20,
                .or1k => &or1k.cpu.orbis32,
                .powerpc, .powerpcle => &powerpc.cpu.ppc32,
                .powerpc64, .powerpc64le => &powerpc.cpu.ppc64,
                .propeller => &propeller.cpu.p1,
                .riscv32, .riscv32be => &riscv.cpu.rv32i,
                .riscv64, .riscv64be => &riscv.cpu.rv64i,
                .s390x => &s390x.cpu.arch8,
                .sh, .sheb => &sh.cpu.sh1,
                .sparc => &sparc.cpu.v7,
                .sparc64 => &sparc.cpu.v9, // SPARC can only be 64-bit from v9 and up.
                .spirv32, .spirv64 => &spirv.cpu.v1_0,
                .thumb, .thumbeb => &arm.cpu.armv4t,
                .ve => &ve.cpu.ve10,
                .wasm32, .wasm64 => &wasm.cpu.mvp,
                .x86_16 => &x86.cpu.i186,
                .x86, .x86c16 => &x86.cpu.i386,
                .x86_64 => &x86.cpu.x86_64,
                .xcore => &xcore.cpu.xs1b,
                .xtensa, .xtensaeb => &xtensa.cpu.xtensa,
                .z80 => &z80.cpu.z80,
                .ez80 => &z80.cpu.ez80,
                inline else => |a| &@field(Target, @tagName(a.family())).cpu.generic,
            };
        }

        /// Returns a conservative CPU model for `arch` that is expected to be compatible with the
        /// vast majority of hardware available. This function is guaranteed to return CPU models
        /// that are understood by both LLVM and Clang, unlike `generic`.
        ///
        /// For certain `os` values, this function will additionally bump the baseline higher than
        /// the baseline would be for `arch` in isolation; for example, for `aarch64-macos`, the
        /// baseline is considered to be `apple_m1`. To avoid this behavior entirely, pass
        /// `Os.Tag.freestanding`.
        ///
        /// Returns `null` if `arch` has no meaningful notion of a baseline model, e.g. AVR. For
        /// such architectures, an explicit model is always required. Guaranteed to return `null`
        /// for the same `arch` values that `generic` does.
        pub fn baseline(arch: Arch, os: Os, abi: Abi) ?*const Model {
            _ = abi;
            return switch (arch) {
                .amdgcn,
                .avr,
                => null,

                .alpha => &alpha.cpu.ev56,
                .arm => switch (os.tag) {
                    .@"3ds" => &arm.cpu.mpcore,
                    .vita => &arm.cpu.kermit,
                    .gba => &arm.cpu.arm7tdmi,
                    .@"switch" => &arm.cpu.cortex_a57,
                    else => &arm.cpu.armv7a,
                },
                .thumb => switch (os.tag) {
                    .vita => &arm.cpu.kermit,
                    .gba => &arm.cpu.arm7tdmi,
                    else => &arm.cpu.armv7a,
                },
                .armeb, .thumbeb => &arm.cpu.armv7a,
                .aarch64 => switch (os.tag) {
                    .haiku => &aarch64.cpu.armv8a,
                    .driverkit, .maccatalyst, .macos => &aarch64.cpu.apple_m1,
                    .ios => &aarch64.cpu.apple_a10,
                    .tvos => &aarch64.cpu.apple_a7,
                    .visionos => &aarch64.cpu.apple_m2,
                    .watchos => &aarch64.cpu.apple_s6,
                    .@"switch" => &aarch64.cpu.cortex_a57,
                    else => generic(arch),
                },
                .bpfel, .bpfeb => &bpf.cpu.v3,
                .csky => &csky.cpu.ck810,
                .hexagon => &hexagon.cpu.hexagonv68,
                .hppa => &hppa.cpu.pa_7000,
                .loongarch32 => &loongarch.cpu.la32v1_0,
                .loongarch64 => &loongarch.cpu.la64v1_0,
                .m68k => &m68k.cpu.m68030,
                .microblaze, .microblazeel => &microblaze.cpu.v7_20,
                .mips => &mips.cpu.mips32r2,
                .mipsel => switch (os.tag) {
                    .psx => &mips.cpu.r3000a,
                    .psp => &mips.cpu.allegrex,
                    else => &mips.cpu.mips32r2,
                },
                .mipsf64, .mipsf64el => &mips.cpu.mips32r2,
                .mips64 => switch (os.tag) {
                    .openbsd => &mips.cpu.octeon,
                    else => &mips.cpu.mips64r2,
                },
                .mips64el => &mips.cpu.mips64r2,
                .nvptx, .nvptx64 => &nvptx.cpu.sm_52,
                .or1k => &or1k.cpu.mor1kx,
                .powerpc => switch (os.tag) {
                    .openbsd, .wiiu => &powerpc.cpu.@"750",
                    else => generic(arch),
                },
                .powerpc64 => switch (os.tag) {
                    .linux, .freebsd => &powerpc.cpu.pwr8,
                    .openbsd => &powerpc.cpu.pwr9,
                    .ps3 => &powerpc.cpu.cell,
                    else => generic(arch),
                },
                .powerpc64le => &powerpc.cpu.pwr8,
                .riscv32, .riscv32be => &riscv.cpu.rv32gc,
                .riscv64, .riscv64be => &riscv.cpu.rv64gc,
                .s390x => &s390x.cpu.arch11,
                .sh, .sheb => switch (os.tag) {
                    .netbsd => &sh.cpu.sh3,
                    else => &sh.cpu.sh4,
                },
                .sparc => switch (os.tag) {
                    .linux => &sparc.cpu.v9, // glibc does not work with 'plain' v8.
                    else => &sparc.cpu.v8,
                },
                .sparc64 => &sparc.cpu.ultrasparc,
                .spirv32 => switch (os.tag) {
                    .opencl => &spirv.cpu.opencl_v2_1,
                    .opengl => &spirv.cpu.opengl_v4_6,
                    .vulkan => &spirv.cpu.vulkan_v1_0,
                    else => generic(arch),
                },
                .spirv64 => switch (os.tag) {
                    .opencl => &spirv.cpu.opencl_v2_1,
                    .vulkan => &spirv.cpu.vulkan_v1_0,
                    else => generic(arch),
                },
                .x86 => &x86.cpu.pentium4,
                .x86_64 => switch (os.tag) {
                    .driverkit, .maccatalyst, .macos => &x86.cpu.nehalem,
                    .ps4 => &x86.cpu.btver2,
                    .ps5 => &x86.cpu.znver2,
                    else => generic(arch),
                },
                .xtensa => &xtensa.cpu.esp32,
                .wasm32, .wasm64 => &wasm.cpu.lime1,

                else => generic(arch),
            };
        }
    };

    /// The "default" set of CPU features for cross-compiling. A conservative set
    /// of features that is expected to be supported on most available hardware.
    ///
    /// Returns `null` if `arch` has no meaningful notion of a baseline model,
    /// e.g. AVR. For such architectures, an explicit model is always required.
    pub fn baseline(arch: Arch, os: Os, abi: Abi) ?Cpu {
        return (Model.baseline(arch, os, abi) orelse return null).toCpu(arch);
    }

    /// Returns true if `feature` is enabled.
    pub fn has(cpu: Cpu, comptime family: Arch.Family, feature: @field(Target, @tagName(family)).Feature) bool {
        if (family != cpu.arch.family()) return false;
        return cpu.features.isEnabled(@backingInt(feature));
    }

    /// Returns true if any feature in `features` is enabled.
    pub fn hasAny(cpu: Cpu, comptime family: Arch.Family, features: []const @field(Target, @tagName(family)).Feature) bool {
        if (family != cpu.arch.family()) return false;
        for (features) |feature| {
            if (cpu.features.isEnabled(@backingInt(feature))) return true;
        }
        return false;
    }

    /// Returns true if all features in `features` are enabled.
    pub fn hasAll(cpu: Cpu, comptime family: Arch.Family, features: []const @field(Target, @tagName(family)).Feature) bool {
        if (family != cpu.arch.family()) return false;
        for (features) |feature| {
            if (!cpu.features.isEnabled(@backingInt(feature))) return false;
        }
        return true;
    }
};

/// Deprecated; to be removed in 0.19.0. Use `printZigTriple` instead.
pub fn zigTriple(target: *const Target, gpa: Allocator) Allocator.Error![]u8 {
    return gpa.print("{f}", .{std.fmt.alt(target, .printZigTriple)});
}

pub fn printZigTriple(target: *const Target, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const version_range = target.os.versionRange();

    try w.print("{t}-{t}", .{ target.cpu.arch, target.os.tag });
    switch (version_range) {
        .none => {},
        .semver => |vr| try w.print(".{f}...{f}", .{
            Query.PrintVersion{ .version = vr.min },
            Query.PrintVersion{ .version = vr.max },
        }),
        inline .hurd, .linux => |vr| try w.print(".{f}...{f}", .{
            Query.PrintVersion{ .version = vr.range.min },
            Query.PrintVersion{ .version = vr.range.max },
        }),
        // This is counting on a custom format() function defined on `WindowsVersion`
        // to add a prefix '.' and make there be a total of three dots.
        .windows => |range| try w.print("{f}..{f}", .{ range.min, range.max }),
    }
    if (target.isGnuLibC())
        try w.print("-{t}.{f}", .{ target.abi, Query.PrintVersion{ .version = version_range.gnuLibCVersion().? } })
    else if (target.isMuslLibC())
        try w.print("-{t}.{f}", .{ target.abi, Query.PrintVersion{ .version = version_range.muslLibCVersion().? } })
    else if (target.isBionicLibC())
        try w.print("-{t}.{d}", .{ target.abi, target.os.version_range.linux.android })
    else
        try w.print("-{t}", .{target.abi});
}

pub const hurdTupleSimple = @compileError("Deprecated. Use `std.zig.target.hurdTupleSimple` instead");

pub const hurdTuple = @compileError("Deprecated. Use `std.zig.target.hurdTuple` instead");

pub const linuxTripleSimple = @compileError("Deprecated. Use `std.zig.target.linuxTripleSimple` instead");

pub const linuxTriple = @compileError("Deprecated. Use `std.zig.target.linuxTriple` instead");

pub fn exeFileExt(target: *const Target) [:0]const u8 {
    return target.os.tag.exeFileExt(target.cpu.arch);
}

pub fn staticLibSuffix(target: *const Target) [:0]const u8 {
    return target.os.tag.staticLibSuffix(target.abi);
}

pub fn dynamicLibSuffix(target: *const Target) [:0]const u8 {
    return target.os.tag.dynamicLibSuffix();
}

pub fn libPrefix(target: *const Target) [:0]const u8 {
    return target.os.tag.libPrefix(target.abi);
}

pub inline fn isMinGW(target: *const Target) bool {
    return target.os.tag == .windows and target.abi.isGnu();
}

pub inline fn isGnuLibC(target: *const Target) bool {
    return switch (target.os.tag) {
        .hurd, .linux => target.abi.isGnu(),
        else => false,
    };
}

pub inline fn isMuslLibC(target: *const Target) bool {
    return target.os.tag == .linux and target.abi.isMusl();
}

pub inline fn isBionicLibC(target: *const Target) bool {
    return target.os.tag == .linux and target.abi.isAndroid();
}

pub inline fn isDarwinLibC(target: *const Target) bool {
    return switch (target.abi) {
        .none, .simulator => target.os.tag.isDarwin(),
        else => false,
    };
}

pub inline fn isFreeBSDLibC(target: *const Target) bool {
    return switch (target.abi) {
        .none => target.os.tag == .freebsd,
        else => false,
    };
}

pub inline fn isNetBSDLibC(target: *const Target) bool {
    return switch (target.abi) {
        .none, .n32sf, .sf => target.os.tag == .netbsd,
        else => false,
    };
}

pub inline fn isOpenBSDLibC(target: *const Target) bool {
    return switch (target.abi) {
        .none, .sf => target.os.tag == .openbsd,
        else => false,
    };
}

/// Does this target require linking libc? This may be the case if the target has an unstable
/// syscall interface, for example.
pub fn requiresLibC(target: *const Target) bool {
    return switch (target.os.tag) {
        .illumos,
        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .watchos,
        .visionos,
        .dragonfly,
        .haiku,
        .serenity,
        .emscripten,
        => true,

        // Android API levels prior to 29 did not have native TLS support. For these API levels, TLS
        // is implemented through calls to `__emutls_get_address`. We provide this function in
        // compiler-rt, but it's implemented by way of `pthread_key_create` et al, so linking libc
        // is required.
        .linux => target.abi.isAndroid() and target.os.version_range.linux.android < 29,

        .windows,
        .freebsd,
        .netbsd,
        .openbsd,
        .freestanding,
        .fuchsia,
        .managarm,
        .rtems,
        .cuda,
        .nvcl,
        .amdhsa,
        .psx,
        .ps3,
        .ps4,
        .ps5,
        .gba,
        .psp,
        .vita,
        .hurd,
        .wasi,
        .uefi,
        .opencl,
        .opengl,
        .vulkan,
        .plan9,
        .other,
        .@"3ds",
        .wiiu,
        .@"switch",
        .tios,
        .ashetos,
        => false,
    };
}

/// The places where a user can specify an address space attribute
pub const AddressSpaceContext = enum {
    /// A function is specified to be placed in a certain address space.
    function,
    /// A (global) variable is specified to be placed in a certain address space. In contrast to
    /// `.constant`, these values (and thus the address space they will be placed in) are required
    /// to be mutable.
    variable,
    /// A (global) constant value is specified to be placed in a certain address space. In contrast
    /// to `.variable`, values placed in this address space are not required to be mutable.
    constant,
    /// A pointer is ascripted to point into a certain address space.
    pointer,
};

/// Returns whether this target supports `address_space`. If `context` is `null`, this
/// function simply answers the general question of whether the target has any concept
/// of `address_space`; if non-`null`, the function additionally checks whether
/// `address_space` is valid in that context.
pub fn supportsAddressSpace(
    target: Target,
    address_space: std.builtin.AddressSpace,
    context: ?AddressSpaceContext,
) bool {
    const arch = target.cpu.arch;

    const is_nvptx = arch.isNvptx();
    const is_spirv = arch.isSpirv();
    const is_gpu = is_nvptx or is_spirv or arch == .amdgcn;

    return switch (address_space) {
        .generic => true,
        .fs, .gs, .ss => (arch.isX86()) and (context == null or context == .pointer),
        // Technically x86 can use segmentation...
        .far => (arch == .x86_16),

        .flash, .flash1, .flash2, .flash3, .flash4, .flash5 => arch == .avr, // TODO this should also check how many flash banks the cpu has
        .cog, .hub => arch == .propeller,
        .lut => target.cpu.has(.propeller, .p2),

        .global, .local, .shared => is_gpu,
        .private => is_spirv,
        .constant => (is_gpu and (context == null or context == .constant)) or
            (is_spirv and (context == null or context == .constant or context == .pointer)),
        .param => is_nvptx,
        .input, .output, .uniform, .push_constant, .storage_buffer => is_spirv,
        .physical_storage_buffer => arch == .spirv64,
    };
}

pub const DynamicLinker = struct {
    /// Contains the memory used to store the dynamic linker path. This field
    /// should not be used directly. See `get` and `set`. This field exists so
    /// that this API requires no allocator.
    buffer: [max_len]u8,

    /// Used to construct the dynamic linker path. This field should not be used
    /// directly. See `get` and `set`.
    len: u8,

    pub const max_len = 255;

    pub const none: DynamicLinker = .{ .buffer = undefined, .len = 0 };

    /// Asserts that the length is less than or equal to `max_len`.
    pub fn init(maybe_path: ?[]const u8) DynamicLinker {
        var dl: DynamicLinker = undefined;
        dl.set(maybe_path);
        return dl;
    }

    pub fn initFmt(comptime fmt_str: []const u8, args: anytype) !DynamicLinker {
        var dl: DynamicLinker = undefined;
        try dl.setFmt(fmt_str, args);
        return dl;
    }

    /// The returned memory has the same lifetime as the `DynamicLinker`.
    pub fn get(dl: *const DynamicLinker) ?[]const u8 {
        return if (dl.len > 0) dl.buffer[0..dl.len] else null;
    }

    /// Asserts that the length is less than or equal to `max_len`.
    pub fn set(dl: *DynamicLinker, maybe_path: ?[]const u8) void {
        const path = maybe_path orelse "";
        @memcpy(dl.buffer[0..path.len], path);
        dl.len = @intCast(path.len);
    }

    /// Asserts that the length is less than or equal to `max_len`.
    pub fn setFmt(dl: *DynamicLinker, comptime fmt_str: []const u8, args: anytype) !void {
        dl.len = @intCast((try std.mem.print(&dl.buffer, fmt_str, args)).len);
    }

    pub fn eql(lhs: DynamicLinker, rhs: DynamicLinker) bool {
        return std.mem.eql(u8, lhs.buffer[0..lhs.len], rhs.buffer[0..rhs.len]);
    }

    pub const Kind = enum {
        /// No dynamic linker.
        none,
        /// Dynamic linker path is determined by the arch/OS components.
        arch_os,
        /// Dynamic linker path is determined by the arch/OS/ABI components.
        arch_os_abi,
    };

    pub fn kind(os: Os.Tag) Kind {
        return switch (os) {
            .fuchsia,
            .managarm,

            .haiku,
            .illumos,
            .serenity,

            .dragonfly,
            .freebsd,
            .netbsd,
            .openbsd,

            .driverkit,
            .ios,
            .maccatalyst,
            .macos,
            .tvos,
            .visionos,
            .watchos,

            .ps4,
            .ps5,
            => .arch_os,

            .hurd,
            .linux,
            => .arch_os_abi,

            .freestanding,
            .other,

            .plan9,
            .rtems,

            .uefi,
            .windows,

            .@"3ds",
            .wiiu,
            .@"switch",
            .gba,

            .psx,
            .ps3,
            .psp,
            .vita,

            .emscripten,
            .wasi,

            .amdhsa,
            .cuda,
            .nvcl,
            .opencl,
            .opengl,
            .vulkan,

            .tios,
            .ashetos,
            => .none,
        };
    }

    /// The strictness of this function depends on the value of `kind(os.tag)`:
    ///
    /// * `.none`: Ignores all arguments and just returns `none`.
    /// * `.arch_os`: Ignores `abi` and returns the dynamic linker matching `cpu` and `os`.
    /// * `.arch_os_abi`: Returns the dynamic linker matching `cpu`, `os`, and `abi`.
    ///
    /// In the case of `.arch_os` in particular, callers should be aware that a valid dynamic linker
    /// being returned only means that the `cpu` + `os` combination represents a platform that
    /// actually exists and which has an established dynamic linker path that does not change with
    /// the ABI; it does not necessarily mean that `abi` makes any sense at all for that platform.
    /// The responsibility for determining whether `abi` is valid in this case rests with the
    /// caller. `Abi.default()` can be used to pick a best-effort default ABI for such platforms.
    pub fn standard(arch: Cpu.Arch, os: Os.Tag, abi: Abi) DynamicLinker {
        return switch (os) {
            .fuchsia => switch (arch) {
                .arm,
                .aarch64,
                .riscv64,
                .thumb,
                .x86_64,
                => init("ld.so.1"), // Fuchsia is unusual in that `DT_INTERP` is just a basename.
                else => none,
            },

            .managarm => switch (arch) {
                .aarch64 => init("/lib/aarch64-managarm-mlibc-ld.so"),
                .riscv64 => init("/lib/riscv64-managarm-mlibc-ld.so"),
                .x86_64 => init("/lib/x86_64-managarm-mlibc-ld.so"),
                else => none,
            },

            .haiku => switch (arch) {
                .arm,
                .aarch64,
                .riscv64,
                .x86_64,
                => init("/system/runtime_loader"),
                else => none,
            },

            .hurd => switch (arch) {
                .aarch64,
                => if (abi == .gnu) initFmt("/lib/ld-{s}.so.1", .{@tagName(arch)}) else none,

                .aarch64be,
                => if (abi == .gnu) init("/lib/ld-aarch64_be.so.1") else none,

                .riscv64,
                => if (abi == .gnu) init("/lib/ld-riscv64-lp64.so.1") else none,

                .x86_64 => initFmt("/lib/ld-{s}.so.1", .{switch (abi) {
                    .gnu => "x86-64",
                    .gnux32 => "x32",
                    else => return none,
                }}),

                else => none,
            },

            .illumos => if (arch == .x86_64) init("/lib/64/ld.so.1") else none,

            .linux => if (abi.isAndroid())
                switch (arch) {
                    .aarch64,
                    .riscv64,
                    .x86,
                    .x86_64,
                    => if (abi == .android) init("/system/bin/linker64") else none,

                    else => none,
                }
            else if (abi.isOpenHarmony())
                switch (arch) {
                    .aarch64,
                    .x86_64,
                    => if (abi == .ohos) initFmt("/lib/ld-musl-{s}.so.1", .{@tagName(arch)}) else none,

                    .arm => if (abi == .ohossf) init("/lib/ld-musl-arm.so.1") else none,

                    else => none,
                }
            else if (abi.isMusl())
                switch (arch) {
                    .aarch64be,
                    => if (abi == .musl) init("/lib/ld-musl-aarch64_be.so.1") else none,

                    .arm,
                    .armeb,
                    .thumb,
                    .thumbeb,
                    => initFmt("/lib/ld-musl-arm{s}{s}.so.1", .{
                        if (arch == .armeb or arch == .thumbeb) "eb" else "",
                        switch (abi) {
                            .musl => "hf",
                            .muslsf => "",
                            else => return none,
                        },
                    }),

                    .loongarch32,
                    .loongarch64,
                    => initFmt("/lib/ld-musl-{s}{s}.so.1", .{
                        @tagName(arch),
                        switch (abi) {
                            .musl => "",
                            .muslf32 => "-sp",
                            .muslsf => "-sf",
                            else => return none,
                        },
                    }),

                    .aarch64,
                    .hexagon,
                    .kvx,
                    .microblaze,
                    .microblazeel,
                    .or1k,
                    .powerpc64,
                    .powerpc64le,
                    .s390x,
                    => if (abi == .musl) initFmt("/lib/ld-musl-{s}.so.1", .{@tagName(arch)}) else none,

                    .m68k => initFmt("/lib/ld-musl-m68k{s}.so.1", .{
                        switch (abi) {
                            .musl => "",
                            .muslsf => "-sf",
                            else => return none,
                        },
                    }),

                    .mips,
                    .mipsel,
                    .mipsf32,
                    .mipsf32el,
                    .mipsf64,
                    .mipsf64el,
                    .mipsf64n8,
                    .mipsf64n8el,
                    .mipsn8,
                    .mipsn8el,
                    .mipsr6,
                    .mipsr6el,
                    => initFmt("/lib/ld-musl-mips{s}{s}{s}.so.1", .{
                        if (arch.isMipsR6()) "r6" else "",
                        if (arch.endian() == .little) "el" else "",
                        switch (abi) {
                            .musl => "",
                            .muslsf => "-sf",
                            else => return none,
                        },
                    }),

                    .mips64,
                    .mips64el,
                    .mips64n8,
                    .mips64n8el,
                    .mips64r6,
                    .mips64r6el,
                    => initFmt("/lib/ld-musl-mips{s}{s}{s}{s}.so.1", .{
                        switch (abi) {
                            .musl, .muslsf => "64",
                            .musln32, .musln32sf => "n32",
                            else => return none,
                        },
                        if (arch.isMipsR6()) "r6" else "",
                        if (arch.endian() == .little) "el" else "",
                        if (abi.float() == .soft) "-sf" else "",
                    }),

                    .powerpc => initFmt("/lib/ld-musl-powerpc{s}.so.1", .{switch (abi) {
                        .musl => "",
                        .muslsf => "-sf",
                        else => return none,
                    }}),

                    .sh,
                    .sheb,
                    => initFmt("/lib/ld-musl-{t}{s}.so.1", .{
                        arch,
                        switch (abi) {
                            .musl => "",
                            .muslsf => "-nofpu",
                            else => return none,
                        },
                    }),

                    .riscv32,
                    .riscv64,
                    => initFmt("/lib/ld-musl-{s}{s}.so.1", .{
                        @tagName(arch),
                        switch (abi) {
                            .musl => "",
                            .muslf32 => "-sp",
                            .muslsf => "-sf",
                            else => return none,
                        },
                    }),

                    .x86 => if (abi == .musl) init("/lib/ld-musl-i386.so.1") else none,

                    .x86_64 => initFmt("/lib/ld-musl-{s}.so.1", .{switch (abi) {
                        .musl => "x86_64",
                        .muslx32 => "x32",
                        else => return none,
                    }}),

                    else => none,
                }
            else if (abi.isGnu())
                switch (arch) {
                    .aarch64be,
                    => if (abi == .gnu) init("/lib/ld-linux-aarch64_be.so.1") else none,

                    .arc,
                    .arceb,
                    => if (abi == .gnu) initFmt("/lib/ld-linux-{t}.so.2", .{arch}) else none,

                    .arm,
                    .armeb,
                    => initFmt("/lib/ld-linux{s}.so.3", .{switch (abi) {
                        .gnu => "-armhf",
                        .gnusf => "",
                        else => return none,
                    }}),

                    .aarch64,
                    .or1k,
                    => if (abi == .gnu) initFmt("/lib/ld-linux-{s}.so.1", .{@tagName(arch)}) else none,

                    .csky => initFmt("/lib/ld-linux-cskyv2{s}.so.1", .{switch (abi) {
                        .gnu => "-hf",
                        .gnusf => "",
                        else => return none,
                    }}),

                    .loongarch32,
                    .loongarch64,
                    => initFmt("/lib{s}/ld-linux-{s}{s}.so.1", .{
                        switch (arch) {
                            .loongarch32 => "32",
                            .loongarch64 => "64",
                            else => unreachable,
                        },
                        switch (arch) {
                            .loongarch32 => "loongarch-ilp32",
                            .loongarch64 => "loongarch-lp64",
                            else => unreachable,
                        },
                        switch (abi) {
                            .gnu => "d",
                            .gnuf32 => "f",
                            .gnusf => "s",
                            else => return none,
                        },
                    }),

                    .m68k,
                    .microblaze,
                    .microblazeel,
                    .xtensa,
                    .xtensaeb,
                    => if (abi == .gnu) init("/lib/ld.so.1") else none,

                    .mips,
                    .mipsel,
                    .mipsf32,
                    .mipsf32el,
                    .mipsf64,
                    .mipsf64el,
                    .mipsf64n8,
                    .mipsf64n8el,
                    .mipsn8,
                    .mipsn8el,
                    .mipsr6,
                    .mipsr6el,
                    => switch (abi) {
                        .gnu,
                        .gnusf,
                        => initFmt("/lib/ld{s}.so.1", .{if (arch.isMipsN8()) "-linux-mipsn8" else ""}),
                        else => none,
                    },

                    .mips64,
                    .mips64el,
                    .mips64n8,
                    .mips64n8el,
                    .mips64r6,
                    .mips64r6el,
                    => initFmt("/lib{s}/ld{s}.so.1", .{
                        switch (abi) {
                            .gnu, .gnusf => "64",
                            .gnun32, .gnun32sf => "32",
                            else => return none,
                        },
                        if (arch.isMipsN8()) "-linux-mipsn8" else "",
                    }),

                    .hppa,
                    .powerpc,
                    => switch (abi) {
                        .gnu,
                        .gnusf,
                        => init("/lib/ld.so.1"),
                        else => none,
                    },

                    .powerpc64 => if (abi == .gnu) init("/lib64/ld64.so.1") else none,
                    .powerpc64le => if (abi == .gnu) init("/lib64/ld64.so.2") else none,

                    .riscv32,
                    .riscv64,
                    => initFmt("/lib/ld-linux-{s}{s}.so.1", .{
                        switch (arch) {
                            .riscv32 => "riscv32-ilp32",
                            .riscv64 => "riscv64-lp64",
                            else => unreachable,
                        },
                        switch (abi) {
                            .gnu => "d",
                            .gnuf32 => "f",
                            .gnusf => "",
                            else => return none,
                        },
                    }),

                    .s390x => if (abi == .gnu) init("/lib/ld64.so.1") else none,

                    .sh,
                    .sheb,
                    => switch (abi) {
                        .gnu,
                        .gnusf,
                        => init("/lib/ld-linux.so.2"),
                        else => none,
                    },

                    .alpha,
                    .sparc,
                    .x86,
                    => if (abi == .gnu) init("/lib/ld-linux.so.2") else none,

                    .sparc64 => if (abi == .gnu) init("/lib64/ld-linux.so.2") else none,

                    .x86_64 => switch (abi) {
                        .gnu => init("/lib64/ld-linux-x86-64.so.2"),
                        .gnux32 => init("/libx32/ld-linux-x32.so.2"),
                        else => none,
                    },

                    else => none,
                }
            else
                none, // Not a known Linux libc.

            .serenity => switch (arch) {
                .aarch64,
                .riscv64,
                .x86_64,
                => init("/usr/lib/Loader.so"),
                else => none,
            },

            .dragonfly => if (arch == .x86_64) init("/libexec/ld-elf.so.2") else none,

            .freebsd => switch (arch) {
                .arm,
                .aarch64,
                .powerpc64,
                .powerpc64le,
                .riscv64,
                .x86_64,
                => init("/libexec/ld-elf.so.1"),
                else => none,
            },

            .netbsd => switch (arch) {
                .alpha,
                .arm,
                .armeb,
                .aarch64,
                .aarch64be,
                .hppa,
                .m68k,
                .mips,
                .mipsel,
                .mipsf32,
                .mipsf32el,
                .mips64,
                .mips64el,
                .powerpc,
                .riscv32,
                .riscv64,
                .sh,
                .sheb,
                .sparc,
                .sparc64,
                .x86,
                .x86_64,
                => init("/libexec/ld.elf_so"),
                else => none,
            },

            .openbsd => switch (arch) {
                .alpha,
                .arm,
                .aarch64,
                .hppa,
                .m88k,
                .mips64,
                .powerpc,
                .powerpc64,
                .riscv64,
                .sh,
                .sparc64,
                .x86,
                .x86_64,
                => init("/usr/libexec/ld.so"),
                else => none,
            },

            .driverkit,
            .ios,
            .maccatalyst,
            .macos,
            .tvos,
            .visionos,
            .watchos,
            => switch (arch) {
                .aarch64,
                .x86_64,
                => init("/usr/lib/dyld"),
                else => none,
            },

            .ps4,
            .ps5,
            => if (arch == .x86_64) init("/libexec/ld-elf.so.1") else none,

            .freestanding,
            .other,

            .plan9,
            .rtems,

            .uefi,
            .windows,

            .@"3ds",
            .wiiu,
            .@"switch",
            .gba,

            .psx,
            .ps3,
            .psp,
            .vita,

            .emscripten,
            .wasi,

            .amdhsa,
            .cuda,
            .nvcl,
            .opencl,
            .opengl,
            .vulkan,

            .tios,
            .ashetos,
            => none,
        } catch unreachable;
    }
};

pub fn standardDynamicLinkerPath(target: *const Target) DynamicLinker {
    return DynamicLinker.standard(target.cpu.arch, target.os.tag, target.abi);
}

/// Deprecated; to be removed in 0.19.0. Use `ptrBitWidth_arch_abi`.
pub fn ptrBitWidth_cpu_abi(cpu: Cpu, abi: Abi) u16 {
    return ptrBitWidth_arch_abi(cpu.arch, abi);
}

pub fn ptrBitWidth_arch_abi(cpu_arch: Cpu.Arch, abi: Abi) u16 {
    if (abi.isIlp32()) return 32;

    return switch (cpu_arch) {
        .avr,
        .msp430,
        .spork8,
        .x86_16,
        .z80,
        => 16,

        .ez80,
        => 24,

        .arc,
        .arceb,
        .arm,
        .armeb,
        .csky,
        .hexagon,
        .hppa,
        .lanai,
        .loongarch32,
        .m68k,
        .m88k,
        .microblaze,
        .microblazeel,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .nvptx,
        .or1k,
        .powerpc,
        .powerpcle,
        .propeller,
        .riscv32,
        .riscv32be,
        .sh,
        .sheb,
        .sparc,
        .spirv32,
        .thumb,
        .thumbeb,
        .wasm32,
        .x86,
        .x86c16,
        .xcore,
        .xtensa,
        .xtensaeb,
        => 32,

        .aarch64,
        .aarch64be,
        .alpha,
        .amdgcn,
        .bpfeb,
        .bpfel,
        .hppa64,
        .kvx,
        .loongarch64,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .nvptx64,
        .powerpc64,
        .powerpc64le,
        .riscv64,
        .riscv64be,
        .s390x,
        .sparc64,
        .spirv64,
        .ve,
        .wasm64,
        .x86_64,
        => 64,
    };
}

pub fn ptrBitWidth(target: *const Target) u16 {
    return ptrBitWidth_arch_abi(target.cpu.arch, target.abi);
}

pub fn stackAlignment(target: *const Target) u16 {
    // Overrides for when the stack alignment is not equal to the pointer width.
    switch (target.cpu.arch) {
        .avr,
        .ez80,
        .z80,
        => return 1,

        .m68k => if (target.os.tag != .netbsd) return 2,

        .amdgcn => return 4,

        .arm,
        .armeb,
        .hexagon,
        .hppa,
        .lanai,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .sparc,
        .thumb,
        .thumbeb,
        => return 8,

        .aarch64,
        .aarch64be,
        .alpha,
        .bpfeb,
        .bpfel,
        .hppa64,
        .loongarch32,
        .loongarch64,
        .m88k,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .powerpc,
        .powerpcle,
        .powerpc64,
        .powerpc64le,
        .sparc64,
        .ve,
        .wasm32,
        .wasm64,
        .x86_64,
        .xtensa,
        .xtensaeb,
        => return 16,

        .riscv32,
        .riscv32be,
        .riscv64,
        .riscv64be,
        => if (!target.cpu.has(.riscv, .e)) return 16,

        .x86 => switch (target.os.tag) {
            .linux => return 16,
            else => {},
        },

        .kvx => return 32,

        .spork8 => return 256,

        else => {},
    }

    return @divExact(target.ptrBitWidth(), 8);
}

pub const StackGrowth = enum {
    down,
    up,
};

pub fn stackGrowth(target: *const Target) StackGrowth {
    // Strictly speaking, most architectures don't inherently define the stack growth direction; you
    // could quite easily argue that it is in fact a property of the ABI. However, that's just not
    // really how it plays out in the real world. And besides, we have no mechanism for indicating
    // a different stack growth ABI, nor a compelling use case for creating such a mechanism.
    return switch (target.cpu.arch) {
        .hppa,
        .hppa64,
        .spork8,
        => .up,
        else => .down,
    };
}

/// Default signedness of `char` for the native C compiler for this target
/// Note that char signedness is implementation-defined and many compilers provide
/// an option to override the default signedness e.g. GCC's -funsigned-char / -fsigned-char
/// Returns `null` if no C ABI is defined for this target.
pub fn cCharSignedness(target: *const Target) ?std.builtin.Signedness {
    return switch (target.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => .signed,
        .windows, .uefi => .signed,
        .ps3, .vita => .signed,
        .opengl => null,
        else => switch (target.cpu.arch) {
            .aarch64,
            .aarch64be,
            .arm,
            .armeb,
            .arc,
            .arceb,
            .csky,
            .hexagon,
            .msp430,
            .powerpc,
            .powerpcle,
            .powerpc64,
            .powerpc64le,
            .propeller,
            .s390x,
            .riscv32,
            .riscv32be,
            .riscv64,
            .riscv64be,
            .thumb,
            .thumbeb,
            .xcore,
            .xtensa,
            .xtensaeb,
            => .unsigned,
            else => .signed,
        },
    };
}

pub const CType = enum {
    char,
    short,
    ushort,
    int,
    uint,
    long,
    ulong,
    longlong,
    ulonglong,
    float,
    double,
    longdouble,
};

/// Returns `null` if no C ABI for `c_type` is defined for this target.
pub fn cTypeByteSize(t: *const Target, c_type: CType) ?u16 {
    return switch (c_type) {
        .char,
        .short,
        .ushort,
        .int,
        .uint,
        .long,
        .ulong,
        .longlong,
        .ulonglong,
        .float,
        .double,
        => @divExact(cTypeBitSize(t, c_type) orelse return null, 8),

        .longdouble => switch (cTypeBitSize(t, c_type) orelse return null) {
            32 => 4,
            64 => 8,
            80 => @intCast(std.mem.alignForward(usize, 10, cTypeAlignment(t, c_type).?)),
            128 => 16,
            else => unreachable,
        },
    };
}

/// Returns `null` if no C ABI for `c_type` is defined for this target.
pub fn cTypeBitSize(target: *const Target, c_type: CType) ?u16 {
    return switch (target.os.tag) {
        .freestanding,
        .other,
        .ashetos,
        .tios,
        => switch (target.cpu.arch) {
            .msp430,
            .x86_16,
            => switch (c_type) {
                .char => 8,
                .short, .ushort, .int, .uint => 16,
                .float, .long, .ulong => 32,
                .longlong, .ulonglong, .double, .longdouble => 64,
            },
            .avr => switch (c_type) {
                .char => 8,
                .short, .ushort, .int, .uint => 16,
                .long, .ulong, .float, .double, .longdouble => 32,
                .longlong, .ulonglong => 64,
            },
            // https://github.com/benanderman/spork-8/blob/main/Programming.md
            .spork8 => switch (c_type) {
                .char => 8,
                .short, .ushort, .int, .uint => 16,
                .long, .ulong, .float => 32,
                .double, .longdouble, .longlong, .ulonglong => 64,
            },
            .z80 => switch (c_type) {
                .char => 8,
                .short, .ushort, .int, .uint => 16,
                .long, .ulong, .float, .double => 32,
                .longlong, .ulonglong, .longdouble => 64,
            },
            .ez80 => switch (c_type) {
                .char => 8,
                .short, .ushort => 16,
                .int, .uint => 24,
                .long, .ulong, .float, .double => 32,
                .longlong, .ulonglong, .longdouble => 64,
            },
            else => switch (c_type) {
                .char => 8,
                .short, .ushort => 16,
                .int, .uint, .float => 32,
                .long, .ulong => target.ptrBitWidth(),
                .longlong, .ulonglong, .double => 64,
                .longdouble => switch (target.cpu.arch) {
                    else => 64,

                    .x86,
                    .x86c16,
                    .x86_64,
                    => if (target.cpu.has(.x86, .@"387")) 80 else null,

                    .alpha,
                    .riscv32,
                    .riscv32be,
                    .riscv64,
                    .riscv64be,
                    .aarch64,
                    .aarch64be,
                    .mips64,
                    .mips64el,
                    .mips64n8,
                    .mips64n8el,
                    .mips64r6,
                    .mips64r6el,
                    .powerpc,
                    .powerpcle,
                    .powerpc64,
                    .powerpc64le,
                    .s390x,
                    .sparc,
                    .sparc64,
                    .wasm32,
                    .wasm64,
                    .loongarch32,
                    .loongarch64,
                    .ve,
                    => 128,
                },
            },
        },

        .fuchsia,
        .managarm,

        .haiku,
        .hurd,
        .illumos,
        .linux,
        .plan9,
        .rtems,
        .serenity,

        .freebsd,
        .dragonfly,
        .netbsd,
        .openbsd,

        .wasi,
        .emscripten,
        => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .float => 32,
            .long, .ulong => switch (target.os.tag) {
                .plan9 => 32, // This is certainly A Choice.
                else => target.ptrBitWidth(),
            },
            .longlong, .ulonglong, .double => 64,
            .longdouble => switch (target.cpu.arch) {
                .x86,
                .x86c16,
                => if (target.cpu.has(.x86, .@"387")) 80 else null,

                .x86_64,
                => switch (target.abi) {
                    .android, .ohos => 128,
                    else => if (target.cpu.has(.x86, .@"387")) 80 else null,
                },

                .powerpc,
                .powerpcle,
                => switch (target.abi) {
                    .musl, .muslsf => 64,
                    else => switch (target.os.tag) {
                        .netbsd,
                        .openbsd,
                        => 64,
                        else => 128,
                    },
                },

                .powerpc64,
                .powerpc64le,
                => switch (target.abi) {
                    .musl => 64,
                    else => switch (target.os.tag) {
                        .freebsd,
                        .openbsd,
                        => 64,
                        else => 128,
                    },
                },

                .alpha => switch (target.os.tag) {
                    .netbsd,
                    .openbsd,
                    => 64,
                    else => 128,
                },

                .aarch64,
                .aarch64be,
                .loongarch32,
                .loongarch64,
                .mips64,
                .mips64el,
                .mips64n8,
                .mips64n8el,
                .mips64r6,
                .mips64r6el,
                .riscv32,
                .riscv32be,
                .riscv64,
                .riscv64be,
                .s390x,
                .sparc,
                .sparc64,
                .ve,
                .wasm32,
                .wasm64,
                => 128,

                else => 64,
            },
        },

        .windows, .uefi => switch (target.cpu.arch) {
            .x86 => switch (c_type) {
                .char => 8,
                .short, .ushort => 16,
                .int, .uint, .float => 32,
                .long, .ulong => 32,
                .longlong, .ulonglong, .double => 64,
                .longdouble => switch (target.abi) {
                    .gnu => if (target.cpu.has(.x86, .@"387")) 80 else null,
                    else => 64,
                },
            },
            .x86_64 => switch (c_type) {
                .char => 8,
                .short, .ushort => 16,
                .int, .uint, .float => 32,
                .long, .ulong => 32,
                .longlong, .ulonglong, .double => 64,
                .longdouble => switch (target.abi) {
                    .gnu => if (target.cpu.has(.x86, .@"387")) 80 else null,
                    else => 64,
                },
            },
            else => switch (c_type) {
                .char => 8,
                .short, .ushort => 16,
                .int, .uint, .float => 32,
                .long, .ulong => 32,
                .longlong, .ulonglong, .double => 64,
                .longdouble => 64,
            },
        },

        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .visionos,
        .watchos,
        => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .float => 32,
            .long, .ulong => switch (target.cpu.arch) {
                .x86_64 => 64,
                else => 64,
            },
            .longlong, .ulonglong, .double => 64,
            .longdouble => switch (target.cpu.arch) {
                .x86_64 => if (target.cpu.has(.x86, .@"387")) 80 else null,
                else => 64,
            },
        },

        .cuda, .amdhsa, .nvcl, .opencl, .vulkan => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .float => 32,
            .long, .ulong => target.ptrBitWidth(),
            .longlong, .ulonglong, .double, .longdouble => 64,
        },

        .gba, .@"3ds", .wiiu => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .float, .long, .ulong => 32,
            .longlong, .ulonglong, .double, .longdouble => 64,
        },
        .@"switch" => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .float => 32,
            .long, .ulong => target.ptrBitWidth(),
            .longlong, .ulonglong, .double => 64,
            .longdouble => switch (target.cpu.arch) {
                .aarch64 => 128,
                else => 64,
            },
        },

        .psx, .ps3, .psp, .vita => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .long, .ulong, .float => 32,
            .longlong, .ulonglong, .double, .longdouble => 64,
        },
        .ps4, .ps5 => switch (c_type) {
            .char => 8,
            .short, .ushort => 16,
            .int, .uint, .float => 32,
            .long, .ulong, .longlong, .ulonglong, .double => 64,
            .longdouble => if (target.cpu.has(.x86, .@"387")) 80 else null,
        },

        .opengl => null,
    };
}

/// Returns `null` if no C ABI for `c_type` is defined for this target.
pub fn cTypeAlignment(target: *const Target, c_type: CType) ?u16 {
    // Overrides for unusual alignments
    switch (target.cpu.arch) {
        .avr,
        .ez80,
        .spork8,
        .z80,
        => return 1,
        .x86 => switch (target.os.tag) {
            .windows, .uefi => switch (c_type) {
                .longlong, .ulonglong, .double => return 8,
                .longdouble => switch (target.abi) {
                    .gnu => return 4,
                    else => return 8,
                },
                else => {},
            },
            else => {},
        },
        .m68k => switch (c_type) {
            .int, .uint, .long, .ulong => return 2,
            else => {},
        },
        .wasm32, .wasm64 => switch (target.os.tag) {
            .emscripten => switch (c_type) {
                .longdouble => return 8,
                else => {},
            },
            else => {},
        },
        else => {},
    }

    // Next-power-of-two-aligned, up to a maximum.
    return @min(
        std.math.ceilPowerOfTwoAssert(u16, ((cTypeBitSize(target, c_type) orelse return null) + 7) / 8),
        @as(u16, switch (target.cpu.arch) {
            .msp430,
            .x86_16,
            => 2,

            .arc,
            .arceb,
            .csky,
            .microblaze,
            .microblazeel,
            .or1k,
            .propeller,
            .sh,
            .sheb,
            .x86,
            .x86c16,
            .xcore,
            => 4,

            .amdgcn,
            .arm,
            .armeb,
            .bpfeb,
            .bpfel,
            .hexagon,
            .hppa,
            .lanai,
            .m68k,
            .m88k,
            .mips,
            .mipsel,
            .mipsf32,
            .mipsf32el,
            .mipsf64,
            .mipsf64el,
            .mipsf64n8,
            .mipsf64n8el,
            .mipsn8,
            .mipsn8el,
            .mipsr6,
            .mipsr6el,
            .nvptx,
            .nvptx64,
            .s390x,
            .sparc,
            .thumb,
            .thumbeb,
            .xtensa,
            .xtensaeb,
            => 8,

            .aarch64,
            .aarch64be,
            .alpha,
            .hppa64,
            .kvx,
            .loongarch32,
            .loongarch64,
            .mips64,
            .mips64el,
            .mips64n8,
            .mips64n8el,
            .mips64r6,
            .mips64r6el,
            .powerpc,
            .powerpcle,
            .powerpc64,
            .powerpc64le,
            .riscv32,
            .riscv32be,
            .riscv64,
            .riscv64be,
            .sparc64,
            .spirv32,
            .spirv64,
            .ve,
            .wasm32,
            .wasm64,
            .x86_64,
            => 16,

            .avr,
            .ez80,
            .spork8,
            .z80,
            => unreachable, // Handled above.
        }),
    );
}

pub fn cMaxIntAlignment(target: *const Target) u16 {
    return switch (target.cpu.arch) {
        .avr,
        .ez80,
        .spork8,
        .z80,
        => 1,

        .msp430,
        .x86_16,
        => 2,

        .arc,
        .arceb,
        .csky,
        .microblaze,
        .microblazeel,
        .or1k,
        .propeller,
        .sh,
        .sheb,
        .x86c16,
        .xcore,
        => 4,

        .x86 => switch (target.os.tag) {
            else => 4,
            .uefi, .windows => 8,
        },

        .arm,
        .armeb,
        .hexagon,
        .hppa,
        .lanai,
        .loongarch32,
        .m68k,
        .m88k,
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        .powerpc,
        .powerpcle,
        .riscv32,
        .riscv32be,
        .s390x,
        .sparc,
        .thumb,
        .thumbeb,
        .xtensa,
        .xtensaeb,
        => 8,

        .aarch64,
        .aarch64be,
        .alpha,
        .amdgcn,
        .bpfel,
        .bpfeb,
        .hppa64,
        .kvx,
        .loongarch64,
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        .nvptx,
        .nvptx64,
        .powerpc64,
        .powerpc64le,
        .riscv64,
        .riscv64be,
        .sparc64,
        .spirv32,
        .spirv64,
        .ve,
        .wasm32,
        .wasm64,
        .x86_64,
        => 16,
    };
}

pub fn cCallingConvention(target: *const Target) ?std.builtin.CallingConvention {
    return switch (target.cpu.arch) {
        .x86_64 => switch (target.os.tag) {
            .windows, .uefi => .{ .x86_64_win = .{} },
            else => if (target.abi.isX32())
                .{ .x86_64_x32 = .{} }
            else
                .{ .x86_64_sysv = .{} },
        },
        .x86 => switch (target.os.tag) {
            .windows, .uefi => if (target.abi == .gnu)
                .{ .x86_mingw = .{} }
            else
                .{ .x86_win = .{} },
            else => .{ .x86_sysv = .{} },
        },
        .x86c16 => .{ .x86_sysv = .{} },
        .x86_16 => .{ .x86_16_cdecl = .{} },
        .aarch64 => if (target.os.tag.isDarwin())
            .{ .aarch64_aapcs_darwin = .{} }
        else if (target.os.tag == .windows)
            .{ .aarch64_aapcs_win = .{} }
        else
            .{ .aarch64_aapcs = .{} },
        .aarch64be => .{ .aarch64_aapcs = .{} },
        .alpha => .{ .alpha_osf = .{} },
        .arm, .armeb, .thumb, .thumbeb => switch (target.abi.float()) {
            .soft => .{ .arm_aapcs = .{} },
            else => .{ .arm_aapcs_vfp = .{} },
        },
        .mips64,
        .mips64el,
        .mips64n8,
        .mips64n8el,
        .mips64r6,
        .mips64r6el,
        => if (target.abi.isN32())
            .{ .mips64_n32 = .{} }
        else
            .{ .mips64_n64 = .{} },
        .mips,
        .mipsel,
        .mipsf32,
        .mipsf32el,
        .mipsf64,
        .mipsf64el,
        .mipsf64n8,
        .mipsf64n8el,
        .mipsn8,
        .mipsn8el,
        .mipsr6,
        .mipsr6el,
        => .{ .mips_o32 = .{} },
        .riscv64, .riscv64be => .{ .riscv64_lp64 = .{} },
        .riscv32, .riscv32be => .{ .riscv32_ilp32 = .{} },
        .sparc64 => .{ .sparc64_sysv = .{} },
        .sparc => .{ .sparc_sysv = .{} },
        .powerpc64 => if (target.os.tag == .ps3 or target.abi == .gnu)
            .{ .powerpc64_elf = .{} }
        else
            .{ .powerpc64_elf_v2 = .{} },
        .powerpc64le => .{ .powerpc64_elf_v2 = .{} },
        .powerpc, .powerpcle => .{ .powerpc_sysv = .{} },
        .wasm32, .wasm64 => .{ .wasm_mvp = .{} },
        .arc, .arceb => .{ .arc_sysv = .{} },
        .avr => .avr_gnu,
        .bpfel, .bpfeb => .{ .bpf_std = .{} },
        .csky => .{ .csky_sysv = .{} },
        .hexagon => .{ .hexagon_sysv = .{} },
        .hppa => .{ .hppa_elf = .{} },
        .hppa64 => .{ .hppa64_elf = .{} },
        .kvx => if (target.abi == .ilp32)
            .{ .kvx_ilp32 = .{} }
        else
            .{ .kvx_lp64 = .{} },
        .lanai => .{ .lanai_sysv = .{} },
        .loongarch64 => .{ .loongarch64_lp64 = .{} },
        .loongarch32 => .{ .loongarch32_ilp32 = .{} },
        .m68k => if (target.os.tag == .netbsd)
            .{ .m68k_sysv = .{} }
        else
            .{ .m68k_gnu = .{} },
        .m88k => .{ .m88k_sysv = .{} },
        .microblaze, .microblazeel => .{ .microblaze_std = .{} },
        .msp430 => .{ .msp430_eabi = .{} },
        .or1k => .{ .or1k_sysv = .{} },
        .propeller => .{ .propeller_sysv = .{} },
        .s390x => .{ .s390x_sysv = .{} },
        .sh, .sheb => .{ .sh_gnu = .{} },
        .ve => .{ .ve_sysv = .{} },
        .xcore => .{ .xcore_xs1 = .{} },
        .xtensa, .xtensaeb => if (target.abi == .call0)
            .{ .xtensa_call0 = .{} }
        else
            .{ .xtensa_windowed = .{} },
        .amdgcn => .{ .amdgcn_device = .{} },
        .nvptx, .nvptx64 => .nvptx_device,
        .spirv32, .spirv64 => .spirv_device,
        .spork8 => .spork8,
        .z80 => .z80_cet,
        .ez80 => .ez80_cet,
    };
}

const Target = @This();
const std = @import("std.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

test {
    // Reference Cpu.Arch decls but skip decls that are currently compile errors.
    // Can be replaced with refAllDecls after 0.18.0 is released.
    const removed_arch_decls = std.StaticStringMap(enum {
        isAARCH64,
        isBSD,
        isLoongArch,
        isMIPS,
        isMIPS32,
        isMIPS64,
        isPowerPC,
        isPowerPC32,
        isPowerPC64,
        isRISCV,
        isSPARC,
        isSpirV,
    }).initEnum();
    inline for (comptime std.meta.declarations(Cpu.Arch)) |decl_name| {
        if (comptime removed_arch_decls.has(decl_name)) continue;
        _ = &@field(Cpu.Arch, decl_name);
    }
}
