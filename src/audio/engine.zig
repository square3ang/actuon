//! The writer thread owns all voices and never allocates, locks or does I/O; commands come via a wait-free queue.
const std = @import("std");
const c = @import("c");
const builtin = @import("builtin");
const decode = @import("decode.zig");
const alsa = @import("alsa.zig");

pub const max_voices = 256;
const feed_max = 4096;
const device_key_max = 512;
const song_max = feed_max + feed_max / 256 + 1;
/// Slew at most one frame per this many: 0.4%, about 7 cents.
const slew_period = 256;
const sync_deadband_us = 2_000;
const sync_skip_us = 50_000;
pub const ui_slots = 11;
/// Menu music alternates slots to crossfade; three since a new track can start mid-fade.
pub const menu_slots = 3;
pub const decide_slot = menu_slots;
pub const first_oneshot_slot = decide_slot + 1;

/// Monotonic count of UI frames mixed by the audio thread, used by Preview to retire buffers only after real fades.
pub var ui_frames: std.atomic.Value(u64) = .init(0);

pub fn usToFrames(us: i64, rate: u32) i64 {
    const f = @divFloor(@as(i128, us) * rate, 1_000_000);
    return @intCast(std.math.clamp(f, std.math.minInt(i64), std.math.maxInt(i64)));
}

/// `premixed` sounds already carry their key and BGM volume.
pub const Sched = struct { frame: i64, wav: i32, start: u32 = 0, len: u32 = 0, key: bool = false, premixed: bool = false };

const Voice = struct {
    data: []const f32 = &.{}, // stereo interleaved
    pos: usize = 0,
    delay: u32 = 0, // frames into the next buffer
    gain: f32 = 1,
    wav: i32 = -1,
};

/// Menu layer: keeps playing while the song side is paused, and never touches the song clock.
const UiVoice = struct {
    data: []const f32 = &.{},
    pos: usize = 0,
    loop: bool = false,
    stopping: bool = false,
    gain: f32 = 0,
    target: f32 = 0,
};

const Cmd = union(enum) {
    ui_play: struct { slot: u8, data: []const f32, loop: bool, gain: f32 },
    ui_gain: struct { slot: u8, gain: f32 },
    ui_stop: u8,
    play: struct { wav: i32, start: u32, len: u32 },
    stop_wav: i32,
    stop_all,
    seek: i64,
    set_paused: bool,
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    rate: u32 = 48000,
    stream: ?*c.PaStream = null,
    samples: []const decode.Sample = &.{},
    schedule: []const Sched = &.{},
    sched_pos: usize = 0,
    voices: [max_voices]Voice = @splat(.{}),
    voice_wav: [max_voices]i32 = @splat(-1),
    active_voices: usize = 0,
    ui_voices: [ui_slots]UiVoice = @splat(.{}),
    frame: std.atomic.Value(i64) = .init(0),
    paused: bool = false,
    cmd_buf: [4096]Cmd = undefined,
    cmd_head: std.atomic.Value(u32) = .init(0),
    cmd_tail: std.atomic.Value(u32) = .init(0),
    /// The sim and UI threads both send commands, and the ring takes one producer at a time.
    cmd_lock: std.atomic.Value(bool) = .init(false),
    in_mix: std.atomic.Value(bool) = .init(false),
    paused_ack: std.atomic.Value(bool) = .init(false),
    gain: std.atomic.Value(f32) = .init(1),
    /// Read when a voice starts, so a change is heard from the next sound.
    key_gain: std.atomic.Value(f32) = .init(1),
    bg_gain: std.atomic.Value(f32) = .init(1),
    /// Tick clock (song µs - monotonic µs), fixed once settled; the writer thread is the only writer.
    clock_offset_us: std.atomic.Value(i64) = .init(0),
    clock_valid: std.atomic.Value(bool) = .init(false),
    // Audio sync state, writer thread only.
    settle_frames: i64 = 0,
    audio_err_us: i64 = 0,
    slew: i64 = 0,
    slew_carry: u32 = 0,
    skip_frames: i64 = 0,
    hold_frames: i64 = 0,
    song_buf: [song_max * 2]f32 = undefined,
    /// PortAudio's output latency, read by its callback.
    out_latency_s: f64 = 0,
    feed_thread: ?*c.SDL_Thread = null,
    feed_frames: u32 = 0,
    feed_quit: std.atomic.Value(bool) = .init(false),
    pa_ready: bool = false,
    alsa_out: if (builtin.os.tag == .linux) ?alsa.Out else void = if (builtin.os.tag == .linux) null else {},
    /// Not necessarily what opened. Must outlive the engine.
    device: []const u8 = "",

    pub fn create(gpa: std.mem.Allocator) !*Engine {
        const e = try gpa.create(Engine);
        e.* = .{ .gpa = gpa };
        return e;
    }

    pub fn destroy(e: *Engine) void {
        e.close();
        if (e.pa_ready) _ = c.Pa_Terminate();
        e.gpa.destroy(e);
    }

    fn nameOf(ty: c.PaHostApiTypeId) [:0]const u8 {
        return switch (ty) {
            c.paASIO => "ASIO",
            c.paWASAPI => "WASAPI",
            c.paCoreAudio => "CoreAudio",
            c.paJACK => "JACK",
            c.paALSA => "ALSA",
            else => "other",
        };
    }

    pub fn open(e: *Engine, want_rate: u32, frames: u32, prefer_null: bool, device: []const u8) !void {
        e.rate = want_rate;
        e.device = device;
        if (prefer_null) return e.openNull();
        if (!e.pa_ready) {
            if (c.Pa_Initialize() != c.paNoError) return e.openNull();
            e.pa_ready = true;
        }
        if (builtin.os.tag == .linux) return e.openLinux(frames, device);
        if (device.len > 0) {
            if (namedDevice(device)) |dev| {
                if (e.openOn(c.Pa_GetHostApiInfo(c.Pa_GetDeviceInfo(dev).*.hostApi).*.type, dev, want_rate, frames)) return;
            }
            std.log.warn("audio device \"{s}\" did not open, using the default", .{device});
        }
        const order: []const c.PaHostApiTypeId = switch (builtin.os.tag) {
            .windows => &.{ c.paASIO, c.paWASAPI },
            else => &.{c.paCoreAudio},
        };
        for (order) |ty| if (e.openDefaultOf(ty, frames)) return;
        const dev = c.Pa_GetDefaultOutputDevice();
        if (dev >= 0 and e.tryOpen(c.paInDevelopment, dev, want_rate, frames, false)) return;
        return e.openNull();
    }

    fn openLinux(e: *Engine, frames: u32, device: []const u8) !void {
        if (device.len > 0) {
            if (e.openAlsa(alsa.fromPortAudioName(device), frames)) return;
            std.log.warn("audio device \"{s}\" did not open, using the default", .{device});
        }
        // PortAudio JACK links only physical ports, so on PipeWire a virtual default sink goes silent; ALSA follows it.
        const jack_first = !pipewireRunning();
        if (jack_first and e.openDefaultOf(c.paJACK, frames)) return;
        if (e.openAlsa("default", frames)) return;
        if (!jack_first and e.openDefaultOf(c.paJACK, frames)) return;
        return e.openNull();
    }

    fn openDefaultOf(e: *Engine, ty: c.PaHostApiTypeId, frames: u32) bool {
        const index = c.Pa_HostApiTypeIdToHostApiIndex(ty);
        if (index < 0) return false;
        const info = c.Pa_GetHostApiInfo(index);
        if (info == null or info.*.defaultOutputDevice < 0) return false;
        return e.openOn(ty, info.*.defaultOutputDevice, e.rate, frames);
    }

    fn openAlsa(e: *Engine, name: []const u8, frames: u32) bool {
        const out = alsa.Out.open(name, e.rate, frames, feed_max) orelse return false;
        e.alsa_out = out;
        e.feed_frames = out.period;
        e.feed_quit.store(false, .release);
        e.feed_thread = c.SDL_CreateThread(alsaThread, "audio-write", e);
        if (e.feed_thread == null) {
            e.alsa_out.?.close();
            e.alsa_out = null;
            return false;
        }
        return true;
    }

    /// Mixes each period only once the device has room for it: a block mixed early sits a period in the write.
    fn alsaThread(ud: ?*anyopaque) callconv(.c) c_int {
        const e: *Engine = @ptrCast(@alignCast(ud));
        raiseAudioPriority();
        const out = &e.alsa_out.?;
        var buf: [feed_max * 2]f32 = undefined;
        var scratch: [feed_max * alsa.max_channels * 4]u8 = undefined;
        while (!e.feed_quit.load(.acquire)) {
            if (!out.waitRoom()) continue;
            e.mix(&buf, out.period);
            if (!e.paused) e.updateClock(out.lead_s, out.period);
            out.write(buf[0 .. out.period * 2], &scratch);
        }
        return 0;
    }

    /// Keeps the rate sounds were decoded at. Not during play: the song clock would jump.
    pub fn reopen(e: *Engine, frames: u32, device: []const u8) void {
        if (!e.pa_ready or (std.mem.eql(u8, e.device, device) and @min(frames, feed_max) == e.feed_frames)) return;
        e.close();
        e.open(e.rate, frames, false, device) catch |err| std.log.err("audio reopen failed: {t}", .{err});
    }

    fn openOn(e: *Engine, ty: c.PaHostApiTypeId, dev: c.PaDeviceIndex, rate: u32, frames: u32) bool {
        return e.tryOpen(ty, dev, rate, frames, true) or e.tryOpen(ty, dev, rate, frames, false);
    }

    /// Windows lists one card under each API, so there the API is part of the name.
    fn deviceKey(buf: []u8, os: std.Target.Os.Tag, ty: c.PaHostApiTypeId, name: []const u8) ?[]const u8 {
        if (os == .windows) return std.fmt.bufPrint(buf, "{s}: {s}", .{ nameOf(ty), name }) catch null;
        return if (name.len <= buf.len) name else null;
    }

    fn outputKey(buf: []u8, dev: c.PaDeviceIndex) ?[]const u8 {
        const info = c.Pa_GetDeviceInfo(dev);
        if (info == null or info.*.maxOutputChannels < 2) return null;
        const api = c.Pa_GetHostApiInfo(info.*.hostApi);
        if (api == null) return null;
        const offered: []const c.PaHostApiTypeId = switch (builtin.os.tag) {
            .windows => &.{ c.paASIO, c.paWASAPI },
            else => &.{c.paCoreAudio},
        };
        if (std.mem.indexOfScalar(c.PaHostApiTypeId, offered, api.*.type) == null) return null;
        return deviceKey(buf, builtin.os.tag, api.*.type, std.mem.span(info.*.name));
    }

    fn namedDevice(name: []const u8) ?c.PaDeviceIndex {
        var buf: [device_key_max]u8 = undefined;
        var dev: c.PaDeviceIndex = 0;
        while (dev < c.Pa_GetDeviceCount()) : (dev += 1) {
            if (std.mem.eql(u8, outputKey(&buf, dev) orelse continue, name)) return dev;
        }
        return null;
    }

    pub fn outputDevices(e: *const Engine, a: std.mem.Allocator) []const []const u8 {
        if (!e.pa_ready) return &.{};
        if (builtin.os.tag == .linux) return alsa.outputNames(a);
        var names: std.ArrayList([]const u8) = .empty;
        var buf: [device_key_max]u8 = undefined;
        var dev: c.PaDeviceIndex = 0;
        while (dev < c.Pa_GetDeviceCount()) : (dev += 1) {
            const key = a.dupe(u8, outputKey(&buf, dev) orelse continue) catch return &.{};
            names.append(a, key) catch return &.{};
        }
        return names.items;
    }

    fn pipewireRunning() bool {
        const dir = std.c.getenv("XDG_RUNTIME_DIR") orelse return false;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/pipewire-0", .{std.mem.span(dir)}, 0) catch return false;
        return std.c.access(path, 0) == 0;
    }

    fn tryOpen(e: *Engine, ty: c.PaHostApiTypeId, dev: c.PaDeviceIndex, rate: u32, frames: u32, exclusive: bool) bool {
        const dinfo = c.Pa_GetDeviceInfo(dev);
        if (dinfo == null) return false;
        var out: c.PaStreamParameters = .{
            .device = dev,
            .channelCount = 2,
            .sampleFormat = c.paFloat32,
            .suggestedLatency = dinfo.*.defaultLowOutputLatency,
            .hostApiSpecificStreamInfo = null,
        };
        if (builtin.os.tag == .windows) {
            // PortAudio ASIO sizes the driver buffer from this, so the default ignored Buffer size.
            if (ty == c.paASIO) out.suggestedLatency = @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(rate));
            if (ty == c.paWASAPI and exclusive) {
                var wasapi: c.PaWasapiStreamInfo = std.mem.zeroes(c.PaWasapiStreamInfo);
                wasapi.size = @sizeOf(c.PaWasapiStreamInfo);
                wasapi.hostApiType = c.paWASAPI;
                wasapi.version = 1;
                wasapi.flags = c.paWinWasapiExclusive | c.paWinWasapiThreadPriority;
                wasapi.threadPriority = c.eThreadPriorityProAudio;
                out.hostApiSpecificStreamInfo = &wasapi;
                return e.startStream(&out, rate, frames);
            }
        } else if (exclusive) return false;
        return e.startStream(&out, rate, frames);
    }

    /// Callback, not blocking writes: a 32-64 frame period is under 1.5 ms, too short for a polling thread; ALSA ioplug may never call back, so it uses `alsaThread`.
    fn startStream(e: *Engine, out: *c.PaStreamParameters, rate: u32, frames: u32) bool {
        var stream: ?*c.PaStream = null;
        const err = c.Pa_OpenStream(&stream, null, out, @floatFromInt(rate), @min(frames, feed_max), c.paClipOff | c.paDitherOff, paCallback, e);
        if (err != c.paNoError) return false;
        // Set before the start: the callback reads the latency from its first buffer.
        e.feed_frames = @min(frames, feed_max);
        const info = c.Pa_GetStreamInfo(stream);
        e.out_latency_s = if (info != null) info.*.outputLatency else 0;
        if (c.Pa_StartStream(stream) != c.paNoError) {
            _ = c.Pa_CloseStream(stream);
            e.out_latency_s = 0;
            return false;
        }
        e.stream = stream;
        return true;
    }

    /// Runs on the host API's audio thread, which already outranks the game's own.
    fn paCallback(_: ?*const anyopaque, out: ?*anyopaque, count: c_ulong, _: [*c]const c.PaStreamCallbackTimeInfo, _: c.PaStreamCallbackFlags, ud: ?*anyopaque) callconv(.c) c_int {
        const e: *Engine = @ptrCast(@alignCast(ud));
        const dst: [*]f32 = @ptrCast(@alignCast(out.?));
        var off: usize = 0;
        var left: usize = @intCast(count);
        while (left > 0) {
            const frames: u32 = @intCast(@min(left, feed_max));
            e.mix(dst + off * 2, frames);
            if (!e.paused) e.updateClock(e.out_latency_s, frames);
            off += frames;
            left -= frames;
        }
        return c.paContinue;
    }

    /// Blocks are due each period; SDL's time-critical is only a nice level here, so realtime comes via rtkit.
    fn raiseAudioPriority() void {
        const rr: c_int = @backingInt(std.os.linux.SCHED.Mode.RR);
        if (c.SDL_SetLinuxThreadPriorityAndPolicy(std.os.linux.gettid(), c.SDL_THREAD_PRIORITY_TIME_CRITICAL, rr)) return;
        std.log.warn("audio thread stays non-realtime: {s}", .{std.mem.span(c.SDL_GetError())});
        _ = c.SDL_SetCurrentThreadPriority(c.SDL_THREAD_PRIORITY_TIME_CRITICAL);
    }

    fn openNull(e: *Engine) !void {
        e.feed_quit.store(false, .release);
        e.feed_thread = c.SDL_CreateThread(nullThread, "audio-null", e);
    }

    fn nullThread(ud: ?*anyopaque) callconv(.c) c_int {
        const e: *Engine = @ptrCast(@alignCast(ud));
        var buf: [512 * 2]f32 = undefined;
        var next = c.SDL_GetTicksNS();
        while (!e.feed_quit.load(.acquire)) {
            const now = c.SDL_GetTicksNS();
            if (now < next) {
                c.SDL_DelayNS(next - now);
                continue;
            }
            e.mix(&buf, 512);
            if (!e.paused) e.updateClock(0, 512);
            next += @as(u64, 512) * 1_000_000_000 / e.rate;
        }
        return 0;
    }

    pub fn close(e: *Engine) void {
        // The writer uses the stream, so it stops first.
        if (e.feed_thread) |t| {
            e.feed_quit.store(true, .release);
            c.SDL_WaitThread(t, null);
            e.feed_thread = null;
        }
        if (e.stream) |s| {
            _ = c.Pa_StopStream(s);
            _ = c.Pa_CloseStream(s);
            e.stream = null;
        }
        if (builtin.os.tag == .linux) if (e.alsa_out) |*o| {
            o.close();
            e.alsa_out = null;
        };
    }

    /// Pauses first: it must not race the writer thread.
    pub fn load(e: *Engine, samples: []const decode.Sample, schedule: []const Sched, start_frame: i64) void {
        const active = e.feed_thread != null or e.stream != null;
        if (active) {
            var waited: u32 = 0;
            while (!e.tryPush(.{ .set_paused = true }) and waited < 200) : (waited += 1) c.SDL_Delay(1);
            const settled = while (waited < 200) : (waited += 1) {
                if (e.cmd_tail.load(.acquire) == e.cmd_head.load(.acquire) and e.paused_ack.load(.acquire) and !e.in_mix.load(.acquire)) break true;
                c.SDL_Delay(1);
            } else false;
            // A stalled audio thread would otherwise read freed samples or schedule after load returns.
            if (!settled) e.close();
        } else {
            e.paused = true;
            e.paused_ack.store(true, .release);
        }
        e.samples = samples;
        e.schedule = schedule;
        e.sched_pos = 0;
        e.clearVoices();
        e.frame.store(start_frame, .release);
        e.clock_valid.store(false, .release);
    }

    pub fn start(e: *Engine) void {
        e.push(.{ .set_paused = false });
    }

    pub fn pause(e: *Engine, p: bool) void {
        // The offset ties song time to the wall clock, which kept running: anchor it again.
        if (!p) e.clock_valid.store(false, .release);
        e.push(.{ .set_paused = p });
    }

    fn tryPush(e: *Engine, cmd: Cmd) bool {
        while (e.cmd_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer e.cmd_lock.store(false, .release);
        const h = e.cmd_head.load(.monotonic);
        if (h -% e.cmd_tail.load(.acquire) >= e.cmd_buf.len) return false;
        e.cmd_buf[h % e.cmd_buf.len] = cmd;
        e.cmd_head.store(h +% 1, .release);
        return true;
    }

    fn push(e: *Engine, cmd: Cmd) void {
        _ = e.tryPush(cmd);
    }

    pub fn play(e: *Engine, wav: i32, start_frame: u32, len: u32) void {
        e.push(.{ .play = .{ .wav = wav, .start = start_frame, .len = len } });
    }
    pub fn stopWav(e: *Engine, wav: i32) void {
        e.push(.{ .stop_wav = wav });
    }
    pub fn stopAll(e: *Engine) void {
        e.push(.stop_all);
    }
    pub fn seek(e: *Engine, frame: i64) void {
        e.push(.{ .seek = frame });
    }

    /// `data` must outlive the engine.
    pub fn uiPlay(e: *Engine, slot: u8, data: []const f32, loop: bool, gain: f32) void {
        e.push(.{ .ui_play = .{ .slot = slot, .data = data, .loop = loop, .gain = gain } });
    }
    pub fn uiGain(e: *Engine, slot: u8, gain: f32) void {
        e.push(.{ .ui_gain = .{ .slot = slot, .gain = gain } });
    }
    pub fn uiStop(e: *Engine, slot: u8) void {
        e.push(.{ .ui_stop = slot });
    }

    fn clearVoices(e: *Engine) void {
        for (e.voices[0..e.active_voices]) |*v| v.* = .{};
        @memset(e.voice_wav[0..e.active_voices], -1);
        e.active_voices = 0;
    }

    fn removeVoice(e: *Engine, idx: usize) void {
        e.active_voices -= 1;
        const last = e.active_voices;
        if (idx != last) {
            e.voices[idx] = e.voices[last];
            e.voice_wav[idx] = e.voice_wav[last];
        }
        e.voices[last].data = &.{};
        e.voice_wav[last] = -1;
    }

    fn findVoiceWav(e: *const Engine, wav: i32) ?usize {
        const n = e.active_voices;
        const needle: @Vector(8, i32) = @splat(wav);
        var i: usize = 0;
        while (i + 8 <= n) : (i += 8) {
            const v: @Vector(8, i32) = e.voice_wav[i..][0..8].*;
            const eq = v == needle;
            if (@reduce(.Or, eq)) {
                const bits: u8 = @bitCast(eq);
                return i + @ctz(bits);
            }
        }
        while (i < n) : (i += 1) if (e.voice_wav[i] == wav) return i;
        return null;
    }

    fn mixUi(e: *Engine, out: [*]f32, frames: usize) void {
        const step = 1 / @as(f32, @floatFromInt(e.rate));
        const master = e.gain.load(.monotonic);
        for (&e.ui_voices) |*v| {
            if (v.data.len == 0) continue;
            if (v.gain == v.target and !v.stopping) {
                const g = v.gain * master;
                var i: usize = 0;
                while (i < frames) {
                    if (v.pos >= v.data.len) {
                        if (!v.loop) {
                            v.data = &.{};
                            break;
                        }
                        v.pos = 0;
                    }
                    const avail = (v.data.len - v.pos) / 2;
                    const n = @min(frames - i, avail);
                    if (g != 0) mixAdd(out[i * 2 ..][0 .. n * 2], v.data[v.pos..][0 .. n * 2], g);
                    v.pos += n * 2;
                    i += n;
                }
                continue;
            }
            for (0..frames) |i| {
                if (v.data.len == 0) break;
                if (v.pos >= v.data.len) {
                    if (!v.loop) {
                        v.data = &.{};
                        break;
                    }
                    v.pos = 0;
                }
                v.gain += std.math.clamp(v.target - v.gain, -step, step);
                if (v.stopping and v.gain <= 0) {
                    v.data = &.{};
                    v.stopping = false;
                    break;
                }
                out[i * 2] += v.data[v.pos] * v.gain * master;
                out[i * 2 + 1] += v.data[v.pos + 1] * v.gain * master;
                v.pos += 2;
            }
        }
        _ = ui_frames.fetchAdd(frames, .release);
    }

    fn startVoice(e: *Engine, wav: i32, start_frame: u32, len: u32, delay: u32, gain: f32) void {
        if (wav < 0 or wav >= e.samples.len) return;
        const data = e.samples[@intCast(wav)].data;
        const begin: usize = @min(@as(usize, start_frame) * 2, data.len);
        const end: usize = if (len > 0) @min(begin + @as(usize, len) * 2, data.len) else data.len;
        if (begin >= end) return;
        // Retrigger of the same keysound replaces its voice, as in LR2/beatoraja.
        const idx = if (e.findVoiceWav(wav)) |found| found else if (e.active_voices < max_voices) blk: {
            const slot = e.active_voices;
            e.active_voices += 1;
            break :blk slot;
        } else blk: {
            var oldest: usize = 0;
            var best_pos = e.voices[0].pos;
            for (e.voices[1..max_voices], 1..) |v, k| {
                if (v.pos > best_pos) {
                    best_pos = v.pos;
                    oldest = k;
                }
            }
            break :blk oldest;
        };
        e.voices[idx] = .{ .data = data[begin..end], .wav = wav, .delay = delay, .gain = gain };
        e.voice_wav[idx] = wav;
    }

    fn processCmds(e: *Engine) void {
        var t = e.cmd_tail.load(.monotonic);
        const h = e.cmd_head.load(.acquire);
        while (t != h) : (t +%= 1) {
            switch (e.cmd_buf[t % e.cmd_buf.len]) {
                .play => |p| if (!e.paused) e.startVoice(p.wav, p.start, p.len, 0, e.key_gain.load(.monotonic)),
                .stop_wav => |w| {
                    var i = e.active_voices;
                    while (i > 0) {
                        i -= 1;
                        if (e.voice_wav[i] == w) e.removeVoice(i);
                    }
                },
                .stop_all => e.clearVoices(),
                .seek => |f| {
                    e.clearVoices();
                    e.frame.store(f, .release);
                    var lo: usize = 0;
                    var hi: usize = e.schedule.len;
                    while (lo < hi) {
                        const mid = (lo + hi) / 2;
                        if (e.schedule[mid].frame < f) lo = mid + 1 else hi = mid;
                    }
                    e.sched_pos = lo;
                    e.clock_valid.store(false, .release);
                },
                .set_paused => |p| {
                    e.paused = p;
                    e.paused_ack.store(p, .release);
                },
                .ui_play => |p| e.ui_voices[p.slot] = .{ .data = p.data, .loop = p.loop, .gain = if (p.loop) 0 else p.gain, .target = p.gain },
                .ui_gain => |p| e.ui_voices[p.slot].target = p.gain,
                .ui_stop => |slot| {
                    e.ui_voices[slot].target = 0;
                    e.ui_voices[slot].stopping = true;
                },
            }
        }
        e.cmd_tail.store(t, .release);
    }

    fn mix(e: *Engine, out: [*]f32, frames: usize) void {
        e.in_mix.store(true, .release);
        defer e.in_mix.store(false, .release);
        @memset(out[0 .. frames * 2], 0);
        e.processCmds();
        e.mixUi(out, frames);
        if (e.paused) return;
        while (e.skip_frames > 0) {
            const n: usize = @intCast(@min(e.skip_frames, feed_max));
            e.mixSong(n);
            e.skip_frames -= @intCast(n);
        }
        const hold: usize = @intCast(@min(e.hold_frames, frames));
        e.hold_frames -= @intCast(hold);
        const heard = frames - hold;
        if (heard > 0) {
            // steerAudio keeps slew at 0 while holding, so a short tail never stretches.
            const n: usize = @intCast(std.math.clamp(@as(i64, @intCast(heard)) + e.slew, 0, song_max));
            e.mixSong(n);
            e.addSong(out + hold * 2, heard, n);
        }
        softClip(out[0 .. frames * 2]);
    }

    fn mixSong(e: *Engine, frames: usize) void {
        const f0 = e.frame.load(.monotonic);
        const f1 = f0 + @as(i64, @intCast(frames));
        e.mixSongInto(e.song_buf[0 .. frames * 2], frames, f0, e.key_gain.load(.monotonic), e.bg_gain.load(.monotonic), e.gain.load(.monotonic), true);
        e.frame.store(f1, .release);
    }

    fn mixSongInto(e: *Engine, dst_buf: []f32, frames: usize, f0: i64, key_gain: f32, bg_gain: f32, master: f32, zero_buf: bool) void {
        if (zero_buf) @memset(dst_buf, 0);
        const f1 = f0 + @as(i64, @intCast(frames));
        while (e.sched_pos < e.schedule.len and e.schedule[e.sched_pos].frame < f1) : (e.sched_pos += 1) {
            const s = e.schedule[e.sched_pos];
            const delay: u32 = if (s.frame > f0) @intCast(s.frame - f0) else 0;
            e.startVoice(s.wav, s.start, s.len, delay, if (s.premixed) 1 else if (s.key) key_gain else bg_gain);
        }
        var batch_src: [4][*]const f32 = undefined;
        var batch_gain: [4]f32 = undefined;
        var batch_n: usize = 0;
        const n_samples = frames * 2;
        var i: usize = 0;
        while (i < e.active_voices) {
            const v = &e.voices[i];
            if (v.delay == 0 and v.data.len - v.pos >= n_samples) {
                batch_src[batch_n] = v.data.ptr + v.pos;
                batch_gain[batch_n] = v.gain * master;
                batch_n += 1;
                v.pos += n_samples;
                if (v.pos >= v.data.len) {
                    e.removeVoice(i);
                } else {
                    i += 1;
                }
                if (batch_n == 4) {
                    mixAdd4(dst_buf, batch_src, batch_gain);
                    batch_n = 0;
                }
                continue;
            }
            const skip: usize = @min(v.delay, frames);
            v.delay -= @intCast(skip);
            const avail = (v.data.len - v.pos) / 2;
            const n = @min(frames - skip, avail);
            if (n > 0) {
                mixAdd(dst_buf[skip * 2 ..][0 .. n * 2], v.data[v.pos..][0 .. n * 2], v.gain * master);
                v.pos += n * 2;
            }
            if (v.pos >= v.data.len) {
                e.removeVoice(i);
            } else {
                i += 1;
            }
        }
        for (0..batch_n) |b| mixAdd(dst_buf, batch_src[b][0..n_samples], batch_gain[b]);
    }

    /// Renders `schedule` offline under the live voice rules, for charts too dense to mix in real time.
    pub fn premix(gpa: std.mem.Allocator, rate: u32, samples: []const decode.Sample, schedule: []const Sched, frames: usize, key_gain: f32, bg_gain: f32) ![]f32 {
        const e = try Engine.create(gpa);
        defer e.destroy();
        e.rate = rate;
        e.load(samples, schedule, 0);
        const out = try gpa.alloc(f32, frames * 2);
        @memset(out, 0);
        var done: usize = 0;
        while (done < frames) {
            // A sound retriggered within one call would overwrite its earlier start, so each call stops at the next sound.
            var n: usize = frames - done;
            var k = e.sched_pos;
            while (k < schedule.len and schedule[k].frame <= @as(i64, @intCast(done))) k += 1;
            if (k < schedule.len) n = @min(n, @as(usize, @intCast(schedule[k].frame - @as(i64, @intCast(done)))));
            e.mixSongInto(out[done * 2 ..][0 .. n * 2], n, @intCast(done), key_gain, bg_gain, 1, false);
            done += n;
        }
        return out;
    }

    /// Stretches `n` frames to `frames` with ends aligned, so buffers join without resampler state.
    fn addSong(e: *const Engine, out: [*]f32, frames: usize, n: usize) void {
        if (n == frames or frames < 2 or n < 2) {
            const m = @min(frames, n);
            addSlice(out[0 .. m * 2], e.song_buf[0 .. m * 2]);
            return;
        }
        const step = @as(f64, @floatFromInt(n - 1)) / @as(f64, @floatFromInt(frames - 1));
        for (0..frames) |i| {
            const pos = @as(f64, @floatFromInt(i)) * step;
            const j: usize = @intFromFloat(pos);
            const k = @min(j + 1, n - 1);
            const frac: f32 = @floatCast(pos - @as(f64, @floatFromInt(j)));
            out[i * 2] += std.math.lerp(e.song_buf[j * 2], e.song_buf[k * 2], frac);
            out[i * 2 + 1] += std.math.lerp(e.song_buf[j * 2 + 1], e.song_buf[k * 2 + 1], frac);
        }
    }

    fn updateClock(e: *Engine, dac_delay_s: f64, frames: u32) void {
        const now_us: i64 = @intCast(c.SDL_GetTicksNS() / 1000);
        const f = e.frame.load(.monotonic);
        const song_us: i64 = @intCast(std.math.clamp(@divTrunc(@as(i128, f) * 1_000_000, e.rate), std.math.minInt(i64), std.math.maxInt(i64)));
        const raw = song_us - @as(i64, @intFromFloat(dac_delay_s * 1e6)) - now_us;
        if (!e.clock_valid.load(.monotonic)) {
            e.clock_offset_us.store(raw, .release);
            e.settle_frames = e.rate;
            e.audio_err_us = 0;
            e.slew = 0;
            e.skip_frames = 0;
            e.hold_frames = 0;
            e.clock_valid.store(true, .release);
            return;
        }
        const prev = e.clock_offset_us.load(.monotonic);
        // A fresh stream fills its queue faster than real time, so the first readings run early.
        if (e.settle_frames > 0) {
            e.settle_frames -= frames;
            e.clock_offset_us.store(prev + @divTrunc(raw - prev, 8), .release);
            return;
        }
        e.steerAudio(raw - prev, frames);
    }

    fn steerAudio(e: *Engine, err_us: i64, frames: u32) void {
        // Readings taken mid-hold drift by design, as the song stands still while the clock runs.
        if (e.hold_frames > 0) return;
        e.audio_err_us += @divTrunc(err_us - e.audio_err_us, 32);
        if (@abs(e.audio_err_us) > sync_skip_us) {
            // Sized from the smoothed error, so one glitched reading cannot skip or hold for seconds.
            if (e.audio_err_us < 0) e.skip_frames = e.usToFrame(-e.audio_err_us) else e.hold_frames = e.usToFrame(e.audio_err_us);
            e.audio_err_us = 0;
            e.slew = 0;
            return;
        }
        if (@abs(e.audio_err_us) <= sync_deadband_us) {
            e.slew = 0;
            return;
        }
        e.slew_carry += frames;
        const budget: i64 = e.slew_carry / slew_period;
        e.slew_carry %= slew_period;
        e.slew = std.math.clamp(-e.usToFrame(e.audio_err_us), -budget, budget);
    }

    pub fn toSongUs(e: *const Engine, mono_ns: u64) i64 {
        return @as(i64, @intCast(mono_ns / 1000)) + e.clock_offset_us.load(.acquire);
    }

    pub fn clockReady(e: *const Engine) bool {
        return e.clock_valid.load(.acquire);
    }

    pub fn usToFrame(e: *const Engine, us: i64) i64 {
        return usToFrames(us, e.rate);
    }
};

fn mixAdd(dst: []f32, src: []const f32, gain: f32) void {
    const n = @min(dst.len, src.len);
    const dp = dst.ptr;
    const sp = src.ptr;
    const g: @Vector(4, f32) = @splat(gain);
    var i: usize = 0;
    while (i + 16 <= n) : (i += 16) {
        const d0: @Vector(4, f32) = dp[i..][0..4].*;
        const d1: @Vector(4, f32) = dp[i + 4 ..][0..4].*;
        const d2: @Vector(4, f32) = dp[i + 8 ..][0..4].*;
        const d3: @Vector(4, f32) = dp[i + 12 ..][0..4].*;
        const s0: @Vector(4, f32) = sp[i..][0..4].*;
        const s1: @Vector(4, f32) = sp[i + 4 ..][0..4].*;
        const s2: @Vector(4, f32) = sp[i + 8 ..][0..4].*;
        const s3: @Vector(4, f32) = sp[i + 12 ..][0..4].*;
        dp[i..][0..4].* = d0 + s0 * g;
        dp[i + 4 ..][0..4].* = d1 + s1 * g;
        dp[i + 8 ..][0..4].* = d2 + s2 * g;
        dp[i + 12 ..][0..4].* = d3 + s3 * g;
    }
    while (i + 4 <= n) : (i += 4) {
        const d: @Vector(4, f32) = dp[i..][0..4].*;
        const s: @Vector(4, f32) = sp[i..][0..4].*;
        dp[i..][0..4].* = d + s * g;
    }
    while (i < n) : (i += 1) dp[i] += sp[i] * gain;
}

/// Fuses 4 full-length voices per pass over `dst` to cut L1 destination load/store traffic by 4x.
fn mixAdd4(dst: []f32, srcs: [4][*]const f32, gains: [4]f32) void {
    const n = dst.len;
    const dp = dst.ptr;
    const p0 = srcs[0];
    const p1 = srcs[1];
    const p2 = srcs[2];
    const p3 = srcs[3];
    const g0: @Vector(4, f32) = @splat(gains[0]);
    const g1: @Vector(4, f32) = @splat(gains[1]);
    const g2: @Vector(4, f32) = @splat(gains[2]);
    const g3: @Vector(4, f32) = @splat(gains[3]);
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        var d0: @Vector(4, f32) = dp[i..][0..4].*;
        var d1: @Vector(4, f32) = dp[i + 4 ..][0..4].*;
        d0 += @as(@Vector(4, f32), p0[i..][0..4].*) * g0;
        d1 += @as(@Vector(4, f32), p0[i + 4 ..][0..4].*) * g0;
        d0 += @as(@Vector(4, f32), p1[i..][0..4].*) * g1;
        d1 += @as(@Vector(4, f32), p1[i + 4 ..][0..4].*) * g1;
        d0 += @as(@Vector(4, f32), p2[i..][0..4].*) * g2;
        d1 += @as(@Vector(4, f32), p2[i + 4 ..][0..4].*) * g2;
        d0 += @as(@Vector(4, f32), p3[i..][0..4].*) * g3;
        d1 += @as(@Vector(4, f32), p3[i + 4 ..][0..4].*) * g3;
        dp[i..][0..4].* = d0;
        dp[i + 4 ..][0..4].* = d1;
    }
    while (i + 4 <= n) : (i += 4) {
        var d: @Vector(4, f32) = dp[i..][0..4].*;
        d += @as(@Vector(4, f32), p0[i..][0..4].*) * g0;
        d += @as(@Vector(4, f32), p1[i..][0..4].*) * g1;
        d += @as(@Vector(4, f32), p2[i..][0..4].*) * g2;
        d += @as(@Vector(4, f32), p3[i..][0..4].*) * g3;
        dp[i..][0..4].* = d;
    }
    while (i < n) : (i += 1) {
        dp[i] += p0[i] * gains[0] + p1[i] * gains[1] + p2[i] * gains[2] + p3[i] * gains[3];
    }
}

fn addSlice(dst: []f32, src: []const f32) void {
    const n = @min(dst.len, src.len);
    const dp = dst.ptr;
    const sp = src.ptr;
    var i: usize = 0;
    while (i + 16 <= n) : (i += 16) {
        const d0: @Vector(4, f32) = dp[i..][0..4].*;
        const d1: @Vector(4, f32) = dp[i + 4 ..][0..4].*;
        const d2: @Vector(4, f32) = dp[i + 8 ..][0..4].*;
        const d3: @Vector(4, f32) = dp[i + 12 ..][0..4].*;
        const s0: @Vector(4, f32) = sp[i..][0..4].*;
        const s1: @Vector(4, f32) = sp[i + 4 ..][0..4].*;
        const s2: @Vector(4, f32) = sp[i + 8 ..][0..4].*;
        const s3: @Vector(4, f32) = sp[i + 12 ..][0..4].*;
        dp[i..][0..4].* = d0 + s0;
        dp[i + 4 ..][0..4].* = d1 + s1;
        dp[i + 8 ..][0..4].* = d2 + s2;
        dp[i + 12 ..][0..4].* = d3 + s3;
    }
    while (i + 4 <= n) : (i += 4) {
        const d: @Vector(4, f32) = dp[i..][0..4].*;
        const s: @Vector(4, f32) = sp[i..][0..4].*;
        dp[i..][0..4].* = d + s;
    }
    while (i < n) : (i += 1) dp[i] += sp[i];
}

fn softClip(buf: []f32) void {
    const V = @Vector(4, f32);
    const one: V = @splat(1);
    const lo: V = @splat(-1.5);
    const hi: V = @splat(1.5);
    const k: V = @splat(6.75);
    const n = buf.len;
    const bp = buf.ptr;
    var i: usize = 0;
    while (i + 4 <= n) : (i += 4) {
        const x: V = bp[i..][0..4].*;
        const over = @abs(x) > one;
        if (@reduce(.Or, over)) {
            const cl = @min(@max(x, lo), hi);
            const shaped = cl * (one - cl * cl / k);
            bp[i..][0..4].* = @select(f32, over, shaped, x);
        }
    }
    while (i < n) : (i += 1) {
        const x = bp[i];
        if (x > 1 or x < -1) {
            const cl = std.math.clamp(x, -1.5, 1.5);
            bp[i] = cl * (1 - cl * cl / 6.75);
        }
    }
}

test "a device's name tells one API from another only on Windows" {
    var buf: [device_key_max]u8 = undefined;
    try std.testing.expectEqualStrings("WASAPI: Speakers", Engine.deviceKey(&buf, .windows, c.paWASAPI, "Speakers").?);
    try std.testing.expectEqualStrings("hw:0,0", Engine.deviceKey(&buf, .linux, c.paALSA, "hw:0,0").?);
    try std.testing.expectEqualStrings("Speakers", Engine.deviceKey(&buf, .macos, c.paCoreAudio, "Speakers").?);
    try std.testing.expect(Engine.deviceKey(buf[0..3], .windows, c.paASIO, "long name") == null);
}

test "mixer schedules sample accurately" {
    const gpa = std.testing.allocator;
    const e = try Engine.create(gpa);
    defer e.destroy();
    const data = [_]f32{ 1, 1, 0.5, 0.5 };
    const samples = [_]decode.Sample{.{ .data = @constCast(&data) }};
    const sched = [_]Sched{.{ .frame = 10, .wav = 0 }};
    e.samples = &samples;
    e.schedule = &sched;
    var out: [40]f32 = undefined;
    e.mix(&out, 8);
    for (out[0..16]) |s| try std.testing.expectEqual(@as(f32, 0), s);
    e.mix(&out, 8); // frames 8..15: the note starts 2 frames in
    try std.testing.expectEqual(@as(f32, 0), out[2]);
    try std.testing.expectEqual(@as(f32, 1), out[4]);
    try std.testing.expectEqual(@as(f32, 0.5), out[6]);
    try std.testing.expectEqual(@as(f32, 0), out[8]);
}

test "key sounds and background sounds take their own gain" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    const data = [_]f32{ 1, 1 };
    const samples = [_]decode.Sample{ .{ .data = @constCast(&data) }, .{ .data = @constCast(&data) } };
    const sched = [_]Sched{ .{ .frame = 0, .wav = 0 }, .{ .frame = 1, .wav = 1, .key = true } };
    e.samples = &samples;
    e.schedule = &sched;
    e.key_gain.store(0.5, .monotonic);
    e.bg_gain.store(0.25, .monotonic);
    var out: [4]f32 = undefined;
    e.mix(&out, 2);
    try std.testing.expectEqual(@as(f32, 0.25), out[0]);
    try std.testing.expectEqual(@as(f32, 0.5), out[2]);
}

test "the PortAudio callback mixes each buffer it is asked for and keeps the clock" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    const data = [_]f32{ 1, 1, 0.5, 0.5 };
    const samples = [_]decode.Sample{.{ .data = @constCast(&data) }};
    const sched = [_]Sched{.{ .frame = 1, .wav = 0 }};
    e.samples = &samples;
    e.schedule = &sched;
    var out: [64]f32 = undefined;
    try std.testing.expectEqual(@as(c_int, c.paContinue), Engine.paCallback(null, &out, 32, null, 0, e));
    try std.testing.expectEqual(@as(f32, 1), out[2]);
    try std.testing.expectEqual(@as(i64, 32), e.frame.load(.acquire));
    try std.testing.expect(e.clock_valid.load(.acquire));
}

test "tick clock stays fixed after settling and audio follows it" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    e.clock_valid.store(true, .release);
    e.clock_offset_us.store(123, .release);
    e.updateClock(0, 128);
    try std.testing.expectEqual(@as(i64, 123), e.clock_offset_us.load(.acquire));

    e.audio_err_us = 0;
    e.steerAudio(sync_deadband_us, 128);
    try std.testing.expectEqual(@as(i64, 0), e.slew);

    e.audio_err_us = 10_000;
    e.steerAudio(10_000, 512);
    try std.testing.expectEqual(@as(i64, -2), e.slew);
    e.audio_err_us = -10_000;
    e.steerAudio(-10_000, 512);
    try std.testing.expectEqual(@as(i64, 2), e.slew);
    var out: [1024]f32 = undefined;
    const f0 = e.frame.load(.monotonic);
    e.mix(&out, 512);
    try std.testing.expectEqual(f0 + 514, e.frame.load(.monotonic));

    const data: [96000]f32 = @splat(0.25);
    const samples = [_]decode.Sample{.{ .data = @constCast(&data) }};
    e.samples = &samples;
    e.startVoice(0, 0, 0, 0, 1);
    e.slew = 0;
    e.audio_err_us = -100_000;
    e.steerAudio(-100_000, 128);
    try std.testing.expectEqual(@as(i64, 4800), e.skip_frames);
    const f1 = e.frame.load(.monotonic);
    e.mix(&out, 128);
    try std.testing.expectEqual(f1 + 4928, e.frame.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 4928 * 2), e.voices[0].pos);
}

test "audio far ahead holds the song until the clock catches up" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    const data: [96000]f32 = @splat(0.25);
    const samples = [_]decode.Sample{.{ .data = @constCast(&data) }};
    e.samples = &samples;
    e.startVoice(0, 0, 0, 0, 1);
    e.audio_err_us = 60_000;
    e.steerAudio(60_000, 128);
    try std.testing.expectEqual(@as(i64, 2880), e.hold_frames);
    try std.testing.expectEqual(@as(i64, 0), e.slew);
    e.steerAudio(-100_000, 128);
    try std.testing.expectEqual(@as(i64, 0), e.skip_frames);

    e.hold_frames = 0;
    e.audio_err_us = 49_000;
    e.steerAudio(5_000_000, 128);
    try std.testing.expectEqual(@as(i64, 9778), e.hold_frames);

    e.hold_frames = 240;
    var out: [256]f32 = undefined;
    e.mix(&out, 128);
    try std.testing.expectEqual(@as(i64, 0), e.frame.load(.monotonic));
    try std.testing.expectEqual(@as(f32, 0), out[255]);
    e.mix(&out, 128);
    try std.testing.expectEqual(@as(i64, 16), e.frame.load(.monotonic));
    try std.testing.expectEqual(@as(f32, 0), out[2 * 111]);
    try std.testing.expectEqual(@as(f32, 0.25), out[2 * 112]);
    try std.testing.expectEqual(@as(i64, 0), e.hold_frames);
}

test "slew stretches without clicks at the buffer ends" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    for (0..9) |i| {
        e.song_buf[i * 2] = @floatFromInt(i);
        e.song_buf[i * 2 + 1] = @floatFromInt(i);
    }
    var out: [16]f32 = @splat(0);
    e.addSong(&out, 8, 9);
    try std.testing.expectEqual(@as(f32, 0), out[0]);
    try std.testing.expectEqual(@as(f32, 8), out[14]);
    try std.testing.expect(out[2] > 1 and out[2] < 1.2);
}

test "menu layer plays while paused and leaves the song clock alone" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    const data = [_]f32{ 1, 1, 0.5, 0.5 };
    e.paused = true;
    e.uiPlay(1, &data, false, 1);
    var out: [8]f32 = undefined;
    e.mix(&out, 4);
    try std.testing.expectEqual(@as(f32, 1), out[0]);
    try std.testing.expectEqual(@as(f32, 0.5), out[2]);
    try std.testing.expectEqual(@as(f32, 0), out[4]);
    try std.testing.expectEqual(@as(i64, 0), e.frame.load(.monotonic));
    e.rate = 2;
    e.uiPlay(0, &data, true, 1);
    e.mix(&out, 4);
    try std.testing.expect(out[0] > 0);
    // Turning volume to 0 mutes without killing the loop; raising it again resumes sound.
    e.uiGain(0, 0);
    e.mix(&out, 4);
    try std.testing.expectEqual(@as(usize, data.len), e.ui_voices[0].data.len);
    e.uiGain(0, 1);
    e.mix(&out, 4);
    try std.testing.expect(out[0] > 0);
    e.uiStop(0);
    e.mix(&out, 4);
    try std.testing.expectEqual(@as(usize, 0), e.ui_voices[0].data.len);
    // Starting a loop at 0 volume stays alive until volume rises.
    e.uiPlay(0, &data, true, 0);
    e.mix(&out, 4);
    try std.testing.expectEqual(@as(usize, data.len), e.ui_voices[0].data.len);
    e.uiGain(0, 1);
    e.mix(&out, 4);
    try std.testing.expect(out[0] > 0);
    e.uiStop(0);
    e.mix(&out, 4);
    try std.testing.expectEqual(@as(usize, 0), e.ui_voices[0].data.len);
    e.rate = 4;
    e.uiPlay(0, &data, true, 1);
    e.mix(&out, 4);
    e.uiStop(0);
    e.uiPlay(1, &data, true, 1);
    e.mix(&out, 1);
    try std.testing.expect(e.ui_voices[0].gain > 0 and e.ui_voices[1].gain > 0);
}

test "oversized callbacks chunk safely, single-frame slew does not trap, and huge timestamps saturate" {
    const e = try Engine.create(std.testing.allocator);
    defer e.destroy();
    const out = try std.testing.allocator.alloc(f32, (feed_max + 256) * 2);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(c_int, c.paContinue), Engine.paCallback(null, out.ptr, feed_max + 256, null, 0, e));
    try std.testing.expectEqual(@as(i64, feed_max + 256), e.frame.load(.acquire));

    e.song_buf[0] = 0.5;
    e.song_buf[1] = 0.5;
    var tiny = [_]f32{ 0, 0 };
    e.addSong(&tiny, 1, 0);
    try std.testing.expectEqual(@as(f32, 0), tiny[0]);
    e.addSong(&tiny, 1, 2);
    try std.testing.expectEqual(@as(f32, 0.5), tiny[0]);

    try std.testing.expectEqual(@as(i64, @intCast(@divFloor(@as(i128, std.math.maxInt(i64)) * 48000, 1_000_000))), e.usToFrame(std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(i64, @intCast(@divFloor(@as(i128, std.math.minInt(i64)) * 48000, 1_000_000))), e.usToFrame(std.math.minInt(i64)));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), usToFrames(std.math.maxInt(i64), 2_000_000));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), usToFrames(std.math.minInt(i64), 2_000_000));
}

test "active voice compaction, retrigger, stopWav, softClip, and premix match live mixing" {
    const gpa = std.testing.allocator;
    const d0 = [_]f32{ 0.5, -0.5, 0.25, -0.25, 0.1, -0.1, 0.05, -0.05 };
    const d1 = [_]f32{ 0.3, 0.3, 0.2, 0.2, 0.1, 0.1, 0.05, 0.05 };
    const samples = [_]decode.Sample{ .{ .data = @constCast(&d0) }, .{ .data = @constCast(&d1) } };
    const sched = [_]Sched{
        .{ .frame = 0, .wav = 0 },
        .{ .frame = 1, .wav = 1, .key = true },
        .{ .frame = 2, .wav = 0 },
    };
    const pm = try Engine.premix(gpa, 48000, &samples, &sched, 8, 0.8, 0.6);
    defer gpa.free(pm);
    const e = try Engine.create(gpa);
    defer e.destroy();
    e.samples = &samples;
    e.schedule = &sched;
    e.key_gain.store(0.8, .monotonic);
    e.bg_gain.store(0.6, .monotonic);
    var live: [16]f32 = @splat(0);
    for (0..8) |f| e.mix(live[f * 2 ..].ptr, 1);
    for (pm, live) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-6);

    e.startVoice(0, 0, 0, 0, 1);
    e.startVoice(1, 0, 0, 0, 1);
    try std.testing.expectEqual(@as(usize, 2), e.active_voices);
    e.stopWav(0);
    e.processCmds();
    try std.testing.expectEqual(@as(usize, 1), e.active_voices);
    try std.testing.expectEqual(@as(i32, 1), e.voice_wav[0]);

    var clip_buf = [_]f32{ -2.0, -1.25, -0.5, 0.0, 0.5, 1.25, 2.0 };
    var expected = clip_buf;
    for (&expected) |*s| {
        const x = s.*;
        if (x > 1 or x < -1) {
            const cl = std.math.clamp(x, -1.5, 1.5);
            s.* = cl * (1 - cl * cl / 6.75);
        }
    }
    softClip(&clip_buf);
    try std.testing.expectEqualSlices(f32, &expected, &clip_buf);
}
