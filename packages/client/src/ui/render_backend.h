#pragma once
#include <SDL3/SDL.h>

enum { RB_ALPHA, RB_ADD, RB_FIRST_PASS, RB_MERGE = RB_FIRST_PASS + 14, RB_FRAMES = 2 };
typedef struct {
    float x, y, u, v;
    uint8_t col[4];
} Vertex;
typedef struct {
    const uint8_t *data;
    size_t size;
} Shader;
typedef struct Image Image;
int rb_limit(void);
bool rb_pipeline(int index, Shader vs, Shader fs);
Image *rb_new_image(int w, int h, bool target, bool half);
void rb_destroy(Image *image);
bool rb_start(int slot);
void rb_idle(void);
bool rb_upload(Image *image, const void *pixels, int w, int y, int h);
void rb_pass(int index, Image *target, int w, int h, Image **inputs, int count);
bool rb_begin(int w, int h, const float size[4], const float clear[4], const Vertex *verts, size_t vb, const uint32_t *indices,
              size_t ib);
void rb_draw(int pipeline, Image *image, int nearest, SDL_Rect clip, uint32_t first, uint32_t count);
bool rb_end(bool hold);

// Call before SDL_CreateWindow; returns the flags the window needs.
SDL_WindowFlags rb_window_flags(void);
bool rb_setup(SDL_Window *win);
void rb_shutdown(void);
// 0 off, 1 on, anything else adaptive.
void rb_set_vsync(int mode);
// NVIDIA Reflex: 0 off, 1 on, anything else on with Boost. Does nothing without an NVIDIA driver that has it.
void rb_set_reflex(int mode);
// Call before sampling input: Reflex holds the frame here so it finishes as late as it safely can.
void rb_wait_frame(void);
void rb_present(void);
// Can differ from the window's size: the surface may keep its own.
void rb_frame_size(int *w, int *h);
// Top row first, RGBA. False where the backend cannot read back.
bool rb_read_pixels(int w, int h, void *rgba);
