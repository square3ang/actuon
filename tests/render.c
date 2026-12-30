#include "../packages/client/src/ui/render_backend.h"
#include "../packages/client/src/ui/shaders.inc"
#include <assert.h>

#define CODE(s) (Shader){ s, sizeof s }

int main(void) {
    assert(SDL_Init(SDL_INIT_VIDEO));
    SDL_Window *win = SDL_CreateWindow("Actuon render test", 321, 240, rb_window_flags() | SDL_WINDOW_RESIZABLE);
    assert(win && rb_setup(win));
    assert(rb_pipeline(RB_ALPHA, CODE(sprite_vert), CODE(sprite_frag)));
    assert(rb_pipeline(RB_ADD, CODE(sprite_vert), CODE(sprite_frag)));
    assert(rb_pipeline(RB_FIRST_PASS, CODE(upscale_vert), CODE(fsrcnnx_0_frag)));
    assert(rb_pipeline(RB_MERGE, CODE(upscale_vert), CODE(upscale_frag)));
    Image *tex = rb_new_image(1, 2, false, false);
    Image *pass = rb_new_image(1, 2, true, true);
    assert(tex && pass);
    const Vertex vertices[] = {
        { 0, 0, 0, 0, { 255, 255, 255, 255 } },
        { 2, 0, 2, 0, { 255, 255, 255, 255 } },
        { 0, 2, 0, 2, { 255, 255, 255, 255 } },
    };
    const uint32_t idx[] = { 0, 1, 2 };
    for (int i = 0; i < 8; i++) {
        if (i % 4 == 0) {
            rb_set_vsync(i == 0);
            rb_set_reflex(i == 0 ? 1 : 0);
        }
        rb_wait_frame();
        if (i == 4) {
            assert(SDL_SetWindowSize(win, 403, 300));
            SDL_SyncWindow(win);
            SDL_PumpEvents();
        }
        int w = 0, h = 0;
        SDL_GetWindowSizeInPixels(win, &w, &h);
        assert(rb_start(i % RB_FRAMES));
        uint8_t pixels[] = { 255, 0, 0, 255, 0, 255, 0, 255 };
        if (!i) assert(rb_upload(tex, pixels, 1, 0, 2));
        pixels[6] = i * 30;
        assert(rb_upload(tex, pixels + 4, 1, 1, 1));
        rb_pass(RB_FIRST_PASS, pass, 1, 2, &tex, 1);
        assert(rb_begin(w, h, (float[]){ 1, 1, 0, 0 }, (float[]){ 0, 0, 0, 1 }, vertices, sizeof vertices, idx, sizeof idx));
        rb_frame_size(&w, &h);
        rb_draw(RB_ALPHA, tex, 1, (SDL_Rect){ 0, 0, w / 2, h }, 0, 3);
        rb_draw(RB_ADD, tex, 1, (SDL_Rect){ w / 2, 0, w - w / 2, h / 2 }, 0, 3);
        bool shot = i == 3 || i == 7;
        assert(rb_end(shot));
        if (!shot) {
            rb_present();
            continue;
        }
        uint8_t *out = SDL_malloc((size_t)w * h * 4);
        assert(out && rb_read_pixels(w, h, out));
        assert(out[0] == 255 && out[4 * (w - 1)] == 255);
        assert(!SDL_memcmp(out + 4 * w * (h - 1), pixels + 4, 4));
        assert(out[4 * w * h - 3] == 0);
        SDL_free(out);
    }
    rb_idle();
    rb_destroy(pass);
    rb_destroy(tex);
    rb_shutdown();
    SDL_DestroyWindow(win);
    SDL_Quit();
    return 0;
}
