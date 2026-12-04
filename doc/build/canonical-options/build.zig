const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Even though we don't directly depend on zlib, we can set the canonical
    // options for our dependencies.
    _ = b.dependencyCanonical("zlib", .{
        .target = target,
        .optimize = .fast,
    });

    const nasm_dep = b.dependency("nasm", .{
        .target = target,
        .optimize = .fast,
    });
    const binutils_dep = b.dependency("binutils", .{
        .target = target,
        .optimize = optimize,
    });

    // Not shown here: doing something with these dependencies
    _ = nasm_dep;
    _ = binutils_dep;
}

// build=succeed
// additional_option=--summary
// additional_option=all
