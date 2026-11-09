const builtin = @import("builtin");
const std = @import("std");
const c = std.c;

test {
    _ = @import("c/ctype.zig");
    _ = @import("c/inttypes.zig");
    _ = @import("c/math.zig");
    _ = @import("c/pthread.zig");
    _ = @import("c/search.zig");
    _ = @import("c/stdlib.zig");
    _ = @import("c/string.zig");
    _ = @import("c/strings.zig");
    _ = @import("c/unistd.zig");
    _ = @import("c/wchar.zig");
}

/// Some UCRT APIs validate parameters and pass invalid values to the invalid
/// parameter handler, which by default terminates the process. This does not
/// happen with `.gnu` since MinGW-w64 sets the handler to a no-op.
pub const fatal_invalid_args = builtin.target.os.tag == .windows and builtin.target.abi == .msvc;

pub fn expectErrno(expected_errno: c.E) !void {
    try std.testing.expectEqual(expected_errno, @as(c.E, @fromBackingInt(@intCast(c._errno().*))));
    c._errno().* = @backingInt(c.E.SUCCESS);
}

pub fn expectErrnoAny(expected_errnos: []const c.E) !void {
    const errno = c._errno().*;
    for (expected_errnos) |expected_errno| {
        if (errno == @backingInt(expected_errno)) break;
    } else {
        var buffer: [64]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        try stderr.file_writer.interface.print("expected one of {t}", .{expected_errnos[0]});
        for (expected_errnos[1..]) |expected_errno| {
            try stderr.file_writer.interface.print(", {t}", .{expected_errno});
        }
        try stderr.file_writer.interface.print(", found {t}\n", .{@as(c.E, @fromBackingInt(@intCast(errno)))});
        return error.TestExpectedEqual;
    }
    c._errno().* = @backingInt(c.E.SUCCESS);
}
