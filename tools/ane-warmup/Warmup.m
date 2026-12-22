// Apple Silicon, macOS 15+. From the repo root:
// bash tools/ane-warmup/check.sh
// The prebuilt 720p and 1080p models are exercised with synthetic NV12 input.
// Do not assert machine-specific timings; check slot ownership, reuse and routing instead.
#import <Foundation/Foundation.h>
#import "aroha_sr.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static CVPixelBufferRef frame(int w, int h)
{
    CVPixelBufferRef pb = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CHECK(!CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               (CFDictionaryRef)attrs, &pb));
    CHECK(!CVPixelBufferLockBaseAddress(pb, 0));
    for (size_t i = 0; i < 2; ++i) {
        size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(pb, i);
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pb, i);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(pb, i); ++y)
            memset(base + y * pitch, i ? 128 : 16 + y % 220, pitch);
    }
    CHECK(!CVPixelBufferUnlockBaseAddress(pb, 0));
    return pb;
}

static void trial(int w, int h, int first)
{
    CVPixelBufferRef src = frame(w, h);
    struct aroha_sr sr = {0};
    struct aroha_worker *original = NULL;
    printf("height=%d first=%d", h, first);
    for (int k = 0; k < 3; k++) {
        int style = k == 1 ? 3 - first : first;
        uint64_t start = aroha_sr_now_ns();
        aroha_sr_open(&sr, style, w, h, src, false, 1);
        struct aroha_worker *worker = sr.slot[style - 1];
        CHECK(worker);
        if (!k) {
            CHECK(!sr.slot[2 - first]);
            (void)aroha_sr_ready_for_fps(&sr, style, 24, false, NULL);
            aroha_sr_open(&sr, 0, 640, 360, src, false, 1);
            aroha_sr_open(&sr, 3, 640, 360, src, false, 1);
            aroha_sr_open(&sr, 3 - first, 640, 360, NULL, false, 1);
            CHECK(sr.width == w && sr.height == h && sr.slot[style - 1] == worker && !sr.slot[2 - first]);
        }
        if (!k) original = worker;
        if (k == 2) CHECK(worker == original);
        CHECK(!dispatch_group_wait(worker->job, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
        double elapsed = (aroha_sr_now_ns() - start) * 1e-6;
        struct aroha_neural *ctx = worker->model;
        CHECK(ctx && ctx->style == style && ctx->samples == 2);
        printf(" | style=%d ready_ms=%.3f warm_ms=%.3f fits=", style, elapsed, ctx->warm_ms);
        const double rates[] = {24.0, 48000.0 / 1001.0, 60.0};
        for (size_t j = 0; j < 3; ++j) {
            bool pending = false;
            bool ready = aroha_sr_ready_for_fps(&sr, style, rates[j], false, &pending) == worker;
            CHECK(!pending && ready == aroha_neural_fits_fps(ctx, rates[j], false));
            printf("%d", ready);
        }
    }
    puts("");
    dispatch_queue_t queues[2] = {sr.slot[0]->queue, sr.slot[1]->queue};
    for (int k = 0; k < 2; k++) dispatch_retain(queues[k]);
    aroha_sr_close(&sr);
    for (int k = 0; k < 2; k++) {
        dispatch_sync(queues[k], ^{});
        dispatch_release(queues[k]);
    }
    CVPixelBufferRelease(src);
}

int main(void)
{
    @autoreleasepool {
        puts("style 1=M5 2=ArtCNN; fits=24/47.952/60 fps; ready_ms includes loading the model");
        trial(1280, 720, 2);
        trial(1920, 1080, 2);
        trial(1920, 1080, 1);
    }
    return 0;
}
