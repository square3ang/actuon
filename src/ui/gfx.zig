const std = @import("std");
const i18n = @import("i18n.zig");
const c = @import("c");

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn alpha(col: Color, a: u8) Color {
        return .{ .r = col.r, .g = col.g, .b = col.b, .a = a };
    }
};

pub fn rgb(value: u24) Color {
    return .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
}

pub const white = rgb(0xecf0f8);
pub const dim = rgb(0xa7b4cf);
pub const bg = rgb(0x0a0e18);
pub const well = rgb(0x050810);
pub const rule = rgb(0x263044);
pub const plate = rgb(0x141b2b);
pub const sheet = rgb(0x1a2438);
pub const slab = rgb(0x242f46);
pub const accent = rgb(0x489cff);
pub const ink = rgb(0x04152e);
pub const hover = rgb(0x78b6ff);
pub const sky = rgb(0x88bfff);
pub const cyan = rgb(0xb0d4ff);
pub const steel = rgb(0x697a9b);
pub const danger = rgb(0xff7179);
pub const amber = rgb(0xffc968);

// Unit step from rest, evaluated at elapsed time so a dropped frame cannot change the trajectory.
fn spring(ms: u64, comptime damping: f32, comptime stiffness: f32) f32 {
    const t = @as(f32, @floatFromInt(ms)) * (@sqrt(stiffness) / 1000);
    const envelope = @exp(-damping * t);
    if (damping == 1) return 1 - envelope * (1 + t);
    const freq = @sqrt(1 - damping * damping);
    return 1 - envelope * (@cos(freq * t) + damping / freq * @sin(freq * t));
}

pub fn fast(ms: u64) f32 {
    return if (ms >= 320) 1 else spring(ms, 0.6, 800);
}

pub fn space(ms: u64) f32 {
    return if (ms >= 460) 1 else spring(ms, 0.8, 380);
}

pub fn slowSpace(ms: u64) f32 {
    return if (ms >= 640) 1 else spring(ms, 0.8, 200);
}

pub fn fade(ms: u64) f32 {
    return if (ms >= 190) 1 else spring(ms, 1, 1600);
}

pub fn fastFade(ms: u64) f32 {
    return if (ms >= 125) 1 else spring(ms, 1, 3800);
}

test "only spatial springs overshoot, then settle" {
    try std.testing.expectEqual(@as(f32, 0), fast(0));
    try std.testing.expectEqual(@as(f32, 0), space(0));
    try std.testing.expectApproxEqAbs(@as(f32, 1.094), fast(144), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.015), space(276), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.015), slowSpace(370), 0.001);
    try std.testing.expectEqual(@as(f32, 1), fast(320));
    try std.testing.expectEqual(@as(f32, 1), space(460));
    try std.testing.expectEqual(@as(f32, 1), slowSpace(640));
    try std.testing.expectEqual(@as(f32, 0), fade(0));
    for (0..190) |ms| try std.testing.expect(fade(ms) < fade(ms + 1));
    try std.testing.expectEqual(@as(f32, 1), fade(190));
    for (0..125) |ms| try std.testing.expect(fastFade(ms) < fastFade(ms + 1));
    try std.testing.expectEqual(@as(f32, 1), fastFade(125));
}

// SUITE covers Latin and Hangul; Noto Sans CJK is built in for kana and hanzi.
const font_medium = @embedFile("font_medium");
const font_heavy = @embedFile("font_heavy");
const font_cjk_medium = @embedFile("font_cjk_medium");
const font_cjk_heavy = @embedFile("font_cjk_heavy");
const heavy_from_size = 20;

fn openMemFont(data: []const u8, size: u16) ?*c.TTF_Font {
    const io = c.SDL_IOFromConstMem(data.ptr, data.len);
    const f = c.TTF_OpenFontIO(io, true, @floatFromInt(size)) orelse return null;
    // Hinting bends SUITE's outlines at small sizes.
    c.TTF_SetFontHinting(f, c.TTF_HINTING_NONE);
    return f;
}

const TextKey = struct { hash: u64, size: u16 };
const TextEntry = struct { tex: *Texture, x: f32, y: f32, w: f32, h: f32, frame: u64, in_atlas: bool };
const atlas_w: u32 = 2048;
const atlas_h: u32 = 1024;
const TextAtlas = struct {
    tex: ?*Texture = null,
    pixels: []u8 = &.{},
    pen_x: u32 = 1,
    pen_y: u32 = 1,
    shelf_h: u32 = 0,
    dirty_y0: u32 = atlas_h,
    dirty_y1: u32 = 0,
    used_frame: u64 = 0,
    needs_reset: bool = false,
};

pub fn mix(a: Color, b: Color, t: f32) Color {
    const f = struct {
        fn f(x: u8, y: u8, k: f32) u8 {
            const fx: f32 = @floatFromInt(x);
            const fy: f32 = @floatFromInt(y);
            return @intFromFloat(fx + (fy - fx) * k);
        }
    }.f;
    const k = std.math.clamp(t, 0, 1);
    return .{ .r = f(a.r, b.r, k), .g = f(a.g, b.g, k), .b = f(a.b, b.b, k), .a = f(a.a, b.a, k) };
}

pub const Texture = struct {
    /// Zero until it has pixels; drawn as white until then.
    image: c.sg_image = .{ .id = 0 },
    view: c.sg_view = .{ .id = 0 },
    staging: c.sg_image = .{ .id = 0 },
    w: f32,
    h: f32,
};

/// `tex` keeps the source's size so source rects still fit.
pub const Scaled = struct {
    tex: *Texture,
    images: [up_passes.len]c.sg_image,
    reads: [up_passes.len]c.sg_view,
    targets: [up_passes.len]c.sg_view,
    target: c.sg_view,
};

pub const Vertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    col: [4]u8,
};

fn vert(x: f32, y: f32, col: Color) Vertex {
    return .{ .x = x, .y = y, .u = -1, .v = -1, .col = .{ col.r, col.g, col.b, col.a } };
}

const State = struct {
    add: bool = false,
    nearest: bool = false,
    clip: ?c.SDL_Rect = null,

    fn same(a: State, b: State, textured: bool) bool {
        if (a.add != b.add) return false;
        if (textured and a.nearest != b.nearest) return false;
        const ac = a.clip orelse return b.clip == null;
        const bc = b.clip orelse return false;
        return ac.x == bc.x and ac.y == bc.y and ac.w == bc.w and ac.h == bc.h;
    }
};

const Cmd = struct {
    tex: ?*Texture,
    state: State,
    first: u32,
    count: u32,
};

const Batch = struct {
    verts: std.ArrayList(Vertex) = .empty,
    idx: std.ArrayList(u32) = .empty,
    cmds: std.ArrayList(Cmd) = .empty,

    fn reset(b: *Batch) void {
        b.verts.clearRetainingCapacity();
        b.idx.clearRetainingCapacity();
        b.cmds.clearRetainingCapacity();
    }

    fn deinit(b: *Batch, gpa: std.mem.Allocator) void {
        b.verts.deinit(gpa);
        b.idx.deinit(gpa);
        b.cmds.deinit(gpa);
    }

    fn push(b: *Batch, gpa: std.mem.Allocator, tex: ?*Texture, state: State, v: []const Vertex, idx: []const u32) void {
        b.verts.ensureUnusedCapacity(gpa, v.len) catch return;
        b.idx.ensureUnusedCapacity(gpa, idx.len) catch return;
        b.cmds.ensureUnusedCapacity(gpa, 1) catch return;
        const base: u32 = @intCast(b.verts.items.len);
        const first: u32 = @intCast(b.idx.items.len);
        b.verts.appendSliceAssumeCapacity(v);
        for (idx) |i| b.idx.appendAssumeCapacity(base + i);
        b.finishCmd(tex, state, first, @intCast(idx.len));
    }

    fn pushQuad(b: *Batch, gpa: std.mem.Allocator, tex: ?*Texture, state: State, v: *const [4]Vertex) void {
        b.verts.ensureUnusedCapacity(gpa, 4) catch return;
        b.idx.ensureUnusedCapacity(gpa, 6) catch return;
        b.cmds.ensureUnusedCapacity(gpa, 1) catch return;
        const base: u32 = @intCast(b.verts.items.len);
        const first: u32 = @intCast(b.idx.items.len);
        b.verts.appendSliceAssumeCapacity(v);
        b.idx.appendSliceAssumeCapacity(&.{ base, base + 1, base + 2, base, base + 2, base + 3 });
        b.finishCmd(tex, state, first, 6);
    }

    fn finishCmd(b: *Batch, tex: ?*Texture, state: State, first: u32, count: u32) void {
        if (b.cmds.items.len > 0) {
            const last = &b.cmds.items[b.cmds.items.len - 1];
            const fits_tex = tex == null or last.tex == null or last.tex == tex;
            // A shape ignores the sampler, so it never decides one: the first texture after it does.
            const textured = tex != null and last.tex != null;
            if (fits_tex and last.state.same(state, textured)) {
                if (last.tex == null and tex != null) {
                    last.tex = tex;
                    last.state.nearest = state.nearest;
                }
                last.count += count;
                return;
            }
        }
        b.cmds.appendAssumeCapacity(.{ .tex = tex, .state = state, .first = first, .count = count });
    }
};

pub const SpriteOptions = struct {
    col: Color = .{ .r = 255, .g = 255, .b = 255 },
    add: bool = false,
    nearest: bool = false,
    /// Degrees clockwise about `pivot`, which is relative to the destination's corner.
    angle: f32 = 0,
    pivot: [2]f32 = .{ 0, 0 },
    flip_x: bool = false,
    flip_y: bool = false,
};

fn spriteVerts(tw: f32, th: f32, src: c.SDL_FRect, dst: c.SDL_FRect, o: SpriteOptions) [4]Vertex {
    var left = src.x / tw;
    var right = (src.x + src.w) / tw;
    var top = src.y / th;
    var bottom = (src.y + src.h) / th;
    if (o.flip_x) std.mem.swap(f32, &left, &right);
    if (o.flip_y) std.mem.swap(f32, &top, &bottom);
    const col = [4]u8{ o.col.r, o.col.g, o.col.b, o.col.a };
    if (o.angle == 0) {
        return .{
            .{ .x = dst.x, .y = dst.y, .u = left, .v = top, .col = col },
            .{ .x = dst.x + dst.w, .y = dst.y, .u = right, .v = top, .col = col },
            .{ .x = dst.x + dst.w, .y = dst.y + dst.h, .u = right, .v = bottom, .col = col },
            .{ .x = dst.x, .y = dst.y + dst.h, .u = left, .v = bottom, .col = col },
        };
    }
    const rad = std.math.degreesToRadians(o.angle);
    const cs = @cos(rad);
    const sn = @sin(rad);
    var out: [4]Vertex = undefined;
    const corners = [4][4]f32{ .{ 0, 0, left, top }, .{ dst.w, 0, right, top }, .{ dst.w, dst.h, right, bottom }, .{ 0, dst.h, left, bottom } };
    for (corners, &out) |q, *v| {
        const px = q[0] - o.pivot[0];
        const py = q[1] - o.pivot[1];
        v.* = .{
            .x = dst.x + o.pivot[0] + px * cs - py * sn,
            .y = dst.y + o.pivot[1] + px * sn + py * cs,
            .u = q[2],
            .v = q[3],
            .col = col,
        };
    }
    return out;
}

const os = @import("builtin").os.tag;
// Built from the WGSL in shaders/ by build.zig.
const vert_src = if (os == .windows) @embedFile("sprite.vert") else if (os == .macos) @embedFile("sprite.vert") else {};
const frag_src = if (os == .windows) @embedFile("sprite.frag") else if (os == .macos) @embedFile("sprite.frag") else {};
// Vulkan reads SPIR-V as 32-bit words.
const vert_spv align(4) = if (os == .linux) @embedFile("sprite.vert").* else {};
const frag_spv align(4) = if (os == .linux) @embedFile("sprite.frag").* else {};
const shader_entry: [*c]const u8 = if (os == .macos) "main0" else "main";

/// FSRCNNX's layers: each lists the earlier images it reads (-1 is the movie); only the last doubles the size.
const up_passes = [_][]const i8{
    &.{-1},
    &.{-1},
    &.{ 0, 1 },
    &.{ 0, 1 },
    &.{ 2, 3 },
    &.{ 2, 3 },
    &.{ 4, 5 },
    &.{ 4, 5 },
    &.{ 6, 7 },
    &.{ 6, 7 },
    &.{ 8, 9, 0 },
    &.{ 8, 9, 1 },
    &.{ 10, 11 },
    &.{12},
};

fn SpirV(comptime name: []const u8) type {
    return struct {
        const bytes align(4) = @embedFile(name).*;
    };
}

fn shaderFunc(comptime name: []const u8, comptime target: [*:0]const u8) c.sg_shader_function {
    var f = std.mem.zeroes(c.sg_shader_function);
    f.entry = shader_entry;
    f.d3d11_target = target;
    switch (os) {
        .windows, .macos => f.source = @embedFile(name),
        else => f.bytecode = .{ .ptr = &SpirV(name).bytes, .size = SpirV(name).bytes.len },
    }
    return f;
}

pub const Gfx = struct {
    gpa: std.mem.Allocator,
    win: *c.SDL_Window,
    upscale_on: bool = false,
    upscale_tried: bool = false,
    /// Zero ids when the GPU can't run it.
    up_pipes: [up_passes.len]c.sg_pipeline = @splat(.{ .id = 0 }),
    up_merge: c.sg_pipeline = .{ .id = 0 },
    vsync_wanted: ?i32 = null,
    reflex_wanted: ?i32 = null,
    pipelines: [2]c.sg_pipeline = undefined, // blend, add
    samplers: [2]c.sg_sampler = undefined, // linear, nearest
    white: *Texture = undefined,
    batch: Batch = .{},
    state: State = .{},
    /// Textures released once the frame that may draw them is sent. Room for every live texture is kept, so freeing never fails.
    dead: std.ArrayList(*Texture) = .empty,
    dead_scaled: std.ArrayList(Scaled) = .empty,
    live_textures: usize = 0,
    /// Widest side the device takes.
    max_texture: c_int,
    vbuf: c.sg_buffer = .{ .id = 0 },
    ibuf: c.sg_buffer = .{ .id = 0 },
    vbuf_size: usize = 0,
    ibuf_size: usize = 0,
    fonts: [font_sizes.len]?*c.TTF_Font = @splat(null),
    cjk_fonts: [font_sizes.len]?*c.TTF_Font = @splat(null),
    text_font: ?[:0]const u8 = null,
    /// Null remembers a file that would not open.
    file_fonts: std.AutoHashMapUnmanaged(u64, ?*c.TTF_Font) = .empty,
    text_cache: std.AutoHashMapUnmanaged(TextKey, TextEntry) = .empty,
    size_cache: std.AutoHashMapUnmanaged(TextKey, Size) = .empty,
    text_atlas: TextAtlas = .{},
    shot: ?*Shot = null,
    frame: u64 = 0,
    w: f32 = 1280,
    h: f32 = 720,

    /// In render pixels.
    mx: f32 = -1,
    my: f32 = -1,
    offset_x: f32 = 0,
    offset_y: f32 = 0,
    down: bool = false,
    clicked: bool = false,
    hits_blocked: bool = false,
    right_clicked: bool = false,
    wheel: f32 = 0,

    const font_sizes = [_]u16{ 12, 13, 14, 15, 16, 17, 18, 20, 22, 24, 28, 32, 36, 40, 48, 56, 64, 72, 96, 144 };

    pub fn init(gpa: std.mem.Allocator, win: *c.SDL_Window) !Gfx {
        if (!c.TTF_Init()) return error.Ttf;
        if (!c.rb_setup(win)) {
            std.log.err("no graphics device: {s}", .{c.SDL_GetError()});
            return error.GpuDevice;
        }
        var g: Gfx = .{ .gpa = gpa, .win = win, .max_texture = c.sg_query_limits().max_image_size_2d };
        const sh = c.sg_make_shader(&shaderDesc());
        g.pipelines = .{ pipeline(sh, false), pipeline(sh, true) };
        for ([_]c_uint{ c.SG_FILTER_LINEAR, c.SG_FILTER_NEAREST }, &g.samplers) |filter, *out| {
            var d = std.mem.zeroes(c.sg_sampler_desc);
            d.min_filter = filter;
            d.mag_filter = filter;
            d.wrap_u = c.SG_WRAP_CLAMP_TO_EDGE;
            d.wrap_v = c.SG_WRAP_CLAMP_TO_EDGE;
            out.* = c.sg_make_sampler(&d);
        }
        const pixel = [4]u8{ 255, 255, 255, 255 };
        g.white = g.textureFromPixels(&pixel, 1, 1, 4) orelse return error.GpuTexture;
        for (font_sizes, 0..) |sz, i| {
            const heavy = sz >= heavy_from_size;
            g.fonts[i] = openMemFont(if (heavy) font_heavy else font_medium, sz);
            g.cjk_fonts[i] = openMemFont(if (heavy) font_cjk_heavy else font_cjk_medium, sz);
        }
        return g;
    }

    fn shaderDesc() c.sg_shader_desc {
        var d = std.mem.zeroes(c.sg_shader_desc);
        if (os == .linux) {
            d.vertex_func.bytecode = .{ .ptr = &vert_spv, .size = vert_spv.len };
            d.fragment_func.bytecode = .{ .ptr = &frag_spv, .size = frag_spv.len };
        } else {
            d.vertex_func.source = vert_src;
            d.fragment_func.source = frag_src;
        }
        d.vertex_func.entry = shader_entry;
        d.fragment_func.entry = shader_entry;
        for (0..3) |i| {
            d.attrs[i].base_type = c.SG_SHADERATTRBASETYPE_FLOAT;
            d.attrs[i].hlsl_sem_name = "TEXCOORD";
            d.attrs[i].hlsl_sem_index = @intCast(i);
        }
        d.uniform_blocks[0].stage = c.SG_SHADERSTAGE_VERTEX;
        d.uniform_blocks[0].size = @sizeOf([4]f32);
        d.views[0].texture.stage = c.SG_SHADERSTAGE_FRAGMENT;
        d.views[0].texture.image_type = c.SG_IMAGETYPE_2D;
        d.views[0].texture.sample_type = c.SG_IMAGESAMPLETYPE_FLOAT;
        d.samplers[0].stage = c.SG_SHADERSTAGE_FRAGMENT;
        d.samplers[0].sampler_type = c.SG_SAMPLERTYPE_FILTERING;
        d.texture_sampler_pairs[0].stage = c.SG_SHADERSTAGE_FRAGMENT;
        // spirv-cross keeps the WGSL's binding as the register number.
        d.samplers[0].spirv_set1_binding_n = 1;
        d.samplers[0].hlsl_register_s_n = 1;
        d.samplers[0].msl_sampler_n = 1;
        return d;
    }

    /// Every texture is paired with sampler slot 0: sokol refuses an unpaired one, even one only read with textureLoad.
    fn fragmentTextures(s: *c.sg_shader_desc, count: usize, sampler_binding: u8) void {
        for (0..count) |b| {
            s.views[b].texture.stage = c.SG_SHADERSTAGE_FRAGMENT;
            s.views[b].texture.image_type = c.SG_IMAGETYPE_2D;
            s.views[b].texture.sample_type = c.SG_IMAGESAMPLETYPE_FLOAT;
            s.views[b].texture.spirv_set1_binding_n = @intCast(b);
            s.views[b].texture.hlsl_register_t_n = @intCast(b);
            s.views[b].texture.msl_texture_n = @intCast(b);
            s.texture_sampler_pairs[b].stage = c.SG_SHADERSTAGE_FRAGMENT;
            s.texture_sampler_pairs[b].view_slot = @intCast(b);
            s.texture_sampler_pairs[b].sampler_slot = 0;
        }
        s.samplers[0].stage = c.SG_SHADERSTAGE_FRAGMENT;
        s.samplers[0].sampler_type = c.SG_SAMPLERTYPE_FILTERING;
        s.samplers[0].spirv_set1_binding_n = sampler_binding;
        s.samplers[0].hlsl_register_s_n = sampler_binding;
        s.samplers[0].msl_sampler_n = sampler_binding;
    }

    fn upPipeline(comptime i: usize) c.sg_pipeline {
        const name = if (i == up_passes.len - 1) "fsrcnnx_unpack.frag" else std.fmt.comptimePrint("fsrcnnx_{d}.frag", .{i});
        var s = std.mem.zeroes(c.sg_shader_desc);
        s.vertex_func = shaderFunc("upscale.vert", "vs_5_0");
        s.fragment_func = shaderFunc(name, "ps_5_0");
        // The passes use no sampler; the declared one sits past the textures, where it collides with nothing.
        fragmentTextures(&s, up_passes[i].len, up_passes[i].len);
        var d = std.mem.zeroes(c.sg_pipeline_desc);
        d.shader = c.sg_make_shader(&s);
        d.colors[0].pixel_format = c.SG_PIXELFORMAT_RGBA16F;
        d.depth.pixel_format = c.SG_PIXELFORMAT_NONE;
        d.sample_count = 1;
        return c.sg_make_pipeline(&d);
    }

    fn mergePipeline() c.sg_pipeline {
        var s = std.mem.zeroes(c.sg_shader_desc);
        s.vertex_func = shaderFunc("upscale.vert", "vs_5_0");
        s.fragment_func = shaderFunc("upscale.frag", "ps_5_0");
        fragmentTextures(&s, 2, 2);
        var d = std.mem.zeroes(c.sg_pipeline_desc);
        d.shader = c.sg_make_shader(&s);
        d.colors[0].pixel_format = c.SG_PIXELFORMAT_RGBA8;
        d.depth.pixel_format = c.SG_PIXELFORMAT_NONE;
        d.sample_count = 1;
        return c.sg_make_pipeline(&d);
    }

    /// Builds the model's shaders, slow on Windows, so call it while loading rather than mid-song.
    pub fn prepareUpscaler(g: *Gfx) void {
        if (g.upscale_tried) return;
        g.upscale_tried = true;
        inline for (0..up_passes.len) |i| {
            const pipe = upPipeline(i);
            if (c.sg_query_pipeline_state(pipe) != c.SG_RESOURCESTATE_VALID) return;
            g.up_pipes[i] = pipe;
        }
        const merge = mergePipeline();
        if (c.sg_query_pipeline_state(merge) == c.SG_RESOURCESTATE_VALID) g.up_merge = merge;
    }

    fn pipeline(sh: c.sg_shader, add: bool) c.sg_pipeline {
        var d = std.mem.zeroes(c.sg_pipeline_desc);
        d.shader = sh;
        d.layout.buffers[0].stride = @sizeOf(Vertex);
        d.layout.attrs[0].format = c.SG_VERTEXFORMAT_FLOAT2;
        d.layout.attrs[0].offset = @offsetOf(Vertex, "x");
        d.layout.attrs[1].format = c.SG_VERTEXFORMAT_FLOAT2;
        d.layout.attrs[1].offset = @offsetOf(Vertex, "u");
        d.layout.attrs[2].format = c.SG_VERTEXFORMAT_UBYTE4N;
        d.layout.attrs[2].offset = @offsetOf(Vertex, "col");
        d.index_type = c.SG_INDEXTYPE_UINT32;
        d.colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = c.SG_BLENDFACTOR_SRC_ALPHA,
            .dst_factor_rgb = if (add) c.SG_BLENDFACTOR_ONE else c.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .op_rgb = c.SG_BLENDOP_ADD,
            .src_factor_alpha = if (add) c.SG_BLENDFACTOR_ZERO else c.SG_BLENDFACTOR_ONE,
            .dst_factor_alpha = if (add) c.SG_BLENDFACTOR_ONE else c.SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .op_alpha = c.SG_BLENDOP_ADD,
        };
        return c.sg_make_pipeline(&d);
    }

    pub fn deinit(g: *Gfx) void {
        var it = g.text_cache.valueIterator();
        while (it.next()) |e| if (!e.in_atlas) g.destroyTexture(e.tex);
        g.text_cache.deinit(g.gpa);
        g.size_cache.deinit(g.gpa);
        if (g.text_atlas.tex) |t| g.destroyTexture(t);
        if (g.text_atlas.pixels.len > 0) g.gpa.free(g.text_atlas.pixels);
        g.closeFileFonts();
        g.file_fonts.deinit(g.gpa);
        _ = g.shotResult(true);
        for (g.fonts) |f| if (f != null) c.TTF_CloseFont(f);
        for (g.cjk_fonts) |f| if (f != null) c.TTF_CloseFont(f);
        c.TTF_Quit();
        g.destroyTexture(g.white);
        g.reapTextures();
        g.dead.deinit(g.gpa);
        g.dead_scaled.deinit(g.gpa);
        g.batch.deinit(g.gpa);
        c.rb_shutdown();
    }

    /// 0 off, 1 on, anything else adaptive.
    pub fn setVsync(g: *Gfx, mode: i32) void {
        g.vsync_wanted = mode;
    }

    /// 0 off, 1 on, 2 on with Boost.
    pub fn setReflex(g: *Gfx, mode: i32) void {
        g.reflex_wanted = mode;
    }

    /// Call before anything the frame samples, so input and the song clock are read at a steady phase of the refresh.
    pub fn waitFrame(g: *Gfx) void {
        if (g.vsync_wanted) |mode| c.rb_set_vsync(mode);
        g.vsync_wanted = null;
        if (g.reflex_wanted) |mode| c.rb_set_reflex(mode);
        g.reflex_wanted = null;
        c.rb_wait_frame();
    }

    pub fn beginFrame(g: *Gfx) void {
        g.frame += 1;
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(g.win, &w, &h);
        g.w = @floatFromInt(@max(w, 1));
        g.h = @floatFromInt(@max(h, 1));
        g.batch.reset();
        g.state = .{};
        if (g.text_atlas.needs_reset) g.resetTextAtlas();
        if (g.text_cache.count() > 2048) g.evict();
        if (g.size_cache.count() > 4096) g.size_cache.clearRetainingCapacity();
    }

    pub fn pixelDensity(g: *const Gfx) f32 {
        return c.SDL_GetWindowPixelDensity(g.win);
    }

    fn resetTextAtlas(g: *Gfx) void {
        g.text_atlas.needs_reset = false;
        g.text_atlas.pen_x = 1;
        g.text_atlas.pen_y = 1;
        g.text_atlas.shelf_h = 0;
        g.text_atlas.dirty_y0 = atlas_h;
        g.text_atlas.dirty_y1 = 0;
        var drop: std.ArrayList(TextKey) = .empty;
        defer drop.deinit(g.gpa);
        var it = g.text_cache.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.in_atlas) drop.append(g.gpa, e.key_ptr.*) catch break;
        }
        for (drop.items) |k| _ = g.text_cache.remove(k);
    }

    fn evict(g: *Gfx) void {
        var it = g.text_cache.iterator();
        var drop: std.ArrayList(TextKey) = .empty;
        defer drop.deinit(g.gpa);
        while (it.next()) |e| {
            if (!e.value_ptr.in_atlas and e.value_ptr.frame + 120 < g.frame) drop.append(g.gpa, e.key_ptr.*) catch return;
        }
        for (drop.items) |k| {
            g.destroyTexture(g.text_cache.get(k).?.tex);
            _ = g.text_cache.remove(k);
        }
    }

    fn push(g: *Gfx, v: []const Vertex, idx: []const u32) void {
        g.batch.push(g.gpa, null, g.state, v, idx);
    }

    pub fn sprite(g: *Gfx, t: *Texture, src: ?c.SDL_FRect, dst: c.SDL_FRect, o: SpriteOptions) void {
        const v = spriteVerts(t.w, t.h, src orelse .{ .x = 0, .y = 0, .w = t.w, .h = t.h }, dst, o);
        var state = g.state;
        state.add = o.add;
        state.nearest = o.nearest;
        g.batch.pushQuad(g.gpa, t, state, &v);
    }

    pub fn createTexture(g: *Gfx, w: c_int, h: c_int) ?*Texture {
        if (w <= 0 or h <= 0) return null;
        g.dead.ensureTotalCapacity(g.gpa, g.live_textures + 1) catch return null;
        const t = g.gpa.create(Texture) catch return null;
        g.live_textures += 1;
        t.* = .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
        return t;
    }

    /// RGBA, `pitch` bytes a row. Waits for the GPU to go idle under Vulkan, so per-frame pixels belong in `streamTexture`.
    pub fn updateTexture(g: *Gfx, t: *Texture, px: [*]const u8, pitch: usize) void {
        const w: usize = @intFromFloat(t.w);
        const h: usize = @intFromFloat(t.h);
        const tight = w * 4;
        var packed_px: []u8 = &.{};
        defer if (packed_px.len > 0) g.gpa.free(packed_px);
        if (pitch != tight) {
            packed_px = g.gpa.alloc(u8, tight * h) catch return;
            for (0..h) |row| @memcpy(packed_px[row * tight ..][0..tight], px[row * pitch ..][0..tight]);
        }
        var d = std.mem.zeroes(c.sg_image_desc);
        d.width = @intCast(w);
        d.height = @intCast(h);
        d.pixel_format = c.SG_PIXELFORMAT_RGBA8;
        d.data = .{ .ptr = if (pitch != tight) packed_px.ptr else px, .size = tight * h };
        const image = c.sg_make_image(&d);
        var v = std.mem.zeroes(c.sg_view_desc);
        v.texture.image = image;
        const view = c.sg_make_view(&v);
        if (c.sg_query_view_state(view) != c.SG_RESOURCESTATE_VALID) {
            c.sg_destroy_view(view);
            c.sg_destroy_image(image);
            return;
        }
        releaseGpu(t);
        t.image = image;
        t.view = view;
    }

    /// RGBA, tightly packed; at most once a frame, outside a pass, and never mixed with `updateTexture` on one texture.
    pub fn streamTexture(g: *Gfx, t: *Texture, px: [*]const u8) void {
        const w: c_int = @intFromFloat(t.w);
        const h: c_int = @intFromFloat(t.h);
        const size: usize = @intCast(w * h * 4);
        // Sokol's per-frame upload space is 16 MB, shared with the vertices.
        if (size > 12 * 1024 * 1024) return g.updateTexture(t, px, @intCast(w * 4));
        if (t.image.id == 0) {
            var d = std.mem.zeroes(c.sg_image_desc);
            d.width = w;
            d.height = h;
            d.pixel_format = c.SG_PIXELFORMAT_RGBA8;
            d.usage.copy_dst = true;
            const image = c.sg_make_image(&d);
            d.usage.copy_dst = false;
            d.usage.write_transient = true;
            d.usage.copy_src = true;
            const staging = c.sg_make_image(&d);
            var v = std.mem.zeroes(c.sg_view_desc);
            v.texture.image = image;
            const view = c.sg_make_view(&v);
            if (c.sg_query_view_state(view) != c.SG_RESOURCESTATE_VALID or c.sg_query_image_state(staging) != c.SG_RESOURCESTATE_VALID) {
                c.sg_destroy_view(view);
                c.sg_destroy_image(image);
                c.sg_destroy_image(staging);
                return;
            }
            t.image = image;
            t.view = view;
            t.staging = staging;
        }
        var write = std.mem.zeroes(c.sg_write_image_desc);
        write.src.data = .{ .ptr = px, .size = size };
        write.src.bytes_per_row = w * 4;
        write.src.bytes_per_slice = @intCast(size);
        write.dst.image = t.staging;
        write.size = .{ .width = w, .height = h, .num_slices = 1 };
        c.sg_write_image_transient(&write);
        var copy = std.mem.zeroes(c.sg_copy_image_to_image_desc);
        copy.src.image = t.staging;
        copy.dst.image = t.image;
        copy.size = write.size;
        c.sg_copy_image_to_image(&copy);
    }

    pub fn upscaled(g: *Gfx, src: *Texture, out: *?Scaled, stale: *bool, from: c.SDL_FRect, to: c.SDL_FRect) *Texture {
        if (!g.upscale_on or g.up_merge.id == 0 or src.view.id == 0 or from.w <= 0 or from.h <= 0) return src;
        var pw: c_int = 0;
        var ph: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(g.win, &pw, &ph);
        // Below this the model's doubled frame would mostly be thrown away again.
        const min_enlargement = 1.3;
        if (to.w / from.w * @as(f32, @floatFromInt(pw)) / g.w < min_enlargement or to.h / from.h * @as(f32, @floatFromInt(ph)) / g.h < min_enlargement) return src;
        if (out.* == null) {
            out.* = g.makeScaled(src) orelse return src;
            stale.* = true;
        }
        const s = &out.*.?;
        if (stale.*) {
            stale.* = false;
            g.runUpscaler(src, s);
        }
        return s.tex;
    }

    fn runUpscaler(g: *Gfx, src: *Texture, s: *Scaled) void {
        for (up_passes, 0..) |inputs, i| {
            var pass = std.mem.zeroes(c.sg_pass);
            pass.action.colors[0].load_action = c.SG_LOADACTION_DONTCARE;
            pass.attachments.colors[0] = s.targets[i];
            c.sg_begin_pass(&pass);
            c.sg_apply_pipeline(g.up_pipes[i]);
            var bind = std.mem.zeroes(c.sg_bindings);
            for (inputs, 0..) |input, b| bind.views[b] = if (input < 0) src.view else s.reads[@intCast(input)];
            bind.samplers[0] = g.samplers[0];
            c.sg_apply_bindings(&bind);
            c.sg_draw(0, 3, 1);
            c.sg_end_pass();
        }
        var pass = std.mem.zeroes(c.sg_pass);
        pass.action.colors[0].load_action = c.SG_LOADACTION_DONTCARE;
        pass.attachments.colors[0] = s.target;
        c.sg_begin_pass(&pass);
        c.sg_apply_pipeline(g.up_merge);
        var bind = std.mem.zeroes(c.sg_bindings);
        bind.views[0] = s.reads[up_passes.len - 1];
        bind.views[1] = src.view;
        bind.samplers[0] = g.samplers[0];
        c.sg_apply_bindings(&bind);
        c.sg_draw(0, 3, 1);
        c.sg_end_pass();
    }

    fn makeScaled(g: *Gfx, src: *Texture) ?Scaled {
        const w: c_int = @intFromFloat(src.w);
        const h: c_int = @intFromFloat(src.h);
        const t = g.createTexture(w, h) orelse return null;
        var s: Scaled = undefined;
        s.tex = t;
        var ok = true;
        for (0..up_passes.len) |i| {
            var d = std.mem.zeroes(c.sg_image_desc);
            const scale: c_int = if (i == up_passes.len - 1) 2 else 1;
            d.width = w * scale;
            d.height = h * scale;
            d.pixel_format = c.SG_PIXELFORMAT_RGBA16F;
            d.sample_count = 1;
            d.usage.color_attachment = true;
            s.images[i] = c.sg_make_image(&d);
            var v = std.mem.zeroes(c.sg_view_desc);
            v.texture.image = s.images[i];
            s.reads[i] = c.sg_make_view(&v);
            v = std.mem.zeroes(c.sg_view_desc);
            v.color_attachment.image = s.images[i];
            s.targets[i] = c.sg_make_view(&v);
            ok = ok and c.sg_query_view_state(s.reads[i]) == c.SG_RESOURCESTATE_VALID and c.sg_query_view_state(s.targets[i]) == c.SG_RESOURCESTATE_VALID;
        }
        var d = std.mem.zeroes(c.sg_image_desc);
        d.width = w * 2;
        d.height = h * 2;
        d.pixel_format = c.SG_PIXELFORMAT_RGBA8;
        d.sample_count = 1;
        d.usage.color_attachment = true;
        t.image = c.sg_make_image(&d);
        var v = std.mem.zeroes(c.sg_view_desc);
        v.texture.image = t.image;
        t.view = c.sg_make_view(&v);
        v = std.mem.zeroes(c.sg_view_desc);
        v.color_attachment.image = t.image;
        s.target = c.sg_make_view(&v);
        ok = ok and c.sg_query_view_state(t.view) == c.SG_RESOURCESTATE_VALID and c.sg_query_view_state(s.target) == c.SG_RESOURCESTATE_VALID;
        if (!ok) {
            g.dropScaled(&s);
            return null;
        }
        return s;
    }

    fn releaseScaled(s: Scaled) void {
        for (s.reads, s.targets, s.images) |read, target, image| {
            if (read.id != 0) c.sg_destroy_view(read);
            if (target.id != 0) c.sg_destroy_view(target);
            if (image.id != 0) c.sg_destroy_image(image);
        }
        if (s.target.id != 0) c.sg_destroy_view(s.target);
    }

    pub fn dropScaled(g: *Gfx, s: *Scaled) void {
        g.destroyTexture(s.tex);
        g.dead_scaled.append(g.gpa, s.*) catch releaseScaled(s.*);
    }

    fn releaseGpu(t: *Texture) void {
        if (t.staging.id != 0) c.sg_destroy_image(t.staging);
        if (t.view.id != 0) c.sg_destroy_view(t.view);
        if (t.image.id != 0) c.sg_destroy_image(t.image);
    }

    pub fn textureFromPixels(g: *Gfx, px: [*]const u8, w: c_int, h: c_int, pitch: usize) ?*Texture {
        const t = g.createTexture(w, h) orelse return null;
        g.updateTexture(t, px, pitch);
        if (t.view.id != 0) return t;
        g.live_textures -= 1;
        g.gpa.destroy(t);
        return null;
    }

    pub fn destroyTexture(g: *Gfx, t: *Texture) void {
        g.dead.appendAssumeCapacity(t);
    }

    fn reapTextures(g: *Gfx) void {
        for (g.dead_scaled.items) |s| releaseScaled(s);
        g.dead_scaled.clearRetainingCapacity();
        g.live_textures -= g.dead.items.len;
        for (g.dead.items) |t| {
            releaseGpu(t);
            g.gpa.destroy(t);
        }
        g.dead.clearRetainingCapacity();
    }

    fn growBuffer(buf: *c.sg_buffer, have: *usize, need: usize, index: bool) void {
        if (buf.id != 0 and have.* >= need) return;
        if (buf.id != 0) c.sg_destroy_buffer(buf.*);
        have.* = @max(need * 2, 1 << 16);
        var d = std.mem.zeroes(c.sg_buffer_desc);
        d.size = have.*;
        d.usage.vertex_buffer = !index;
        d.usage.index_buffer = index;
        d.usage.write_transient = true;
        buf.* = c.sg_make_buffer(&d);
    }

    fn writeBuffer(buf: c.sg_buffer, bytes: []const u8) void {
        var d = std.mem.zeroes(c.sg_write_buffer_desc);
        d.src.data = .{ .ptr = bytes.ptr, .size = bytes.len };
        d.dst.buffer = buf;
        d.size = bytes.len;
        c.sg_write_buffer_transient(&d);
    }

    fn record(g: *Gfx, hold_present: bool) bool {
        defer g.batch.reset();
        const ready = g.batch.cmds.items.len > 0;
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(g.win, &w, &h);
        w = @max(w, 1);
        h = @max(h, 1);
        var pass = std.mem.zeroes(c.sg_pass);
        pass.action.colors[0].load_action = c.SG_LOADACTION_CLEAR;
        pass.action.colors[0].clear_value = .{ .r = @as(f32, bg.r) / 255, .g = @as(f32, bg.g) / 255, .b = @as(f32, bg.b) / 255, .a = 1 };
        pass.swapchain = c.rb_swapchain(w, h);
        if (pass.swapchain.width == 0 or pass.swapchain.height == 0) return false;
        if (ready) {
            g.flushTextAtlas();
            const verts = std.mem.sliceAsBytes(g.batch.verts.items);
            const idx = std.mem.sliceAsBytes(g.batch.idx.items);
            growBuffer(&g.vbuf, &g.vbuf_size, verts.len, false);
            growBuffer(&g.ibuf, &g.ibuf_size, idx.len, true);
            writeBuffer(g.vbuf, verts);
            writeBuffer(g.ibuf, idx);
        }
        c.sg_begin_pass(&pass);
        if (ready) {
            const size = [4]f32{ g.w, g.h, 0, 0 };
            const uniforms: c.sg_range = .{ .ptr = &size, .size = @sizeOf(@TypeOf(size)) };
            var bind = std.mem.zeroes(c.sg_bindings);
            bind.vertex_buffers[0] = g.vbuf;
            bind.index_buffer = g.ibuf;
            const whole: c.SDL_Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
            var add: ?bool = null;
            var last_view: u32 = 0;
            var last_sampler: u32 = 0;
            var last_box: ?c.SDL_Rect = null;
            for (g.batch.cmds.items) |d| {
                if (add != d.state.add) {
                    add = d.state.add;
                    c.sg_apply_pipeline(g.pipelines[@intFromBool(d.state.add)]);
                    c.sg_apply_uniforms(0, &uniforms);
                    last_view = 0;
                }
                const tex = d.tex orelse g.white;
                const view = if (tex.view.id != 0) tex.view else g.white.view;
                const sampler = g.samplers[@intFromBool(d.state.nearest)];
                if (view.id != last_view or sampler.id != last_sampler) {
                    last_view = view.id;
                    last_sampler = sampler.id;
                    bind.views[0] = view;
                    bind.samplers[0] = sampler;
                    c.sg_apply_bindings(&bind);
                }
                var box = whole;
                if (d.state.clip) |r| _ = c.SDL_GetRectIntersection(&whole, &r, &box);
                const same_box = if (last_box) |lb| lb.x == box.x and lb.y == box.y and lb.w == box.w and lb.h == box.h else false;
                if (!same_box) {
                    last_box = box;
                    c.sg_apply_scissor_rect(box.x, box.y, box.w, box.h, true);
                }
                c.sg_draw(@intCast(d.first), @intCast(d.count), 1);
            }
        }
        if (hold_present) c.rb_hold_present();
        c.sg_end_pass();
        c.sg_commit();
        return true;
    }

    pub fn rect(g: *Gfx, x: f32, y: f32, w: f32, h: f32, col: Color) void {
        g.quad(.{ vert(x, y, col), vert(x + w, y, col), vert(x + w, y + h, col), vert(x, y + h, col) });
    }

    fn quad(g: *Gfx, v: [4]Vertex) void {
        g.batch.pushQuad(g.gpa, null, g.state, &v);
    }

    pub fn vgrad(g: *Gfx, x: f32, y: f32, w: f32, h: f32, top: Color, bottom: Color) void {
        g.quad(.{ vert(x, y, top), vert(x + w, y, top), vert(x + w, y + h, bottom), vert(x, y + h, bottom) });
    }

    pub fn hgrad(g: *Gfx, x: f32, y: f32, w: f32, h: f32, left: Color, right: Color) void {
        g.quad(.{ vert(x, y, left), vert(x + w, y, right), vert(x + w, y + h, right), vert(x, y + h, left) });
    }

    /// `from`, `to` in radians.
    pub fn ring(g: *Gfx, cx: f32, cy: f32, r: f32, thick: f32, from: f32, to: f32, col: Color) void {
        if (r <= 0 or thick <= 0 or from == to) return;
        if (@abs(to - from) >= std.math.tau) return g.outline(cx - r, cy - r, 2 * r, 2 * r, r, thick, col);
        const segs = 48;
        const aa = @min(0.5, thick / 2);
        const radii = [_]f32{ r + aa, r - aa, @max(0, r - thick + aa), @max(0, r - thick - aa) };
        var v: [4 * (segs + 1)]Vertex = undefined;
        for (0..segs + 1) |i| {
            const a = from + (to - from) * @as(f32, @floatFromInt(i)) / segs;
            const dx = @cos(a);
            const dy = @sin(a);
            for (radii, 0..) |radius, j| {
                v[i * 4 + j] = vert(cx + dx * radius, cy + dy * radius, if (j == 0 or j == 3) col.alpha(0) else col);
            }
            if (i == 0 or i == segs) g.disc(cx + dx * (r - thick / 2), cy + dy * (r - thick / 2), thick / 2, col);
        }
        g.arcStrip(&v);
    }

    fn arcStrip(g: *Gfx, v: anytype) void {
        const segs = v.len / 4 - 1;
        const idx = comptime blk: {
            var strip: [18 * segs]u32 = undefined;
            for (0..segs) |i| for (0..3) |j| {
                const b = i * 4 + j;
                strip[18 * i + 6 * j ..][0..6].* = .{ b, b + 1, b + 5, b, b + 5, b + 4 };
            };
            break :blk strip;
        };
        g.push(v, &idx);
    }

    pub fn heart(g: *Gfx, cx: f32, cy: f32, r: f32, col: Color) void {
        // One continuous stroke per half avoids overlapping round caps along the lobes.
        const Point = @Vector(2, f32);
        const curves = [2][4]Point{
            .{ .{ 0, -0.42 }, .{ 0.32, -1.01 }, .{ 0.92, -0.81 }, .{ 0.92, -0.30 } },
            .{ .{ 0.92, -0.30 }, .{ 0.92, 0.13 }, .{ 0.46, 0.48 }, .{ 0, 0.86 } },
        };
        const path = comptime blk: {
            @setEvalBranchQuota(5000);
            var points: [49]struct { p: Point, n: Point } = undefined;
            for (&points, 0..) |*pt, i| {
                const k: usize = @min(i / 24, 1);
                const a, const b, const c1, const d = curves[k];
                const t: f32 = @as(f32, @floatFromInt(i - 24 * k)) / 24;
                const s = 1 - t;
                const p = a * @as(Point, @splat(s * s)) + b * @as(Point, @splat(2 * s * t)) + c1 * @as(Point, @splat(t * t));
                const q = b * @as(Point, @splat(s * s)) + c1 * @as(Point, @splat(2 * s * t)) + d * @as(Point, @splat(t * t));
                const v = q - p;
                pt.* = .{ .p = p + v * @as(Point, @splat(t)), .n = Point{ v[1], -v[0] } / @as(Point, @splat(@sqrt(@reduce(.Add, v * v)))) };
            }
            break :blk points;
        };
        const half = 0.09 * r;
        const aa = @min(0.5, half);
        for ([_]f32{ -1, 1 }) |sign| {
            var strip: [4 * path.len]Vertex = undefined;
            for (path, 0..) |pt, i| {
                for ([_]f32{ half + aa, half - aa, aa - half, -half - aa }, 0..) |offset, j| {
                    const p = pt.p * @as(Point, @splat(r)) + pt.n * @as(Point, @splat(offset));
                    strip[i * 4 + j] = vert(cx + sign * p[0], cy + p[1], if (j == 0 or j == 3) col.alpha(0) else col);
                }
            }
            g.arcStrip(&strip);
        }
        for ([_]usize{ 0, path.len - 1 }) |i| g.disc(cx, cy + path[i].p[1] * r, half, col);
    }

    pub fn swords(g: *Gfx, cx: f32, cy: f32, u: f32, col: Color) void {
        for ([_]f32{ -1, 1 }) |sign| {
            const dx = sign * u;
            const end: f32 = if (sign < 0) -2.2 else 5;
            var blade: [2][5]Vertex = undefined;
            for (&blade, [_]f32{ 0.5, -0.5 }) |*v, edge| {
                const tip = -9.7 * u - edge * 1.6;
                const long = -8.5 * u - edge;
                const short = -6.2 * u + edge * 0.4;
                const wide = (end + 1.15) * u + edge * 1.414;
                const narrow = (end - 1.15) * u;
                const color = if (edge > 0) col.alpha(0) else col;
                v.* = .{
                    vert(cx + sign * tip, cy + tip, color),
                    vert(cx + sign * short, cy + long, color),
                    vert(cx + sign * wide, cy + narrow, color),
                    vert(cx + sign * narrow, cy + wide, color),
                    vert(cx + sign * long, cy + short, color),
                };
            }
            g.push(&blade[1], fan[0..9]);
            g.band(blade[0], blade[1]);
            if (sign < 0) g.stroke(cx + 3.1 * dx, cy + 3.1 * u, cx + 5 * dx, cy + 5 * u, 3.2 * u, col);
            g.stroke(cx + 2.2 * dx, cy + 7.8 * u, cx + 7.8 * dx, cy + 2.2 * u, 1.8 * u, col);
            g.stroke(cx + 5 * dx, cy + 5 * u, cx + 9 * dx, cy + 9 * u, 1.9 * u, col);
            g.disc(cx + 9 * dx, cy + 9 * u, 1.4 * u, col);
        }
    }

    pub fn disc(g: *Gfx, cx: f32, cy: f32, r: f32, col: Color) void {
        g.round(cx - r, cy - r, 2 * r, 2 * r, r, col);
    }

    pub fn stroke(g: *Gfx, x0: f32, y0: f32, x1: f32, y1: f32, thick: f32, col: Color) void {
        if (thick <= 0) return;
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len = @sqrt(dx * dx + dy * dy);
        if (len == 0) return g.disc(x0, y0, thick / 2, col);
        const cap = 7;
        const r = @max(0, (thick - 1) / 2);
        const fill = if (thick < 1) col.alpha(@intFromFloat(@as(f32, @floatFromInt(col.a)) * thick)) else col;
        var inner: [2 * cap]Vertex = undefined;
        var outer: [2 * cap]Vertex = undefined;
        inline for (0..cap) |i| {
            const a = @as(f32, std.math.pi) * i / (cap - 1);
            const nx = (-dy * @cos(a) - dx * @sin(a)) / len;
            const ny = (dx * @cos(a) - dy * @sin(a)) / len;
            inner[i] = vert(x0 + nx * r, y0 + ny * r, fill);
            inner[i + cap] = vert(x1 - nx * r, y1 - ny * r, fill);
            outer[i] = vert(x0 + nx * (r + 1), y0 + ny * (r + 1), col.alpha(0));
            outer[i + cap] = vert(x1 - nx * (r + 1), y1 - ny * (r + 1), col.alpha(0));
        }
        if (r > 0) g.push(&inner, fan[0 .. 3 * (inner.len - 2)]);
        g.band(outer, inner);
    }

    pub fn chevron(g: *Gfx, cx: f32, cy: f32, width: f32, thick: f32, col: Color) void {
        const dy = width / 4;
        g.stroke(cx - width / 2, cy - dy, cx, cy + dy, thick, col);
        g.stroke(cx + width / 2, cy - dy, cx, cy + dy, thick, col);
    }

    pub fn arrow(g: *Gfx, cx: f32, cy: f32, width: f32, thick: f32, col: Color) void {
        const left = cx - width / 2;
        g.stroke(left, cy, cx + width / 2, cy, thick, col);
        g.stroke(left, cy, cx, cy - width / 2, thick, col);
        g.stroke(left, cy, cx, cy + width / 2, thick, col);
    }

    /// Sprites choose their own blending.
    pub fn additive(g: *Gfx, on: bool) void {
        g.state.add = on;
    }

    pub fn hit(g: *const Gfx, x: f32, y: f32, w: f32, h: f32) bool {
        return !g.hits_blocked and g.mx >= x and g.mx < x + w and g.my >= y and g.my < y + h;
    }

    const Slide = struct {
        dx: f32,
        dy: f32,
        first_vertex: usize,
        mx: f32,
        my: f32,

        pub fn end(s: Slide, g: *Gfx) void {
            if (s.dx == 0 and s.dy == 0) return;
            g.mx = s.mx;
            g.my = s.my;
            g.offset_x -= s.dx;
            g.offset_y -= s.dy;
            for (g.batch.verts.items[s.first_vertex..]) |*v| {
                v.x += s.dx;
                v.y += s.dy;
            }
        }
    };

    pub fn slide(g: *Gfx, x: f32, y: f32) Slide {
        const s = Slide{
            .dx = @round(x),
            .dy = @round(y),
            .first_vertex = g.batch.verts.items.len,
            .mx = g.mx,
            .my = g.my,
        };
        g.mx -= s.dx;
        g.my -= s.dy;
        g.offset_x += s.dx;
        g.offset_y += s.dy;
        return s;
    }

    pub fn fadeIn(g: *Gfx, x: f32, y: f32, w: f32, h: f32, age: u64, opacity: f32) void {
        const alpha: u8 = @intFromFloat(opacity * (1 - fade(age)));
        if (alpha > 0) g.rect(x, y, w, h, bg.alpha(alpha));
    }

    pub fn clickIn(g: *Gfx, x: f32, y: f32, w: f32, h: f32) bool {
        if (!g.clicked or !g.hit(x, y, w, h)) return false;
        g.clicked = false;
        return true;
    }

    const per_corner = 9;
    const rim_len = 4 * per_corner;
    const fan = blk: {
        var idx: [3 * (rim_len - 2)]u32 = undefined;
        for (0..rim_len - 2) |i| idx[i * 3 ..][0..3].* = .{ 0, i + 1, i + 2 };
        break :blk idx;
    };

    fn rim(x: f32, y: f32, w: f32, h: f32, radius: f32, inset: f32, col: Color) [rim_len]Vertex {
        const r = @max(0, @min(radius, w / 2, h / 2) - inset);
        var v: [rim_len]Vertex = undefined;
        inline for (0..per_corner) |i| {
            const a = @as(f32, std.math.pi) / 2 * i / (per_corner - 1);
            const dx = inset + r * (1 - @cos(a));
            const dy = inset + r * (1 - @sin(a));
            v[i] = vert(x + w - dx, y + h - dy, col);
            v[per_corner + i] = vert(x + dy, y + h - dx, col);
            v[2 * per_corner + i] = vert(x + dx, y + dy, col);
            v[3 * per_corner + i] = vert(x + w - dy, y + dx, col);
        }
        return v;
    }

    pub fn round(g: *Gfx, x: f32, y: f32, w: f32, h: f32, radius: f32, col: Color) void {
        if (w <= 0 or h <= 0) return;
        const inside = rim(x, y, w, h, radius, @min(0.5, w / 2, h / 2), col);
        g.push(&inside, &fan);
        g.band(rim(x, y, w, h, radius, -0.5, col.alpha(0)), inside);
    }

    pub fn outline(g: *Gfx, x: f32, y: f32, w: f32, h: f32, radius: f32, thick: f32, col: Color) void {
        if (thick <= 0) return;
        if (2 * thick >= @min(w, h)) return g.round(x, y, w, h, radius, col);
        const aa = @min(0.5, thick / 2);
        const outer = rim(x, y, w, h, radius, aa, col);
        const inner = rim(x, y, w, h, radius, thick - aa, col);
        g.band(rim(x, y, w, h, radius, -aa, col.alpha(0)), outer);
        if (thick > 1) g.band(outer, inner);
        g.band(inner, rim(x, y, w, h, radius, @min(thick + aa, w / 2, h / 2), col.alpha(0)));
    }

    fn band(g: *Gfx, outer: anytype, inner: @TypeOf(outer)) void {
        const idx = comptime blk: {
            const n = outer.len;
            var strip: [6 * n]u32 = undefined;
            for (0..n) |i| {
                const j = (i + 1) % n;
                strip[i * 6 ..][0..6].* = .{ i, j, i + n, j, j + n, i + n };
            }
            break :blk strip;
        };
        g.push(&(outer ++ inner), &idx);
    }

    pub fn corners(g: *Gfx, x: f32, y: f32, w: f32, h: f32, radius: f32, col: Color) void {
        const v = rim(x, y, w, h, radius, 0, col);
        const tips = [_]Vertex{ vert(x + w, y + h, col), vert(x, y + h, col), vert(x, y, col), vert(x + w, y, col) };
        for (tips, 0..) |tip, i| g.push(&([_]Vertex{tip} ++ v[i * per_corner ..][0..per_corner].*), fan[0 .. 3 * (per_corner - 1)]);
    }

    const Cover = struct { crop_y: f32 = 0.5, alpha: u8 = 255, enter_ms: ?u64 = null };

    pub fn cover(g: *Gfx, t: *Texture, x: f32, y: f32, w: f32, h: f32, radius: f32, opt: Cover) void {
        if (w <= 0 or h <= 0 or opt.alpha == 0) return;
        var v = rim(x, y, w, h, radius, 0, opaque_white.alpha(opt.alpha));
        // Clamp the spatial overshoot so the crop never samples outside the jacket.
        const zoom = if (opt.enter_ms) |age| 1 + 0.06 * @max(0, 1 - space(age)) else 1;
        const k = @min(t.w / w, t.h / h) / zoom;
        const top = (t.h - h * k) * opt.crop_y;
        const left = (t.w - w * k) / 2;
        for (&v) |*p| {
            // Negative U is reserved for untextured shapes.
            p.u = @max(0, (left + (p.x - x) * k) / t.w);
            p.v = (top + (p.y - y) * k) / t.h;
        }
        var state = g.state;
        state.add = false;
        state.nearest = false;
        g.batch.push(g.gpa, t, state, &v, &fan);
    }

    pub fn coverShade(g: *Gfx, x: f32, y: f32, w: f32, h: f32, radius: f32) void {
        const mid = rgb(0x06102f).alpha(68);
        g.vgrad(x, y + h * 0.33, w, h * 0.19, mid.alpha(0), mid);
        g.vgrad(x, y + h * 0.52, w, h * 0.48, mid, rgb(0x070b1a).alpha(247));
        g.corners(x, y, w, h, radius, bg);
    }

    pub fn rowShade(g: *Gfx, x: f32, y: f32, w: f32, h: f32, radius: f32, selected: f32) void {
        const stops = if (g.w <= 960) [5]f32{ 0, 0.36, 0.56, 0.65, 0.87 } else [5]f32{ 0, 0.30, 0.60, 0.69, 0.97 };
        const shades = [_]Color{
            mix(rgb(0x060e22).alpha(250), rgb(0x095acf).alpha(245), selected),
            mix(rgb(0x081127).alpha(232), rgb(0x073d97).alpha(222), selected),
            mix(rgb(0x071125).alpha(71), rgb(0x0757b8).alpha(8), selected),
            mix(rgb(0x071127).alpha(85), rgb(0x04388f).alpha(51), selected),
            mix(rgb(0x060c1b).alpha(232), rgb(0x062963).alpha(237), selected),
        };
        for (1..stops.len) |i| g.hgrad(x + w * stops[i - 1], y, w * (stops[i] - stops[i - 1]), h, shades[i - 1], shades[i]);
        g.rect(x + w * stops[4], y, w * (1 - stops[4]), h, shades[4]);
        g.corners(x, y, w, h, radius, bg);
    }

    pub fn panel(g: *Gfx, x: f32, y: f32, w: f32, h: f32, label: []const u8) void {
        const u = g.unit();
        g.round(x, y, w, h, 16 * u, plate);
        if (label.len > 0) _ = g.text(label, x + 10 * u, y + 4 * u, g.scaled(12), dim);
    }

    pub fn ghost(g: *Gfx, x: f32, y: f32, w: f32, h: f32, label: []const u8, size: u16, col: Color, hover_col: Color) bool {
        const hot = g.hit(x, y, w, h);
        if (hot) g.round(x, y, w, h, h / 2, if (g.down) sheet else slab);
        g.textCentered(label, x + w / 2, y + (h - @as(f32, @floatFromInt(size)) * 1.3) / 2, size, if (hot) hover_col else col);
        return g.clickIn(x, y, w, h);
    }

    pub fn textPop(g: *Gfx, s: []const u8, cx: f32, y: f32, size: u16, col: Color, max_w: f32) void {
        const e = g.textEntry(s, size) orelse return;
        const px: f32 = @floatFromInt(size);
        const k = px / @as(f32, @floatFromInt(font_sizes[fontIndex(size)]));
        const scale = @min(k, max_w / e.w);
        const o = px * 0.05 + 1;
        const w = e.w * scale;
        const h = e.h * scale;
        const top = y + (e.h * k - h) / 2;
        for ([_][2]f32{ .{ -o, 0 }, .{ o, 0 }, .{ 0, -o }, .{ 0, o } }) |d| {
            g.drawEntry(e, null, .{ .x = cx - w / 2 + d[0], .y = top + d[1], .w = w, .h = h }, rgb(0x040814));
        }
        g.drawEntry(e, null, .{ .x = cx - w / 2, .y = top, .w = w, .h = h }, col);
    }

    pub fn clip(g: *Gfx, x: f32, y: f32, w: f32, h: f32) void {
        g.state.clip = .{ .x = @intFromFloat(@trunc(x) + g.offset_x), .y = @intFromFloat(@trunc(y) + g.offset_y), .w = @intFromFloat(w), .h = @intFromFloat(h) };
    }

    pub fn unclip(g: *Gfx) void {
        g.state.clip = null;
    }

    pub fn unit(g: *const Gfx) f32 {
        // Keep text legible on laptops and fit the full layout below 648p.
        return @min(g.h / 720, @max(0.9, g.h / 900));
    }

    pub fn bodyInset(g: *const Gfx) f32 {
        return (g.h - 720 * g.unit()) / 2;
    }

    pub fn scaled(g: *const Gfx, n: f32) u16 {
        return @intFromFloat(@round(n * g.unit()));
    }

    fn fontIndex(size: u16) usize {
        for (font_sizes, 0..) |s, i| if (s >= size) return i;
        return font_sizes.len - 1;
    }

    fn fontFor(g: *Gfx, size: u16) ?*c.TTF_Font {
        const builtin = g.fonts[fontIndex(size)];
        const path = g.text_font orelse return builtin;
        const gop = g.file_fonts.getOrPut(g.gpa, std.hash.Wyhash.hash(size, path)) catch return builtin;
        if (!gop.found_existing) {
            gop.value_ptr.* = c.TTF_OpenFont(path.ptr, @floatFromInt(size));
            // Skin fonts are usually Japanese only: song titles fall through to the built-in chain.
            if (gop.value_ptr.*) |f| if (builtin != null) {
                _ = c.TTF_AddFallbackFont(f, builtin);
            };
        }
        return gop.value_ptr.* orelse builtin;
    }

    /// Skins that stay loaded open theirs again on their next new text.
    pub fn closeFileFonts(g: *Gfx) void {
        var opened = g.file_fonts.valueIterator();
        while (opened.next()) |f| if (f.*) |font| c.TTF_CloseFont(font);
        g.file_fonts.clearRetainingCapacity();
    }

    pub const Size = struct { w: f32, h: f32 };
    const opaque_white: Color = .{ .r = 255, .g = 255, .b = 255 };

    fn measureRuns(g: *Gfx, main: *c.TTF_Font, size: u16, s: []const u8) ?Size {
        const picker: GlyphFont = .{ .main = main, .cjk = g.cjk_fonts[fontIndex(size)] };
        if (runEnd(s, 0, picker) == s.len and picker.of(decodeAt(s, 0).cp) == main) {
            var w: c_int = 0;
            var h: c_int = 0;
            if (!c.TTF_GetStringSize(main, s.ptr, s.len, &w, &h)) return null;
            return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
        }
        var total: c_int = 0;
        var at: usize = 0;
        while (at < s.len) {
            const end = runEnd(s, at, picker);
            var w: c_int = 0;
            if (!c.TTF_GetStringSize(picker.of(decodeAt(s, at).cp), s[at..].ptr, end - at, &w, null)) return null;
            total += w;
            at = end;
        }
        return .{ .w = @floatFromInt(total), .h = @floatFromInt(c.TTF_GetFontHeight(main)) };
    }

    fn textKey(g: *const Gfx, s: []const u8, size: u16) TextKey {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(s);
        if (g.text_font) |f| {
            hasher.update(&.{0});
            hasher.update(f);
        }
        return .{ .hash = hasher.final(), .size = size };
    }

    fn ensureAtlas(g: *Gfx) ?*Texture {
        if (g.text_atlas.tex) |t| return t;
        if (g.max_texture < atlas_w) return null;
        const pixels = g.gpa.alloc(u8, atlas_w * atlas_h * 4) catch return null;
        const t = g.createTexture(@intCast(atlas_w), @intCast(atlas_h)) orelse {
            g.gpa.free(pixels);
            return null;
        };
        var d = std.mem.zeroes(c.sg_image_desc);
        d.width = @intCast(atlas_w);
        d.height = @intCast(atlas_h);
        d.pixel_format = c.SG_PIXELFORMAT_RGBA8;
        d.usage.copy_dst = true;
        const image = c.sg_make_image(&d);
        d.usage.copy_dst = false;
        d.usage.write_transient = true;
        d.usage.copy_src = true;
        const staging = c.sg_make_image(&d);
        var v = std.mem.zeroes(c.sg_view_desc);
        v.texture.image = image;
        const view = c.sg_make_view(&v);
        if (c.sg_query_view_state(view) != c.SG_RESOURCESTATE_VALID or c.sg_query_image_state(staging) != c.SG_RESOURCESTATE_VALID) {
            c.sg_destroy_view(view);
            c.sg_destroy_image(image);
            c.sg_destroy_image(staging);
            g.destroyTexture(t);
            g.gpa.free(pixels);
            return null;
        }
        t.image = image;
        t.view = view;
        t.staging = staging;
        g.text_atlas.tex = t;
        g.text_atlas.pixels = pixels;
        return t;
    }

    fn flushTextAtlas(g: *Gfx) void {
        const a = &g.text_atlas;
        if (a.dirty_y0 >= a.dirty_y1) return;
        const t = a.tex orelse return;
        const y0 = a.dirty_y0;
        const h = a.dirty_y1 - y0;
        const row_bytes: usize = atlas_w * 4;
        const slice_bytes = row_bytes * h;
        var write = std.mem.zeroes(c.sg_write_image_desc);
        write.src.data = .{ .ptr = a.pixels.ptr + y0 * row_bytes, .size = slice_bytes };
        write.src.bytes_per_row = @intCast(row_bytes);
        write.src.bytes_per_slice = @intCast(slice_bytes);
        write.dst.image = t.staging;
        write.size = .{ .width = @intCast(atlas_w), .height = @intCast(h), .num_slices = 1 };
        c.sg_write_image_transient(&write);
        var copy = std.mem.zeroes(c.sg_copy_image_to_image_desc);
        copy.src.image = t.staging;
        copy.dst.image = t.image;
        copy.dst.y = @intCast(y0);
        copy.size = write.size;
        c.sg_copy_image_to_image(&copy);
        a.dirty_y0 = atlas_h;
        a.dirty_y1 = 0;
    }

    fn packIntoAtlas(g: *Gfx, px: [*]const u8, w_in: c_int, h_in: c_int, pitch: usize) ?struct { tex: *Texture, x: f32, y: f32 } {
        if (w_in <= 0 or h_in <= 0) return null;
        const w: u32 = @intCast(w_in);
        const h: u32 = @intCast(h_in);
        if (w + 2 > atlas_w or h + 2 > atlas_h / 2) return null;
        const tex = g.ensureAtlas() orelse return null;
        const a = &g.text_atlas;
        if (a.pen_x + w + 1 > atlas_w) {
            a.pen_x = 1;
            a.pen_y += a.shelf_h + 1;
            a.shelf_h = 0;
        }
        if (a.pen_y + h + 1 > atlas_h) {
            // Resetting mid-frame would overwrite pixels earlier draw calls still sample.
            if (a.used_frame == g.frame) {
                a.needs_reset = true;
                return null;
            }
            g.resetTextAtlas();
        }
        const ax = a.pen_x;
        const ay = a.pen_y;
        const row_bytes: usize = atlas_w * 4;
        const pad_w: usize = (w + 2) * 4;
        // Transparent white padding prevents bilinear dark fringes at glyph borders.
        const pad_px = [4]u8{ 255, 255, 255, 0 };
        const clearRow = struct {
            fn f(dst: []u8) void {
                var i: usize = 0;
                while (i < dst.len) : (i += 4) dst[i..][0..4].* = pad_px;
            }
        }.f;
        clearRow(a.pixels[(ay - 1) * row_bytes + (ax - 1) * 4 ..][0..pad_w]);
        clearRow(a.pixels[(ay + h) * row_bytes + (ax - 1) * 4 ..][0..pad_w]);
        for (0..h) |row| {
            const dst_off = (ay + row) * row_bytes + ax * 4;
            a.pixels[dst_off - 4 ..][0..4].* = pad_px;
            @memcpy(a.pixels[dst_off..][0 .. w * 4], px[row * pitch ..][0 .. w * 4]);
            a.pixels[dst_off + w * 4 ..][0..4].* = pad_px;
        }
        a.pen_x += w + 1;
        a.shelf_h = @max(a.shelf_h, h);
        a.dirty_y0 = @min(a.dirty_y0, ay - 1);
        a.dirty_y1 = @max(a.dirty_y1, ay + h + 1);
        return .{ .tex = tex, .x = @floatFromInt(ax), .y = @floatFromInt(ay) };
    }

    /// SDL_ttf sets a fallback glyph below the main baseline, so each CJK run is rendered alone and placed by hand.
    fn renderRuns(g: *Gfx, main: *c.TTF_Font, size: u16, s: []const u8, col: c.SDL_Color) ?*c.SDL_Surface {
        const picker: GlyphFont = .{ .main = main, .cjk = g.cjk_fonts[fontIndex(size)] };
        if (runEnd(s, 0, picker) == s.len and picker.of(decodeAt(s, 0).cp) == main) {
            return c.TTF_RenderText_Blended(main, s.ptr, s.len, col);
        }
        var total: c_int = 0;
        var at: usize = 0;
        while (at < s.len) {
            const end = runEnd(s, at, picker);
            var w: c_int = 0;
            if (!c.TTF_GetStringSize(picker.of(decodeAt(s, at).cp), s[at..].ptr, end - at, &w, null)) return null;
            total += w;
            at = end;
        }
        const canvas = c.SDL_CreateSurface(total, c.TTF_GetFontHeight(main), c.SDL_PIXELFORMAT_RGBA32) orelse return null;
        _ = c.SDL_FillSurfaceRect(canvas, null, c.SDL_MapSurfaceRGBA(canvas, 255, 255, 255, 0));
        var x: c_int = 0;
        at = 0;
        while (at < s.len) {
            const end = runEnd(s, at, picker);
            const font = picker.of(decodeAt(s, at).cp);
            if (c.TTF_RenderText_Blended(font, s[at..].ptr, end - at, col)) |run| {
                defer c.SDL_DestroySurface(run);
                _ = c.SDL_SetSurfaceBlendMode(run, c.SDL_BLENDMODE_NONE);
                var dst: c.SDL_Rect = .{ .x = x, .y = c.TTF_GetFontAscent(main) - c.TTF_GetFontAscent(font), .w = run.*.w, .h = run.*.h };
                _ = c.SDL_BlitSurface(run, null, canvas, &dst);
                x += run.*.w;
            }
            at = end;
        }
        return canvas;
    }

    /// Rendered opaque white and tinted per draw, so all colors share one cached glyph and pack into one atlas.
    fn textEntry(g: *Gfx, s: []const u8, size: u16) ?*TextEntry {
        if (s.len == 0) return null;
        const key = g.textKey(s, size);
        if (g.text_cache.getPtr(key)) |e| {
            e.frame = g.frame;
            return e;
        }
        const font = g.fontFor(size) orelse return null;
        const blended = g.renderRuns(font, size, s, .{ .r = 255, .g = 255, .b = 255, .a = 255 }) orelse return null;
        defer c.SDL_DestroySurface(blended);
        // For white text (R=G=B), little-endian ARGB8888 bytes [B,G,R,A] match RGBA32 directly.
        const direct_rgba = blended.*.format == c.SDL_PIXELFORMAT_RGBA32 or
            (@import("builtin").cpu.arch.endian() == .little and blended.*.format == c.SDL_PIXELFORMAT_ARGB8888);
        const converted = if (direct_rgba) null else c.SDL_ConvertSurface(blended, c.SDL_PIXELFORMAT_RGBA32);
        defer c.SDL_DestroySurface(converted);
        const surf = if (direct_rgba) blended else (converted orelse return null);
        const px: [*]const u8 = @ptrCast(surf.*.pixels);
        const sw = surf.*.w;
        const sh = surf.*.h;
        const pitch: usize = @intCast(surf.*.pitch);
        if (g.packIntoAtlas(px, sw, sh, pitch)) |packed_loc| {
            const entry: TextEntry = .{ .tex = packed_loc.tex, .x = packed_loc.x, .y = packed_loc.y, .w = @floatFromInt(sw), .h = @floatFromInt(sh), .frame = g.frame, .in_atlas = true };
            g.text_cache.put(g.gpa, key, entry) catch return null;
            return g.text_cache.getPtr(key);
        }
        const tex = g.textureFromPixels(px, sw, sh, pitch) orelse return null;
        const entry: TextEntry = .{ .tex = tex, .x = 0, .y = 0, .w = @floatFromInt(sw), .h = @floatFromInt(sh), .frame = g.frame, .in_atlas = false };
        g.text_cache.put(g.gpa, key, entry) catch {
            g.destroyTexture(tex);
            return null;
        };
        return g.text_cache.getPtr(key);
    }

    fn drawEntry(g: *Gfx, e: *const TextEntry, src_rel: ?c.SDL_FRect, dst: c.SDL_FRect, col: Color) void {
        if (e.in_atlas) g.text_atlas.used_frame = g.frame;
        const src: c.SDL_FRect = if (src_rel) |r|
            .{ .x = e.x + r.x, .y = e.y + r.y, .w = r.w, .h = r.h }
        else
            .{ .x = e.x, .y = e.y, .w = e.w, .h = e.h };
        g.sprite(e.tex, src, dst, .{ .col = col });
    }

    pub fn text(g: *Gfx, s: []const u8, x: f32, y: f32, size: u16, col: Color) Size {
        const e = g.textEntry(s, size) orelse return .{ .w = 0, .h = 0 };
        g.drawEntry(e, null, .{ .x = @round(x), .y = @round(y), .w = e.w, .h = e.h }, col);
        return .{ .w = e.w, .h = e.h };
    }

    pub fn textCentered(g: *Gfx, s: []const u8, cx: f32, y: f32, size: u16, col: Color) void {
        const e = g.textEntry(s, size) orelse return;
        g.drawEntry(e, null, .{ .x = @round(cx - e.w / 2), .y = @round(y), .w = e.w, .h = e.h }, col);
    }

    pub fn rank(g: *Gfx, label: []const u8, cx: f32, cy: f32, height: f32, col: Color) void {
        // Scale a fixed glyph texture so animating the grade never uploads a new font size.
        const count = if (std.mem.startsWith(u8, label, "A")) label.len else 1;
        const e = g.textEntry(if (count > 1) "A" else label, 144) orelse return;
        if (e.in_atlas) g.text_atlas.used_frame = g.frame;
        const h = e.h * height / 144;
        const w = e.w * height / 144;
        const step = height * 0.72;
        const dst: c.SDL_FRect = .{ .x = cx - (w + @as(f32, @floatFromInt(count - 1)) * step) / 2, .y = cy - h / 2, .w = w, .h = h };
        var v = spriteVerts(e.tex.w, e.tex.h, .{ .x = e.x, .y = e.y, .w = e.w, .h = e.h }, dst, .{ .col = col });
        for (&v) |*p| p.x += (cy - p.y) * @tan(std.math.degreesToRadians(@as(f32, 10)));
        for (0..count) |_| {
            g.batch.pushQuad(g.gpa, e.tex, g.state, &v);
            for (&v) |*p| p.x += step;
        }
    }

    pub fn textRight(g: *Gfx, s: []const u8, right: f32, y: f32, size: u16, col: Color) void {
        const e = g.textEntry(s, size) orelse return;
        g.drawEntry(e, null, .{ .x = @round(right - e.w), .y = @round(y), .w = e.w, .h = e.h }, col);
    }

    pub fn measure(g: *Gfx, s: []const u8, size: u16) f32 {
        return g.measureSize(s, size).w;
    }

    pub fn measureSize(g: *Gfx, s: []const u8, size: u16) Size {
        if (s.len == 0) return .{ .w = 0, .h = 0 };
        const key = g.textKey(s, size);
        if (g.text_cache.getPtr(key)) |e| {
            e.frame = g.frame;
            return .{ .w = e.w, .h = e.h };
        }
        if (g.size_cache.get(key)) |sz| return sz;
        const font = g.fontFor(size) orelse return .{ .w = 0, .h = 0 };
        const sz = g.measureRuns(font, size, s) orelse return .{ .w = 0, .h = 0 };
        g.size_cache.put(g.gpa, key, sz) catch {};
        return sz;
    }

    pub fn textClip(g: *Gfx, s: []const u8, x: f32, y: f32, max_w: f32, size: u16, col: Color) void {
        const e = g.textEntry(s, size) orelse return;
        const w = @min(e.w, max_w);
        g.drawEntry(e, .{ .x = 0, .y = 0, .w = w, .h = e.h }, .{ .x = @round(x), .y = @round(y), .w = w, .h = e.h }, col);
    }

    pub fn fmt(g: *Gfx, x: f32, y: f32, size: u16, col: Color, comptime f: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, f, args) catch return;
        _ = g.text(s, x, y, size, col);
    }

    pub fn fmtTr(g: *Gfx, x: f32, y: f32, size: u16, col: Color, comptime f: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const s = i18n.bufPrint(&buf, f, args) catch return;
        _ = g.text(s, x, y, size, col);
    }

    pub fn present(g: *Gfx) void {
        defer g.reapTextures();
        if (g.record(false)) c.rb_present();
    }

    /// Replaces `present`; false when nothing will be saved. The file is written on a thread, so the frame does not hitch; `shotResult` collects it.
    pub fn saveShot(g: *Gfx, path: []const u8) bool {
        _ = g.shotResult(true);
        defer g.reapTextures();
        if (!g.record(true)) return false;
        var w: c_int = 0;
        var h: c_int = 0;
        c.rb_frame_size(&w, &h);
        const owned = g.gpa.dupeSentinel(u8, path, 0) catch {
            c.rb_present();
            return false;
        };
        const surf = c.SDL_CreateSurface(@max(w, 1), @max(h, 1), c.SDL_PIXELFORMAT_RGBA32) orelse {
            g.gpa.free(owned);
            c.rb_present();
            return false;
        };
        if (surf.*.pitch != @max(w, 1) * 4) {
            c.SDL_DestroySurface(surf);
            g.gpa.free(owned);
            c.rb_present();
            return false;
        }
        if (!c.rb_read_pixels(w, h, surf.*.pixels)) {
            c.SDL_DestroySurface(surf);
            g.gpa.free(owned);
            return false;
        }
        g.shot = Shot.start(g.gpa, surf, owned) orelse return false;
        return true;
    }

    /// Null while none is pending, or while one is still being written and `wait` is false.
    pub fn shotResult(g: *Gfx, wait: bool) ?bool {
        const ok = (g.shot orelse return null).finish(g.gpa, wait) orelse return null;
        g.shot = null;
        return ok;
    }
};

const Shot = struct {
    surf: *c.SDL_Surface,
    path: [:0]u8,
    thread: ?*c.SDL_Thread = null,
    ok: bool = false,

    /// Owns `surf` and `path` from here, even when it fails.
    fn start(gpa: std.mem.Allocator, surf: *c.SDL_Surface, path: [:0]u8) ?*Shot {
        const s = gpa.create(Shot) catch {
            c.SDL_DestroySurface(surf);
            gpa.free(path);
            return null;
        };
        s.* = .{ .surf = surf, .path = path };
        s.thread = c.SDL_CreateThread(write, "screenshot", s);
        if (s.thread == null) _ = write(s);
        return s;
    }

    fn write(ctx: ?*anyopaque) callconv(.c) c_int {
        const s: *Shot = @ptrCast(@alignCast(ctx));
        // BMP stays for `--shot`: tests/ui_shots.py reads its pixels raw.
        s.ok = if (std.ascii.endsWithIgnoreCase(s.path, ".bmp")) c.SDL_SaveBMP(s.surf, s.path) else c.SDL_SavePNG(s.surf, s.path);
        if (!s.ok) std.log.warn("screenshot failed: {s}", .{c.SDL_GetError()});
        return 0;
    }

    /// Frees the shot unless it returns null.
    fn finish(s: *Shot, gpa: std.mem.Allocator, wait: bool) ?bool {
        if (s.thread) |t| {
            if (!wait and c.SDL_GetThreadState(t) != c.SDL_THREAD_COMPLETE) return null;
            c.SDL_WaitThread(t, null);
        }
        const ok = s.ok;
        c.SDL_DestroySurface(s.surf);
        gpa.free(s.path);
        gpa.destroy(s);
        return ok;
    }
};

/// Pixels a chart's own image may have: its decode can run on the main thread, and no chart needs more.
pub const max_chart_image_px = 1 << 24;
/// Pixels a skin image may have: an 8192 square sheet, 256 MB once decoded.
const max_skin_image_px = 1 << 26;

/// A small file can claim a huge image, so the header is read before anything is decoded.
pub fn imageFits(bytes: []const u8, max_px: i64) bool {
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    if (c.stbi_info_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &n) == 0) return false;
    return @as(i64, w) * h <= max_px;
}

pub fn loadTexture(g: *Gfx, bytes: []const u8) ?*Texture {
    if (!imageFits(bytes, max_skin_image_px)) return null;
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const px = c.stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &n, 4) orelse return null;
    defer c.stbi_image_free(px);
    return textureFitted(g, px, w, h);
}

/// An image past the GPU's limit loads squeezed along that axis, not at all otherwise. Sources are fractions, so they hold.
pub fn textureFitted(g: *Gfx, px: [*]const u8, w: c_int, h: c_int) ?*Texture {
    const size = fitTexture(w, h, g.max_texture);
    if (size[0] == w and size[1] == h) return g.textureFromPixels(px, w, h, @intCast(w * 4));
    const small = g.gpa.alloc(u8, @intCast(size[0] * size[1] * 4)) catch return null;
    defer g.gpa.free(small);
    for (0..@intCast(size[1])) |y| {
        const sy = y * @as(usize, @intCast(h)) / @as(usize, @intCast(size[1]));
        for (0..@intCast(size[0])) |x| {
            const sx = x * @as(usize, @intCast(w)) / @as(usize, @intCast(size[0]));
            const at = (sy * @as(usize, @intCast(w)) + sx) * 4;
            @memcpy(small[(y * @as(usize, @intCast(size[0])) + x) * 4 ..][0..4], px[at..][0..4]);
        }
    }
    return g.textureFromPixels(small.ptr, size[0], size[1], @intCast(size[0] * 4));
}

fn fitTexture(w: c_int, h: c_int, max: c_int) [2]c_int {
    return .{ @min(w, max), @min(h, max) };
}

const GlyphFont = struct {
    main: *c.TTF_Font,
    cjk: ?*c.TTF_Font,

    fn of(p: GlyphFont, cp: u32) *c.TTF_Font {
        if (c.TTF_FontHasGlyph(p.main, cp)) return p.main;
        if (p.cjk) |f| if (c.TTF_FontHasGlyph(f, cp)) return f;
        return p.main;
    }
};

fn decodeAt(s: []const u8, at: usize) struct { cp: u32, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(s[at]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (at + len > s.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(s[at..][0..len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = len };
}

fn runEnd(s: []const u8, at: usize, picker: anytype) usize {
    const first_dec = decodeAt(s, at);
    const first = picker.of(first_dec.cp);
    var i = at + first_dec.len;
    while (i < s.len) {
        const d = decodeAt(s, i);
        if (picker.of(d.cp) != first) break;
        i += d.len;
    }
    return i;
}

test "runs split where the font changes and survive broken UTF-8" {
    const Stub = struct {
        fn of(_: @This(), cp: u32) bool {
            return cp >= 0x3040 and cp <= 0x9FFF;
        }
    };
    const stub: Stub = .{};
    try std.testing.expectEqual(@as(usize, 6), runEnd("オン + Boost", 0, stub));
    try std.testing.expectEqual(@as(usize, 14), runEnd("オン + Boost", 6, stub));
    try std.testing.expectEqual(@as(usize, 7), runEnd("English", 0, stub));
    try std.testing.expectEqual(@as(usize, 2), runEnd("a\xE6", 0, stub));
    try std.testing.expectEqual(@as(usize, 2), runEnd("a\xE6", 1, stub));
}

test "only an axis past the limit is squeezed" {
    try std.testing.expectEqual([2]c_int{ 128, 8192 }, fitTexture(128, 40000, 8192));
    try std.testing.expectEqual([2]c_int{ 150, 150 }, fitTexture(150, 150, 8192));
}

test "a texture is freed even when memory has run out" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var g: Gfx = .{ .gpa = failing.allocator(), .win = undefined, .max_texture = 8192 };
    defer g.dead.deinit(failing.allocator());
    var made: [5]*Texture = undefined;
    for (&made) |*t| t.* = g.createTexture(1, 1).?;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectEqual(null, g.createTexture(1, 1));
    for (made) |t| g.destroyTexture(t);
    g.reapTextures();
    try std.testing.expectEqual(@as(usize, 0), g.live_textures);
}

test "batch keeps one draw while only shapes and one texture alternate" {
    const gpa = std.testing.allocator;
    var b: Batch = .{};
    defer b.deinit(gpa);
    var tex_a: Texture = undefined;
    var tex_b: Texture = undefined;
    const v: [4]Vertex = @splat(vert(0, 0, white));
    const idx = [_]u32{ 0, 1, 2 };
    b.push(gpa, null, .{}, &v, &idx);
    b.push(gpa, &tex_a, .{ .nearest = true }, &v, &idx);
    b.push(gpa, null, .{}, &v, &idx);
    b.push(gpa, &tex_a, .{ .nearest = true }, &v, &idx);
    try std.testing.expectEqual(@as(usize, 1), b.cmds.items.len);
    try std.testing.expectEqual(&tex_a, b.cmds.items[0].tex.?);
    try std.testing.expect(b.cmds.items[0].state.nearest);
    try std.testing.expectEqual(@as(u32, 12), b.cmds.items[0].count);
    b.push(gpa, &tex_b, .{}, &v, &idx);
    b.push(gpa, null, .{ .add = true }, &v, &idx);
    try std.testing.expectEqual(@as(usize, 3), b.cmds.items.len);
}

test "nested slides move drawing, hits and clip together without moving adjacent controls" {
    var g: Gfx = .{ .gpa = std.testing.allocator, .win = undefined, .max_texture = 8192, .mx = 28, .my = 10 };
    defer g.batch.deinit(g.gpa);
    g.rect(0, 0, 1, 1, white);
    const scene = g.slide(8, 0);
    const pane = g.slide(0, -5);
    try std.testing.expect(g.hit(20, 15, 1, 1));
    g.clip(20, 15, 1, 1);
    g.rect(20, 15, 1, 1, white);
    g.unclip();
    pane.end(&g);
    try std.testing.expect(g.hit(20, 10, 1, 1));
    scene.end(&g);
    try std.testing.expect(g.hit(28, 10, 1, 1));
    const box = g.batch.cmds.items[1].state.clip.?;
    try std.testing.expectEqual(28, box.x);
    try std.testing.expectEqual(10, box.y);
    try std.testing.expectEqual(0, g.batch.verts.items[0].x);
    try std.testing.expectEqual(28, g.batch.verts.items[4].x);
    try std.testing.expectEqual(10, g.batch.verts.items[4].y);
}

test "icon strokes fade for one pixel around both caps and keep subpixel weight" {
    var g: Gfx = .{ .gpa = std.testing.allocator, .win = undefined, .max_texture = 8192 };
    defer g.batch.deinit(g.gpa);
    for ([_]f32{ 2, 0.5 }, [_]u8{ 200, 100 }, [_]f32{ 0.5, 0 }) |width, alpha, radius| {
        g.batch.reset();
        g.stroke(0, 0, 6, 8, width, white.alpha(200));
        var fringe = false;
        var core = false;
        for (g.batch.verts.items) |v| {
            const t = std.math.clamp((6 * v.x + 8 * v.y) / 100, 0, 1);
            const dx = v.x - 6 * t;
            const dy = v.y - 8 * t;
            const distance = @sqrt(dx * dx + dy * dy);
            if (v.col[3] == 0) {
                fringe = true;
                try std.testing.expectApproxEqAbs(radius + 1, distance, 0.001);
            } else {
                core = true;
                try std.testing.expectEqual(alpha, v.col[3]);
                try std.testing.expectApproxEqAbs(radius, distance, 0.001);
            }
        }
        try std.testing.expect(fringe and core);
    }
    g.ring(10, 10, 8, 2, 0, std.math.pi, white);
    g.ring(10, 10, 8, 2, 0, std.math.tau, white);
    try std.testing.expectEqual(@as(usize, 1), g.batch.cmds.items.len);
    for (g.batch.idx.items) |i| try std.testing.expect(i < g.batch.verts.items.len);
}

test "rounded row crops the texture without stretching and batches both fades and border" {
    var g: Gfx = .{ .gpa = std.testing.allocator, .win = undefined, .max_texture = 8192 };
    defer g.batch.deinit(g.gpa);
    var t: Texture = .{ .w = 100, .h = 100 };
    g.cover(&t, 10, 20, 200, 40, 8, .{ .crop_y = 0.25, .alpha = 180 });
    for (g.batch.verts.items) |v| {
        try std.testing.expectApproxEqAbs((v.x - 10) / 200, v.u, 0.0001);
        try std.testing.expectApproxEqAbs(0.2 + (v.y - 20) / 200, v.v, 0.0001);
        try std.testing.expectEqual(@as(u8, 180), v.col[3]);
        try std.testing.expect(v.x > 10 or v.y > 20);
    }
    g.rowShade(10, 20, 200, 40, 8, 1);
    g.outline(10, 20, 200, 40, 8, 3, accent);
    try std.testing.expectEqual(@as(usize, 1), g.batch.cmds.items.len);
    try std.testing.expectEqual(&t, g.batch.cmds.items[0].tex.?);
    for (g.batch.idx.items) |i| try std.testing.expect(i < g.batch.verts.items.len);
}

test "cover entrance keeps the rounded mask fixed and the crop inside the image" {
    var g: Gfx = .{ .gpa = std.testing.allocator, .win = undefined, .max_texture = 8192 };
    defer g.batch.deinit(g.gpa);
    var tex: Texture = .{ .w = 200, .h = 100 };
    for ([_]u64{ 0, 276, 460 }) |age| {
        g.batch.reset();
        g.cover(&tex, 0, 0, 200, 100, 10, .{ .enter_ms = age });
        const edge = g.batch.verts.items[0];
        try std.testing.expectEqual(200, edge.x);
        try std.testing.expect(if (age == 0) edge.u < 1 else edge.u == 1);
        for (g.batch.verts.items) |p| try std.testing.expect(p.u >= 0 and p.u <= 1 and p.v >= 0 and p.v <= 1);
    }
}

test "sprite flips by swapping texture coordinates and turns about its pivot" {
    const src: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const dst: c.SDL_FRect = .{ .x = 100, .y = 100, .w = 10, .h = 10 };
    const flipped = spriteVerts(10, 10, src, dst, .{ .flip_x = true });
    try std.testing.expectEqual(@as(f32, 1), flipped[0].u);
    try std.testing.expectEqual(@as(f32, 0), flipped[1].u);
    const turned = spriteVerts(10, 10, src, dst, .{ .angle = 90, .pivot = .{ 0, 0 } });
    try std.testing.expectApproxEqAbs(@as(f32, 100), turned[1].x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 110), turned[1].y, 0.001);
}

test "built-in fonts cover Latin, Hangul, Japanese and Chinese without system fonts" {
    if (!c.TTF_Init()) return error.Ttf;
    defer c.TTF_Quit();
    const main = openMemFont(font_medium, 16).?;
    defer c.TTF_CloseFont(main);
    for ([_][]const u8{ font_cjk_medium, font_cjk_heavy }) |data| {
        const cjk = openMemFont(data, 16).?;
        defer c.TTF_CloseFont(cjk);
        const picker: GlyphFont = .{ .main = main, .cjk = cjk };
        try std.testing.expectEqual(main, picker.of('A'));
        try std.testing.expectEqual(main, picker.of(0xD55C)); // 한
        try std.testing.expectEqual(cjk, picker.of(0x3042)); // あ
        try std.testing.expectEqual(cjk, picker.of(0x30A2)); // ア
        try std.testing.expectEqual(cjk, picker.of(0x8BED)); // 语
        try std.testing.expectEqual(cjk, picker.of(0x8A9E)); // 語
    }
}

test "measureRuns matches rendered surface dimensions across ASCII, Hangul, and CJK runs" {
    if (!c.TTF_Init()) return error.Ttf;
    defer c.TTF_Quit();
    var g: Gfx = .{ .gpa = std.testing.allocator, .win = undefined, .max_texture = 8192 };
    for (Gfx.font_sizes, 0..) |sz, i| {
        const heavy = sz >= heavy_from_size;
        g.fonts[i] = openMemFont(if (heavy) font_heavy else font_medium, sz);
        g.cjk_fonts[i] = openMemFont(if (heavy) font_cjk_heavy else font_cjk_medium, sz);
    }
    defer {
        for (g.fonts) |f| if (f != null) c.TTF_CloseFont(f);
        for (g.cjk_fonts) |f| if (f != null) c.TTF_CloseFont(f);
    }
    for ([_][]const u8{ "FREEDOM DiVE", "한글 테스트", "曲タイトル [ANOTHER]", "オン + Boost 123" }) |s| {
        for ([_]u16{ 14, 24, 48 }) |sz| {
            const font = g.fontFor(sz).?;
            const m = g.measureRuns(font, sz, s).?;
            const surf = g.renderRuns(font, sz, s, .{ .r = 255, .g = 255, .b = 255, .a = 255 }).?;
            defer c.SDL_DestroySurface(surf);
            try std.testing.expectEqual(@as(f32, @floatFromInt(surf.*.w)), m.w);
            try std.testing.expectEqual(@as(f32, @floatFromInt(surf.*.h)), m.h);
        }
    }
}

test "a screenshot is written as PNG on its thread, and BMP when the name asks" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a.png", "a.bmp" }, [_][]const u8{ "\x89PNG", "BM" }) |name, magic| {
        const surf = c.SDL_CreateSurface(2, 1, c.SDL_PIXELFORMAT_RGBA32).?;
        const path = try std.fmt.allocPrintSentinel(gpa, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name }, 0);
        try std.testing.expectEqual(@as(?bool, true), Shot.start(gpa, surf, path).?.finish(gpa, true));
        var buf: [4]u8 = undefined;
        const head = try tmp.dir.readFile(std.testing.io, name, &buf);
        try std.testing.expect(std.mem.startsWith(u8, head, magic));
    }
    const bad = try gpa.dupeSentinel(u8, ".zig-cache/tmp/no/such/dir/a.png", 0);
    try std.testing.expectEqual(@as(?bool, false), Shot.start(gpa, c.SDL_CreateSurface(1, 1, c.SDL_PIXELFORMAT_RGBA32).?, bad).?.finish(gpa, true));
}
