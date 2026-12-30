// What needs PortAudio's own structs; portaudio.blood calls the rest directly.
#include <portaudio.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <SDL3/SDL.h>
#ifdef _WIN32
#include <pa_win_wasapi.h>
#endif

// NULL for a device that cannot play stereo.
const char *actuon_pa_device(int32_t dev, int32_t *api) {
    const PaDeviceInfo *info = Pa_GetDeviceInfo(dev);
    if (!info || info->maxOutputChannels < 2) return NULL;
    const PaHostApiInfo *host = Pa_GetHostApiInfo(info->hostApi);
    if (!host) return NULL;
    *api = host->type;
    return info->name;
}

int32_t actuon_pa_default_of(int32_t api) {
    PaHostApiIndex index = Pa_HostApiTypeIdToHostApiIndex(api);
    const PaHostApiInfo *info = index < 0 ? NULL : Pa_GetHostApiInfo(index);
    return info ? info->defaultOutputDevice : -1;
}

#define BLOCKS 64
typedef struct {
    PaStream *stream;
    SDL_Semaphore *room;
    SDL_AtomicInt ready;
    uint32_t frames, read, write, offset, depth, burst;
    uint64_t last, period;
    int started;
    float samples[];
} Output;

// The driver thread cannot enter Blood or wait for the mixer.
static int render(const void *in, void *out, unsigned long frames, const PaStreamCallbackTimeInfo *time,
                  PaStreamCallbackFlags flags, void *data) {
    (void)in; (void)time; (void)flags;
    Output *o = data;
    float *dst = out;
    // JACK and shared WASAPI may request a whole device period in one burst.
    uint64_t now = SDL_GetTicksNS();
    if (now - o->last >= o->period / 2) o->burst = 0;
    o->last = now;
    while (frames) {
        if (!o->offset && o->burst < BLOCKS && ++o->burst > o->depth) {
            o->depth++;
            SDL_SignalSemaphore(o->room);
        }
        unsigned long n = o->frames - o->offset;
        if (n > frames) n = frames;
        if (!SDL_GetAtomicInt(&o->ready)) {
            memset(dst, 0, n * 2 * sizeof(float));
        } else {
            memcpy(dst, o->samples + (o->read * o->frames + o->offset) * 2, n * 2 * sizeof(float));
            o->offset += n;
            if (o->offset == o->frames) {
                o->offset = 0;
                o->read = (o->read + 1) % BLOCKS;
                SDL_AddAtomicInt(&o->ready, -1);
                SDL_SignalSemaphore(o->room);
            }
        }
        frames -= n;
        dst += n * 2;
    }
    return paContinue;
}

bool actuon_pa_started(Output *o) { return o->started; }

int32_t actuon_pa_wait(Output *o) {
    if (!o->started) {
        if (SDL_TryWaitSemaphore(o->room)) return SDL_GetAtomicInt(&o->ready) * o->period / 1000;
        if (Pa_StartStream(o->stream) != paNoError) return -1;
        o->started = 1;
    }
    if (!SDL_WaitSemaphoreTimeout(o->room, 1000) || Pa_IsStreamActive(o->stream) != 1) return -1;
    return SDL_GetAtomicInt(&o->ready) * o->period / 1000;
}

void actuon_pa_submit(Output *o, const float *samples, unsigned long frames) {
    if (frames != o->frames) return;
    memcpy(o->samples + o->write * frames * 2, samples, frames * 2 * sizeof(float));
    o->write = (o->write + 1) % BLOCKS;
    SDL_AddAtomicInt(&o->ready, 1);
}

void actuon_pa_close(Output *o) {
    if (o->stream) Pa_CloseStream(o->stream);
    if (o->room) SDL_DestroySemaphore(o->room);
    free(o);
}

void *actuon_pa_open(int32_t dev, int32_t api, uint32_t rate, uint32_t frames, int32_t exclusive, double *latency) {
    const PaDeviceInfo *info = Pa_GetDeviceInfo(dev);
    if (!info) return NULL;
    PaStreamParameters out = {dev, 2, paFloat32, info->defaultLowOutputLatency, NULL};
#ifdef _WIN32
    PaWasapiStreamInfo wasapi;
    // PortAudio ASIO sizes the driver buffer from this.
    if (api == paASIO) out.suggestedLatency = (double)frames / rate;
    if (api == paWASAPI && exclusive) {
        memset(&wasapi, 0, sizeof wasapi);
        wasapi.size = sizeof wasapi;
        wasapi.hostApiType = paWASAPI;
        wasapi.version = 1;
        wasapi.flags = paWinWasapiExclusive | paWinWasapiThreadPriority;
        wasapi.threadPriority = eThreadPriorityProAudio;
        out.hostApiSpecificStreamInfo = &wasapi;
    } else if (exclusive) return NULL;
#else
    (void)api;
    if (exclusive) return NULL;
#endif
    if (!frames || frames > 4096 || !rate) return NULL;
    Output *o = calloc(1, sizeof *o + BLOCKS * frames * 2ull * sizeof(float));
    if (!o) return NULL;
    o->frames = frames;
    o->depth = 1;
    o->period = 1000000000ull * frames / rate;
    PaStream *stream = NULL;
    if (Pa_OpenStream(&stream, NULL, &out, rate, frames, paClipOff | paDitherOff, render, o) != paNoError) {
        actuon_pa_close(o);
        return NULL;
    }
    o->stream = stream;
    const PaStreamInfo *opened = Pa_GetStreamInfo(stream);
    *latency = (opened ? opened->outputLatency : 0) + (double)frames / rate;
    // Fill the first host period before the driver can ask for samples.
    unsigned host = 0;
#ifdef _WIN32
    if (api == paWASAPI) PaWasapi_GetFramesPerHostBuffer(stream, NULL, &host);
#elif defined(__linux__)
    const char *quantum = SDL_getenv("PIPEWIRE_QUANTUM");
    if (api == paJACK && quantum) host = (unsigned)strtoul(quantum, NULL, 10);
#endif
    if (host > frames) o->depth = 1 + (host - 1) / frames;
    if (o->depth > BLOCKS) o->depth = BLOCKS;
    o->room = SDL_CreateSemaphore(o->depth);
    if (!o->room) {
        actuon_pa_close(o);
        return NULL;
    }
    return o;
}

#define LOOP_RATE 48000
#define LOOP_FRAMES 64
#define LOOP_PERIOD (LOOP_RATE / 2)
#define LOOP_CLICKS 32

typedef struct { uint64_t t, click_at; int waiting; double ms[LOOP_CLICKS]; int n; } Loop;

static int loop_callback(const void *in, void *out, unsigned long count, const PaStreamCallbackTimeInfo *time, PaStreamCallbackFlags flags, void *ud) {
    (void)time;
    (void)flags;
    Loop *l = ud;
    const float *heard = in;
    float *o = out;
    for (unsigned long f = 0; f < count; f++, l->t++) {
        uint64_t pos = l->t % LOOP_PERIOD;
        o[f * 2] = o[f * 2 + 1] = pos < 48 ? (pos % 8 < 4 ? 0.9f : -0.9f) : 0;
        if (pos == 0) {
            l->click_at = l->t;
            l->waiting = 1;
        }
        if (l->waiting && (heard[f] > 0.1f || heard[f] < -0.1f)) {
            if (l->n < LOOP_CLICKS) l->ms[l->n++] = (double)(l->t - l->click_at) * 1000 / LOOP_RATE;
            l->waiting = 0;
        }
    }
    return paContinue;
}

// Clicks for 6 s and times each coming back in. `reported` gets the output and input latency. Answers how many came back, -1 without a duplex device.
int32_t actuon_pa_loopback(double *ms, double *reported) {
    Loop l = {0};
    PaStream *stream = NULL;
    if (Pa_OpenDefaultStream(&stream, 1, 2, paFloat32, LOOP_RATE, LOOP_FRAMES, loop_callback, &l) != paNoError) return -1;
    const PaStreamInfo *info = Pa_GetStreamInfo(stream);
    if (info) {
        reported[0] = info->outputLatency * 1000;
        reported[1] = info->inputLatency * 1000;
    }
    int32_t n = -1;
    if (Pa_StartStream(stream) == paNoError) {
        Pa_Sleep(6000);
        Pa_StopStream(stream);
        n = l.n;
        memcpy(ms, l.ms, sizeof l.ms);
    }
    Pa_CloseStream(stream);
    return n;
}
