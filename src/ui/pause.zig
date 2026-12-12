//! Resuming counts down so the chart does not restart under the player's hands.
const std = @import("std");
const c = @import("c");
const gfx = @import("gfx.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const testing = @import("testing.zig");
const App = @import("app.zig").App;

const count_ms: u64 = 3000;

const Action = enum { resume_play, retry, quit };

pub const State = struct {
    open: bool = false,
    opened_at: u64 = 0,
    closing_at: ?u64 = null,
    sel: u8 = 0,
    last_mx: f32 = -1,
    last_my: f32 = -1,
};

pub fn open(a: *App) void {
    a.pause = .{ .open = true, .opened_at = c.SDL_GetTicks(), .last_mx = a.g.mx, .last_my = a.g.my };
    a.session.?.setPaused(true);
    a.sfx(.back);
}

fn startClosing(a: *App) void {
    a.pause.closing_at = c.SDL_GetTicks();
}

/// A course's retry would lose the stages before this one, and a versus round's would be a second try.
fn canRetry(a: *const App) bool {
    return a.course == null and !a.versus.in_round;
}

fn itemCount(a: *const App) u8 {
    return if (canRetry(a)) 3 else 2;
}

fn actionOf(a: *const App, i: u8) Action {
    return if (!canRetry(a) and i == 1) .quit else @fromBackingInt(@intCast(i));
}

fn activate(a: *App, act: Action) void {
    a.sfx(if (act == .quit) .back else .confirm);
    switch (act) {
        .resume_play => startClosing(a),
        .retry => a.retryPlay(),
        .quit => {
            const s = a.session.?;
            a.finishPlay(s.snapshot(), false);
        },
    }
}

pub fn key(a: *App, sc: u32) void {
    const p = &a.pause;
    if (p.closing_at != null) {
        if (sc == c.SDL_SCANCODE_ESCAPE) {
            p.closing_at = null;
            p.opened_at = c.SDL_GetTicks();
            a.sfx(.back);
        }
        return;
    }
    const n = itemCount(a);
    switch (sc) {
        c.SDL_SCANCODE_ESCAPE => {
            a.sfx(.back);
            startClosing(a);
        },
        c.SDL_SCANCODE_UP => {
            p.sel = (p.sel + n - 1) % n;
            a.sfx(.move);
        },
        c.SDL_SCANCODE_DOWN => {
            p.sel = (p.sel + 1) % n;
            a.sfx(.move);
        },
        c.SDL_SCANCODE_RETURN, c.SDL_SCANCODE_SPACE => activate(a, actionOf(a, p.sel)),
        else => {},
    }
}

/// The session may be gone afterwards, when a menu click ended it.
pub fn tick(a: *App) void {
    const p = &a.pause;
    const g = &a.g;
    const now = c.SDL_GetTicks();
    const u = g.h / 720;
    const cx = g.w / 2;
    const cy = g.h / 2;
    if (p.closing_at) |at| {
        const left = count_ms -| (now - at);
        if (left == 0) {
            a.session.?.setPaused(false);
            p.open = false;
            return;
        }
        g.rect(0, 0, g.w, g.h, gfx.well.alpha(@intFromFloat(180 * (1 - gfx.fade(now - at)))));
        g.disc(cx, cy, 52 * u, gfx.plate);
        const top = -std.math.pi * 0.5;
        g.ring(cx, cy, 52 * u, 4 * u, top, top + std.math.tau * @as(f32, @floatFromInt(left)) / count_ms, gfx.accent);
        const digit = [_]u8{'1' + @as(u8, @intCast((left - 1) * 3 / count_ms))};
        g.textCentered(&digit, cx, cy - 32 * u, g.scaled(56), gfx.white);
        return;
    }
    const since = now - p.opened_at;
    g.rect(0, 0, g.w, g.h, gfx.well.alpha(@intFromFloat(180 * gfx.fade(since))));

    const w = 460 * u;
    const row_h = 60 * u;
    const n = itemCount(a);
    const head = if (a.record) 112 * u else 88 * u;
    const h = head + row_h * @as(f32, @floatFromInt(n)) + 20 * u;
    const x = cx - w / 2;
    const y = cy - h / 2 + (1 - gfx.space(since)) * 32 * u;
    g.round(x, y, w, h, 28 * u, gfx.plate);
    g.textCentered(tr("PAUSED"), cx, y + 26 * u, g.scaled(32), gfx.white);
    if (a.record) g.textCentered(tr("Resuming will leave this play unrecorded"), cx, y + 72 * u, g.scaled(16), gfx.amber);
    var clicked: ?u8 = null;
    // Measured from where the mouse last counted, so sensor jitter never adds up to a move.
    const moved = @abs(g.mx - p.last_mx) + @abs(g.my - p.last_my) > 8 * u;
    if (moved) {
        p.last_mx = g.mx;
        p.last_my = g.my;
    }
    for (0..n) |i| {
        const idx: u8 = @intCast(i);
        const rx = x + 24 * u;
        const ry = y + head + row_h * @as(f32, @floatFromInt(i));
        const rw = w - 48 * u;
        const rh = row_h - 6 * u;
        if (g.hit(rx, ry, rw, rh)) {
            // Only a moving mouse takes the selection, so a resting one cannot fight the keyboard.
            if (moved and p.sel != idx) {
                p.sel = idx;
                a.sfx(.move);
            }
            if (g.clickIn(rx, ry, rw, rh)) clicked = idx;
        }
        const on = p.sel == idx;
        g.round(rx, ry, rw, rh, rh / 2, if (on) gfx.accent else gfx.slab);
        const labels = [_][]const u8{ tr("RESUME"), tr("RETRY"), tr("QUIT") };
        g.textCentered(labels[@backingInt(actionOf(a, idx))], cx, ry + 15 * u, g.scaled(20), if (on) gfx.ink else gfx.white);
    }
    if (clicked) |i| activate(a, actionOf(a, i));
}

test "the menu wraps, and a course has no retry" {
    const a = try testing.open();
    defer testing.close(a);
    key(a, c.SDL_SCANCODE_UP);
    try std.testing.expectEqual(@as(u8, 2), a.pause.sel);
    key(a, c.SDL_SCANCODE_DOWN);
    try std.testing.expectEqual(@as(u8, 0), a.pause.sel);
    try std.testing.expectEqual(Action.retry, actionOf(a, 1));
    a.versus.in_round = true;
    try std.testing.expectEqual(Action.quit, actionOf(a, 1));
    a.versus.in_round = false;
    // An undefined payload, not an undefined optional: that one reads as null on arm64.
    a.course = @as(@typeInfo(@TypeOf(a.course)).optional.child, undefined);
    defer a.course = null;
    key(a, c.SDL_SCANCODE_UP);
    try std.testing.expectEqual(@as(u8, 1), a.pause.sel);
    try std.testing.expectEqual(Action.quit, actionOf(a, 1));
}

test "escape counts down to resume, and again goes back to the menu" {
    const a = try testing.open();
    defer testing.close(a);
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expect(a.pause.closing_at != null);
    key(a, c.SDL_SCANCODE_DOWN);
    try std.testing.expectEqual(@as(u8, 0), a.pause.sel);
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expect(a.pause.closing_at == null);
    key(a, c.SDL_SCANCODE_RETURN);
    try std.testing.expect(a.pause.closing_at != null);
}
