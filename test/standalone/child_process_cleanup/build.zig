const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);

    const optimize: std.builtin.Optimize = .debug;
    const target = b.graph.host;

    if (builtin.os.tag == .wasi) return;

    const child = b.addExecutable(.{
        .name = "child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("child.zig"),
            .optimize = optimize,
            .target = target,
        }),
    });

    const main = b.addExecutable(.{
        .name = "main",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .optimize = optimize,
            .target = target,
        }),
    });
    const run = b.addRunArtifact(main);
    run.addArtifactArg2(child, .{});
    run.expectExitCode(0);

    test_step.dependOn(&run.step);
}
