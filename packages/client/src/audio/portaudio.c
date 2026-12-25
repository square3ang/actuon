// What needs PortAudio's own structs; portaudio.blood calls the rest directly.
#include <portaudio.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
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

// A started stream written to with Pa_WriteStream, or NULL.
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
    PaStream *stream = NULL;
    if (Pa_OpenStream(&stream, NULL, &out, rate, frames, paClipOff | paDitherOff, NULL, NULL) != paNoError) return NULL;
    const PaStreamInfo *opened = Pa_GetStreamInfo(stream);
    *latency = opened ? opened->outputLatency : 0;
    if (Pa_StartStream(stream) != paNoError) {
        Pa_CloseStream(stream);
        return NULL;
    }
    return stream;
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
