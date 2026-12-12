const std = @import("std");
const core = @import("actuon_core");
const fs = @import("../platform/fs.zig");
const db = @import("../db/db.zig");
const m = @import("model.zig");
const jsonskin = @import("jsonskin.zig");
const bitfont = @import("bitfont.zig");

const IfFrame = struct { parent_skip: bool, taken: bool };

const Parser = struct {
    a: std.mem.Allocator,
    io: std.Io,
    skin: *m.Skin,
    mode: core.types.Mode,
    root: []const u8,
    images: std.ArrayList(?[]const u8) = .empty,
    /// Null where a font failed to load, as SRC_TEXT counts #LR2FONT lines in file order.
    fonts: std.ArrayList(?*bitfont.BitmapFont) = .empty,
    fonts_loaded: u32 = 0,
    objects: std.ArrayList(m.Object) = .empty,
    keys: std.ArrayList(Dst) = .empty,
    current: ?usize = null,
    judge_obj: ?usize = null,
    judge_cur: [6]?usize = @splat(null),
    skip: bool = false,
    if_stack: [32]IfFrame = undefined,
    if_depth: usize = 0,
    depth: u32 = 0,
    includes: u32 = 0,
    room: usize = max_skin_bytes,
    /// Reused for every line: a field slice per comma would pile up in the arena.
    parts: std.ArrayList([]const u8) = .empty,
    resolver: *const fn (i32) bool,
    conf: jsonskin.Conf = .{},
    /// #CUSTOMFILE entries in the shape jsonskin.resolveWild reads, "def" already the player's pick.
    files: std.ArrayList(std.json.Value) = .empty,
    offsets: std.AutoHashMapUnmanaged(i32, jsonskin.Offset) = .empty,
    judge_imgs: [6]m.Object = @splat(.{}),
    judge_nums: [6]m.Object = @splat(.{}),
    judge_keys: [12]Dst = @splat(.{}),
    has_judge: bool = false,
    has_notes: bool = false,
    judge_shift: bool = true,
    /// Index into `resolutions`; without one, the size most DSTs at the origin fill.
    resolution: ?usize = null,
    fills: [resolutions.len]u32 = @splat(0),
    bar: ?*Bars = null,
    walk_cache: WalkCache = .{},
};

/// beatoraja's SkinBar.BAR_COUNT.
const max_bar_places = 60;
const Part = struct { o: m.Object = .{}, d: Dst = .{} };
/// Indexed by the LR2 numbers; load turns them into the SongList.
const Bars = struct {
    list: *m.SongList,
    listed: bool = false,
    bodies: [10]m.Src = @splat(.{}),
    on: [max_bar_places]Part = @splat(.{}),
    off: [max_bar_places]Part = @splat(.{}),
    title: [11]Part = @splat(.{}),
    level: [7]Part = @splat(.{}),
    lamp: [11]Part = @splat(.{}),
};
/// LR2 bar body per Bar.kind (song, folder, table, grade, missing, command, search); beatoraja's own 4 would be LR2's rival folder.
const bar_bodies = [_]usize{ 0, 1, 2, 6, 5, 1, 2 };
/// The Clear values each LR2 lamp shows, its own first, as LR2SelectSkinLoader's lampg.
const lamp_clears = [_][]const u8{ &.{0}, &.{1}, &.{ 4, 2, 3 }, &.{5}, &.{ 6, 7 }, &.{7}, &.{ 8, 9, 10 }, &.{9}, &.{10}, &.{2}, &.{3} };

const resolutions = [_][2]i32{ .{ 640, 480 }, .{ 1280, 720 }, .{ 1920, 1080 }, .{ 3840, 2160 } };

const Dst = struct {
    keys: std.ArrayList(m.Key) = .empty,
    /// DST fields 21 to 23 of the object's first line; 0 names no offset.
    offset_ids: [3]i32 = @splat(0),
};

fn int(s: []const u8) i32 {
    var acc: i64 = 0;
    var neg = false;
    var digits: usize = 0;
    for (s) |ch| {
        // LR2 reads "781.5" as 781.
        if (ch == '.') break;
        if (ch == '-' and digits == 0 and !neg) {
            neg = true;
        } else if (ch >= '0' and ch <= '9') {
            if (acc < 10_000_001) acc = acc * 10 + (ch - '0');
            digits += 1;
        }
    }
    if (digits == 0) return 0;
    return m.skinValue(if (neg) -acc else acc);
}

/// Depth alone lets each file include many: the count stops the fan-out.
pub const max_includes = 256;
/// Bytes one skin may read across its files and includes.
pub const max_skin_bytes = 8 << 20;

fn vals(str: []const []const u8) [24]i32 {
    var v: [24]i32 = @splat(0);
    for (str, 0..) |s, i| {
        if (i >= v.len) break;
        v[i] = int(s);
    }
    return v;
}

fn resolve(p: *Parser, raw: []const u8) ?[]const u8 {
    return resolvePathCached(&p.walk_cache, p.a, p.io, p.root, p.files.items, raw);
}

/// Null when the path leaves the skin folder.
fn skinRel(a: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    const norm = a.dupe(u8, raw) catch return null;
    std.mem.replaceScalar(u8, norm, '\\', '/');
    var rel: []const u8 = norm;
    if (std.ascii.findIgnoreCase(rel, "theme/")) |i| {
        rel = rel[i + "theme/".len ..];
        // drop the theme's own folder name: `root` already is that folder
        if (std.mem.indexOfScalar(u8, rel, '/')) |sl| rel = rel[sl + 1 ..];
    }
    if (fs.climbs(rel) or std.fs.path.isAbsolute(rel)) return null;
    return rel;
}

/// A wildcard no #CUSTOMFILE names takes the first match.
fn resolvePath(a: std.mem.Allocator, io: std.Io, root: []const u8, files: []const std.json.Value, raw: []const u8) ?[]const u8 {
    var cache: WalkCache = .{};
    return resolvePathCached(&cache, a, io, root, files, raw);
}

fn resolvePathCached(cache: *WalkCache, a: std.mem.Allocator, io: std.Io, root: []const u8, files: []const std.json.Value, raw: []const u8) ?[]const u8 {
    const rel = skinRel(a, raw) orelse return null;
    return cache.walk(a, io, root, jsonskin.resolveWild(a, io, root, files, rel) catch return null);
}

/// Caches directory listings and real root across one skin load to avoid repeated readdir syscalls.
pub const WalkCache = struct {
    dirs: std.StringHashMapUnmanaged([]const fs.Entry) = .empty,
    real_root: ?[]const u8 = null,

    pub fn walk(c: *WalkCache, a: std.mem.Allocator, io: std.Io, root: []const u8, rel: []const u8) ?[]const u8 {
        var cur: []const u8 = root;
        var it = std.mem.tokenizeScalar(u8, rel, '/');
        while (it.next()) |seg| {
            const entries = c.dirs.get(cur) orelse blk: {
                const listed = fs.list(a, io, cur) catch return null;
                c.dirs.put(a, cur, listed) catch {};
                break :blk listed;
            };
            var found: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, seg, '*')) |star| {
                const pre = seg[0..star];
                const suf = seg[star + 1 ..];
                var best: ?[]const u8 = null;
                for (entries) |e| {
                    if (e.name.len < pre.len + suf.len) continue;
                    if (!std.ascii.startsWithIgnoreCase(e.name, pre) or !std.ascii.endsWithIgnoreCase(e.name, suf)) continue;
                    if (best == null or std.mem.lessThan(u8, e.name, best.?)) best = e.name;
                }
                found = best;
            } else {
                for (entries) |e| if (std.ascii.eqlIgnoreCase(e.name, seg)) {
                    found = e.name;
                    break;
                };
            }
            cur = std.fs.path.join(a, &.{ cur, found orelse return null }) catch return null;
        }
        const real_root = c.real_root orelse blk: {
            const r = fs.realPath(a, io, root) catch return null;
            c.real_root = r;
            break :blk r;
        };
        const real = fs.realPath(a, io, cur) catch return null;
        return if (db.isUnder(real, real_root)) cur else null;
    }
};

pub fn walk(a: std.mem.Allocator, io: std.Io, root: []const u8, rel: []const u8) ?[]const u8 {
    var cache: WalkCache = .{};
    return cache.walk(a, io, root, rel);
}

fn laneOf(mode: core.types.Mode, code: i32) ?u8 {
    if (code < 0) return null;
    const side = @divTrunc(code, 10);
    const n = @mod(code, 10);
    const per: u8 = mode.keys() / mode.players();
    if (side >= mode.players()) return null;
    const base: u8 = @as(u8, @intCast(side)) * per;
    if (n == 0) {
        if (mode == .popn9) return null;
        return base + per - 1;
    }
    const key_count: u8 = if (mode == .popn9) 9 else per - 1;
    if (n > key_count) return null;
    return base + @as(u8, @intCast(n - 1));
}

fn srcOf(v: [24]i32) m.Src {
    return .{ .tex = v[2], .x = v[3], .y = v[4], .w = v[5], .h = v[6], .divx = std.math.clamp(v[7], 1, m.max_div), .divy = std.math.clamp(v[8], 1, m.max_div), .cycle = v[9], .timer = v[10] };
}

/// The images LR2 numbers from 100: the chart's own, and plain colors.
fn runtimeImage(gr: i32) ?m.Object {
    return switch (gr) {
        100 => .{ .kind = .stagefile },
        101 => .{ .kind = .backbmp },
        102 => .{ .kind = .banner },
        110 => .{ .kind = .image, .src = .{ .solid = .{ 0, 0, 0 } } },
        111 => .{ .kind = .image, .src = .{ .solid = .{ 255, 255, 255 } } },
        else => if (gr >= 100) .{ .kind = .image, .src = .{ .tex = -1 } } else null,
    };
}

fn begin(p: *Parser, o: m.Object) !void {
    try p.objects.append(p.a, o);
    try p.keys.append(p.a, .{});
    p.current = p.objects.items.len - 1;
}

fn numberOf(v: [24]i32) ?m.Object {
    const src = srcOf(v);
    const n = src.divx * src.divy;
    if (n < 10) return null;
    var o: m.Object = .{ .kind = .number, .src = src, .ref = v[11], .align_ = v[12], .digits = m.clampDigits(v[13]) };
    if (@mod(n, 24) == 0) {
        o.signed = true;
        o.digits += 1;
    } else if (@mod(n, 10) != 0) o.zero_pad = true;
    return o;
}

fn fontOf(p: *Parser, i: i32) ?*bitfont.BitmapFont {
    return if (i >= 0 and i < p.fonts.items.len) p.fonts.items[@intCast(i)] else null;
}

fn barLine(p: *Parser, cmd: []const u8, v: [24]i32) !void {
    const eq = std.ascii.eqlIgnoreCase;
    const b = p.bar orelse blk: {
        const list = try p.a.create(m.SongList);
        list.* = .{ .from_top = true };
        const fresh = try p.a.create(Bars);
        fresh.* = .{ .list = list };
        p.bar = fresh;
        break :blk fresh;
    };
    if (eq(cmd, "BAR_CENTER")) {
        b.list.center = @intCast(std.math.clamp(v[1], 0, max_bar_places - 1));
        return;
    }
    const src = std.ascii.toUpper(cmd[0]) == 'S';
    if (src) p.current = null;
    const name = cmd["SRC_BAR_".len..];
    if (src and eq(name, "BODY")) {
        if (v[1] >= 0 and v[1] < b.bodies.len) b.bodies[@intCast(v[1])] = srcOf(v);
        return;
    }
    const which: enum { off, on, title, level, lamp } = if (eq(name, "BODY_OFF")) .off else if (eq(name, "BODY_ON")) .on else if (eq(name, "TITLE")) .title else if (eq(name, "LEVEL")) .level else if (eq(name, "LAMP")) .lamp else return;
    const parts: []Part = switch (which) {
        .off => &b.off,
        .on => &b.on,
        .title => &b.title,
        .level => &b.level,
        .lamp => &b.lamp,
    };
    if (v[1] < 0 or v[1] >= parts.len) return;
    const part = &parts[@intCast(v[1])];
    if (src) {
        part.o = switch (which) {
            .title => .{ .kind = .text, .align_ = v[4], .bitmap = fontOf(p, v[2]) },
            .level => numberOf(v) orelse return,
            else => .{ .kind = .image, .src = srcOf(v) },
        };
        return;
    }
    // As beatoraja, the list draws where the first bar is placed.
    if (!b.listed and (which == .off or which == .on)) {
        b.listed = true;
        const prev = p.current;
        try begin(p, .{ .kind = .songlist, .songlist = b.list });
        p.current = prev;
    }
    try applyDst(p, &part.o, &part.d, v);
    // LR2 reserves these columns on a title; WMIX fills them with 1, which reads as "a folder is picked".
    if (which == .title) part.o.ops = &.{};
}

fn finishParts(a: std.mem.Allocator, parts: []const Part) ![]m.Object {
    const out = try a.alloc(m.Object, parts.len);
    for (out, parts) |*o, *part| {
        o.* = part.o;
        o.keys = part.d.keys.items;
    }
    return out;
}

fn finishBars(a: std.mem.Allocator, b: *Bars) !void {
    const set = try a.alloc(m.Src, bar_bodies.len);
    for (set, bar_bodies) |*s, i| s.* = b.bodies[i];
    for (&b.on, &b.off) |*on, *off| {
        on.o.src = .{ .set = set };
        off.o.src = .{ .set = set };
    }
    b.list.on = try finishParts(a, &b.on);
    b.list.off = try finishParts(a, &b.off);
    b.list.text = try finishParts(a, &b.title);
    b.list.level = try finishParts(a, &b.level);
    const by_id = try finishParts(a, &b.lamp);
    const lamps = try a.alloc(m.Object, lamp_clears.len);
    @memset(lamps, .{});
    for (lamp_clears, by_id) |clears, o| {
        if (o.keys.len == 0) continue;
        for (clears, 0..) |clear, i| if (i == 0 or lamps[clear].keys.len == 0) {
            lamps[clear] = o;
        };
    }
    b.list.lamp = lamps;
}

fn keyOf(v: [24]i32) m.Key {
    var x = v[3];
    var y = v[4];
    var w = v[5];
    var h = v[6];
    if (w < 0) {
        x += w;
        w = -w;
    }
    if (h < 0) {
        y += h;
        h = -h;
    }
    return .{
        .time = v[2],
        .x = @floatFromInt(x),
        .y = @floatFromInt(y),
        .w = @floatFromInt(w),
        .h = @floatFromInt(h),
        .acc = @intCast(std.math.clamp(v[7], 0, 3)),
        .a = @floatFromInt(v[8]),
        .r = @floatFromInt(v[9]),
        .g = @floatFromInt(v[10]),
        .b = @floatFromInt(v[11]),
        .angle = @floatFromInt(v[14]),
    };
}

fn applyDst(p: *Parser, o: *m.Object, dst: *Dst, v: [24]i32) !void {
    if (dst.keys.items.len == 0) {
        o.blend = @intCast(std.math.clamp(v[12], 0, 255));
        o.center = @intCast(std.math.clamp(v[15], 0, 9));
        o.loop = v[16];
        o.timer = v[17];
        var ops_buf: [3]i32 = undefined;
        var ops_n: usize = 0;
        for (v[18..21]) |op| if (op != 0) {
            ops_buf[ops_n] = op;
            ops_n += 1;
        };
        o.ops = if (ops_n > 0) try p.a.dupe(i32, ops_buf[0..ops_n]) else &.{};
        dst.offset_ids = v[21..24].*;
        if (std.mem.indexOfScalar(i32, &dst.offset_ids, m.offset_lift) != null) o.lifted = true;
    }
    // Skins for LR2's HD builds carry no #RESOLUTION; their full-screen backdrops tell the size.
    if (v[3] == 0 and v[4] == 0) for (resolutions, &p.fills) |r, *n| {
        if (v[5] == r[0] and v[6] == r[1]) n.* += 1;
    };
    var k = keyOf(v);
    // As beatoraja's LR2 loader: the first line's fields from 21 name offsets for every key.
    for (dst.offset_ids) |id| {
        const off = p.offsets.get(id) orelse continue;
        // Offsets move the rect bottom-up: flip y around 0 and back.
        k.y = -(k.y + k.h);
        off.apply(&k);
        k.y = -(k.y + k.h);
    }
    try dst.keys.append(p.a, k);
}

fn condition(p: *Parser, str: []const []const u8) bool {
    for (str[1..]) |tok| {
        if (tok.len == 0) continue;
        const neg = tok[0] == '!';
        const op = int(tok);
        const id = if (op < 0) -op else op;
        const on = p.skin.enabled.contains(id) or p.resolver(id);
        if ((op < 0 or neg) == on) return false;
    }
    return true;
}

/// #CUSTOMOPTION,title,first op,item...: an item's op is first op + position; no valid saved pick means the first.
fn pickedItem(p: *Parser, str: []const []const u8) i32 {
    const pick = p.conf.property.map.get(str[1]) orelse return 0;
    for (str[3..], 0..) |item, i| {
        if (std.mem.eql(u8, std.mem.trim(u8, item, " "), pick)) return @intCast(i);
    }
    return 0;
}

const Error = std.Io.Dir.ReadFileAllocError || error{BadInclude};

fn line(p: *Parser, raw: []const u8) Error!void {
    const text = std.mem.trimEnd(u8, raw, " \r\t");
    if (text.len == 0 or text[0] != '#') return;
    p.parts.clearRetainingCapacity();
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |s| try p.parts.append(p.a, s);
    const str = p.parts.items;
    const cmd = str[0][1..];
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(cmd, "IF")) {
        const parent_skip = p.skip;
        const taken = !parent_skip and condition(p, str);
        if (p.if_depth < p.if_stack.len) p.if_stack[p.if_depth] = .{ .parent_skip = parent_skip, .taken = taken };
        p.if_depth += 1;
        p.skip = parent_skip or !taken;
        return;
    }
    if (eq(cmd, "ELSEIF")) {
        if (p.if_depth == 0 or p.if_depth > p.if_stack.len) return;
        const top = &p.if_stack[p.if_depth - 1];
        if (top.parent_skip or top.taken) {
            p.skip = true;
        } else {
            top.taken = condition(p, str);
            p.skip = !top.taken;
        }
        return;
    }
    if (eq(cmd, "ELSE")) {
        if (p.if_depth == 0 or p.if_depth > p.if_stack.len) return;
        const top = &p.if_stack[p.if_depth - 1];
        p.skip = top.parent_skip or top.taken;
        top.taken = true;
        return;
    }
    if (eq(cmd, "ENDIF")) {
        if (p.if_depth == 0) {
            p.skip = false;
            return;
        }
        p.if_depth -= 1;
        p.skip = if (p.if_depth < p.if_stack.len) p.if_stack[p.if_depth].parent_skip else true;
        return;
    }
    if (p.skip) return;
    if (eq(cmd, "CUSTOMOPTION")) {
        if (str.len > 2) try p.skin.enabled.put(p.a, int(str[2]) + pickedItem(p, str), {});
        return;
    } else if (eq(cmd, "CUSTOMFILE")) {
        if (str.len < 3) return;
        var o: std.json.ObjectMap = .empty;
        try o.put(p.a, "path", .{ .string = skinRel(p.a, str[2]) orelse return });
        try o.put(p.a, "def", .{ .string = p.conf.file.map.get(str[1]) orelse if (str.len > 3) str[3] else "" });
        try p.files.append(p.a, .{ .object = o });
        return;
    } else if (eq(cmd, "CUSTOMOFFSET")) {
        // 0 fills the DST fields a line leaves empty, so it can never name an offset.
        if (str.len > 2 and int(str[2]) != 0) if (p.conf.offset.map.get(str[1])) |o| try p.offsets.put(p.a, int(str[2]), o);
        return;
    } else if (eq(cmd, "SETOPTION")) {
        if (str.len > 2 and int(str[2]) != 0) try p.skin.enabled.put(p.a, int(str[1]), {});
        return;
    } else if (eq(cmd, "RESOLUTION")) {
        const i = if (str.len > 1) int(str[1]) else -1;
        if (i >= 0 and i < resolutions.len) p.resolution = @intCast(i);
        return;
    } else if (eq(cmd, "INCLUDE")) {
        if (str.len < 2 or p.depth > 8) return;
        const path = resolve(p, str[1]) orelse return;
        p.includes += 1;
        if (p.includes > max_includes) return error.BadInclude;
        p.depth += 1;
        defer p.depth -= 1;
        try runFile(p, path);
        return;
    } else if (eq(cmd, "IMAGE")) {
        try p.images.append(p.a, if (str.len > 1) resolve(p, str[1]) else null);
        return;
    } else if (eq(cmd, "LR2FONT")) {
        try p.fonts.append(p.a, if (str.len > 1) if (resolve(p, str[1])) |path| bitfont.loadCapped(p.a, p.io, path, &p.fonts_loaded) else null else null);
        return;
    }
    const v = vals(str);
    if (eq(cmd, "STARTINPUT")) {
        p.skin.input_ms = v[1];
    } else if (eq(cmd, "SCENETIME")) {
        p.skin.scene_ms = v[1];
    } else if (eq(cmd, "FADEOUT")) {
        p.skin.fadeout_ms = v[1];
    } else if (eq(cmd, "LOADEND")) {
        p.skin.loadend_ms = v[1];
    } else if (eq(cmd, "SRC_IMAGE")) {
        p.current = null;
        try begin(p, runtimeImage(v[2]) orelse .{ .kind = .image, .src = srcOf(v) });
    } else if (eq(cmd, "SRC_NUMBER")) {
        p.current = null;
        try begin(p, numberOf(v) orelse return);
    } else if (eq(cmd, "SRC_TEXT")) {
        try begin(p, .{ .kind = .text, .ref = v[3], .align_ = v[4], .bitmap = fontOf(p, v[2]) });
    } else if (eq(cmd, "BAR_CENTER") or std.ascii.startsWithIgnoreCase(cmd, "SRC_BAR_") or std.ascii.startsWithIgnoreCase(cmd, "DST_BAR_")) {
        try barLine(p, cmd, v);
    } else if (eq(cmd, "SRC_BARGRAPH")) {
        try begin(p, .{ .kind = .graph, .src = srcOf(v), .ref = v[11] + 100, .dir = v[12] });
    } else if (eq(cmd, "SRC_SLIDER")) {
        try begin(p, .{ .kind = .slider, .src = srcOf(v), .dir = v[11], .range = @floatFromInt(v[12]), .ref = v[13] });
    } else if (eq(cmd, "SRC_GROOVEGAUGE") or eq(cmd, "SRC_GROOVEGAUGE_EX")) {
        const src = srcOf(v);
        const nodes = try p.a.alloc(m.Src, 4);
        const cols: i32 = @max(src.divx, 1);
        const rows: i32 = @max(src.divy, 1);
        const fw = @divTrunc(src.w, cols);
        const fh = @divTrunc(src.h, rows);
        for (nodes, 0..) |*nd, i| {
            const idx: i32 = @intCast(i);
            nd.* = .{ .tex = src.tex, .x = src.x + fw * @mod(idx, cols), .y = src.y + fh * @divTrunc(idx, cols), .w = fw, .h = fh };
        }
        const parts_n = if (v[13] <= 0) 50 else @min(v[13], m.max_parts);
        try begin(p, .{ .kind = .gauge, .nodes = nodes, .parts = parts_n, .dir = v[11] });
    } else if (eq(cmd, "SRC_BGA")) {
        try begin(p, .{ .kind = .bga });
    } else if (eq(cmd, "SRC_JUDGELINE")) {
        try begin(p, .{ .kind = .image, .src = srcOf(v), .lifted = true });
    } else if (eq(cmd, "SRC_LIFT") or eq(cmd, "SRC_HIDDEN")) {
        // Top-down until load knows the height.
        // shortcut: field 12 (line follows lift) is ignored and drawCover links it for hidden only, read it if a skin sets it otherwise.
        try begin(p, .{ .kind = if (eq(cmd, "SRC_LIFT")) .lift_cover else .hidden_cover, .src = srcOf(v), .lifted = true, .disappear_line = if (v[11] > 0) @floatFromInt(v[11]) else -1 });
    } else if (std.mem.startsWith(u8, cmd, "SRC_NOWJUDGE_1P")) {
        const idx: usize = @intCast(std.math.clamp(5 - v[1], 0, 5));
        // As LR2PlaySkinLoader, the judge always rides the lift.
        p.judge_imgs[idx] = .{ .kind = .image, .src = srcOf(v), .lifted = true };
        p.has_judge = true;
        p.judge_shift = v[11] != 1;
    } else if (std.mem.startsWith(u8, cmd, "DST_NOWJUDGE_1P")) {
        const idx: usize = @intCast(std.math.clamp(5 - v[1], 0, 5));
        try applyDst(p, &p.judge_imgs[idx], &p.judge_keys[idx], v);
    } else if (std.mem.startsWith(u8, cmd, "SRC_NOWCOMBO_1P")) {
        const idx: usize = @intCast(std.math.clamp(5 - v[1], 0, 5));
        const src = srcOf(v);
        const n = src.divx * src.divy;
        // LR2PlaySkinLoader.setSrcNowCombo: align 1 means centred here.
        p.judge_nums[idx] = .{ .kind = .number, .src = src, .ref = 104, .digits = m.clampDigits(v[13]), .align_ = if (v[12] == 1) 2 else v[12], .signed = @mod(n, 24) == 0 };
    } else if (std.mem.startsWith(u8, cmd, "DST_NOWCOMBO_1P")) {
        const idx: usize = @intCast(std.math.clamp(5 - v[1], 0, 5));
        var kv = v;
        kv[4] = -v[4]; // LR2 measures combo y from the judge image upward
        if (p.judge_nums[idx].align_ == 2) kv[3] -= @divTrunc(p.judge_nums[idx].digits * v[5], 2);
        try applyDst(p, &p.judge_nums[idx], &p.judge_keys[idx + 6], kv);
    } else if (eq(cmd, "SRC_NOTE") or eq(cmd, "SRC_MINE") or eq(cmd, "SRC_LN_START") or eq(cmd, "SRC_LN_END") or eq(cmd, "SRC_LN_BODY") or eq(cmd, "SRC_LN_BODY_ACTIVE") or eq(cmd, "SRC_LN_BODY_INACTIVE")) {
        const lane = laneOf(p.mode, v[1]) orelse return;
        const n = &p.skin.notes;
        const target = if (eq(cmd, "SRC_NOTE")) &n.note else if (eq(cmd, "SRC_MINE")) &n.mine else if (eq(cmd, "SRC_LN_START")) &n.ln_start else if (eq(cmd, "SRC_LN_END")) &n.ln_end else if (eq(cmd, "SRC_LN_BODY_ACTIVE")) &n.ln_active else &n.ln_body;
        target[lane] = srcOf(v);
    } else if (eq(cmd, "DST_NOTE")) {
        const lane = laneOf(p.mode, v[1]) orelse return;
        if (!p.has_notes) {
            p.has_notes = true;
            const prev = p.current;
            try begin(p, .{ .kind = .notes });
            p.current = prev;
        }
        if (p.skin.notes.lane[lane] == null) {
            p.skin.notes.lane[lane] = .{ @floatFromInt(v[3]), @floatFromInt(v[4] + v[6]), @floatFromInt(v[5]), @floatFromInt(v[6]) };
        }
    } else if (std.mem.startsWith(u8, cmd, "DST_")) {
        const idx = p.current orelse return;
        const known = eq(cmd, "DST_IMAGE") or eq(cmd, "DST_NUMBER") or eq(cmd, "DST_TEXT") or eq(cmd, "DST_BARGRAPH") or eq(cmd, "DST_SLIDER") or eq(cmd, "DST_GROOVEGAUGE") or eq(cmd, "DST_BGA") or eq(cmd, "DST_JUDGELINE") or eq(cmd, "DST_LIFT") or eq(cmd, "DST_HIDDEN");
        if (!known) return;
        var kv = v;
        const o = &p.objects.items[idx];
        // With add_x set, the DST rect is one part wide; beatoraja widens it to all 50.
        if (eq(cmd, "DST_GROOVEGAUGE") and @abs(o.dir) >= 1) kv[5] = o.dir * 50;
        try applyDst(p, o, &p.keys.items[idx], kv);
    } else if (std.mem.startsWith(u8, cmd, "SRC_")) {
        // Unsupported part: later DST lines must not land on the previous object.
        p.current = null;
    }
}

fn readText(a: std.mem.Allocator, io: std.Io, path: []const u8, room: *usize) ![]const u8 {
    const bytes = try fs.readAlloc(a, io, path, room.*);
    room.* -= bytes.len;
    return if (std.unicode.utf8ValidateSlice(bytes)) bytes else core.encoding.toUtf8(a, bytes, .sjis);
}

/// #IF is ignored: a chooser shows every #CUSTOMOPTION, #CUSTOMFILE and #CUSTOMOFFSET.
pub fn customOptions(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const jsonskin.Option {
    var out: std.ArrayList(jsonskin.Option) = .empty;
    var includes: u32 = 0;
    var room: usize = max_skin_bytes;
    var parts: std.ArrayList([]const u8) = .empty;
    try scanOptions(a, io, skinRoot(path), path, &out, 0, &includes, &room, &parts);
    return out.items;
}

fn scanOptions(a: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8, out: *std.ArrayList(jsonskin.Option), depth: u32, includes: *u32, room: *usize, parts: *std.ArrayList([]const u8)) Error!void {
    var lines = std.mem.splitScalar(u8, try readText(a, io, path, room), '\n');
    while (lines.next()) |raw| {
        parts.clearRetainingCapacity();
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, " \r\t"), ',');
        while (it.next()) |s| try parts.append(a, s);
        const f = parts.items;
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(f[0], "#INCLUDE")) {
            if (depth > 8 or f.len < 2) continue;
            const inc = resolvePath(a, io, root, &.{}, f[1]) orelse continue;
            includes.* += 1;
            if (includes.* > max_includes) return error.BadInclude;
            try scanOptions(a, io, root, inc, out, depth + 1, includes, room, parts);
        } else if (eq(f[0], "#CUSTOMOPTION")) {
            if (f.len < 3) continue;
            var items: std.ArrayList([]const u8) = .empty;
            for (f[3..]) |item| {
                const name = std.mem.trim(u8, item, " ");
                if (name.len > 0) try items.append(a, name);
            }
            try out.append(a, .{ .kind = .property, .name = f[1], .choices = items.items, .def = if (items.items.len > 0) items.items[0] else "" });
        } else if (eq(f[0], "#CUSTOMFILE")) {
            if (f.len < 3) continue;
            // A folder that cannot be listed has nothing to choose from.
            const names = jsonskin.wildChoices(a, io, root, skinRel(a, f[2]) orelse continue) catch continue;
            try out.append(a, .{ .kind = .file, .name = f[1], .choices = names, .def = jsonskin.closest(names, if (f.len > 3) f[3] else "") orelse "" });
        } else if (eq(f[0], "#CUSTOMOFFSET")) {
            if (f.len < 3) continue;
            // #CUSTOMOFFSET,name,id,x,y,w,h,r,a: an axis left out is on.
            for (0..jsonskin.Offset.axes.len) |i| {
                if (f.len > i + 3 and int(f[i + 3]) <= 0) continue;
                try out.append(a, .{ .kind = .offset, .name = f[1], .field = @intCast(i) });
            }
        }
    }
}

fn runFile(p: *Parser, path: []const u8) !void {
    const text = try readText(p.a, p.io, path, &p.room);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try line(p, l);
}

/// What "LR2files\Theme\<name>\" stands for: <name>/Play/7key.lr2skin gives <name>, while <name>/7key.lr2skin stays in <name>.
pub fn skinRoot(path: []const u8) []const u8 {
    const d = std.fs.path.dirname(path) orelse ".";
    const parent = std.fs.path.dirname(d) orelse return d;
    const base = std.fs.path.basename(parent);
    if (base.len == 0) return d;
    const grand = std.fs.path.dirname(parent);
    if (std.ascii.eqlIgnoreCase(base, "skins") and (grand == null or !std.ascii.eqlIgnoreCase(std.fs.path.basename(grand.?), "skins"))) return d;
    return parent;
}

pub fn load(skin: *m.Skin, io: std.Io, path: []const u8, mode: core.types.Mode, resolver: *const fn (i32) bool, conf: jsonskin.Conf) ![]const ?[]const u8 {
    const a = skin.arena.allocator();
    var p: Parser = .{ .a = a, .io = io, .skin = skin, .mode = mode, .root = skinRoot(path), .resolver = resolver, .conf = conf };
    // As beatoraja's Skin: without #SCENETIME the screen waits for a key.
    skin.scene_ms = std.math.maxInt(i32);
    try runFile(&p, path);
    const res = resolutions[p.resolution orelse std.mem.indexOfMax(u32, &p.fills)];
    skin.w = @floatFromInt(res[0]);
    skin.h = @floatFromInt(res[1]);
    for (p.objects.items, p.keys.items) |*o, d| {
        o.keys = d.keys.items;
        if (o.disappear_line >= 0) o.disappear_line = skin.h - o.disappear_line;
    }
    if (p.bar) |b| try finishBars(a, b);
    if (p.has_judge) {
        for (&p.judge_imgs, 0..) |*o, i| o.keys = p.judge_keys[i].keys.items;
        for (&p.judge_nums, 0..) |*o, i| o.keys = p.judge_keys[i + 6].keys.items;
        try p.objects.append(a, .{ .kind = .judge, .judge_images = &p.judge_imgs, .judge_numbers = &p.judge_nums, .shift = p.judge_shift });
        // the arrays above live on this stack frame
        const last = &p.objects.items[p.objects.items.len - 1];
        last.judge_images = try a.dupe(m.Object, &p.judge_imgs);
        last.judge_numbers = try a.dupe(m.Object, &p.judge_nums);
    }
    skin.objects = p.objects.items;
    // Last, as #IMAGE lines count their own position.
    for (p.fonts.items) |font| {
        const f = font orelse continue;
        f.first_tex = @intCast(p.images.items.len);
        try p.images.appendSlice(a, f.pages);
    }
    return p.images.items;
}

test "a saved pick selects its #CUSTOMOPTION item, includes too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const play = try std.fs.path.join(a, &.{ root, "play" });
    try fs.mkdirs(std.testing.io, play);
    const path = try std.fs.path.join(a, &.{ play, "s.lr2skin" });
    try fs.write(std.testing.io, path, "#CUSTOMOPTION,T,900,A,B,C,\r\n#INCLUDE,LR2files\\Theme\\x\\play\\i.csv\r\n");
    try fs.write(std.testing.io, try std.fs.path.join(a, &.{ play, "i.csv" }), "#CUSTOMOPTION,U,910,X,Y\n");

    const got = try customOptions(a, std.testing.io, path);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("T", got[0].name);
    try std.testing.expectEqual(@as(usize, 3), got[0].choices.len);
    try std.testing.expectEqualStrings("U", got[1].name);

    var conf: jsonskin.Conf = .{};
    try conf.property.map.put(a, "T", "C");
    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    const none = struct {
        fn f(_: i32) bool {
            return false;
        }
    }.f;
    _ = try load(&skin, std.testing.io, path, .beat7, &none, conf);
    try std.testing.expect(skin.enabled.contains(902));
    try std.testing.expect(!skin.enabled.contains(900));
    try std.testing.expect(skin.enabled.contains(910));
}

test "#CUSTOMFILE and #CUSTOMOFFSET are offered, and a saved pick moves the image and its rect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const frame = try std.fs.path.join(a, &.{ root, "frame" });
    try fs.mkdirs(io, frame);
    for ([_][]const u8{ "a.png", "b.png", "c.png" }) |f| try fs.write(io, try std.fs.path.join(a, &.{ frame, f }), "");
    const play = try std.fs.path.join(a, &.{ root, "play" });
    try fs.mkdirs(io, play);
    const path = try std.fs.path.join(a, &.{ play, "s.lr2skin" });
    try fs.write(io, path,
        \\#CUSTOMFILE,Frame,LR2files\Theme\x\frame\*.png,b
        \\#CUSTOMOFFSET,Pos,40,1,1,0,0,0,0
        \\#IMAGE,LR2files\Theme\x\frame\*.png
        \\#SRC_IMAGE,0,0,0,0,10,10,1,1,0,0
        \\#DST_IMAGE,0,0,5,6,10,10,0,255,255,255,255,0,0,0,0,0,0,0,0,0,40
        \\#DST_IMAGE,0,100,8,6,10,10
    );

    const got = try customOptions(a, io, path);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqual(@as(usize, 3), got[0].choices.len);
    try std.testing.expectEqualStrings("b.png", got[0].def);
    try std.testing.expectEqual(@as(u3, 0), got[1].field);
    try std.testing.expectEqual(@as(u3, 1), got[2].field);

    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    const plain = try load(&skin, io, path, .beat7, &noneEnabled, .{});
    try std.testing.expect(std.mem.endsWith(u8, plain[0].?, "b.png"));
    try std.testing.expectEqual(@as(f32, 5), skin.objects[0].keys[0].x);

    var conf: jsonskin.Conf = .{};
    try conf.file.map.put(a, "Frame", "c.png");
    try conf.offset.map.put(a, "Pos", .{ .x = 2, .y = 3 });
    var picked: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer picked.arena.deinit();
    const images = try load(&picked, io, path, .beat7, &noneEnabled, conf);
    try std.testing.expect(std.mem.endsWith(u8, images[0].?, "c.png"));
    try std.testing.expectEqual(@as(f32, 7), picked.objects[0].keys[0].x);
    try std.testing.expectEqual(@as(f32, 3), picked.objects[0].keys[0].y);
    // The second line names no offset; the first line's moves it too.
    try std.testing.expectEqual(@as(f32, 10), picked.objects[0].keys[1].x);
    try std.testing.expectEqual(@as(f32, 3), picked.objects[0].keys[1].y);
}

test "runtime images become the chart's images and plain colors" {
    try std.testing.expectEqual(m.Kind.stagefile, runtimeImage(100).?.kind);
    try std.testing.expectEqual(m.Kind.backbmp, runtimeImage(101).?.kind);
    try std.testing.expectEqual(m.Kind.banner, runtimeImage(102).?.kind);
    try std.testing.expectEqual(@as(u8, 255), runtimeImage(111).?.src.solid.?[0]);
    try std.testing.expectEqual(@as(u8, 0), runtimeImage(110).?.src.solid.?[0]);
    try std.testing.expectEqual(@as(i32, -1), runtimeImage(150).?.src.tex);
    try std.testing.expect(runtimeImage(99) == null);
}

test "paths that climb out of the skin are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const inner = try std.fs.path.join(a, &.{ root, "skin" });
    try fs.mkdirs(std.testing.io, inner);
    try fs.write(std.testing.io, try std.fs.path.join(a, &.{ inner, "in.png" }), "");
    try fs.write(std.testing.io, try std.fs.path.join(a, &.{ root, "out.png" }), "");
    try std.testing.expect(resolvePath(a, std.testing.io, inner, &.{}, "LR2files\\Theme\\x\\in.png") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), resolvePath(a, std.testing.io, inner, &.{}, "LR2files\\Theme\\x\\..\\out.png"));
    try std.testing.expectEqual(@as(?[]const u8, null), resolvePath(a, std.testing.io, inner, &.{}, "../out.png"));
    try std.testing.expectEqual(@as(?[]const u8, null), resolvePath(a, std.testing.io, inner, &.{}, "/etc/hostname"));
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(std.testing.io, "../out.png", "skin/link.png", .{});
        try std.testing.expectEqual(@as(?[]const u8, null), resolvePath(a, std.testing.io, inner, &.{}, "LR2files\\Theme\\x\\link.png"));
    }
}

test "nested #IF blocks keep the outer skip state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const play = try std.fs.path.join(a, &.{ root, "play" });
    try fs.mkdirs(std.testing.io, play);
    const path = try std.fs.path.join(a, &.{ play, "s.lr2skin" });
    try fs.write(std.testing.io, path,
        \\#IF,999
        \\#IF,999
        \\#SETOPTION,10,1
        \\#ELSE
        \\#SETOPTION,11,1
        \\#ENDIF
        \\#SETOPTION,12,1
        \\#ELSE
        \\#IF,999
        \\#SETOPTION,13,1
        \\#ELSE
        \\#SETOPTION,14,1
        \\#ENDIF
        \\#SETOPTION,15,1
        \\#ENDIF
        \\#SETOPTION,16,1
    );
    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    _ = try load(&skin, std.testing.io, path, .beat7, &noneEnabled, .{});
    for ([_]i32{ 10, 11, 12, 13 }) |op| try std.testing.expect(!skin.enabled.contains(op));
    for ([_]i32{ 14, 15, 16 }) |op| try std.testing.expect(skin.enabled.contains(op));
}

test "skinRoot keeps depth-1 skin folders and unwraps Play subfolders" {
    try std.testing.expectEqualStrings("/data/skins/my_skin", skinRoot("/data/skins/my_skin/7key.lr2skin"));
    try std.testing.expectEqualStrings("/data/skins/my_skin", skinRoot("/data/skins/my_skin/Play/7key.lr2skin"));
    try std.testing.expectEqualStrings("/tmp", skinRoot("/tmp/s.lr2skin"));
}

fn noneEnabled(_: i32) bool {
    return false;
}

test "a skin that includes itself twice is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const play = try std.fs.path.join(a, &.{ root, "play" });
    try fs.mkdirs(std.testing.io, play);
    const path = try std.fs.path.join(a, &.{ play, "s.lr2skin" });
    const once = "#INCLUDE,LR2files\\Theme\\x\\play\\s.lr2skin\n";
    try fs.write(std.testing.io, path, once ++ once);
    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    try std.testing.expectError(error.BadInclude, load(&skin, std.testing.io, path, .beat7, &noneEnabled, .{}));
    try std.testing.expectError(error.BadInclude, customOptions(a, std.testing.io, path));
    // One self-include is only a long chain, which depth ends.
    try fs.write(std.testing.io, path, once);
    _ = try load(&skin, std.testing.io, path, .beat7, &noneEnabled, .{});
}

test "hostile numbers in a CSV skin are bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = try std.fs.path.join(a, &.{ root, "s.lr2skin" });
    try fs.write(std.testing.io, path,
        \\#RESOLUTION
        \\#IF,-2147483648
        \\#ENDIF
        \\#SRC_NUMBER,0,0,0,0,10,10,2147483647,2147483647,0,0,0,0,2147483647
        \\#DST_NUMBER,0,-2147483648,-2147483648,-2147483648,-2147483648,-2147483648
        \\#SRC_GROOVEGAUGE,0,0,0,0,40,10,1,1,0,0,0,0,2147483647
        \\#SRC_NOWCOMBO_1P,0,0,0,0,10,10,2147483647,2147483647,0,0,0,0,-2147483648
        \\#DST_NOWCOMBO_1P,0,0,-2147483648,-2147483648,2147483647,2147483647
    );
    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    _ = try load(&skin, std.testing.io, path, .beat7, &noneEnabled, .{});
    try std.testing.expectEqual(@as(i32, m.max_div), skin.objects[0].src.divx);
    try std.testing.expect(skin.objects[0].digits <= 33); // 32 and a sign
    try std.testing.expectEqual(@as(i32, m.max_parts), skin.objects[1].parts);
}

fn loadText(skin: *m.Skin, tmp: *const std.testing.TmpDir, text: []const u8) !void {
    const path = try std.fmt.allocPrint(skin.arena.allocator(), ".zig-cache/tmp/{s}/s.lr2skin", .{tmp.sub_path});
    try fs.write(std.testing.io, path, text);
    _ = try load(skin, std.testing.io, path, .beat7, &noneEnabled, .{});
}

test "an LR2 HD skin without #RESOLUTION is read at the size its backdrop fills" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body =
        \\#SCENETIME,2600
        \\#STARTINPUT,500
        \\#FADEOUT,400
        \\#SRC_IMAGE,0,0,0,0,10,10,1,1,0,0
        \\#DST_IMAGE,0,0,0,0,1280,720
        \\#DST_IMAGE,0,100,781.5,0,1280,720
    ;
    var hd: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer hd.arena.deinit();
    try loadText(&hd, &tmp, body);
    try std.testing.expectEqual(@as(f32, 1280), hd.w);
    try std.testing.expectEqual(@as(f32, 720), hd.h);
    try std.testing.expectEqual(@as(i32, 2600), hd.scene_ms);
    try std.testing.expectEqual(@as(i32, 500), hd.input_ms);
    try std.testing.expectEqual(@as(i32, 400), hd.fadeout_ms);
    try std.testing.expectEqual(@as(f32, 781), hd.objects[0].keys[1].x);

    var declared: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer declared.arena.deinit();
    try loadText(&declared, &tmp, "#RESOLUTION,0\n" ++ body);
    try std.testing.expectEqual(@as(f32, 640), declared.w);

    var plain: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer plain.arena.deinit();
    try loadText(&plain, &tmp, "#SRC_IMAGE,0,0,0,0,10,10,1,1,0,0\n#DST_IMAGE,0,0,0,0,1280,700\n");
    try std.testing.expectEqual(@as(f32, 480), plain.h);
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), plain.scene_ms);
}

test "LR2 lift parts ride the lift, and the lift cover cuts at its line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    try loadText(&skin, &tmp,
        \\#RESOLUTION,1
        \\#SRC_IMAGE,0,0,0,0,10,10,1,1,0,0
        \\#DST_IMAGE,0,0,50,446,288,30,0,255,255,255,255,2,1,0,0,0,0,0,0,0,3
        \\#SRC_IMAGE,0,0,0,0,10,10,1,1,0,0
        \\#DST_IMAGE,0,0,50,446,288,30
        \\#SRC_JUDGELINE,0,0,0,0,1,1,1,1,0,0
        \\#DST_JUDGELINE,0,0,50,476,288,6
        \\#SRC_LIFT,0,0,0,0,288,482,1,1,0,0,482,0
        \\#DST_LIFT,0,0,50,482,288,482
        \\#SRC_HIDDEN,0,0,0,0,288,482,1,1,0,0
        \\#DST_HIDDEN,0,0,50,0,288,482
        \\#SRC_NOWJUDGE_1P,0,0,0,0,10,10,1,1,0,0
        \\#DST_NOWJUDGE_1P,0,0,50,300,100,30
    );
    const o = skin.objects;
    try std.testing.expect(o[0].lifted and !o[1].lifted and o[2].lifted);
    try std.testing.expectEqual(@as(f32, 476), o[2].keys[0].y);
    try std.testing.expectEqual(m.Kind.lift_cover, o[3].kind);
    try std.testing.expect(o[3].lifted);
    try std.testing.expectEqual(@as(f32, 720 - 482), o[3].disappear_line);
    try std.testing.expectEqual(m.Kind.hidden_cover, o[4].kind);
    try std.testing.expectEqual(@as(f32, -1), o[4].disappear_line);
    try std.testing.expect(o[5].judge_images[5].lifted);
}

test "LR2 song bars become the select list" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var skin: m.Skin = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer skin.arena.deinit();
    try loadText(&skin, &tmp,
        \\#SRC_BAR_BODY,0,0,0,0,10,10,1,1,0,0
        \\#SRC_BAR_BODY,5,0,0,10,10,10,1,1,0,0
        \\#SRC_BAR_BODY,10,0,0,20,10,10,1,1,0,0
        \\#SRC_IMAGE,0,0,0,0,10,10,1,1,0,0
        \\#DST_IMAGE,0,0,0,0,10,10
        \\#DST_BAR_BODY_OFF,3,0,100,200,300,40
        \\#DST_BAR_BODY_ON,3,0,90,200,300,40
        \\#DST_BAR_BODY_OFF,60,0,0,0,1,1
        \\#DST_BAR_BODY_OFF,-1,0,0,0,1,1
        \\#BAR_CENTER,3
        \\#SRC_BAR_TITLE,1,0,0,0
        \\#DST_BAR_TITLE,1,0,99,2,720,34,0,255,255,255,255,1,1,0,0,0,0,1,0,0
        \\#SRC_BAR_LEVEL,2,0,0,0,100,10,10,1,0,0,0,2,2
        \\#DST_BAR_LEVEL,2,0,21,8,30,24
        \\#SRC_BAR_LAMP,4,0,0,0,10,10,1,1,0,0
        \\#DST_BAR_LAMP,4,0,-5,-5,32,50
    );
    try std.testing.expectEqual(@as(usize, 2), skin.objects.len);
    const list = skin.objects[1].songlist.?;
    try std.testing.expect(list.from_top);
    try std.testing.expectEqual(@as(usize, 3), list.center);
    try std.testing.expectEqual(@as(usize, max_bar_places), list.off.len);
    try std.testing.expectEqual(@as(f32, 100), list.off[3].keys[0].x);
    try std.testing.expectEqual(@as(f32, 90), list.on[3].keys[0].x);
    // A missing chart takes LR2's body 5.
    try std.testing.expectEqual(@as(i32, 10), list.off[3].src.set[4].y);
    try std.testing.expectEqual(@as(i32, 0), list.off[3].src.set[0].y);
    try std.testing.expectEqual(@as(usize, 0), list.text[1].ops.len);
    try std.testing.expectEqual(m.Kind.number, list.level[2].kind);
    try std.testing.expectEqual(@as(f32, 21), list.level[2].keys[0].x);
    // LR2's hard lamp also stands in for EX hard, which the skin left out.
    try std.testing.expect(list.lamp[6].keys.len > 0 and list.lamp[7].keys.len > 0);
    try std.testing.expectEqual(@as(usize, 0), list.lamp[5].keys.len);
}

test "lane codes" {
    try std.testing.expectEqual(@as(?u8, 7), laneOf(.beat7, 0));
    try std.testing.expectEqual(@as(?u8, 0), laneOf(.beat7, 1));
    try std.testing.expectEqual(@as(?u8, 6), laneOf(.beat7, 7));
    try std.testing.expectEqual(@as(?u8, null), laneOf(.beat7, 11));
    try std.testing.expectEqual(@as(?u8, 15), laneOf(.beat14, 10));
    try std.testing.expectEqual(@as(?u8, 8), laneOf(.beat14, 11));
    try std.testing.expectEqual(@as(?u8, 5), laneOf(.beat5, 0));
    try std.testing.expectEqual(@as(?u8, 8), laneOf(.popn9, 9));
}
