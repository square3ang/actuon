const std = @import("std");
const c = @import("c");
const gfx = @import("gfx.zig");
const App = @import("app.zig").App;

pub const Drop = struct {
    open: bool = false,
    labels: []const []const u8 = &.{},
    cursor: usize = 0,
    first: usize = 0,
    opened_at: u64 = 0,
    w: f32 = 0,
    /// The row sets this through `anchor` each time it draws.
    y: f32 = 0,
    h: f32 = 0,
    right: f32 = 0,

    pub fn show(d: *Drop, g: *gfx.Gfx, labels: []const []const u8, cursor: usize) void {
        const u = g.h / 720;
        d.w = 160 * u;
        for (labels) |l| d.w = @max(d.w, g.measure(l, g.scaled(16)) + 32 * u);
        d.labels = labels;
        d.cursor = cursor;
        d.first = 0;
        d.right = 0;
        d.opened_at = c.SDL_GetTicks();
        d.open = true;
    }

    pub fn anchor(d: *Drop, y: f32, h: f32, right: f32) void {
        d.y = y;
        d.h = h;
        d.right = right;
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
                d.open = false;
                return d.cursor;
            },
            c.SDL_SCANCODE_ESCAPE => {
                a.sfx(.back);
                d.open = false;
            },
            else => {},
        }
        return null;
    }

    /// Draw last, over the rest. `click` was held back from the rows beneath.
    pub fn draw(d: *Drop, a: *App, click: bool) ?usize {
        const g = &a.g;
        const u = g.h / 720;
        // Mouse activation can happen after the anchor was drawn.
        if (d.right <= 40 * u) return null;
        const row = 30 * u;
        const shown = @min(d.labels.len, 10);
        if (d.cursor < d.first) d.first = d.cursor;
        if (d.cursor >= d.first + shown) d.first = d.cursor + 1 - shown;
        const w = @min(d.w, d.right - 8 * u);
        const h = row * @as(f32, @floatFromInt(shown)) + 8 * u;
        const x = d.right - w;
        const below = d.y + d.h;
        const top = if (below + h <= g.h - 8 * u) below else @max(8 * u, d.y - h);
        const elapsed = c.SDL_GetTicks() -| d.opened_at;
        const inset = (1 - gfx.fast(elapsed)) * 4 * u;
        const radius = 14 * u;
        g.round(x, top + 4 * u, w, h, radius, gfx.bg.alpha(170));
        g.round(x + inset, top + inset, w - 2 * inset, h - 2 * inset, radius, gfx.sheet);
        g.outline(x + inset, top + inset, w - 2 * inset, h - 2 * inset, radius, u, gfx.steel);
        const alpha: u8 = @intFromFloat(255 * gfx.fade(elapsed));
        var chosen: ?usize = null;
        for (d.first..d.first + shown) |i| {
            const ry = top + 4 * u + row * @as(f32, @floatFromInt(i - d.first));
            const hover = g.hit(x, ry, w, row);
            const picked = i == d.cursor;
            const fill = if (picked) gfx.accent else gfx.slab;
            if (picked or hover) g.round(x + 4 * u, ry, w - 8 * u, row, 10 * u, fill.alpha(alpha));
            const col = if (picked) gfx.ink else gfx.white;
            g.textClip(d.labels[i], x + 16 * u, ry + 4 * u, w - 32 * u, g.scaled(16), col.alpha(alpha));
            if (click and hover) chosen = i;
        }
        if (click) d.open = false;
        if (chosen != null) a.sfx(.adjust);
        return chosen;
    }
};

test "a reopened menu waits for its new anchor and can be picked above it" {
    const testing = @import("testing.zig");
    const a = try testing.open();
    defer testing.close(a);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    a.g = .{ .gpa = arena.allocator(), .win = undefined, .max_texture = 0, .mx = 300, .my = 580 };
    var d: Drop = .{};
    d.anchor(50, 40, 900);
    d.show(&a.g, &.{ "one", "two" }, 0);
    try std.testing.expect(d.draw(a, true) == null and d.open);
    d.anchor(600, 50, 400);
    try std.testing.expectEqual(@as(?usize, 1), d.draw(a, true));
    try std.testing.expect(!d.open);
}
