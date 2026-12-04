const std = @import("std");

pub fn build(b: *std.Build) void {
    const fail_step = b.addFail("you weren't supposed to evaluate this step");
    b.step("fail-me", "causes the build to fail").dependOn(&fail_step.step);
}

// build=fail
// additional_option=fail-me
