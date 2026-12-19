// Included by avf_shaders.m or standalone Apple Silicon (macOS / iOS / tvOS)
// video players. Manual reference counting (-fno-objc-arc compatible).
// One serialized renderer owns the model and all reusable storage in a context.
#pragma once
#include <TargetConditionals.h>
#import <CoreML/CoreML.h>
#import <CoreVideo/CoreVideo.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

#if defined(__arm64__) && (TARGET_OS_OSX || TARGET_OS_IOS || TARGET_OS_TV)
#define AROHA_NEURAL_APPLE 1
#else
#define AROHA_NEURAL_APPLE 0
#endif

struct aroha_neural;
static inline CVPixelBufferRef aroha_neural_render(struct aroha_neural *, CVPixelBufferRef, bool, int);
static inline bool aroha_neural_fits_fps(const struct aroha_neural *, double, bool);
static inline void aroha_neural_destroy(struct aroha_neural *);

#if AROHA_NEURAL_APPLE
#include <arm_neon.h>
#include <dispatch/dispatch.h>

struct aroha_neural {
    int style, w, h;
    double warm_ms, ema_ms;
    uint32_t samples;
    MLModel *model;
    MLDictionaryFeatureProvider *provider;
    MLMultiArray *rgb;
    CVPixelBufferRef luma;
    CVPixelBufferPoolRef pool;
    OSType format;
};

static inline void aroha_neural_destroy(struct aroha_neural *ctx)
{
    if (!ctx) return;
    [ctx->provider release];
    [ctx->model release];
    [ctx->rgb release];
    if (ctx->luma) CVPixelBufferRelease(ctx->luma);
    if (ctx->pool) CVPixelBufferPoolRelease(ctx->pool);
    free(ctx);
}

static NSURL *an_find_model_url(NSString *family, int width, int height)
{
    NSBundle *bundle = [NSBundle mainBundle];
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithObject:
        [NSString stringWithFormat:@"%@_%dx%d", family, width, height]];
    if ((int64_t)width * 9 == (int64_t)height * 16)
        [names addObject:[NSString stringWithFormat:@"%@_%d", family, height]];
    for (NSString *name in names) {
        NSURL *nested = [bundle URLForResource:name withExtension:@"mlmodelc" subdirectory:@"Neural"];
        if (nested) return nested;
        NSURL *flat = [bundle URLForResource:name withExtension:@"mlmodelc"];
        if (flat) return flat;
    }
    return nil;
}

API_AVAILABLE(macos(14.0), ios(17.0), tvos(17.0))
static struct aroha_neural *an_create(int style, int width, int height)
{
    // NEON packing processes 8 horizontal pixels and 2 vertical 4:2:0 rows per step.
    if ((style != 1 && style != 2) || width < 64 || height < 64 || (width & 7) || (height & 1))
        return NULL;
    struct aroha_neural *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->style = style;
    ctx->w = width;
    ctx->h = height;
    @autoreleasepool {
        @try {
            NSString *family = style == 1 ? @"M5" : @"ArtCNN";
            NSURL *url = an_find_model_url(family, width, height);
            bool available = false;
            for (id device in MLModel.availableComputeDevices)
                available |= [device isKindOfClass:MLNeuralEngineComputeDevice.class];
            if (url && available) {
                MLModelConfiguration *config = [[[MLModelConfiguration alloc] init] autorelease];
                config.computeUnits = MLComputeUnitsCPUAndNeuralEngine;
                ctx->model = [[MLModel modelWithContentsOfURL:url configuration:config error:NULL] retain];
            }
            MLFeatureValue *input = nil;
            if (ctx->model && style == 1) {
                ctx->rgb = [[MLMultiArray alloc] initWithShape:@[@1, @3, @(height), @(width)]
                                                      dataType:MLMultiArrayDataTypeFloat16 error:NULL];
                if (ctx->rgb) input = [MLFeatureValue featureValueWithMultiArray:ctx->rgb];
            } else if (ctx->model) {
                NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                                        (id)kCVPixelBufferMetalCompatibilityKey: @YES};
                if (CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_OneComponent16Half,
                                        (CFDictionaryRef)attrs, &ctx->luma) == kCVReturnSuccess)
                    input = [MLFeatureValue featureValueWithPixelBuffer:ctx->luma];
            }
            NSString *key = style == 1 ? @"rgb" : @"luma";
            if (input && [ctx->model.modelDescription.inputDescriptionsByName[key] isAllowedValue:input])
                ctx->provider = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{key:input} error:NULL];
            if (ctx->provider) return ctx;
        } @catch (NSException *exception) {
            // Incompatible or missing model: the caller retains the GPU shader path.
        }
    }
    aroha_neural_destroy(ctx);
    return NULL;
}

static inline struct aroha_neural *aroha_neural_create(int style, int width, int height)
{
    if (@available(macOS 14.0, iOS 17.0, tvOS 17.0, *)) return an_create(style, width, height);
    return NULL;
}

static inline bool aroha_neural_fits_fps(const struct aroha_neural *ctx, double nominal_fps, bool currently_active)
{
    if (!ctx) return false;
    if (nominal_fps <= 1.0) return true;
    double cost_ms = ctx->ema_ms > 0.0 ? ctx->ema_ms : ctx->warm_ms;
    if (cost_ms <= 0.0)
        return !(ctx->style == 1 && (int64_t)ctx->w * ctx->h >= 1920 * 1080 && nominal_fps > 31.0);
    double budget_ms = 1000.0 / nominal_fps;
    // Hysteresis prevents back-and-forth toggling when a device sits near the frame budget.
    return cost_ms <= budget_ms * (currently_active ? 0.93 : 0.85);
}

static CVPixelBufferRef an_alloc(struct aroha_neural *ctx, OSType format)
{
    if (!ctx->pool || ctx->format != format) {
        NSDictionary *spec = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferPixelFormatTypeKey: @(format),
            (id)kCVPixelBufferWidthKey: @(2 * ctx->w), (id)kCVPixelBufferHeightKey: @(2 * ctx->h)};
        CVPixelBufferPoolRef pool = NULL;
        if (CVPixelBufferPoolCreate(NULL, NULL, (CFDictionaryRef)spec, &pool)) return NULL;
        if (ctx->pool) CVPixelBufferPoolRelease(ctx->pool);
        ctx->pool = pool;
        ctx->format = format;
    }
    CVPixelBufferRef out = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, ctx->pool, &out)) return NULL;
    return out;
}

struct an_color {
    bool ten, left, top;
    float max_value, black, mid, yrange, crange, kr, kb;
};

static inline uint16x8_t an_load(const uint8_t *p, int x, bool ten)
{
    return ten ? vshrq_n_u16(vld1q_u16((const uint16_t *)p + x), 6)
               : vmovl_u8(vld1_u8(p + x));
}

static inline void an_store(uint8_t *p, int x, bool ten, uint16x8_t value)
{
    if (ten) vst1q_u16((uint16_t *)p + x, vshlq_n_u16(value, 6));
    else vst1_u8(p + x, vqmovn_u16(value));
}

static inline float32x4_t an_float(uint16x4_t x)
{
    return vcvtq_f32_u32(vmovl_u16(x));
}

static inline float32x4_t an_clip(float32x4_t x)
{
    return vminq_f32(vmaxq_f32(x, vdupq_n_f32(0)), vdupq_n_f32(1));
}

// Vertical bilinear weights sum to four. Keep this precision through the
// horizontal stage, then round once when packing the ArtCNN UV plane.
static inline uint16x8_t an_vertical(const uint8_t *base, size_t pitch, int h,
                                    int x, int y, struct an_color c)
{
    int row = y / 2;
    int other = row + (y & 1 ? 1 : -1);
    if (other < 0 || other >= h / 2) other = row;
    uint16x8_t a = an_load(base + pitch * row, x, c.ten);
    uint16x8_t b = an_load(base + pitch * other, x, c.ten);
    if (c.top) return vshlq_n_u16(vaddq_u16(a, (y & 1) ? b : a), 1);
    return vmlaq_n_u16(b, a, 3);
}

static inline uint16x8x2_t an_chroma(const uint8_t *base, size_t pitch, int w, int h,
                                     int x, int y, struct an_color c)
{
    uint16x8_t a = an_vertical(base, pitch, h, x, y, c);
    uint32x4_t pairs = vreinterpretq_u32_u16(a);
    uint16x8_t l = x ? an_vertical(base, pitch, h, x - 2, y, c)
                     : vreinterpretq_u16_u32(vextq_u32(vdupq_laneq_u32(pairs, 0), pairs, 3));
    uint16x8_t r = x+8 < w ? an_vertical(base, pitch, h, x + 2, y, c)
                           : vreinterpretq_u16_u32(vextq_u32(pairs, vdupq_laneq_u32(pairs, 3), 1));
    l = c.left ? vshlq_n_u16(a, 2) : vmlaq_n_u16(l, a, 3);
    r = c.left ? vshlq_n_u16(vaddq_u16(a, r), 1) : vmlaq_n_u16(r, a, 3);
    uint32x4x2_t lr = vzipq_u32(vreinterpretq_u32_u16(l), vreinterpretq_u32_u16(r));
    return (uint16x8x2_t){{vreinterpretq_u16_u32(lr.val[0]), vreinterpretq_u16_u32(lr.val[1])}};
}

struct an_tensor { size_t plane, row, step; };

API_AVAILABLE(macos(14.0), ios(17.0), tvos(17.0))
static bool an_layout(MLMultiArray *array, NSArray<NSNumber *> *strides, NSInteger bytes,
                      int w, int h, struct an_tensor *layout)
{
    if (array.dataType != MLMultiArrayDataTypeFloat16 || strides.count != 4 ||
        ![array.shape isEqualToArray:@[@1, @3, @(h), @(w)]] || bytes <= 0)
        return false;
    size_t p = strides[1].unsignedLongLongValue, r = strides[2].unsignedLongLongValue;
    size_t x = strides[3].unsignedLongLongValue;
    if (!p || !r || !x || p > UINT32_MAX || r > UINT32_MAX || x > UINT32_MAX ||
        (2*p + (h-1)*r + (w-1)*x + 1) > (size_t)bytes / sizeof(float16_t))
        return false;
    *layout = (struct an_tensor){p,r,x};
    return true;
}

static inline void an_write(float16_t *p, size_t step, float32x4_t rgb)
{
    float16x4_t v = vcvt_f16_f32(an_clip(rgb));
    if (step == 1) vst1_f16(p, v);
    else for (int i = 0; i < 4; i++) p[i*step] = v[i];
}

static inline float32x4_t an_read(const float16_t *p, size_t step)
{
    float16x4_t v = step == 1 ? vld1_f16(p) : (float16x4_t){p[0],p[step],p[2*step],p[3*step]};
    return an_clip(vcvt_f32_f16(v));
}

static inline void an_decode(uint16x4_t y, uint16x4_t cb, uint16x4_t cr,
                             float16_t *dst, struct an_tensor t, struct an_color c)
{
    float32x4_t l = (an_float(y) - c.black) * (1.f / c.yrange);
    float32x4_t u = (an_float(cb) - 16*c.mid) * (1.f / (16*c.crange));
    float32x4_t v = (an_float(cr) - 16*c.mid) * (1.f / (16*c.crange));
    float32x4_t rd = v * (2.f - 2*c.kr), bd = u * (2.f - 2*c.kb);
    an_write(dst, t.step, l + rd);
    an_write(dst + t.plane, t.step, l - (rd*c.kr + bd*c.kb) * (1.f / (1-c.kr-c.kb)));
    an_write(dst + 2*t.plane, t.step, l + bd);
}

// Work on disjoint bands, not one dispatch per line. Both input and output
// buffers remain locked until all synchronous blocks have returned.
static void an_rows(int h, void (^work)(int start, int end))
{
    dispatch_apply((h+31)/32, DISPATCH_APPLY_AUTO, ^(size_t band) {
        int first = (int)band * 32;
        work(first, MIN(first+32, h));
    });
}

static void an_prepare(CVPixelBufferRef src, float16_t *data, struct an_tensor t, struct an_color c)
{
    int w = (int)CVPixelBufferGetWidth(src), h = (int)CVPixelBufferGetHeight(src);
    const uint8_t *y0 = CVPixelBufferGetBaseAddressOfPlane(src,0);
    const uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(src,1);
    size_t sy = CVPixelBufferGetBytesPerRowOfPlane(src,0);
    size_t sc = CVPixelBufferGetBytesPerRowOfPlane(src,1);
    an_rows(h, ^(int start, int end) {
        for (int y = start; y < end; y++) {
            float16_t *d = data + y*t.row;
            for (int x = 0; x < w; x += 8) {
                uint16x8_t l = an_load(y0 + y*sy, x, c.ten);
                if (!t.plane) {
                    // ArtCNN's LUMA hook sees encoded samples, not expanded RGB.
                    float16x4_t lo = vcvt_f16_f32(an_float(vget_low_u16(l)) * (1.f/c.max_value));
                    float16x4_t hi = vcvt_f16_f32(an_float(vget_high_u16(l)) * (1.f/c.max_value));
                    vst1q_f16(d+x, vcombine_f16(lo,hi));
                    continue;
                }
                uint16x8x2_t lr = an_chroma(uv, sc, w, h, x, y, c);
                uint16x8x2_t p = vuzpq_u16(lr.val[0],lr.val[1]);
                an_decode(vget_low_u16(l),vget_low_u16(p.val[0]),vget_low_u16(p.val[1]),d+x*t.step,t,c);
                an_decode(vget_high_u16(l),vget_high_u16(p.val[0]),vget_high_u16(p.val[1]),d+(x+4)*t.step,t,c);
            }
        }
    });
}

static inline uint16x4_t an_quant(float32x4_t x, float max_value)
{
    return vqmovn_u32(vcvtnq_u32_f32(vminq_f32(x, vdupq_n_f32(max_value))));
}

static inline uint16x4_t an_encode(const float16_t *p, struct an_tensor t, struct an_color c,
                                  float32x4_t *du, float32x4_t *dv)
{
    float32x4_t r = an_read(p,t.step), g = an_read(p+t.plane,t.step);
    float32x4_t b = an_read(p+2*t.plane,t.step);
    float32x4_t l = g + (r-g)*c.kr + (b-g)*c.kb;
    *du = (b-l)*(c.crange/(2-2*c.kb));
    *dv = (r-l)*(c.crange/(2-2*c.kr));
    return an_quant(l*c.yrange + c.black,c.max_value);
}

// 4:2:0: centered samples average pairs. Horizontally co-sited samples
// use the previous odd, current even and next odd in a 1:2:1 filter.
static inline float32x4_t an_reduce(float32x4_t a, float32x4_t b, bool left, float *last)
{
    if (!left) return vpaddq_f32(a,b)*0.5f;
    float32x4_t even = vuzp1q_f32(a,b), odd = vuzp2q_f32(a,b);
    float32x4_t prev = vextq_f32(vdupq_n_f32(*last), odd, 3);
    *last = odd[3];
    return even*0.5f + (odd+prev)*0.25f;
}

static void an_pack_rgb(const float16_t *src, struct an_tensor t, CVPixelBufferRef dst,
                        struct an_color c)
{
    int w = (int)CVPixelBufferGetWidth(dst), h = (int)CVPixelBufferGetHeight(dst);
    uint8_t *y0 = CVPixelBufferGetBaseAddressOfPlane(dst,0);
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(dst,1);
    size_t sy = CVPixelBufferGetBytesPerRowOfPlane(dst,0);
    size_t sc = CVPixelBufferGetBytesPerRowOfPlane(dst,1);
    an_rows(h, ^(int start, int end) {
        for (int y = start; y < end; y += 2) {
            float prev_u = 0, prev_v = 0;
            for (int x = 0; x < w; x += 8) {
                float32x4_t u[4], v[4];
                for (int j = 0; j < 2; j++) {
                    const float16_t *p = src + (y+j)*t.row + x*t.step;
                    uint16x4_t l = an_encode(p,t,c,&u[2*j],&v[2*j]);
                    uint16x4_t r = an_encode(p+4*t.step,t,c,&u[2*j+1],&v[2*j+1]);
                    an_store(y0 + (y+j)*sy, x, c.ten, vcombine_u16(l,r));
                }
                if (!c.top) {
                    for (int j = 0; j < 2; j++) {
                        u[j] = (u[j]+u[j+2])*0.5f;
                        v[j] = (v[j]+v[j+2])*0.5f;
                    }
                }
                if (!x) { prev_u = u[0][0]; prev_v = v[0][0]; }
                float32x4_t cb = an_reduce(u[0],u[1],c.left,&prev_u) + c.mid;
                float32x4_t cr = an_reduce(v[0],v[1],c.left,&prev_v) + c.mid;
                uint16x4x2_t pair = vzip_u16(an_quant(cb,c.max_value), an_quant(cr,c.max_value));
                an_store(uv + (y/2)*sc, x, c.ten, vcombine_u16(pair.val[0],pair.val[1]));
            }
        }
    });
}

static void an_pack_luma(CVPixelBufferRef src, CVPixelBufferRef luma, CVPixelBufferRef dst,
                         struct an_color c)
{
    int w = (int)CVPixelBufferGetWidth(src), h = (int)CVPixelBufferGetHeight(src);
    const uint8_t *in = CVPixelBufferGetBaseAddress(luma);
    const uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(src,1);
    uint8_t *dy = CVPixelBufferGetBaseAddressOfPlane(dst,0);
    uint8_t *dc = CVPixelBufferGetBaseAddressOfPlane(dst,1);
    size_t pitch = CVPixelBufferGetBytesPerRow(luma);
    size_t sc = CVPixelBufferGetBytesPerRowOfPlane(src,1);
    size_t sy = CVPixelBufferGetBytesPerRowOfPlane(dst,0);
    size_t sd = CVPixelBufferGetBytesPerRowOfPlane(dst,1);
    an_rows(h, ^(int start, int end) {
        for (int y = start; y < end; y++) {
            for (int j = 2*y; j < 2*y+2; j++) {
                const float16_t *line = (const float16_t *)(in + j*pitch);
                for (int x = 0; x < 2*w; x += 8) {
                    float32x4_t a = an_clip(vcvt_f32_f16(vld1_f16(line+x)));
                    float32x4_t b = an_clip(vcvt_f32_f16(vld1_f16(line+x+4)));
                    an_store(dy + j*sy, x, c.ten,
                        vcombine_u16(an_quant(a*c.max_value,c.max_value), an_quant(b*c.max_value,c.max_value)));
                }
            }
            for (int x = 0; x < w; x += 8) {
                uint16x8x2_t lr = an_chroma(uv,sc,w,h,x,y,c);
                an_store(dc + y*sd, 2*x, c.ten, vrshrq_n_u16(lr.val[0],4));
                an_store(dc + y*sd, 2*x+8, c.ten, vrshrq_n_u16(lr.val[1],4));
            }
        }
    });
}

API_AVAILABLE(macos(14.0), ios(17.0), tvos(17.0))
static bool an_infer(struct aroha_neural *ctx, CVPixelBufferRef src, CVPixelBufferRef dst, struct an_color c)
{
    __block bool input_ok = false;
    if (ctx->rgb) {
        [ctx->rgb getMutableBytesWithHandler:^(void *bytes, NSInteger size, NSArray<NSNumber *> *strides) {
            struct an_tensor t;
            if (bytes && an_layout(ctx->rgb,strides,size,ctx->w,ctx->h,&t)) {
                an_prepare(src,bytes,t,c);
                input_ok = true;
            }
        }];
    } else {
        if (CVPixelBufferLockBaseAddress(ctx->luma,0)) return false;
        float16_t *data = CVPixelBufferGetBaseAddress(ctx->luma);
        if (data) {
            struct an_tensor t = {0, CVPixelBufferGetBytesPerRow(ctx->luma)/2, 1};
            an_prepare(src,data,t,c);
            input_ok = true;
        }
        CVPixelBufferUnlockBaseAddress(ctx->luma,0);
    }
    if (!input_ok) return false;
    id<MLFeatureProvider> result = [ctx->model predictionFromFeatures:ctx->provider error:NULL];
    MLFeatureValue *value = [result featureValueForName:@"upscaled"];
    if (ctx->rgb) {
        if (value.type != MLFeatureTypeMultiArray) return false;
        MLMultiArray *rgb = value.multiArrayValue;
        __block bool packed = false;
        [rgb getBytesWithHandler:^(const void *bytes, NSInteger size) {
            struct an_tensor t;
            if (bytes && an_layout(rgb,rgb.strides,size,2*ctx->w,2*ctx->h,&t)) {
                an_pack_rgb(bytes,t,dst,c);
                packed = true;
            }
        }];
        return packed;
    }
    if (value.type != MLFeatureTypeImage) return false;
    CVPixelBufferRef y = value.imageBufferValue;
    if (!y || CVPixelBufferGetPixelFormatType(y) != kCVPixelFormatType_OneComponent16Half ||
        CVPixelBufferGetWidth(y) != (size_t)(2*ctx->w) || CVPixelBufferGetHeight(y) != (size_t)(2*ctx->h) ||
        CVPixelBufferLockBaseAddress(y,kCVPixelBufferLock_ReadOnly)) return false;
    bool ok = CVPixelBufferGetBaseAddress(y) != NULL;
    if (ok) an_pack_luma(src,y,dst,c);
    CVPixelBufferUnlockBaseAddress(y,kCVPixelBufferLock_ReadOnly);
    return ok;
}

static inline CVPixelBufferRef aroha_neural_render(struct aroha_neural *ctx, CVPixelBufferRef src,
                                                   bool bt601, int chroma)
{
    if (!ctx || !src || CVPixelBufferGetWidth(src) != (size_t)ctx->w || CVPixelBufferGetHeight(src) != (size_t)ctx->h ||
        CVPixelBufferGetPlaneCount(src) != 2 || CVPixelBufferGetWidthOfPlane(src,1) != (size_t)(ctx->w/2) ||
        CVPixelBufferGetHeightOfPlane(src,1) != (size_t)(ctx->h/2)) return NULL;
    OSType format = CVPixelBufferGetPixelFormatType(src);
    bool ten = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
               format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    bool full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    if (!ten && !full && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) return NULL;
    float max_value = ten ? 1023 : 255, unit = ten ? 4 : 1;
    struct an_color c = {
        .ten=ten, .left=chroma==1 || chroma==3, .top=chroma==3,
        .max_value=max_value, .black=full ? 0 : 16*unit, .mid=128*unit,
        .yrange=full ? max_value : 219*unit, .crange=full ? max_value : 224*unit,
        .kr=bt601 ? 0.299f : 0.2126f, .kb=bt601 ? 0.114f : 0.0722f,
    };
    @autoreleasepool {
        CVPixelBufferRef out = NULL;
        bool input_locked = false, output_locked = false, ok = false;
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        @try {
            out = an_alloc(ctx,format);
            input_locked = out && CVPixelBufferLockBaseAddress(src,kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess;
            output_locked = input_locked && CVPixelBufferLockBaseAddress(out,0) == kCVReturnSuccess;
            if (output_locked && CVPixelBufferGetBaseAddressOfPlane(src,0) &&
                CVPixelBufferGetBaseAddressOfPlane(src,1) && CVPixelBufferGetBaseAddressOfPlane(out,0) &&
                CVPixelBufferGetBaseAddressOfPlane(out,1)) {
                if (@available(macOS 14.0, iOS 17.0, tvOS 17.0, *)) ok = an_infer(ctx,src,out,c);
            }
        } @catch (NSException *exception) {
            ok = false;
        }
        if (output_locked) CVPixelBufferUnlockBaseAddress(out,0);
        if (input_locked) CVPixelBufferUnlockBaseAddress(src,kCVPixelBufferLock_ReadOnly);
        if (!ok) {
            if (out) CVPixelBufferRelease(out);
            return NULL;
        }
        double elapsed_ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) * 1e-6;
        // Sample 0 includes one-time ANE execution plan warm-up; sample 1+ reflects steady-state device speed.
        if (ctx->samples == 1) {
            ctx->warm_ms = elapsed_ms;
            ctx->ema_ms = elapsed_ms;
        } else if (ctx->samples > 1) {
            ctx->ema_ms = ctx->ema_ms * 0.85 + elapsed_ms * 0.15;
        }
        ctx->samples++;
        return out;
    }
}

#else
static inline struct aroha_neural *aroha_neural_create(int style, int width, int height) { (void)style; (void)width; (void)height; return NULL; }
static inline CVPixelBufferRef aroha_neural_render(struct aroha_neural *ctx, CVPixelBufferRef src, bool bt601,
                                                   int chroma) { (void)ctx; (void)src; (void)bt601; (void)chroma; return NULL; }
static inline bool aroha_neural_fits_fps(const struct aroha_neural *ctx, double nominal_fps,
                                         bool currently_active) { (void)ctx; (void)nominal_fps; (void)currently_active; return false; }
static inline void aroha_neural_destroy(struct aroha_neural *ctx) { (void)ctx; }
#endif
