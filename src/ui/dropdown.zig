const std = @import("std");
const c = @import("c");
const gfx = @import("gfx.zig");
const App = @import("app.zig").App;

const Motion = struct {
    row_scale: f32,
    opacity: f32,
    rotation: f32,
};

fn motion(elapsed: u64, exit: u64) Motion {
    const shrink = gfx.fast(exit);
    return .{
        // The M3 split-button demo starts at roughly one fifth of the final row spacing.
        .row_scale = 0.2 + 0.8 * gfx.space(elapsed) * (1 - shrink),
        .opacity = gfx.fade(elapsed) * (1 - gfx.fastFade(exit)),
        .rotation = gfx.fast(elapsed) - shrink,
    };
}

pub const Drop = struct {
    open: bool = false,
    labels: []const []const u8 = &.{},
    cursor: usize = 0,
    first: usize = 0,
    opened_at: u64 = 0,
    closed_at: ?u64 = null,
    w: f32 = 0,
    /// The row sets this through `anchor` each time it draws.
    y: f32 = 0,
    h: f32 = 0,
    right: f32 = 0,

    pub fn show(d: *Drop, g: *gfx.Gfx, labels: []const []const u8, cursor: usize) void {
        const u = g.unit();
        d.* = .{
            .open = true,
            .labels = labels,
            .cursor = cursor,
            .w = 160 * u,
            .opened_at = c.SDL_GetTicks(),
        };
        for (labels) |l| d.w = @max(d.w, g.measure(l, g.scaled(16)) + 32 * u);
    }

    fn close(d: *Drop) void {
        d.open = false;
        d.closed_at = c.SDL_GetTicks();
    }

    pub fn anchor(d: *Drop, y: f32, h: f32, right: f32) void {
        d.y = y;
        d.h = h;
        d.right = right;
    }

    fn animation(d: *const Drop) Motion {
        const now = c.SDL_GetTicks();
        return motion(now -| d.opened_at, now -| (d.closed_at orelse now));
    }

    pub fn chevron(d: *const Drop, g: *gfx.Gfx, active: bool, cx: f32, cy: f32, width: f32, thick: f32, col: gfx.Color) void {
        if (!active or (!d.open and d.closed_at == null)) return g.chevron(cx, cy, width, thick, col);
        const angle = d.animation().rotation * std.math.pi;
        const x = @cos(angle) * width / 2;
        const y = @sin(angle) * width / 2;
        for ([_]f32{ -1, 1 }) |side| {
            g.stroke(cx + side * x + y / 2, cy + side * y - x / 2, cx - y / 2, cy + x / 2, thick, col);
        }
    }

    pub fn key(d: *Drop, a: *App, sc: u32) ?usize {
        switch (sc) {
            c.SDL_SCANCODE_UP => if (d.cursor > 0) {
                a.sfx(.move);
                d.cursor -= 1;
            },
            c.SDL_SCANCODE_DOWN => if (d.cursor + 1 < d.labels.len) {
                a.sfx(.move);
                d.cursor += 1;
            },
            c.SDL_SCANCODE_RETURN => {
                a.sfx(.adjust);
                d.close();
                return d.cursor;
            },
            c.SDL_SCANCODE_ESCAPE => {
                a.sfx(.back);
                d.close();
            },
            else => {},
        }
        return null;
    }

    pub fn capture(d: *const Drop, g: *gfx.Gfx) bool {
        if (!d.open and (d.closed_at == null or d.animation().opacity == 0)) return false;
        g.hits_blocked = true;
        const click = g.clicked;
        g.clicked = false;
        return click;
    }

    pub fn draw(d: *Drop, a: *App, click: bool) ?usize {
        if (!d.open and d.closed_at == null) return null;
        const m = d.animation();
        if (!d.open and m.opacity == 0) {
            if (m.rotation == 0) d.closed_at = null;
            return null;
        }
        const chosen = d.drawMenu(&a.g, click, m);
        if (click and d.open and d.right != 0) d.close();
        if (chosen != null) a.sfx(.adjust);
        return chosen;
    }

    fn drawMenu(d: *Drop, g: *gfx.Gfx, click: bool, m: Motion) ?usize {
        const u = g.unit();
        // Mouse activation can happen after the anchor was drawn.
        if (d.right <= 40 * u or d.labels.len == 0) return null;
        // Pick a side at full height so the anchor never flips during expansion.
        const full_row = 30 * u;
        const below = d.y + d.h;
        const room = g.h - below;
        const above = room < full_row * @as(f32, @floatFromInt(@min(d.labels.len, 10))) + 16 * u and d.y > room;
        const available = @max(full_row, (if (above) d.y else room) - 16 * u);
        const capacity: usize = @intFromFloat(available / full_row);
        const shown = @min(d.labels.len, 10, capacity);
        if (d.cursor < d.first) d.first = d.cursor;
        if (d.cursor >= d.first + shown) d.first = d.cursor + 1 - shown;
        d.first = @min(d.first, d.labels.len - shown);
        const w = @min(d.w, d.right - 8 * u);
        const count: f32 = @floatFromInt(shown);
        const row = @min(full_row * m.row_scale, available / count);
        const h = row * count + 8 * u;
        const x = d.right - w;
        const top = if (above) d.y - h else below;
        const radius = 14 * u;
        const alpha: u8 = @intFromFloat(255 * m.opacity);
        g.round(x, top + 4 * u, w, h, radius, gfx.bg.alpha(@intFromFloat(170 * m.opacity)));
        g.round(x, top, w, h, radius, gfx.sheet.alpha(alpha));
        g.outline(x, top, w, h, radius, u, gfx.steel.alpha(alpha));
        // Fade in full-size glyphs as soon as they fit between adjacent baselines.
        const text_alpha: u8 = @intFromFloat(255 * m.opacity * std.math.clamp((row / u - 12) / 6, 0, 1));
        var chosen: ?usize = null;
        for (d.first..d.first + shown) |i| {
            const ry = top + 4 * u + row * @as(f32, @floatFromInt(i - d.first));
            const hover = d.open and text_alpha != 0 and g.hit(x, ry, w, row);
            const picked = i == d.cursor;
            const fill = if (picked) gfx.accent else gfx.slab;
            if (picked or hover) g.round(x + 4 * u, ry, w - 8 * u, row, 10 * u, fill.alpha(alpha));
            const col = if (picked) gfx.ink else gfx.white;
            g.textClip(d.labels[i], x + 16 * u, ry + row / 2 - 11 * u, w - 32 * u, g.scaled(16), col.alpha(text_alpha));
            if (click and hover) chosen = i;
        }
        return chosen;
    }
};

test "menu spacing follows the M3 split-button demo at 60 fps" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.64), motion(83, 0).row_scale, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1.012), motion(266, 0).row_scale, 0.003);
    try std.testing.expectApproxEqAbs(@as(f32, 0.58), motion(500, 50).row_scale, 0.01);
    try std.testing.expectEqual(0, motion(157, 125).opacity);
}

test "a dropdown takes hover and clicks away from the row behind it" {
    var g: gfx.Gfx = .{ .gpa = std.testing.allocator, .win = undefined, .max_texture = 0, .mx = 310, .my = 165 };
    const d: Drop = .{ .open = true };
    try std.testing.expect(g.hit(250, 150, 150, 30));
    try std.testing.expect(!d.capture(&g));
    try std.testing.expect(!g.hit(250, 150, 150, 30));
    g.clicked = true;
    try std.testing.expect(d.capture(&g) and !g.clicked);
}

test "rows spread away from the new anchor without scaling the menu width" {
    const testing = @import("testing.zig");
    const a = try testing.open();
    defer testing.close(a);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    a.g = .{ .gpa = arena.allocator(), .win = undefined, .max_texture = 0, .mx = 265, .my = 574 };
    var d: Drop = .{};
    d.anchor(50, 40, 900);
    d.show(&a.g, &.{ "one", "two" }, 0);
    try std.testing.expect(d.draw(a, true) == null and d.open);
    d.anchor(600, 60, 400);
    try std.testing.expect(d.key(a, c.SDL_SCANCODE_DOWN) == null);
    try std.testing.expectEqual(@as(?usize, 0), d.drawMenu(&a.g, true, motion(100, 0)));
    try std.testing.expectEqual(@as(?usize, 1), d.drawMenu(&a.g, true, motion(460, 0)));
    d.anchor(100, 40, 400);
    a.g.my = 166;
    try std.testing.expectEqual(@as(?usize, 1), d.drawMenu(&a.g, true, motion(100, 0)));
    try std.testing.expectEqual(@as(?usize, 0), d.drawMenu(&a.g, true, motion(460, 0)));
}

test "a closing menu stays visible but stops taking clicks, reopening cancels the exit" {
    const testing = @import("testing.zig");
    const a = try testing.open();
    defer testing.close(a);
    a.g = .{ .gpa = a.arena.allocator(), .win = undefined, .max_texture = 0, .mx = 350, .my = 170 };
    var d: Drop = .{ .labels = &.{"one"}, .w = 160, .closed_at = c.SDL_GetTicks() + 500 };
    d.anchor(100, 50, 400);
    try std.testing.expect(d.draw(a, true) == null and !d.open);
    try std.testing.expect(a.g.batch.verts.items.len > 0);
    d.show(&a.g, &.{"two"}, 0);
    try std.testing.expect(d.open and d.closed_at == null);
}
