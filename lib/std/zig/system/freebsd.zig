const builtin = @import("builtin");
const std = @import("std");

const native_arch = builtin.target.cpu.arch;

fn hwModelName(buf: [:0]u8) ?[:0]const u8 {
    const mib: [2]c_int = [_]c_int{
        std.c.CTL.HW,
        std.c.HW.MODEL,
    };
    var len: usize = buf.len + 1;

    std.posix.sysctl(&mib, buf.ptr, &len, null, 0) catch |err| switch (err) {
        error.NameTooLong => unreachable,
        error.PermissionDenied => unreachable,
        error.SystemResources => unreachable,
        error.UnknownName => unreachable,
        error.Unexpected => return null,
    };

    return buf[0 .. len - 1 :0];
}

const aarch64 = struct {
    const cpu_models: []const struct {
        name: []const u8,
        id: u8,
        parts: []const struct {
            name: []const u8,
            id: u12,
        },
    } = &.{
        .{
            .name = "Ampere",
            .id = 0xc0,
            .parts = &.{
                .{ .name = "AmpereOne AC03", .id = 0xac3 },
                .{ .name = "AmpereOne AC04", .id = 0xac4 },
            },
        },
        .{
            .name = "Apple",
            .id = 0x61,
            .parts = &.{
                .{ .name = "M1 Icestorm", .id = 0x022 },
                .{ .name = "M1 Firestorm", .id = 0x023 },
                .{ .name = "M1 Pro Icestorm", .id = 0x024 },
                .{ .name = "M1 Pro Firestorm", .id = 0x025 },
                .{ .name = "M1 Max Icestorm", .id = 0x028 },
                .{ .name = "M1 Max Firestorm", .id = 0x029 },
                .{ .name = "M2 Blizzard", .id = 0x032 },
                .{ .name = "M2 Avalanche", .id = 0x033 },
                .{ .name = "M2 Pro Blizzard", .id = 0x034 },
                .{ .name = "M2 Pro Avalanche", .id = 0x035 },
                .{ .name = "M2 Max Blizzard", .id = 0x038 },
                .{ .name = "M2 Max Avalanche", .id = 0x039 },
            },
        },
        .{
            .name = "APM",
            .id = 0x50,
            .parts = &.{
                .{ .name = "eMAG 8180", .id = 0x000 },
            },
        },
        .{
            .name = "ARM",
            .id = 0x41,
            .parts = &.{
                .{ .name = "AEMv8", .id = 0xd0f },
                .{ .name = "Foundation-Model", .id = 0xd00 },
                .{ .name = "Cortex-A34", .id = 0xd02 },
                .{ .name = "Cortex-A35", .id = 0xd04 },
                .{ .name = "Cortex-A53", .id = 0xd03 },
                .{ .name = "Cortex-A55", .id = 0xd05 },
                .{ .name = "Cortex-A57", .id = 0xd07 },
                .{ .name = "Cortex-A65AE", .id = 0xd43 },
                .{ .name = "Cortex-A65", .id = 0xd06 },
                .{ .name = "Cortex-A72", .id = 0xd08 },
                .{ .name = "Cortex-A73", .id = 0xd09 },
                .{ .name = "Cortex-A75", .id = 0xd0a },
                .{ .name = "Cortex-A76AE", .id = 0xd0e },
                .{ .name = "Cortex-A76", .id = 0xd0b },
                .{ .name = "Cortex-A77", .id = 0xd0d },
                .{ .name = "Cortex-A78AE", .id = 0xd42 },
                .{ .name = "Cortex-A78C", .id = 0xd4b },
                .{ .name = "Cortex-A78", .id = 0xd41 },
                .{ .name = "Cortex-A510", .id = 0xd46 },
                .{ .name = "Cortex-A520", .id = 0xd80 },
                .{ .name = "Cortex-A710", .id = 0xd47 },
                .{ .name = "Cortex-A715", .id = 0xd4d },
                .{ .name = "Cortex-A720", .id = 0xd81 },
                .{ .name = "Cortex-A725", .id = 0xd87 },
                .{ .name = "Cortex-A925", .id = 0xd85 }, // typo in FreeBSD; should be Cortex-X925
                .{ .name = "Cortex-X1C", .id = 0xd4c },
                .{ .name = "Cortex-X1", .id = 0xd44 },
                .{ .name = "Cortex-X2", .id = 0xd48 },
                .{ .name = "Cortex-X3", .id = 0xd4e },
                .{ .name = "Cortex-X4", .id = 0xd82 },
                .{ .name = "C1-Nano", .id = 0xd8a },
                .{ .name = "C1-Pro", .id = 0xd8b },
                .{ .name = "C1-Premium", .id = 0xd90 },
                .{ .name = "C1-Ultra", .id = 0xd8c },
                .{ .name = "Neoverse-E1", .id = 0xd4a },
                .{ .name = "Neoverse-N1", .id = 0xd0c },
                .{ .name = "Neoverse-N2", .id = 0xd49 },
                .{ .name = "Neoverse-N3", .id = 0xd8e },
                .{ .name = "Neoverse-V1", .id = 0xd40 },
                .{ .name = "Neoverse-V2", .id = 0xd4f },
                .{ .name = "Neoverse-V3AE", .id = 0xd83 },
                .{ .name = "Neoverse-V3", .id = 0xd84 },
            },
        },
        .{
            .name = "Cavium",
            .id = 0x43,
            .parts = &.{
                .{ .name = "ThunderX2", .id = 0x0af },
                .{ .name = "ThunderX", .id = 0x0a1 },
            },
        },
        .{
            .name = "Microsoft",
            .id = 0x6d,
            .parts = &.{
                .{ .name = "Azure Cobalt 100", .id = 0xd49 },
            },
        },
        .{
            .name = "Qualcomm",
            .id = 0x51,
            .parts = &.{
                .{ .name = "Kryo 400 Gold", .id = 0x804 },
                .{ .name = "Kryo 400 Silver", .id = 0x805 },
            },
        },
    };

    /// Formats:
    ///
    /// * `<implementer> <part> r<variant>p<revision>`
    /// * `<implementer> Unknown CPU r<variant>p<revision> (midr: <midr>)`
    /// * `Unknown Implementer (midr: <midr>)`
    fn parseHwModel(hw_model: []const u8) ?std.zig.system.arm.CoreInfo {
        if (std.mem.endsWith(u8, hw_model, ")")) {
            const midr_start = (std.mem.find(u8, hw_model, "(midr: ") orelse return null) + "(midr: ".len;
            const midr = std.fmt.parseInt(u32, hw_model[midr_start .. hw_model.len - 1], 16) catch return null;

            return .{
                .implementer = @truncate(midr >> 24),
                .variant = @as(u4, @truncate(midr >> 20)),
                .part = @as(u12, @truncate(midr >> 4)),
            };
        }

        // Implementer names don't contain spaces, but part names can.
        const name_end = std.mem.findScalarLast(u8, hw_model, ' ') orelse return null;
        const name = hw_model[0..name_end];
        const impl_end = std.mem.findScalar(u8, name, ' ') orelse return null;

        const rev = hw_model[name_end + 1 ..];
        if (!std.mem.startsWith(u8, rev, "r")) return null;
        const p = std.mem.findScalar(u8, rev, 'p') orelse return null;
        const variant = std.fmt.parseInt(u4, rev[1..p], 10) catch return null;

        const impl = for (cpu_models) |impl| {
            if (std.mem.eql(u8, impl.name, name[0..impl_end])) break impl;
        } else return null;
        const part = for (impl.parts) |part| {
            if (std.mem.eql(u8, part.name, name[impl_end + 1 ..])) break part;
        } else return null;

        return .{
            .architecture = undefined, // unused for the lookup
            .implementer = impl.id,
            .variant = variant,
            .part = part.id,
        };
    }

    inline fn mrs(comptime feat_reg: []const u8) u64 {
        return asm ("mrs %[ret], " ++ feat_reg
            : [ret] "=r" (-> u64),
        );
    }

    fn detectCpuAndFeatures(arch: std.Target.Cpu.Arch) std.Target.Cpu {
        // Using `MIDR_EL1` makes model detection non-deterministic on big.LITTLE systems.
        const maybe_model: ?*const std.Target.Cpu.Model = blk: {
            var buf: [64:0]u8 = undefined;
            const name = hwModelName(&buf) orelse break :blk null;
            const core = parseHwModel(name) orelse break :blk null;

            // This remains the source of truth:
            break :blk std.zig.system.arm.cpu_models.isKnown(core, true);
        };

        const registers = [11]u64{
            aarch64.mrs("ID_AA64PFR0_EL1"),
            aarch64.mrs("ID_AA64PFR1_EL1"),
            aarch64.mrs("ID_AA64DFR0_EL1"),
            aarch64.mrs("ID_AA64DFR1_EL1"),
            aarch64.mrs("ID_AA64AFR0_EL1"),
            aarch64.mrs("ID_AA64AFR1_EL1"),
            aarch64.mrs("ID_AA64ISAR0_EL1"),
            aarch64.mrs("ID_AA64ISAR1_EL1"),
            aarch64.mrs("ID_AA64MMFR0_EL1"),
            aarch64.mrs("ID_AA64MMFR1_EL1"),
            aarch64.mrs("ID_AA64MMFR2_EL1"),
        };

        return std.zig.system.arm.aarch64.detectFeatures(
            arch,
            maybe_model orelse std.Target.Cpu.Model.generic(arch).?,
            registers,
        );
    }
};

const arm = struct {
    const models = .{
        .{ "ARM ARM1176", &std.Target.arm.cpu.arm1176jzf_s },
        .{ "ARM Cortex-A12", &std.Target.arm.cpu.cortex_a12 },
        .{ "ARM Cortex-A15", &std.Target.arm.cpu.cortex_a15 },
        .{ "ARM Cortex-A17", &std.Target.arm.cpu.cortex_a17 },
        .{ "ARM Cortex-A53", &std.Target.arm.cpu.cortex_a53 },
        .{ "ARM Cortex-A57", &std.Target.arm.cpu.cortex_a57 },
        .{ "ARM Cortex-A5", &std.Target.arm.cpu.cortex_a5 },
        .{ "ARM Cortex-A72", &std.Target.arm.cpu.cortex_a72 },
        .{ "ARM Cortex-A73", &std.Target.arm.cpu.cortex_a73 },
        .{ "ARM Cortex-A7", &std.Target.arm.cpu.cortex_a7 },
        .{ "ARM Cortex-A8", &std.Target.arm.cpu.cortex_a8 },
        .{ "ARM Cortex-A9", &std.Target.arm.cpu.cortex_a9 },
        .{ "Qualcomm Krait 300", &std.Target.arm.cpu.krait },
    };

    fn detectCpu(arch: std.Target.Cpu.Arch) ?std.Target.Cpu {
        var buf: [64:0]u8 = undefined;
        const name = hwModelName(&buf) orelse return null;

        inline for (models) |pair| {
            if (std.mem.startsWith(u8, name, pair[0])) return pair[1].toCpu(arch);
        }

        return null;
    }
};

const powerpc = struct {
    const models = .{
        .{ "Freescale e500v1 core", &std.Target.powerpc.cpu.e500 },
        .{ "Freescale e500v2 core", &std.Target.powerpc.cpu.e500 },
        .{ "Freescale e500mc core", &std.Target.powerpc.cpu.e500mc },
        .{ "Freescale e5500 core", &std.Target.powerpc.cpu.e5500 },
        .{ "Freescale e6500 core", &std.Target.powerpc.cpu.e6500 },
        .{ "IBM Cell Broadband Engine", &std.Target.powerpc.cpu.cell },
        .{ "IBM PowerPC 750FX", &std.Target.powerpc.cpu.@"750" },
        .{ "IBM PowerPC 970", &std.Target.powerpc.cpu.@"970" },
        .{ "IBM PowerPC 970FX", &std.Target.powerpc.cpu.@"970" },
        .{ "IBM PowerPC 970GX", &std.Target.powerpc.cpu.@"970" },
        .{ "IBM PowerPC 970MP", &std.Target.powerpc.cpu.@"970" },
        .{ "IBM POWER4", &std.Target.powerpc.cpu.pwr4 },
        .{ "IBM POWER4+", &std.Target.powerpc.cpu.pwr4 },
        .{ "IBM POWER5", &std.Target.powerpc.cpu.pwr5 },
        .{ "IBM POWER5+", &std.Target.powerpc.cpu.pwr5x },
        .{ "IBM POWER6", &std.Target.powerpc.cpu.pwr6 },
        .{ "IBM POWER7", &std.Target.powerpc.cpu.pwr7 },
        .{ "IBM POWER7+", &std.Target.powerpc.cpu.pwr7 },
        .{ "IBM POWER8E", &std.Target.powerpc.cpu.pwr8 },
        .{ "IBM POWER8NVL", &std.Target.powerpc.cpu.pwr8 },
        .{ "IBM POWER8", &std.Target.powerpc.cpu.pwr8 },
        .{ "IBM POWER9", &std.Target.powerpc.cpu.pwr9 },
        .{ "IBM POWER10", &std.Target.powerpc.cpu.pwr10 },
        .{ "IBM POWER11", &std.Target.powerpc.cpu.pwr11 },
        .{ "Motorola PowerPC 601", &std.Target.powerpc.cpu.@"601" },
        .{ "Motorola PowerPC 602", &std.Target.powerpc.cpu.@"602" },
        .{ "Motorola PowerPC 603", &std.Target.powerpc.cpu.@"603" },
        .{ "Motorola PowerPC 603e", &std.Target.powerpc.cpu.@"603e" },
        .{ "Motorola PowerPC 603ev", &std.Target.powerpc.cpu.@"603ev" },
        .{ "Motorola PowerPC 604", &std.Target.powerpc.cpu.@"604" },
        .{ "Motorola PowerPC 604ev", &std.Target.powerpc.cpu.@"604e" },
        .{ "Motorola PowerPC 620", &std.Target.powerpc.cpu.@"620" },
        .{ "Motorola PowerPC 750", &std.Target.powerpc.cpu.@"750" },
        .{ "Motorola PowerPC 7400", &std.Target.powerpc.cpu.@"7400" },
        .{ "Motorola PowerPC 7410", &std.Target.powerpc.cpu.@"7400" },
        .{ "Motorola PowerPC 7450", &std.Target.powerpc.cpu.@"7450" },
        .{ "Motorola PowerPC 7455", &std.Target.powerpc.cpu.@"7450" },
        .{ "Motorola PowerPC 7457", &std.Target.powerpc.cpu.@"7450" },
        .{ "Motorola PowerPC 7457", &std.Target.powerpc.cpu.@"7450" },
        .{ "Motorola PowerPC 7447A", &std.Target.powerpc.cpu.@"7450" },
        .{ "Motorola PowerPC 7448", &std.Target.powerpc.cpu.@"7450" },
        .{ "Motorola PowerPC 8240", &std.Target.powerpc.cpu.@"603e" },
        .{ "Motorola PowerPC 8245", &std.Target.powerpc.cpu.@"603e" },
    };

    fn detectCpu(arch: std.Target.Cpu.Arch) ?std.Target.Cpu {
        var buf: [64:0]u8 = undefined;
        const name = hwModelName(&buf) orelse return null;

        inline for (models) |pair| {
            if (std.mem.eql(u8, name, pair[0])) return pair[1].toCpu(arch);
        }

        return null;
    }
};

pub fn detectCpuAndFeatures() ?std.Target.Cpu {
    return switch (native_arch) {
        .aarch64 => aarch64.detectCpuAndFeatures(native_arch),
        .arm => arm.detectCpu(native_arch),
        .powerpc64, .powerpc64le => powerpc.detectCpu(native_arch),
        else => null,
    };
}
