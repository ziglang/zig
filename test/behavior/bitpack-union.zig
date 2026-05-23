const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "flags in bitpack union" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testFlagsInBitpackUnion();
    try comptime testFlagsInBitpackUnion();
}

fn testFlagsInBitpackUnion() !void {
    const FlagBits = bitpack struct(u8) {
        enable_1: bool = false,
        enable_2: bool = false,
        enable_3: bool = false,
        enable_4: bool = false,
        other_flags: bitpack union {
            flags: bitpack struct(u4) {
                enable_1: bool = true,
                enable_2: bool = false,
                enable_3: bool = false,
                enable_4: bool = false,
            },
            bits: u4,
        } = .{ .flags = .{} },
    };
    var test_bits: FlagBits = .{};

    try expect(false == test_bits.enable_1);
    try expect(true == test_bits.other_flags.flags.enable_1);

    test_bits.enable_1 = true;

    try expect(true == test_bits.enable_1);
    try expect(true == test_bits.other_flags.flags.enable_1);

    test_bits.other_flags.flags.enable_1 = false;

    try expect(true == test_bits.enable_1);
    try expect(false == test_bits.other_flags.flags.enable_1);
}

test "flags in bitpack union at offset" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testFlagsInBitpackUnionAtOffset();
    try comptime testFlagsInBitpackUnionAtOffset();
}

fn testFlagsInBitpackUnionAtOffset() !void {
    const FlagBits = bitpack union {
        base_flags: bitpack struct(u12) {
            a: bitpack union {
                flags: bitpack struct(u4) {
                    enable_1: bool = true,
                    enable_2: bool = false,
                    enable_3: bool = false,
                    enable_4: bool = false,
                },
                bits: u4,
            },
            pad: u8 = 0,
        },
        adv_flags: bitpack struct(u12) {
            pad: u8 = 0,
            adv: bitpack union {
                flags: bitpack struct(u4) {
                    enable_1: bool = true,
                    enable_2: bool = false,
                    enable_3: bool = false,
                    enable_4: bool = false,
                },
                bits: u4,
            },
        },
    };
    var test_bits: FlagBits = .{ .adv_flags = .{ .adv = .{ .flags = .{} } } };

    try expect(@as(u8, 0) == test_bits.adv_flags.pad);
    try expect(true == test_bits.adv_flags.adv.flags.enable_1);
    try expect(false == test_bits.adv_flags.adv.flags.enable_2);

    test_bits.adv_flags.adv.flags.enable_1 = false;
    test_bits.adv_flags.adv.flags.enable_2 = true;
    try expect(@as(u8, 0) == test_bits.adv_flags.pad);
    try expect(false == test_bits.adv_flags.adv.flags.enable_1);
    try expect(true == test_bits.adv_flags.adv.flags.enable_2);

    test_bits.adv_flags.adv.bits = 12;
    try expect(@as(u8, 0) == test_bits.adv_flags.pad);
    try expect(false == test_bits.adv_flags.adv.flags.enable_1);
    try expect(false == test_bits.adv_flags.adv.flags.enable_2);
}

// Originally reported at https://github.com/ziglang/zig/issues/16581
test "bitpack union in bitpack struct" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try testBitpackUnionInBitpackStruct();
    try comptime testBitpackUnionInBitpackStruct();
}

fn testBitpackUnionInBitpackStruct() !void {
    const ReadRequest = bitpack struct { key: i32 };
    const RequestType = enum(u1) {
        read,
        insert,
    };
    const RequestUnion = bitpack union {
        read: ReadRequest,
    };

    const Request = bitpack struct {
        active_type: RequestType,
        request: RequestUnion,
        const Self = @This();

        fn init(read: ReadRequest) Self {
            return .{
                .active_type = .read,
                .request = RequestUnion{ .read = read },
            };
        }
    };

    try std.testing.expect(RequestType.read == Request.init(.{ .key = 3 }).active_type);
}

test "bitpack union initialized with a runtime value" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const Fields = bitpack struct {
        timestamp: u50,
        random_bits: u13,
    };
    const ID = bitpack union {
        value: u63,
        fields: Fields,

        fn getValue() i64 {
            return 1341;
        }
    };

    const timestamp: i64 = ID.getValue();
    const id = ID{ .fields = Fields{
        .timestamp = @as(u50, @intCast(timestamp)),
        .random_bits = 420,
    } };
    try std.testing.expect((ID{ .value = id.value }).fields.timestamp == timestamp);
}

test "assigning to non-active field at comptime" {
    comptime {
        const FlagBits = bitpack union {
            flags: bitpack struct {},
            bits: bitpack struct {},
        };

        var test_bits: FlagBits = .{ .flags = .{} };
        test_bits.bits = .{};
    }
}

test "bitpack union with explicit backing integer" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const U = bitpack union(i32) {
        raw: i32,
        unsigned_halves: bitpack struct { low: u16, high: u16 },

        fn check(val: @This()) !void {
            try expect(@as(i32, @bitCast(val)) == -2);
            try expect(@as(u32, @bitCast(val)) == 0xFFFFFFFE);
            try expect(val.raw == -2);
            try expect(val.unsigned_halves.low == 0xFFFE);
            try expect(val.unsigned_halves.high == 0xFFFF);
        }
    };
    try U.check(.{ .raw = -2 });
    try comptime U.check(.{ .raw = -2 });
}

test "bitpack union equality" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const Foo = bitpack union {
        a: u4,
        b: i4,
    };

    const S = struct {
        fn doTest(x: Foo, y: Foo) !void {
            try expect(x == y);
            try expect(!(x != y));
        }
    };

    const x: Foo = .{ .a = 3 };
    const y: Foo = .{ .b = 3 };

    try S.doTest(x, y);
    comptime try S.doTest(x, y);
}

test "initialize bitpack union field to undefined at comptime" {
    const U = bitpack union(u8) { x: u8 };
    const val: U = .{ .x = undefined };
    _ = val;
}

test "convert from/to backing int" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const U = bitpack union(u10) {
        a: i10,
        b: enum(u10) { x, y, z },
        fn doTheTest(u: @This()) !void {
            const backing_int = @backingInt(u);
            const reconstructed: @This() = @fromBackingInt(backing_int);
            try expect(reconstructed == u);
        }
    };
    try U.doTheTest(.{ .a = 123 });
    try comptime U.doTheTest(.{ .a = 123 });
}

test "equality with wide backing integer" {
    if (builtin.zig_backend == .stage2_x86_64) return error.SkipZigTest; // https://codeberg.org/ziglang/zig/issues/35982
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const U = bitpack union(i200) {
        x: u200,
        fn doTheTest(s: @This(), int: i200) !void {
            try expect(s == @as(@This(), @bitCast(int)));
        }
    };
    try U.doTheTest(.{ .x = (1 << 200) - 1 }, -1);
    try comptime U.doTheTest(.{ .x = (1 << 200) - 1 }, -1);
}
