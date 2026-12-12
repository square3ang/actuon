const std = @import("std");
const decode = @import("decode.zig");

pub const Sfx = enum { move, adjust, confirm, back, start, clear, fail };

pub fn loadSfx(al: std.mem.Allocator, which: Sfx, rate_hz: u32) ![]f32 {
    switch (which) {
        inline else => |sound| {
            const name = @tagName(sound) ++ ".flac";
            return (try decode.decode(al, @embedFile(name), name, rate_hz, null)).data;
        },
    }
}

pub fn loadBgm(al: std.mem.Allocator, rate_hz: u32) ![]f32 {
    return (try decode.decode(al, @embedFile("menu_music"), "select.ogg", rate_hz, null)).data;
}

test "menu effects start promptly and end at silence" {
    const al = std.testing.allocator;
    for (std.enums.values(Sfx)) |which| {
        const buf = try loadSfx(al, which, 48000);
        defer al.free(buf);
        var peak: f32 = 0;
        for (buf) |s| peak = @max(peak, @abs(s));
        try std.testing.expect(peak > 0.15 and peak < 0.6);
        var attack: f32 = 0;
        for (buf[0 .. 480 * 2]) |s| attack = @max(attack, @abs(s));
        try std.testing.expect(attack > 0.01);
        for (buf[buf.len - 2 ..]) |s| try std.testing.expect(@abs(s) < 0.001);
    }
}

test "menu music loops after 64 beats at 126 BPM at either device rate" {
    for ([_]u32{ 44100, 48000 }) |rate| {
        const al = std.testing.allocator;
        const bgm = try loadBgm(al, rate);
        defer al.free(bgm);
        try std.testing.expectEqual(std.math.divCeil(usize, rate * 60 * 64, 126) catch unreachable, bgm.len / 2);
        var peak: f32 = 0;
        for (bgm) |s| peak = @max(peak, @abs(s));
        try std.testing.expect(peak > 0.4 and peak < 0.65);
        for (0..2) |ch| try std.testing.expect(@abs(bgm[ch] - bgm[bgm.len - 2 + ch]) < 0.02);
    }
}
