//! Practice plays are never recorded.
const std = @import("std");
const c = @import("c");
const core = @import("actuon_core");
const gfx = @import("gfx.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const config = @import("../game/config.zig");
const session_mod = @import("../game/session.zig");
const db_mod = @import("../db/db.zig");
const select = @import("select.zig");
const testing = @import("testing.zig");
const App = @import("app.zig").App;

const step_ms = 1000;
const row_count = 5;

pub const State = struct {
    open: bool = false,
    opened_at: u64 = 0,
    row: u8 = 0,
    sha256: [64]u8 = @splat(0),
    length_ms: i64 = 0,
    start_ms: i64 = 0,
    end_ms: i64 = 0,
    freq: u32 = 100,
    /// Percent; 0 keeps the chart's own.
    judgerank: i32 = 0,
};

pub fn open(a: *App, song: db_mod.Song) void {
    const p = &a.practice;
    if (!std.mem.eql(u8, &p.sha256, song.sha256)) {
        p.* = .{ .length_ms = @max(song.length_ms, 0), .end_ms = @max(song.length_ms, 0) };
        if (song.sha256.len == p.sha256.len) @memcpy(&p.sha256, song.sha256);
    }
    p.open = true;
    p.opened_at = c.SDL_GetTicks();
    p.row = 0;
}

fn adjust(a: *App, dir: i32) void {
    const p = &a.practice;
    const d: i64 = dir;
    switch (p.row) {
        0 => p.start_ms = std.math.clamp(p.start_ms + d * step_ms, 0, @max(p.end_ms - step_ms, 0)),
        1 => p.end_ms = std.math.clamp(p.end_ms + d * step_ms, @min(p.start_ms + step_ms, p.length_ms), p.length_ms),
        2 => p.freq = @intCast(std.math.clamp(@as(i32, @intCast(p.freq)) + dir * 5, session_mod.Practice.min_freq, session_mod.Practice.max_freq)),
        3 => a.cfg.gauge_type = select.cycle(a.cfg.gauge_type, select.gauge_names.len, dir),
        else => p.judgerank = std.math.clamp(p.judgerank + dir * 5, 0, 200),
    }
    a.sfx(.adjust);
}

pub fn params(p: *const State) session_mod.Practice {
    // Through the end of that millisecond: the chart's length was cut down to it, and its last note may be just past.
    return .{ .start_us = p.start_ms * 1000, .end_us = p.end_ms * 1000 + 999, .freq = p.freq, .judgerank = p.judgerank };
}

pub fn key(a: *App, sc: u32) void {
    const p = &a.practice;
    switch (sc) {
        c.SDL_SCANCODE_ESCAPE => {
            p.open = false;
            a.sfx(.back);
        },
        c.SDL_SCANCODE_UP => p.row = (p.row + row_count - 1) % row_count,
        c.SDL_SCANCODE_DOWN => p.row = (p.row + 1) % row_count,
        c.SDL_SCANCODE_LEFT => adjust(a, -1),
        c.SDL_SCANCODE_RIGHT => adjust(a, 1),
        c.SDL_SCANCODE_RETURN => {
            p.open = false;
            select.startPractice(a, params(p));
        },
        else => {},
    }
}

fn clock(buf: []u8, ms: i64) []const u8 {
    const s: u64 = @intCast(@divTrunc(ms, 1000));
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "";
}

pub fn draw(a: *App) void {
    const p = &a.practice;
    if (!p.open) return;
    const g = &a.g;
    const u = g.h / 720;
    const w = 460 * u;
    const row_h = 52 * u;
    const h = 140 * u + row_h * row_count;
    const since = c.SDL_GetTicks() - p.opened_at;
    const x = (g.w - w) / 2;
    const y = (g.h - h) / 2 + (1 - gfx.space(since)) * 32 * u;
    g.rect(0, 0, g.w, g.h, gfx.well.alpha(@intFromFloat(180 * gfx.fade(since))));
    g.round(x, y, w, h, 28 * u, gfx.plate);
    _ = g.text(tr("PRACTICE"), x + 32 * u, y + 24 * u, g.scaled(32), gfx.white);
    var bufs: [row_count][32]u8 = undefined;
    const labels = [row_count][]const u8{ tr("START"), tr("END"), tr("Speed"), tr("Gauge"), tr("Judge") };
    const judge: []const u8 = if (p.judgerank == 0) tr("CHART") else std.fmt.bufPrint(&bufs[4], "{d}%", .{p.judgerank}) catch "";
    const values = [row_count][]const u8{
        clock(&bufs[0], p.start_ms),
        clock(&bufs[1], p.end_ms),
        std.fmt.bufPrint(&bufs[2], "{d}%", .{p.freq}) catch "",
        select.gauge_names[a.cfg.gauge_type],
        judge,
    };
    for (labels, values, 0..) |label, value, i| {
        const ry = y + 80 * u + @as(f32, @floatFromInt(i)) * row_h;
        const on = i == p.row;
        if (on) g.round(x + 18 * u, ry, w - 36 * u, row_h - 4 * u, 16 * u, gfx.slab);
        _ = g.text(label, x + 34 * u, ry + 13 * u, g.scaled(17), if (on) gfx.white else gfx.dim);
        g.textRight(value, x + w - 34 * u, ry + 11 * u, g.scaled(20), if (on) gfx.sky else gfx.white);
    }
    g.textCentered(tr("Left and right change a value. Enter starts."), x + w / 2, y + h - 40 * u, g.scaled(15), gfx.dim);
}

test "the default range keeps a last note past the whole millisecond" {
    const p = params(&.{ .end_ms = 12_345 });
    try std.testing.expect(p.end_us >= 12_345_678);
}

test "practice times show two unsigned second digits" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1:05", clock(&buf, 65_900));
}

test "a section stays at least a second long and inside the chart" {
    const a = try testing.open();
    defer testing.close(a);
    a.practice = .{ .open = true, .length_ms = 10_000, .end_ms = 10_000 };
    for (0..30) |_| key(a, c.SDL_SCANCODE_RIGHT);
    try std.testing.expectEqual(@as(i64, 9000), a.practice.start_ms);
    a.practice.row = 1;
    for (0..30) |_| key(a, c.SDL_SCANCODE_LEFT);
    try std.testing.expectEqual(@as(i64, 10_000), a.practice.end_ms);
    a.practice.row = 2;
    for (0..100) |_| key(a, c.SDL_SCANCODE_LEFT);
    try std.testing.expectEqual(session_mod.Practice.min_freq, @as(i32, @intCast(a.practice.freq)));
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expect(!a.practice.open);
}
