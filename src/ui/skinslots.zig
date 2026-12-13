const std = @import("std");
const c = @import("c");
const gfx = @import("gfx.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const app_mod = @import("app.zig");
const config = @import("../game/config.zig");
const settings = @import("settings.zig");
const skinconf = @import("skinconf.zig");
const skin_mod = @import("../skin/skin.zig");
const Drop = @import("dropdown.zig").Drop;
const App = app_mod.App;
const testing = @import("testing.zig");
const Slot = config.SkinSlot;

pub const slots = std.enums.values(Slot);

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    /// `""` (the default) and "builtin" come ahead of these.
    choices: [slots.len][]const []const u8 = @splat(&.{}),
    /// 0 is Default skin; 1..slots.len are per-screen slots.
    row: usize = 0,
    drop: Drop = .{},
    drop_slot: usize = 0,
    io: std.Io = undefined,
    thread: ?*c.SDL_Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    failed: ?ListError = null,
};

const ListError = error{ OutOfMemory, NoPrefPath, Canceled };

pub fn slotName(slot: Slot) []const u8 {
    return switch (slot) {
        .select => tr("Song select"),
        .decide => tr("Decide"),
        .result => tr("Result"),
        .beat7 => tr("Play 7 keys"),
        .beat5 => tr("Play 5 keys"),
        .beat14 => tr("Play 14 keys"),
        .beat10 => tr("Play 10 keys"),
        .popn9 => tr("Play 9 buttons"),
        .beat4 => tr("Play 4 keys"),
        .beat6 => tr("Play 6 keys"),
    };
}

/// Reading every skin's Lua header can take seconds, so a thread does it; nothing else touches the arena until `done`.
pub fn ensureStarted(a: *App) void {
    if (a.skinslots.arena != null) return;
    const row = a.skinslots.row;
    a.skinslots = .{ .arena = .init(a.gpa), .io = a.io, .row = row };
    const s = &a.skinslots;
    s.thread = c.SDL_CreateThread(listChoices, "skinslots", s);
    if (s.thread == null) _ = listChoices(s);
}

fn listChoices(ud: ?*anyopaque) callconv(.c) c_int {
    const s: *State = @ptrCast(@alignCast(ud));
    defer s.done.store(true, .release);
    fillChoices(s) catch |e| {
        if (e == error.Canceled) return 0;
        std.log.err("skin list: {t}", .{e});
        s.failed = e;
    };
    return 0;
}

fn fillChoices(s: *State) ListError!void {
    const al = s.arena.?.allocator();
    const files = try skin_mod.allFiles(al, s.io, try skin_mod.skinsDir(al), &s.stop);
    for (slots, &s.choices) |slot, *out| {
        var list: std.ArrayList([]const u8) = .empty;
        for (files) |f| if (f.type == skin_mod.slotType(slot)) try list.append(al, f.path);
        out.* = list.items;
    }
}

pub fn loading(s: *const State) bool {
    return !s.done.load(.acquire);
}

pub fn close(a: *App) void {
    a.skinslots.stop.store(true, .release);
    if (a.skinslots.thread) |t| c.SDL_WaitThread(t, null);
    if (a.skinslots.arena) |*arena| arena.deinit();
    a.skinslots = .{};
}

pub fn hasOverrides(cfg: *const config.Config) bool {
    for (slots) |slot| if (cfg.skins.get(slot).len > 0) return true;
    return false;
}

pub fn resetOverrides(a: *App) void {
    for (slots) |slot| a.cfg.skins.set(slot, "");
    a.sfx(.adjust);
    a.saveConfig();
}

pub fn cycled(now: []const u8, files: []const []const u8, dir: i32) []const u8 {
    var at: i64 = 0;
    if (std.mem.eql(u8, now, config.builtin_skin)) at = 1;
    for (files, 2..) |f, i| {
        if (std.mem.eql(u8, f, now)) at = @intCast(i);
    }
    const next = @mod(at + dir, @as(i64, @intCast(files.len + 2)));
    return switch (next) {
        0 => "",
        1 => config.builtin_skin,
        else => files[@intCast(next - 2)],
    };
}

/// Same order as `cycled`.
fn openDrop(a: *App, slot_idx: usize) void {
    const s = &a.skinslots;
    if (loading(s)) return;
    const al = (s.arena orelse return).allocator();
    const files = s.choices[slot_idx];
    const now = a.cfg.skins.get(slots[slot_idx]);
    const labels = al.alloc([]const u8, files.len + 2) catch return;
    var buf: [1024]u8 = undefined;
    labels[0] = al.dupe(u8, i18n.bufPrint(&buf, "Default ({s})", .{defaultName(a)}) catch return) catch return;
    labels[1] = tr("Built-in");
    var cursor: usize = if (std.mem.eql(u8, now, config.builtin_skin)) 1 else 0;
    for (files, 2..) |f, i| {
        labels[i] = al.dupe(u8, shown(&buf, f)) catch return;
        if (std.mem.eql(u8, f, now)) cursor = i;
    }
    s.drop_slot = slot_idx;
    s.drop.show(&a.g, labels, cursor);
}

pub fn choose(a: *App, i: usize) void {
    const s = &a.skinslots;
    const files = s.choices[s.drop_slot];
    const next = switch (i) {
        0 => "",
        1 => config.builtin_skin,
        else => files[i - 2],
    };
    a.cfg.skins.set(slots[s.drop_slot], a.arena.allocator().dupe(u8, next) catch return);
    a.saveConfig();
}

fn openOptions(a: *App, slot_idx: usize) void {
    a.sfx(.confirm);
    skinconf.open(a, slots[slot_idx]);
}

fn change(a: *App, slot_idx: usize, dir: i32) void {
    const s = &a.skinslots;
    if (loading(s)) return;
    const slot = slots[slot_idx];
    const next = cycled(a.cfg.skins.get(slot), s.choices[slot_idx], dir);
    a.cfg.skins.set(slot, a.arena.allocator().dupe(u8, next) catch return);
    a.sfx(.adjust);
    a.saveConfig();
}

pub fn key(a: *App, sc: u32) void {
    const s = &a.skinslots;
    switch (sc) {
        c.SDL_SCANCODE_UP => {
            a.sfx(.move);
            s.row = if (s.row == 0) slots.len else s.row - 1;
        },
        c.SDL_SCANCODE_DOWN => {
            a.sfx(.move);
            s.row = (s.row + 1) % (slots.len + 1);
        },
        c.SDL_SCANCODE_LEFT => {
            if (s.row == 0) {
                a.sfx(.adjust);
                settings.cycleSkin(a, -1);
            } else change(a, s.row - 1, -1);
        },
        c.SDL_SCANCODE_RIGHT => {
            if (s.row == 0) {
                a.sfx(.adjust);
                settings.cycleSkin(a, 1);
            } else change(a, s.row - 1, 1);
        },
        c.SDL_SCANCODE_RETURN => {
            if (s.row == 0) {
                a.sfx(.confirm);
                settings.openSkinDrop(a);
            } else if (!loading(s)) {
                a.sfx(.confirm);
                openDrop(a, s.row - 1);
            }
        },
        c.SDL_SCANCODE_O => {
            if (s.row > 0) openOptions(a, s.row - 1);
        },
        c.SDL_SCANCODE_ESCAPE => {
            a.sfx(.back);
            a.set.inside = false;
        },
        else => {},
    }
}

fn shown(buf: []u8, path: []const u8) []const u8 {
    const dir = std.fs.path.basename(std.fs.path.dirname(path) orelse "");
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, std.fs.path.basename(path) }) catch std.fs.path.basename(path);
}

fn defaultName(a: *const App) []const u8 {
    return if (a.cfg.skin.len > 0) std.fs.path.basename(a.cfg.skin) else tr("Built-in");
}

pub fn drawInline(a: *App, px: f32, pw: f32, help_y: f32) void {
    ensureStarted(a);
    const g = &a.g;
    const s = &a.skinslots;
    const u = g.unit();
    const open_label = tr("Open folder");
    const open_w = g.measure(open_label, g.scaled(13)) + 20 * u;
    const open_x = px + pw - 14 * u - open_w;
    g.round(open_x, 26 * u, open_w, 28 * u, 14 * u, gfx.slab);
    if (g.ghost(open_x, 26 * u, open_w, 28 * u, open_label, g.scaled(13), gfx.sky, gfx.white)) {
        a.sfx(.confirm);
        settings.openSkinsFolder(a);
    }

    const rx = px + 8 * u;
    const rw = pw - 16 * u;

    _ = g.text(tr("GLOBAL DEFAULT"), px + 20 * u, 62 * u, g.scaled(13), gfx.dim);
    {
        const y = 84 * u;
        const rh = 50 * u;
        const on = a.set.inside and s.row == 0;
        const hover = settings.drawRow(a, rx, y, rw, rh, on);
        const ty = y + (rh - 22 * u) / 2;
        _ = g.text(tr("Default skin"), rx + 12 * u, ty, g.scaled(16), if (a.set.inside or hover) gfx.white else gfx.dim);
        const right = rx + rw - 14 * u;
        const val = defaultName(a);
        const w = @min(g.measure(val, g.scaled(16)), @max(rw - 240 * u, 60 * u));
        const active = a.set.drop_for == .skin;
        a.set.drop.chevron(g, active, right - 6 * u, y + rh / 2, 11 * u, 2 * u, if (on) gfx.accent else gfx.dim);
        g.textClip(val, right - 26 * u - w, ty, w, g.scaled(16), gfx.white);
        if (active and a.set.drop.open) a.set.drop.anchor(y, rh, right);
        if (g.clickIn(right - 34 * u - w, y, w + 42 * u, rh)) {
            s.row = 0;
            a.set.inside = true;
            a.sfx(.confirm);
            settings.openSkinDrop(a);
        } else if (g.clickIn(rx, y, rw, rh)) {
            a.set.inside = true;
            if (on) {
                a.sfx(.confirm);
                settings.openSkinDrop(a);
            } else {
                s.row = 0;
                a.sfx(.move);
            }
        }
    }

    g.rect(px + 20 * u, 144 * u, pw - 40 * u, u, gfx.rule);
    _ = g.text(tr("PER-SCREEN OVERRIDES & OPTIONS"), px + 20 * u, 154 * u, g.scaled(13), gfx.dim);
    if (hasOverrides(&a.cfg)) {
        const reset_label = tr("Reset all overrides");
        const reset_w = g.measure(reset_label, g.scaled(12)) + 16 * u;
        const reset_x = px + pw - 14 * u - reset_w;
        if (g.ghost(reset_x, 151 * u, reset_w, 24 * u, reset_label, g.scaled(12), gfx.amber, gfx.white)) resetOverrides(a);
    }

    var buf: [1024]u8 = undefined;
    const top = 182 * u;
    const bottom = help_y - 12 * u;
    if (loading(s)) {
        _ = g.text(tr("Loading..."), px + 18 * u, top + 8 * u, g.scaled(16), gfx.dim);
        return;
    }

    const end = if (s.failed != null) bottom - 22 * u else bottom;
    const row_h = (end - top) / slots.len;
    const options_w = 84 * u;
    const right = rx + rw - 14 * u - options_w - 12 * u;

    for (slots, 0..) |slot, i| {
        const y = top + @as(f32, @floatFromInt(i)) * row_h;
        const rh = row_h - 6 * u;
        const on = a.set.inside and s.row == i + 1;
        const hover = settings.drawRow(a, rx, y, rw, rh, on);

        const ox = rx + rw - 8 * u - options_w;
        const oh = @min(34 * u, rh - 8 * u);
        const oy = y + (rh - oh) / 2;
        const hot = on or g.hit(ox, oy, options_w, oh);
        if (hot) g.round(ox, oy, options_w, oh, oh / 2, gfx.accent);
        g.textCentered(tr("Options"), ox + options_w / 2, oy + (oh - 18 * u) / 2, g.scaled(13), if (hot) gfx.ink else gfx.sky);
        if (g.clickIn(ox, oy, options_w, oh)) {
            s.row = i + 1;
            a.set.inside = true;
            openOptions(a, i);
        }

        const ty = y + (rh - 22 * u) / 2;
        _ = g.text(slotName(slot), rx + 12 * u, ty, g.scaled(16), if (a.set.inside or hover) gfx.white else gfx.dim);
        const v = a.cfg.skins.get(slot);
        const value = if (v.len == 0)
            i18n.bufPrint(&buf, "Default ({s})", .{defaultName(a)}) catch tr("Default")
        else if (std.mem.eql(u8, v, config.builtin_skin)) tr("Built-in") else shown(&buf, v);
        const vw = @min(g.measure(value, g.scaled(16)), @max(right - (rx + 180 * u), 60 * u));
        g.textClip(value, right - 22 * u - vw, ty, vw, g.scaled(16), if (on) gfx.white else gfx.dim);
        const active = s.drop_slot == i;
        s.drop.chevron(g, active, right - 6 * u, y + rh / 2, 11 * u, 2 * u, if (on) gfx.accent else gfx.dim);
        if (active and s.drop.open) s.drop.anchor(y, rh, right);

        if (g.clickIn(right - 30 * u - vw, y, vw + 36 * u, rh)) {
            s.row = i + 1;
            a.set.inside = true;
            a.sfx(.confirm);
            openDrop(a, i);
        } else if (g.clickIn(rx, y, rw, rh)) {
            a.set.inside = true;
            if (on) {
                a.sfx(.confirm);
                openDrop(a, i);
            } else {
                s.row = i + 1;
                a.sfx(.move);
            }
        }
    }
    if (s.failed) |e| _ = g.text(i18n.bufPrint(&buf, "Could not list the skins: {t}", .{e}) catch "", px + 18 * u, bottom - 18 * u, g.scaled(13), gfx.amber);
}

test "the last slot fills the space above help and leaves room for a listing error" {
    const a = try testing.open();
    defer testing.close(a);
    a.skinslots.arena = .init(a.gpa);
    defer close(a);
    a.skinslots.done.store(true, .release);
    a.g = .{ .gpa = a.arena.allocator(), .win = undefined, .max_texture = 0, .w = 1920, .h = 1080, .mx = 500, .my = 930, .clicked = true };
    drawInline(a, 268, 1635, 972);
    try std.testing.expectEqual(slots.len, a.skinslots.row);
    a.skinslots.failed = error.NoPrefPath;
    a.g.clicked = true;
    a.g.my = 946;
    drawInline(a, 268, 1635, 972);
    try std.testing.expect(a.g.clicked);
}

test "cycling passes default, built-in and each file, and wraps" {
    const files = [_][]const u8{ "a", "b" };
    try std.testing.expectEqualStrings(config.builtin_skin, cycled("", &files, 1));
    try std.testing.expectEqualStrings("a", cycled(config.builtin_skin, &files, 1));
    try std.testing.expectEqualStrings("", cycled("b", &files, 1));
    try std.testing.expectEqualStrings("b", cycled("", &files, -1));
}

test "skins are listed on a thread, close cleans up, and reset clears overrides" {
    const a = try testing.open();
    defer testing.close(a);
    ensureStarted(a);
    close(a);
    try std.testing.expect(a.skinslots.arena == null);
    ensureStarted(a);
    defer close(a);
    while (loading(&a.skinslots)) std.Thread.yield() catch {};
    try std.testing.expect(a.skinslots.failed == null);
    a.cfg.skins.set(.beat7, config.builtin_skin);
    try std.testing.expect(hasOverrides(&a.cfg));
    resetOverrides(a);
    try std.testing.expect(!hasOverrides(&a.cfg));
    try std.testing.expectEqualStrings("", a.cfg.skins.get(.beat7));
}
