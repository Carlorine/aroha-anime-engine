#pragma once
#include "aroha_neural.h"
#include <dispatch/dispatch.h>

// Each worker owns its model and scratch buffers. Never capture the VO or
// mp_image in asynchronous work: a seek/uninit can outlive the caller.
struct aroha_worker {
    dispatch_queue_t queue;
    dispatch_group_t job;
    struct aroha_neural *model;
    CVPixelBufferRef result;
    bool disabled;
    bool late;
    int timeouts;
    int64_t deadline;
};

struct aroha_sr {
    int width, height;
    struct aroha_worker *slot[2];
};

static void aroha_sr_close(struct aroha_sr *sr)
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

static void aroha_sr_open(struct aroha_sr *sr, int style, int width, int height,
                          CVPixelBufferRef src, bool bt601, int chroma)
{
    if (sr->width == width && sr->height == height) return;
    aroha_sr_close(sr);
    sr->width = width;
    sr->height = height;
#if defined(__arm64__) && TARGET_OS_OSX
    for (int i = 0; i < 2; i++) {
        int id_style = i ? 3 - style : style;
        struct aroha_worker *w = calloc(1, sizeof(*w));
        if (!w) continue;
        w->queue = dispatch_queue_create("win.aroha.sr",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                   QOS_CLASS_USER_INTERACTIVE, 0));
        w->job = dispatch_group_create();
        w->deadline = mp_time_ns() + MP_TIME_S_TO_NS(5);
        sr->slot[id_style-1] = w;
        // Prepare both styles once. This avoids starting the alternate model
        // during a manual recipe change. No warm-up buffer is ever presented.
        CVPixelBufferRetain(src);
        dispatch_group_async(w->job, w->queue, ^{
            @autoreleasepool {
                w->model = aroha_neural_create(id_style, width, height);
                if (w->model) {
                    CVPixelBufferRef test = aroha_neural_render(w->model, src, bt601, chroma);
                    if (test) CVPixelBufferRelease(test);
                    else {
                        aroha_neural_destroy(w->model);
                        w->model = NULL;
                    }
                }
                CVPixelBufferRelease(src);
            }
        });
    }
#endif
}

static struct aroha_worker *aroha_sr_ready(struct aroha_sr *sr, int style, bool *pending)
{
    struct aroha_worker *w = sr->slot[style-1];
    if (!w || w->disabled) return NULL;
    if (dispatch_group_wait(w->job, DISPATCH_TIME_NOW)) {
        *pending = mp_time_ns() < w->deadline;
        if (!*pending) w->disabled = true;
        return NULL;
    }
    if (w->late) {
        // Only the VO consumes results. A late frame has already been
        // presented as an original, and can never be used for a later PTS.
        w->late = false;
        if (!w->result) {
            w->disabled = true;
            return NULL;
        }
        CVPixelBufferRelease(w->result);
        w->result = NULL;
    }
    return w->model ? w : NULL;
}

static CVPixelBufferRef aroha_sr_predict(struct aroha_worker *w, CVPixelBufferRef src,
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
        w->deadline = mp_time_ns() + MP_TIME_S_TO_NS(0.5);
        w->disabled = ++w->timeouts >= 3;
        return NULL;
    }
    w->timeouts = 0;
    CVPixelBufferRef result = w->result;
    w->result = NULL;
    if (!result) w->disabled = true;
    return result;
}
