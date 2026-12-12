//! Decoded fully up front at the device rate, so playback does no I/O and no allocation.
const std = @import("std");
const c = @import("c");

pub const Sample = struct {
    data: []f32 = &.{}, // stereo frames
    pub fn frames(s: Sample) usize {
        return s.data.len / 2;
    }
};

const max_seconds = 30 * 60;

/// Decoders stop here, before resampling: a small file of silence can unpack into gigabytes.
const max_raw_samples = max_seconds * 48000 * 2;

const Raw = struct { samples: []f32, channels: u32, rate: u32 };

fn lower(path: []const u8, buf: []u8) []const u8 {
    return std.ascii.lowerString(buf, path[path.len -| @min(path.len, buf.len)..]);
}

fn tryOrder(bytes: []const u8, name: []const u8) [4]u8 {
    // Content magic first so mislabeled charts skip failed decoder probes; all four still remain as fallbacks.
    if (bytes.len >= 4) {
        if (std.mem.eql(u8, bytes[0..4], "RIFF") or std.mem.eql(u8, bytes[0..4], "RF64") or std.mem.eql(u8, bytes[0..4], "BW64")) return .{ 'w', 'o', 'f', 'm' };
        if (std.mem.eql(u8, bytes[0..4], "OggS")) return .{ 'o', 'w', 'f', 'm' };
        if (std.mem.eql(u8, bytes[0..4], "fLaC")) return .{ 'f', 'w', 'o', 'm' };
        if (std.mem.eql(u8, bytes[0..3], "ID3")) return .{ 'm', 'w', 'o', 'f' };
    }
    var ext_buf: [8]u8 = undefined;
    const ext = lower(std.fs.path.extension(name), &ext_buf);
    if (std.mem.eql(u8, ext, ".ogg")) return .{ 'o', 'w', 'f', 'm' };
    if (std.mem.eql(u8, ext, ".flac")) return .{ 'f', 'w', 'o', 'm' };
    if (std.mem.eql(u8, ext, ".mp3")) return .{ 'm', 'w', 'o', 'f' };
    return .{ 'w', 'o', 'f', 'm' };
}

const FlacInfo = struct { rate: u32, channels: u32, total: u64 };

fn flacStreamInfo(bytes: []const u8) ?FlacInfo {
    if (bytes.len < 26 or !std.mem.startsWith(u8, bytes, "fLaC") or (bytes[4] & 0x7F) != 0) return null;
    const rate = @as(u32, bytes[18]) << 12 | @as(u32, bytes[19]) << 4 | bytes[20] >> 4;
    const channels = (bytes[20] >> 1 & 7) + 1;
    const total: u64 = (@as(u64, bytes[21] & 0x0F) << 32) | (@as(u64, bytes[22]) << 24) | (@as(u64, bytes[23]) << 16) | (@as(u64, bytes[24]) << 8) | bytes[25];
    return .{ .rate = rate, .channels = channels, .total = total };
}

fn oggHeaderInfo(bytes: []const u8) ?struct { rate: u32, total: u64 } {
    if (bytes.len < 28 or !std.mem.eql(u8, bytes[0..4], "OggS")) return null;
    const id = 27 + @as(usize, bytes[26]);
    if (bytes.len < id + 16 or !std.mem.eql(u8, bytes[id .. id + 7], "\x01vorbis")) return null;
    const rate = std.mem.readInt(u32, bytes[id + 12 ..][0..4], .little);
    const last = std.mem.lastIndexOf(u8, bytes, "OggS") orelse return null;
    if (bytes.len < last + 14) return null;
    return .{ .rate = rate, .total = std.mem.readInt(u64, bytes[last + 6 ..][0..8], .little) };
}

fn exceedsMaxFrames(frames: u64, channels: u32, rate: u32) bool {
    if (channels == 0 or rate == 0) return true;
    return frames > max_raw_samples / channels or frames > @as(u64, max_seconds) * rate;
}

fn decodeRaw(gpa: std.mem.Allocator, bytes: []const u8, name: []const u8, cancel: ?*const std.atomic.Value(bool)) !Raw {
    if (cancel) |f| if (f.load(.monotonic)) return error.Canceled;
    for (tryOrder(bytes, name)) |t| switch (t) {
        'w' => {
            var w: c.drwav = undefined;
            if (c.drwav_init_memory(&w, bytes.ptr, bytes.len, null) != 0) {
                defer _ = c.drwav_uninit(&w);
                if (w.channels > 0 and w.channels <= max_channels and w.sampleRate > 0) {
                    if (w.totalPCMFrameCount > 0 and exceedsMaxFrames(w.totalPCMFrameCount, w.channels, w.sampleRate)) return error.UndecodableAudio;
                    const hint: usize = @intCast(@min(w.totalPCMFrameCount, bytes.len));
                    if (try readAll(gpa, cancel, &w, w.channels, w.sampleRate, hint, c.drwav_read_pcm_frames_f32)) |raw| return raw;
                }
            }
        },
        // drflac is opaque to zig, so rate, channels and total frames come from STREAMINFO, which a native FLAC file opens with.
        'f' => if (flacStreamInfo(bytes)) |info| {
            if (info.channels > 0 and info.channels <= max_channels and info.rate > 0) {
                if (info.total > 0 and exceedsMaxFrames(info.total, info.channels, info.rate)) return error.UndecodableAudio;
                if (c.drflac_open_memory(bytes.ptr, bytes.len, null)) |f| {
                    defer c.drflac_close(f);
                    const cap_bound: u64 = @max(@as(u64, bytes.len) * 4, 4096);
                    const hint: usize = @intCast(@min(info.total, cap_bound));
                    if (try readAll(gpa, cancel, f, info.channels, info.rate, hint, c.drflac_read_pcm_frames_f32)) |raw| return raw;
                }
            }
        },
        'm' => {
            var m: c.drmp3 = undefined;
            if (c.drmp3_init_memory(&m, bytes.ptr, bytes.len, null) != 0) {
                defer c.drmp3_uninit(&m);
                if (try readAll(gpa, cancel, &m, m.channels, m.sampleRate, 0, c.drmp3_read_pcm_frames_f32)) |raw| return raw;
            }
        },
        'o' => if (bytes.len <= std.math.maxInt(c_int)) {
            var err: c_int = 0;
            if (c.stb_vorbis_open_memory(bytes.ptr, @intCast(bytes.len), &err, null)) |v| {
                defer c.stb_vorbis_close(v);
                const info = c.stb_vorbis_get_info(v);
                var ogg: Ogg = .{ .v = v, .channels = info.channels };
                if (info.channels > 0) {
                    const cap_bound: u64 = @max(@as(u64, bytes.len) * 4, 4096);
                    const est: u64 = if (oggHeaderInfo(bytes)) |h| h.total else 0;
                    const hint: usize = @intCast(@min(est, cap_bound));
                    if (try readAll(gpa, cancel, &ogg, @intCast(info.channels), info.sample_rate, hint, Ogg.read)) |raw| return raw;
                }
            }
        },
        else => unreachable,
    };
    return error.UndecodableAudio;
}

const max_channels = 16;

fn readAll(gpa: std.mem.Allocator, cancel: ?*const std.atomic.Value(bool), dec: anytype, channels: u32, rate: u32, hint_frames: usize, comptime read: anytype) !?Raw {
    if (channels == 0 or channels > max_channels or rate == 0) return null;
    const chunk: usize = 16384;
    const ch: usize = channels;
    const max_frames: usize = @min(max_raw_samples / ch, @as(usize, max_seconds) * rate);
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(gpa);
    const capped_hint = @min(hint_frames, max_frames);
    if (capped_hint > 0) try out.ensureTotalCapacityPrecise(gpa, capped_hint * ch);
    while (true) {
        if (cancel) |f| if (f.load(.monotonic)) return error.Canceled;
        const cap_rem = (out.capacity - out.items.len) / ch;
        // When a header-sized buffer is full, probe on stack before growing so exact hints avoid a trailing realloc.
        if (cap_rem == 0 and out.items.len > 0) {
            var probe: [16 * max_channels]f32 = undefined;
            const probe_frames = probe.len / ch;
            const got: usize = @intCast(@min(read(dec, probe_frames, &probe), probe_frames));
            if (got == 0) break;
            if (out.items.len / ch + got > max_frames) return error.UndecodableAudio;
            try out.appendSlice(gpa, probe[0 .. got * ch]);
            if (got < probe_frames) break;
            continue;
        }
        const want = if (cap_rem > 0) @min(cap_rem, chunk) else chunk;
        const room = try out.addManyAsSlice(gpa, want * ch);
        const got: usize = @intCast(@min(read(dec, want, room.ptr), want));
        out.shrinkRetainingCapacity(out.items.len - (want - got) * ch);
        if (out.items.len / ch > max_frames) return error.UndecodableAudio;
        if (got < want) break;
    }
    if (out.items.len == 0) {
        out.deinit(gpa);
        return null;
    }
    return .{ .samples = try out.toOwnedSlice(gpa), .channels = channels, .rate = rate };
}

/// stb_vorbis counts in samples across channels, where the dr_libs count frames.
const Ogg = struct {
    v: *c.stb_vorbis,
    channels: c_int,

    fn read(o: *Ogg, frames: u64, buf: [*]f32) u64 {
        return @intCast(@max(c.stb_vorbis_get_samples_float_interleaved(o.v, o.channels, buf, @intCast(frames * @as(u64, @intCast(o.channels)))), 0));
    }
};

pub fn lengthUs(bytes: []const u8) ?i64 {
    if (flacStreamInfo(bytes)) |info| {
        if (usOf(info.total, info.rate)) |us| return us;
    }
    var w: c.drwav = undefined;
    if (c.drwav_init_memory(&w, bytes.ptr, bytes.len, null) != 0) {
        defer _ = c.drwav_uninit(&w);
        return usOf(w.totalPCMFrameCount, w.sampleRate);
    }
    return oggLengthUs(bytes);
}

/// Last granule over the first packet's rate: stb_vorbis would build codebooks, costing more than a short decode.
fn oggLengthUs(bytes: []const u8) ?i64 {
    const info = oggHeaderInfo(bytes) orelse return null;
    return usOf(info.total, info.rate);
}

fn usOf(frames: u64, rate: u32) ?i64 {
    if (frames == 0 or rate == 0) return null;
    return @intCast(@min(@as(u128, frames) * 1_000_000 / rate, std.math.maxInt(i64)));
}

inline fn hermite(x0: f32, x1: f32, x2: f32, x3: f32, t: f32) f32 {
    const a = -0.5 * x0 + 1.5 * x1 - 1.5 * x2 + 0.5 * x3;
    const b = x0 - 2.5 * x1 + 2 * x2 - 0.5 * x3;
    const cc = -0.5 * x0 + 0.5 * x2;
    return ((a * t + b) * t + cc) * t + x1;
}

inline fn hermite4(x0: @Vector(4, f32), x1: @Vector(4, f32), x2: @Vector(4, f32), x3: @Vector(4, f32), t: @Vector(4, f32)) @Vector(4, f32) {
    const half: @Vector(4, f32) = @splat(0.5);
    const cc = (x2 - x0) * half;
    const v = x1 - x2;
    const w = cc + v;
    const a = w + v + (x3 - x1) * half;
    const b_neg = w + a;
    return ((a * t - b_neg) * t + cc) * t + x1;
}

/// A set `cancel` stops the decode between chunks, so one long song does not hold a backed-out load.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, name: []const u8, out_rate: u32, cancel: ?*const std.atomic.Value(bool)) !Sample {
    const raw = try decodeRaw(gpa, bytes, name, cancel);
    if (raw.channels == 2 and raw.rate == out_rate) return .{ .data = raw.samples };
    defer gpa.free(raw.samples);
    return resample(gpa, raw.samples, raw.channels, raw.rate, out_rate);
}

pub fn decodeSpan(gpa: std.mem.Allocator, bytes: []const u8, name: []const u8, out_rate: u32, from_us: i64, len_us: i64) !Sample {
    if (try spanSeek(gpa, bytes, from_us, len_us)) |span| {
        if (span.channels == 2 and span.rate == out_rate) return .{ .data = span.samples };
        defer gpa.free(span.samples);
        return resample(gpa, span.samples, span.channels, span.rate, out_rate);
    }
    const raw = try decodeRaw(gpa, bytes, name, null);
    defer gpa.free(raw.samples);
    const ch = raw.channels;
    const frames = raw.samples.len / ch;
    const a = @min(framesAt(from_us, raw.rate), frames);
    const b = @min(a + framesAt(len_us, raw.rate), frames);
    return resample(gpa, raw.samples[a * ch .. b * ch], ch, raw.rate, out_rate);
}

fn framesAt(us: i64, rate: u32) usize {
    return @intCast(@min(@as(u128, @intCast(@max(us, 0))) * rate / 1_000_000, max_seconds * @as(u128, rate)));
}

fn spanSeek(gpa: std.mem.Allocator, bytes: []const u8, from_us: i64, len_us: i64) !?Raw {
    if (std.mem.startsWith(u8, bytes, "OggS") and bytes.len <= std.math.maxInt(c_int)) return try oggSpan(gpa, bytes, from_us, len_us);
    if (bytes.len >= 4 and (std.mem.eql(u8, bytes[0..4], "RIFF") or std.mem.eql(u8, bytes[0..4], "RF64") or std.mem.eql(u8, bytes[0..4], "BW64"))) return try wavSpan(gpa, bytes, from_us, len_us);
    if (flacStreamInfo(bytes)) |info| return try flacSpan(gpa, bytes, info, from_us, len_us);
    return null;
}

fn wavSpan(gpa: std.mem.Allocator, bytes: []const u8, from_us: i64, len_us: i64) !?Raw {
    var w: c.drwav = undefined;
    if (c.drwav_init_memory(&w, bytes.ptr, bytes.len, null) == 0) return null;
    defer _ = c.drwav_uninit(&w);
    if (w.channels == 0 or w.channels > max_channels or w.sampleRate == 0) return error.UndecodableAudio;
    const ch: usize = w.channels;
    const total: usize = @intCast(@min(w.totalPCMFrameCount, @as(u64, std.math.maxInt(usize))));
    const from = @min(framesAt(from_us, w.sampleRate), total);
    const n = @min(framesAt(len_us, w.sampleRate), total - from);
    if (n == 0) return .{ .samples = &.{}, .channels = w.channels, .rate = w.sampleRate };
    if (n * ch > max_raw_samples) return error.UndecodableAudio;
    if (from > 0 and c.drwav_seek_to_pcm_frame(&w, from) == 0) return null;
    const out = try gpa.alloc(f32, n * ch);
    errdefer gpa.free(out);
    const got: usize = @intCast(@min(c.drwav_read_pcm_frames_f32(&w, n, out.ptr), n));
    if (got == n) return .{ .samples = out, .channels = w.channels, .rate = w.sampleRate };
    return .{ .samples = try gpa.realloc(out, got * ch), .channels = w.channels, .rate = w.sampleRate };
}

fn flacSpan(gpa: std.mem.Allocator, bytes: []const u8, info: FlacInfo, from_us: i64, len_us: i64) !?Raw {
    if (info.channels == 0 or info.channels > max_channels or info.rate == 0 or info.total == 0) return null;
    const f = c.drflac_open_memory(bytes.ptr, bytes.len, null) orelse return null;
    defer c.drflac_close(f);
    const ch: usize = info.channels;
    const total: usize = @intCast(@min(info.total, @as(u64, std.math.maxInt(usize))));
    const from = @min(framesAt(from_us, info.rate), total);
    const n = @min(framesAt(len_us, info.rate), total - from);
    if (n == 0) return .{ .samples = &.{}, .channels = info.channels, .rate = info.rate };
    if (n * ch > max_raw_samples) return error.UndecodableAudio;
    if (from > 0 and c.drflac_seek_to_pcm_frame(f, from) == 0) return null;
    const out = try gpa.alloc(f32, n * ch);
    errdefer gpa.free(out);
    const got: usize = @intCast(@min(c.drflac_read_pcm_frames_f32(f, n, out.ptr), n));
    if (got == n) return .{ .samples = out, .channels = info.channels, .rate = info.rate };
    return .{ .samples = try gpa.realloc(out, got * ch), .channels = info.channels, .rate = info.rate };
}

fn oggSpan(gpa: std.mem.Allocator, bytes: []const u8, from_us: i64, len_us: i64) !Raw {
    var err: c_int = 0;
    const v = c.stb_vorbis_open_memory(bytes.ptr, @intCast(bytes.len), &err, null) orelse return error.UndecodableAudio;
    defer c.stb_vorbis_close(v);
    const info = c.stb_vorbis_get_info(v);
    if (info.channels <= 0 or info.channels > max_channels or info.sample_rate == 0) return error.UndecodableAudio;
    const ch: usize = @intCast(info.channels);
    const total: usize = c.stb_vorbis_stream_length_in_samples(v);
    const from = @min(framesAt(from_us, info.sample_rate), total);
    const n = @min(framesAt(len_us, info.sample_rate), total - from);
    if (n == 0) return .{ .samples = &.{}, .channels = @intCast(ch), .rate = info.sample_rate };
    if (n * ch > max_raw_samples) return error.UndecodableAudio;
    if (from > 0 and c.stb_vorbis_seek(v, @intCast(from)) == 0) return error.UndecodableAudio;
    const out = try gpa.alloc(f32, n * ch);
    errdefer gpa.free(out);
    const got: usize = @intCast(@max(c.stb_vorbis_get_samples_float_interleaved(v, info.channels, out.ptr, @intCast(out.len)), 0));
    if (got == n) return .{ .samples = out, .channels = @intCast(ch), .rate = info.sample_rate };
    return .{ .samples = try gpa.realloc(out, got * ch), .channels = @intCast(ch), .rate = info.sample_rate };
}

fn resample(gpa: std.mem.Allocator, samples: []const f32, ch: u32, rate: u32, out_rate: u32) !Sample {
    const in_frames = samples.len / ch;
    if (rate == 0) return error.UndecodableAudio;
    if (in_frames == 0) return .{ .data = &.{} };
    const ratio = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(out_rate));
    const out_len = @ceil(@as(f64, @floatFromInt(in_frames)) / ratio);
    // A tiny header rate would make a small file resample into gigabytes.
    if (out_len > @as(f64, @floatFromInt(max_seconds * out_rate))) return error.UndecodableAudio;
    const out_frames: usize = @intFromFloat(out_len);
    const out = try gpa.alloc(f32, out_frames * 2);
    if (rate == out_rate) {
        if (ch == 2) {
            @memcpy(out, samples[0 .. out_frames * 2]);
        } else if (ch == 1) {
            var i: usize = 0;
            while (i + 4 <= out_frames) : (i += 4) {
                const v: @Vector(4, f32) = samples[i..][0..4].*;
                out[i * 2 ..][0..4].* = @shuffle(f32, v, v, [4]i32{ 0, 0, 1, 1 });
                out[i * 2 + 4 ..][0..4].* = @shuffle(f32, v, v, [4]i32{ 2, 2, 3, 3 });
            }
            while (i < out_frames) : (i += 1) {
                out[i * 2] = samples[i];
                out[i * 2 + 1] = samples[i];
            }
        } else {
            const stride: usize = ch;
            for (0..out_frames) |i| {
                out[i * 2] = samples[i * stride];
                out[i * 2 + 1] = samples[i * stride + 1];
            }
        }
        return .{ .data = out };
    }

    const at = struct {
        inline fn f(s: []const f32, chn: u32, idx_i: i64, side: u32, n: usize) f32 {
            const idx: usize = @intCast(std.math.clamp(idx_i, 0, @as(i64, @intCast(n)) - 1));
            return s[idx * chn + @min(side, chn - 1)];
        }
    }.f;

    var i: usize = 0;
    if (in_frames >= 4 and (ch == 1 or ch == 2)) {
        // Left boundary where p < 1.
        while (i < out_frames) : (i += 1) {
            const pos = @as(f64, @floatFromInt(i)) * ratio;
            const p: usize = @intFromFloat(pos);
            if (p >= 1) break;
            const t: f32 = @floatCast(pos - @as(f64, @floatFromInt(p)));
            const pi: i64 = @intCast(p);
            if (ch == 1) {
                const v = hermite(at(samples, 1, pi - 1, 0, in_frames), at(samples, 1, pi, 0, in_frames), at(samples, 1, pi + 1, 0, in_frames), at(samples, 1, pi + 2, 0, in_frames), t);
                out[i * 2] = v;
                out[i * 2 + 1] = v;
            } else {
                out[i * 2] = hermite(at(samples, 2, pi - 1, 0, in_frames), at(samples, 2, pi, 0, in_frames), at(samples, 2, pi + 1, 0, in_frames), at(samples, 2, pi + 2, 0, in_frames), t);
                out[i * 2 + 1] = hermite(at(samples, 2, pi - 1, 1, in_frames), at(samples, 2, pi, 1, in_frames), at(samples, 2, pi + 1, 1, in_frames), at(samples, 2, pi + 2, 1, in_frames), t);
            }
        }
        // Interior bulk where 1 <= p and p + 2 < in_frames: 32.32 fixed-point re-anchored per 1024 frames keeps drift < f32 eps.
        var mid_end: usize = @min(out_frames, @as(usize, @intFromFloat(@as(f64, @floatFromInt(in_frames - 2)) / ratio)));
        while (mid_end > i and @as(usize, @intFromFloat(@as(f64, @floatFromInt(mid_end - 1)) * ratio)) + 2 >= in_frames) mid_end -= 1;

        if (ratio < 1024.0) {
            const step_q32: u64 = @intFromFloat(@round(ratio * 4294967296.0));
            // Signed i32 shift avoids SSE2 u32->f32 emulation while retaining 31 bits (> f32's 24-bit mantissa).
            const inv_q31: f32 = 1.0 / 2147483648.0;
            const sp = samples.ptr;
            const op = out.ptr;
            while (i < mid_end) {
                const block_end = @min(i + 1024, mid_end);
                var pos: u64 = @intFromFloat(@as(f64, @floatFromInt(i)) * ratio * 4294967296.0);
                const last_pos = pos + @as(u64, block_end - i - 1) * step_q32;
                if ((pos >> 32) < 1 or @as(usize, @intCast(last_pos >> 32)) + 2 >= in_frames) break;
                if (ch == 2) {
                    while (i + 2 <= block_end) : (i += 2) {
                        const p0: usize = @intCast(pos >> 32);
                        const t0: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(@as(u32, @truncate(pos)) >> 1)))) * inv_q31;
                        pos += step_q32;
                        const p1: usize = @intCast(pos >> 32);
                        const t1: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(@as(u32, @truncate(pos)) >> 1)))) * inv_q31;
                        pos += step_q32;
                        const s0 = sp + (p0 - 1) * 2;
                        const s1 = sp + (p1 - 1) * 2;
                        const a0: @Vector(4, f32) = s0[0..4].*;
                        const b0: @Vector(4, f32) = s0[4..8].*;
                        const a1: @Vector(4, f32) = s1[0..4].*;
                        const b1: @Vector(4, f32) = s1[4..8].*;
                        const x0 = @shuffle(f32, a0, a1, [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1) });
                        const x1 = @shuffle(f32, a0, a1, [4]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3) });
                        const x2 = @shuffle(f32, b0, b1, [4]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1) });
                        const x3 = @shuffle(f32, b0, b1, [4]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3) });
                        op[i * 2 ..][0..4].* = hermite4(x0, x1, x2, x3, .{ t0, t0, t1, t1 });
                    }
                    if (i < block_end) {
                        const p0: usize = @intCast(pos >> 32);
                        const t0: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(@as(u32, @truncate(pos)) >> 1)))) * inv_q31;
                        const s0 = sp + (p0 - 1) * 2;
                        op[i * 2] = hermite(s0[0], s0[2], s0[4], s0[6], t0);
                        op[i * 2 + 1] = hermite(s0[1], s0[3], s0[5], s0[7], t0);
                        i += 1;
                    }
                } else {
                    while (i + 4 <= block_end) : (i += 4) {
                        const p0: usize = @intCast(pos >> 32);
                        const f0: i32 = @intCast(@as(u32, @truncate(pos)) >> 1);
                        pos += step_q32;
                        const p1: usize = @intCast(pos >> 32);
                        const f1: i32 = @intCast(@as(u32, @truncate(pos)) >> 1);
                        pos += step_q32;
                        const p2: usize = @intCast(pos >> 32);
                        const f2: i32 = @intCast(@as(u32, @truncate(pos)) >> 1);
                        pos += step_q32;
                        const p3: usize = @intCast(pos >> 32);
                        const f3: i32 = @intCast(@as(u32, @truncate(pos)) >> 1);
                        pos += step_q32;
                        const tv = @as(@Vector(4, f32), @floatFromInt(@Vector(4, i32){ f0, f1, f2, f3 })) * @as(@Vector(4, f32), @splat(inv_q31));
                        const x0: @Vector(4, f32) = .{ sp[p0 - 1], sp[p1 - 1], sp[p2 - 1], sp[p3 - 1] };
                        const x1: @Vector(4, f32) = .{ sp[p0], sp[p1], sp[p2], sp[p3] };
                        const x2: @Vector(4, f32) = .{ sp[p0 + 1], sp[p1 + 1], sp[p2 + 1], sp[p3 + 1] };
                        const x3: @Vector(4, f32) = .{ sp[p0 + 2], sp[p1 + 2], sp[p2 + 2], sp[p3 + 2] };
                        const v = hermite4(x0, x1, x2, x3, tv);
                        op[i * 2 ..][0..4].* = @shuffle(f32, v, v, [4]i32{ 0, 0, 1, 1 });
                        op[i * 2 + 4 ..][0..4].* = @shuffle(f32, v, v, [4]i32{ 2, 2, 3, 3 });
                    }
                    while (i < block_end) : (i += 1) {
                        const p0: usize = @intCast(pos >> 32);
                        const t0: f32 = @as(f32, @floatFromInt(@as(i32, @intCast(@as(u32, @truncate(pos)) >> 1)))) * inv_q31;
                        pos += step_q32;
                        const v = hermite(sp[p0 - 1], sp[p0], sp[p0 + 1], sp[p0 + 2], t0);
                        op[i * 2] = v;
                        op[i * 2 + 1] = v;
                    }
                }
            }
        }
    }

    while (i < out_frames) : (i += 1) {
        const pos = @as(f64, @floatFromInt(i)) * ratio;
        const p: usize = @intFromFloat(pos);
        const t: f32 = @floatCast(pos - @as(f64, @floatFromInt(p)));
        const pi: i64 = @intCast(p);
        if (ch == 1) {
            const v = hermite(at(samples, 1, pi - 1, 0, in_frames), at(samples, 1, pi, 0, in_frames), at(samples, 1, pi + 1, 0, in_frames), at(samples, 1, pi + 2, 0, in_frames), t);
            out[i * 2] = v;
            out[i * 2 + 1] = v;
        } else {
            out[i * 2] = hermite(at(samples, ch, pi - 1, 0, in_frames), at(samples, ch, pi, 0, in_frames), at(samples, ch, pi + 1, 0, in_frames), at(samples, ch, pi + 2, 0, in_frames), t);
            out[i * 2 + 1] = hermite(at(samples, ch, pi - 1, 1, in_frames), at(samples, ch, pi, 1, in_frames), at(samples, ch, pi + 1, 1, in_frames), at(samples, ch, pi + 2, 1, in_frames), t);
        }
    }
    return .{ .data = out };
}

test "a sound longer than any song is refused while reading, not after" {
    const fs = @import("../platform/fs.zig");
    const gpa = std.testing.allocator;
    // 1 s of tone at 8 kHz decodes; 30.5 min of silence fits in 9 KB and does not.
    const tone = try fs.readAlloc(gpa, std.testing.io, "tests/audio/short_tone.flac", 1 << 20);
    defer gpa.free(tone);
    const s = try decode(gpa, tone, "short_tone.flac", 48000, null);
    defer gpa.free(s.data);
    try std.testing.expectEqual(@as(usize, 48000), s.frames());
    const long = try fs.readAlloc(gpa, std.testing.io, "tests/audio/long_silence.flac", 1 << 20);
    defer gpa.free(long);
    try std.testing.expectError(error.UndecodableAudio, decodeRaw(gpa, long, "long_silence.flac", null));
}

test "a canceled decode stops and frees what it read" {
    const fs = @import("../platform/fs.zig");
    const gpa = std.testing.allocator;
    const tone = try fs.readAlloc(gpa, std.testing.io, "tests/audio/short_tone.flac", 1 << 20);
    defer gpa.free(tone);
    const cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, decode(gpa, tone, "short_tone.flac", 48000, &cancel));
}

test "wav decode through resampler keeps duration" {
    // 2000 frames, 8 kHz, mono, 16-bit PCM
    var buf: [44 + 4000]u8 = @splat(0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + 4000, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 8000, .little);
    std.mem.writeInt(u32, buf[28..32], 16000, .little);
    std.mem.writeInt(u16, buf[32..34], 2, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], 4000, .little);
    const s = try decode(std.testing.allocator, &buf, "x.wav", 48000, null);
    defer std.testing.allocator.free(s.data);
    try std.testing.expectEqual(@as(usize, 12000), s.frames());
    try std.testing.expectEqual(@as(?i64, 250_000), lengthUs(&buf));
    try std.testing.expectEqual(@as(?i64, null), lengthUs("not audio"));
    var ogg: [28 + 16 + 14]u8 = @splat(0);
    @memcpy(ogg[0..4], "OggS");
    ogg[26] = 1;
    @memcpy(ogg[28..35], "\x01vorbis");
    std.mem.writeInt(u32, ogg[40..44], 44100, .little);
    @memcpy(ogg[44..48], "OggS");
    std.mem.writeInt(u64, ogg[50..58], 88200, .little);
    try std.testing.expectEqual(@as(?i64, 2_000_000), lengthUs(&ogg));
    try std.testing.expectEqual(@as(?i64, null), lengthUs(ogg[0..40]));
    std.mem.writeInt(u32, buf[24..28], 1, .little);
    std.mem.writeInt(u32, buf[28..32], 2, .little);
    try std.testing.expectError(error.UndecodableAudio, decode(std.testing.allocator, &buf, "x.wav", 48000, null));
}

test "a WAV header claiming thousands of channels is refused before allocating" {
    var wav: [44]u8 = @splat(0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 36, .little);
    @memcpy(wav[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 65535, .little);
    std.mem.writeInt(u32, wav[24..28], 48000, .little);
    std.mem.writeInt(u32, wav[28..32], 48000 * 65535, .little);
    std.mem.writeInt(u16, wav[32..34], 65535, .little);
    std.mem.writeInt(u16, wav[34..36], 8, .little);
    @memcpy(wav[36..40], "data");
    try std.testing.expectError(error.UndecodableAudio, decode(std.testing.allocator, &wav, "x.wav", 48000, null));
}

test "decodeSpan seek matches full decode slice for WAV and FLAC" {
    const fs = @import("../platform/fs.zig");
    const gpa = std.testing.allocator;
    const tone = try fs.readAlloc(gpa, std.testing.io, "tests/audio/short_tone.flac", 1 << 20);
    defer gpa.free(tone);
    try std.testing.expectEqual(@as(?i64, 1_000_000), lengthUs(tone));
    const full = try decode(gpa, tone, "short_tone.flac", 48000, null);
    defer gpa.free(full.data);
    const span = try decodeSpan(gpa, tone, "short_tone.flac", 48000, 250_000, 500_000);
    defer gpa.free(span.data);
    try std.testing.expectEqual(@as(usize, 24000), span.frames());
    // Interior samples match full decode (boundary frames differ only by span-edge clamping).
    for (16..span.frames() - 16) |f| {
        const ref = full.data[(12000 + f) * 2];
        try std.testing.expectApproxEqAbs(ref, span.data[f * 2], 1e-5);
    }

    var buf: [44 + 4000]u8 = @splat(0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + 4000, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 8000, .little);
    std.mem.writeInt(u32, buf[28..32], 16000, .little);
    std.mem.writeInt(u16, buf[32..34], 2, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], 4000, .little);
    for (0..2000) |k| std.mem.writeInt(i16, buf[44 + k * 2 ..][0..2], @intCast(@mod(@as(i32, @intCast(k * 97)), 20000) - 10000), .little);
    const wfull = try decode(gpa, &buf, "x.wav", 8000, null);
    defer gpa.free(wfull.data);
    const wspan = try decodeSpan(gpa, &buf, "x.wav", 8000, 100_000, 100_000);
    defer gpa.free(wspan.data);
    try std.testing.expectEqualSlices(f32, wfull.data[800 * 2 .. 1600 * 2], wspan.data);
}
