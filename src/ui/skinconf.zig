//! A change shows only when that skin next loads.
const std = @import("std");
const c = @import("c");
const gfx = @import("gfx.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const app_mod = @import("app.zig");
const config = @import("../game/config.zig");
const settings = @import("settings.zig");
const skinslots = @import("skinslots.zig");
const skin_mod = @import("../skin/skin.zig");
const jsonskin = @import("../skin/jsonskin.zig");
const testing = @import("testing.zig");
const App = app_mod.App;
const Option = skin_mod.Option;

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    rows: []const Option = &.{},
    conf: skin_mod.Conf = .{},
    cursor: usize = 0,
    first: usize = 0,
    root: []const u8 = "",
    want: i32 = 0,
    slot: config.SkinSlot = .select,
};

pub fn isOpen(a: *const App) bool {
    return a.skinconf.rows.len > 0;
}

pub fn open(a: *App, slot: config.SkinSlot) void {
    close(a);
    const root_in = a.cfg.skinFor(slot);
    const want = skin_mod.slotType(slot);
    var arena = std.heap.ArenaAllocator.init(a.gpa);
    const al = arena.allocator();
    const root = al.dupe(u8, root_in) catch return;
    const rows = skin_mod.options(al, a.io, root, want) catch &.{};
    if (rows.len == 0) {
        arena.deinit();
        return settings.say(a, "This skin has no settings.", .{});
    }
    a.skinconf = .{ .arena = arena, .rows = rows, .conf = skin_mod.loadConf(al, a.io, root, want), .root = root, .want = want, .slot = slot };
}

pub fn close(a: *App) void {
    if (a.skinconf.arena) |*arena| arena.deinit();
    a.skinconf = .{};
}

fn pickMap(s: *State, kind: @TypeOf(@as(Option, undefined).kind)) *std.StringArrayHashMapUnmanaged([]const u8) {
    return if (kind == .property) &s.conf.property.map else &s.conf.file.map;
}

fn picked(s: *State, o: Option) []const u8 {
    const name = pickMap(s, o.kind).get(o.name) orelse o.def;
    for (o.choices) |ch| if (std.mem.eql(u8, ch, name)) return ch;
    return if (o.choices.len > 0) o.choices[0] else "";
}

fn change(a: *App, row: usize, dir: i32) void {
    const s = &a.skinconf;
    const o = s.rows[row];
    const al = s.arena.?.allocator();
    if (o.kind == .offset) {
        const gop = s.conf.offset.map.getOrPutValue(al, o.name, .{}) catch return;
        gop.value_ptr.axis(o.field).* += dir;
    } else {
        const now = picked(s, o);
        var at: i64 = 0;
        for (o.choices, 0..) |ch, i| {
            if (std.mem.eql(u8, ch, now)) at = @intCast(i);
        }
        const next: usize = @intCast(@mod(at + dir, @as(i64, @intCast(o.choices.len))));
        pickMap(s, o.kind).put(al, o.name, o.choices[next]) catch return;
    }
    a.sfx(.adjust);
    skin_mod.saveConf(al, a.io, s.root, s.want, s.conf);
    a.select_skin_loaded = false;
}

pub fn key(a: *App, sc: c.SDL_Scancode) void {
    const s = &a.skinconf;
    if (s.rows.len == 0) return;
    switch (sc) {
        c.SDL_SCANCODE_UP => {
            a.sfx(.move);
            s.cursor = if (s.cursor == 0) s.rows.len - 1 else s.cursor - 1;
        },
        c.SDL_SCANCODE_DOWN => {
            a.sfx(.move);
            s.cursor = (s.cursor + 1) % s.rows.len;
        },
        c.SDL_SCANCODE_LEFT => change(a, s.cursor, -1),
        c.SDL_SCANCODE_RIGHT, c.SDL_SCANCODE_RETURN => change(a, s.cursor, 1),
        c.SDL_SCANCODE_ESCAPE => {
            a.sfx(.back);
            close(a);
        },
        else => {},
    }
}

pub fn drawInline(a: *App, px: f32, pw: f32, help_y: f32) void {
    const g = &a.g;
    const s = &a.skinconf;
    const u = g.h / 720;
    if (!isOpen(a)) return;
    g.panel(px, 18 * u, pw, help_y - 26 * u, "");

    const back_label = tr("< Back");
    const back_w = g.measure(back_label, g.scaled(13)) + 20 * u;
    const back_x = px + 16 * u;
    const back_y = 26 * u;
    const back_h = 28 * u;
    g.round(back_x, back_y, back_w, back_h, 6 * u, if (g.hit(back_x, back_y, back_w, back_h)) gfx.rule else gfx.well);
    g.textCentered(back_label, back_x + back_w / 2, back_y + 6 * u, g.scaled(13), gfx.white);
    if (g.clickIn(back_x, back_y, back_w, back_h)) {
        a.sfx(.back);
        close(a);
        return;
    }

    var title_buf: [128]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} > {s}", .{ tr("Skin"), skinslots.slotName(s.slot) }) catch tr("Skin");
    const skin_name = if (s.root.len == 0) tr("Built-in") else std.fs.path.basename(s.root);
    const name_w = g.measure(skin_name, g.scaled(14));
    const title_x = back_x + back_w + 12 * u;
    g.textClip(title, title_x, 28 * u, @max(pw - (title_x - px) - name_w - 32 * u, 40 * u), g.scaled(22), gfx.white);
    g.textRight(skin_name, px + pw - 16 * u, 33 * u, g.scaled(14), gfx.dim);

    const top = 72 * u;
    const bottom = help_y - 12 * u;
    const row_h = 42 * u;
    const fit: usize = @max(@as(usize, @intFromFloat((bottom - top) / row_h)), 1);
    s.first = @max(@min(s.first, s.cursor), (s.cursor + 1) -| fit);
    const rx = px + 8 * u;
    const rw = pw - 16 * u;
    const value_w = @min(340 * u, rw * 0.45);
    const right = rx + rw - 14 * u;
    for (s.rows[s.first..@min(s.first + fit, s.rows.len)], s.first..) |o, i| {
        const y = top + @as(f32, @floatFromInt(i - s.first)) * row_h;
        const rh = row_h - 4 * u;
        const on = i == s.cursor;
        if (on) {
            g.round(rx, y, rw, rh, 8 * u, gfx.accent);
        } else if (g.hit(rx, y, rw, rh)) g.round(rx, y, rw, rh, 8 * u, gfx.rule);
        const ty = y + (rh - 22 * u) / 2;
        var buf: [32]u8 = undefined;
        var label_buf: [512]u8 = undefined;
        const label = if (o.kind == .offset)
            std.fmt.bufPrint(&label_buf, "{s}: {s}", .{ o.name, jsonskin.Offset.axes[o.field] }) catch o.name
        else
            o.name;
        g.textClip(label, rx + 12 * u, ty, @max(rw - value_w - 40 * u, 40 * u), g.scaled(16), gfx.white);
        const value = if (o.kind == .offset) blk: {
            var v = s.conf.offset.map.get(o.name) orelse jsonskin.Offset{};
            break :blk std.fmt.bufPrint(&buf, "{d}", .{v.axis(o.field).*}) catch "";
        } else picked(s, o);
        const w = @min(g.measure(value, g.scaled(16)), @max(value_w - 60 * u, 40 * u));
        const col = if (on) gfx.white else gfx.dim;
        g.textRight(">", right, ty, g.scaled(16), col);
        g.textClip(value, right - 30 * u - w, ty, w, g.scaled(16), gfx.white);
        const left_x = right - 44 * u - w;
        g.textRight("<", left_x, ty, g.scaled(16), col);
        const box = 36 * u;
        if (g.clickIn(left_x - box + 8 * u, y, box, rh)) {
            s.cursor = i;
            change(a, i, -1);
        } else if (g.clickIn(right - box + 8 * u, y, box, rh)) {
            s.cursor = i;
            change(a, i, 1);
        } else if (g.clickIn(rx, y, rw, rh)) {
            a.sfx(.move);
            s.cursor = i;
        }
    }
}

test "inline skin options wrap cursor and escape closes back to settings" {
    const a = try testing.open();
    defer testing.close(a);
    const rows = [_]Option{ undefined, undefined, undefined };
    a.skinconf = .{ .rows = &rows, .slot = .beat7 };
    a.scene = .settings;
    try std.testing.expect(isOpen(a));
    key(a, c.SDL_SCANCODE_UP);
    try std.testing.expectEqual(@as(usize, 2), a.skinconf.cursor);
    key(a, c.SDL_SCANCODE_DOWN);
    try std.testing.expectEqual(@as(usize, 0), a.skinconf.cursor);
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expectEqual(.settings, a.scene);
    try std.testing.expect(!isOpen(a));
}
