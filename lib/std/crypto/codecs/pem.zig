//! PEM encoding

const std = @import("std");
const math = std.math;
const mem = std.mem;
const base64 = std.crypto.codecs.base64;
const EncodingError = std.crypto.errors.EncodingError;
const Writer = std.Io.Writer;

const whitespace = &std.ascii.whitespace;
const decoder = base64.decoderWithIgnore(whitespace) catch unreachable;

const line_length = 64;
const bytes_per_line = line_length / 4 * 3;

pub fn Block(comptime Label: type) type {
    return struct {
        label: Label,
        data: []const u8,
    };
}

/// Decodes the first block labeled with a tag name of `Label`.
/// The data must fit in `out`.
pub fn decode(comptime Label: type, out: []u8, text: []const u8) (EncodingError || error{NoSpaceLeft})!Block(Label) {
    const label, const body = try find(Label, text);
    const data = decoder.decode(out, body, .standard) catch |err| switch (err) {
        error.NoSpaceLeft => return error.NoSpaceLeft,
        error.InvalidCharacter, error.InvalidPadding => return error.InvalidEncoding,
    };
    return .{ .label = label, .data = data };
}

fn find(comptime Label: type, text: []const u8) EncodingError!struct { Label, []const u8 } {
    var lines = mem.splitAny(u8, text, "\r\n");
    const label: Label = while (lines.next()) |line| {
        const rest = mem.cutPrefix(u8, line, "-----BEGIN ") orelse continue;
        const name = mem.cutSuffix(u8, mem.trimEnd(u8, rest, whitespace), "-----") orelse continue;
        if (std.meta.stringToEnum(Label, name)) |label| break label;
    } else return error.InvalidEncoding;

    const body_start = lines.index orelse return error.InvalidEncoding;
    while (lines.index) |line_start| {
        const line = mem.trimStart(u8, lines.next().?, whitespace);
        if (!mem.startsWith(u8, line, "-----")) continue;
        const rest = mem.cutPrefix(u8, line, "-----END ") orelse return error.InvalidEncoding;
        const name = mem.cutSuffix(u8, mem.trimEnd(u8, rest, whitespace), "-----") orelse return error.InvalidEncoding;
        if (!mem.eql(u8, name, @tagName(label))) return error.InvalidEncoding;
        return .{ label, text[body_start..line_start] };
    }
    return error.InvalidEncoding;
}

/// Returns the length of a block written by encode().
pub fn encodedLen(label: anytype, data_length: usize) usize {
    const name = @tagName(label);
    const begin_length = "-----BEGIN ".len + name.len + "-----\n".len;
    const end_length = "-----END ".len + name.len + "-----\n".len;
    const line_count = math.divCeil(usize, data_length, bytes_per_line) catch unreachable;
    return begin_length + base64.encodedLen(data_length, .standard) + line_count + end_length;
}

/// Encodes `data` as a block with 64-character lines.
/// `out` must be at least `encodedLen(label, data.len)` bytes long.
pub fn encode(out: []u8, label: anytype, data: []const u8) []u8 {
    var w: Writer = .fixed(out);
    encodeTo(&w, label, data) catch unreachable;
    return w.buffered();
}

/// Encodes `data` to a Writer.
pub fn encodeTo(w: *Writer, label: anytype, data: []const u8) Writer.Error!void {
    var line: [line_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &line);

    try w.print("-----BEGIN {t}-----\n", .{label});
    var rest = data;
    while (rest.len > 0) {
        const chunk = rest[0..@min(rest.len, bytes_per_line)];
        rest = rest[chunk.len..];
        try w.print("{s}\n", .{base64.encode(&line, chunk, .standard) catch unreachable});
    }
    try w.print("-----END {t}-----\n", .{label});
}

const testing = std.testing;

test "encode and decode" {
    const Label = enum { @"PRIVATE KEY", @"PUBLIC KEY" };
    var data: [100]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 37);

    for ([_]usize{ 0, 1, 2, 3, 47, 48, 49, 96, 100 }) |len| {
        var buf: [256]u8 = undefined;
        const text = encode(&buf, .@"PUBLIC KEY", data[0..len]);
        try testing.expectEqual(encodedLen(.@"PUBLIC KEY", len), text.len);

        var out: [100]u8 = undefined;
        const block = try decode(Label, &out, text);
        try testing.expectEqual(.@"PUBLIC KEY", block.label);
        try testing.expectEqualSlices(u8, data[0..len], block.data);
        var again: [256]u8 = undefined;
        try testing.expectEqualStrings(text, encode(&again, block.label, block.data));
        if (len > 0) try testing.expectError(error.NoSpaceLeft, decode(Label, out[0 .. len - 1], text));
    }
}

test encode {
    const expected = "-----BEGIN CERTIFICATE-----\nAAECAw==\n-----END CERTIFICATE-----\n";
    var buf: [expected.len]u8 = undefined;
    try testing.expectEqualStrings(expected, encode(&buf, .CERTIFICATE, &.{ 0, 1, 2, 3 }));

    var short: Writer = .fixed(buf[0 .. expected.len - 1]);
    try testing.expectError(error.WriteFailed, encodeTo(&short, .CERTIFICATE, &.{ 0, 1, 2, 3 }));
}

test decode {
    const Label = enum { CERTIFICATE, @"X509 CRL" };
    const text =
        "Explanatory text\n" ++
        "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n" ++
        "   -----BEGIN CERTIFICATE-----\n" ++
        "-----BEGIN CERTIFICATE-----x\n" ++
        "-----BEGIN CERTIFICATE----- \t\r\n AAEC\r\n  AwQF\r\n-----END CERTIFICATE-----\r\n" ++
        "-----BEGIN X509 CRL-----\nAAAA\n-----END X509 CRL-----\n";
    var out: [6]u8 = undefined;
    const block = try decode(Label, &out, text);
    try testing.expectEqual(.CERTIFICATE, block.label);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5 }, block.data);
    try testing.expectEqual(.@"X509 CRL", (try decode(enum { @"X509 CRL" }, &out, text)).label);
    try testing.expectEqual(.CERTIFICATE, (try decode(Label, &out, "-----BEGIN CERTIFICATE-----\rAAAA\r-----END CERTIFICATE-----")).label);

    const invalid = [_][]const u8{
        "",
        "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n",
        "-----BEGIN CERTIFICATE-----AAAA\n-----END CERTIFICATE-----\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END X509 CRL-----\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE----- x\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE--\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END \nCERTIFICATE-----\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END\nCERTIFICATE-----\n-----END CERTIFICATE-----\n",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
        "-----BEGIN CERTIFICATE-----",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END X509 CRL-----\n-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
    };
    for (invalid) |input| try testing.expectError(error.InvalidEncoding, decode(Label, &out, input));
}
