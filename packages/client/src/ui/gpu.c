#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <SDL3/SDL.h>
#include <SDL3_ttf/SDL_ttf.h>

#include "render_backend.h"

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

#define CODE(s) (Shader){ s, sizeof s }
bool actuon_gpu_open(void *win) {
    if (!rb_setup(win)) return false;
    if (rb_pipeline(RB_ALPHA, CODE(sprite_vert), CODE(sprite_frag)) &&
        rb_pipeline(RB_ADD, CODE(sprite_vert), CODE(sprite_frag))) return true;
    rb_shutdown();
    return false;
}

bool actuon_gpu_prepare_upscaler(void) {
    const Shader fs[] = {
        CODE(fsrcnnx_0_frag), CODE(fsrcnnx_1_frag), CODE(fsrcnnx_2_frag), CODE(fsrcnnx_3_frag),
        CODE(fsrcnnx_4_frag), CODE(fsrcnnx_5_frag), CODE(fsrcnnx_6_frag), CODE(fsrcnnx_7_frag),
        CODE(fsrcnnx_8_frag), CODE(fsrcnnx_9_frag), CODE(fsrcnnx_10_frag), CODE(fsrcnnx_11_frag),
        CODE(fsrcnnx_12_frag), CODE(fsrcnnx_unpack_frag), CODE(upscale_frag),
    };
    for (int i = 0; i < SDL_arraysize(fs); i++)
        if (!rb_pipeline(RB_FIRST_PASS + i, CODE(upscale_vert), fs[i])) return false;
    return true;
}

void actuon_gpu_pass(int i, Image *dst, int w, int h, Image *a, Image *b, Image *c) {
    rb_pass(RB_FIRST_PASS + i, dst, w, h, (Image *[]){a,b,c}, c ? 3 : b ? 2 : 1);
}

bool actuon_gpu_begin(const Vertex *verts, uint64_t vert_count, const uint32_t *idx, uint64_t idx_count,
                      float w, float h, uint32_t clear, int *pw, int *ph) {
    const float color[] = {(clear >> 16 & 255)/255.f, (clear >> 8 & 255)/255.f, (clear & 255)/255.f, 1};
    if (!rb_begin(*pw, *ph, (float[]){w,h,0,0}, color, verts, vert_count * sizeof *verts, idx, idx_count * sizeof *idx)) return false;
    rb_frame_size(pw, ph);
    return true;
}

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
