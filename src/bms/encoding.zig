const std = @import("std");
const tables = @import("enc_tables.zig");

pub const Encoding = enum { utf8, utf16le, utf16be, euckr, sjis };

fn cp932At(lead: u8, trail: u8) u16 {
    if (lead < 0x81 or lead > 0xFC or trail < 0x40 or trail > 0xFC) return 0;
    return tables.cp932[@as(usize, lead - 0x81) * (0xFC - 0x40 + 1) + (trail - 0x40)];
}

fn cp949At(lead: u8, trail: u8) u16 {
    if (lead < 0x81 or lead > 0xFE or trail < 0x41 or trail > 0xFE) return 0;
    return tables.cp949[@as(usize, lead - 0x81) * (0xFE - 0x41 + 1) + (trail - 0x41)];
}

fn firstNonAscii(bytes: []const u8) usize {
    var i: usize = 0;
    const V = @Vector(16, u8);
    const hi: V = @splat(0x80);
    while (i + 16 <= bytes.len) {
        const chunk: V = bytes[i..][0..16].*;
        const mask: u16 = @bitCast(chunk >= hi);
        if (mask != 0) return i + @ctz(mask);
        i += 16;
    }
    while (i < bytes.len and bytes[i] < 0x80) i += 1;
    return i;
}

fn isStrictEucKr(bytes: []const u8, truncated: bool) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        i += firstNonAscii(bytes[i..]);
        if (i >= bytes.len) return true;
        if (i + 1 >= bytes.len) return truncated; // a truncated sample may cut a character in half
        const c = bytes[i];
        const t = bytes[i + 1];
        if (c < 0xA1 or c > 0xFE or t < 0xA1 or t > 0xFE or cp949At(c, t) == 0) return false;
        i += 2;
    }
    return true;
}

/// beatoraja's order (EUC-KR before MS932), after UTF-8, which legacy text almost never passes as.
pub fn detect(bytes: []const u8) Encoding {
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) return .utf8;
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) return .utf16le;
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) return .utf16be;
    const sample = bytes[0..@min(bytes.len, 64 * 1024)];
    const first = firstNonAscii(sample);
    if (first == sample.len) return .utf8;
    var end = sample.len;
    // a truncated sample may split a UTF-8 sequence
    if (sample.len < bytes.len) {
        var back: usize = 0;
        while (back < 3 and end > first and sample[end - 1] & 0xC0 == 0x80) : (back += 1) end -= 1;
        if (end > first and sample[end - 1] >= 0xC0) end -= 1;
    }
    if (std.unicode.utf8ValidateSlice(sample[first..end])) return .utf8;
    if (isStrictEucKr(sample[first..], sample.len < bytes.len)) return .euckr;
    return .sjis;
}

pub fn toUtf8(gpa: std.mem.Allocator, bytes: []const u8, enc: Encoding) ![]u8 {
    switch (enc) {
        .utf8 => {
            const src = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
            const first = firstNonAscii(src);
            if (first == src.len or std.unicode.utf8ValidateSlice(src[first..])) return gpa.dupe(u8, src);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.ensureTotalCapacity(gpa, src.len);
            out.appendSliceAssumeCapacity(src[0..first]);
            var i: usize = first;
            while (i < src.len) {
                const run_start = i;
                while (i < src.len) {
                    if (src[i] < 0x80) {
                        i += firstNonAscii(src[i..]);
                        continue;
                    }
                    const n = std.unicode.utf8ByteSequenceLength(src[i]) catch break;
                    if (i + n > src.len or !std.unicode.utf8ValidateSlice(src[i .. i + n])) break;
                    i += n;
                }
                if (i > run_start) try out.appendSlice(gpa, src[run_start..i]);
                if (i < src.len) {
                    try out.appendSlice(gpa, "\xEF\xBF\xBD");
                    i += 1;
                }
            }
            return out.toOwnedSlice(gpa);
        },
        .utf16le, .utf16be => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.ensureTotalCapacity(gpa, bytes.len);
            var i: usize = 2;
            while (i + 1 < bytes.len) : (i += 2) {
                const u: u21 = if (enc == .utf16le)
                    @as(u21, bytes[i]) | (@as(u21, bytes[i + 1]) << 8)
                else
                    (@as(u21, bytes[i]) << 8) | bytes[i + 1];
                if (u >= 0xD800 and u < 0xDC00 and i + 3 < bytes.len) {
                    const v: u21 = if (enc == .utf16le)
                        @as(u21, bytes[i + 2]) | (@as(u21, bytes[i + 3]) << 8)
                    else
                        (@as(u21, bytes[i + 2]) << 8) | bytes[i + 3];
                    if (v >= 0xDC00 and v < 0xE000) {
                        try appendCp(&out, gpa, 0x10000 + ((u - 0xD800) << 10) + (v - 0xDC00));
                        i += 2;
                        continue;
                    }
                }
                try appendCp(&out, gpa, if (u >= 0xD800 and u < 0xE000) 0xFFFD else u);
            }
            return out.toOwnedSlice(gpa);
        },
        .euckr, .sjis => {
            const first = firstNonAscii(bytes);
            if (first == bytes.len) return gpa.dupe(u8, bytes);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.ensureTotalCapacity(gpa, bytes.len + 16);
            out.appendSliceAssumeCapacity(bytes[0..first]);
            var i: usize = first;
            while (i < bytes.len) {
                const c = bytes[i];
                if (c < 0x80) {
                    const run = firstNonAscii(bytes[i..]);
                    try out.appendSlice(gpa, bytes[i .. i + run]);
                    i += run;
                } else if (enc == .sjis and c >= 0xA1 and c <= 0xDF) {
                    try appendCp(&out, gpa, 0xFF61 + @as(u21, c - 0xA1)); // half-width katakana
                    i += 1;
                } else if (i + 1 < bytes.len) {
                    const u = if (enc == .sjis) cp932At(c, bytes[i + 1]) else cp949At(c, bytes[i + 1]);
                    if (u != 0) {
                        try appendCp(&out, gpa, u);
                        i += 2;
                    } else {
                        try out.appendSlice(gpa, "\xEF\xBF\xBD");
                        i += 1;
                    }
                } else {
                    try out.appendSlice(gpa, "\xEF\xBF\xBD");
                    i += 1;
                }
            }
            return out.toOwnedSlice(gpa);
        },
    }
}

fn appendCp(out: *std.ArrayList(u8), gpa: std.mem.Allocator, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try out.appendSlice(gpa, buf[0..n]);
}

test "detect and decode" {
    const gpa = std.testing.allocator;
    // "テスト" in Shift-JIS
    const sjis = "\x83\x65\x83\x58\x83\x67";
    try std.testing.expectEqual(Encoding.sjis, detect(sjis));
    const a = try toUtf8(gpa, sjis, .sjis);
    defer gpa.free(a);
    try std.testing.expectEqualStrings("テスト", a);
    // "한글" in EUC-KR
    const euc = "\xC7\xD1\xB1\xDB";
    try std.testing.expectEqual(Encoding.euckr, detect(euc));
    const b = try toUtf8(gpa, euc, .euckr);
    defer gpa.free(b);
    try std.testing.expectEqualStrings("한글", b);
    try std.testing.expectEqual(Encoding.utf8, detect("한글 テスト"));
    // Un-truncated text ending with a single half-width katakana byte is Shift-JIS, not EUC-KR.
    const hw = "#TITLE TEST\xB1";
    try std.testing.expectEqual(Encoding.sjis, detect(hw));
    const c = try toUtf8(gpa, hw, .sjis);
    defer gpa.free(c);
    try std.testing.expectEqualStrings("#TITLE TESTｱ", c);

    // Pure ASCII and mixed SIMD-straddling runs (>16 bytes) across UTF-8, SJIS, EUC-KR, and invalid UTF-8.
    const long_ascii = "#00111:0102030405060708090A0B0C0D0E0F10\r\n";
    for ([_]Encoding{ .utf8, .sjis, .euckr }) |enc| {
        const out = try toUtf8(gpa, long_ascii, enc);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(long_ascii, out);
    }
    const mixed_sjis = "0123456789abcdef\x83\x65\x83\x58\x83\x67" ++ "0123456789abcdef";
    const ms = try toUtf8(gpa, mixed_sjis, .sjis);
    defer gpa.free(ms);
    try std.testing.expectEqualStrings("0123456789abcdefテスト0123456789abcdef", ms);
    const bad_utf8 = "0123456789abcdef\xFFvalid\x80end";
    const bu = try toUtf8(gpa, bad_utf8, .utf8);
    defer gpa.free(bu);
    try std.testing.expectEqualStrings("0123456789abcdef\xEF\xBF\xBDvalid\xEF\xBF\xBDend", bu);
}
