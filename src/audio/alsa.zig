//! PortAudio's ALSA backend insists on two periods; this goes down to one, as SideALSA PRO does.
const std = @import("std");
const c = @import("c");

pub const max_channels = 8;

pub const Format = enum { f32, s32, s16 };

pub const Out = struct {
    pcm: *c.snd_pcm_t,
    format: Format,
    channels: u32,
    rate: u32,
    /// Frames; the device picks it near the requested size.
    period: u32,
    /// Seconds from a write to when its first frame plays, with the device kept one period short of full.
    lead_s: f64,
    spins: u32 = 0,

    pub fn open(name: []const u8, rate: u32, frames: u32, period_max: u32) ?Out {
        var name_buf: [512]u8 = undefined;
        const name_z = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{name}, 0) catch return null;
        var pcm: ?*c.snd_pcm_t = null;
        // Non-blocking: blocking snd_pcm_writei enters libasound's unguarded poll loop, which spins past RLIMIT_RTTIME on ioplug devices.
        if (c.snd_pcm_open(&pcm, name_z, c.SND_PCM_STREAM_PLAYBACK, c.SND_PCM_NONBLOCK) < 0) return null;
        const out = configure(pcm.?, rate, @min(frames, period_max), period_max) catch |err| {
            std.log.warn("ALSA {s}: {t}", .{ name, err });
            _ = c.snd_pcm_close(pcm);
            return null;
        };
        return out;
    }

    fn configure(pcm: *c.snd_pcm_t, rate: u32, frames: u32, period_max: u32) !Out {
        var hw: ?*c.snd_pcm_hw_params_t = null;
        if (c.snd_pcm_hw_params_malloc(&hw) < 0) return error.OutOfMemory;
        defer c.snd_pcm_hw_params_free(hw);
        try check(c.snd_pcm_hw_params_any(pcm, hw));
        try check(c.snd_pcm_hw_params_set_access(pcm, hw, c.SND_PCM_ACCESS_RW_INTERLEAVED));
        const formats = [_]struct { Format, c.snd_pcm_format_t }{
            .{ .f32, c.SND_PCM_FORMAT_FLOAT_LE },
            .{ .s32, c.SND_PCM_FORMAT_S32_LE },
            .{ .s16, c.SND_PCM_FORMAT_S16_LE },
        };
        const format = for (formats) |f| {
            if (c.snd_pcm_hw_params_set_format(pcm, hw, f[1]) == 0) break f[0];
        } else return error.NoFormat;
        var channels: c_uint = 2;
        try check(c.snd_pcm_hw_params_set_channels_near(pcm, hw, &channels));
        if (channels < 2 or channels > max_channels) return error.NoChannels;
        // Exact: the sounds were decoded at this rate, and a plugin resampler would add its own delay.
        try check(c.snd_pcm_hw_params_set_rate(pcm, hw, rate, 0));
        var period: c.snd_pcm_uframes_t = frames;
        var dir: c_int = 0;
        try check(c.snd_pcm_hw_params_set_period_size_near(pcm, hw, &period, &dir));
        if (period > period_max) return error.PeriodTooLarge;
        var buffer: c.snd_pcm_uframes_t = period;
        try check(c.snd_pcm_hw_params_set_buffer_size_near(pcm, hw, &buffer));
        try check(c.snd_pcm_hw_params(pcm, hw));

        var sw: ?*c.snd_pcm_sw_params_t = null;
        if (c.snd_pcm_sw_params_malloc(&sw) < 0) return error.OutOfMemory;
        defer c.snd_pcm_sw_params_free(sw);
        try check(c.snd_pcm_sw_params_current(pcm, sw));
        // Starts on the first period written: no silence queued ahead of the game's sound.
        try check(c.snd_pcm_sw_params_set_start_threshold(pcm, sw, period));
        try check(c.snd_pcm_sw_params_set_avail_min(pcm, sw, period));
        try check(c.snd_pcm_sw_params(pcm, sw));
        return .{
            .pcm = pcm,
            .format = format,
            .channels = channels,
            .rate = rate,
            .period = @intCast(period),
            .lead_s = @as(f64, @floatFromInt(buffer - period)) / @as(f64, @floatFromInt(rate)),
        };
    }

    pub fn waitRoom(o: *Out) bool {
        return waitRoomWith(RealOps, o.pcm, o.period, o.rate, &o.spins);
    }

    pub fn write(o: *Out, stereo: []const f32, scratch: []u8) void {
        const frame_bytes: usize = o.channels * @as(usize, if (o.format == .s16) 2 else 4);
        const bytes: []const u8 = if (o.channels == 2 and o.format == .f32 and @import("builtin").cpu.arch.endian() == .little)
            std.mem.sliceAsBytes(stereo)
        else
            interleave(scratch, stereo, o.channels, o.format);
        writeWith(RealOps, o.pcm, bytes, frame_bytes, o.period, o.rate, &o.spins);
    }

    pub fn close(o: *Out) void {
        _ = c.snd_pcm_drop(o.pcm);
        _ = c.snd_pcm_close(o.pcm);
    }
};

const PollResult = enum { ready, timeout, spurious, err };
const err_intr: i64 = -@as(i64, @backingInt(std.os.linux.E.INTR));
const err_again: i64 = -@as(i64, @backingInt(std.os.linux.E.AGAIN));
const err_pipe: i64 = -@as(i64, @backingInt(std.os.linux.E.PIPE));
const err_strpipe: i64 = -@as(i64, @backingInt(std.os.linux.E.STRPIPE));

/// Yields the RT thread so the kernel resets RLIMIT_RTTIME whenever ALSA wakes without room or fails.
fn backoffNs(spins: u32, period: u32, rate: u32) u64 {
    const half_period = if (rate > 0) @as(u64, period) * (std.time.ns_per_s / 2) / rate else 1_000_000;
    const base = std.math.clamp(half_period, 250_000, 10_000_000);
    const shift: u6 = @intCast(@min(spins -| 1, 7));
    return @min(base << shift, 100_000_000);
}

fn recoverWith(comptime Ops: type, ctx: anytype, err: i64, period: u32, rate: u32, spins: *u32) bool {
    spins.* +|= 1;
    const rc = Ops.recover(ctx, err);
    if (rc < 0) {
        const floor_ns: u64 = if (rc == err_again) 10_000_000 else 50_000_000;
        Ops.sleepNs(ctx, @max(backoffNs(spins.*, period, rate), floor_ns));
        return false;
    }
    if (spins.* >= 2) Ops.sleepNs(ctx, backoffNs(spins.*, period, rate));
    return true;
}

fn waitRoomWith(comptime Ops: type, ctx: anytype, period: u32, rate: u32, spins: *u32) bool {
    const avail = Ops.avail(ctx);
    if (avail >= period) return true;
    if (avail < 0) {
        _ = recoverWith(Ops, ctx, avail, period, rate, spins);
        return false;
    }
    switch (Ops.poll(ctx, 100)) {
        .timeout => return false,
        .spurious => {
            spins.* +|= 1;
            Ops.sleepNs(ctx, backoffNs(spins.*, period, rate));
            return false;
        },
        .err => {
            const st = Ops.avail(ctx);
            _ = recoverWith(Ops, ctx, if (st < 0) st else err_pipe, period, rate, spins);
            return false;
        },
        .ready => {
            const after = Ops.avail(ctx);
            if (after >= period) {
                spins.* = 0;
                return true;
            }
            if (after < 0) {
                _ = recoverWith(Ops, ctx, after, period, rate, spins);
                return false;
            }
            // Some ioplug devices leave the poll fd ready with avail < period; sleep so we never busy-spin.
            spins.* +|= 1;
            Ops.sleepNs(ctx, backoffNs(spins.*, period, rate));
            return false;
        },
    }
}

fn writeWith(comptime Ops: type, ctx: anytype, bytes: []const u8, frame_bytes: usize, period: u32, rate: u32, spins: *u32) void {
    var off: usize = 0;
    var retries: u32 = 0;
    while (off < period) {
        const n = Ops.writei(ctx, bytes[off * frame_bytes ..], period - off);
        if (n > 0) {
            off += @intCast(n);
            spins.* = 0;
            retries = 0;
            continue;
        }
        if (n == 0 or n == err_again or n == err_intr) {
            spins.* +|= 1;
            Ops.sleepNs(ctx, backoffNs(spins.*, period, rate));
            retries += 1;
            if (retries >= 4) return;
            continue;
        }
        if (!recoverWith(Ops, ctx, n, period, rate, spins)) return;
        retries += 1;
        if (retries >= 2) return;
    }
}

const RealOps = struct {
    fn avail(pcm: *c.snd_pcm_t) i64 {
        return c.snd_pcm_avail_update(pcm);
    }

    fn poll(pcm: *c.snd_pcm_t, timeout_ms: i32) PollResult {
        const n = c.snd_pcm_poll_descriptors_count(pcm);
        if (n <= 0 or n > 16) return .spurious;
        var pfds: [16]c.pollfd = undefined;
        const count = c.snd_pcm_poll_descriptors(pcm, &pfds, @intCast(n));
        if (count <= 0) return .spurious;
        const linux = std.os.linux;
        comptime std.debug.assert(@sizeOf(c.pollfd) == @sizeOf(linux.pollfd));
        const rc = linux.poll(@ptrCast(&pfds), @intCast(count), timeout_ms);
        const e = linux.errno(rc);
        if (e == .INTR) return .spurious;
        if (e != .SUCCESS) return .err;
        if (rc == 0) return .timeout;
        var revents: c_ushort = 0;
        if (c.snd_pcm_poll_descriptors_revents(pcm, &pfds, @intCast(count), &revents) < 0) return .err;
        if (revents & (c.POLLERR | c.POLLNVAL | c.POLLHUP) != 0) return .err;
        if (revents & c.POLLOUT != 0) return .ready;
        return .spurious;
    }

    fn writei(pcm: *c.snd_pcm_t, data: []const u8, frames: usize) i64 {
        return c.snd_pcm_writei(pcm, data.ptr, frames);
    }

    fn recover(pcm: *c.snd_pcm_t, err: i64) i64 {
        if (err == err_intr) return 0;
        if (err == err_pipe) return c.snd_pcm_prepare(pcm);
        if (err == err_strpipe) {
            const r = c.snd_pcm_resume(pcm);
            if (r == err_again) return r;
            return if (r < 0) c.snd_pcm_prepare(pcm) else 0;
        }
        return err;
    }

    fn sleepNs(_: *c.snd_pcm_t, ns: u64) void {
        const linux = std.os.linux;
        const ts: linux.timespec = .{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
        _ = linux.nanosleep(&ts, null);
    }
};

fn check(r: c_int) !void {
    if (r < 0) return error.Refused;
}

fn interleave(dst: []u8, stereo: []const f32, channels: u32, format: Format) []u8 {
    const frames = stereo.len / 2;
    const size: usize = if (format == .s16) 2 else 4;
    const out = dst[0 .. frames * channels * size];
    if (channels == 2 and @import("builtin").cpu.arch.endian() == .little) {
        const V = @Vector(4, f32);
        const lo: V = @splat(-1);
        const hi: V = @splat(1);
        switch (format) {
            .f32 => {
                @memcpy(out, std.mem.sliceAsBytes(stereo));
                return out;
            },
            .s32 => {
                const scale: V = @splat(2147483520.0);
                const sp = stereo.ptr;
                const op = out.ptr;
                var i: usize = 0;
                while (i + 4 <= stereo.len) : (i += 4) {
                    const v: V = sp[i..][0..4].*;
                    const ints: @Vector(4, i32) = @intFromFloat(@min(@max(v, lo), hi) * scale);
                    op[i * 4 ..][0..16].* = @bitCast(ints);
                }
                while (i < stereo.len) : (i += 1) {
                    std.mem.writeInt(i32, op[i * 4 ..][0..4], @intFromFloat(std.math.clamp(sp[i], -1, 1) * 2147483520.0), .little);
                }
                return out;
            },
            .s16 => {
                const scale: V = @splat(32767.0);
                const sp = stereo.ptr;
                const op = out.ptr;
                var i: usize = 0;
                while (i + 4 <= stereo.len) : (i += 4) {
                    const v: V = sp[i..][0..4].*;
                    const ints: @Vector(4, i16) = @intFromFloat(@min(@max(v, lo), hi) * scale);
                    op[i * 2 ..][0..8].* = @bitCast(ints);
                }
                while (i < stereo.len) : (i += 1) {
                    std.mem.writeInt(i16, op[i * 2 ..][0..2], @intFromFloat(std.math.clamp(sp[i], -1, 1) * 32767.0), .little);
                }
                return out;
            },
        }
    }
    @memset(out, 0);
    switch (format) {
        .f32 => for (0..frames) |i| {
            const base = i * channels * 4;
            std.mem.writeInt(u32, out[base..][0..4], @bitCast(stereo[i * 2]), .little);
            std.mem.writeInt(u32, out[base + 4 ..][0..4], @bitCast(stereo[i * 2 + 1]), .little);
        },
        .s32 => for (0..frames) |i| {
            const base = i * channels * 4;
            std.mem.writeInt(i32, out[base..][0..4], @intFromFloat(std.math.clamp(stereo[i * 2], -1, 1) * 2147483520.0), .little);
            std.mem.writeInt(i32, out[base + 4 ..][0..4], @intFromFloat(std.math.clamp(stereo[i * 2 + 1], -1, 1) * 2147483520.0), .little);
        },
        .s16 => for (0..frames) |i| {
            const base = i * channels * 2;
            std.mem.writeInt(i16, out[base..][0..2], @intFromFloat(std.math.clamp(stereo[i * 2], -1, 1) * 32767.0), .little);
            std.mem.writeInt(i16, out[base + 2 ..][0..2], @intFromFloat(std.math.clamp(stereo[i * 2 + 1], -1, 1) * 32767.0), .little);
        },
    }
    return out;
}

pub fn outputNames(a: std.mem.Allocator) []const []const u8 {
    var hints: [*c]?*anyopaque = null;
    if (c.snd_device_name_hint(-1, "pcm", &hints) < 0) return &.{};
    defer _ = c.snd_device_name_free_hint(hints);
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (hints[i]) |h| : (i += 1) {
        const name = c.snd_device_name_get_hint(h, "NAME") orelse continue;
        defer std.c.free(name);
        const io = c.snd_device_name_get_hint(h, "IOID");
        defer if (io != null) std.c.free(io);
        if (io != null and !std.mem.eql(u8, std.mem.span(io), "Output")) continue;
        if (std.mem.eql(u8, std.mem.span(name), "null")) continue;
        names.append(a, a.dupe(u8, std.mem.span(name)) catch return names.items) catch return names.items;
    }
    hardwareNames(a, &names);
    return names.items;
}

/// The hints leave out raw hardware, the lowest-latency path where no sound server holds the card.
fn hardwareNames(a: std.mem.Allocator, names: *std.ArrayList([]const u8)) void {
    var info: ?*c.snd_pcm_info_t = null;
    if (c.snd_pcm_info_malloc(&info) < 0) return;
    defer c.snd_pcm_info_free(info);
    var card: c_int = -1;
    while (c.snd_card_next(&card) == 0 and card >= 0) {
        var ctl_buf: [16]u8 = undefined;
        const ctl_name = std.fmt.bufPrintSentinel(&ctl_buf, "hw:{d}", .{card}, 0) catch continue;
        var ctl: ?*c.snd_ctl_t = null;
        if (c.snd_ctl_open(&ctl, ctl_name, 0) < 0) continue;
        defer _ = c.snd_ctl_close(ctl);
        var dev: c_int = -1;
        while (c.snd_ctl_pcm_next_device(ctl, &dev) == 0 and dev >= 0) {
            c.snd_pcm_info_set_device(info, @intCast(dev));
            c.snd_pcm_info_set_subdevice(info, 0);
            c.snd_pcm_info_set_stream(info, c.SND_PCM_STREAM_PLAYBACK);
            if (c.snd_ctl_pcm_info(ctl, info) < 0) continue;
            const name = std.fmt.allocPrint(a, "hw:{d},{d}", .{ card, dev }) catch return;
            names.append(a, name) catch return;
        }
    }
}

/// PortAudio named hardware "Card: Device (hw:0,0)"; a config saved then still opens the same device.
pub fn fromPortAudioName(name: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, name, ")")) return name;
    const at = std.mem.lastIndexOf(u8, name, "(hw:") orelse return name;
    return name[at + 1 .. name.len - 1];
}

test "interleaving clips integers and silences extra channels" {
    var buf: [64]u8 = undefined;
    const s16 = interleave(&buf, &.{ 1.5, -1.5 }, 4, .s16);
    try std.testing.expectEqual(@as(usize, 8), s16.len);
    try std.testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, s16[0..2], .little));
    try std.testing.expectEqual(@as(i16, -32767), std.mem.readInt(i16, s16[2..4], .little));
    try std.testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, s16[4..6], .little));
    try std.testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, s16[6..8], .little));
    const s32 = interleave(&buf, &.{ 0.5, -2, 0, 1 }, 2, .s32);
    try std.testing.expectEqual(@as(usize, 16), s32.len);
    try std.testing.expect(std.mem.readInt(i32, s32[0..4], .little) > 1 << 29);
    try std.testing.expect(std.mem.readInt(i32, s32[4..8], .little) < -(1 << 30));
    try std.testing.expect(std.mem.readInt(i32, s32[12..16], .little) > 0);
    const f = interleave(&buf, &.{ 1.5, 0.25 }, 2, .f32);
    try std.testing.expectEqual(@as(f32, 1.5), @as(f32, @bitCast(std.mem.readInt(u32, f[0..4], .little))));
}

test "a PortAudio hardware name maps to the ALSA one" {
    try std.testing.expectEqualStrings("hw:0,0", fromPortAudioName("HDA Intel PCH: ALC897 Analog (hw:0,0)"));
    try std.testing.expectEqualStrings("sidealsa_pro_lowlat", fromPortAudioName("sidealsa_pro_lowlat"));
    try std.testing.expectEqualStrings("Odd (name)", fromPortAudioName("Odd (name)"));
}

test "ALSA wait and write back off on spurious wakeups, EAGAIN, xrun, suspend and disconnect" {
    const Fake = struct {
        avail_seq: []const i64 = &.{},
        avail_i: usize = 0,
        poll_res: PollResult = .ready,
        write_seq: []const i64 = &.{},
        write_i: usize = 0,
        recover_rc: i64 = 0,
        recovers: u32 = 0,
        sleeps: u32 = 0,
        slept_ns: u64 = 0,
        written: [64 * 4]u8 = @splat(0),
        written_bytes: usize = 0,

        fn avail(f: *@This()) i64 {
            const v = f.avail_seq[@min(f.avail_i, f.avail_seq.len - 1)];
            f.avail_i += 1;
            return v;
        }
        fn poll(f: *@This(), _: i32) PollResult {
            return f.poll_res;
        }
        fn writei(f: *@This(), data: []const u8, frames: usize) i64 {
            const v = f.write_seq[@min(f.write_i, f.write_seq.len - 1)];
            f.write_i += 1;
            if (v > 0) {
                const n: usize = @min(@as(usize, @intCast(v)), frames);
                @memcpy(f.written[f.written_bytes..][0 .. n * 4], data[0 .. n * 4]);
                f.written_bytes += n * 4;
                return @intCast(n);
            }
            return v;
        }
        fn recover(f: *@This(), _: i64) i64 {
            f.recovers += 1;
            return f.recover_rc;
        }
        fn sleepNs(f: *@This(), ns: u64) void {
            f.sleeps += 1;
            f.slept_ns += ns;
        }
    };

    // Normal ready path: zero sleeps.
    var spins: u32 = 0;
    var ok: Fake = .{ .avail_seq = &.{ 0, 64 }, .poll_res = .ready, .write_seq = &.{64} };
    try std.testing.expect(waitRoomWith(Fake, &ok, 64, 48000, &spins));
    try std.testing.expectEqual(@as(u32, 0), ok.sleeps);
    var src: [64 * 4]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i);
    writeWith(Fake, &ok, &src, 4, 64, 48000, &spins);
    try std.testing.expectEqual(@as(u32, 0), ok.sleeps);
    try std.testing.expectEqualSlices(u8, &src, &ok.written);

    // Spurious poll wakeup & ready-with-zero-avail (ioplug SIGXCPU bug): must sleep instead of spinning.
    spins = 0;
    var spurious: Fake = .{ .avail_seq = &.{ 0, 0 }, .poll_res = .spurious };
    try std.testing.expect(!waitRoomWith(Fake, &spurious, 64, 48000, &spins));
    try std.testing.expectEqual(@as(u32, 1), spurious.sleeps);
    var premature: Fake = .{ .avail_seq = &.{ 0, 0 }, .poll_res = .ready };
    try std.testing.expect(!waitRoomWith(Fake, &premature, 64, 48000, &spins));
    try std.testing.expectEqual(@as(u32, 1), premature.sleeps);
    try std.testing.expect(premature.slept_ns > spurious.slept_ns);

    // Partial write + EAGAIN: sleeps then writes the remaining tail from the right offset.
    spins = 0;
    var partial: Fake = .{ .write_seq = &.{ 20, err_again, 44 } };
    writeWith(Fake, &partial, &src, 4, 64, 48000, &spins);
    try std.testing.expectEqual(@as(u32, 1), partial.sleeps);
    try std.testing.expectEqual(@as(u32, 0), spins);
    try std.testing.expectEqualSlices(u8, &src, &partial.written);

    // Repeated xrun that always claims recovery succeeds: still sleeps once spins >= 2 and stops retrying.
    spins = 0;
    var xrun_loop: Fake = .{ .write_seq = &.{ err_pipe, err_pipe, err_pipe }, .recover_rc = 0 };
    writeWith(Fake, &xrun_loop, &src, 4, 64, 48000, &spins);
    try std.testing.expectEqual(@as(u32, 2), xrun_loop.recovers);
    try std.testing.expect(xrun_loop.sleeps >= 1);

    // Disconnected device (-ENODEV) / suspended (-ESTRPIPE -> -EAGAIN): sleeps long backoff and returns.
    spins = 0;
    var gone: Fake = .{ .write_seq = &.{-19}, .recover_rc = -19 };
    writeWith(Fake, &gone, &src, 4, 64, 48000, &spins);
    try std.testing.expectEqual(@as(u32, 1), gone.sleeps);
    try std.testing.expect(gone.slept_ns >= 50_000_000);

    spins = 0;
    var susp: Fake = .{ .avail_seq = &.{err_strpipe}, .recover_rc = err_again };
    try std.testing.expect(!waitRoomWith(Fake, &susp, 64, 48000, &spins));
    try std.testing.expectEqual(@as(u32, 1), susp.sleeps);
    try std.testing.expect(susp.slept_ns >= 10_000_000);
}
