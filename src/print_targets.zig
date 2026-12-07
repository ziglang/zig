const std = @import("std");
const Io = std.Io;
const fs = std.fs;
const mem = std.mem;
const meta = std.meta;
const fatal = std.process.fatal;
const Allocator = std.mem.Allocator;
const Target = std.Target;
const assert = std.debug.assert;

const freebsd = @import("libs/freebsd.zig");
const glibc = @import("libs/glibc.zig");
const netbsd = @import("libs/netbsd.zig");
const openbsd = @import("libs/openbsd.zig");

const target = @import("target.zig");

pub fn cmdTargets(
    allocator: Allocator,
    io: Io,
    directories: *const std.zig.Directories,
    args: []const []const u8,
    out: *std.Io.Writer,
    native_target: *const Target,
) !void {
    _ = args;

    var serializer: std.zon.Serializer = .{ .writer = out };

    {
        var root_obj = try serializer.beginStruct(.{});

        try root_obj.field("arch", @typeInfo(Target.Cpu.Arch).@"enum".field_names, .{});
        try root_obj.field("os", @typeInfo(Target.Os.Tag).@"enum".field_names, .{});
        try root_obj.field("abi", @typeInfo(Target.Abi).@"enum".field_names, .{});

        {
            var libc_obj = try root_obj.beginTupleField("libc", .{});
            for (std.zig.target.available_libcs) |libc| {
                const tmp = try allocator.print("{t}-{t}-{t}", .{ libc.arch, libc.os, libc.abi });
                defer allocator.free(tmp);
                try libc_obj.field(tmp, .{});
            }
            try libc_obj.end();
        }

        try addLibCVersions(glibc, "glibc", allocator, io, directories, &root_obj);
        try addLibCVersions(freebsd, "freebsd", allocator, io, directories, &root_obj);
        try addLibCVersions(netbsd, "netbsd", allocator, io, directories, &root_obj);
        try addLibCVersions(openbsd, "openbsd", allocator, io, directories, &root_obj);

        {
            var cpus_obj = try root_obj.beginStructField("cpus", .{});
            for (meta.tags(Target.Cpu.Arch)) |arch| {
                var arch_obj = try cpus_obj.beginStructField(@tagName(arch), .{});
                for (arch.allCpuModels()) |model| {
                    var features = try arch_obj.beginTupleField(model.name, .{});
                    for (arch.allFeaturesList(), 0..) |feature, i_usize| {
                        const index = @as(Target.Cpu.Feature.Set.Index, @intCast(i_usize));
                        if (model.features.isEnabled(index)) {
                            try features.field(feature.name, .{});
                        }
                    }
                    try features.end();
                }
                try arch_obj.end();
            }
            try cpus_obj.end();
        }

        {
            var cpu_features_obj = try root_obj.beginStructField("cpu_features", .{});
            for (meta.tags(Target.Cpu.Arch)) |arch| {
                var arch_features = try cpu_features_obj.beginTupleField(@tagName(arch), .{});
                for (arch.allFeaturesList()) |feature| {
                    try arch_features.field(feature.name, .{});
                }
                try arch_features.end();
            }
            try cpu_features_obj.end();
        }

        {
            var native_obj = try root_obj.beginStructField("native", .{});
            {
                const triple = try native_target.zigTriple(allocator);
                defer allocator.free(triple);
                try native_obj.field("triple", triple, .{});
            }
            {
                var cpu_obj = try native_obj.beginStructField("cpu", .{});
                try cpu_obj.field("arch", @tagName(native_target.cpu.arch), .{});

                try cpu_obj.field("name", native_target.cpu.model.name, .{});

                {
                    var features = try cpu_obj.beginTupleField("features", .{});
                    for (native_target.cpu.arch.allFeaturesList(), 0..) |feature, i_usize| {
                        const index = @as(Target.Cpu.Feature.Set.Index, @intCast(i_usize));
                        if (native_target.cpu.features.isEnabled(index)) {
                            try features.field(feature.name, .{});
                        }
                    }
                    try features.end();
                }
                try cpu_obj.end();
            }

            try native_obj.field("os", @tagName(native_target.os.tag), .{});
            try native_obj.field("abi", @tagName(native_target.abi), .{});
            try native_obj.end();
        }

        try root_obj.end();
    }

    try out.writeByte('\n');
}

fn addLibCVersions(
    comptime libc: type,
    comptime name: []const u8,
    allocator: Allocator,
    io: Io,
    directories: *const std.zig.Directories,
    root_obj: *std.zon.Serializer.Struct,
) !void {
    var versions_obj = try root_obj.beginTupleField(name, .{});

    const abilists_contents = directories.zig_lib.handle.readFileAlloc(
        io,
        libc.abilists_path,
        allocator,
        .limited(libc.abilists_max_size),
    ) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // Distro packagers may want to strip `lib/libc/` stuff.
        error.FileNotFound => return versions_obj.end(),
        else => fatal("unable to read " ++ libc.abilists_path ++ ": {t}", .{err}),
    };
    defer allocator.free(abilists_contents);

    const abi = try libc.loadMetaData(allocator, abilists_contents);
    defer abi.destroy(allocator);

    for (abi.all_versions) |ver| {
        const user_ver: std.SemanticVersion = if (libc == freebsd)
            .{ .major = ver.minor + 7, .minor = 0, .patch = 0 }
        else
            ver;
        const tmp = try allocator.print("{f}", .{user_ver});
        defer allocator.free(tmp);
        try versions_obj.field(tmp, .{});
    }
    try versions_obj.end();
}
