const std = @import("std");
const BigInt = @import("fp_bigint.zig").BigInt;

pub const ParseError = error{
    InvalidCharacter,
};

/// Parse a floating-point value from a buffer as the requested type.
///
/// Supports decimal, scientific and hexadecimal formats. If the result is not directly
/// representible, the closest value using round-to-even semantics will be returned.
///
/// Does not accept leading or trailing spaces. Returns an error if the input is invalid.
pub fn parse(comptime FT: type, s: []const u8) ParseError!FT {
    const F = coerceComptimeFloat(FT);
    const engine = Engine(F);
    const precision_bits = std.math.floatFractionalBits(F) + 1;
    const max_subnormal_exp = std.math.floatFractionalBits(F) - std.math.floatExponentMin(F);

    if (s.len == 0) return error.InvalidCharacter;
    const is_negative = s[0] == '-';
    const i: usize = @intFromBool(s[0] == '-' or s[0] == '+');

    if (s[i..].len >= 2 and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
        const n = try engine.parseNumber(s[i + 2 ..], .{
            .base = 16,
            .max_mantissa_digits = engine.max_digits16,
            .exp_char_lower = 'p',
        });

        return withSign(is_negative, engine.pack(F, engine.parseHex(n, precision_bits, max_subnormal_exp)));
    } else {
        const n = engine.parseNumber(s[i..], .{
            .base = 10,
            .max_mantissa_digits = engine.max_digits10,
            .exp_char_lower = 'e',
        }) catch |err| {
            return if (engine.parseInfOrNan(F, s[i..])) |f| withSign(is_negative, f) else err;
        };

        // Equivalent to floor(log10(floatMax(F))) + 1 for all zig floating point types.
        // musl incorrectly computes log10 where the target c_longdouble is 128 bits, returning inf
        // and causing a compile error.
        const max_exp10: comptime_int = comptime engine.log10Pow2(std.math.floatExponentMax(F) + 1) + 1;
        const min_exp_subnormal = std.math.floatExponentMin(F) - std.math.floatFractionalBits(F) - 1;
        const min_exp10: comptime_int = @floor(min_exp_subnormal * @log10(2.0)) - engine.max_digits10;

        if (n.m == 0 or n.e <= min_exp10) {
            @branchHint(.unlikely);
            return withSign(is_negative, @as(F, 0.0));
        } else if (n.e >= max_exp10) {
            @branchHint(.unlikely);
            return withSign(is_negative, std.math.inf(F));
        }

        if (n.trailing_digits == null) {
            if (engine.parseDecimalFast(F, n)) |f| {
                return withSign(is_negative, f);
            }
        }

        var lo = engine.parseDecimal(n, precision_bits, max_subnormal_exp);
        if (n.trailing_digits) |td| {
            @branchHint(.unlikely);
            const hi = engine.parseDecimal(.{ .m = n.m + 1, .e = n.e }, precision_bits, max_subnormal_exp);
            if (lo.m != hi.m or lo.e != hi.e) {
                lo = engine.parseDecimalExact(td, lo, hi);
            }
        }
        return withSign(is_negative, engine.pack(F, lo));
    }
}

/// Any buffer used for `format` must be at least this large. This is asserted. A runtime check will
/// additionally be performed if more bytes are required.
pub const min_buffer_size = 53;

/// Returns the minimum buffer size needed to print every float of a specific type and format.
pub fn bufferSize(comptime mode: Mode, comptime T: type) comptime_int {
    comptime std.debug.assert(@typeInfo(T) == .float);
    return switch (mode) {
        .hex, .scientific => 53,
        // Based on minimum subnormal values.
        .decimal => switch (@bitSizeOf(T)) {
            16 => @max(15, min_buffer_size),
            32 => 55,
            64 => 347,
            80 => 4996,
            128 => 5011,
            else => unreachable,
        },
    };
}

pub const Mode = enum {
    /// 1.234e5
    scientific,
    /// 1234
    decimal,
    /// 0x1.348p0
    hex,
};

pub const Options = struct {
    /// Number of digits after decimal point. If null, the shortest unambiguous output is formatted.
    precision: ?usize = null,
    mode: Mode = .scientific,
    /// Case of hex digits, "inf" and "nan".
    case: std.fmt.Case = .lower,
};

pub const FormatError = error{
    BufferTooSmall,
};

/// Format a floating-point value and write it to buffer. Returns a slice to the buffer containing
/// the string representation. By default, the shortest output that round-trips unambiguously via
/// parse will be printed.
///
/// Scientific mode is recommended generally as the output is more compact and any type can be
/// written in full precision using a buffer of only `min_buffer_size`.
///
/// When printing full precision decimals, use `bufferSize` to get the required space. It is
/// recommended to bound decimal output with a fixed precision to reduce the required buffer size.
///
/// Asserts s.len is at least min_buffer_size.
pub fn render(s: []u8, f: anytype, options: Options) FormatError![]const u8 {
    const F = coerceComptimeFloat(@TypeOf(f));
    comptime std.debug.assert(@typeInfo(F) == .float);
    std.debug.assert(s.len >= min_buffer_size);
    const engine = Engine(F);
    if (try engine.formatSpecial(F, s, f, options)) |r| return r;

    const W = @bitSizeOf(engine.Backing);
    const mantissa_zero_bits = (W - 1) - std.math.floatFractionalBits(F);
    const min_normal_exp = std.math.floatExponentMin(F) - (W - 1);

    s[0] = '-';
    const i: usize = @intFromBool(std.math.signbit(f));
    const len = outer: {
        const u = engine.unpack(F, f);
        if (options.mode == .hex) {
            break :outer try engine.formatHex(s[i..], u, options);
        }

        const d: engine.Decimal = if (options.precision) |p| inner: {
            const prec: i32 = @intCast(p);
            const e10_upper = -engine.log10Pow2(-(u.e + (W - 1)));
            const nd = switch (options.mode) {
                .scientific => prec + 1,
                // The decimal output mode precision considers the integer digits as well. Add an
                // upper bound for these in addition to ensure we have the needed fractional count.
                .decimal => e10_upper + prec + 1,
                else => unreachable,
            };

            if (nd >= engine.max_digits10)
                break :outer try engine.formatFixedExact(s[i..], u, nd, prec, options.mode)
            else if (nd <= 0)
                break :inner .{ .m = 0, .e = -prec }
            else
                break :inner engine.fixed(u, nd, prec, options.mode);
        } else engine.short(u, mantissa_zero_bits, min_normal_exp);

        const nd = @max(engine.digits(d.m), 1);
        break :outer switch (options.mode) {
            .scientific => try engine.formatScientific(s[i..], d, nd),
            .decimal => try engine.formatDecimal(s[i..], d, nd),
            .hex => unreachable,
        };
    };

    return s[0 .. len + i];
}

inline fn withSign(is_negative: bool, f: anytype) @TypeOf(f) {
    return if (is_negative) -f else f;
}

fn coerceComptimeFloat(comptime F: type) type {
    return switch (F) {
        comptime_float => f128, // internally the compiler treats comptime_float as f128
        else => F,
    };
}

fn Engine(comptime Float: type) type {
    return struct {
        const Backing = if (@bitSizeOf(Float) <= 64) u64 else u128;
        const BackingFloat = switch (Backing) {
            u64 => f64,
            u128 => f128,
            else => unreachable,
        };
        const SignedBacking = @Int(.signed, @bitSizeOf(Backing));
        const DoubleBacking = @Int(.unsigned, 2 * @bitSizeOf(Backing));

        // m * 2^e
        const Binary = struct {
            m: Backing,
            e: i32,
        };

        // m * 10^e
        const Decimal = struct {
            m: Backing,
            e: i32,
        };

        // A parsed number. Either m * 10^e or m * 2^e depending on the type (decimal or hex).
        const Number = struct {
            m: Backing = 0,
            e: i32 = 0,
            // Only set if the parsed mantissa has more than `max_mantissa_digits`.
            trailing_digits: ?SlowParse = null,
        };

        const SlowParse = struct {
            m: []const u8,
            e: i32,
            n_digits: usize,
            n_frac_digits: usize,
        };

        const max_digits10 = switch (Backing) {
            u64 => 19,
            u128 => 38,
            else => unreachable,
        };

        const max_digits16 = switch (Backing) {
            u64 => 16,
            u128 => 32,
            else => unreachable,
        };

        // Parsing
        // =======

        const FormatInfo = struct {
            base: u8,
            max_mantissa_digits: usize,
            exp_char_lower: u8,
        };

        fn parseNumber(s: []const u8, comptime info: FormatInfo) ParseError!Number {
            std.debug.assert(info.base == 10 or info.base == 16);
            const implied_exp_mult: i32 = if (info.base == 16) 4 else 1;
            var n: Number = .{};
            var i: usize = 0;

            // First attempt: Parse mantissa assuming we don't overflow.
            const n_man_digits, const consumed_int = parseDigits(s, &n.m, info.base);
            var n_frac_digits: usize = 0;
            i += consumed_int;

            var consumed_frac: usize = 0;
            if (i < s.len and s[i] == '.') {
                n_frac_digits, consumed_frac = parseDigits(s[i + 1 ..], &n.m, info.base);
                i += 1 + consumed_frac;
            }
            const mantissa_end = i;
            const n_digits = n_man_digits + n_frac_digits;
            if (n_digits == 0) return error.InvalidCharacter;
            var seen_underscore = consumed_frac + consumed_int != n_digits;

            if (i + 1 < s.len and std.ascii.toLower(s[i]) == info.exp_char_lower) {
                i += 1;
                var sign: i32 = 1;
                if (s[i] == '+') {
                    i += 1;
                } else if (s[i] == '-') {
                    i += 1;
                    sign = -1;
                }
                if (i >= s.len or switch (s[i]) {
                    '0'...'9', '_' => false,
                    else => true,
                }) return error.InvalidCharacter;

                loop: while (i < s.len) : (i += 1) {
                    switch (s[i]) {
                        // Saturate the exponent. Anything beyond a reasonable limit will be 0 or inf.
                        '0'...'9' => if (n.e < std.math.maxInt(i32) / 100) {
                            n.e = 10 * n.e + (s[i] - '0');
                        },
                        '_' => {
                            seen_underscore = true;
                        },
                        else => break :loop,
                    }
                }
                n.e *= sign;
            }

            if (i != s.len) return error.InvalidCharacter;

            if (seen_underscore) {
                @branchHint(.unlikely);
                var j: usize = 0;
                while (j < s.len) : (j += 1) {
                    if (s[j] != '_') continue;
                    if (j == 0 or j + 1 >= s.len) return error.InvalidCharacter;
                    if (digitValue(info.base, s[j - 1]) == null or digitValue(info.base, s[j + 1]) == null) return error.InvalidCharacter;
                    j += 1; // next must be a digit, skip
                }
            }

            if (n_digits <= info.max_mantissa_digits) {
                @branchHint(.likely);
                n.e -= implied_exp_mult * @as(i32, @intCast(n_frac_digits));
                return n;
            }

            // Second attempt: The mantissa overflowed, bound the parsing so we only keep what fits.
            n.m = 0;
            n.trailing_digits = .{ .m = s[0..mantissa_end], .e = n.e, .n_digits = n_digits, .n_frac_digits = n_frac_digits };
            // preserve n.e

            const bound = comptime minNDigit(info.base, info.max_mantissa_digits);
            const used, const consumed = parseDigitsBounded(s, &n.m, info.base, bound);
            if (n.m < bound and consumed < s.len and s[consumed] == '.') {
                const frac_digits = s[consumed + 1 ..];
                // Handle degenerate cases, such as 0.000000xx.
                var skip: usize = 0;
                if (n.m == 0) while (skip < frac_digits.len and frac_digits[skip] == '0') : (skip += 1) {};
                n_frac_digits, _ = parseDigitsBounded(frac_digits[skip..], &n.m, info.base, bound);
                n_frac_digits += skip;
                n.e -= implied_exp_mult * @as(i32, @intCast(n_frac_digits));
            } else {
                // No fractional component. Each non-fraction following contributes to implied exponent.
                n.e += implied_exp_mult * @as(i32, @intCast(n_man_digits - used));
            }

            return n;
        }

        fn parseInfOrNan(comptime T: type, s: []const u8) ?T {
            if (std.ascii.eqlIgnoreCase(s, "inf") or std.ascii.eqlIgnoreCase(s, "infinity")) {
                return std.math.inf(T);
            } else if (std.ascii.eqlIgnoreCase(s, "nan")) {
                return std.math.nan(T);
            }
            return null;
        }

        // Parse digits until a non-digit is encountered and returns the number of digits.
        //
        // Digits are added to a given accumulator which should be set prior. Will wrap on overflow
        // and produce a not useful result.
        fn parseDigits(s: []const u8, acc: *Backing, comptime base: u8) struct { usize, usize } {
            var i: usize = 0;
            var skipped: usize = 0;

            if (base == 10) {
                while (i + 8 <= s.len) : (i += 8) {
                    const v = std.mem.readInt(u64, s[i..][0..8], .little);
                    if (!is8Digits(v)) break;
                    acc.* = acc.* *% 1_0000_0000 +% parse8Digits(v);
                }
            }

            loop: while (i < s.len) : (i += 1) {
                if (s[i] == '_') {
                    skipped += 1;
                } else if (digitValue(base, s[i])) |value| {
                    acc.* = acc.* *% base +% value;
                } else break :loop;
            }
            return .{ i - skipped, i };
        }

        // Returns true if all 8 bytes of v are decimal digits.
        fn is8Digits(v: u64) bool {
            const a = v +% 0x4646_4646_4646_4646;
            const b = v -% 0x3030_3030_3030_3030;
            return ((a | b) & 0x8080_8080_8080_8080) == 0;
        }

        // Parse 8 digits, loaded as bytes in little-endian order.
        fn parse8Digits(v_: u64) u64 {
            var v = v_;
            const mask = 0x0000_00ff_0000_00ff;
            const mul1 = 0x000f_4240_0000_0064;
            const mul2 = 0x0000_2710_0000_0001;
            v -= 0x3030_3030_3030_3030;
            v = (v * 10) + (v >> 8); // will not overflow, fits in 63 bits
            const v1 = (v & mask) *% mul1;
            const v2 = ((v >> 16) & mask) *% mul2;
            return @as(u64, @as(u32, @truncate((v1 +% v2) >> 32)));
        }

        // Parse digits until a non-digit is encountered or the given bound is exceeded, returning
        // the number of digits.
        fn parseDigitsBounded(s: []const u8, acc: *Backing, comptime base: u8, comptime bound: Backing) struct { usize, usize } {
            var i: usize = 0;
            var skipped: usize = 0;
            loop: while (i < s.len and acc.* < bound) : (i += 1) {
                if (s[i] == '_') {
                    skipped += 1;
                } else if (digitValue(base, s[i])) |value| {
                    acc.* = acc.* *% base +% value;
                } else break :loop;
            }
            return .{ i - skipped, i };
        }

        // Returns base^(n - 1)
        fn minNDigit(comptime base: u8, comptime n: usize) Backing {
            var acc: Backing = 1;
            var i: usize = 1;
            while (i < n) : (i += 1) acc *= base;
            return acc;
        }

        inline fn digitValue(comptime base: u8, c: u8) ?u8 {
            return switch (base) {
                10 => switch (c) {
                    '0'...'9' => c - '0',
                    else => null,
                },
                16 => switch (c) {
                    '0'...'9' => c - '0',
                    'a'...'f' => (c - 'a') + 10,
                    'A'...'F' => (c - 'A') + 10,
                    else => null,
                },
                else => unreachable,
            };
        }

        // Converts hexadecimal d * 10^p to binary form m * 2^e.
        fn parseHex(n: Number, precision_bits: std.math.Log2Int(Backing), max_subnormal_exp: i32) Binary {
            const b: i32 = @bitSizeOf(Backing) - @clz(n.m);
            const p = std.math.clamp(n.e, -0x8000, 0x8000);
            var e = @min(max_subnormal_exp, precision_bits - b - p);
            const shift = p + e + 2;
            const x = std.math.shl(Backing, n.m, shift);
            const exact = std.math.shl(Backing, x, -shift) == n.m;
            var u: Unrounded = @fromBackingInt(@intCast(x | @intFromBool(!exact or n.trailing_digits != null)));
            const s = @intFromBool(@backingInt(u) >= (@as(Backing, 4) << precision_bits) - 2);
            u = @fromBackingInt(@intCast((@backingInt(u) >> s) | (@backingInt(u) & 1)));
            e = e - s;
            return .{ .m = u.round(), .e = -e };
        }

        // Converts decimal d * 10^p to binary form m * 2^e.
        fn parseDecimal(d: Number, precision_bits: std.math.Log2Int(Backing), max_subnormal_exp: i32) Binary {
            const W = @bitSizeOf(Backing);
            std.debug.assert(d.m <= pow10[max_digits10]);
            const b: i32 = W - @clz(d.m);
            const lp: i32 = log2Pow10(d.e);
            var e = @min(max_subnormal_exp, precision_bits - b - lp);
            const pre = prescale(e - (W - b), d.e, lp);
            if (pre.s >= W) return .{ .m = 0, .e = 0 };
            var u = uscale(std.math.shl(Backing, d.m, W - b), pre);
            const s = @intFromBool(@backingInt(u) >= (@as(Backing, 4) << precision_bits) - 2);
            u = @fromBackingInt(@intCast((@backingInt(u) >> s) | (@backingInt(u) & 1)));
            e = e - s;
            return .{ .m = u.round(), .e = -e };
        }

        // Convert a decimal where the mantissa and exponent are exactly representable
        // by a machine float. Returns null if they cannot be.
        fn parseDecimalFast(comptime F: type, n: Number) ?F {
            // Windows sets the x87 precision control for 64-bit precision mode by default which
            // would cause incorrect results.
            if (F == f80 and builtin.os.tag == .windows) return null;

            const p = std.math.floatFractionalBits(F) + 1;
            const max_exp: comptime_int = @min(pow10.len - 1, @floor(p * @log10(2.0) / @log10(5.0)));
            const int_digits: comptime_int = @floor(p * @log10(2.0));

            if (n.m >> p != 0 or n.e < -max_exp or n.e > max_exp + int_digits) {
                return null;
            }

            var f: F = @floatFromInt(n.m);
            var e = n.e;
            if (e > max_exp) {
                f *= @floatFromInt(pow10[@intCast(e - max_exp)]);
                if (f > pow10[int_digits]) return null;
                e = max_exp;
            }

            const scale: F = @floatFromInt(pow10[@abs(e)]);
            return if (e < 0) f / scale else f * scale;
        }

        // Formatting
        // ==========

        fn formatSpecial(comptime F: type, s: []u8, f: F, options: Options) !?[]const u8 {
            const W = @bitSizeOf(F);
            const frac_bits = std.math.floatFractionalBits(F);
            const mant_bits = std.math.floatMantissaBits(F);
            const exp_bits = std.math.floatExponentBits(F);

            const u: @Int(.unsigned, W) = @bitCast(f);
            const abs_u = u & ((1 << (W - 1)) - 1);
            const inf_min = ((1 << exp_bits) - 1) << mant_bits;
            if (abs_u -% 1 < inf_min -% 1) return null;

            s[0] = '-';
            var n: usize = 0;
            n += @intCast((u >> (W - 1)) & 1);

            if (abs_u == 0) {
                const p = options.precision orelse 0;
                if (s.len < 6 + p) return error.BufferTooSmall;
                @memset(s[n..][0 .. 6 + p], '0');
                const c: u8 = blk: switch (options.mode) {
                    .hex => {
                        s[n..][1] = 'x';
                        n += 2;
                        break :blk 'p';
                    },
                    .scientific => 'e',
                    .decimal => 0,
                };
                if (p != 0) {
                    s[n + 1] = '.';
                    n += p + 1;
                }
                n += 1;
                s[n] = c;
                n += @as(usize, 2) * @intFromBool(c != 0);
            } else if ((u & ((1 << frac_bits) - 1) == 0)) {
                @memcpy(s[n..][0..3], switch (options.case) {
                    .upper => "INF",
                    .lower => "inf",
                });
                n += 3;
            } else {
                @memcpy(s[n..][0..3], switch (options.case) {
                    .upper => "NAN",
                    .lower => "nan",
                });
                n += 3;
            }

            return s[0..n];
        }

        fn formatScientific(s: []u8, d: Decimal, nd: usize) !usize {
            formatBase10(s[1 .. nd + 1], d.m);
            const p = d.e + @as(i32, @intCast(nd - 1));

            s[0] = s[1];
            var n: usize = @intCast(nd);
            if (n > 1) {
                s[1] = '.';
                n += 1;
            }
            if (n + 6 > s.len) return error.BufferTooSmall;
            return n + formatExponent(s[n..], p);
        }

        fn formatDecimal(s: []u8, d: Decimal, nd: usize) !usize {
            var n: usize = 0;
            const w = d.e + @as(i32, @intCast(nd));
            const uw: usize = @abs(w);
            if (w <= 0) { // 0.xxx
                if (nd + uw + 2 > s.len) return error.BufferTooSmall;
                s[0] = '0';
                s[1] = '.';
                n += 2;
                @memset(s[n..][0..uw], '0');
                n += uw;
                formatBase10(s[n..][0..nd], d.m);
                return nd + n;
            } else if (uw < nd) { // xxx.xxx
                if (nd + 1 > s.len) return error.BufferTooSmall;
                formatBase10(s[1 .. nd + 1], d.m);
                @memmove(s[0..uw], s[1 .. uw + 1]);
                s[uw] = '.';
                return nd + 1;
            } else { // xxx000
                if (uw > s.len) return error.BufferTooSmall;
                formatBase10(s[0..nd], d.m);
                @memset(s[nd..uw], '0');
                return uw;
            }
        }

        fn formatHex(s: []u8, n: Binary, options: Options) !usize {
            const frac_bits = std.math.floatFractionalBits(BackingFloat);
            const frac_digits = frac_bits / 4;

            var m = n.m >> (@bitSizeOf(Backing) - 1 - frac_bits);
            var e = n.e + (@bitSizeOf(Backing) - 1);

            if (options.precision) |precision| {
                if (precision < frac_digits) {
                    const drop: std.math.Log2Int(Backing) = @intCast(4 * (frac_digits - precision));
                    const sticky = @intFromBool(m & ((@as(Backing, 1) << (drop - 2)) - 1) != 0);
                    const u: Unrounded = @fromBackingInt(@intCast((m >> (drop - 2)) | sticky));
                    m = u.round() << drop;
                    if (m >> (frac_bits + 1) != 0) {
                        m >>= 1;
                        e += 1;
                    }
                }
            }

            const zero_digits: std.math.Log2Int(Backing) = @min(frac_digits, @ctz(m) / 4);
            m >>= (4 * zero_digits);
            const nd = frac_digits + 1 - @as(usize, zero_digits);

            var buf: [frac_digits + 1]u8 = undefined;
            std.debug.assert(std.fmt.printInt(&buf, m, 16, options.case, .{ .fill = '0', .width = nd }) == nd);
            const trimmed = buf[1..nd];
            const frac_len = options.precision orelse trimmed.len;

            if (s.len < frac_len + 3 + 8 + @intFromBool(frac_len > 0)) {
                return error.BufferTooSmall;
            }

            @memcpy(s[0..2], "0x");
            s[2] = buf[0];
            var i: usize = 3;
            if (frac_len > 0) {
                s[i] = '.';
                i += 1;
            }
            @memcpy(s[i..][0..trimmed.len], trimmed);
            @memset(s[i + trimmed.len ..][0 .. frac_len - trimmed.len], '0');
            i += frac_len;
            s[i] = 'p';
            i += 1;
            return i + std.fmt.printInt(s[i..], e, 10, .lower, .{});
        }

        fn formatExponent(s: []u8, p: i32) usize {
            var n: usize = 0;
            const up: usize = @abs(p);

            s[n] = 'e';
            n += 1;
            s[n] = '-';
            n += @intFromBool(p < 0);
            if (up < 10) {
                s[n] = @intCast('0' + up);
                n += 1;
            } else if (up < 100) {
                s[n] = digits2[2 * up];
                s[n + 1] = digits2[2 * up + 1];
                n += 2;
            } else {
                n += formatExponentLarge(s[n..], up);
            }

            return n;
        }

        inline fn formatExponentLarge(s: []u8, up_: usize) usize {
            var n: usize = 0;
            var up = up_;

            if (Backing == u64) {
                std.debug.assert(up < 1000);
            } else {
                std.debug.assert(up < 10000);
                if (up >= 1000) {
                    s[n] = @intCast('0' + up / 1000);
                    n += 1;
                    up %= 1000;
                }
            }

            const q = up / 100;
            const r = up % 100;
            s[n] = @intCast('0' + q);
            s[n + 1] = digits2[2 * r];
            s[n + 2] = digits2[2 * r + 1];
            return n + 3;
        }

        const digits2 =
            "00010203040506070809" ++
            "10111213141516171819" ++
            "20212223242526272829" ++
            "30313233343536373839" ++
            "40414243444546474849" ++
            "50515253545556575859" ++
            "60616263646566676869" ++
            "70717273747576777879" ++
            "80818283848586878889" ++
            "90919293949596979899";

        fn formatBase10(s: []u8, cu: Backing) void {
            var u = cu;
            var nd = s.len;
            while (nd >= 8) : (nd -= 8) {
                const x3210: u32 = @truncate(u % 100_000_000);
                u /= 100_000_000;
                const x32 = x3210 / 10_000;
                const x10 = x3210 % 10_000;
                const x3 = (x32 / 100) * 2;
                const x2 = (x32 % 100) * 2;
                const x1 = (x10 / 100) * 2;
                const x0 = (x10 % 100) * 2;
                s[nd - 1] = digits2[x0 + 1];
                s[nd - 2] = digits2[x0];
                s[nd - 3] = digits2[x1 + 1];
                s[nd - 4] = digits2[x1];
                s[nd - 5] = digits2[x2 + 1];
                s[nd - 6] = digits2[x2];
                s[nd - 7] = digits2[x3 + 1];
                s[nd - 8] = digits2[x3];
            }

            var x: u32 = @intCast(u);
            if (nd >= 4) {
                const x10 = x % 10_000;
                x /= 10_000;
                const x1 = (x10 / 100) * 2;
                const x0 = (x10 % 100) * 2;
                s[nd - 1] = digits2[x0 + 1];
                s[nd - 2] = digits2[x0];
                s[nd - 3] = digits2[x1 + 1];
                s[nd - 4] = digits2[x1];
                nd -= 4;
            }
            if (nd >= 2) {
                const x0 = (x % 100) * 2;
                x /= 100;
                s[nd - 1] = digits2[x0 + 1];
                s[nd - 2] = digits2[x0];
                nd -= 2;
            }
            if (nd > 0) {
                s[0] = @intCast('0' + x);
            }
        }

        // Returns n-digit decimal form of f as d * 10^p.
        // n can be at most max_digits10.
        fn fixed(n: Binary, nd: i32, precision: i32, mode: Mode) Decimal {
            std.debug.assert(nd < max_digits10);
            var p = nd - 1 - log10Pow2(n.e + (@bitSizeOf(Backing) - 1));
            var u = uscale(n.m, prescale(n.e, p, log2Pow10(p)));
            if (u.round() >= pow10[@intCast(nd)]) {
                return .{ .m = u.div(10).round(), .e = -(p - 1) };
            }
            if (mode == .decimal) {
                while (p > precision) : (p -= 1) u = u.div(10);
            }
            return .{ .m = u.round(), .e = -p };
        }

        // Returns n-digit decimal form containing as few digits as
        // possible that will still round trip back to f.
        fn short(n: Binary, mantissa_zero_bits: std.math.Log2Int(Backing), min_normal_exp: i32) Decimal {
            var min: Backing = undefined;
            var p: i32 = undefined;
            var z: i32 = mantissa_zero_bits;
            if (n.m == (1 << (@bitSizeOf(Backing) - 1)) and n.e > min_normal_exp) {
                p = -skewed(n.e + z);
                min = n.m - std.math.shl(Backing, 1, (z - 2)); // min = m - 1/4 * 2**(e+z)
            } else {
                if (n.e < min_normal_exp) {
                    z = mantissa_zero_bits + (min_normal_exp - n.e);
                }
                p = -log10Pow2(n.e + z);
                min = n.m - std.math.shl(Backing, 1, (z - 1)); // min = m - 1/2 * **(e+z)
            }
            const max = n.m + std.math.shl(Backing, 1, z - 1);
            const odd: i32 = @intCast(std.math.shr(Backing, n.m, z) & 1);
            const pre = prescale(n.e, p, log2Pow10(p));
            const dmin = uscale(min, pre).nudge(odd).ceil();
            const dmax = uscale(max, pre).nudge(-odd).floor();

            var d = dmax / 10;
            if (d * 10 >= dmin) {
                return trimZeros(.{ .m = d, .e = -(p - 1) });
            }
            d = dmin;
            if (d < dmax) {
                d = uscale(n.m, pre).round();
            }
            return .{ .m = d, .e = -p };
        }

        // Returns the number of decimal digits in d.
        fn digits(d: Backing) usize {
            const nd: usize = @intCast(log10Pow2(@bitSizeOf(Backing) - @clz(d)));
            return nd + @intFromBool(d >= pow10[nd]);
        }

        // Big Integer Fallbacks
        // =====================

        const chunk_digits = std.math.log10_int(@as(BigInt.Limb, std.math.maxInt(BigInt.Limb)));
        const chunk_base = std.math.pow(BigInt.Limb, 10, chunk_digits);

        // An iterator over the exact digits of m * 2^e.
        // The value is normalized such that there are no leading zeros.
        const Exact = struct {
            int_chunks: []const BigInt.Limb,
            frac: BigInt,
            exp: i32,
            k: usize,

            pub fn init(storage: []BigInt.Limb, m: u128, e: i32) Exact {
                var big: BigInt = .init(storage);
                const k: usize = @intCast(@max(-e, 0));
                big.set(std.math.shr(u128, m, k));
                if (e > 0) big.shl(@intCast(e));

                // integer chunks are stored as groups of 9-digits per u32 limb. These are stored in
                // the now free upper section of the storage block.
                var n_chunks: usize = 0;
                while (!big.isZero()) : (n_chunks += 1) {
                    std.debug.assert(big.len < storage.len - n_chunks);
                    storage[storage.len - n_chunks - 1] = big.divRem(chunk_base);
                }

                big.set(m - std.math.shl(u128, std.math.shr(u128, m, k), k));

                // normalize fractional with leading zeros
                var n_frac: i32 = 0;
                if (n_chunks == 0) {
                    var c: BigInt.Limb = 0;
                    while (c == 0) : (n_frac += 1) {
                        big.mul(chunk_base);
                        c = big.splitHigh(k);
                    }
                    std.debug.assert(big.len < storage.len);
                    storage[storage.len - 1] = c;
                    n_chunks = 1;
                }

                const int_chunks = storage[storage.len - n_chunks ..];
                const exp = chunk_digits * (@as(i32, @intCast(n_chunks)) - n_frac - 1) + @as(i32, @intCast(digits(int_chunks[0]))) - 1;
                return .{
                    .int_chunks = int_chunks,
                    .frac = big,
                    .exp = exp,
                    .k = k,
                };
            }

            fn next(it: *@This()) ?BigInt.Limb {
                if (it.int_chunks.len > 0) {
                    const chunk = it.int_chunks[0];
                    it.int_chunks = it.int_chunks[1..];
                    return chunk;
                }
                if (it.frac.isZero()) return null;
                it.frac.mul(chunk_base);
                return it.frac.splitHigh(it.k);
            }
        };

        // Returns the closest value of lo or hi to the pre-parsed float s.
        //
        // We compute the halfway point h using a big integer. The actual value v is consumed
        // directly from the pre-parsed values in s.
        fn parseDecimalExact(s: SlowParse, lo: Binary, hi: Binary) Binary {
            @branchHint(.cold);

            var storage: [BigInt.limbsNeeded(Backing)]BigInt.Limb = undefined;
            var e: Exact = .init(&storage, 2 * @as(u128, lo.m) + 1, lo.e - 1);

            // compute halfway point h = (2m+1) * 2^(e-1).
            var leading_zeros: usize = 0;
            var sig_start: usize = 0;
            for (s.m) |d| {
                switch (d) {
                    '0' => leading_zeros += 1,
                    '1'...'9' => break,
                    else => {},
                }
                sig_start += 1;
            }
            const n_sig_digits = s.n_digits - leading_zeros;
            const p = s.e - @as(i32, @intCast(s.n_frac_digits));

            const v_exp = @as(i32, @intCast(n_sig_digits)) + p - 1;
            if (v_exp != e.exp) {
                return if (v_exp > e.exp) hi else lo;
            }

            const DigitsIteratorV = struct {
                s: []const u8,
                p: usize,

                fn next(it: *@This()) ?u8 {
                    while (it.p < it.s.len) {
                        const c = it.s[it.p];
                        it.p += 1;
                        if (c >= '0' and c <= '9') return c - '0';
                    }
                    return null;
                }

                fn chunk(it: *@This(), width: usize) ?BigInt.Limb {
                    var c: BigInt.Limb = it.next() orelse return null;
                    for (1..width) |_| {
                        c = c * 10 + (it.next() orelse 0);
                    }
                    return c;
                }
            };

            var v: DigitsIteratorV = .{ .s = s.m, .p = sig_start };
            var width = digits(e.int_chunks[0]);
            while (true) : (width = chunk_digits) {
                const vd = v.chunk(width);
                const hd = e.next();
                if (vd == null and hd == null) break;
                const a = vd orelse 0;
                const b = hd orelse 0;
                if (a != b) return if (a > b) hi else lo;
            }

            return if (lo.m & 1 != 0) hi else lo; // exact tie: round-to-even
        }

        // Formats the n-digit decimal form of f as d * 10^p into s.
        // n is expected to be >= max_digits10.
        fn formatFixedExact(s: []u8, n: Binary, nd_: i32, precision: i32, mode: Mode) !usize {
            @branchHint(.cold);
            std.debug.assert(nd_ >= max_digits10);

            const trailing_zeros = @ctz(n.m);
            var storage: [BigInt.limbsNeeded(Backing)]BigInt.Limb = undefined;
            var e: Exact = .init(&storage, n.m >> @intCast(trailing_zeros), n.e + trailing_zeros);

            const c = e.next().?;
            const start = chunk_digits - digits(c);
            var exp = e.exp;
            var nd: usize = @intCast(nd_);
            if (mode == .decimal) {
                const p = nd_ - exp - 1;
                nd -= @intCast(p - precision);
            }
            if (start + nd + chunk_digits > s.len) return error.BufferTooSmall;

            // write out all digits up to rounding digit
            formatBase10(s[0..chunk_digits], c);
            var i: usize = chunk_digits;
            while (i <= start + nd) : (i += chunk_digits) {
                formatBase10(s[i..][0..chunk_digits], e.next() orelse 0);
            }

            // round half-to-even
            const r = start + nd;
            var sticky = !e.frac.isZero() or std.mem.indexOfNone(u8, s[r + 1 .. i], "0") != null;
            for (e.int_chunks) |x| {
                sticky = sticky or x != 0;
            }
            const odd = (s[r - 1] - '0') & 1 != 0;
            if (s[r] > '5' or (s[r] == '5' and (sticky or odd))) {
                i = r;
                while (i > start) {
                    i -= 1;
                    if (s[i] != '9') {
                        s[i] += 1;
                        break;
                    }
                    s[i] = '0';
                } else {
                    s[start] = '1';
                    exp += 1;
                    if (mode == .decimal) {
                        s[r] = '0';
                        nd += 1;
                    }
                }
            }
            @memmove(s[1..][0..nd], s[start..][0..nd]);

            // duplicates some of formatDecimal and formatScientific but with src digits in a buffer
            switch (mode) {
                .scientific => {
                    s[0] = s[1];
                    i = nd;
                    if (nd > 1) {
                        s[1] = '.';
                        i += 1;
                    }
                    if (i + 6 > s.len) return error.BufferTooSmall;
                    return i + formatExponent(s[i..], exp);
                },
                .decimal => {
                    const w = exp + 1;
                    const uw: usize = @abs(w);
                    if (w <= 0) { // 0.xxx
                        if (nd + uw + 2 > s.len) return error.BufferTooSmall;
                        @memmove(s[2 + uw ..][0..nd], s[1..][0..nd]);
                        s[0] = '0';
                        s[1] = '.';
                        @memset(s[2..][0..uw], '0');
                        return nd + uw + 2;
                    } else if (uw < nd) { // xxx.xxx
                        @memmove(s[0..uw], s[1 .. uw + 1]);
                        s[uw] = '.';
                        return nd + 1;
                    } else { // xxx000
                        if (uw > s.len) return error.BufferTooSmall;
                        @memmove(s[0..nd], s[1..][0..nd]);
                        @memset(s[nd..uw], '0');
                        return uw;
                    }
                },
                .hex => unreachable,
            }
        }

        // Returns m, e such that f = m * 2^e.
        // f must not be 0, nan or inf.
        fn unpack(comptime F: type, f: F) Binary {
            const frac_bits = std.math.floatFractionalBits(F);
            const mant_bits = std.math.floatMantissaBits(F);
            const exp_bits = std.math.floatExponentBits(F);
            const min_normal_exp = std.math.floatExponentMin(F) - (@bitSizeOf(Backing) - 1);

            const b: @Int(.unsigned, @bitSizeOf(F)) = @bitCast(f);
            var m: Backing = @as(Backing, b & ((1 << mant_bits) - 1)) << (@bitSizeOf(Backing) - frac_bits - 1);
            var e: i32 = @intCast((b >> mant_bits) & ((1 << exp_bits) - 1));
            e += min_normal_exp - 1;
            if (e == min_normal_exp - 1) {
                e = min_normal_exp;
                const s: std.math.Log2Int(Backing) = @intCast(@clz(m));
                m <<= s;
                e -= s;
            } else {
                m |= 1 << (@bitSizeOf(Backing) - 1);
            }
            return .{ .m = m, .e = e };
        }

        // Given m, e returns f = m * 2^e
        fn pack(comptime F: type, n: Binary) F {
            const U = @Int(.unsigned, @bitSizeOf(F));
            const mant_bits = std.math.floatMantissaBits(F);
            const frac_bits = std.math.floatFractionalBits(F);
            const exp_bits = std.math.floatExponentBits(F);
            const exp_max = std.math.floatExponentMax(F);

            if ((n.m & (@as(Backing, 1) << frac_bits)) == 0) {
                return @bitCast(@as(U, @intCast(n.m)));
            }
            const exp: i32 = n.e + frac_bits + exp_max;
            if (exp >= (1 << exp_bits) - 1) {
                @branchHint(.unlikely);
                return std.math.inf(F);
            }

            const eb = @as(U, @intCast(exp)) << mant_bits;
            const mb = if (mant_bits > frac_bits)
                @as(U, @truncate(n.m))
            else
                @as(U, @truncate(n.m)) & ~(@as(U, 1) << frac_bits);

            return @bitCast(eb | mb);
        }

        // Scaling
        // =======

        const Unrounded = enum(Backing) {
            _,

            fn nudge(u: Unrounded, sigma: i32) Unrounded {
                const d: Backing = @bitCast(@as(SignedBacking, sigma));
                return @fromBackingInt(@intCast(@backingInt(u) +% d)); // u + epsilon (handling unsigned u)
            }

            fn div(u: Unrounded, d: Backing) Unrounded {
                const x = @backingInt(u);
                return @fromBackingInt(@intCast((x / d) | (x & 1) | @intFromBool(x % d != 0)));
            }

            // zig fmt: off
            fn floor(u: Unrounded) Backing          { return (@intFromEnum(u) + 0) >> 2; }
            fn roundHalfDown(u: Unrounded) Backing  { return (@intFromEnum(u) + 1) >> 2; }
            fn round(u: Unrounded) Backing          { return (@intFromEnum(u) + 1 + ((@intFromEnum(u) >> 2) & 1)) >> 2; }
            fn roundHalfUp(u: Unrounded) Backing    { return (@intFromEnum(u) + 2) >> 2; }
            fn ceil(u: Unrounded) Backing           { return (@intFromEnum(u) + 3) >> 2; }
            // zig fmt: on
        };

        // Returns floor(log10(2^x)) = floor(x * log10(2))
        fn log10Pow2(x: i32) i32 {
            return switch (Backing) {
                u64 => (x * 78913) >> 18,
                u128 => @intCast((@as(i64, x) * 1292913986) >> 32),
                else => unreachable,
            };
        }

        // Returns floor(log2(10^x)) = floor(x * log2(10))
        fn log2Pow10(x: i32) i32 {
            return switch (Backing) {
                u64 => (x * 108853) >> 15,
                u128 => @intCast((@as(i64, x) * 14267572527) >> 32),
                else => unreachable,
            };
        }

        // pow10[x] = 10^x
        const pow10 = blk: {
            var t: [max_digits10 + 1]Backing = undefined;
            var x: Backing = 1;
            for (&t) |*e| {
                e.* = x;
                x *|= 10;
            }
            break :blk t;
        };

        const Scaler = struct { pm: [2]Backing, s: i32 };

        fn prescale(e: i32, p: i32, lp: i32) Scaler {
            return .{
                .pm = pow10Scaled(p),
                .s = -(e + lp + 3),
            };
        }

        // Returns unround(x * 2^e * 10^p).
        fn uscale(x: Backing, c: Scaler) Unrounded {
            const W = @bitSizeOf(Backing);
            const hi_mid: DoubleBacking = @as(DoubleBacking, x) * c.pm[0];
            var hi: Backing = @truncate(hi_mid >> W);
            const mid: Backing = @truncate(hi_mid);
            var sticky: Backing = 1;

            if (hi & (std.math.shl(Backing, 1, (c.s & (W - 1))) - 1) == 0) {
                const mid2_lo: DoubleBacking = @as(DoubleBacking, x) * c.pm[1];
                const mid2: Backing = @truncate(mid2_lo >> W);
                sticky = @intFromBool(mid -% mid2 > 1);
                hi -= @intFromBool(mid < mid2);
            }
            return @fromBackingInt(@intCast(std.math.shr(Backing, hi, c.s) | sticky));
        }

        // Returns the skewed footprint of m * 2^e which is
        // floor(log10(3/4) * 2^e) = floor(e * log10(2) - log10(4/3))
        fn skewed(e: i32) i32 {
            return switch (Backing) {
                u64 => (e * 631305 - 261663) >> 21,
                u128 => @intCast((@as(i64, e) * 1292913986 - 536607788) >> 32),
                else => unreachable,
            };
        }

        // Normalize d, removing trailing zeros from d.m and adjusting d.e.
        fn trimZeros(d: Decimal) Decimal {
            var x = d.m;
            var p = d.e;

            if (x % 10 != 0) {
                return .{ .m = x, .e = p };
            }
            x /= 10;
            p += 1;

            // one iteration max on f64
            while (x % 100000000 == 0) {
                x /= 100000000;
                p += 8;
            }
            if (x % 10000 == 0) {
                x /= 10000;
                p += 4;
            }
            if (x % 100 == 0) {
                x /= 100;
                p += 2;
            }
            if (x % 10 == 0) {
                x /= 10;
                p += 1;
            }
            return .{ .m = x, .e = p };
        }

        const tables = switch (Backing) {
            u64 => @import("pow10_f64.zig"),
            u128 => @import("pow10_f128.zig"),
            else => unreachable,
        };

        // Returns the highest 2*W bits of 10^e, scaled so the most significant bit is always set.
        fn pow10Scaled(e: i32) [2]Backing {
            std.debug.assert(tables.min <= e and e <= tables.max);
            if (@hasDecl(tables, "full") and builtin.mode != .small) {
                return tables.full[@intCast(e - tables.min)];
            }
            return pow10ScaledCompact(e);
        }

        // Returns the same value as pow10Scaled, but using compact tables.
        //
        // Compact tables only store on anchor value for every N blocks. Intermediate entries
        // between these anchor points are reconstructed at runtime using correction codes.
        fn pow10ScaledCompact(e: i32) [2]Backing {
            const W = @bitSizeOf(Backing);
            const QuadBacking = @Int(.unsigned, 4 * W);

            const i: usize = @intCast(e - tables.min);
            const base = i / tables.compact_block_size;
            const off = i % tables.compact_block_size;

            const a = tables.compact[base];
            if (off == 0) return a;

            // Since we support block_sizes up to 2 * pow10.len - 1, we may need to use 10^(a + b) = 10^a * 10^b.
            const anchor_m: DoubleBacking = (@as(DoubleBacking, a[0]) << W) - @as(DoubleBacking, a[1]);
            const mult: DoubleBacking = if (off < pow10.len) pow10[off] else @as(DoubleBacking, pow10[off / 2]) * pow10[off - off / 2];
            const prod: QuadBacking = @as(QuadBacking, anchor_m) * mult;
            const shift: u8 = @intCast(((4 * W) - @clz(prod)) - (2 * W));

            var m: DoubleBacking = if (shift == 0)
                @truncate(prod)
            else blk: {
                const add = (@as(QuadBacking, 1) << @intCast(shift)) - 1;
                break :blk @truncate((prod + add) >> @intCast(shift));
            };

            const per_word = 32 / @as(usize, tables.compact_correction_bits);
            const corr_word = tables.compact_corrections[i / per_word];
            const corr_shift: u5 = @intCast((i % per_word) * tables.compact_correction_bits);
            const code: DoubleBacking = (corr_word >> corr_shift) & ((1 << tables.compact_correction_bits) - 1);
            const adj = code -% @as(DoubleBacking, tables.compact_correction_bias);

            if (adj != 0) {
                m +%= adj;
                // Normalize so top-bit is always set.
                std.debug.assert(m != 0);
                const lz: std.math.Log2Int(DoubleBacking) = @intCast(@clz(m));
                m <<= lz;
            }

            var hi: Backing = @truncate(m >> W);
            var lo: Backing = @truncate(m);
            if (lo != 0) {
                hi +%= 1;
                lo = 0 -% lo;
            }
            return .{ hi, lo };
        }
        test pow10ScaledCompact {
            if (@hasDecl(tables, "full")) {
                var e: i32 = tables.min;
                while (e <= tables.max) : (e += 1) {
                    const idx: usize = @intCast(e - tables.min);
                    try std.testing.expectEqual(tables.full[idx], pow10ScaledCompact(e));
                }
            }
        }
    };
}
test {
    inline for (.{ f16, f32, f64, f80, f128, c_longdouble }) |F| _ = Engine(F);
}

test "fuzz round-trip" {
    try std.testing.fuzz({}, fuzzRoundTripOne, .{});
}
fn fuzzRoundTripOne(_: void, smith: *std.testing.Smith) !void {
    inline for (.{ f16, f32, f64, f80, f128 }) |F| {
        var buf: [10240]u8 = undefined;
        const U = @Int(.unsigned, @bitSizeOf(F));

        const mode = smith.value(Mode);
        var u = smith.value(U);
        if (F == f80) {
            if ((u >> 64) & 0x7fff != 0) {
                u |= 1 << 63;
            } else {
                u &= ~@as(U, 1 << 63);
            }
        }

        const f: F = @bitCast(u);
        if (!std.math.isFinite(f)) return;
        const s = try render(&buf, f, .{ .mode = mode });
        errdefer std.debug.print("render({s}, 0x{x}, .{t}) = {s}\n", .{ @typeName(F), u, mode, s });
        try std.testing.expectEqual(u, @as(U, @bitCast(try parse(F, s))));
    }
}

test "fuzz parse" {
    try std.testing.fuzz({}, fuzzParseOne, .{});
}
fn fuzzParseOne(_: void, smith: *std.testing.Smith) !void {
    const weighted_bytes = [_]std.testing.Smith.Weight{
        .rangeAtMost(u8, '0', '9', 40),
        .value(u8, '.', 4),
        .value(u8, 'e', 4),
        .value(u8, '-', 2),
        .value(u8, '+', 1),
        .value(u8, 'x', 1),
        .value(u8, 'p', 2),
        .value(u8, '_', 1),
        .rangeAtMost(u8, 'a', 'f', 2),
        .value(u8, 'i', 1),
        .value(u8, 'n', 1),
    };

    var input: [512]u8 = undefined;
    const s = input[0..smith.sliceWeightedBytes(&input, &weighted_bytes)];
    inline for (.{ f16, f32, f64, f80, f128, c_longdouble }) |F| {
        var buf: [10240]u8 = undefined;
        const U = @Int(.unsigned, @bitSizeOf(F));

        if (parse(F, s)) |f| {
            if (std.math.isNan(f)) return;
            const f_bits: U = @bitCast(f);
            const output = try render(&buf, f, .{});
            errdefer std.debug.print(
                \\parse({s}, \"{s}\") = 0x{x}
                \\format = {s}
                \\
            , .{ @typeName(F), s, f_bits, output });
            try std.testing.expectEqual(f_bits, @as(U, @bitCast(try parse(F, s))));
        } else |_| {}
    }
}

const builtin = @import("builtin");

fn expectParse(comptime F: type, bits: @Int(.unsigned, @bitSizeOf(F)), s: []const u8) !void {
    errdefer std.debug.print("parse({s}, {s})\n", .{ @typeName(F), s });
    try std.testing.expectEqual(bits, @as(@TypeOf(bits), @bitCast(try parse(F, s))));
}

fn expectRender(comptime F: type, f: F, expected: []const u8, comptime o: anytype) !void {
    var options: Options = .{};
    inline for (comptime std.meta.fieldNames(@TypeOf(o))) |name| @field(options, name) = @field(o, name);
    errdefer std.debug.print("render({s}, {any}, {any})\n", .{ @typeName(F), f, options });
    var buf: [10240]u8 = undefined;
    const s = try render(&buf, f, options);
    try std.testing.expectEqualStrings(expected, s);
    if (options.precision == null and !std.math.isNan(f)) try std.testing.expectEqual(f, try parse(F, s));
}

test "comptime" {
    comptime {
        var buf: [128]u8 = undefined;
        try std.testing.expectEqual(try parse(comptime_float, "1.234e3"), 1234);
        const s = try render(&buf, @as(comptime_float, 1234), .{});
        try std.testing.expectEqualStrings("1.234e3", s);
    }
}

test "parse errors" {
    inline for (.{ f16, f32, f64, f80, f128, c_longdouble }) |T| {
        inline for (.{
            .{ "", error.InvalidCharacter },
            .{ "+", error.InvalidCharacter },
            .{ ".", error.InvalidCharacter },
            .{ "0x", error.InvalidCharacter },
            .{ "infa", error.InvalidCharacter },
            .{ ".e1", error.InvalidCharacter },
            .{ "1e+", error.InvalidCharacter },
            .{ "0.e", error.InvalidCharacter },
            .{ "1e", error.InvalidCharacter },
            .{ "1x", error.InvalidCharacter },
            .{ "0x1p", error.InvalidCharacter },
            .{ "_1", error.InvalidCharacter },
            .{ "1_", error.InvalidCharacter },
            .{ "1_.5", error.InvalidCharacter },
            .{ "1__2", error.InvalidCharacter },
            .{ "1e_1", error.InvalidCharacter },
        }) |e| try std.testing.expectError(e[1], parse(T, e[0]));
    }
}

test "parse" {
    inline for (.{
        .{ f64, 0x0000000000000000, "0" },
        .{ f64, 0x8000000000000000, "-0" },
        .{ f64, 0x3ff8000000000000, "1.5" },
        .{ f64, 0x3f5426fe718a86d7, "123e-5" },
        .{ f64, 0x39b4484bfeebc2a1, "1.00000000000000017092e-30" },
        .{ f64, 0x4480f0cf064dd592, "1e22" },
        .{ f64, 0x4662eec2eb3869af, "12e30" },
        .{ f64, 0x49b59ffe6f22fd5d, "123456789012345678e30" },
        .{ f64, 0x40c3880020c49ba6, "1_000.000_1e0_1" },
        .{ f64, 0x7ff0000000000000, "1.7976931348623157e380" },
        .{ f64, 0x7ff0000000000000, "1.8e308" },
        .{ f64, 0xfff0000000000000, "-1e400" },
        .{ f64, 0x7ff0000000000000, "1e2147483647999" },
        .{ f64, 0x0000000000000001, "5e-324" },
        .{ f64, 0x0000000000000000, "1e-340" },
        .{ f64, 0x0000000000000000, "1e-400" },
        .{ f64, 0x0000000000000000, "0e9999" },
        .{ f64, 0x0000000000000000, "1.000000000001e-2147483638" },
        .{ f64, 0x7ff0000000000000, "inf" },
        .{ f64, 0xfff0000000000000, "-Infinity" },
        .{ f64, 0x7ff8000000000000, "nAn" },
        .{ f64, 0x43f0000000000000, "0xffffffffffffffff.0p0" },

        .{ f16, 0x7bff, "65504" },
        .{ f16, 0x7c00, "65520" },
        .{ f16, 0x0000, "2.98023223876953125e-8" },
        .{ f32, 0x00800000, "1.17549435e-38" },
        .{ f32, 0x7f7fffff, "3.4028235677973366e38" },
        .{ f80, 0x7ffeffffffffffffffff, "1.189731495357231765e4932" },
        .{ f128, 0x40340000000000000800000000000000, "9007199254740993.0" },
        .{ f128, 0x7ffeffffffffffffffffffffffffffff, "1.189731495357231765085759326628007e4932", .{} },
        .{ f128, 0x403efffffffffffffffe000000000000, "0xffffffffffffffff.0p0" },
    }) |e| try expectParse(e[0], e[1], e[2]);
}

test "parse f16 subnormal ties" {
    inline for (.{
        .{ f16, 0x0000, "0.0000000298023223876953125" },
        .{ f16, 0x0002, "0.0000001490116119384765625" },
        .{ f16, 0x0004, "0.0000002682209014892578125" },
        .{ f16, 0x0006, "0.0000003874301910400390625" },
        .{ f16, 0x000C, "0.0000007450580596923828125" },
        .{ f16, 0x0010, "0.0000009834766387939453125" },
        .{ f16, 0x8000, "-0.0000000298023223876953125" },
        .{ f16, 0x8002, "-0.0000001490116119384765625" },
        .{ f16, 0x8004, "-0.0000002682209014892578125" },
        .{ f16, 0x8006, "-0.0000003874301910400390625" },
    }) |e| try expectParse(e[0], e[1], e[2]);
}

test "parse trailing data" {
    inline for (.{
        .{ f64, 0x45f8ee90ff6c373e, "123456789012345678901234567890" },
        .{ f64, 0x3a239000987328e8, "0.0000000000000000000000000001234567890123456789" },
        .{ f64, 0x3ff0000000000000, "1.00000000000000000000000001" },
        .{ f64, 0x4340000000000001, "9007199254740993.000000000000001" },
        .{ f64, 0x4340000000000000, "9007199254740993.0000000000000000" },
        .{ f64, 0x4340000000000000, "9007199254740992.99999999999999999999" },
        .{ f64, 0x3f70000000000002, "0.0039062500000000013010426069826053208089433610439300537109375" },
        .{ f64, 0x44b52d02c7e14af6, "9.99999999999999999999999e22" },
        .{ f64, 0x44b52d02c7e14af7, "1.00000000000000000000001e23" },
        .{ f64, 0x44b52d02c7e14af6, "1.00000000000000000000000e23" },
        .{ f64, 0x7ff0000000000000, "94383877092204041941e301" },

        .{ f16, 0x6801, "2049.000000000000000000001" },
        .{ f32, 0x4b800001, "16777217.00000000000000000001" },
        .{ f80, 0x403f8000000000000001, "18446744073709551617.00000000000000000001" },
        .{ f128, 0x40700000000000000000000000000001, "10384593717069655257060992658440193.000001" },
    }) |e| try expectParse(e[0], e[1], e[2]);
}

test "parse largest halfway" {
    var h = try std.math.big.int.Managed.initSet(std.testing.allocator, (1 << 114) - 3);
    defer h.deinit();
    try h.shiftLeft(&h, 16270);
    const s = try h.toString(std.testing.allocator, 10, .lower);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqual(@as(u128, 0x7ffe_ffff_ffff_ffff_ffff_ffff_ffff_fffe), @as(u128, @bitCast(try parse(f128, s))));
}

test "parse hex" {
    inline for (.{
        .{ f64, 0x3ff0000000000000, "0x1p0" },
        .{ f64, 0xc008000000000000, "-0x1.8p1" },
        .{ f64, 0x3ff0000000000000, "0x1_0p-4" },
        .{ f64, 0x0000000000000001, "0x1p-1074" },
        .{ f64, 0x0000000000000000, "0x1p-1075" },
        .{ f64, 0x7ff0000000000000, "0x1.fffffffffffffff8p1023" },
        .{ f64, 0x7ff0000000000000, "0x1p999999999999" },
        .{ f64, 0x3ff0000000000000, "0x1.000000000000000080000001p0" },

        .{ f16, 0x0001, "0x1p-24" },
        .{ f32, 0x3f800000, "0x1.000001p0" },
        .{ f80, 0x000000000000000000000001, "0x1p-16445" },
        .{ f128, 0x3ffeedcb34a235253948765432134675, "0x1.edcb34a235253948765432134674fp-1" },
    }) |e| try expectParse(e[0], e[1], e[2]);
}

test "format shortest" {
    inline for (.{
        .{ f64, 0, "0e0", .{} },
        .{ f64, -0.0, "-0e0", .{} },
        .{ f64, 0, "0", .{ .mode = .decimal } },
        .{ f64, std.math.inf(f64), "inf", .{} },
        .{ f64, -std.math.inf(f64), "-inf", .{} },
        .{ f64, std.math.nan(f64), "nan", .{} },
        .{ f64, std.math.inf(f64), "INF", .{ .case = .upper } },
        .{ f64, std.math.nan(f64), "NAN", .{ .case = .upper } },
        .{ f64, 1, "1e0", .{} },
        .{ f64, -1.5, "-1.5e0", .{} },
        .{ f64, 2, "2e0", .{} },
        .{ f64, 1e23, "1e23", .{} },
        .{ f64, 123456789, "1.23456789e8", .{} },
        .{ f64, 9007199254740992, "9.007199254740992e15", .{} },
        .{ f64, 5e-324, "5e-324", .{} },
        .{ f64, 2.2250738585072014e-308, "2.2250738585072014e-308", .{} },
        .{ f64, 1.7976931348623157e308, "1.7976931348623157e308", .{} },
        .{ f64, 0.001, "0.001", .{ .mode = .decimal } },
        .{ f64, 0.3, "0.3", .{ .mode = .decimal } },
        .{ f64, 123.456, "123.456", .{ .mode = .decimal } },
        .{ f64, 1e21, "1000000000000000000000", .{ .mode = .decimal } },

        .{ f16, std.math.floatMax(f16), "6.55e4", .{} },
        .{ f32, std.math.floatMax(f32), "3.4028235e38", .{} },
        .{ f64, std.math.floatMax(f64), "1.7976931348623157e308", .{} },
        .{ f80, std.math.floatMax(f80), "1.189731495357231765e4932", .{} },
        .{ f128, std.math.floatMax(f128), "1.189731495357231765085759326628007e4932", .{} },
    }) |e| try expectRender(e[0], e[1], e[2], e[3]);
}

test "format precision 0 value" {
    inline for (.{
        .{ f64, 0, "0", .{ .precision = 0, .mode = .decimal } },
        .{ f64, 0, "0.0", .{ .precision = 1, .mode = .decimal } },
        .{ f64, 0, "0.000", .{ .precision = 3, .mode = .decimal } },
        .{ f64, 0, "0.0000e0", .{ .precision = 4, .mode = .scientific } },
        .{ f64, 0, "0x0.00000p0", .{ .precision = 5, .mode = .hex } },
    }) |e| try expectRender(e[0], e[1], e[2], e[3]);
}

test "format precision" {
    inline for (.{
        .{ f64, 1.5, "2e0", .{ .precision = 0 } },
        .{ f64, 2.5, "2e0", .{ .precision = 0 } },
        .{ f64, 9.99, "1.0e1", .{ .precision = 1 } },
        .{ f64, 0.1, "0.100", .{ .precision = 3, .mode = .decimal } },
        .{ f64, 0.1, "1.000000000000000056e-1", .{ .precision = 18 } },
        .{ f64, 1e23, "9.999999999999999161139200000000000000000e22", .{ .precision = 39 } },
        .{ f64, 0x1.52p-17, "1.007318496704101562e-5", .{ .precision = 18 } },
        .{ f64, 0x1.56p-17, "1.019239425659179688e-5", .{ .precision = 18 } },
        .{ f64, 0x1.0286p92, "5.000570537108461753e27", .{ .precision = 18 } },
        .{ f64, 0.1, "0.100000000000000005551115", .{ .precision = 24, .mode = .decimal } },
        .{ f64, 123.456, "123.456000000000003069544618", .{ .precision = 24, .mode = .decimal } },
        .{ f64, 1e23, "99999999999999991611392.0000000000000000000", .{ .precision = 19, .mode = .decimal } },

        .{ f16, 0.1, "9.99755859375000000000e-2", .{ .precision = 20 } },
        .{ f32, 0.1, "1.00000e-1", .{ .precision = 5 } },
        .{ f80, 0.1, "1.0000000000000000000135525271560688054251e-1", .{ .precision = 40 } },
        .{ f128, @as(f128, @bitCast(@as(u128, 0x7343ea6e08d7bf1a00efa81db6e05df4))), "1.0000000000000000000000000000000000000e3951", .{ .precision = 37 } },
    }) |e| try expectRender(e[0], e[1], e[2], e[3]);
}

test "format precision buffer size" {
    var buf: [min_buffer_size]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, render(&buf, @as(f64, 0.1), .{ .precision = 100 }));
    try std.testing.expectError(error.BufferTooSmall, render(&buf, @as(f64, 0.1), .{ .precision = 100, .mode = .hex }));
}

test "format hex" {
    inline for (.{
        .{ f64, 0, "0x0p0", .{ .mode = .hex } },
        .{ f64, 1, "0x1p0", .{ .mode = .hex } },
        .{ f64, 0.1, "0x1.999999999999Ap-4", .{ .mode = .hex, .case = .upper } },
        .{ f64, 5e-324, "0x1p-1074", .{ .mode = .hex } },
        .{ f64, 0.1, "0x1.99ap-4", .{ .mode = .hex, .precision = 3 } },
        .{ f64, 1.9375, "0x1p1", .{ .mode = .hex, .precision = 0 } },
        .{ f64, 1, "0x1.0000p0", .{ .mode = .hex, .precision = 4 } },

        .{ f16, std.math.floatMax(f16), "0x1.ffcp15", .{ .mode = .hex } },
        .{ f32, 0.1, "0x1.99999ap-4", .{ .mode = .hex } },
        .{ f80, 0.1, "0x1.999999999999999ap-4", .{ .mode = .hex } },
        .{ f128, 0.1, "0x1.999999999999999999999999999ap-4", .{ .mode = .hex } },
    }) |e| try expectRender(e[0], e[1], e[2], e[3]);
}

test "format f80 pseudo-denormal" {
    var buf: [128]u8 = undefined;
    const s = try render(&buf, @as(f80, @bitCast(@as(u80, 0x0000_8000_0000_0000_0000))), .{});
    try std.testing.expectEqualStrings("3.3621031431120935063e-4932", s);
}

test "format f80 unnormal signed" {
    var buf: [128]u8 = undefined;
    const s = try render(&buf, @as(f80, @bitCast(@as(u80, 0x3fff_4000_0000_0000_0000))), .{});
    try std.testing.expect(s[0] != '-');
}

test "format historic bugs" {
    inline for (.{
        .{ f64, @as(f64, @bitCast(@as(u64, 0x3fd3333333333334))), "0.3000000000000000444089209850062616169452667236328125", .{ .mode = .decimal, .precision = 52 } },
        .{ f16, 3.1415926535, "3.140625", .{ .mode = .decimal, .precision = 6 } },
        .{ f64, 123.1, "123.099999999999994315658113919198513031005859375" ++ @as([299]u8, @splat('0')), .{ .mode = .decimal, .precision = 344 } },
        .{ f80, -2.109808898695963e16, "-2.109808898695963e16", .{} },
    }) |e| try expectRender(e[0], e[1], e[2], e[3]);
}
