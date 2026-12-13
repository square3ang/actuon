//! Reads only session snapshots.
const std = @import("std");
const bga = @import("bga.zig");
const core = @import("actuon_core");
const gfx = @import("gfx.zig");
const result = @import("result.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const session_mod = @import("../game/session.zig");
const config = @import("../game/config.zig");
const Session = session_mod.Session;
const Note = core.types.Note;

pub const judge_names = [_][]const u8{ "PGREAT", "GREAT", "GOOD", "BAD", "POOR", "POOR" };
const canvas = gfx.rgb(0x101114);
const divider = gfx.rgb(0x292b31);
const muted = gfx.rgb(0x9a9da6);
const highlight = gfx.rgb(0x94baff);
const keybed = gfx.rgb(0x1b1e25);
const coral = gfx.rgb(0xff5968);
pub const judge_colors = [_]gfx.Color{
    gfx.rgb(0x9fe6ff),
    gfx.sky,
    gfx.rgb(0xd5baff),
    gfx.amber,
    gfx.danger,
    .{ .r = 150, .g = 60, .b = 56 },
};

/// Fractions of the max EX, 0 for the player's own best.
pub const pace_targets = [_]struct { label: []const u8, ninths: u32 }{
    .{ .label = "MY BEST", .ninths = 0 },
    .{ .label = "MAX", .ninths = 9 },
    .{ .label = "AAA", .ninths = 8 },
    .{ .label = "AA", .ninths = 7 },
    .{ .label = "A", .ninths = 6 },
};

pub fn paceTargetName(target: u8) []const u8 {
    return switch (target) {
        1 => tr("Target: MAX"),
        2 => tr("Target: AAA"),
        3 => tr("Target: AA"),
        4 => tr("Target: A"),
        else => tr("Target: my best"),
    };
}

/// Rounded up, as ranks are.
pub fn targetEx(target: u8, best_ex: u32, total_notes: u32) u32 {
    const ninths = pace_targets[@min(target, pace_targets.len - 1)].ninths;
    if (ninths == 0) return best_ex;
    return (total_notes * 2 * ninths + 8) / 9;
}

/// A chart's best says nothing about a section of it, so practice paces against the MAX instead.
pub fn paceTarget(target: u8, practice: bool) u8 {
    return if (practice and pace_targets[@min(target, pace_targets.len - 1)].ninths == 0) 1 else target;
}

pub fn paceDiff(ex: u32, target_ex: u32, judged: u32, total_notes: u32) i64 {
    if (total_notes == 0) return ex;
    return @as(i64, ex) - @divTrunc(@as(i64, target_ex) * @min(judged, total_notes), total_notes);
}

pub fn referenceBpm(gpa: std.mem.Allocator, chart: *const core.types.Chart, hs_fix: u8) f64 {
    return switch (hs_fix) {
        0 => chart.bpm,
        1 => chart.max_bpm,
        2 => mainBpm(gpa, chart),
        4 => chart.min_bpm,
        else => 150,
    };
}

pub const Scroll = struct {
    t: i64,
    now_y: f64,
    /// Lane shares per y unit.
    per_y: f64,
    /// Under the CONSTANT assist, lane shares per microsecond instead: time alone moves the notes.
    per_us: ?f64,
    /// beatoraja's CONSTANT option: nothing shows earlier than this before its time.
    appear_us: ?i64,

    /// A share of the open lane above the judge line.
    pub fn share(sc: Scroll, at_us: i64, at_y: f64) f32 {
        if (sc.per_us) |k| return @floatCast(@as(f64, @floatFromInt(at_us - sc.t)) * k);
        return @floatCast((at_y - sc.now_y) * sc.per_y);
    }

    pub fn hidden(sc: Scroll, at_us: i64) bool {
        return if (sc.appear_us) |ahead| at_us - sc.t > ahead else false;
    }
};

/// `aids` are the play's own: a versus round or a course plays without them whatever the settings say.
pub fn scrollAt(v: *View, gpa: std.mem.Allocator, chart: *const core.types.Chart, cfg: *const config.Config, aids: config.Assists, t: i64) Scroll {
    const green_us: f64 = @as(f64, @floatFromInt(cfg.green_ms)) * 1000;
    return .{
        .t = t,
        .now_y = chart.yAt(t),
        .per_y = chart.speedAt(t) / visibleY(cfg.green_ms, v.refBpm(gpa, chart, cfg.hs_fix)),
        .per_us = if (aids.constant) 1 / green_us else null,
        .appear_us = if (cfg.constant) @as(i64, cfg.green_ms) * 1000 else null,
    };
}

/// beatoraja's JUDGE AREA assist: how far either side of the line a press still scores GOOD, as a share of the open lane.
pub fn judgeAreaShare(chart: *const core.types.Chart, sc: Scroll) [2]f32 {
    const w = core.windows.create(5, core.windows.note_base, chart.judgerank)[2];
    const lo = sc.t + w[0];
    const hi = sc.t + w[1];
    return .{ sc.share(lo, chart.yAt(lo)), sc.share(hi, chart.yAt(hi)) };
}

pub fn bpmChanges(chart: *const core.types.Chart, i: usize) bool {
    return i > 0 and chart.timelines[i].bpm != chart.timelines[i - 1].bpm;
}

pub fn mainBpm(gpa: std.mem.Allocator, chart: *const core.types.Chart) f64 {
    // Keyed by bit pattern, as floats do not hash; insertion order keeps the first tempo heard on a tie.
    var totals: std.array_hash_map.Auto(u64, i64) = .empty;
    defer totals.deinit(gpa);
    const tl = chart.timelines;
    for (tl, 0..) |t, j| {
        const slot = totals.getOrPut(gpa, @bitCast(t.bpm)) catch |e| {
            std.log.err("main BPM: {t}, using the chart's", .{e});
            return chart.bpm;
        };
        if (!slot.found_existing) slot.value_ptr.* = 0;
        const end = if (j + 1 < tl.len) tl[j + 1].time_us else chart.last_time_us;
        slot.value_ptr.* += @max(end - t.time_us - t.stop_us, 0);
    }
    if (totals.count() == 0) return chart.bpm;
    return @bitCast(totals.keys()[std.mem.indexOfMax(i64, totals.values())]);
}

pub fn visibleY(green_ms: u32, ref_bpm: f64) f64 {
    return @as(f64, @floatFromInt(green_ms)) / 1000.0 * ref_bpm / 240.0;
}

/// A long note stays until its end has passed, which on a slow section can outlast the margin.
pub fn skipPastNotes(chart: *const core.types.Chart, first: usize, t: i64) usize {
    var i = first;
    while (i < chart.notes.len) : (i += 1) {
        const n = chart.notes[i];
        const end = if (n.kind == .ln_start and n.pair >= 0) chart.notes[@intCast(n.pair)].time_us else n.time_us;
        if (end >= t - 2_000_000) break;
    }
    return i;
}

pub fn firstTimelineAt(timelines: []const core.types.Timeline, t: i64) usize {
    var lo: usize = 0;
    var hi: usize = timelines.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (timelines[mid].time_us < t) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Notes of one kind on one lane in the same pixel row overdraw each other, so only the first is drawn:
/// a slow section of a dense chart would otherwise send more quads than the frame's GPU upload holds.
pub const RowSkip = struct {
    last: [core.types.max_lanes]i32 = @splat(std.math.minInt(i32)),

    pub fn seen(s: *RowSkip, lane: u8, y_px: f32) bool {
        const row = std.math.lossyCast(i32, @floor(y_px));
        if (s.last[lane] == row) return true;
        s.last[lane] = row;
        return false;
    }
};

pub fn laneOrder(mode: core.types.Mode, scratch_right: bool, out: *[core.types.max_lanes]u8) u8 {
    const n = mode.keys();
    switch (mode) {
        .beat5 => out[0..6].* = .{ 5, 0, 1, 2, 3, 4 },
        .beat7 => out[0..8].* = .{ 7, 0, 1, 2, 3, 4, 5, 6 },
        .beat10 => out[0..12].* = .{ 5, 0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11 },
        .beat14 => out[0..16].* = .{ 7, 0, 1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 15 },
        .popn9 => out[0..9].* = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8 },
        .beat4 => out[0..4].* = .{ 0, 1, 2, 3 },
        .beat6 => out[0..6].* = .{ 0, 1, 2, 3, 4, 5 },
    }
    // Double play keeps each side's scratch on its outer edge.
    if (scratch_right and (mode == .beat5 or mode == .beat7)) std.mem.rotate(u8, out[0..n], 1);
    return n;
}

pub const View = struct {
    render_state: []u8,
    first_note: usize = 0,
    last_t: i64 = std.math.minInt(i64),
    bga: ?*bga.Bga = null,
    cover: ?*gfx.Texture = null,
    scratch_right: bool = false,
    best_ex: u32 = 0,
    target_ex: u32 = 0,
    /// The target is another player's score right now, not a final one to pace against.
    target_live: bool = false,
    target_label: []const u8 = "",
    /// referenceBpm is too slow to run per frame on a chart with many tempo changes.
    ref_bpm: f64 = 0,
    ref_hs_fix: u8 = 255,
    density: session_mod.Density = @splat(0),
    density_max: u16 = 0,
    timing: [24]i32 = @splat(0),
    timing_n: u32 = 0,
    timing_at: i64 = -1,
    chart_ready: bool = false,
    chart_notes_ptr: ?[*]const Note = null,
    chart_tl_ptr: ?[*]const core.types.Timeline = null,
    has_neg_scroll: bool = false,
    long_lns: [64]usize = undefined,
    long_ln_count: usize = 0,
    long_ln_overflow: bool = false,

    pub fn prepareChart(v: *View, chart: *const core.types.Chart) void {
        if (v.chart_ready and v.chart_notes_ptr == chart.notes.ptr and v.chart_tl_ptr == chart.timelines.ptr) return;
        v.chart_ready = true;
        v.chart_notes_ptr = chart.notes.ptr;
        v.chart_tl_ptr = chart.timelines.ptr;
        v.has_neg_scroll = false;
        v.long_ln_count = 0;
        v.long_ln_overflow = false;
        for (chart.timelines) |tl| {
            if (tl.scroll < 0 or tl.speed < 0) {
                v.has_neg_scroll = true;
                break;
            }
        }
        for (chart.notes, 0..) |n, i| {
            if (n.kind != .ln_start or n.pair < 0) continue;
            if (chart.notes[@intCast(n.pair)].time_us - n.time_us > 2_000_000) {
                if (v.long_ln_count < v.long_lns.len) {
                    v.long_lns[v.long_ln_count] = i;
                    v.long_ln_count += 1;
                } else {
                    v.long_ln_overflow = true;
                    break;
                }
            }
        }
    }

    pub fn advanceFirstNote(v: *View, chart: *const core.types.Chart, t: i64) usize {
        if (v.long_ln_overflow) return skipPastNotes(chart, v.first_note, t);
        const cutoff = t - 2_000_000;
        const notes = chart.notes;
        var i = v.first_note;
        if (i >= notes.len or notes[i].time_us >= cutoff) return i;
        if (i + 32 < notes.len and notes[i + 32].time_us < cutoff) {
            var lo = i + 32;
            var hi = notes.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (notes[mid].time_us < cutoff) lo = mid + 1 else hi = mid;
            }
            return lo;
        }
        while (i < notes.len and notes[i].time_us < cutoff) : (i += 1) {}
        return i;
    }

    pub fn refBpm(v: *View, gpa: std.mem.Allocator, chart: *const core.types.Chart, hs_fix: u8) f64 {
        if (v.ref_hs_fix != hs_fix) {
            v.ref_hs_fix = hs_fix;
            v.ref_bpm = referenceBpm(gpa, chart, hs_fix);
        }
        return v.ref_bpm;
    }

    pub fn draw(v: *View, g: *gfx.Gfx, s: *Session, cfg: *const config.Config, status: []const u8) session_mod.Snapshot {
        const snap = s.snapshotInto(v.render_state);
        const chart = &s.chart;
        const mode = chart.mode;
        const t = snap.time_us - @as(i64, cfg.visual_offset_ms) * 1000;
        if (t < v.last_t) v.first_note = 0;
        v.last_t = t;
        if (v.density_max == 0) {
            v.density = session_mod.noteDensity(chart);
            v.density_max = @max(1, std.mem.max(u16, &v.density));
        }
        if (session_mod.isTimedHit(snap.last_judge) and snap.judge_at_us != v.timing_at) {
            v.timing_at = snap.judge_at_us;
            v.timing[v.timing_n % v.timing.len] = snap.last_fast_us;
            v.timing_n += 1;
        }

        const l = layoutLanes(g, mode, cfg, v.scratch_right);
        const lit = litKeys(&snap, s.params.autoplay);
        g.rect(0, 0, g.w, g.h, canvas);
        drawGear(g, &l, &snap, &lit);
        const aids = s.params.assist.picked;
        const sc = scrollAt(v, s.gpa, chart, cfg, aids, t);
        if (aids.judge_area) {
            const area = judgeAreaShare(chart, sc);
            const y0 = l.judge_y - area[1] * l.lane_h;
            g.rect(l.left, y0, l.w, l.judge_y - area[0] * l.lane_h - y0, gfx.cyan.alpha(40));
        }
        drawBarLines(g, &l, chart, sc, aids.bpm_guide);
        drawNotes(g, v, &l, chart, &snap, sc, aids.mark_note);
        drawCovers(g, &l, cfg);
        drawController(g, &l, &snap, &lit);
        drawGaugeInfo(g, &l, &snap, cfg);
        drawJudgment(g, &l, &snap);

        drawDeck(g, v, s, &snap, t, l.right, status);
        return snap;
    }
};

const Lanes = struct {
    mode: core.types.Mode,
    order: [core.types.max_lanes]u8 = undefined,
    n: usize,
    xs: [core.types.max_lanes]f32 = undefined,
    ws: [core.types.max_lanes]f32 = undefined,
    two_sides: bool,
    gap_w: f32,
    left: f32,
    right: f32 = 0,
    w: f32 = 0,
    base_y: f32,
    lift_px: f32,
    judge_y: f32,
    cover_px: f32,
    lane_h: f32,
    pad_y: f32,
    pad_h: f32,
};

const top_y: f32 = 0;

/// Fewer lanes get wider ones, so a 4 key gear is not a sliver beside the deck.
fn keyWidth(mode: core.types.Mode) f32 {
    return if (mode == .beat4) 92 else 42;
}

fn layoutLanes(g: *gfx.Gfx, mode: core.types.Mode, cfg: *const config.Config, scratch_right: bool) Lanes {
    const u = g.h / 720;
    const key_w = keyWidth(mode) * u;
    const sc_w: f32 = 72 * u;
    const base_y = g.h * 0.765;
    const lift_px = base_y * cfg.liftShown();
    var l: Lanes = .{
        .mode = mode,
        .n = 0,
        .two_sides = mode.players() == 2,
        .gap_w = 14 * u,
        .left = 16 * u,
        .base_y = base_y,
        .lift_px = lift_px,
        .judge_y = base_y - lift_px,
        .cover_px = (base_y - top_y) * cfg.coverShown(),
        .lane_h = (base_y - top_y) * cfg.openLane(),
        .pad_y = base_y + 4 * u,
        .pad_h = 92 * u,
    };
    l.n = laneOrder(mode, scratch_right, &l.order);
    var x = l.left;
    for (l.order[0..l.n], 0..) |lane, i| {
        const sc = mode.scratchOf(lane) >= 0;
        l.ws[lane] = if (sc) sc_w else key_w;
        if (l.two_sides and i == l.n / 2) x += l.gap_w;
        l.xs[lane] = x;
        x += l.ws[lane];
    }
    l.right = x;
    l.w = x - l.left;
    return l;
}

fn litKeys(snap: *const session_mod.Snapshot, autoplay: bool) [core.types.max_lanes]bool {
    if (!autoplay) return snap.held;
    var lit: [core.types.max_lanes]bool = undefined;
    for (&lit, snap.flash_at_us, snap.holding) |*on, flash, holding| {
        const age = snap.time_us - flash;
        on.* = holding >= 0 or (age >= 0 and age < 60_000);
    }
    return lit;
}

fn hitPulse(snap: *const session_mod.Snapshot, lane: u8) f32 {
    const age = snap.time_us - snap.bomb_at_us[lane];
    if (age < 0 or age >= 120_000) return 0;
    return 1 - @as(f32, @floatFromInt(age)) / 120_000;
}

fn drawGear(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot, lit: []const bool) void {
    const u = g.h / 720;
    const line = @max(1, @round(u));
    g.rect(@round(l.left) - line, 0, @round(l.right) - @round(l.left) + line, l.base_y, gfx.rgb(0x343843));
    for (l.order[0..l.n]) |lane| {
        const col = noteColor(l.mode, lane);
        const x = @round(l.xs[lane]);
        const w = @round(l.xs[lane] + l.ws[lane]) - x;
        const base = if (l.mode.scratchOf(lane) >= 0) gfx.rgb(0x170e14) else if (col.r >= 200) gfx.rgb(0x171a21) else gfx.rgb(0x050609);
        g.rect(x, 0, w - line, l.base_y, base);
        if (lit[lane]) {
            const h = @min(l.judge_y, 132 * u);
            g.vgrad(x, l.judge_y - h, w - line, h, col.alpha(0), col.alpha(75));
        }
        const pulse = hitPulse(snap, lane);
        if (pulse > 0) {
            const hit = judge_colors[snap.bomb_judge[lane]];
            const h = @min(l.judge_y, 32 * u * pulse);
            g.vgrad(x, l.judge_y - h, w - line, h, hit.alpha(0), hit.alpha(@intFromFloat(190 * pulse)));
        }
    }
}

fn drawBarLines(g: *gfx.Gfx, l: *const Lanes, chart: *const core.types.Chart, sc: Scroll, bpm_guide: bool) void {
    const u = g.h / 720;
    const start = firstTimelineAt(chart.timelines, sc.t);
    for (chart.timelines[start..], start..) |tl, i| {
        const guide = bpm_guide and bpmChanges(chart, i);
        if (!tl.bar and !guide) continue;
        if (sc.hidden(tl.time_us)) continue;
        const yy = l.judge_y - sc.share(tl.time_us, tl.y) * l.lane_h;
        if (yy < top_y) break;
        if (guide) {
            g.rect(l.left, yy, l.w, 2, gfx.amber);
            g.fmt(l.left + 4 * u, yy - 16 * u, g.scaled(12), gfx.amber, "{d:.0}", .{tl.bpm});
        } else g.rect(l.left, yy, l.w, @max(1, @round(u)), gfx.white.alpha(66));
    }
}

fn drawLn(g: *gfx.Gfx, v: *const View, l: *const Lanes, chart: *const core.types.Chart, snap: *const session_mod.Snapshot, sc: Scroll, note: Note, i: usize, yy: f32, nh: f32, u: f32, col: gfx.Color) void {
    if (note.pair < 0) return;
    const pair: usize = @intCast(note.pair);
    if (v.render_state[pair] != 0) return;
    const started = v.render_state[i] != 0;
    const lane = note.lane;
    const held = snap.holding[lane] == note.pair;
    if (started and !held and note.ln_type == .ln) return;
    const end = chart.notes[pair];
    const end_y = l.judge_y - sc.share(end.time_us, end.y) * l.lane_h;
    const y0 = if (held) l.judge_y else yy;
    if (end_y < g.h and y0 > top_y) {
        const alpha: u8 = if (held) 132 else 68;
        g.vgrad(l.xs[lane] + 4 * u, end_y, l.ws[lane] - 8 * u, y0 - end_y, col.alpha(alpha + 32), col.alpha(alpha));
    }
    if (!started and !held) drawNote(g, l.xs[lane], yy - nh, l.ws[lane], nh, col);
    // Only CN and HCN judge the release, so only they get a note to aim the release at.
    if (note.ln_type != .ln) drawNote(g, l.xs[lane], end_y - nh, l.ws[lane], nh, col);
}

fn drawNotes(g: *gfx.Gfx, v: *View, l: *const Lanes, chart: *const core.types.Chart, snap: *const session_mod.Snapshot, sc: Scroll, mark: bool) void {
    const u = g.h / 720;
    const t = sc.t;
    v.prepareChart(chart);
    v.first_note = v.advanceFirstNote(chart, t);
    const nh = @max(1, @round(13 * u));
    const monotonic = sc.per_us != null or (!v.has_neg_scroll and sc.per_y >= 0);
    if (!v.long_ln_overflow) {
        for (v.long_lns[0..v.long_ln_count]) |i| {
            if (i >= v.first_note) break;
            const note = chart.notes[i];
            if (chart.notes[@intCast(note.pair)].time_us < t - 2_000_000) continue;
            if (sc.hidden(note.time_us)) continue;
            const yy = l.judge_y - sc.share(note.time_us, note.y) * l.lane_h;
            drawLn(g, v, l, chart, snap, sc, note, i, yy, nh, u, noteColor(l.mode, note.lane));
        }
    }
    var note_rows: RowSkip = .{};
    var mine_rows: RowSkip = .{};
    for (chart.notes[v.first_note..], v.first_note..) |note, i| {
        const yy = l.judge_y - sc.share(note.time_us, note.y) * l.lane_h;
        if (yy < top_y - nh) {
            if (monotonic and (note.kind != .ln_start or snap.holding[note.lane] != note.pair)) break;
            if (note.kind != .ln_start) {
                if (note.time_us > t + 60_000_000) break;
                continue;
            }
        }
        if (sc.hidden(note.time_us)) continue;
        const lane = note.lane;
        const col = noteColor(l.mode, lane);
        switch (note.kind) {
            .normal => if (v.render_state[i] == 0) {
                if (note_rows.seen(lane, yy)) continue;
                drawNote(g, l.xs[lane], yy - nh, l.ws[lane], nh, col);
            } else if (mark and yy < l.judge_y) g.rect(l.xs[lane] + 1, yy - nh, l.ws[lane] - 1, nh, col.alpha(70)),
            .mine => if (v.render_state[i] == 0 and !mine_rows.seen(lane, yy)) {
                g.rect(l.xs[lane] + 1, yy - nh * 0.7, l.ws[lane] - 1, nh * 0.5, gfx.danger);
            },
            .ln_start => drawLn(g, v, l, chart, snap, sc, note, i, yy, nh, u, col),
            .ln_end => {},
        }
    }
}

fn drawCovers(g: *gfx.Gfx, l: *const Lanes, cfg: *const config.Config) void {
    const u = g.h / 720;
    const hidden_px = l.base_y * cfg.hiddenShown();
    if (hidden_px > 0) g.rect(l.left, @max(l.judge_y - hidden_px, l.cover_px), l.w, @min(hidden_px, l.judge_y - l.cover_px), gfx.plate);
    if (l.lift_px > 0) g.rect(l.left, l.judge_y, l.w, l.lift_px, gfx.plate);
    if (l.cover_px > 0) {
        g.rect(l.left, 0, l.w, l.cover_px, gfx.plate);
        g.rect(l.left, l.cover_px - 2 * u, l.w, 2 * u, gfx.accent);
    }
}

fn drawController(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot, lit: []const bool) void {
    const u = g.h / 720;
    g.rect(l.left, l.judge_y, l.w, 4 * u, coral);
    g.rect(l.left, l.pad_y, l.w, l.pad_h, keybed);
    const cy = l.pad_y + l.pad_h / 2;
    const flat = l.mode == .beat4 or l.mode == .beat6;
    for (l.order[0..l.n]) |lane| {
        const x = l.xs[lane];
        const w = l.ws[lane];
        const cx = x + w / 2;
        const color = noteColor(l.mode, lane);
        const pulse = hitPulse(snap, lane);
        if (pulse > 0) g.rect(x, l.judge_y, w, 4 * u, gfx.white.alpha(@intFromFloat(255 * pulse)));
        const press = if (lit[lane]) 1 else pulse;
        if (l.mode.scratchOf(lane) >= 0) {
            const r = 29 * u;
            g.disc(cx, cy, r, canvas);
            g.ring(cx, cy, r, 2 * u, 0, std.math.tau, gfx.mix(gfx.rgb(0x4a4e5a), coral, press));
            const angle = -std.math.pi * 0.75 + 1.4 * press;
            g.ring(cx, cy, r - 6 * u, 3 * u, angle, angle + 1.2, coral);
            g.disc(cx, cy, 11 * u, coral);
            g.disc(cx, cy, 3 * u, canvas);
            continue;
        }
        const upper = !flat and lane % 2 == 1;
        const h = if (flat) 50 * u else 32 * u;
        const y = cy - h / 2 + (if (flat) 0 else if (upper) -16 * u else 16 * u) + 2 * u * press;
        const idle = gfx.mix(keybed, color, if (upper) 0.28 else 0.66);
        g.round(x + 3 * u, y + 3 * u, w - 6 * u, h, 5 * u, canvas);
        g.round(x + 3 * u, y, w - 6 * u, h, 5 * u, gfx.mix(idle, color, press));
        g.round(cx - 7 * u, y + h - 7 * u, 14 * u, 2 * u, u, if (upper) gfx.sky else keybed.alpha(125));
    }
    if (l.two_sides) g.rect(l.xs[l.order[l.n / 2]] - l.gap_w, 0, l.gap_w, l.pad_y + l.pad_h, canvas);
}

fn drawGaugeInfo(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot, cfg: *const config.Config) void {
    const u = g.unit();
    const info_y = l.pad_y + l.pad_h;
    const bar_y = info_y + 36 * u;
    const hard = @backingInt(snap.gauge_type) >= 3;
    const fill = l.w * std.math.clamp(snap.gauge / 100, 0, 1);
    g.rect(l.left, bar_y, l.w, 6 * u, divider);
    g.rect(l.left, bar_y, fill, 6 * u, if (hard) coral else highlight);
    if (!hard) g.rect(l.left + l.w * snap.gauge_border / 100 - u, bar_y - 2 * u, 2 * u, 10 * u, gfx.white);
    var buf: [48]u8 = undefined;
    _ = g.text(gauge_labels[@backingInt(snap.gauge_type)], l.left, info_y + 10 * u, g.scaled(16), gfx.white);
    g.textRight(std.fmt.bufPrint(&buf, "{d:.1}%", .{snap.gauge}) catch "", l.right, info_y + 3 * u, g.scaled(24), gfx.white);
    const foot = bar_y + 12 * u;
    const size = g.scaled(if (l.w < 300 * u) 12 else 13);
    g.fmt(l.left, foot, size, muted, "{d} ms  ·  GREEN {d}", .{ cfg.green_ms, cfg.green_ms * 3 / 5 });
    const covers = std.fmt.bufPrint(&buf, "C {d}   L {d}   H {d}", .{
        @as(u32, @intFromFloat(@round(cfg.lane_cover * 100))),
        @as(u32, @intFromFloat(@round(cfg.lift * 100))),
        @as(u32, @intFromFloat(@round(cfg.hidden * 100))),
    }) catch unreachable;
    g.textRight(covers, l.right, foot, size, muted);
}

fn drawJudgment(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot) void {
    const age = snap.time_us - snap.judge_at_us;
    const j = snap.last_judge;
    if (j == 255 or age < 0 or age >= 600_000) return;

    const cx = l.left + l.w / 2;
    const y = l.judge_y * 0.75;
    const u = @min(g.unit(), l.judge_y / 220);
    if (snap.score.combo > 0) {
        var buf: [10]u8 = undefined;
        const combo = std.fmt.bufPrint(&buf, "{d}", .{snap.score.combo}) catch unreachable;
        g.textPop(combo, cx, y - 62 * u, @intFromFloat(@round(56 * u)), gfx.white, l.w * 0.8);
    }
    g.textPop(judge_names[j], cx, y, @intFromFloat(@round(26 * u)), judge_colors[j], l.w);
    if (j > 0 and j < 4) g.textPop(if (snap.last_fast_us > 0) "FAST" else "SLOW", cx, y + 32 * u, @intFromFloat(@round(14 * u)), if (snap.last_fast_us > 0) highlight else gfx.amber, l.w);
}

fn drawNote(g: *gfx.Gfx, x: f32, y: f32, w: f32, h: f32, col: gfx.Color) void {
    const gap = @max(1, @round(g.h / 720));
    g.vgrad(@round(x) + gap, y, @round(w) - 2 * gap, h, gfx.mix(col, gfx.white, 0.32), gfx.mix(col, canvas, 0.08));
}

const scratch_red: gfx.Color = .{ .r = 235, .g = 48, .b = 62 };

pub fn noteColor(mode: core.types.Mode, lane: u8) gfx.Color {
    const blue = gfx.accent;
    const white: gfx.Color = .{ .r = 240, .g = 244, .b = 250 };
    if (mode.scratchOf(lane) >= 0) return scratch_red;
    // Mirrored, so both hands read the same colors.
    if (mode == .beat4) {
        const mid = mode.keys() / 2;
        const from_edge = if (lane < mid) lane else mode.keys() - 1 - lane;
        return if (from_edge % 2 == 0) white else blue;
    }
    if (mode == .popn9) return switch (lane) {
        0, 8 => white,
        1, 7 => gfx.amber,
        2, 6 => .{ .r = 110, .g = 220, .b = 170 },
        3, 5 => blue,
        else => gfx.danger,
    };
    const idx = if (lane >= 8) lane - 8 else if (mode == .beat10 and lane >= 6) lane - 6 else lane;
    return if (idx % 2 == 0) white else blue;
}

const gauge_labels = [_][]const u8{ "ASSIST EASY", "EASY", "NORMAL", "HARD", "EX HARD", "HAZARD", "CLASS", "EX CLASS", "EX HARD CLASS" };

fn drawScoreGraph(g: *gfx.Gfx, v: *View, sc: core.sim.Score, notes: u32, x: f32, y: f32, w: f32, h: f32) void {
    const u = g.h / 720;
    const tall = h > 400 * u;
    const ex = sc.exScore();
    const pace = if (v.target_live) @as(i64, ex) - v.target_ex else paceDiff(ex, v.target_ex, sc.passed, notes);
    var buf: [24]u8 = undefined;
    const delta = std.fmt.bufPrint(&buf, "{s}{d}", .{ if (pace >= 0) "+" else "-", @abs(pace) }) catch "";
    const cx = x + w / 2;
    const accent = if (pace >= 0) highlight else gfx.danger;
    var score: [13]u8 = undefined;
    const top = y + (if (tall) 90 * u else 42 * u);
    const bot = y + h - (if (tall) 114 * u else 30 * u);
    const gh = bot - top;
    if (tall) {
        g.textCentered(tr("EX score"), cx, y + 6 * u, g.scaled(15), muted);
        g.textPop(result.scoreText(&score, ex), cx, y + 26 * u, g.scaled(36), gfx.white, w);
        g.textPop(v.target_label, cx, bot + 20 * u, g.scaled(14), muted, w);
        g.textPop(result.scoreText(&score, v.target_ex), cx, bot + 40 * u, g.scaled(24), gfx.white, w);
        g.textPop(delta, cx, bot + 74 * u, g.scaled(18), accent, w);
    } else {
        g.textClip(tr("EX score"), x + 4 * u, y + 10 * u, w / 2, g.scaled(13), muted);
        g.textPop(result.scoreText(&score, ex), x + w * 0.75, y + 6 * u, g.scaled(20), gfx.white, w * 0.45);
        g.textClip(v.target_label, x + 4 * u, bot + 5 * u, w / 2, g.scaled(12), muted);
        g.textRight(delta, x + w - 4 * u, bot + 5 * u, g.scaled(13), accent);
    }
    const bw = @min(24 * u, (w - 44 * u) / 2);
    const max: f32 = @floatFromInt(@max(notes * 2, 1));
    for ([_]u32{ ex, v.target_ex }, [_]gfx.Color{ highlight, muted }, 0..) |val, col, i| {
        const bh = gh * @min(@as(f32, @floatFromInt(val)) / max, 1);
        const bx = if (i == 0) cx - 22 * u - bw else cx + 22 * u;
        g.rect(bx, top, bw, gh, divider);
        g.rect(bx, bot - bh, bw, bh, col);
    }
    for (2..9) |i| {
        if (!tall and i % 2 != 0) continue;
        const my = bot - gh * @as(f32, @floatFromInt(i)) / 9;
        g.rect(cx - 22 * u - bw, my, bw, u, canvas);
        g.rect(cx + 22 * u, my, bw, u, canvas);
        g.textCentered(result.rankOf(@intCast(i * 2), 9), cx, my - 8 * u, g.scaled(12), muted);
    }
    const limit = bot - gh * @min(@as(f32, @floatFromInt(sc.passed * 2)) / max, 1);
    g.rect(cx - 22 * u - bw, limit, bw, 2 * u, gfx.white);
}

fn drawTitleBar(g: *gfx.Gfx, s: *Session, snap: *const session_mod.Snapshot, x: f32, w: f32, narrow: bool, status: []const u8) void {
    const chart = &s.chart;
    const u = g.h / 720;
    var buf: [64]u8 = undefined;
    const now_s: u64 = @intCast(@divTrunc(@max(snap.time_us, 0), 1_000_000));
    const total_s: u64 = @intCast(@divTrunc(@max(chart.last_time_us, 0), 1_000_000));
    const time_txt = std.fmt.bufPrint(&buf, "{d}:{d:0>2} / {d}:{d:0>2}", .{ now_s / 60, now_s % 60, total_s / 60, total_s % 60 }) catch "";
    const small = g.scaled(14);
    const before_clock = @max(0, w - g.measure(time_txt, small) - 12 * u);
    g.textRight(time_txt, x + w, if (narrow) 51 * u else 29 * u, small, muted);
    g.textClip(chart.title, x, 18 * u, if (narrow) w else before_clock, g.scaled(if (narrow) 20 else 24), gfx.white);
    const lv = std.fmt.bufPrint(&buf, "LV {s}", .{if (s.params.table_level.len > 0) s.params.table_level else chart.playlevel}) catch "";
    const lvl_w = @min(g.measure(lv, small), if (narrow) before_clock else w / 4);
    g.textClip(lv, x, 51 * u, lvl_w, small, muted);
    var tag_y = if (narrow) 74 * u else 51 * u;
    var tag_w = w;
    if (status.len > 0) {
        if (narrow) {
            g.textPop(status, x + w / 2, tag_y, small, gfx.amber, w);
            tag_y += 23 * u;
        } else {
            g.textRight(status, x + w, tag_y, small, gfx.amber);
            tag_w -= g.measure(status, small) + 12 * u;
        }
    }
    if (s.load_warnings > 0 or s.params.autoplay or s.params.replay != null) {
        const tag = if (s.load_warnings > 0)
            i18n.bufPrint(&buf, "{d} SOUNDS MISSING", .{s.load_warnings}) catch ""
        else if (s.params.autoplay) tr("AUTOPLAY") else tr("REPLAY");
        const lead = if (narrow) 0 else lvl_w + 16 * u;
        g.textClip(tag, x + lead, tag_y, @max(0, tag_w - lead), small, if (s.load_warnings > 0) gfx.amber else muted);
    }
}

fn drawStage(g: *gfx.Gfx, v: *View, s: *Session, snap: *const session_mod.Snapshot, t: i64, x: f32, y: f32, w: f32, frac: f32) void {
    const chart = &s.chart;
    const u = g.unit();
    const radius = 10 * u;
    if (v.bga) |b| {
        b.draw(chart, t, snap.last_judge, snap.judge_at_us, .{ .x = x, .y = y, .w = w, .h = w }, .{ .stretch = 1 });
        g.corners(x, y, w, w, radius, canvas);
    } else if (v.cover) |cover| {
        g.cover(cover, x, y, w, w, radius, .{});
    } else {
        const cx = x + w / 2;
        const cy = y + w / 2;
        const r = w * 0.36;
        // The full-circle shortcut uses too few segments at this radius.
        for (0..4) |i| {
            const from = (@as(f32, @floatFromInt(i)) - 1) * (std.math.pi / 2.0);
            const to = from + std.math.pi / 2.0;
            const at = std.math.clamp((frac - 0.25) * std.math.tau, from, to);
            g.ring(cx, cy, r, 2 * u, at, to, divider);
            g.ring(cx, cy, r, 2 * u, from, at, highlight);
        }
        if (w >= 160 * u) {
            var buf: [8]u8 = undefined;
            const size = g.scaled(if (w >= 300 * u) 48 else 28);
            g.textCentered(std.fmt.bufPrint(&buf, "{d:.0}%", .{frac * 100}) catch "", cx, cy - @as(f32, @floatFromInt(size)), size, gfx.white);
            g.textPop(chart.artist, cx, cy + 18 * u, g.scaled(16), muted, w * 0.6);
        }
    }
}

fn drawReadouts(g: *gfx.Gfx, chart: *const core.types.Chart, snap: *const session_mod.Snapshot, x: f32, y: f32, w: f32, h: f32) void {
    const u = g.h / 720;
    const sc = &snap.score;
    const labels = [_][]const u8{ "BPM", tr("Max combo"), "BP" };
    const values = [_]u32{ @intFromFloat(@max(chart.bpmAt(snap.time_us), 0)), sc.max_combo, sc.missCount() };
    const row = h / 3;
    const big = row >= 72 * u and w >= 140 * u;
    for (labels, values, 0..) |label, val, i| {
        const ry = y + @as(f32, @floatFromInt(i)) * row;
        const col = if (i == 2 and val > 0) gfx.danger else gfx.white;
        var num: [13]u8 = undefined;
        const text = if (i == 0) std.fmt.bufPrint(&num, "{d}", .{val}) catch "" else result.scoreText(&num, val);
        if (big) {
            _ = g.text(label, x, ry + 6 * u, g.scaled(15), muted);
            _ = g.text(text, x, ry + 24 * u, g.scaled(if (text.len > 7) 20 else 32), col);
            if (i == 0 and chart.min_bpm != chart.max_bpm) {
                var buf: [32]u8 = undefined;
                g.textClip(std.fmt.bufPrint(&buf, "{d:.0}–{d:.0}", .{ chart.min_bpm, chart.max_bpm }) catch "", x, ry + row - 18 * u, w, g.scaled(12), muted);
            }
        } else {
            g.textClip(label, x, ry + row / 2 - 9 * u, @max(0, w - g.measure(text, g.scaled(20)) - 6 * u), g.scaled(13), muted);
            g.textRight(text, x + w, ry + row / 2 - 13 * u, g.scaled(20), col);
        }
    }
}

fn drawNotesGraph(g: *gfx.Gfx, v: *View, gx: f32, gtop: f32, gw: f32, graph_h: f32, frac: f32) void {
    const u = g.unit();
    const gbot = gtop + graph_h - 26 * u;
    const bw = gw / @as(f32, @floatFromInt(v.density.len));
    const width = @max(1, @round(@min(3 * u, bw - u)));
    // Extend the playhead past the bars so it can sit behind them without disappearing.
    g.rect(@round(gx + gw * frac), gtop - 4 * u, @max(1, @round(2 * u)), gbot - gtop + 8 * u, gfx.white);
    for (v.density, 0..) |d, i| {
        const ratio = @as(f32, @floatFromInt(d)) / @as(f32, @floatFromInt(@max(v.density_max, 1)));
        const px = gx + @as(f32, @floatFromInt(i)) * bw;
        const bh = (gbot - gtop) * ratio;
        const done = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(v.density.len)) <= frac;
        g.rect(@round(px + (bw - width) / 2), gbot - bh, width, bh, if (done) highlight else gfx.rgb(0x4c505a));
    }
    const my = gbot + 8 * u;
    const mh = 18 * u;
    const mcx = gx + gw / 2;
    g.rect(gx, my + mh / 2, gw, u, divider);
    g.rect(mcx - 1, my, 2, mh, gfx.white);
    const shown = @min(v.timing_n, v.timing.len);
    for (0..shown) |i| {
        const idx = (v.timing_n - 1 - i) % v.timing.len;
        const off = std.math.clamp(@as(f32, @floatFromInt(v.timing[idx])) / 120_000, -1, 1);
        const a: u8 = @intCast(240 - i * 9);
        g.rect(mcx - off * gw / 2 - 1, my + 2, 2, mh - 4, (if (off > 0) gfx.cyan else gfx.amber).alpha(a));
    }
}

fn drawJudgeCounts(g: *gfx.Gfx, snap: *const session_mod.Snapshot, jx: f32, graph_y: f32, c_w: f32, graph_h: f32) void {
    const u = g.unit();
    const sc = &snap.score;
    var buf: [64]u8 = undefined;
    var early: u32 = 0;
    var late: u32 = 0;
    const full = c_w >= 146 * u and graph_h > 150 * u;
    const size = g.scaled(if (full) 16 else 13);
    const row_h = graph_h / 6;
    const short = [_][]const u8{ "PG", "GR", "GD", "BD", "PR" };
    for (short, 0..) |name, i| {
        const cnt = sc.counts[i];
        const extra: u32 = if (i == 4) sc.counts[5][0] + sc.counts[5][1] else 0;
        if (i > 0 and i < 4) {
            early += cnt[0];
            late += cnt[1];
        }
        const ry = graph_y + @as(f32, @floatFromInt(i)) * row_h;
        const total = cnt[0] + cnt[1] + extra;
        const ty = ry + row_h / 2 - @as(f32, @floatFromInt(size)) * 0.65;
        _ = g.text(if (full) judge_names[i] else name, jx, ty, size, muted);
        g.textRight(std.fmt.bufPrint(&buf, "{d}", .{total}) catch "", jx + c_w, ty, size, if (total == 0) muted else gfx.white);
    }
    const last = graph_y + graph_h - row_h / 2 - 9 * u;
    g.fmt(jx, last, g.scaled(13), muted, "F {d}", .{early});
    g.textRight(std.fmt.bufPrint(&buf, "S {d}", .{late}) catch "", jx + c_w, last, g.scaled(13), muted);
}

fn drawDeck(g: *gfx.Gfx, v: *View, s: *Session, snap: *const session_mod.Snapshot, t: i64, left: f32, status: []const u8) void {
    const chart = &s.chart;
    const u = g.h / 720;
    const gap = 16 * u;
    const space = g.w - left - 2 * gap;
    if (space < 112 * u) return;
    const tower = space >= 360 * u;
    const score_w = if (tower) std.math.clamp(space * 0.17, 116 * u, 168 * u) else space;
    const score_h = if (tower) g.h - 2 * gap else 154 * u;
    const bottom = g.h - gap - (if (tower) 0 else score_h + gap);
    drawScoreGraph(g, v, snap.score, chart.total_notes, left + gap, g.h - gap - score_h, score_w, score_h);
    const x = left + gap + (if (tower) score_w + gap else 0);
    const w = g.w - (if (tower) 2 * gap else gap) - x;
    const side = w >= 574 * u;
    const head = if (w < 320 * u) 130 * u else 86 * u;
    drawTitleBar(g, s, snap, x, w, w < 320 * u, status);
    const frac: f32 = if (chart.last_time_us > 0) std.math.clamp(@as(f32, @floatFromInt(snap.time_us)) / @as(f32, @floatFromInt(chart.last_time_us)), 0, 1) else 0;
    const top = head + gap;
    const stack = w < 228 * u;
    const stage_w = if (side) @min(w - 176 * u, 488 * u) else w;
    const stage_h = if (side) stage_w else @min(w, bottom - top - (if (stack) 310 * u else 230 * u));
    drawStage(g, v, s, snap, t, x + (stage_w - stage_h) / 2, top, stage_h, frac);
    const graph_y = if (side) top + stage_h + gap else bottom - 88 * u;
    if (side or stack) {
        const sx = if (side) x + stage_w + 2 * gap else x;
        const sw = x + w - sx;
        const sy = if (side) top else top + stage_h + gap;
        const sh = graph_y - gap - sy;
        const meters = sh * (if (side) @as(f32, 0.54) else 0.44);
        drawReadouts(g, chart, snap, sx, sy, sw, meters);
        g.rect(sx, sy + meters + gap / 2, sw, u, divider);
        drawJudgeCounts(g, snap, sx, sy + meters + gap, sw, sh - meters - gap);
    } else {
        const sy = top + stage_h + gap;
        const sw = (w - gap) / 2;
        drawReadouts(g, chart, snap, x, sy, sw, graph_y - gap - sy);
        drawJudgeCounts(g, snap, x + sw + gap, sy, sw, graph_y - gap - sy);
    }
    drawNotesGraph(g, v, x, graph_y + gap, w, bottom - graph_y - gap, frac);
}

test "density bars cover the same pixel width at fractional display scales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g: gfx.Gfx = .{ .gpa = arena.allocator(), .win = undefined, .max_texture = 1024, .w = 1920, .h = 1080 };
    var view: View = .{ .render_state = &.{}, .density = @splat(1), .density_max = 1 };
    drawNotesGraph(&g, &view, 17.3, 10, 723.5, 120, 0.51);
    var row: [800]u8 = @splat(0);
    const verts = g.batch.verts.items;
    for (0..verts.len / 4) |i| {
        const a = verts[4 * i];
        const b = verts[4 * i + 2];
        if (a.y > 50 or b.y < 50) continue;
        const left: usize = @intFromFloat(@round(a.x));
        const right: usize = @intFromFloat(@round(b.x));
        @memset(row[left..right], @intFromBool(a.col[0] != gfx.white.r));
    }
    var runs = std.mem.tokenizeScalar(u8, &row, 0);
    var bars: usize = 0;
    while (runs.next()) |bar| {
        try std.testing.expectEqual(4, bar.len);
        bars += 1;
    }
    try std.testing.expectEqual(view.density.len, bars);
}

test "the instrument panel stays outside the lanes in single, double and narrow play" {
    var s: Session = undefined;
    s.chart = try core.bms.parse(std.testing.allocator, "#BPM 120\n#WAV01 a.wav\n#00111:01\n", .{});
    defer s.chart.deinit();
    s.params = .{ .path = "" };
    s.load_warnings = 0;
    var view: View = .{ .render_state = &.{} };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]f32{ 1280, 1280, 1024, 960 }, [_]core.types.Mode{ .beat7, .beat14, .beat14, .beat14 }) |w, mode| {
        var g: gfx.Gfx = .{ .gpa = arena.allocator(), .win = undefined, .max_texture = 1024, .w = w };
        const lanes = layoutLanes(&g, mode, &.{}, false);
        const left = lanes.right;
        drawDeck(&g, &view, &s, &.{}, 0, left, "");
        try std.testing.expect(g.batch.verts.items.len > 0);
        for (g.batch.verts.items) |p| try std.testing.expect(p.x >= left and p.x <= w and p.y >= 0 and p.y <= g.h);
    }
}

test "hit feedback stays inside the gear and fades even on a held key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var snap: session_mod.Snapshot = .{ .time_us = 100_000, .held = @splat(true), .bomb_at_us = @splat(100_000) };
    try std.testing.expectEqual(1, hitPulse(&snap, 0));
    for (std.enums.values(core.types.Mode)) |mode| {
        var g: gfx.Gfx = .{ .gpa = arena.allocator(), .win = undefined, .max_texture = 1024 };
        const l = layoutLanes(&g, mode, &.{ .lift = 0.9 }, true);
        drawGear(&g, &l, &snap, &snap.held);
        drawController(&g, &l, &snap, &snap.held);
        for (g.batch.verts.items) |p| {
            try std.testing.expect(p.x >= l.left - 1 and p.x <= l.right);
            try std.testing.expect(p.y >= 0 and p.y <= l.pad_y + l.pad_h);
        }
    }
    snap.time_us += 60_000;
    try std.testing.expectEqual(0.5, hitPulse(&snap, 0));
    snap.time_us += 60_000;
    try std.testing.expectEqual(0, hitPulse(&snap, 0));
}

test "autoplay lights taps briefly and holds long notes; manual lights follow the keys" {
    var snap: session_mod.Snapshot = .{ .time_us = 200_000 };
    snap.flash_at_us[0] = 180_000;
    snap.holding[1] = 8;
    snap.held[2] = true;
    try std.testing.expectEqual(snap.held, litKeys(&snap, false));
    const lit = litKeys(&snap, true);
    try std.testing.expect(lit[0] and lit[1] and !lit[2]);
    snap.time_us += 100_000;
    try std.testing.expect(!litKeys(&snap, true)[0] and litKeys(&snap, true)[1]);
    snap.holding[1] = -1;
    try std.testing.expect(!litKeys(&snap, true)[1]);
}

test "notes sharing a pixel row on a lane draw once, so a dense frame stays within the upload" {
    var rows: RowSkip = .{};
    // A million notes from y 600 down to 300 on one lane draw once per row, 301; another lane counts apart.
    var drawn: usize = 0;
    for (0..1_000_000) |i| {
        if (!rows.seen(0, 600 - @as(f32, @floatFromInt(i)) * 0.0003)) drawn += 1;
    }
    try std.testing.expectEqual(@as(usize, 301), drawn);
    try std.testing.expect(!rows.seen(1, 300.2));
    try std.testing.expect(rows.seen(1, 300.9));
    try std.testing.expect(!rows.seen(0, std.math.nan(f32)));
}

test "a target's EX and the pace against it" {
    try std.testing.expectEqual(@as(u32, 77), targetEx(0, 77, 900));
    try std.testing.expectEqual(@as(u32, 1800), targetEx(1, 77, 900));
    try std.testing.expectEqual(@as(u32, 1600), targetEx(2, 77, 900));
    try std.testing.expectEqual(@as(u32, 2), targetEx(2, 0, 1));
    try std.testing.expectEqual(@as(u8, 1), paceTarget(0, true));
    try std.testing.expectEqual(@as(u8, 0), paceTarget(0, false));
    try std.testing.expectEqual(@as(u8, 3), paceTarget(3, true));
    try std.testing.expectEqual(@as(i64, 10), paceDiff(100, 1800, 50, 1000));
    try std.testing.expectEqual(@as(i64, -10), paceDiff(80, 1800, 50, 1000));
    try std.testing.expectEqual(@as(i64, -1000), paceDiff(800, 1800, 2000, 1000));
}

test "a 4 key gear has wide, mirrored lanes" {
    try std.testing.expect(keyWidth(.beat4) > keyWidth(.beat7) * 2);
    try std.testing.expectEqual(noteColor(.beat4, 0), noteColor(.beat4, 3));
    try std.testing.expectEqual(noteColor(.beat4, 1), noteColor(.beat4, 2));
    try std.testing.expect(noteColor(.beat4, 0).r != noteColor(.beat4, 1).r);
}

test "scratch on the right moves to the end in single play only" {
    var out: [core.types.max_lanes]u8 = undefined;
    const n = laneOrder(.beat7, true, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, out[0..n]);
    const d = laneOrder(.beat14, true, &out);
    try std.testing.expectEqual(@as(u8, 7), out[0]);
    try std.testing.expectEqual(@as(u8, 15), out[d - 1]);
}

test "green number maps to visible y" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.375), visibleY(600, 150), 1e-9);
}

test "scroll takes CONSTANT from the play, not from the settings" {
    const tl = [_]core.types.Timeline{.{ .time_us = 0, .y = 0, .section = 0, .bpm = 150, .stop_us = 0, .scroll = 1, .speed = 1, .bar = false }};
    const chart: core.types.Chart = .{ .arena = undefined, .bpm = 150, .timelines = @constCast(&tl) };
    var v: View = .{ .render_state = &.{} };
    const cfg: config.Config = .{ .hs_fix = 3, .assist = .{ .constant = true } };
    try std.testing.expect(scrollAt(&v, std.testing.allocator, &chart, &cfg, .{}, 0).per_us == null);
    try std.testing.expect(scrollAt(&v, std.testing.allocator, &chart, &cfg, .{ .constant = true }, 0).per_us != null);
}

test "main BPM finds a tempo that only starts late in the chart, past hundreds of others" {
    const base: core.types.Timeline = .{ .time_us = 0, .y = 0, .section = 0, .bpm = 100, .stop_us = 0, .scroll = 1, .speed = 1, .bar = false };
    var tl: [600]core.types.Timeline = @splat(base);
    for (&tl, 0..) |*t, i| {
        t.time_us = @intCast(i * 1000);
        t.bpm = @floatFromInt(100 + i);
    }
    const chart: core.types.Chart = .{ .arena = undefined, .bpm = 100, .timelines = &tl, .last_time_us = 60_000_000 };
    try std.testing.expectEqual(@as(f64, 699), mainBpm(std.testing.allocator, &chart));
}

test "a long note outlasting the margin is not skipped" {
    const notes = [_]Note{
        .{ .time_us = 0, .y = 0, .wav = -1, .lane = 0, .kind = .ln_start, .pair = 1 },
        .{ .time_us = 9_000_000, .y = 1, .wav = -1, .lane = 0, .kind = .ln_end, .pair = 0 },
    };
    const chart: core.types.Chart = .{ .arena = undefined, .notes = @constCast(&notes) };
    try std.testing.expectEqual(@as(usize, 0), skipPastNotes(&chart, 0, 8_000_000));
    try std.testing.expectEqual(@as(usize, 2), skipPastNotes(&chart, 0, 12_000_000));
}

test "timeline search, long LN tracking, and negative scroll detection" {
    const tls = [_]core.types.Timeline{
        .{ .time_us = 0, .y = 0, .section = 0, .bpm = 120, .stop_us = 0, .scroll = 1, .speed = 1, .bar = true },
        .{ .time_us = 2_000_000, .y = 1, .section = 1, .bpm = 120, .stop_us = 0, .scroll = 1, .speed = 1, .bar = true },
        .{ .time_us = 5_000_000, .y = 2.5, .section = 2.5, .bpm = 120, .stop_us = 0, .scroll = -1, .speed = 1, .bar = true },
    };
    try std.testing.expectEqual(@as(usize, 0), firstTimelineAt(&tls, -1));
    try std.testing.expectEqual(@as(usize, 1), firstTimelineAt(&tls, 1));
    try std.testing.expectEqual(@as(usize, 1), firstTimelineAt(&tls, 2_000_000));
    try std.testing.expectEqual(@as(usize, 3), firstTimelineAt(&tls, 6_000_000));

    var notes: [40]Note = undefined;
    for (&notes, 0..) |*n, i| n.* = .{ .time_us = @intCast(i * 250_000), .y = @floatFromInt(i), .wav = -1, .lane = 0, .kind = .normal };
    notes[0] = .{ .time_us = 0, .y = 0, .wav = -1, .lane = 0, .kind = .ln_start, .pair = 39 };
    notes[39] = .{ .time_us = 9_750_000, .y = 39, .wav = -1, .lane = 0, .kind = .ln_end, .pair = 0 };
    const chart: core.types.Chart = .{ .arena = undefined, .timelines = @constCast(&tls), .notes = &notes };
    var v: View = .{ .render_state = &.{} };
    v.prepareChart(&chart);
    try std.testing.expect(v.has_neg_scroll);
    try std.testing.expectEqual(@as(usize, 1), v.long_ln_count);
    try std.testing.expectEqual(@as(usize, 0), v.long_lns[0]);
    try std.testing.expectEqual(@as(usize, 36), v.advanceFirstNote(&chart, 11_000_000));
}
