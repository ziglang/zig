const std = @import("std");

pub fn build(b: *std.Build) void {
    const translate_c = b.lazyImport(@This(), "translate_c") orelse {
        // Here we could try to detect if any more lazy dependencies are in
        // fact needed. Either way once we return from the function,
        // translate_c will be fetched, and configuration will re-run, and next
        // time lazyImport will return the build.zig of translate_c rather than
        // null.
        return;
    };

    translate_c.helpMeSetUpMyBuild(
        b,
        b.dependency("translate_c", .{}),
    );
}

// build=succeed
// additional_option=--summary
// additional_option=all
