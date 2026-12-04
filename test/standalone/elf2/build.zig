pub const supports_skip_non_native = true;

pub fn build(b: *Build) void {
    const skip_non_native = b.option(bool, "skip_non_native", "Skip non-native targets") orelse false;

    const test_step = b.step("test", "Test the new ELF linker");
    b.setDefaultStep(test_step);

    if (b.graph.host.result.cpu.arch == .x86_64 and b.graph.host.result.os.tag == .linux) {
        addOne(b, test_step, b.graph.host, false, .static, false, false, false, "elf2-hello-native-selfhosted-static");
        addOne(b, test_step, b.graph.host, false, .static, false, false, true, "elf2-hello-native-selfhosted-static-strip");
        addOne(b, test_step, b.graph.host, false, .dynamic, false, false, false, "elf2-hello-native-selfhosted-dynamic");
        addOne(b, test_step, b.graph.host, false, .dynamic, false, false, true, "elf2-hello-native-selfhosted-dynamic-strip");
        addOne(b, test_step, b.graph.host, false, .static, true, false, false, "elf2-hello-native-selfhosted-static-pie");
        addOne(b, test_step, b.graph.host, false, .static, true, false, true, "elf2-hello-native-selfhosted-static-pie-strip");
        addOne(b, test_step, b.graph.host, false, .dynamic, true, false, false, "elf2-hello-native-selfhosted-dynamic-pie");
        addOne(b, test_step, b.graph.host, false, .dynamic, true, false, true, "elf2-hello-native-selfhosted-dynamic-pie-strip");
        addOne(b, test_step, b.graph.host, true, .static, false, false, false, "elf2-hello-native-llvm-static");
        addOne(b, test_step, b.graph.host, true, .static, false, false, true, "elf2-hello-native-llvm-static-strip");
        addOne(b, test_step, b.graph.host, true, .dynamic, false, false, false, "elf2-hello-native-llvm-dynamic");
        addOne(b, test_step, b.graph.host, true, .dynamic, false, false, true, "elf2-hello-native-llvm-dynamic-strip");
    }

    const x86_64_linux_target: Build.ResolvedTarget = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
    });

    if (skip_non_native and !std.zig.target.isNative(&x86_64_linux_target.query, &x86_64_linux_target.result, &b.graph.host.result)) return;

    addOne(b, test_step, x86_64_linux_target, false, .static, false, false, false, "elf2-hello-selfhosted-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, false, false, true, "elf2-hello-selfhosted-static-strip");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, false, false, "elf2-hello-selfhosted-static-pie");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, false, true, "elf2-hello-selfhosted-static-pie-strip");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, false, false, "elf2-hello-llvm-static");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, false, true, "elf2-hello-llvm-static-strip");
    addOne(b, test_step, x86_64_linux_target, false, .static, false, true, false, "elf2-hello-selfhosted-static-libc");
    addOne(b, test_step, x86_64_linux_target, false, .static, false, true, true, "elf2-hello-selfhosted-static-libc-strip");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, true, false, "elf2-hello-selfhosted-static-libc-pie");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, true, true, "elf2-hello-selfhosted-static-libc-pie-strip");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, true, false, "elf2-hello-llvm-static-libc");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, true, true, "elf2-hello-llvm-static-libc-strip");
}

fn addOne(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    use_llvm: bool,
    link_mode: std.lang.LinkMode,
    pie: bool,
    force_link_libc: bool,
    strip: bool,
    name: []const u8,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("hello.zig"),
        .target = target,
        .optimize = .debug,
        .link_libc = link_mode == .dynamic or force_link_libc,
        .strip = strip,
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = mod,
        .linkage = link_mode,
    });
    exe.use_new_linker = true;
    exe.use_llvm = use_llvm;
    if (pie) exe.pie = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("Hello, World!\n");
    run.skip_foreign_checks = true;

    test_step.dependOn(&run.step);
}

const std = @import("std");
const Build = std.Build;
