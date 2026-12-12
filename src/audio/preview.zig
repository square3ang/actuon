const std = @import("std");
const c = @import("c");
const fs = @import("../platform/fs.zig");
const decode = @import("decode.zig");
const clip = @import("clip.zig");
const engine_mod = @import("engine.zig");
const Density = @import("../game/session.zig").Density;

/// Seconds of mixed UI audio to wait before freeing a replaced track (longer than any fade).
const retire_s = 3;

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    rate: u32,
    path: []const u8,
    from_chart: bool,
    graph: Density = @splat(0),
    data: []f32 = &.{},
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    thread: ?*c.SDL_Thread = null,

    fn run(ud: ?*anyopaque) callconv(.c) c_int {
        const j: *Job = @ptrCast(@alignCast(ud));
        defer j.done.store(true, .release);
        j.data = (if (j.from_chart) clip.render(j.gpa, j.io, j.path, j.rate, &j.cancel, &j.graph) else j.decodeFile()) catch return 0;
        return 0;
    }

    fn decodeFile(j: *Job) ![]f32 {
        const bytes = try fs.readAlloc(j.gpa, j.io, j.path, 1 << 28);
        defer j.gpa.free(bytes);
        const data = (try decode.decode(j.gpa, bytes, j.path, j.rate, &j.cancel)).data;
        // A dedicated preview has no parsed chart; sample its waveform without a second decode.
        j.graph = waveform(data);
        return data;
    }

    /// Hands over `path`, which the caller keeps or frees.
    fn finish(j: *Job) []const u8 {
        if (j.thread) |t| c.SDL_WaitThread(t, null);
        const path = j.path;
        j.gpa.destroy(j);
        return path;
    }
};

fn waveform(data: []const f32) Density {
    var bins: Density = @splat(0);
    for (&bins, 0..) |*bin, i| {
        const chunk = data[i * data.len / bins.len .. (i + 1) * data.len / bins.len];
        var at: usize = 0;
        while (at < chunk.len) : (at += chunk.len / 128 + 1) {
            const sample = @abs(chunk[at]);
            if (std.math.isFinite(sample)) bin.* = @max(bin.*, @as(u16, @intFromFloat(65535 * @min(1, sample))));
        }
    }
    return bins;
}

test "preview waveform handles empty, clipped and nonfinite audio" {
    try std.testing.expectEqual(0, std.mem.max(u16, &waveform(&.{})));
    const graph = waveform(&.{ std.math.nan(f32), -2, 0.5 });
    try std.testing.expectEqual(65535, std.mem.max(u16, &graph));
    try std.testing.expectEqual(32767, graph[graph.len - 1]);
}

const Retired = struct { data: []const f32, at_frames: u64 };

pub const Preview = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    rate: u32,
    frames: *const std.atomic.Value(u64) = &engine_mod.ui_frames,
    current: []const f32 = &.{},
    current_path: []const u8 = "",
    graph: Density = @splat(0),
    job: ?*Job = null,
    retired: std.ArrayList(Retired) = .empty,

    fn retire(p: *Preview, data: []const f32, at_frames: u64) void {
        if (data.len == 0) return;
        p.retired.appendAssumeCapacity(.{ .data = data, .at_frames = at_frames });
    }

    pub fn tick(p: *Preview, path: ?[]const u8, from_chart: bool, now: u64) void {
        _ = now;
        const mixed = p.frames.load(.acquire);
        const wait_frames = @as(u64, p.rate) * retire_s;
        var i: usize = 0;
        while (i < p.retired.items.len) {
            const r = p.retired.items[i];
            if (mixed -% r.at_frames < wait_frames) {
                i += 1;
                continue;
            }
            p.gpa.free(r.data);
            _ = p.retired.swapRemove(i);
        }
        // A tick retires at most once; out of memory, nothing changes until a later tick has room.
        p.retired.ensureUnusedCapacity(p.gpa, 1) catch return;
        if (p.job) |j| if (j.done.load(.acquire)) {
            const data = j.data;
            const graph = j.graph;
            const job_path = j.finish();
            p.job = null;
            if (path != null and std.mem.eql(u8, path.?, job_path)) {
                p.retire(p.current, mixed);
                p.gpa.free(p.current_path);
                p.current = data;
                p.current_path = job_path;
                p.graph = graph;
            } else {
                p.gpa.free(data);
                p.gpa.free(job_path);
            }
        };
        if (p.job) |j| if (path == null or !std.mem.eql(u8, path.?, j.path)) j.cancel.store(true, .release);
        const want = path orelse {
            p.retire(p.current, mixed);
            p.current = &.{};
            p.gpa.free(p.current_path);
            p.current_path = "";
            p.graph = @splat(0);
            return;
        };
        if (p.job != null or std.mem.eql(u8, want, p.current_path)) return;
        const j = p.gpa.create(Job) catch return;
        j.* = .{ .gpa = p.gpa, .io = p.io, .rate = p.rate, .from_chart = from_chart, .path = p.gpa.dupe(u8, want) catch {
            p.gpa.destroy(j);
            return;
        } };
        j.thread = c.SDL_CreateThread(Job.run, "preview", j);
        if (j.thread == null) j.done.store(true, .release);
        p.job = j;
    }

    /// Only once the engine has stopped, as its voices may still read this audio.
    pub fn deinit(p: *Preview) void {
        if (p.job) |j| {
            j.cancel.store(true, .release);
            if (j.thread) |t| c.SDL_WaitThread(t, null);
            j.thread = null;
            p.gpa.free(j.data);
            p.gpa.free(j.finish());
        }
        p.gpa.free(p.current);
        p.gpa.free(p.current_path);
        for (p.retired.items) |r| p.gpa.free(r.data);
        p.retired.deinit(p.gpa);
    }
};

pub fn isPreviewFile(name: []const u8, exts: []const []const u8) bool {
    const bare = if (std.mem.startsWith(u8, name, "_")) name[1..] else name;
    if (!std.ascii.startsWithIgnoreCase(bare, "preview")) return false;
    const ext = std.fs.path.extension(name);
    if (ext.len < 2) return false;
    for (exts) |e| if (std.ascii.eqlIgnoreCase(ext[1..], e)) return true;
    return false;
}

test "a folder's preview is known by its name and type" {
    const exts = [_][]const u8{ "ogg", "wav" };
    try std.testing.expect(isPreviewFile("preview_music.ogg", &exts));
    try std.testing.expect(isPreviewFile("_Preview.WAV", &exts));
    try std.testing.expect(!isPreviewFile("preview.png", &exts));
    try std.testing.expect(!isPreviewFile("kick.ogg", &exts));
    try std.testing.expect(!isPreviewFile("preview", &exts));
}

test "with nothing wanted, a preview goes silent and its audio waits out the fade" {
    var mixed: std.atomic.Value(u64) = .init(0);
    var p: Preview = .{ .gpa = std.testing.allocator, .io = std.testing.io, .rate = 48000, .frames = &mixed };
    defer p.deinit();
    const data = try std.testing.allocator.alloc(f32, 2);
    p.current = data;
    p.current_path = try std.testing.allocator.dupe(u8, "x");
    p.graph[0] = 1;
    p.tick(null, false, 1000);
    try std.testing.expectEqual(@as(usize, 0), p.current.len);
    try std.testing.expectEqual(0, p.graph[0]);
    try std.testing.expectEqual(@as(usize, 1), p.retired.items.len);
    // Wall clock alone cannot free while the audio thread is stalled.
    p.tick(null, false, 100_000);
    try std.testing.expectEqual(@as(usize, 1), p.retired.items.len);
    mixed.store(48000 * retire_s, .release);
    p.tick(null, false, 100_000);
    try std.testing.expectEqual(@as(usize, 0), p.retired.items.len);
}

test "a preview still mixing for a chart the cursor left is told to stop, then dropped" {
    const gpa = std.testing.allocator;
    var p: Preview = .{ .gpa = gpa, .io = std.testing.io, .rate = 48000 };
    defer p.deinit();
    const j = try gpa.create(Job);
    j.* = .{ .gpa = gpa, .io = std.testing.io, .rate = 48000, .from_chart = true, .path = try gpa.dupe(u8, "a.bms") };
    p.job = j;
    p.tick("a.bms", true, 0);
    try std.testing.expect(!j.cancel.load(.acquire));
    p.tick("b.bms", true, 0);
    try std.testing.expect(j.cancel.load(.acquire));
    j.data = try std.testing.allocator.alloc(f32, 2);
    j.graph[0] = 12;
    j.done.store(true, .release);
    p.tick("b.bms", true, 0);
    try std.testing.expectEqual(@as(usize, 0), p.current.len);
    try std.testing.expectEqual(0, p.graph[0]);
    try std.testing.expect(p.job != null);
    try std.testing.expectEqualStrings("b.bms", p.job.?.path);
}

test "out of memory, a preview keeps playing what it has rather than lose track of it" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 2 });
    var p: Preview = .{ .gpa = failing.allocator(), .io = std.testing.io, .rate = 48000 };
    defer p.deinit();
    p.current = try p.gpa.alloc(f32, 2);
    p.current_path = try p.gpa.dupe(u8, "x");
    p.tick(null, false, 1000);
    try std.testing.expectEqual(@as(usize, 2), p.current.len);
    failing.fail_index = std.math.maxInt(usize);
    p.tick(null, false, 1000);
    try std.testing.expectEqual(@as(usize, 0), p.current.len);
    try std.testing.expectEqual(@as(usize, 1), p.retired.items.len);
}
