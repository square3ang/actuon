//! Reads only session snapshots.
const std = @import("std");
const bga = @import("bga.zig");
const core = @import("actuon_core");
const gfx = @import("gfx.zig");
const scoreText = @import("result.zig").scoreText;
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const session_mod = @import("../game/session.zig");
const config = @import("../game/config.zig");
const Session = session_mod.Session;
const Note = core.types.Note;

pub const judge_names = [_][]const u8{ "PGREAT", "GREAT", "GOOD", "BAD", "POOR", "POOR" };
pub const judge_colors = [_]gfx.Color{
    gfx.sky,
    .{ .r = 96, .g = 150, .b = 250 },
    .{ .r = 120, .g = 138, .b = 176 },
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
        const u = g.unit();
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
        drawGear(g, &l, s, &snap);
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
        drawJudgeLine(g, &l);
        drawController(g, &l, &snap);
        drawGaugeInfo(g, &l, &snap, cfg);
        drawJudgePop(g, &l, &snap);

        const space = g.w - l.right - l.rail;
        const margin = @min(36 * u, space * 0.06);
        drawDeck(g, v, s, &snap, t, g.w - space + margin, space - 2 * margin, status);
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
    rail: f32,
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

/// With no turntable, 4 keys sit flat under the fingers, not staggered like a beat controller.
fn flatKeys(mode: core.types.Mode) bool {
    return mode == .beat4;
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
        .rail = 7 * u,
        .left = 14 * u + 7 * u,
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

fn drawGear(g: *gfx.Gfx, l: *const Lanes, s: *Session, snap: *const session_mod.Snapshot) void {
    const rail = gfx.rgb(0x434650);
    g.rect(l.left - l.rail, 0, l.rail, g.h, rail);
    g.rect(l.right, 0, l.rail, g.h, rail);
    g.rect(l.left, 0, l.w, l.base_y, gfx.rgb(0x06070a));
    for (l.order[0..l.n]) |lane| {
        if (noteColor(l.mode, lane).r >= 200 and l.mode.scratchOf(lane) < 0) g.rect(l.xs[lane], 0, l.ws[lane], l.base_y, gfx.rgb(0x11141b));
        g.rect(l.xs[lane], 0, 1, l.base_y, gfx.white.alpha(26));
    }
    g.vgrad(l.left, l.base_y * 0.7, l.w, l.base_y * 0.3, gfx.steel.alpha(0), gfx.steel.alpha(42));
    g.additive(true);
    for (l.order[0..l.n]) |lane| {
        const since = snap.time_us - snap.flash_at_us[lane];
        // Lit exactly while pressed. Autoplay has no held state, only the moment of each hit.
        const auto_hit = s.params.autoplay and since >= 0 and since < 60_000;
        if (snap.held[lane] or auto_hit) {
            const col = noteColor(l.mode, lane);
            g.vgrad(l.xs[lane], l.judge_y * 0.6, l.ws[lane], l.judge_y * 0.4, col.alpha(0), col.alpha(90));
        }
    }
    g.additive(false);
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
        } else g.rect(l.left, yy, l.w, 2, gfx.white.alpha(70));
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
        g.rect(l.xs[lane] + 5 * u, end_y, l.ws[lane] - 10 * u, y0 - end_y, col.alpha(if (held) 210 else 110));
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
    const nh: f32 = 11 * u;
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

fn drawJudgeLine(g: *gfx.Gfx, l: *const Lanes) void {
    const u = g.h / 720;
    g.rect(l.left, l.judge_y - 2 * u, l.w, 4 * u, gfx.white);
}

fn drawController(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot) void {
    const u = g.h / 720;
    g.rect(l.left, l.pad_y, l.w, g.h - l.pad_y, gfx.rgb(0x14161e));
    for (l.order[0..l.n]) |lane| {
        if (l.mode.scratchOf(lane) >= 0) {
            drawTurntable(g, l.xs[lane] + l.ws[lane] / 2, l.pad_y + l.pad_h / 2, @min(l.ws[lane], l.pad_h) / 2 - 3 * u, snap.held[lane]);
        } else if (flatKeys(l.mode)) {
            drawKey(g, l.xs[lane] + 3 * u, l.pad_y + 8 * u, l.ws[lane] - 6 * u, 76 * u, noteColor(l.mode, lane), snap.held[lane]);
        } else drawKey(g, l.xs[lane] + 3 * u, l.pad_y + (if (noteColor(l.mode, lane).r >= 200) 44 * u else 8 * u), l.ws[lane] - 6 * u, 40 * u, noteColor(l.mode, lane), snap.held[lane]);
    }
    if (l.two_sides) g.rect(l.xs[l.order[l.n / 2]] - l.gap_w, 0, l.gap_w, l.pad_y + l.pad_h, gfx.bg);
    g.additive(true);
    for (l.order[0..l.n]) |lane| drawBomb(g, snap, lane, l.xs[lane] + l.ws[lane] / 2, l.judge_y, l.ws[lane]);
    g.additive(false);
}

fn drawGaugeInfo(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot, cfg: *const config.Config) void {
    const u = g.unit();
    const info_y = l.pad_y + l.pad_h + 4 * u;
    const pad = 12 * u;
    drawGauge(g, l.left + pad, info_y, l.w - pad * 2, 14 * u, snap.gauge, snap.gauge_border, @backingInt(snap.gauge_type) >= 3);
    var buf: [48]u8 = undefined;
    const info2 = info_y + 20 * u;
    const label = g.text(gauge_labels[@backingInt(snap.gauge_type)], l.left + pad, info2, g.scaled(16), gfx.white);
    if (l.w - label.w > 200 * u) g.fmt(l.left + pad + label.w + 6 * u, info2, g.scaled(16), gfx.dim, "· {d} ms", .{cfg.green_ms});
    g.textRight(std.fmt.bufPrint(&buf, "{d:.1}%", .{snap.gauge}) catch "", l.right - pad, info2 - 2 * u, g.scaled(20), gfx.white);
    g.fmt(l.left + pad, info2 + 22 * u, g.scaled(13), gfx.dim, "GREEN {d}  C{d} L{d} H{d}", .{ cfg.green_ms * 3 / 5, @as(u32, @intFromFloat(cfg.lane_cover * 100)), @as(u32, @intFromFloat(@round(cfg.lift * 100))), @as(u32, @intFromFloat(@round(cfg.hidden * 100))) });
}

fn drawJudgePop(g: *gfx.Gfx, l: *const Lanes, snap: *const session_mod.Snapshot) void {
    const u = g.unit();
    const cx = l.left + l.w / 2;
    if (snap.last_judge != 255 and snap.time_us - snap.judge_at_us < 600_000) {
        const j = snap.last_judge;
        // A high lift leaves more room below the judge line than above it.
        const jy = if (l.judge_y < 240 * u) l.judge_y + 96 * u else l.judge_y * 0.75;
        if (snap.score.combo > 0) {
            var cb: [16]u8 = undefined;
            const combo = std.fmt.bufPrint(&cb, "{d}", .{snap.score.combo}) catch "";
            g.textPop(combo, cx, jy - 80 * u, g.scaled(72), gfx.white, l.w * 0.9);
        }
        g.textPop(judge_names[j], cx, jy, g.scaled(24), if (j == 0) gfx.white else judge_colors[j], l.w);
        if (j > 0 and j < 4) g.textPop(if (snap.last_fast_us > 0) "FAST" else "SLOW", cx, jy + 32 * u, g.scaled(14), if (snap.last_fast_us > 0) gfx.cyan else gfx.amber, l.w);
    }
}

fn drawNote(g: *gfx.Gfx, x: f32, y: f32, w: f32, h: f32, col: gfx.Color) void {
    g.rect(x + 1, y, w - 1, h, col);
}

fn drawBomb(g: *gfx.Gfx, snap: *const session_mod.Snapshot, lane: u8, cx: f32, y: f32, w: f32) void {
    const since = snap.time_us - snap.bomb_at_us[lane];
    const life = 240_000;
    if (since < 0 or since >= life) return;
    const p = @as(f32, @floatFromInt(since)) / life;
    const col = judge_colors[snap.bomb_judge[lane]];
    const a: u8 = @intFromFloat((1 - p) * 255);
    g.vgrad(cx - w / 2, y - w, w, w, col.alpha(0), col.alpha(a / 2));
}

fn drawTurntable(g: *gfx.Gfx, cx: f32, cy: f32, r: f32, held: bool) void {
    const col = if (held) gfx.danger else gfx.danger.alpha(110);
    g.disc(cx, cy, r, gfx.well);
    g.ring(cx, cy, r, 2 * g.unit(), 0, std.math.tau, col);
    g.disc(cx, cy, r * 0.3, col);
}

fn drawKey(g: *gfx.Gfx, x: f32, y: f32, w: f32, h: f32, col: gfx.Color, held: bool) void {
    g.round(x, y, w, h, 4 * g.unit(), if (held) col else gfx.mix(col, gfx.well, 0.72));
}

const scratch_red: gfx.Color = .{ .r = 235, .g = 48, .b = 62 };

pub fn noteColor(mode: core.types.Mode, lane: u8) gfx.Color {
    const blue = gfx.accent;
    const white: gfx.Color = .{ .r = 240, .g = 244, .b = 250 };
    if (mode.scratchOf(lane) >= 0) return scratch_red;
    // Mirrored, so both hands read the same colors.
    if (flatKeys(mode)) {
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

fn drawGauge(g: *gfx.Gfx, x: f32, y: f32, w: f32, h: f32, value: f32, border: f32, hard: bool) void {
    const segs = 50;
    const gap: f32 = 1;
    const seg_w = (w - gap * (segs - 1)) / segs;
    const filled: usize = @intFromFloat(@max(value, 0) / 2);
    g.rect(x, y, w, h, gfx.well);
    for (0..segs) |i| {
        const pct: f32 = @floatFromInt(i * 2);
        const col = if (hard) gfx.danger else if (pct >= border) gfx.cyan else gfx.accent;
        const fx = x + @as(f32, @floatFromInt(i)) * (seg_w + gap);
        g.rect(fx, y, seg_w, h, if (i < filled) col else col.alpha(36));
    }
}

fn drawScoreGraph(g: *gfx.Gfx, ex: u32, passed: u32, best: u32, notes: u32, x: f32, y: f32, w: f32, h: f32) void {
    const u = g.unit();
    const top = y + 24 * u;
    const bot = y + h;
    const gh = bot - top;
    const lx = x + 34 * u;
    const gw = w - 34 * u;
    const max: f32 = @floatFromInt(@max(notes * 2, 1));
    const marks = [_]struct { f32, []const u8 }{ .{ 8.0 / 9.0, "AAA" }, .{ 7.0 / 9.0, "" }, .{ 6.0 / 9.0, "A" } };
    for (marks) |m| {
        const my = bot - gh * m[0];
        g.rect(lx, my, gw, 1, gfx.white.alpha(50));
        if (m[1].len > 0) g.textRight(m[1], lx - 4 * u, my - 8 * u, g.scaled(12), gfx.dim);
    }
    const bw = gw / 2 - 6 * u;
    const vals = [_]struct { f32, gfx.Color }{ .{ @as(f32, @floatFromInt(ex)) / max, gfx.accent }, .{ @as(f32, @floatFromInt(best)) / max, gfx.steel } };
    for (vals, 0..) |val, i| {
        const bh = gh * @min(val[0], 1);
        const bx = lx + 3 * u + @as(f32, @floatFromInt(i)) * (bw + 6 * u);
        g.rect(bx, bot - bh, bw, bh, val[1]);
    }
    // Pace: where a max score would stand by now.
    const pace = bot - gh * @min(@as(f32, @floatFromInt(passed * 2)) / max, 1);
    g.rect(lx, pace, gw, 2, gfx.amber);
}

fn drawTitleBar(g: *gfx.Gfx, s: *Session, snap: *const session_mod.Snapshot, x: f32, w: f32, narrow: bool, status: []const u8) f32 {
    const chart = &s.chart;
    const u = g.unit();
    var buf: [64]u8 = undefined;
    const now_s: u64 = @intCast(@divTrunc(@max(snap.time_us, 0), 1_000_000));
    const total_s: u64 = @intCast(@divTrunc(@max(chart.last_time_us, 0), 1_000_000));
    const time_txt = std.fmt.bufPrint(&buf, "{d}:{d:0>2} / {d}:{d:0>2}", .{ now_s / 60, now_s % 60, total_s / 60, total_s % 60 }) catch "";
    const small = g.scaled(14);
    const before_clock = @max(0, w - g.measure(time_txt, small) - 12 * u);
    g.textRight(time_txt, x + w, if (narrow) 51 * u else 24 * u, small, gfx.dim);
    g.textClip(chart.title, x, 16 * u, if (narrow) w else before_clock, g.scaled(if (narrow) 20 else 24), gfx.white);
    const lv = std.fmt.bufPrint(&buf, "LV {s}", .{if (s.params.table_level.len > 0) s.params.table_level else chart.playlevel}) catch "";
    const lvl_w = @min(g.measure(lv, small), if (narrow) before_clock else w / 4);
    g.textClip(lv, x, 51 * u, lvl_w, small, gfx.dim);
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
        g.textClip(tag, x + lead, tag_y, @max(0, tag_w - lead), small, if (s.load_warnings > 0) gfx.amber else gfx.sky);
        if (narrow) tag_y += 23 * u;
    }
    return if (narrow) @max(104 * u, tag_y + 7 * u) else 84 * u;
}

fn drawStage(g: *gfx.Gfx, v: *View, s: *Session, snap: *const session_mod.Snapshot, t: i64, x: f32, w: f32, stage_y: f32, stage_h: f32) void {
    const chart = &s.chart;
    const u = g.unit();
    const radius = 28 * u;
    if (v.bga) |b| {
        b.draw(chart, t, snap.last_judge, snap.judge_at_us, .{ .x = x, .y = stage_y, .w = w, .h = stage_h }, .{ .stretch = 1 });
        g.corners(x, stage_y, w, stage_h, radius, gfx.bg);
    } else if (v.cover) |cover| {
        g.cover(cover, x, stage_y, w, stage_h, radius, .{});
    } else {
        g.round(x, stage_y, w, stage_h, radius, gfx.plate);
        const mid = stage_y + stage_h / 2;
        const title_size = g.scaled(if (w >= 600 * u) 48 else if (w >= 360 * u) 32 else 20);
        const title_w = @min(g.measure(chart.title, title_size), w - 40 * u);
        const artist_w = @min(g.measure(chart.artist, g.scaled(16)), w - 40 * u);
        g.textClip(chart.title, x + (w - title_w) / 2, mid - 40 * u, title_w, title_size, gfx.white);
        g.textClip(chart.artist, x + (w - artist_w) / 2, mid + 24 * u, artist_w, g.scaled(16), gfx.dim);
    }
}

fn drawReadouts(g: *gfx.Gfx, chart: *const core.types.Chart, snap: *const session_mod.Snapshot, x: f32, w: f32, read_y: f32, narrow: bool) void {
    const u = g.unit();
    const sc = &snap.score;
    const labels = [_][]const u8{ tr("EX score"), "BPM", tr("Max combo"), "BP" };
    const values = [_]u32{ sc.exScore(), @intFromFloat(@max(chart.bpmAt(snap.time_us), 0)), sc.max_combo, sc.missCount() };
    const size = g.scaled(if (w >= 600 * u) 28 else 22);
    const label_size = g.scaled(14);
    const num_y = read_y + 20 * u;
    for (labels, values, 0..) |label, val, i| {
        var buf: [13]u8 = undefined;
        const text = if (i == 1) std.fmt.bufPrint(&buf, "{d}", .{val}) catch "" else scoreText(&buf, val);
        if (narrow) {
            const row_y = read_y + @as(f32, @floatFromInt(i)) * 32 * u;
            g.textClip(label, x, row_y + 5 * u, @max(0, w - g.measure(text, size) - 4 * u), label_size, gfx.dim);
            g.textRight(text, x + w, row_y, size, gfx.white);
        } else if (i == 3) {
            g.textRight(label, x + w, read_y, label_size, gfx.dim);
            g.textRight(text, x + w, num_y, size, gfx.white);
        } else {
            const left = x + @as(f32, @floatFromInt(i)) * w * 0.3;
            _ = g.text(label, left, read_y, label_size, gfx.dim);
            _ = g.text(text, left, num_y, size, gfx.white);
        }
    }
    if (w >= 660 * u and chart.min_bpm != chart.max_bpm)
        g.fmt(x + w * 0.3 + 46 * u, read_y, g.scaled(13), gfx.dim, "{d:.0}–{d:.0}", .{ chart.min_bpm, chart.max_bpm });
}

fn drawNotesGraph(g: *gfx.Gfx, v: *View, gx: f32, gtop: f32, gw: f32, graph_h: f32, frac: f32) void {
    const u = g.unit();
    const gbot = gtop + graph_h - 26 * u;
    const bw = gw / @as(f32, @floatFromInt(v.density.len));
    for (v.density, 0..) |d, i| {
        const ratio = @as(f32, @floatFromInt(d)) / @as(f32, @floatFromInt(@max(v.density_max, 1)));
        const px = gx + @as(f32, @floatFromInt(i)) * bw;
        const bh = (gbot - gtop) * ratio;
        const done = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(v.density.len)) <= frac;
        g.rect(px, gbot - bh, @max(bw - 1, 1), bh, if (done) gfx.accent else gfx.steel);
    }
    g.rect(gx + gw * frac, gtop, 2, gbot - gtop, gfx.white);
    const my = gbot + 8 * u;
    const mh = 18 * u;
    const mcx = gx + gw / 2;
    g.round(gx, my, gw, mh, mh / 2, gfx.plate);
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
    const rows = [_][]const u8{ "PG", "GR", "GD", "BD", "PR" };
    for (rows, 0..) |name, i| {
        const cnt = sc.counts[i];
        const extra: u32 = if (i == 4) sc.counts[5][0] + sc.counts[5][1] else 0;
        if (i > 0 and i < 4) {
            early += cnt[0];
            late += cnt[1];
        }
        const ry = graph_y + @as(f32, @floatFromInt(i)) * 16 * u;
        _ = g.text(name, jx, ry, g.scaled(13), judge_colors[i]);
        g.textRight(std.fmt.bufPrint(&buf, "{d}", .{cnt[0] + cnt[1] + extra}) catch "", jx + c_w, ry, g.scaled(13), gfx.white);
    }
    g.fmt(jx, graph_y + graph_h - 16 * u, g.scaled(13), gfx.sky, "F {d}", .{early});
    g.textRight(std.fmt.bufPrint(&buf, "S {d}", .{late}) catch "", jx + c_w, graph_y + graph_h - 16 * u, g.scaled(13), gfx.amber);
}

fn drawDeck(g: *gfx.Gfx, v: *View, s: *Session, snap: *const session_mod.Snapshot, t: i64, x: f32, w: f32, status: []const u8) void {
    const chart = &s.chart;
    const u = g.unit();
    if (w < 120 * u) return;
    const narrow = w < 360 * u;
    const sc = &snap.score;
    const gap = 24 * u;
    const frac: f32 = if (chart.last_time_us > 0) std.math.clamp(@as(f32, @floatFromInt(snap.time_us)) / @as(f32, @floatFromInt(chart.last_time_us)), 0, 1) else 0;

    const stage_y = drawTitleBar(g, s, snap, x, w, narrow, status);
    const read_y = g.h - (if (narrow) @as(f32, 428) else 192) * u;
    drawStage(g, v, s, snap, t, x, w, stage_y, read_y - stage_y - 18 * u);
    drawReadouts(g, chart, snap, x, w, read_y, narrow);

    const graph_y = g.h - (if (narrow) @as(f32, 280) else 112) * u;
    g.rect(x, graph_y - 14 * u, w, u, gfx.rule);
    g.rect(x, graph_y - 14 * u, w * frac, 2 * u, gfx.accent);
    const graph_h = 96 * u;
    const a_w = if (narrow) w else w * 0.28;
    const pace = if (v.target_live) @as(i64, sc.exScore()) - v.target_ex else paceDiff(sc.exScore(), v.target_ex, sc.passed, chart.total_notes);
    var buf: [24]u8 = undefined;
    const delta = std.fmt.bufPrint(&buf, "{s}{d}", .{ if (pace >= 0) "+" else "-", @abs(pace) }) catch "";
    const size = g.scaled(13);
    g.textClip(v.target_label, x, graph_y, @max(0, a_w - g.measure(delta, size) - 6 * u), size, gfx.dim);
    g.textRight(delta, x + a_w, graph_y, size, if (pace >= 0) gfx.sky else gfx.amber);
    drawScoreGraph(g, sc.exScore(), sc.passed, v.target_ex, chart.total_notes, x, graph_y, a_w, graph_h);
    if (narrow) {
        drawNotesGraph(g, v, x, g.h - 172 * u, w, 52 * u, frac);
        drawJudgeCounts(g, snap, x, g.h - 112 * u, w, graph_h);
        return;
    }
    const c_w = w * 0.22;
    const b_w = w - a_w - c_w - gap * 2;
    const nx = x + a_w + gap;
    drawNotesGraph(g, v, nx, graph_y, b_w, graph_h, frac);
    drawJudgeCounts(g, snap, nx + b_w + gap, graph_y, c_w, graph_h);
}

test "notes sharing a pixel row on a lane draw once, so a dense frame stays within the upload" {
    var rows: RowSkip = .{};
    // A million notes from y 600 down to 300 on one lane draw one quad per row, 301; another lane counts apart.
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
