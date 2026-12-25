// One decode thread per video, so a slow codec never holds up rendering. FFmpeg's structs stay on this side.
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include <SDL3/SDL.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>

enum { MAX_SIDE = 4096, FAR_US = 2000000 };

typedef struct {
    AVFormatContext *fmt;
    AVCodecContext *dec;
    struct SwsContext *sws;
    AVFilterGraph *graph;
    AVFilterContext *src, *sink;
    int stream, w, h, pix_fmt;
    double tb;
    // MPEG files usually start their timestamps near 0.5 s, not 0.
    int64_t start_us;
    uint8_t *front, *back;
    SDL_Mutex *lock;
    bool fresh;
    // Microseconds since this clip started; negative while it is not showing.
    _Atomic int64_t clock;
    _Atomic bool stop;
    SDL_Thread *thread;
} Video;

// Clamped to a day either way so the sums in `decode_loop` cannot overflow.
int64_t actuon_video_frame_us(int64_t ts, double tb) {
    const double day = 86400e6;
    return (int64_t)SDL_clamp((double)ts * tb * 1e6, -day, day);
}

static bool make_deblock(Video *v) {
    const char *name = av_get_pix_fmt_name(v->pix_fmt);
    v->graph = name ? avfilter_graph_alloc() : NULL;
    if (!v->graph) return false;
    char desc[256];
    snprintf(desc, sizeof desc, "buffer=video_size=%dx%d:pix_fmt=%s:time_base=1/1000:pixel_aspect=1/1,deblock,format=yuv420p,buffersink", v->w, v->h, name);
    AVFilterInOut *in = NULL, *out = NULL;
    bool built = avfilter_graph_parse2(v->graph, desc, &in, &out) >= 0 && avfilter_graph_config(v->graph, NULL) >= 0;
    avfilter_inout_free(&in);
    avfilter_inout_free(&out);
    v->src = avfilter_graph_get_filter(v->graph, "Parsed_buffer_0");
    v->sink = avfilter_graph_get_filter(v->graph, "Parsed_buffersink_3");
    if (built && v->src && v->sink) return true;
    avfilter_graph_free(&v->graph);
    return false;
}

static void seek_to(Video *v, int64_t us) {
    av_seek_frame(v->fmt, v->stream, (int64_t)((double)(us + v->start_us) / 1e6 / v->tb), AVSEEK_FLAG_BACKWARD);
    avcodec_flush_buffers(v->dec);
}

static bool next_frame(Video *v, AVPacket *pkt, AVFrame *frame) {
    while (!v->stop) {
        if (avcodec_receive_frame(v->dec, frame) == 0) return true;
        if (av_read_frame(v->fmt, pkt) < 0) return false;
        if (pkt->stream_index == v->stream) avcodec_send_packet(v->dec, pkt);
        av_packet_unref(pkt);
    }
    return false;
}

static bool convert(Video *v, AVFrame *frame, AVFrame *filtered) {
    // sws and the deblock graph are built for the opening size; a file that changes it mid-stream would overread.
    if (frame->width != v->w || frame->height != v->h || frame->format != v->pix_fmt) return false;
    uint8_t *dst[4] = {v->back};
    int stride[4] = {v->w * 4};
    if (!v->graph) {
        sws_scale(v->sws, (const uint8_t *const *)frame->data, frame->linesize, 0, v->h, dst, stride);
        return true;
    }
    if (av_buffersrc_add_frame_flags(v->src, frame, AV_BUFFERSRC_FLAG_KEEP_REF) < 0) return false;
    if (av_buffersink_get_frame(v->sink, filtered) < 0) return false;
    sws_scale(v->sws, (const uint8_t *const *)filtered->data, filtered->linesize, 0, v->h, dst, stride);
    av_frame_unref(filtered);
    return true;
}

static void decode_loop(Video *v, AVPacket *pkt, AVFrame *frame, AVFrame *filtered) {
    int64_t pts = 0;
    bool at_end = false;
    while (!v->stop) {
        int64_t clock = v->clock;
        if (clock < 0) {
            SDL_Delay(5);
            continue;
        }
        if (clock + 200000 < pts || clock > pts + FAR_US) {
            seek_to(v, clock);
            pts = clock;
            at_end = false;
        }
        if (at_end) {
            SDL_Delay(5);
            continue;
        }
        if (!next_frame(v, pkt, frame)) {
            at_end = true;
            continue;
        }
        if (frame->best_effort_timestamp != AV_NOPTS_VALUE) pts = actuon_video_frame_us(frame->best_effort_timestamp, v->tb) - v->start_us;
        bool shown = pts + 50000 >= clock && convert(v, frame, filtered);
        av_frame_unref(frame);
        if (!shown) continue;
        while (!v->stop) {
            int64_t now = v->clock;
            if (now >= pts || now < 0 || now + 200000 < pts) break;
            SDL_Delay(1);
        }
        SDL_LockMutex(v->lock);
        uint8_t *front = v->front;
        v->front = v->back;
        v->back = front;
        v->fresh = true;
        SDL_UnlockMutex(v->lock);
    }
}

static int SDLCALL decode_thread(void *ud) {
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc(), *filtered = av_frame_alloc();
    if (pkt && frame && filtered) decode_loop(ud, pkt, frame, filtered);
    av_packet_free(&pkt);
    av_frame_free(&frame);
    av_frame_free(&filtered);
    return 0;
}

void actuon_video_close(Video *v) {
    v->stop = true;
    SDL_WaitThread(v->thread, NULL);
    avformat_close_input(&v->fmt);
    avcodec_free_context(&v->dec);
    sws_freeContext(v->sws);
    avfilter_graph_free(&v->graph);
    SDL_DestroyMutex(v->lock);
    SDL_free(v->front);
    SDL_free(v->back);
    SDL_free(v);
}

static bool open_video(Video *v, const char *path, bool deblock) {
    // Chart folders are untrusted: a playlist-style file must not make ffmpeg open a URL.
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "protocol_whitelist", "file", 0);
    int opened = avformat_open_input(&v->fmt, path, NULL, &opts);
    av_dict_free(&opts);
    if (opened < 0 || avformat_find_stream_info(v->fmt, NULL) < 0) return false;
    const AVCodec *codec = NULL;
    v->stream = av_find_best_stream(v->fmt, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
    if (v->stream < 0 || !codec) return false;
    AVStream *st = v->fmt->streams[v->stream];
    v->dec = avcodec_alloc_context3(codec);
    if (!v->dec || avcodec_parameters_to_context(v->dec, st->codecpar) < 0 || avcodec_open2(v->dec, codec, NULL) < 0) return false;
    v->w = v->dec->width;
    v->h = v->dec->height;
    v->pix_fmt = v->dec->pix_fmt;
    if (v->w <= 0 || v->h <= 0 || v->w > MAX_SIDE || v->h > MAX_SIDE) return false;
    bool filtered = deblock && make_deblock(v);
    v->sws = sws_getContext(v->w, v->h, filtered ? AV_PIX_FMT_YUV420P : v->pix_fmt, v->w, v->h, AV_PIX_FMT_RGBA, SWS_FAST_BILINEAR, NULL, NULL, NULL);
    // sws's SIMD writes past the last row (seen: 32 bytes at 1080x1080), so leave it a spare row.
    size_t size = (size_t)v->w * (v->h + 1) * 4;
    v->front = SDL_calloc(1, size);
    v->back = SDL_calloc(1, size);
    v->lock = SDL_CreateMutex();
    v->tb = av_q2d(st->time_base);
    if (!v->sws || !v->front || !v->back || !v->lock || !isfinite(v->tb) || v->tb <= 0) return false;
    v->start_us = st->start_time == AV_NOPTS_VALUE ? 0 : actuon_video_frame_us(st->start_time, v->tb);
    v->thread = SDL_CreateThread(decode_thread, "bga", v);
    return v->thread != NULL;
}

Video *actuon_video_open(const char *path, bool deblock, int32_t *w, int32_t *h) {
    Video *v = SDL_calloc(1, sizeof *v);
    if (!v) return NULL;
    v->clock = -1;
    if (!open_video(v, path, deblock)) {
        actuon_video_close(v);
        return NULL;
    }
    *w = v->w;
    *h = v->h;
    return v;
}

void actuon_video_clock(Video *v, int64_t us) { v->clock = us; }

// Microseconds, 0 when the file does not say.
int64_t actuon_video_length(const Video *v) { return SDL_max(v->fmt->duration, 0); }

// The newest frame, or null when it was taken already. Hold it only until `actuon_video_unlock`, needed only after a frame.
const uint8_t *actuon_video_lock(Video *v) {
    SDL_LockMutex(v->lock);
    if (v->fresh) {
        v->fresh = false;
        return v->front;
    }
    SDL_UnlockMutex(v->lock);
    return NULL;
}

void actuon_video_unlock(Video *v) { SDL_UnlockMutex(v->lock); }
