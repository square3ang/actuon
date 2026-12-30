#include <assert.h>
#include "../packages/client/src/audio/portaudio.c"

int main(void) {
    Output *o = calloc(1, sizeof *o + BLOCKS * 8 * sizeof(float));
    o->frames = 4;
    o->period = 1000000000;
    o->depth = 1;
    o->room = SDL_CreateSemaphore(1);
    float out[64], block[8];
    assert(actuon_pa_wait(o) == 0);
    for (int i = 0; i < 8; i++) block[i] = i + 1;
    actuon_pa_submit(o, block, 4);
    render(NULL, out, 4, NULL, 0, o);
    assert(!memcmp(out, block, sizeof block));
    o->burst = 0;
    assert(render(NULL, out, 32, NULL, 0, o) == paContinue);
    for (int round = 0; round < 16; round++) {
        for (int i = 0; i < 8; i++) {
            assert(SDL_TryWaitSemaphore(o->room));
            for (int j = 0; j < 8; j++) block[j] = i * 8 + j + 1;
            actuon_pa_submit(o, block, 4);
        }
        o->last = 0;
        o->burst = 0;
        render(NULL, out, 3, NULL, 0, o);
        render(NULL, out + 6, 29, NULL, 0, o);
        for (int i = 0; i < 64; i++) assert(out[i] == i + 1);
    }
    actuon_pa_close(o);
}
