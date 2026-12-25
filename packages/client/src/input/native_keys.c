// The OS keyboard hooks run on threads Blood does not know, so they leave keys here for input.blood to fetch.
#include <SDL3/SDL.h>

#ifdef _WIN32
#include "rawinput_win.c"
#elif defined(__APPLE__)
#include <ApplicationServices/ApplicationServices.h>
#include "hid_macos.c"
#endif

#define RING 1024
static struct { uint32_t code; int32_t down; uint64_t ns; } ring[RING];
static uint32_t head, tail;
static SDL_SpinLock lock;
static SDL_Semaphore *ready;

static void queue_key(unsigned int code, int down) {
    if (!ready) return;
    SDL_LockSpinlock(&lock);
    int room = head - tail < RING;
    if (room) {
        ring[head % RING].code = code;
        ring[head % RING].down = down != 0;
        ring[head % RING].ns = SDL_GetTicksNS();
        head++;
    }
    SDL_UnlockSpinlock(&lock);
    if (room) SDL_SignalSemaphore(ready);
}

void actuon_input_push_set1(unsigned int code, int down) { queue_key(code, down); }
void actuon_input_push_hid(unsigned int usage, int down) { queue_key(usage, down); }

// 0 where there is no hook, or the OS refused it.
int32_t actuon_native_keys_start(void) {
    if (!ready) ready = SDL_CreateSemaphore(0);
    if (!ready) return 0;
#ifdef _WIN32
    return actuon_rawinput_start();
#elif defined(__APPLE__)
    return actuon_hid_start();
#else
    return 0;
#endif
}

int32_t actuon_native_keys_next(uint32_t *code, int32_t *down, uint64_t *age_ns, int32_t timeout_ms) {
    if (!ready || !SDL_WaitSemaphoreTimeout(ready, timeout_ms)) return 0;
    SDL_LockSpinlock(&lock);
    *code = ring[tail % RING].code;
    *down = ring[tail % RING].down;
    *age_ns = SDL_GetTicksNS() - ring[tail % RING].ns;
    tail++;
    SDL_UnlockSpinlock(&lock);
    return 1;
}

// Windows: every key by its Linux-style code, one bit each.
void actuon_native_keys_sample(uint8_t *bits) {
#ifdef _WIN32
    actuon_rawinput_sample(bits);
#else
    (void)bits;
#endif
}

// macOS: one key by its virtual key code, as the keyboard has it rather than as events delivered so far report it.
int32_t actuon_native_key_down(uint32_t key) {
#ifdef __APPLE__
    return CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, (CGKeyCode)key);
#else
    (void)key;
    return 0;
#endif
}
