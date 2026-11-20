pub const supports_skip_non_native = true;

pub fn build(b: *std.Build) !void {
    const skip_non_native = b.option(bool, "skip_non_native", "Skip non-native targets") orelse false;

    const target = b.resolveTargetQuery(try .parse(.{
        .arch_os_abi = "x86_64-linux",
    }));

    if (skip_non_native and !std.zig.target.isNative(&target.query, &target.result, &b.graph.host.result)) return;

    const mod = b.createModule(.{
        // Setting the entry point doesn't work properly on all targets right now. Since we're
        // really just trying to make sure that the compiler *frontend* respects `-fentry` and
        // includes it in the cache manifest, just test for a target where it works.
        .target = target,
        .optimize = .fast, // non-debug build for reproducible output
        .root_source_file = b.path("main.zig"),
    });

    const exe_foo = b.addExecutable(.{
        .name = "the_exe", // same name for reproducible output
        .root_module = mod,
    });
    exe_foo.entry = .{ .symbol_name = "foo" };
    const exe_bar = b.addExecutable(.{
        .name = "the_exe", // same name for reproducible output
        .root_module = mod,
    });
    exe_bar.entry = .{ .symbol_name = "bar" };

    // Despite the output binary being reproducible, the `entry` differed, so the emitted binaries
    // should be different. But the two compilations are otherwise identical, so if `entry` isn't
    // being respected properly, we will see identical binaries.

    const check_differ_exe = b.addExecutable(.{
        .name = "check_differ",
        .root_module = b.createModule(.{
            .target = b.graph.host,
            .optimize = .debug,
            .root_source_file = b.path("check_differ.zig"),
        }),
    });

    const diff_cmd = b.addRunArtifact(check_differ_exe);
    diff_cmd.addFileArg2(exe_foo.getEmittedBin(), .{});
    diff_cmd.addFileArg2(exe_bar.getEmittedBin(), .{});
    diff_cmd.expectExitCode(0);

    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);
    test_step.dependOn(&diff_cmd.step);
}
const std = @import("std");
