const std = @import("std");
const select = @import("select.zig");
const c = @import("c");
const core = @import("actuon_core");
const gfx = @import("gfx.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const app_mod = @import("app.zig");
const play = @import("play.zig");
const versus_mod = @import("versus.zig");
const db_mod = @import("../db/db.zig");
const skin_scene = @import("../skin/scene.zig");
const ir = @import("../net/ir.zig");
const session_mod = @import("../game/session.zig");
const testing = @import("testing.zig");
const App = app_mod.App;

pub const clear_names = [_][]const u8{ "No play", "Failed", "Assist easy", "Light assist", "Easy clear", "Normal clear", "Hard clear", "EX hard clear", "Full combo", "Perfect", "MAX" };

pub fn scoreText(buf: *[13]u8, score: u32) []const u8 {
    var n = score;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) return buf[i..];
        if ((buf.len - i) % 4 == 3) {
            i -= 1;
            buf[i] = ',';
        }
    }
}

test "scores group thousands without padding or truncating" {
    var buf: [13]u8 = undefined;
    try std.testing.expectEqualStrings("0", scoreText(&buf, 0));
    try std.testing.expectEqualStrings("1,457", scoreText(&buf, 1457));
    try std.testing.expectEqualStrings("4,294,967,295", scoreText(&buf, std.math.maxInt(u32)));
}

/// Covers the widest window a hit can land in.
pub const timing_bins = 61;
const timing_bin_us = 5_000;
const offset_min_hits = 32;

pub const TimingStats = struct {
    /// From the earliest to the latest.
    bins: [timing_bins]u32 = @splat(0),
    hits: u32 = 0,
    mean_fast_us: i32 = 0,
    deviation_us: u32 = 0,

    pub fn suggestedOffsetMs(t: *const TimingStats, current_ms: i32) ?i32 {
        if (t.hits < offset_min_hits) return null;
        return current_ms - @divTrunc(t.mean_fast_us, 1000);
    }
};

/// Hits a key press made: a POOR or a miss has no timing worth reading.
pub fn timingStats(hits: []const session_mod.TimedHit) TimingStats {
    var t: TimingStats = .{};
    var sum: i64 = 0;
    var square: f64 = 0;
    for (hits) |h| {
        if (!session_mod.isTimedHit(h.judge)) continue;
        t.hits += 1;
        sum += h.fast_us;
        square += @as(f64, @floatFromInt(h.fast_us)) * @as(f64, @floatFromInt(h.fast_us));
        const bin = @divFloor(h.fast_us + timing_bin_us / 2, timing_bin_us);
        t.bins[@intCast(std.math.clamp(timing_bins / 2 - bin, 0, timing_bins - 1))] += 1;
    }
    if (t.hits == 0) return t;
    const n: f64 = @floatFromInt(t.hits);
    const mean = @as(f64, @floatFromInt(sum)) / n;
    t.mean_fast_us = @intFromFloat(mean);
    t.deviation_us = @intFromFloat(@sqrt(@max(square / n - mean * mean, 0)));
    return t;
}

pub const State = struct {
    timing: TimingStats = .{},
    /// A skin has no place for the graph, so a key brings it over the skin.
    timing_shown: bool = false,
    title_buf: [256]u8 = undefined,
    title: []const u8 = "",
    course: ?struct { played: usize, total: usize } = null,
    snap: session_mod.Snapshot = .{},
    clear: core.types.Clear = .failed,
    notes: u32 = 0,
    prev_ex: u32 = 0,
    prev_clear: u8 = 0,
    save_failed: bool = false,
    /// The skin reloads over the real result once, since its load picks and plays the voice.
    skin_fresh: bool = false,
    /// The clear or fail sound, cut when the screen is left; it can be a whole song.
    music_slot: ?u8 = null,
    recorded: bool = false,
    shown_at: u64 = 0,
    leave_at: u64 = 0,
    ir_used: bool = false,
    paused: bool = false,
    assisted: bool = false,
    board: ?*ir.Board = null,
};

pub fn dropBoard(a: *App) void {
    if (a.res.board) |b| b.release();
    a.res.board = null;
    a.skin_state.ir_board = null;
}

/// A score and its replay land together, or the IR would be asked to verify a score with nothing behind it.
fn saveLocal(a: *App, s: *session_mod.Session, snap: session_mod.Snapshot, bytes: ?[]const u8, natural: bool) !void {
    const r = &a.res;
    const ln_mode = @backingInt(s.params.rec.ln_mode);
    try a.db.exec("BEGIN IMMEDIATE");
    const mode = try db_mod.scoreMode(a.db, &s.chart.sha256, @backingInt(a.load_params.rec.ln_mode), ln_mode);
    {
        const look = try a.db.prepare("SELECT ex, " ++ db_mod.lamp ++ " FROM score c WHERE sha256=?1 AND mode=?2");
        defer look.deinit();
        look.bindText(1, &s.chart.sha256);
        look.bindInt(2, mode);
        if (try look.step()) {
            r.prev_ex = @intCast(look.int(0));
            r.prev_clear = @intCast(look.int(1));
        }
    }
    const sc = &snap.score;
    const cleared = @backingInt(r.clear) >= @backingInt(core.types.Clear.easy) or r.clear == .assist_easy or r.clear == .light_assist_easy;
    var counts: [6]u32 = undefined;
    for (&counts, sc.counts) |*d, v| d.* = v[0] + v[1];
    const date = wallClock();
    var score: db_mod.ScoreIn = .{
        .sha256 = &s.chart.sha256,
        .mode = mode,
        .clear = @backingInt(r.clear),
        .ex = sc.exScore(),
        .counts = counts,
        .max_combo = sc.max_combo,
        .miss = sc.bp(s.chart.total_notes),
        .cleared = @intFromBool(cleared),
        .date = date,
    };
    // An assisted play keeps its lamp alone; min_bp's own "no play" value lets the MIN keep the best.
    if (bytes == null) score = .{ .sha256 = &s.chart.sha256, .mode = mode, .clear = 0, .assist = @backingInt(r.clear), .ex = 0, .counts = @splat(0), .max_combo = 0, .miss = std.math.maxInt(i32), .cleared = @intFromBool(cleared), .date = date };
    try db_mod.recordScore(a.db, score);
    if (bytes) |data| {
        const ins = try a.db.prepare("INSERT INTO replay(sha256,date,ex,clear,data,ln_mode,max_combo,miss,quit) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)");
        defer ins.deinit();
        ins.bindText(1, &s.chart.sha256);
        ins.bindInt(2, date);
        ins.bindInt(3, sc.exScore());
        ins.bindInt(4, @backingInt(r.clear));
        ins.bindBlob(5, data);
        ins.bindInt(6, ln_mode);
        ins.bindInt(7, score.max_combo);
        ins.bindInt(8, score.miss);
        ins.bindInt(9, @intFromBool(!natural));
        _ = try ins.step();
        try db_mod.pruneReplays(a.db, &s.chart.sha256, ln_mode);
    }
    try a.db.exec("COMMIT");
    r.recorded = true;
}

pub fn capture(a: *App, s: *session_mod.Session, snap: session_mod.Snapshot, natural: bool) void {
    const r = &a.res;
    const n = @min(s.chart.title.len, r.title_buf.len);
    @memcpy(r.title_buf[0..n], s.chart.title[0..n]);
    r.title = r.title_buf[0..n];
    r.course = null;
    r.snap = snap;
    r.notes = s.chart.total_notes;
    r.timing = if (s.params.autoplay) .{} else timingStats(s.timed_hits.items);
    r.timing_shown = false;
    const finished = natural and !snap.failed;
    r.clear = s.sim.clear(finished);
    r.assisted = s.params.assist.any();
    if (r.assisted and @backingInt(r.clear) >= @backingInt(core.types.Clear.light_assist_easy)) {
        r.clear = if (s.params.assist.judging()) .assist_easy else .light_assist_easy;
    }
    if (a.cfg.judge_auto_adjust and natural and !s.params.autoplay and s.params.replay == null and s.params.practice == null) {
        if (r.timing.suggestedOffsetMs(a.cfg.judge_offset_ms)) |ms| a.cfg.judge_offset_ms = ms;
    }
    r.recorded = false;
    r.save_failed = false;
    r.prev_ex = 0;
    r.prev_clear = 0;
    r.ir_used = false;
    dropBoard(a);
    select.dropBoard(a);
    r.paused = s.was_paused;
    r.shown_at = c.SDL_GetTicks();
    r.leave_at = 0;
    r.skin_fresh = false;
    r.music_slot = a.sfx_slot;
    a.sfx(if (r.clear == .failed) .fail else .clear);
    if (!a.record or s.was_paused) return;

    const bytes: ?[]u8 = if (r.assisted) null else s.replayBytes() catch |e| {
        std.log.err("replay encoding failed: {t}", .{e});
        r.save_failed = true;
        return;
    };
    defer if (bytes) |b| s.gpa.free(b);
    saveLocal(a, s, snap, bytes, natural) catch |e| {
        std.log.err("score save failed: {t}", .{e});
        a.db.exec("ROLLBACK") catch {};
        r.recorded = false;
        r.save_failed = true;
        return;
    };
    // An assisted play has no replay, so it never reaches the IR.
    const replay = bytes orelse return;
    // A play left early would rank on the server as if it had reached the end. The server ranks LN plays only.
    if (natural and s.params.rec.ln_mode == .ln and a.cfg.ir_url.len > 0 and a.cfg.ir_token.len > 0 and
        irSends(a.cfg.ir_send_failed, r.clear, a.versus.in_round)) r.board = ir.startUpload(a.gpa, a.io, a.cfg.ir_url, a.cfg.ir_token, &s.chart.sha256, s.params.path, replay, if (a.versus.in_round) &a.versus.view.code else "");
    r.ir_used = r.board != null;
}

/// A versus round always sends, so the room sees every player's result.
fn irSends(send_failed: bool, clear: core.types.Clear, versus: bool) bool {
    return send_failed or clear != .failed or versus;
}

fn wallClock() i64 {
    var ms: c.SDL_Time = 0;
    if (!c.SDL_GetCurrentTime(&ms)) return 0;
    return @divTrunc(ms, std.time.ns_per_s);
}

pub fn rankOf(ex: u32, notes: u32) []const u8 {
    if (notes == 0) return "F";
    const rate = @as(f64, @floatFromInt(ex)) / @as(f64, @floatFromInt(notes * 2));
    const steps = [_]struct { f64, []const u8 }{ .{ 8.0 / 9.0, "AAA" }, .{ 7.0 / 9.0, "AA" }, .{ 6.0 / 9.0, "A" }, .{ 5.0 / 9.0, "B" }, .{ 4.0 / 9.0, "C" }, .{ 3.0 / 9.0, "D" }, .{ 2.0 / 9.0, "E" } };
    for (steps) |st| if (rate >= st[0]) return st[1];
    return "F";
}

fn irLabel(r: *const State, buf: []u8) []const u8 {
    const b = r.board orelse return "";
    return switch (b.state.load(.acquire)) {
        ir.Board.pending => tr("IR: uploading..."),
        ir.Board.accepted => b.placeText(buf),
        else => tr("IR: upload failed"),
    };
}

fn drawSkinned(a: *App, sk: *@import("../skin/model.zig").Skin) void {
    const g = &a.g;
    const r = &a.res;
    const st = &a.skin_state;
    st.snap = r.snap;
    st.clear = r.clear;
    st.show_clear = true;
    st.best_ex = r.prev_ex;
    st.best_clear = r.prev_clear;
    st.ir_board = r.board;
    if (!r.skin_fresh) {
        r.skin_fresh = true;
        // What play left in the timers would fire here, its fade out above all.
        st.timers = @splat(-1);
        a.reloadResultSkin();
        // The skin's clock starts now, so a slow load doesn't eat its opening.
        r.shown_at = c.SDL_GetTicks();
    }
    const skin = a.result_skin orelse sk;
    const now = c.SDL_GetTicks();
    const shown: i64 = @intCast(now - r.shown_at);
    st.timers[1] = if (shown >= skin.input_ms) skin.input_ms else -1;
    if (r.board) |b| {
        b.update();
        if (st.timers[172] < 0) st.timers[172] = shown;
        const done: usize = switch (b.state.load(.acquire)) {
            ir.Board.pending => 0,
            ir.Board.accepted => 173,
            else => 174,
        };
        if (done != 0 and st.timers[done] < 0) st.timers[done] = shown;
    }
    skin_scene.drawStatic(g, skin, st, shown);
    // Skins have nowhere to put this, so it goes on top, in a corner they rarely fill.
    if (r.ir_used) {
        const u = g.unit();
        const size = g.scaled(14);
        var place: [64]u8 = undefined;
        const label = irLabel(r, &place);
        const w = g.measure(label, size) + 24 * u;
        g.panel(g.w - w - 12 * u, g.h - 44 * u, w, 32 * u, "");
        g.textRight(label, g.w - 24 * u, g.h - 37 * u, size, gfx.sky);
    }
    if (r.leave_at != 0 and now - r.leave_at >= @as(u64, @intCast(std.math.clamp(skin.fadeout_ms, 0, 5000)))) a.scene = .select;
}

pub fn drawFrame(a: *App, title: []const u8) void {
    const g = &a.g;
    const u = g.unit();
    const x = g.w * 0.04;
    g.rect(0, 71 * u, g.w, @max(1, u), gfx.rule);
    g.disc(x + 23 * u, 36 * u, 23 * u, if (g.hit(x, 13 * u, 46 * u, 46 * u)) gfx.slab else gfx.plate);
    g.arrow(x + 23 * u, 36 * u, 18 * u, 2 * u, gfx.dim);
    if (g.clickIn(x, 13 * u, 46 * u, 46 * u)) a.click_key = c.SDL_SCANCODE_ESCAPE;
    _ = g.text(title, x + 72 * u, 19 * u, g.scaled(24), gfx.white);
    g.rect(0, g.h - 88 * u, g.w, 88 * u, gfx.plate);
    g.rect(0, g.h - 88 * u, g.w, @max(1, u), gfx.rule);
}

fn drawRecord(a: *App) void {
    const g = &a.g;
    const r = &a.res;
    const u = g.unit();
    var right = g.w * 0.96;
    if (r.ir_used) {
        var place: [64]u8 = undefined;
        const label = irLabel(r, &place);
        g.textRight(label, right, 26 * u, g.scaled(14), gfx.sky);
        right -= g.measure(label, g.scaled(14)) + 28 * u;
    }
    if (r.recorded) {
        var buf: [96]u8 = undefined;
        const lamp = std.fmt.bufPrint(&buf, "{s}  {s}", .{ tr("Best lamp"), clear_names[r.prev_clear] }) catch "";
        g.textRight(lamp, right, 26 * u, g.scaled(14), gfx.dim);
        right -= g.measure(lamp, g.scaled(14)) + 28 * u;
        if (!r.assisted) {
            var score: [13]u8 = undefined;
            const best = std.fmt.bufPrint(&buf, "{s}  {s}", .{ tr("Best"), scoreText(&score, r.prev_ex) }) catch "";
            return g.textRight(best, right, 26 * u, g.scaled(14), gfx.dim);
        }
    }
    const status = if (r.recorded) tr("ASSIST: LAMP ONLY") else if (r.paused) tr("NOT RECORDED: PAUSED") else if (r.save_failed) tr("NOT RECORDED: SAVE FAILED") else tr("NOT RECORDED");
    g.textRight(status, right, 26 * u, g.scaled(14), if (r.recorded or r.paused or r.save_failed) gfx.amber else gfx.dim);
}

fn drawHeadline(a: *App, age: u64, ex: u32) void {
    const g = &a.g;
    const r = &a.res;
    const st = &a.skin_state;
    const u = g.unit();
    const x = g.w * 0.04;
    const w = g.w * 0.413;
    const cx = x + w / 2;
    const y = 122 * u;
    const h = 460 * u;
    const radius = 30 * u;
    if (st.stagefile orelse st.backbmp orelse st.banner) |tex| {
        g.cover(tex, x, y, w, h, radius, .{ .enter_ms = age });
        const shade = gfx.rgb(0x03091c);
        g.vgrad(x, y, w, h * 0.44, shade.alpha(153), shade.alpha(224));
        g.rect(x, y + h * 0.44, w, h * 0.56, shade.alpha(224));
        g.corners(x, y, w, h, radius, gfx.bg);
    } else g.round(x, y, w, h, radius, gfx.sheet);

    const tw = @min(g.measure(r.title, g.scaled(24)), w - 40 * u);
    const compact = a.versus.in_round;
    g.textClip(r.title, cx - tw / 2, if (compact) 133 * u else 157 * u, tw, g.scaled(24), gfx.white);
    var buf: [128]u8 = undefined;
    const detail = if (r.course) |course|
        std.fmt.bufPrint(&buf, "{s}  {d} / {d}", .{ tr("Course"), course.played, course.total }) catch ""
    else blk: {
        var level: [24]u8 = undefined;
        const suffix = if (st.playlevel > 0) std.fmt.bufPrint(&level, " {d}", .{st.playlevel}) catch "" else "";
        break :blk std.fmt.bufPrint(&buf, "{s}  ·  {s}{s}", .{ select.modeName(@backingInt(st.mode)), select.difficultyName(st.difficulty), suffix }) catch "";
    };
    g.textCentered(detail, cx, if (compact) 167 * u else 189 * u, g.scaled(16), gfx.white);

    const top = if (compact) versus_mod.resultListBottom(a.versus.view.count) else 214;
    const grade = gradeBox(top);
    g.rank(rankOf(ex, r.notes), cx, grade[0] * u, @min(grade[1] * u, w * 0.36) * (0.75 + 0.25 * gfx.space(age)), gfx.accent);
    const rate = if (r.notes == 0) 0.0 else @as(f64, @floatFromInt(ex)) * 50.0 / @as(f64, @floatFromInt(r.notes));
    g.textCentered(clear_names[@backingInt(r.clear)], cx, if (compact) 502 * u else 484 * u, g.scaled(24), if (r.clear == .failed) gfx.danger else gfx.sky);
    g.textCentered(std.fmt.bufPrint(&buf, "{d:.2}%", .{rate}) catch "", cx, if (compact) 542 * u else 524 * u, g.scaled(16), gfx.white);
}

fn gradeBox(top: f32) [2]f32 {
    const room = 484 - top;
    return .{ top + room / 2, @min(154, room) };
}

test "the grade stays between a full versus room and the lamp" {
    const bottom = versus_mod.resultListBottom(@import("../net/room.zig").max_players);
    const box = gradeBox(bottom);
    try std.testing.expect(box[0] - box[1] / 2 >= bottom);
    try std.testing.expect(box[1] >= 48);
    try std.testing.expect(box[0] + box[1] / 2 < 502);
}

fn drawJudges(a: *App, age: u64, ex: u32) void {
    const g = &a.g;
    const r = &a.res;
    const u = g.unit();
    const sc = &r.snap.score;
    const x = g.w * 0.498;
    const right = g.w * 0.954;
    const w = right - x;
    var buf: [64]u8 = undefined;
    var number: [13]u8 = undefined;
    var score_right = right;
    if (r.recorded and !r.assisted) {
        const delta = @as(i64, ex) - @as(i64, r.prev_ex);
        const diff = std.fmt.bufPrint(&buf, "{s}{d}", .{ if (delta < 0) "-" else "+", @abs(delta) }) catch "";
        g.textRight(diff, right, 159 * u, g.scaled(20), if (delta < 0) gfx.danger else gfx.accent);
        score_right -= g.measure(diff, g.scaled(20)) + 16 * u;
    }
    _ = g.text(tr("EX score"), x, 149 * u, g.scaled(17), gfx.white);
    const score = scoreText(&number, ex);
    const large = g.measure(score, g.scaled(48)) < score_right - x - 92 * u;
    g.textRight(score, score_right, if (large) 130 * u else 139 * u, g.scaled(if (large) 48 else 32), gfx.white);
    for ([_]f32{ 206, 449 }) |y| g.rect(x - 8 * u, y * u, w + 16 * u, @max(1, u), gfx.rule);

    var fast: u32 = 0;
    var slow: u32 = 0;
    for (play.judge_names[0..5], 0..) |n, i| {
        const rise = 12 * (1 - gfx.fast(age -| i * 20));
        const y = (238 + 45 * @as(f32, @floatFromInt(i)) + rise) * u;
        const col = if (i == 0) gfx.sky else gfx.white;
        const v = sc.counts[i];
        _ = g.text(n, x, y - 11 * u, g.scaled(17), col);
        if (!a.skin_state.autoplay and session_mod.isTimedHit(@intCast(i)) and v[0] + v[1] > 0) {
            fast += v[0];
            slow += v[1];
            g.textRight(std.fmt.bufPrint(&buf, "FAST {d}", .{v[0]}) catch "", x + 0.47 * w, y - 9 * u, g.scaled(12), gfx.dim);
            g.textRight(std.fmt.bufPrint(&buf, "SLOW {d}", .{v[1]}) catch "", x + 0.7 * w, y - 9 * u, g.scaled(12), gfx.dim);
        }
        g.textRight(scoreText(&number, v[0] + v[1]), right, y - 17 * u, g.scaled(24), col);
    }
    _ = g.text(tr("Max combo"), x, 469 * u, g.scaled(17), gfx.white);
    g.textRight(scoreText(&number, sc.max_combo), right, 463 * u, g.scaled(24), gfx.white);
    _ = g.text("BP", x, 514 * u, g.scaled(17), gfx.white);
    g.textRight(scoreText(&number, sc.missCount()), right, 508 * u, g.scaled(24), gfx.white);
    g.fmt(x + w * 0.3, 515 * u, g.scaled(14), gfx.dim, "{s}  {d}", .{ tr("Empty poor"), sc.count(.ms) });

    const gauge_w = w * 0.4;
    const gauge = std.math.clamp(r.snap.gauge / 100, 0, 1);
    g.fmt(x + w * 0.3, 463 * u, g.scaled(12), gfx.dim, "{s}  {d:.1}%", .{ tr("Gauge"), r.snap.gauge });
    g.rect(x + w * 0.3, 485 * u, gauge_w, 4 * u, gfx.rule);
    g.rect(x + w * 0.3, 485 * u, gauge_w * gauge, 4 * u, if (r.clear == .failed) gfx.danger else gfx.accent);
    if (fast > 0 or slow > 0) {
        _ = g.text(tr("Hit timing"), x, 554 * u, g.scaled(17), gfx.white);
        const late = std.fmt.bufPrint(&buf, "SLOW {d}", .{slow}) catch "";
        g.textRight(late, right, 555 * u, g.scaled(14), gfx.danger);
        const early_right = right - g.measure(late, g.scaled(14)) - 24 * u;
        g.textRight(std.fmt.bufPrint(&buf, "FAST {d}", .{fast}) catch "", early_right, 555 * u, g.scaled(14), gfx.sky);
    }
}

fn drawTiming(a: *App, x: f32, y: f32, w: f32, h: f32) void {
    const g = &a.g;
    const t = &a.res.timing;
    const u = g.unit();
    if (a.result_skin != null) g.panel(x, y, w, h, "TIMING");
    if (t.hits == 0) return;
    const side = 150 * u;
    const gx = x + 8 * u;
    const gw = w - 16 * u - side;
    const top = y + 20 * u;
    const gh = h - 26 * u;
    g.rect(gx, top + gh, gw, @max(1, u), gfx.rule);
    var most: u32 = 1;
    for (t.bins) |b| most = @max(most, b);
    const bw = gw / timing_bins;
    for (t.bins, 0..) |b, i| {
        const bh = gh * @as(f32, @floatFromInt(b)) / @as(f32, @floatFromInt(most));
        const col = if (i < timing_bins / 2) gfx.sky else if (i > timing_bins / 2) gfx.danger else gfx.white;
        g.rect(gx + @as(f32, @floatFromInt(i)) * bw, top + gh - bh, @max(bw - 1, 1), bh, col);
    }
    g.rect(gx + gw / 2 - 1, top, 1, gh, gfx.white.alpha(120));
    const tx = x + w - side;
    const mean_ms = @as(f32, @floatFromInt(t.mean_fast_us)) / 1000;
    g.fmt(tx, y + 6 * u, g.scaled(12), gfx.dim, "{s} {d:.1} ms", .{ if (mean_ms >= 0) "FAST" else "SLOW", @abs(mean_ms) });
    g.fmt(tx, y + 24 * u, g.scaled(12), gfx.dim, "SD {d:.1} ms", .{@as(f32, @floatFromInt(t.deviation_us)) / 1000});
    if (t.suggestedOffsetMs(a.cfg.judge_offset_ms)) |ms| g.fmt(tx, y + 42 * u, g.scaled(12), gfx.sky, "OFFSET {d} ms", .{ms});
}

fn canRetry(a: *const App) bool {
    // A finished course has freed the last stage's path.
    return a.result_skin == null and a.res.course == null and !a.versus.in_round;
}

fn drawActions(a: *App) void {
    const g = &a.g;
    const u = g.unit();
    const pad = g.w * 0.04;
    const y = g.h - 71 * u;
    const h = 54 * u;
    var key_buf: [32]u8 = undefined;
    const guide = select.guideKey(a, a.cfg.p1[0], "Enter", &key_buf);
    const label = if (a.versus.in_round) tr("Room") else tr("Song select");
    const key_w = g.measure(guide, g.scaled(14)) + 14 * u;
    const label_w = g.measure(label, g.scaled(16));
    const w = @max(232 * u, label_w + key_w + 76 * u);
    const x = g.w - pad - w;
    const lx = x + (w - label_w - key_w - 20 * u) / 2;
    g.round(x, y, w, h, h / 2, if (g.hit(x, y, w, h)) gfx.hover else gfx.accent);
    _ = g.text(label, lx, y + 16 * u, g.scaled(16), gfx.ink);
    const kx = lx + label_w + 20 * u;
    g.outline(kx, y + 16 * u, key_w, 22 * u, 5 * u, u, gfx.ink.alpha(100));
    g.textCentered(guide, kx + key_w / 2, y + 17 * u, g.scaled(14), gfx.ink);

    const retry = tr("Play again");
    const rw = g.measure(retry, g.scaled(16)) + 80 * u;
    if (a.res.timing.hits > 0) drawTiming(a, pad + rw + 24 * u, y - 6 * u, x - pad - rw - 48 * u, 66 * u);
    if (canRetry(a)) {
        g.round(pad, y, rw, h, h / 2, if (g.hit(pad, y, rw, h)) gfx.rule else gfx.slab);
        _ = g.text(retry, pad + 56 * u, y + 16 * u, g.scaled(16), gfx.white);
        const cx = pad + 35 * u;
        const cy = y + h / 2;
        g.ring(cx, cy, 9 * u, 2 * u, -2.85, 2.48, gfx.white);
        g.stroke(cx - 8 * u, cy - 10 * u, cx - 8 * u, cy - 2 * u, 2 * u, gfx.white);
        g.stroke(cx - 8 * u, cy - 2 * u, cx, cy - 2 * u, 2 * u, gfx.white);
        if (g.clickIn(pad, y, rw, h)) key(a, c.SDL_SCANCODE_R);
    }
}

pub fn draw(a: *App) void {
    const g = &a.g;
    const r = &a.res;
    if (a.result_skin) |sk| {
        drawSkinned(a, sk);
        if (r.timing_shown) drawTiming(a, g.w * 0.2, g.h * 0.72, g.w * 0.6, g.h * 0.16);
        return;
    }
    const ex = r.snap.score.exScore();
    const age = c.SDL_GetTicks() - a.scene_shown_at;
    drawFrame(a, tr("Play result"));
    drawRecord(a);
    const body = g.slide(0, g.bodyInset());
    drawHeadline(a, age, ex);
    drawJudges(a, age, ex);
    body.end(g);
    drawActions(a);
}

pub fn key(a: *App, sc: u32) void {
    if (sc == c.SDL_SCANCODE_R and canRetry(a)) {
        a.sfx(.confirm);
        return a.startPlay(a.load_params, a.record);
    }
    if (sc == c.SDL_SCANCODE_RETURN or sc == c.SDL_SCANCODE_ESCAPE or sc == c.SDL_SCANCODE_SPACE) {
        const r = &a.res;
        if (r.leave_at != 0) return;
        a.sfx(.back);
        if (a.result_skin == null) {
            a.scene = .select;
            return;
        }
        r.leave_at = c.SDL_GetTicks();
        a.skin_state.timers[2] = @intCast(r.leave_at - r.shown_at);
    }
    if (sc == c.SDL_SCANCODE_T) a.res.timing_shown = !a.res.timing_shown;
    // The mouse wheel arrives as these too.
    if (a.res.board) |b| {
        if (sc == c.SDL_SCANCODE_UP) b.scroll(-1);
        if (sc == c.SDL_SCANCODE_DOWN) b.scroll(1);
    }
}

test "only a native single-chart result can restart the chart" {
    const a = try testing.open();
    defer testing.close(a);
    a.scene = .result;
    try std.testing.expect(canRetry(a));
    a.res.course = .{ .played = 1, .total = 3 };
    key(a, c.SDL_SCANCODE_R);
    try std.testing.expectEqual(.result, a.scene);
    a.res.course = null;
    a.versus.in_round = true;
    key(a, c.SDL_SCANCODE_R);
    try std.testing.expectEqual(.result, a.scene);
    a.versus.in_round = false;
    a.result_skin = @ptrFromInt(8);
    defer a.result_skin = null;
    key(a, c.SDL_SCANCODE_R);
    try std.testing.expectEqual(.result, a.scene);
}

test "timing stats bin presses, skip misses and suggest an offset that centres them" {
    var hits: [41]session_mod.TimedHit = @splat(.{ .fast_us = 10_000, .judge = 0 });
    hits[0] = .{ .fast_us = 900_000, .judge = 5 };
    hits[1] = .{ .fast_us = -150_000, .judge = 4 };
    try std.testing.expectEqual(@as(u32, 0), timingStats(hits[0..2]).hits);
    const t = timingStats(&hits);
    try std.testing.expectEqual(@as(u32, 39), t.hits);
    try std.testing.expectEqual(@as(i32, 10_000), t.mean_fast_us);
    try std.testing.expectEqual(@as(u32, 39), t.bins[timing_bins / 2 - 2]);
    // Pressing 10 ms early needs an offset 10 ms lower.
    try std.testing.expectEqual(@as(?i32, -7), t.suggestedOffsetMs(3));
    try std.testing.expectEqual(@as(?i32, null), timingStats(hits[0..5]).suggestedOffsetMs(0));
    const late = [_]session_mod.TimedHit{.{ .fast_us = -500_000, .judge = 3 }};
    try std.testing.expectEqual(@as(u32, 1), timingStats(&late).bins[timing_bins - 1]);
}

test "rank boundaries follow ninths of the max EX" {
    try std.testing.expectEqualStrings("AAA", rankOf(1600, 900));
    try std.testing.expectEqualStrings("AA", rankOf(1599, 900));
    try std.testing.expectEqualStrings("F", rankOf(0, 900));
}

test "a failed play stays off the IR when asked, except in versus" {
    try std.testing.expect(irSends(true, .failed, false));
    try std.testing.expect(!irSends(false, .failed, false));
    try std.testing.expect(irSends(false, .easy, false));
    try std.testing.expect(irSends(false, .failed, true));
}

test "an assisted clear keeps its assist lamp apart, with no score or replay" {
    const a = try testing.open();
    defer testing.close(a);
    const gpa = std.testing.allocator;
    // Only what capture reads.
    var s: session_mod.Session = undefined;
    s.gpa = gpa;
    s.params = .{ .path = "", .assist = .{ .picked = .{ .no_mine = true } } };
    s.was_paused = false;
    s.timed_hits = .empty;
    s.chart = try core.bms.parse(gpa, "#BPM 120\n#WAV01 a.wav\n#00111:01\n", .{});
    defer s.chart.deinit();
    s.sim = try core.sim.Sim.create(gpa, &s.chart, .{ .autoplay = true });
    defer s.sim.destroy();
    s.sim.advance(s.chart.last_note_us + 1_000_000);
    capture(a, &s, .{}, true);
    try std.testing.expectEqual(core.types.Clear.assist_easy, a.res.clear);
    try std.testing.expect(a.res.recorded);
    try std.testing.expect(a.res.board == null);
    const rows = try a.db.prepare("SELECT clear, assist, ex, playcount, (SELECT COUNT(*) FROM replay) FROM score");
    defer rows.deinit();
    try std.testing.expect(try rows.step());
    const want = [_]i64{ 0, @backingInt(core.types.Clear.assist_easy), 0, 1, 0 };
    for (want, 0..) |v, i| try std.testing.expectEqual(v, rows.int(@intCast(i)));
}

test "leaving waits for a skin's fade and a built-in screen goes at once" {
    const a = try testing.open();
    defer testing.close(a);
    a.scene = .result;
    key(a, c.SDL_SCANCODE_RETURN);
    try std.testing.expectEqual(.select, a.scene);
    a.scene = .result;
    a.result_skin = @ptrFromInt(8); // only compared with null on this path
    defer a.result_skin = null;
    key(a, c.SDL_SCANCODE_ESCAPE);
    try std.testing.expectEqual(.result, a.scene);
    try std.testing.expect(a.res.leave_at != 0);
    const at = a.res.leave_at;
    key(a, c.SDL_SCANCODE_RETURN);
    try std.testing.expectEqual(at, a.res.leave_at);
}

test "up and down scroll the ranking" {
    const a = try testing.open();
    defer testing.close(a);
    var rows: [3]ir.Board.Row = @splat(.{});
    var b: ir.Board = .{ .gpa = a.gpa, .rows = &rows, .total = 3 };
    b.state.store(ir.Board.accepted, .release);
    a.res.board = &b;
    defer a.res.board = null;
    key(a, c.SDL_SCANCODE_DOWN);
    try std.testing.expectEqual(@as(usize, 1), b.offset);
    key(a, c.SDL_SCANCODE_UP);
    key(a, c.SDL_SCANCODE_UP);
    try std.testing.expectEqual(@as(usize, 0), b.offset);
}
