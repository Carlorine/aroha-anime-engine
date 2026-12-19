#pragma once
#include "aroha_neural.h"
#include <dispatch/dispatch.h>

// Standalone zero-mpv-dependency Core ML ANE worker pool for macOS, iOS, and tvOS.
// Each worker owns its model and scratch buffers. Never capture caller state in
// asynchronous work: a seek/uninit can outlive the caller.
struct aroha_worker {
    dispatch_queue_t queue;
    dispatch_group_t job;
    struct aroha_neural *model;
    CVPixelBufferRef result;
    bool disabled;
    bool late;
    int timeouts;
    uint64_t deadline_ns;
};

struct aroha_sr {
    int width, height;
    struct aroha_worker *slot[2];
};

static inline uint64_t aroha_sr_now_ns(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static inline void aroha_sr_close(struct aroha_sr *sr)
{
    for (int i = 0; i < 2; i++) {
        struct aroha_worker *w = sr->slot[i];
        if (!w) continue;
        dispatch_queue_t queue = w->queue;
        dispatch_async(queue, ^{
            @autoreleasepool {
                if (w->result) CVPixelBufferRelease(w->result);
                aroha_neural_destroy(w->model);
                dispatch_release(w->job);
                free(w);
            }
        });
        dispatch_release(queue);
    }
    *sr = (struct aroha_sr){0};
}

static inline void aroha_sr_open(struct aroha_sr *sr, int style, int width, int height,
                          CVPixelBufferRef src, bool bt601, int chroma)
{
    if (sr->width == width && sr->height == height) return;
    aroha_sr_close(sr);
    sr->width = width;
    sr->height = height;
#if AROHA_NEURAL_APPLE
    for (int i = 0; i < 2; i++) {
        int id_style = i ? 3 - style : style;
        struct aroha_worker *w = calloc(1, sizeof(*w));
        if (!w) continue;
        w->queue = dispatch_queue_create("win.aroha.sr",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                   QOS_CLASS_USER_INTERACTIVE, 0));
        w->job = dispatch_group_create();
        w->deadline_ns = aroha_sr_now_ns() + 5000000000ULL;
        sr->slot[id_style-1] = w;
        // Prepare both styles and record a warm per-device ANE latency sample
        // so routing adapts automatically across M1..M5 Macs, iPhones and iPads.
        CVPixelBufferRetain(src);
        dispatch_group_async(w->job, w->queue, ^{
            @autoreleasepool {
                w->model = aroha_neural_create(id_style, width, height);
                if (w->model) {
                    for (int pass = 0; pass < 2 && w->model; pass++) {
                        CVPixelBufferRef test = aroha_neural_render(w->model, src, bt601, chroma);
                        if (test) CVPixelBufferRelease(test);
                        else {
                            aroha_neural_destroy(w->model);
                            w->model = NULL;
                        }
                    }
                }
                CVPixelBufferRelease(src);
            }
        });
    }
#else
    (void)style; (void)src; (void)bt601; (void)chroma;
#endif
}

static inline struct aroha_worker *aroha_sr_ready_for_fps(struct aroha_sr *sr, int style,
                                                   double nominal_fps, bool active, bool *pending)
{
    if (style < 1 || style > 2) return NULL;
    struct aroha_worker *w = sr->slot[style-1];
    if (!w || w->disabled) return NULL;
    if (dispatch_group_wait(w->job, DISPATCH_TIME_NOW)) {
        bool heavy_prior = style == 1 && (int64_t)sr->width * sr->height >= 1920 * 1080 && nominal_fps > 31.0;
        bool alive = aroha_sr_now_ns() < w->deadline_ns;
        if (!alive) w->disabled = true;
        // While warming up a heavy high-fps RGB stream, render immediately on GPU
        // instead of showing un-upscaled pending frames; promote to ANE if the warm probe fits.
        *pending = alive && !heavy_prior;
        return NULL;
    }
    if (w->late) {
        w->late = false;
        if (!w->result) {
            w->disabled = true;
            return NULL;
        }
        CVPixelBufferRelease(w->result);
        w->result = NULL;
    }
    if (!w->model || !aroha_neural_fits_fps(w->model, nominal_fps, active))
        return NULL;
    return w;
}

static inline struct aroha_worker *aroha_sr_ready(struct aroha_sr *sr, int style, bool *pending)
{
    return aroha_sr_ready_for_fps(sr, style, 0.0, true, pending);
}

static inline CVPixelBufferRef aroha_sr_predict(struct aroha_worker *w, CVPixelBufferRef src,
                                        bool bt601, int chroma)
{
    CVPixelBufferRetain(src);
    dispatch_group_async(w->job, w->queue, ^{
        w->result = aroha_neural_render(w->model, src, bt601, chroma);
        CVPixelBufferRelease(src);
    });
    // An expired job drains on its own queue. Don't enqueue subsequent frames
    // behind it or ever consume a late result from a different timestamp.
    if (dispatch_group_wait(w->job, dispatch_time(DISPATCH_TIME_NOW, 60*NSEC_PER_MSEC))) {
        w->late = true;
        w->deadline_ns = aroha_sr_now_ns() + 500000000ULL;
        w->disabled = ++w->timeouts >= 3;
        return NULL;
    }
    w->timeouts = 0;
    CVPixelBufferRef result = w->result;
    w->result = NULL;
    if (!result) w->disabled = true;
    return result;
}
