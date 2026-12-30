// The GPU calls whose sokol structs Blood cannot lay out. gfx.blood owns what is drawn and when.
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <SDL3/SDL.h>
#include <SDL3_ttf/SDL_ttf.h>

#include "../../../../third_party/sokol_gfx.h"
#include "render_backend.h"

#pragma GCC diagnostic ignored "-Wpragmas"
#pragma GCC diagnostic ignored "-Wunknown-warning-option"
#pragma GCC diagnostic ignored "-Wc23-extensions"
#pragma GCC diagnostic ignored "-Wpedantic"

#if defined(__APPLE__)
#define SHADER_ENTRY "main0"
#else
#define SHADER_ENTRY "main"
#endif

#include "shaders.inc"

#ifdef _WIN32
static const char *const asset_paths[6] = {
    "SUITE-Medium.ttf",
    "SUITE-ExtraBold.ttf",
    "NotoSansCJK-Medium.ttc",
    "NotoSansCJK-Bold.ttc",
    "logo.png",
    "icon.png",
};
static struct { uint8_t *data; size_t len; } win_assets[6];
static bool load_win_asset(uint32_t which, const uint8_t **data, size_t *len) {
    if (which >= 6) return false;
    if (!win_assets[which].data) {
        const char *base = SDL_GetBasePath();
        char *path = NULL;
        if (SDL_asprintf(&path, "%s%s", base ? base : "", asset_paths[which]) >= 0 && path) {
            win_assets[which].data = SDL_LoadFile(path, &win_assets[which].len);
            SDL_free(path);
        }
    }
    if (!win_assets[which].data) return false;
    *data = win_assets[which].data;
    *len = win_assets[which].len;
    return true;
}
#else
static const uint8_t font_medium[] = {
#embed "../../../../assets/fonts/SUITE-Medium.ttf"
};
static const uint8_t font_heavy[] = {
#embed "../../../../assets/fonts/SUITE-ExtraBold.ttf"
};
static const uint8_t font_cjk_medium[] = {
#embed "../../../../assets/fonts/NotoSansCJK-Medium.ttc"
};
static const uint8_t font_cjk_heavy[] = {
#embed "../../../../assets/fonts/NotoSansCJK-Bold.ttc"
};
static const uint8_t logo[] = {
#embed "../../../../assets/brand/logo.png"
};
static const uint8_t app_icon[] = {
#embed "../../../../assets/brand/icon.png"
};
#endif

#define PASSES 14

typedef struct { uint8_t count; int8_t from[3]; } Inputs;
// FSRCNNX's layers: the earlier images each reads (-1 is the movie); only the last doubles the size.
static const Inputs up_inputs[PASSES] = {
    {1, {-1}}, {1, {-1}}, {2, {0, 1}}, {2, {0, 1}}, {2, {2, 3}}, {2, {2, 3}}, {2, {4, 5}},
    {2, {4, 5}}, {2, {6, 7}}, {2, {6, 7}}, {3, {8, 9, 0}}, {3, {8, 9, 1}}, {2, {10, 11}}, {1, {12}},
};

typedef struct {
    sg_image images[PASSES];
    sg_view reads[PASSES], targets[PASSES], target;
} Passes;

typedef struct {
    // Zero until it has pixels; drawn as white until then.
    sg_image image, staging;
    sg_view view;
    int w, h;
    Passes *passes;
} Texture;

typedef struct { float x, y, u, v; uint8_t col[4]; } Vertex;
// Mirrors Cmd in gfx.blood. `clip_w` below 0 is no clip.
typedef struct { uint64_t tex; uint32_t first, count, add, nearest; int32_t clip_x, clip_y, clip_w, clip_h; } Cmd;

static SDL_Window *window;
static sg_pipeline pipelines[2], up_pipes[PASSES], up_merge;
static sg_sampler samplers[2];
static sg_buffer vbuf, ibuf;
static size_t vbuf_size, ibuf_size;
static Texture *white;

static sg_shader_function shader_func(const uint8_t *code, size_t len, const char *target) {
    sg_shader_function f = {.entry = SHADER_ENTRY, .d3d11_target = target};
#if defined(_WIN32) || defined(__APPLE__)
    (void)len;
    f.source = (const char *)code;
#else
    f.bytecode = (sg_range){code, len};
#endif
    return f;
}
#define FUNC(name, target) shader_func(name, sizeof name, target)

static sg_pipeline sprite_pipeline(sg_shader shader, bool add) {
    return sg_make_pipeline(&(sg_pipeline_desc){
        .shader = shader,
        .layout.buffers[0].stride = sizeof(Vertex),
        .layout.attrs[0] = {.format = SG_VERTEXFORMAT_FLOAT2, .offset = offsetof(Vertex, x)},
        .layout.attrs[1] = {.format = SG_VERTEXFORMAT_FLOAT2, .offset = offsetof(Vertex, u)},
        .layout.attrs[2] = {.format = SG_VERTEXFORMAT_UBYTE4N, .offset = offsetof(Vertex, col)},
        .index_type = SG_INDEXTYPE_UINT32,
        .colors[0].blend = {
            .enabled = true,
            .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
            .dst_factor_rgb = add ? SG_BLENDFACTOR_ONE : SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .op_rgb = SG_BLENDOP_ADD,
            .src_factor_alpha = add ? SG_BLENDFACTOR_ZERO : SG_BLENDFACTOR_ONE,
            .dst_factor_alpha = add ? SG_BLENDFACTOR_ONE : SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .op_alpha = SG_BLENDOP_ADD,
        },
    });
}

static sg_shader sprite_shader(void) {
    sg_shader_desc d = {.vertex_func = FUNC(sprite_vert, NULL), .fragment_func = FUNC(sprite_frag, NULL)};
    for (int i = 0; i < 3; i++) d.attrs[i] = (sg_shader_vertex_attr){.base_type = SG_SHADERATTRBASETYPE_FLOAT, .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = (uint8_t)i};
    d.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    d.uniform_blocks[0].size = 4 * sizeof(float);
    d.views[0].texture.stage = SG_SHADERSTAGE_FRAGMENT;
    d.views[0].texture.image_type = SG_IMAGETYPE_2D;
    d.views[0].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
    d.texture_sampler_pairs[0].stage = SG_SHADERSTAGE_FRAGMENT;
    // spirv-cross keeps the WGSL's binding as the register number.
    d.samplers[0] = (sg_shader_sampler){.stage = SG_SHADERSTAGE_FRAGMENT, .sampler_type = SG_SAMPLERTYPE_FILTERING, .spirv_set1_binding_n = 1, .hlsl_register_s_n = 1, .msl_sampler_n = 1};
    return sg_make_shader(&d);
}

// Sokol refuses an unpaired texture, even one only read with textureLoad. The sampler sits past the textures, where it collides with nothing.
static sg_pipeline pass_pipeline(sg_shader_function fragment, int textures, sg_pixel_format format) {
    sg_shader_desc d = {.vertex_func = FUNC(upscale_vert, "vs_5_0"), .fragment_func = fragment};
    for (int i = 0; i < textures; i++) {
        d.views[i].texture.stage = SG_SHADERSTAGE_FRAGMENT;
        d.views[i].texture.image_type = SG_IMAGETYPE_2D;
        d.views[i].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
        d.views[i].texture.spirv_set1_binding_n = (uint8_t)i;
        d.views[i].texture.hlsl_register_t_n = (uint8_t)i;
        d.views[i].texture.msl_texture_n = (uint8_t)i;
        d.texture_sampler_pairs[i].stage = SG_SHADERSTAGE_FRAGMENT;
        d.texture_sampler_pairs[i].view_slot = (uint8_t)i;
    }
    d.samplers[0] = (sg_shader_sampler){.stage = SG_SHADERSTAGE_FRAGMENT, .sampler_type = SG_SAMPLERTYPE_FILTERING, .spirv_set1_binding_n = (uint8_t)textures, .hlsl_register_s_n = (uint8_t)textures, .msl_sampler_n = (uint8_t)textures};
    return sg_make_pipeline(&(sg_pipeline_desc){.shader = sg_make_shader(&d), .colors[0].pixel_format = format, .depth.pixel_format = SG_PIXELFORMAT_NONE, .sample_count = 1});
}

void *actuon_texture_new(int32_t w, int32_t h) {
    Texture *t = calloc(1, sizeof *t);
    if (t) { t->w = w; t->h = h; }
    return t;
}

static void release_pixels(Texture *t) {
    if (t->staging.id) sg_destroy_image(t->staging);
    if (t->view.id) sg_destroy_view(t->view);
    if (t->image.id) sg_destroy_image(t->image);
    t->staging.id = t->image.id = 0;
    t->view.id = 0;
}

static void release_passes(Texture *t) {
    Passes *p = t->passes;
    if (!p) return;
    for (int i = 0; i < PASSES; i++) {
        if (p->reads[i].id) sg_destroy_view(p->reads[i]);
        if (p->targets[i].id) sg_destroy_view(p->targets[i]);
        if (p->images[i].id) sg_destroy_image(p->images[i]);
    }
    if (p->target.id) sg_destroy_view(p->target);
    free(p);
    t->passes = NULL;
}

// Only after the frame that may draw it was sent.
void actuon_texture_free(Texture *t) {
    release_passes(t);
    release_pixels(t);
    free(t);
}

static bool valid(sg_view v) { return sg_query_view_state(v) == SG_RESOURCESTATE_VALID; }

// RGBA, tightly packed. Waits for the GPU to go idle under Vulkan, so per-frame pixels belong in actuon_texture_stream.
bool actuon_texture_update(Texture *t, const uint8_t *px, uint64_t len) {
    if (len != (uint64_t)t->w * t->h * 4) return false;
    sg_image image = sg_make_image(&(sg_image_desc){.width = t->w, .height = t->h, .pixel_format = SG_PIXELFORMAT_RGBA8, .data = {px, len}});
    sg_view view = sg_make_view(&(sg_view_desc){.texture.image = image});
    if (!valid(view)) {
        sg_destroy_view(view);
        sg_destroy_image(image);
        return false;
    }
    release_pixels(t);
    t->image = image;
    t->view = view;
    return true;
}

static bool make_streaming(Texture *t) {
    if (t->image.id) return true;
    sg_image_desc d = {.width = t->w, .height = t->h, .pixel_format = SG_PIXELFORMAT_RGBA8, .usage.copy_dst = true};
    t->image = sg_make_image(&d);
    d.usage = (sg_image_usage){.write_transient = true, .copy_src = true};
    t->staging = sg_make_image(&d);
    t->view = sg_make_view(&(sg_view_desc){.texture.image = t->image});
    if (valid(t->view) && sg_query_image_state(t->staging) == SG_RESOURCESTATE_VALID) return true;
    release_pixels(t);
    return false;
}

// Rows y..y+h of a texture as wide as `px`. At most once a frame, outside a pass, and never mixed with actuon_texture_update.
bool actuon_texture_stream(Texture *t, const uint8_t *px, int32_t y, int32_t h) {
    if (h <= 0 || y < 0 || y + h > t->h || !make_streaming(t)) return false;
    size_t size = (size_t)t->w * h * 4;
    sg_write_image_desc write = {.src = {.data = {px, size}, .bytes_per_row = t->w * 4, .bytes_per_slice = (int)size}, .dst.image = t->staging, .size = {.width = t->w, .height = h, .num_slices = 1}};
    sg_write_image_transient(&write);
    sg_copy_image_to_image_desc copy = {.src.image = t->staging, .dst = {.image = t->image, .y = y}, .size = write.size};
    sg_copy_image_to_image(&copy);
    return true;
}

bool actuon_gpu_open(void *win) {
    if (!rb_setup(win)) return false;
    window = win;
    sg_shader shader = sprite_shader();
    for (int i = 0; i < 2; i++) {
        sg_filter filter = i ? SG_FILTER_NEAREST : SG_FILTER_LINEAR;
        pipelines[i] = sprite_pipeline(shader, i);
        samplers[i] = sg_make_sampler(&(sg_sampler_desc){.min_filter = filter, .mag_filter = filter, .wrap_u = SG_WRAP_CLAMP_TO_EDGE, .wrap_v = SG_WRAP_CLAMP_TO_EDGE});
    }
    static const uint8_t pixel[4] = {255, 255, 255, 255};
    white = actuon_texture_new(1, 1);
    return white && actuon_texture_update(white, pixel, sizeof pixel);
}

void actuon_gpu_close(void) {
    if (white) actuon_texture_free(white);
    white = NULL;
    vbuf.id = ibuf.id = 0;
    vbuf_size = ibuf_size = 0;
    rb_shutdown();
}

int32_t actuon_gpu_max_texture(void) { return sg_query_limits().max_image_size_2d; }
uint64_t actuon_gpu_window_flags(void) { return rb_window_flags(); }
void actuon_gpu_vsync(int32_t mode) { rb_set_vsync(mode); }
void actuon_gpu_reflex(int32_t mode) { rb_set_reflex(mode); }
void actuon_gpu_wait(void) { rb_wait_frame(); }
void actuon_gpu_present(void) { rb_present(); }

// Slow on Windows, so call it while loading rather than mid-song.
bool actuon_gpu_prepare_upscaler(void) {
    const sg_shader_function funcs[PASSES] = {
        FUNC(fsrcnnx_0_frag, "ps_5_0"), FUNC(fsrcnnx_1_frag, "ps_5_0"), FUNC(fsrcnnx_2_frag, "ps_5_0"), FUNC(fsrcnnx_3_frag, "ps_5_0"), FUNC(fsrcnnx_4_frag, "ps_5_0"),
        FUNC(fsrcnnx_5_frag, "ps_5_0"), FUNC(fsrcnnx_6_frag, "ps_5_0"), FUNC(fsrcnnx_7_frag, "ps_5_0"), FUNC(fsrcnnx_8_frag, "ps_5_0"), FUNC(fsrcnnx_9_frag, "ps_5_0"),
        FUNC(fsrcnnx_10_frag, "ps_5_0"), FUNC(fsrcnnx_11_frag, "ps_5_0"), FUNC(fsrcnnx_12_frag, "ps_5_0"), FUNC(fsrcnnx_unpack_frag, "ps_5_0"),
    };
    for (int i = 0; i < PASSES; i++) {
        up_pipes[i] = pass_pipeline(funcs[i], up_inputs[i].count, SG_PIXELFORMAT_RGBA16F);
        if (sg_query_pipeline_state(up_pipes[i]) != SG_RESOURCESTATE_VALID) return false;
    }
    up_merge = pass_pipeline(FUNC(upscale_frag, "ps_5_0"), 2, SG_PIXELFORMAT_RGBA8);
    return sg_query_pipeline_state(up_merge) == SG_RESOURCESTATE_VALID;
}

// A texture of `src`'s nominal size, so source rects still fit, holding its doubled picture.
void *actuon_upscale_new(const Texture *src) {
    // The decoder may still be preparing the first frame; an unwritten render target cannot be sampled.
    if (!src->view.id) return NULL;
    Texture *t = actuon_texture_new(src->w, src->h);
    Passes *p = t ? calloc(1, sizeof *p) : NULL;
    if (!p) {
        free(t);
        return NULL;
    }
    t->passes = p;
    bool ok = true;
    for (int i = 0; i < PASSES; i++) {
        int scale = i == PASSES - 1 ? 2 : 1;
        p->images[i] = sg_make_image(&(sg_image_desc){.width = src->w * scale, .height = src->h * scale, .pixel_format = SG_PIXELFORMAT_RGBA16F, .sample_count = 1, .usage.color_attachment = true});
        p->reads[i] = sg_make_view(&(sg_view_desc){.texture.image = p->images[i]});
        p->targets[i] = sg_make_view(&(sg_view_desc){.color_attachment.image = p->images[i]});
        ok = ok && valid(p->reads[i]) && valid(p->targets[i]);
    }
    t->image = sg_make_image(&(sg_image_desc){.width = src->w * 2, .height = src->h * 2, .pixel_format = SG_PIXELFORMAT_RGBA8, .sample_count = 1, .usage.color_attachment = true});
    t->view = sg_make_view(&(sg_view_desc){.texture.image = t->image});
    p->target = sg_make_view(&(sg_view_desc){.color_attachment.image = t->image});
    if (ok && valid(t->view) && valid(p->target)) return t;
    actuon_texture_free(t);
    return NULL;
}

static void run_pass(sg_view target, sg_pipeline pipe, const sg_bindings *bind) {
    sg_begin_pass(&(sg_pass){.action.colors[0].load_action = SG_LOADACTION_DONTCARE, .attachments.colors[0] = target});
    sg_apply_pipeline(pipe);
    sg_apply_bindings(bind);
    sg_draw(0, 3, 1);
    sg_end_pass();
}

// Outside a pass.
void actuon_upscale_run(const Texture *src, Texture *out) {
    if (!src->view.id || !out->passes) return;
    const Passes *p = out->passes;
    for (int i = 0; i < PASSES; i++) {
        sg_bindings bind = {.samplers[0] = samplers[0]};
        for (int b = 0; b < up_inputs[i].count; b++) bind.views[b] = up_inputs[i].from[b] < 0 ? src->view : p->reads[up_inputs[i].from[b]];
        run_pass(p->targets[i], up_pipes[i], &bind);
    }
    run_pass(p->target, up_merge, &(sg_bindings){.views = {p->reads[PASSES - 1], src->view}, .samplers[0] = samplers[0]});
}

static void write_buffer(sg_buffer *buf, size_t *have, const void *data, size_t len, bool index) {
    if (!buf->id || *have < len) {
        if (buf->id) sg_destroy_buffer(*buf);
        *have = len * 2 > 1 << 16 ? len * 2 : 1 << 16;
        *buf = sg_make_buffer(&(sg_buffer_desc){.size = *have, .usage = {.vertex_buffer = !index, .index_buffer = index, .write_transient = true}});
    }
    sg_write_buffer_transient(&(sg_write_buffer_desc){.src.data = {data, len}, .dst.buffer = *buf, .size = len});
}

// False when the window has no surface to draw on. `clear` is 0xRRGGBB.
bool actuon_gpu_draw(const Vertex *verts, uint64_t vert_count, const uint32_t *idx, uint64_t idx_count, const Cmd *cmds, uint64_t cmd_count, float w, float h, uint32_t clear, bool hold_present) {
    int pw = 0, ph = 0;
    SDL_GetWindowSizeInPixels(window, &pw, &ph);
    pw = SDL_max(pw, 1);
    ph = SDL_max(ph, 1);
    sg_pass pass = {.action.colors[0] = {.load_action = SG_LOADACTION_CLEAR, .clear_value = {(clear >> 16 & 255) / 255.0f, (clear >> 8 & 255) / 255.0f, (clear & 255) / 255.0f, 1}}, .swapchain = rb_swapchain(pw, ph)};
    if (!pass.swapchain.width || !pass.swapchain.height) return false;
    if (cmd_count) {
        write_buffer(&vbuf, &vbuf_size, verts, vert_count * sizeof *verts, false);
        write_buffer(&ibuf, &ibuf_size, idx, idx_count * sizeof *idx, true);
    }
    sg_begin_pass(&pass);
    const float size[4] = {w, h, 0, 0};
    const SDL_Rect whole = {0, 0, pw, ph};
    sg_bindings bind = {.vertex_buffers[0] = vbuf, .index_buffer = ibuf};
    int add = -1;
    uint32_t last_view = 0, last_sampler = 0;
    SDL_Rect last_box = {0, 0, -1, -1};
    for (uint64_t i = 0; i < cmd_count; i++) {
        const Cmd *c = &cmds[i];
        if (add != (int)c->add) {
            add = (int)c->add;
            sg_apply_pipeline(pipelines[c->add & 1]);
            sg_apply_uniforms(0, &SG_RANGE(size));
            last_view = 0;
        }
        const Texture *t = c->tex ? (const Texture *)(uintptr_t)c->tex : white;
        if (!t->view.id) continue;
        sg_view view = t->view;
        sg_sampler sampler = samplers[c->nearest & 1];
        if (view.id != last_view || sampler.id != last_sampler) {
            bind.views[0] = view;
            bind.samplers[0] = sampler;
            last_view = view.id;
            last_sampler = sampler.id;
            sg_apply_bindings(&bind);
        }
        SDL_Rect box = whole;
        if (c->clip_w >= 0) SDL_GetRectIntersection(&whole, &(SDL_Rect){c->clip_x, c->clip_y, c->clip_w, c->clip_h}, &box);
        if (!SDL_RectsEqual(&box, &last_box)) {
            last_box = box;
            sg_apply_scissor_rect(box.x, box.y, box.w, box.h, true);
        }
        sg_draw((int)c->first, (int)c->count, 1);
    }
    if (hold_present) rb_hold_present();
    sg_end_pass();
    sg_commit();
    return true;
}

// The frame actuon_gpu_draw held back, as a surface; presents it either way.
void *actuon_gpu_shot(void) {
    int w = 0, h = 0;
    rb_frame_size(&w, &h);
    w = SDL_max(w, 1);
    h = SDL_max(h, 1);
    SDL_Surface *s = SDL_CreateSurface(w, h, SDL_PIXELFORMAT_RGBA32);
    if (!s || s->pitch != w * 4) {
        SDL_DestroySurface(s);
        rb_present();
        return NULL;
    }
    if (rb_read_pixels(w, h, s->pixels)) return s;
    SDL_DestroySurface(s);
    return NULL;
}

#ifndef _WIN32
static const struct { const uint8_t *data; size_t len; } assets[] = {
    {font_medium, sizeof font_medium}, {font_heavy, sizeof font_heavy}, {font_cjk_medium, sizeof font_cjk_medium}, {font_cjk_heavy, sizeof font_cjk_heavy}, {logo, sizeof logo}, {app_icon, sizeof app_icon},
};
#endif

const uint8_t *actuon_ui_asset(uint32_t which, uint64_t *len) {
#ifdef _WIN32
    const uint8_t *data = NULL;
    size_t sz = 0;
    if (!load_win_asset(which, &data, &sz)) return NULL;
    *len = sz;
    return data;
#else
    if (which >= SDL_arraysize(assets)) return NULL;
    *len = assets[which].len;
    return assets[which].data;
#endif
}

void *actuon_font_open(uint32_t which, float size) {
    if (which >= 4) return NULL;
    const uint8_t *data = NULL;
    size_t sz = 0;
#ifdef _WIN32
    if (!load_win_asset(which, &data, &sz)) return NULL;
#else
    data = assets[which].data;
    sz = assets[which].len;
#endif
    TTF_Font *f = TTF_OpenFontIO(SDL_IOFromConstMem(data, sz), true, size);
    // Hinting bends SUITE's outlines at small sizes.
    if (f) TTF_SetFontHinting(f, TTF_HINTING_NONE);
    return f;
}

void *actuon_text_canvas(int32_t w, int32_t h) {
    SDL_Surface *s = SDL_CreateSurface(w, h, SDL_PIXELFORMAT_RGBA32);
    if (s) SDL_FillSurfaceRect(s, NULL, SDL_MapSurfaceRGBA(s, 255, 255, 255, 0));
    return s;
}

// White, so the draw's color tints it. RGBA32 whatever SDL_ttf made.
void *actuon_text_render(TTF_Font *font, const char *text, uint64_t len) {
    SDL_Surface *s = TTF_RenderText_Blended(font, text, len, (SDL_Color){255, 255, 255, 255});
    if (!s || s->format == SDL_PIXELFORMAT_RGBA32) return s;
    SDL_Surface *rgba = SDL_ConvertSurface(s, SDL_PIXELFORMAT_RGBA32);
    SDL_DestroySurface(s);
    return rgba;
}

void actuon_text_paste(SDL_Surface *run, SDL_Surface *canvas, int32_t x, int32_t y) {
    SDL_SetSurfaceBlendMode(run, SDL_BLENDMODE_NONE);
    SDL_BlitSurface(run, NULL, canvas, &(SDL_Rect){x, y, run->w, run->h});
}

void actuon_surface_size(const SDL_Surface *s, int32_t *w, int32_t *h) {
    *w = s->w;
    *h = s->h;
}

// Into a picture `out_w` pixels wide, with (x, y) as the top left. False when it would not fit.
bool actuon_surface_copy(const SDL_Surface *s, uint8_t *out, uint64_t out_len, int32_t out_w, int32_t x, int32_t y) {
    if (x < 0 || y < 0 || x + s->w > out_w || (uint64_t)(y + s->h) * out_w * 4 > out_len) return false;
    for (int row = 0; row < s->h; row++) memcpy(out + ((size_t)(y + row) * out_w + x) * 4, (const uint8_t *)s->pixels + (size_t)row * s->pitch, (size_t)s->w * 4);
    return true;
}

unsigned char *stbi_load_from_memory(const unsigned char *buffer, int len, int *x, int *y, int *channels, int desired);
void stbi_image_free(void *pixels);

// A tightly packed RGBA32 surface over the decoded picture, or null. The caller has checked its claimed size.
void *actuon_image_decode(const uint8_t *bytes, uint64_t len) {
    int w = 0, h = 0, n = 0;
    if (len > INT32_MAX) return NULL;
    uint8_t *px = stbi_load_from_memory(bytes, (int)len, &w, &h, &n, 4);
    if (!px) return NULL;
    SDL_Surface *s = SDL_CreateSurface(w, h, SDL_PIXELFORMAT_RGBA32);
    if (s) for (int y = 0; y < h; y++) memcpy((uint8_t *)s->pixels + (size_t)y * s->pitch, px + (size_t)y * w * 4, (size_t)w * 4);
    stbi_image_free(px);
    return s;
}
