const std = @import("std");
const c = @import("c");
const gfx = @import("gfx.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const db_mod = @import("../db/db.zig");
const room_mod = @import("../net/room.zig");
const select = @import("select.zig");
const result = @import("result.zig");
const skin_model = @import("../skin/model.zig");
const skin_scene = @import("../skin/scene.zig");
const testing = @import("testing.zig");
const App = @import("app.zig").App;

/// A room's thread can outlive the game's allocator, when the game quits with a request still hanging.
const room_gpa = std.heap.smp_allocator;
/// How long the result waits for scores that may never come, from a player who quit or was refused.
const winner_wait_ms = 30_000;

pub const State = struct {
    room: ?*room_mod.Room = null,
    view: room_mod.View = .{},
    /// The lounge's cursor is on joining, not creating.
    join_row: bool = false,
    joining: bool = false,
    picking: bool = false,
    played_round: u32 = 0,
    chart: ?db_mod.Song = null,
    chart_arena: ?std.heap.ArenaAllocator = null,
    chart_checked: [64]u8 = @splat(0),
    /// From loading to the result screen.
    in_round: bool = false,
    /// Kept here because the view's clock moves as soon as the host starts another round.
    start_tick: u64 = 0,
    result_at: u64 = 0,
    message: []const u8 = "",
    report: room_mod.Report = .{},
};

fn signedIn(a: *const App) bool {
    return a.cfg.ir_url.len > 0 and a.cfg.ir_token.len > 0;
}

pub fn leave(a: *App) void {
    const v = &a.versus;
    if (v.room) |r| r.leave();
    if (v.chart_arena) |*ar| ar.deinit();
    v.* = .{};
    a.skin_state.versus = null;
}

fn createRoom(a: *App) void {
    const v = &a.versus;
    v.message = "";
    // With nothing selected the room opens without a chart, and the host picks one inside it.
    const song = select.selectedSong(&a.sel);
    v.room = room_mod.Room.create(room_gpa, a.io, a.cfg.ir_url, a.cfg.ir_token, if (song) |s| s.sha256 else "", if (song) |s| s.title else "") catch |e| blk: {
        std.log.err("versus room: {t}", .{e});
        v.message = tr("Could not reach the room");
        break :blk null;
    };
}

fn joinRoom(a: *App) void {
    const v = &a.versus;
    a.stopText();
    v.joining = false;
    v.message = "";
    v.room = room_mod.Room.join(room_gpa, a.io, a.cfg.ir_url, a.cfg.ir_token, a.text.items) catch |e| blk: {
        std.log.err("versus room: {t}", .{e});
        v.message = if (e == error.BadCode) tr("No room has that code") else tr("Could not reach the room");
        break :blk null;
    };
}

/// A host's selected chart becomes the room's.
pub fn openScreen(a: *App) void {
    const v = &a.versus;
    if (!signedIn(a)) {
        a.sel.status = tr("Sign in to IR first");
        return;
    }
    a.sfx(.confirm);
    a.scene = .versus;
    v.picking = false;
    const r = v.room orelse return;
    if (!v.view.host) return;
    const song = select.selectedSong(&a.sel) orelse return;
    if (!std.mem.eql(u8, song.sha256, &v.view.sha256)) r.setChart(song.sha256, song.title);
}

fn startPicking(a: *App) void {
    a.versus.picking = true;
    a.sel.status = tr("Open a chart to play it in the room. Esc goes back to the room.");
    a.scene = .select;
}

pub fn pickChart(a: *App, song: db_mod.Song) void {
    const v = &a.versus;
    if (v.room) |r| if (v.view.host and !std.mem.eql(u8, song.sha256, &v.view.sha256)) r.setChart(song.sha256, song.title);
    a.sfx(.confirm);
    stopPicking(a);
}

pub fn stopPicking(a: *App) void {
    a.versus.picking = false;
    a.sel.status = "";
    a.scene = .versus;
}

pub fn key(a: *App, sc: u32) void {
    const v = &a.versus;
    const in_room = v.room != null and v.view.status == .joined;
    switch (sc) {
        c.SDL_SCANCODE_ESCAPE => a.sfx(.back),
        c.SDL_SCANCODE_RETURN => if (v.room == null or (in_room and v.view.host)) a.sfx(.confirm),
        c.SDL_SCANCODE_TAB => if (in_room and v.view.host) a.sfx(.confirm),
        c.SDL_SCANCODE_L => if (in_room) a.sfx(.adjust),
        else => {},
    }
    if (v.joining) {
        switch (sc) {
            c.SDL_SCANCODE_RETURN => joinRoom(a),
            c.SDL_SCANCODE_ESCAPE => {
                a.stopText();
                v.joining = false;
            },
            c.SDL_SCANCODE_BACKSPACE => if (a.text.items.len > 0) {
                a.text.items.len -= 1;
            },
            else => {},
        }
        return;
    }
    const r = v.room orelse {
        switch (sc) {
            c.SDL_SCANCODE_ESCAPE => a.scene = .select,
            c.SDL_SCANCODE_UP, c.SDL_SCANCODE_DOWN => {
                a.sfx(.move);
                v.join_row = !v.join_row;
            },
            // Not a letter key: its own press would land in the code.
            c.SDL_SCANCODE_RETURN => if (v.join_row) {
                v.joining = true;
                a.startText("");
            } else createRoom(a),
            else => {},
        }
        return;
    };
    // A refused or lost room leaves the same way, back to the lounge.
    if (sc == c.SDL_SCANCODE_ESCAPE) return leave(a);
    if (v.view.status != .joined) return;
    switch (sc) {
        c.SDL_SCANCODE_TAB => if (v.view.host) startPicking(a),
        c.SDL_SCANCODE_RETURN => if (v.view.host) r.start(),
        c.SDL_SCANCODE_L => a.cfg.versus_panel_left = !a.cfg.versus_panel_left,
        else => {},
    }
}

fn loadChart(a: *App) void {
    const v = &a.versus;
    if (std.mem.eql(u8, &v.chart_checked, &v.view.sha256)) return;
    v.chart_checked = v.view.sha256;
    v.chart = null;
    if (v.chart_arena) |*ar| {
        _ = ar.reset(.free_all);
    } else v.chart_arena = .init(a.gpa);
    const st = a.db.prepare(db_mod.song_select ++ " WHERE s.sha256=?1 LIMIT 1") catch return;
    defer st.deinit();
    st.bindText(1, &v.view.sha256);
    if (!(st.step() catch false)) return;
    v.chart = db_mod.readSong(v.chart_arena.?.allocator(), st) catch null;
}

/// Runs every frame on every screen.
pub fn tick(a: *App) void {
    const v = &a.versus;
    const r = v.room orelse return;
    v.view = r.snapshot();
    loadChart(a);
    // Not the room's round: one skipped here must not take the last round's score, or a song played alone.
    v.report.round = v.played_round;
    v.report.has_chart = v.chart != null;
    if (v.in_round and a.scene == .play) if (a.session) |s| {
        const snap = s.snapshot();
        v.report.ex = snap.score.exScore();
        v.report.judged = snap.score.passed;
        v.report.gauge = snap.gauge;
    };
    if (v.in_round) v.report.done = a.scene == .result;
    if (v.in_round and a.scene == .result and v.result_at == 0) v.result_at = c.SDL_GetTicks();
    r.setReport(v.report);
    if (a.scene == .select or a.scene == .versus) {
        // The result screen leaves for song select, and a round ends back in its room.
        if (v.in_round) {
            v.in_round = false;
            a.scene = .versus;
        }
        if (v.view.start_round != v.played_round and v.view.start_round != 0) startRound(a);
    }
}

/// The song takes the keyboard from whatever was open over song select.
fn closeOverSelect(a: *App) void {
    a.practice.open = false;
    a.sel.searching = false;
    a.versus.picking = false;
    a.stopText();
}

fn startRound(a: *App) void {
    const v = &a.versus;
    v.played_round = v.view.start_round;
    v.report = .{};
    v.message = "";
    if (c.SDL_GetTicks() >= v.view.start_tick) {
        v.message = tr("That round has already started");
        return;
    }
    const song = v.chart orelse {
        v.message = tr("You do not have this chart");
        return;
    };
    v.in_round = true;
    v.start_tick = v.view.start_tick;
    v.result_at = 0;
    closeOverSelect(a);
    select.startVersus(a, song, v.view.seed);
    a.skin_state.versus = &v.view;
}

/// How far past the room's start a load ended: the song begins there, level with the others.
pub fn lateUs(v: *const State, now: u64) i64 {
    if (!v.in_round or now <= v.start_tick) return 0;
    return @intCast((now - v.start_tick) * 1000);
}

pub fn opponent(v: *const room_mod.View) ?*const room_mod.Player {
    var best: ?*const room_mod.Player = null;
    for (v.players[0..v.count]) |*p| {
        if (p.you) continue;
        if (best == null or p.ex > best.?.ex) best = p;
    }
    return best;
}

/// A skin that reads the versus numbers draws the board itself.
pub fn skinDrawsBoard(skin: *const skin_model.Skin) bool {
    for (skin.objects) |*o| if (o.kind == .number and o.ref >= skin_model.versus_ex and o.ref < skin_model.versus_ex + room_mod.max_players) return true;
    return false;
}

/// A skin with a target number shows the one opponent there; osu! skins have none.
fn skinShowsTarget(skin: *const skin_model.Skin) bool {
    for (skin.objects) |*o| if (o.kind == .number and (o.ref == 121 or o.ref == 151 or o.ref == 153)) return true;
    return false;
}

pub fn fillTarget(a: *App) void {
    const v = &a.versus;
    if (!v.in_round) return;
    const o = opponent(&v.view) orelse return;
    a.view.target_ex = o.ex;
    a.view.target_label = o.name();
    a.view.target_live = true;
    a.skin_state.target_ex = o.ex;
    a.skin_state.target_label = o.name();
    a.skin_state.target_live = true;
}

fn sorted(v: *const room_mod.View, out: *[room_mod.max_players]*const room_mod.Player) []*const room_mod.Player {
    for (v.players[0..v.count], 0..) |*p, i| out[i] = p;
    const list = out[0..v.count];
    std.mem.sort(*const room_mod.Player, list, {}, struct {
        fn f(_: void, l: *const room_mod.Player, r: *const room_mod.Player) bool {
            return shownEx(l) > shownEx(r);
        }
    }.f);
    return list;
}

fn shownEx(p: *const room_mod.Player) u32 {
    return p.final_ex orelse p.ex;
}

/// For what skins have no place for: more than one opponent, no target slot, or a lost connection.
pub fn drawPlayBoard(a: *App) void {
    const v = &a.versus;
    if (!v.in_round) return;
    if (v.view.status == .lost) {
        a.g.textCentered(tr("Connection to the room was lost"), a.g.w / 2, 12 * a.g.unit(), a.g.scaled(14), gfx.amber);
    }
    if (v.view.count < 2) return;
    if (a.play_skin) |sk| {
        if (skinDrawsBoard(sk)) return;
        if (v.view.count == 2 and skinShowsTarget(sk)) return;
    } else if (v.view.count == 2) return; // the built-in deck shows the one opponent as its target

    drawBoard(a, if (a.cfg.versus_panel_left) 12 * a.g.unit() else a.g.w - 232 * a.g.unit(), 84 * a.g.unit());
}

fn drawBoard(a: *App, x: f32, y: f32) void {
    const g = &a.g;
    const v = &a.versus;
    const u = g.unit();
    const row_h = 20 * u;
    var order: [room_mod.max_players]*const room_mod.Player = undefined;
    const list = sorted(&v.view, &order);
    g.panel(x, y, 220 * u, 8 * u + row_h * @as(f32, @floatFromInt(list.len)), "");
    for (list, 0..) |p, i| {
        const ry = y + 4 * u + row_h * @as(f32, @floatFromInt(i));
        const col = if (p.you) gfx.sky else gfx.white;
        g.textClip(p.name(), x + 10 * u, ry, 130 * u, g.scaled(14), col);
        var buf: [13]u8 = undefined;
        g.textRight(result.scoreText(&buf, shownEx(p)), x + 210 * u, ry, g.scaled(14), col);
    }
}

const result_list_top = 200;
const result_row = 22;

/// In 720p units: the built-in result screen puts its grade below this.
pub fn resultListBottom(players: usize) f32 {
    return result_list_top + 34 + result_row * @as(f32, @floatFromInt(players));
}

/// A score not checked yet is shown, and cannot win.
pub fn drawResult(a: *App) void {
    const v = &a.versus;
    if (!v.in_round) return;
    const g = &a.g;
    const u = g.unit();
    const w = if (a.result_skin != null) 330 * u else @min(g.w * 0.36, 420 * u);
    const x = if (a.result_skin != null) 30 * u else g.w * 0.2465 - w / 2;
    const y = if (a.result_skin != null) 124 * u else result_list_top * u + g.bodyInset();
    const row_h = result_row * u;
    var order: [room_mod.max_players]*const room_mod.Player = undefined;
    const list = sorted(&v.view, &order);
    g.panel(x, y, w, (resultListBottom(list.len) - result_list_top) * u, tr("Versus"));
    const top = roundWinner(v, list);
    for (list, 0..) |p, i| {
        const ry = y + 26 * u + row_h * @as(f32, @floatFromInt(i));
        const col = if (top == p) gfx.amber else if (p.you) gfx.sky else gfx.white;
        g.textClip(p.name(), x + 12 * u, ry, w - 128 * u, g.scaled(14), col);
        var buf: [13]u8 = undefined;
        var pending: [17]u8 = undefined;
        const score = result.scoreText(&buf, shownEx(p));
        const label = if (p.final_ex != null) score else std.fmt.bufPrint(&pending, "{s} ...", .{score}) catch "";
        g.textRight(label, x + w - 12 * u, ry, g.scaled(14), col);
    }
}

fn roundWinner(v: *const State, list: []const *const room_mod.Player) ?*const room_mod.Player {
    return winner(list, v.result_at != 0 and c.SDL_GetTicks() - v.result_at >= winner_wait_ms);
}

fn winner(list: []const *const room_mod.Player, waited_out: bool) ?*const room_mod.Player {
    var best: ?*const room_mod.Player = null;
    if (!waited_out) for (list) |p| {
        if (p.has_chart and p.final_ex == null) return null;
    };
    for (list) |p| {
        const ex = p.final_ex orelse continue;
        if (best == null or ex > best.?.final_ex.?) best = p;
    }
    return best;
}

/// A room opened with no chart sends none, so its hash stays unset.
fn hasChart(v: *const room_mod.View) bool {
    return v.sha256[0] != 0;
}

const Seat = enum { idle, no_chart, playing, results, winner };

/// Derived from what the room already sends: it keeps no ready state.
fn seatOf(p: *const room_mod.Player, v: *const room_mod.View, top: ?*const room_mod.Player) Seat {
    if (top == p) return .winner;
    if (!p.has_chart) return if (hasChart(v)) .no_chart else .idle;
    if (v.round == 0) return .idle;
    if (p.done) return .results;
    return if (p.judged > 0) .playing else .idle;
}

pub fn draw(a: *App) void {
    const g = &a.g;
    const v = &a.versus;
    const u = g.unit();
    result.drawFrame(a, tr("Versus"));
    if (v.room == null) return drawLounge(a);
    if (v.view.status == .joined) return drawRoom(a);
    const say = switch (v.view.status) {
        .connecting, .joined => tr("Connecting..."),
        .full => tr("That room is full"),
        .not_found => tr("No room has that code"),
        .failed => tr("Could not reach the room"),
        .lost => tr("Connection to the room was lost"),
    };
    g.textCentered(tr("Room"), g.w / 2, g.h / 2 - 71 * u, g.scaled(32), gfx.white);
    g.textCentered(say, g.w / 2, g.h / 2 - 6 * u, g.scaled(20), if (v.view.status == .connecting) gfx.sky else gfx.amber);
    select.drawCommands(a, &.{.{ .sc = c.SDL_SCANCODE_ESCAPE, .label = tr("Esc Leave") }});
}

/// Rooms are private, so a code takes the place of osu!lazer's room list.
fn drawLounge(a: *App) void {
    const g = &a.g;
    const v = &a.versus;
    const u = g.unit();
    const song = select.selectedSong(&a.sel);
    const body = g.slide(0, g.bodyInset());
    if (song) |s| drawChart(a, s);
    const rw = g.w * 0.462;
    const rx = if (song != null) g.w * 0.498 else (g.w - rw) / 2;
    _ = g.text(tr("Lounge"), rx, 211 * u, g.scaled(32), gfx.white);
    const rh = 80 * u;
    for ([_][]const u8{ tr("Create a room"), tr("Join a room") }, 0..) |label, i| {
        const ry = (276 + 96 * @as(f32, @floatFromInt(i))) * u;
        const join = i == 1;
        const on = join == v.join_row;
        const hover = !v.joining and g.hit(rx, ry, rw, rh);
        const fill = if (on) (if (hover) gfx.hover else gfx.accent) else if (hover) gfx.slab else gfx.plate;
        g.round(rx, ry, rw, rh, 22 * u, fill);
        const label_w = g.text(label, rx + 26 * u, ry + 26 * u, g.scaled(20), if (on) gfx.ink else gfx.white).w;
        const fx = rx + label_w + 50 * u;
        const fw = rw - label_w - 76 * u;
        if (join and v.joining) {
            g.round(fx, ry + 18 * u, fw, 44 * u, 12 * u, gfx.ink);
            var up: [32]u8 = undefined;
            const n = @min(a.text.items.len, up.len);
            var buf: [33]u8 = undefined;
            const code = std.fmt.bufPrint(&buf, "{s}_", .{std.ascii.upperString(up[0..n], a.text.items[0..n])}) catch "";
            g.textClip(code, fx + 16 * u, ry + 26 * u, fw - 32 * u, g.scaled(20), gfx.white);
        } else {
            const value = if (join) tr("Room code") else if (song) |s| s.title else tr("No chart yet");
            g.textClip(value, fx + @max(0, fw - g.measure(value, g.scaled(16))), ry + 29 * u, fw, g.scaled(16), if (on) gfx.ink else gfx.dim);
        }
        if (!v.joining and g.clickIn(rx, ry, rw, rh)) {
            v.join_row = join;
            a.click_key = c.SDL_SCANCODE_RETURN;
        }
    }
    body.end(g);
    drawHelp(a, if (v.join_row) tr("Type the code the host shares, then press Enter.") else tr("Opens a room for the selected chart, or with none for now. Others join with its code."), v.message);
    if (v.joining) {
        select.drawCommands(a, &.{
            .{ .sc = c.SDL_SCANCODE_RETURN, .label = tr("Enter Join") },
            .{ .sc = c.SDL_SCANCODE_ESCAPE, .label = tr("Esc Back") },
        });
    } else select.drawCommands(a, &.{
        .{ .sc = c.SDL_SCANCODE_DOWN, .label = tr("Up/Down Choose") },
        .{ .sc = c.SDL_SCANCODE_RETURN, .label = tr("Enter Open") },
        .{ .sc = c.SDL_SCANCODE_ESCAPE, .label = tr("Esc Back") },
    });
}

fn drawHelp(a: *App, help: []const u8, message: []const u8) void {
    const g = &a.g;
    const u = g.unit();
    const text = if (message.len > 0) message else help;
    const w = @min(g.measure(text, g.scaled(16)), g.w * 0.92);
    g.textClip(text, (g.w - w) / 2, g.h - 71 * u, w, g.scaled(16), if (message.len > 0) gfx.amber else gfx.white);
}

fn drawRoom(a: *App) void {
    const g = &a.g;
    const v = &a.versus;
    const u = g.unit();
    const code_w = g.measure(&v.view.code, g.scaled(32));
    g.textRight(&v.view.code, g.w * 0.96, 13 * u, g.scaled(32), gfx.accent);
    g.textRight(tr("Room code"), g.w * 0.96 - 16 * u - code_w, 26 * u, g.scaled(14), gfx.dim);

    const body = g.slide(0, g.bodyInset());
    const rx = g.w * 0.498;
    const rw = g.w * 0.462;
    const label_w = g.text(tr("Players"), rx, 110 * u, g.scaled(24), gfx.white).w;
    g.fmt(rx + label_w + 14 * u, 117 * u, g.scaled(16), gfx.dim, "{d} / {d}", .{ v.view.count, room_mod.max_players });
    var order: [room_mod.max_players]*const room_mod.Player = undefined;
    const list = sorted(&v.view, &order);
    const top_player = roundWinner(v, list);
    for (list, 0..) |p, i| drawPlayer(a, p, top_player, rx, (158 + 47 * @as(f32, @floatFromInt(i))) * u, rw);
    drawChart(a, v.chart);
    const active = v.view.host and hasChart(&v.view);
    const sy = 546 * u;
    const h = 54 * u;
    g.round(rx, sy, rw, h, h / 2, if (!active) gfx.plate else if (g.hit(rx, sy, rw, h)) gfx.hover else gfx.accent);
    g.textCentered(if (v.view.host) tr("Start") else tr("Waiting for the host"), rx + rw / 2, sy + 15 * u, g.scaled(16), if (active) gfx.ink else gfx.dim);
    if (active and g.clickIn(rx, sy, rw, h)) a.click_key = c.SDL_SCANCODE_RETURN;
    body.end(g);
    drawHelp(a, tr("Everyone plays with the same seed, in LN mode, with no assist options."), if (v.view.order_failed) tr("The room did not take that") else v.message);

    const board = if (a.cfg.versus_panel_left) tr("L Score board: left") else tr("L Score board: right");
    if (v.view.host) {
        select.drawCommands(a, &.{
            .{ .sc = c.SDL_SCANCODE_RETURN, .label = tr("Enter Start") },
            .{ .sc = c.SDL_SCANCODE_TAB, .label = tr("Tab Change chart") },
            .{ .sc = c.SDL_SCANCODE_L, .label = board },
            .{ .sc = c.SDL_SCANCODE_ESCAPE, .label = tr("Esc Leave") },
        });
    } else select.drawCommands(a, &.{
        .{ .sc = c.SDL_SCANCODE_L, .label = board },
        .{ .sc = c.SDL_SCANCODE_ESCAPE, .label = tr("Esc Leave") },
    });
}

fn drawPlayer(a: *App, p: *const room_mod.Player, top_player: ?*const room_mod.Player, x: f32, y: f32, w: f32) void {
    const g = &a.g;
    const u = g.unit();
    const v = &a.versus.view;
    const seat = seatOf(p, v, top_player);
    var buf: [13]u8 = undefined;
    const score = if (v.round == 0 or (p.final_ex == null and p.judged == 0)) "" else result.scoreText(&buf, shownEx(p));
    const score_col = if (seat == .winner) gfx.amber else if (p.final_ex == null) gfx.sky else gfx.white;
    if (p.you) g.round(x, y, w, 44 * u, 14 * u, gfx.sheet);
    const ty = y + 11 * u;
    const right = x + w - 16 * u;
    g.textRight(score, right, ty, g.scaled(16), score_col);
    var tx = right - @max(90 * u, g.measure(score, g.scaled(16)) + 12 * u);
    const tag: struct { []const u8, gfx.Color } = switch (seat) {
        .idle => .{ "", gfx.dim },
        .no_chart => .{ tr("NO CHART"), gfx.amber },
        .playing => .{ tr("PLAYING"), gfx.sky },
        .results => .{ tr("RESULTS"), gfx.dim },
        .winner => .{ tr("WINNER"), gfx.amber },
    };
    g.textRight(tag[0], tx, ty + u, g.scaled(14), tag[1]);
    tx -= g.measure(tag[0], g.scaled(14)) + 16 * u;
    if (p.host) {
        g.textRight(tr("HOST"), tx, ty + u, g.scaled(14), gfx.sky);
        tx -= g.measure(tr("HOST"), g.scaled(14)) + 16 * u;
    }
    g.textClip(p.name(), x + 16 * u, ty, tx - x - 16 * u, g.scaled(16), if (p.you) gfx.sky else gfx.white);
}

fn drawChart(a: *App, chart: ?db_mod.Song) void {
    const g = &a.g;
    const v = &a.versus;
    const u = g.unit();
    const x = g.w * 0.04;
    const w = g.w * 0.413;
    const song = chart orelse {
        g.round(x, 122 * u, w, 460 * u, 30 * u, gfx.plate);
        const missing = hasChart(&v.view);
        const title = if (missing) v.view.title() else tr("No chart yet");
        const hint = if (missing) tr("You do not have this chart") else if (v.view.host) tr("Tab opens song select to pick one.") else "";
        g.textClip(title, x + 24 * u, 306 * u, w - 48 * u, g.scaled(24), gfx.white);
        g.textClip(hint, x + 24 * u, 352 * u, w - 48 * u, g.scaled(16), if (missing) gfx.amber else gfx.dim);
        return;
    };
    select.updateJacket(a, song);
    g.textClip(song.genre, x, 120 * u, w * 0.55, g.scaled(16), gfx.dim);
    const diff = select.difficultyName(song.difficulty);
    const level = song.shownLevel();
    const lw = @min(g.measure(level, g.scaled(16)), 0.18 * w);
    g.textClip(level, x + w - lw, 120 * u, lw, g.scaled(16), gfx.sky);
    g.textRight(if (diff.len > 0) diff else tr("LEVEL"), x + w - lw - 8 * u, 120 * u, g.scaled(16), gfx.sky);
    select.drawCover(a, .{ .label = song.title, .song = song }, x, 158 * u, w, 374 * u, false);
    select.drawMetadata(g, song, x, 562 * u, w);
}

pub fn drawCountdown(a: *App) void {
    const v = &a.versus;
    if (!v.in_round) return;
    const now = c.SDL_GetTicks();
    if (now >= v.start_tick) return;
    var buf: [16]u8 = undefined;
    a.g.textCentered(std.fmt.bufPrint(&buf, "{d}", .{(v.start_tick - now) / 1000 + 1}) catch "", a.g.w / 2, a.g.h * 0.2, a.g.scaled(72), gfx.white);
}

test "the opponent is the best other player, and only a checked score wins" {
    var v: room_mod.View = .{ .count = 3 };
    v.players[0] = .{ .you = true, .ex = 500 };
    v.players[1] = .{ .ex = 10, .final_ex = 900 };
    v.players[2] = .{ .ex = 20 };
    try std.testing.expectEqual(&v.players[2], opponent(&v).?);
    var order: [room_mod.max_players]*const room_mod.Player = undefined;
    const list = sorted(&v, &order);
    try std.testing.expectEqual(&v.players[1], list[0]);
    try std.testing.expectEqual(&v.players[1], winner(list, false).?);
    v.players[2].has_chart = true;
    try std.testing.expect(winner(list, false) == null);
    try std.testing.expectEqual(&v.players[1], winner(list, true).?);
    v.players[1].final_ex = null;
    try std.testing.expect(winner(list, true) == null);
    v.count = 1;
    try std.testing.expect(opponent(&v) == null);
}

test "a player's card follows the round" {
    var p: room_mod.Player = .{};
    var v: room_mod.View = .{};
    try std.testing.expectEqual(Seat.idle, seatOf(&p, &v, null));
    v.sha256 = @splat('a');
    try std.testing.expectEqual(Seat.no_chart, seatOf(&p, &v, null));
    p.has_chart = true;
    try std.testing.expectEqual(Seat.idle, seatOf(&p, &v, null));
    v.round = 1;
    try std.testing.expectEqual(Seat.idle, seatOf(&p, &v, null));
    p.judged = 5;
    try std.testing.expectEqual(Seat.playing, seatOf(&p, &v, null));
    p.done = true;
    try std.testing.expectEqual(Seat.results, seatOf(&p, &v, null));
    try std.testing.expectEqual(Seat.winner, seatOf(&p, &v, &p));
}

test "a skin reading the versus numbers replaces the board, and they read the room" {
    var objects = [_]skin_model.Object{.{ .kind = .number, .ref = skin_model.versus_ex + 1 }};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var skin: skin_model.Skin = .{ .arena = arena };
    try std.testing.expect(!skinDrawsBoard(&skin));
    skin.objects = &objects;
    try std.testing.expect(skinDrawsBoard(&skin));
    try std.testing.expect(!skinShowsTarget(&skin));
    objects[0].ref = 121;
    try std.testing.expect(skinShowsTarget(&skin));
    var v: room_mod.View = .{ .count = 1 };
    v.players[0] = .{ .ex = 7, .judged = 3, .final_ex = 8 };
    var st: skin_scene.State = .{ .versus = &v };
    try std.testing.expectEqual(@as(?i64, 8), st.num(skin_model.versus_ex));
    try std.testing.expectEqual(@as(?i64, 3), st.num(skin_model.versus_judged));
    try std.testing.expect(st.opt(skin_model.versus_present));
    try std.testing.expect(!st.opt(skin_model.versus_present + 1));
}

test "a round closes what was open over song select" {
    const a = try testing.open();
    defer testing.close(a);
    a.practice.open = true;
    a.sel.searching = true;
    a.startText("x");
    closeOverSelect(a);
    try std.testing.expect(!a.practice.open and !a.sel.searching and !a.text_active);
}

test "the versus screen needs a sign-in, and its lounge goes back to song select" {
    const a = try testing.open();
    defer testing.close(a);
    a.cfg.ir_token = "";
    openScreen(a);
    try std.testing.expectEqual(.select, a.scene);
    a.cfg.ir_url = "http://127.0.0.1:1";
    a.cfg.ir_token = "t";
    openScreen(a);
    try std.testing.expectEqual(.versus, a.scene);
    key(a, c.SDL_SCANCODE_DOWN);
    key(a, c.SDL_SCANCODE_RETURN);
    try std.testing.expect(a.versus.joining and a.text_active);
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expect(!a.versus.joining and a.versus.join_row);
    try std.testing.expectEqual(.versus, a.scene);
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expectEqual(.select, a.scene);
}

test "a pad leaves the lounge, and a room code keeps the letters bound to it" {
    const a = try testing.open();
    defer testing.close(a);
    a.cfg.beatoraja_select = true;
    a.scene = .versus;
    a.versus.joining = true;
    try std.testing.expect(!select.pad(a, a.cfg.p1[1], true, false));
    try std.testing.expect(a.versus.joining);
    a.versus.joining = false;
    try std.testing.expect(select.pad(a, a.cfg.p1[1], true, false));
    try std.testing.expectEqual(.select, a.scene);
}

test "a load that ends after the room's start begins the song as far in" {
    var v: State = .{ .start_tick = 10_000 };
    try std.testing.expectEqual(@as(i64, 0), lateUs(&v, 12_000));
    v.in_round = true;
    try std.testing.expectEqual(@as(i64, 0), lateUs(&v, 9_000));
    try std.testing.expectEqual(@as(i64, 2_500_000), lateUs(&v, 12_500));
}

test "the room finds its chart, leaves for the lounge, and a finished round comes back to it" {
    const a = try testing.open();
    defer testing.close(a);
    const sha: [64]u8 = @splat('a');
    try a.db.exec(std.fmt.comptimePrint("INSERT INTO song(path,folder,sha256,md5,title,level) VALUES('/c/1.bms','/c','{s}','md5','Room','2')", .{&sha}));
    // No thread: the room is only the state the game reads.
    var r: room_mod.Room = undefined;
    r.lock = c.SDL_CreateMutex() orelse return error.NoMutex;
    defer c.SDL_DestroyMutex(r.lock);
    r.quit = .init(false);
    r.view = .{ .status = .joined, .sha256 = sha };
    a.versus.room = &r;
    defer leave(a);
    a.versus.in_round = true;
    tick(a);
    try std.testing.expectEqual(.versus, a.scene);
    try std.testing.expect(!a.versus.in_round);
    try std.testing.expectEqualStrings("/c/1.bms", a.versus.chart.?.path);
    try std.testing.expect(r.report.has_chart);
    r.view.sha256 = @splat('b');
    tick(a);
    try std.testing.expect(a.versus.chart == null);
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expect(r.quit.load(.acquire));
    try std.testing.expect(a.versus.room == null);
    try std.testing.expectEqual(.versus, a.scene);
}

test "the host picks the room's chart on song select, and Esc there goes back to the room" {
    const a = try testing.open();
    defer testing.close(a);
    const sha: [64]u8 = @splat('c');
    try a.db.exec(std.fmt.comptimePrint("INSERT INTO song(path,folder,sha256,md5,title,level) VALUES('/c/1.bms','/c','{s}','md5','Picked','2')", .{&sha}));
    var r: room_mod.Room = undefined;
    r.gpa = std.testing.allocator;
    r.lock = c.SDL_CreateMutex() orelse return error.NoMutex;
    defer c.SDL_DestroyMutex(r.lock);
    r.quit = .init(false);
    r.want_sha = null;
    r.want_title = &.{};
    defer r.gpa.free(r.want_title);
    r.view = .{ .status = .joined, .host = true };
    a.versus.room = &r;
    defer leave(a);
    a.scene = .versus;
    tick(a);
    key(a, c.SDL_SCANCODE_TAB);
    try std.testing.expect(a.versus.picking and a.scene == .select);
    select.key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expect(!a.versus.picking and a.scene == .versus and a.running);
    key(a, c.SDL_SCANCODE_TAB);
    a.sel.view = .folder;
    a.sel.folder = "/c";
    select.reload(a);
    select.key(a, c.SDL_SCANCODE_RETURN);
    try std.testing.expectEqual(.versus, a.scene);
    try std.testing.expectEqualSlices(u8, &sha, &r.want_sha.?);
    try std.testing.expectEqualStrings("Picked", r.want_title);
}
