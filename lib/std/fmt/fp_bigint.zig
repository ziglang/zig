const std = @import("std");

pub const BigInt = struct {
    pub const Limb = u32;
    const limb_bits = @bitSizeOf(Limb);
    const LimbShift = std.math.Log2Int(Limb);
    const DoubleLimb = @Int(.unsigned, 2 * limb_bits);

    limbs: []Limb,
    len: usize,

    pub fn limbsNeeded(comptime Backing: type) usize {
        // bounded by (max_digits10 + max_exp10 + chunk_digits - 1) / (chunk_digits + 1)
        return switch (Backing) {
            u64 => 1216 / limb_bits,
            u128 => 17728 / limb_bits,
            else => unreachable,
        };
    }

    pub fn init(storage: []Limb) BigInt {
        return .{ .limbs = storage, .len = 0 };
    }

    pub fn set(b: *BigInt, v: u128) void {
        b.len = 0;
        var x = v;
        while (x != 0) : (x >>= limb_bits) {
            b.limbs[b.len] = @truncate(x);
            b.len += 1;
        }
    }

    pub fn isZero(b: *const BigInt) bool {
        return b.len == 0;
    }

    fn normalize(b: *BigInt) void {
        while (b.len > 0 and b.limbs[b.len - 1] == 0) b.len -= 1;
    }

    pub fn mul(b: *BigInt, m: Limb) void {
        std.debug.assert(m != 0);
        var c: DoubleLimb = 0;
        for (b.limbs[0..b.len]) |*l| {
            const p = @as(DoubleLimb, l.*) * m + c;
            l.* = @truncate(p);
            c = p >> limb_bits;
        }
        if (c != 0) {
            b.limbs[b.len] = @truncate(c);
            b.len += 1;
        }
    }

    pub fn divRem(b: *BigInt, d: Limb) Limb {
        var r: DoubleLimb = 0;
        var i = b.len;
        while (i > 0) {
            i -= 1;
            const c = (r << limb_bits) | b.limbs[i];
            b.limbs[i] = @intCast(c / d);
            r = c % d;
        }
        b.normalize();
        return @intCast(r);
    }

    pub fn shl(b: *BigInt, bits: usize) void {
        if (b.len == 0 or bits == 0) return;
        const limb_shift = bits / limb_bits;
        const bit_shift: LimbShift = @intCast(bits % limb_bits);

        var i = b.len;
        while (i > 0) {
            i -= 1;
            b.limbs[i + limb_shift] = b.limbs[i];
        }
        @memset(b.limbs[0..limb_shift], 0);
        b.len += limb_shift;

        if (bit_shift != 0) {
            var c: DoubleLimb = 0;
            for (b.limbs[limb_shift..b.len]) |*l| {
                const w = (@as(DoubleLimb, l.*) << bit_shift) | c;
                l.* = @truncate(w);
                c = w >> limb_bits;
            }
            if (c != 0) {
                b.limbs[b.len] = @truncate(c);
                b.len += 1;
            }
        }
    }

    pub fn splitHigh(b: *BigInt, k: usize) BigInt.Limb {
        const limb_i = k / limb_bits;
        const bit_shift: LimbShift = @intCast(k % limb_bits);
        if (limb_i >= b.len) return 0;
        std.debug.assert(b.len <= limb_i + 2);

        var w: DoubleLimb = b.limbs[limb_i];
        if (limb_i + 1 < b.len) {
            w |= @as(DoubleLimb, b.limbs[limb_i + 1]) << limb_bits;
        }
        const r = w >> bit_shift;
        std.debug.assert(r <= std.math.maxInt(Limb));

        b.limbs[limb_i] &= (@as(Limb, 1) << bit_shift) - 1;
        b.len = limb_i + 1;
        b.normalize();
        return @intCast(r);
    }
};
