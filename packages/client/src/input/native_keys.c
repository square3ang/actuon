// The OS keyboard hooks run on threads Blood does not know, so they leave keys here for input.blood to fetch.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <SDL3/SDL.h>
#ifdef __linux__
#include <pthread.h>
#include <sched.h>
#include <unistd.h>
#elif defined(__APPLE__)
#include <pthread/qos.h>
#endif

#ifdef _WIN32
#include "rawinput_win.c"
#elif defined(__APPLE__)
#include <ApplicationServices/ApplicationServices.h>
#include "hid_macos.c"
#endif

#define RING 1024

// Blood reuses worker threads. SDL's normal priority does not undo Linux SCHED_RR.
uint64_t actuon_priority_begin(void) {
#ifdef __linux__
    if ((sched_getscheduler(0) & ~SCHED_RESET_ON_FORK) != SCHED_OTHER) return 0;
    static pthread_mutex_t policy_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&policy_lock);
    bool set = !SDL_GetHint(SDL_HINT_THREAD_PRIORITY_POLICY) && SDL_SetHint(SDL_HINT_THREAD_PRIORITY_POLICY, "rr");
    SDL_SetLinuxThreadPriorityAndPolicy(gettid(), SDL_THREAD_PRIORITY_TIME_CRITICAL, SCHED_RR);
    if (set) SDL_ResetHint(SDL_HINT_THREAD_PRIORITY_POLICY);
    pthread_mutex_unlock(&policy_lock);
    return (sched_getscheduler(0) & ~SCHED_RESET_ON_FORK) != SCHED_OTHER;
#elif defined(_WIN32)
    int old = GetThreadPriority(GetCurrentThread());
    if (old == THREAD_PRIORITY_ERROR_RETURN || !SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL)) return 0;
    return (uint64_t)(old + 32);
#elif defined(__APPLE__)
    return (uintptr_t)pthread_override_qos_class_start_np(pthread_self(), QOS_CLASS_USER_INTERACTIVE, 0);
#else
    return 0;
#endif
}

void actuon_priority_end(uint64_t saved) {
    if (!saved) return;
#ifdef __linux__
    struct sched_param normal = {0};
    // Unprivileged threads cannot clear the reset-on-fork bit set by RealtimeKit.
    int policy = SCHED_OTHER | (sched_getscheduler(0) & SCHED_RESET_ON_FORK);
    if (sched_setscheduler(0, policy, &normal)) SDL_LogError(SDL_LOG_CATEGORY_SYSTEM, "Cannot restore scheduler");
#elif defined(_WIN32)
    SetThreadPriority(GetCurrentThread(), (int)saved - 32);
#elif defined(__APPLE__)
    pthread_override_qos_class_end_np((pthread_override_t)(uintptr_t)saved);
#endif
}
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
