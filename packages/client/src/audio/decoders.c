// One handle over the four decoders, whose own state structs Blood cannot size.
#include <stdint.h>
#include <stdlib.h>

// Included, not listed in package.blood: a listed source has to be inside its package.
#include "../../../../third_party/impl.c"

// Four stereo frames, and each frame's pair moved as one double.
typedef float Frames __attribute__((vector_size(32)));
typedef double Pairs __attribute__((vector_size(32)));

void actuon_resample(const float *src, uint64_t frames, uint32_t ch, double ratio, float *out, uint64_t count) {
    const uint64_t r = ch > 1;
    for (uint64_t i = 0; i < count; i += 4) {
        Frames x[4], t;
        if (ch == 2 && i * ratio >= 1 && (i + 3) * ratio + 3 < frames) {
            Pairs taps[4];
            for (unsigned j = 0; j < 4; j++) {
                double pos = (int64_t)(i + j) * ratio;
                int64_t p = (int64_t)pos;
                t[j * 2] = t[j * 2 + 1] = (float)(pos - p);
                for (unsigned k = 0; k < 4; k++) {
                    double pair;
                    memcpy(&pair, src + (p + k - 1) * 2, sizeof pair);
                    taps[k][j] = pair;
                }
            }
            memcpy(x, taps, sizeof x);
        } else for (unsigned j = 0; j < 4; j++) {
            double pos = (i + j) * ratio;
            uint64_t p = pos < frames ? (uint64_t)pos : frames - 1;
            t[j * 2] = t[j * 2 + 1] = (float)(pos - p);
            for (unsigned k = 0; k < 4; k++) {
                uint64_t at = p + k ? p + k - 1 : 0;
                const float *v = src + (at < frames ? at : frames - 1) * ch;
                x[k][j * 2] = v[0];
                x[k][j * 2 + 1] = v[r];
            }
        }
        Frames a = -0.5f * x[0] + 1.5f * x[1] - 1.5f * x[2] + 0.5f * x[3];
        Frames b = x[0] - 2.5f * x[1] + 2.0f * x[2] - 0.5f * x[3];
        Frames c = -0.5f * x[0] + 0.5f * x[2];
        Frames y = ((a * t + b) * t + c) * t + x[1];
        memcpy(out + 2 * i, &y, (count - i < 4 ? count - i : 4) * 2 * sizeof(float));
    }
}

typedef struct {
    char kind;
    uint32_t channels;
    union {
        drwav wav;
        drflac *flac;
        drmp3 mp3;
        stb_vorbis *ogg;
    } as;
} Decoder;

// `bytes` must outlive the handle. `total` is 0 when the length is unknown.
void *actuon_decoder_open(const uint8_t *bytes, uint64_t len, uint8_t kind, uint32_t *channels, uint32_t *rate, uint64_t *total) {
    Decoder *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->kind = (char)kind;
    *total = 0;
    int ok = 0;
    switch (kind) {
    case 'w':
        ok = drwav_init_memory(&d->as.wav, bytes, len, NULL);
        if (ok) {
            *channels = d->as.wav.channels;
            *rate = d->as.wav.sampleRate;
            *total = d->as.wav.totalPCMFrameCount;
        }
        break;
    case 'f':
        d->as.flac = drflac_open_memory(bytes, len, NULL);
        ok = d->as.flac != NULL;
        if (ok) {
            *channels = d->as.flac->channels;
            *rate = d->as.flac->sampleRate;
            *total = d->as.flac->totalPCMFrameCount;
        }
        break;
    case 'm':
        ok = drmp3_init_memory(&d->as.mp3, bytes, len, NULL);
        if (ok) {
            *channels = d->as.mp3.channels;
            *rate = d->as.mp3.sampleRate;
        }
        break;
    case 'o':
        if (len > INT32_MAX) break;
        int err = 0;
        d->as.ogg = stb_vorbis_open_memory(bytes, (int)len, &err, NULL);
        ok = d->as.ogg != NULL;
        if (ok) {
            stb_vorbis_info info = stb_vorbis_get_info(d->as.ogg);
            *channels = (uint32_t)info.channels;
            *rate = info.sample_rate;
        }
        break;
    }
    if (!ok) {
        free(d);
        return NULL;
    }
    d->channels = *channels;
    return d;
}

uint64_t actuon_decoder_read(void *handle, uint64_t frames, float *out) {
    Decoder *d = handle;
    switch (d->kind) {
    case 'w': return drwav_read_pcm_frames_f32(&d->as.wav, frames, out);
    case 'f': return drflac_read_pcm_frames_f32(d->as.flac, frames, out);
    case 'm': return drmp3_read_pcm_frames_f32(&d->as.mp3, frames, out);
    }
    int got = stb_vorbis_get_samples_float_interleaved(d->as.ogg, (int)d->channels, out, (int)(frames * d->channels));
    return got > 0 ? (uint64_t)got : 0;
}

// Ogg only: finding the length seeks to the end, which a whole decode does not need.
uint64_t actuon_decoder_ogg_length(void *handle) {
    return stb_vorbis_stream_length_in_samples(((Decoder *)handle)->as.ogg);
}

int32_t actuon_decoder_seek(void *handle, uint64_t frame) {
    Decoder *d = handle;
    switch (d->kind) {
    case 'w': return drwav_seek_to_pcm_frame(&d->as.wav, frame) != 0;
    case 'f': return drflac_seek_to_pcm_frame(d->as.flac, frame) != 0;
    case 'o': return stb_vorbis_seek(d->as.ogg, (unsigned)frame) != 0;
    }
    return 0;
}

void actuon_decoder_close(void *handle) {
    Decoder *d = handle;
    switch (d->kind) {
    case 'w': drwav_uninit(&d->as.wav); break;
    case 'f': drflac_close(d->as.flac); break;
    case 'm': drmp3_uninit(&d->as.mp3); break;
    case 'o': stb_vorbis_close(d->as.ogg); break;
    }
    free(d);
}
