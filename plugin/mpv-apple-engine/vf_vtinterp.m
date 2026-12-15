/*
 * Aroha: frame interpolation with Apple's VideoToolbox frame processors.
 *
 *   --vf=@interp:vtinterp=fps=59.94
 *   --vf=@interp:vtinterp=fps=47.952047952:cadence=2
 *
 * Takes VideoToolbox (hwdec) frames as they are, zero-copy, and outputs frames on a fixed grid of `fps` per second.
 * A grid point that lands on a source frame reuses it; every other one is synthesized from the surrounding pair.
 * Exact 2x / 4x use VTLowLatencyFrameInterpolation, any other ratio (24 -> 59.94 = 2.5x) VTFrameRateConversion.
 * Scene cuts (large combined Y + CbCr change) repeat the previous source frame until the next frame instead of synthesizing.
 * Frames it can't take (software decode, > 1080p for the low-latency processor, Dolby Vision) pass through unchanged.
 *
 * vf-metadata/<label>: aroha-mode (ll|frc|off), aroha-ms (mean processor ms per source pair), aroha-last-ms,
 * aroha-synth (frames synthesized), aroha-fail, aroha-reason (why it is off).
 *
 * This file is GPL-3.0-or-later, as the rest of the Aroha fork of Plezy.
 */

#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>

#include <math.h>
#include <libavutil/buffer.h>

#include "common/common.h"
#include "common/msg.h"
#include "common/tags.h"
#include "filters/filter.h"
#include "filters/filter_internal.h"
#include "filters/user_filters.h"
#include "options/m_option.h"
#include "osdep/timer.h"
#include "video/img_format.h"
#include "video/mp_image.h"

struct f_opts {
    int cadence;
    double fps;
    double scene;
};

#define OPT_BASE_STRUCT struct f_opts
static const struct m_option f_opts_list[] = {
    {"fps", OPT_DOUBLE(fps), M_RANGE(1, 1000)},
    {"scene", OPT_DOUBLE(scene), M_RANGE(0, 255)},
    {"cadence", OPT_CHOICE(cadence, {"0", 0}, {"2", 2})},
    {0}
};

static const struct f_opts f_opts_def = {
    .fps = 60,
    .scene = 20,
};

#define MAX_OUT 16

struct priv {
    struct f_opts *opts;

    struct mp_image *prev;
    double anchor;          // pts of grid point 0
    int64_t next_k;         // next grid point to emit
    struct mp_image *out[MAX_OUT];
    int num_out;
    bool eof_pending;

    // VideoToolbox state, created for the first pair and again when the size or ratio changes.
    id proc;
    int cfg_w, cfg_h, cfg_n;
    bool low_latency;
    NSArray *src_formats;   // pixel formats the processor accepts
    OSType src_fmt, dst_fmt;
    CVPixelBufferPoolRef in_pool, out_pool, back_pool;
    OSType back_fmt;
    VTPixelTransferSessionRef xfer;
    // Hold one prepared B only until the immediately following pair.
    CVPixelBufferRef prepared;
    double prepared_pts;

    bool off;
    char reason[80];
    double ms_avg, ms_last;
    int64_t synth, fails, stills;
};

static double now_ms(void)
{
    return mp_time_ns() / 1e6;
}

static void release_pb(void *arg)
{
    CVPixelBufferRelease((CVPixelBufferRef)arg);
}

static void reset_history(struct priv *p)
{
    if (p->prepared)
        CVPixelBufferRelease(p->prepared);
    p->prepared = NULL;
}

static void session_end(struct priv *p)
{
    reset_history(p);
    if (p->proc) {
        if (@available(macOS 26.0, *))
            [(VTFrameProcessor *)p->proc endSession];
        [p->proc release];
        p->proc = nil;
    }
    [p->src_formats release];
    p->src_formats = nil;
    if (p->in_pool) CVPixelBufferPoolRelease(p->in_pool);
    if (p->out_pool) CVPixelBufferPoolRelease(p->out_pool);
    if (p->back_pool) CVPixelBufferPoolRelease(p->back_pool);
    p->in_pool = p->out_pool = p->back_pool = NULL;
    if (p->xfer) {
        VTPixelTransferSessionInvalidate(p->xfer);
        CFRelease(p->xfer);
        p->xfer = NULL;
    }
    p->cfg_w = p->cfg_h = p->cfg_n = 0;
}

static void turn_off(struct mp_filter *f, const char *why)
{
    struct priv *p = f->priv;
    if (!p->off)
        MP_WARN(f, "interpolation off: %s\n", why);
    p->off = true;
    snprintf(p->reason, sizeof(p->reason), "%s", why);
}

static OSType first_format(NSDictionary *attrs)
{
    id v = attrs[(id)kCVPixelBufferPixelFormatTypeKey];
    if ([v isKindOfClass:[NSArray class]])
        v = [(NSArray *)v firstObject];
    return [v unsignedIntValue];
}

static NSArray *all_formats(NSDictionary *attrs)
{
    id v = attrs[(id)kCVPixelBufferPixelFormatTypeKey];
    if ([v isKindOfClass:[NSArray class]])
        return v;
    return v ? @[v] : @[];
}

static CVPixelBufferPoolRef make_pool(OSType fmt, int w, int h)
{
    NSDictionary *a = @{(id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
                        (id)kCVPixelBufferWidthKey: @(w),
                        (id)kCVPixelBufferHeightKey: @(h),
                        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                        (id)kCVPixelBufferMetalCompatibilityKey: @YES};
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, (CFDictionaryRef)a, &pool);
    return pool;
}

static CVPixelBufferPoolRef make_attr_pool(NSDictionary *attrs, int w, int h)
{
    NSMutableDictionary *a = [[attrs mutableCopy] autorelease];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    if (!a[(id)kCVPixelBufferIOSurfacePropertiesKey])
        a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, (CFDictionaryRef)a, &pool);
    return pool;
}

// (Re)creates the processor for w x h at `ratio` output frames per source frame.
static bool session_ensure(struct mp_filter *f, int w, int h, double ratio, OSType back_fmt, int locked)
{
    struct priv *p = f->priv;
    bool ll = p->opts->cadence ? locked != 0 : fabs(ratio - 2) < 0.01 || fabs(ratio - 4) < 0.01;
    int n = ll ? (locked ? locked : (int)lround(ratio)) - 1 : 0;
    if (p->proc && p->cfg_w == w && p->cfg_h == h && p->low_latency == ll && p->cfg_n == n && p->back_fmt == back_fmt)
        return true;
    session_end(p);
    if (@available(macOS 26.0, *)) {
        id cfg = nil;
        if (ll && VTLowLatencyFrameInterpolationConfiguration.isSupported && w <= 1920 && h <= 1080) {
            cfg = [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:w frameHeight:h
                                                                 numberOfInterpolatedFrames:n];
        } else {
            ll = false;
            n = 0;
            if (!VTFrameRateConversionConfiguration.isSupported) {
                turn_off(f, "unsupported");
                return false;
            }
            cfg = [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:w frameHeight:h usePrecomputedFlow:NO
                       qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
                       revision:VTFrameRateConversionConfiguration.defaultRevision];
        }
        if (!cfg) {
            turn_off(f, "config");
            return false;
        }
        VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
        NSError *err = nil;
        if (![proc startSessionWithConfiguration:cfg error:&err]) {
            MP_ERR(f, "session: %s\n", err ? [[err description] UTF8String] : "?");
            [proc release];
            [cfg release];
            turn_off(f, "session");
            return false;
        }
        NSDictionary *sa = [cfg sourcePixelBufferAttributes], *da = [cfg destinationPixelBufferAttributes];
        p->proc = proc;
        p->src_formats = [all_formats(sa) retain];
        p->src_fmt = first_format(sa);
        p->dst_fmt = first_format(da);
        p->in_pool = make_attr_pool(sa, w, h);
        p->out_pool = make_attr_pool(da, w, h);
        p->back_fmt = back_fmt;
        if (p->dst_fmt != back_fmt)
            p->back_pool = make_pool(back_fmt, w, h);
        VTPixelTransferSessionCreate(NULL, &p->xfer);
        p->cfg_w = w;
        p->cfg_h = h;
        p->cfg_n = n;
        p->low_latency = ll;
        [cfg release];
        MP_VERBOSE(f, "%s %dx%d ratio %.3f\n", ll ? "low-latency" : "frame-rate-conversion", w, h, ratio);
        if (!p->in_pool || !p->out_pool || !p->xfer || (p->dst_fmt != back_fmt && !p->back_pool)) {
            session_end(p);
            return false;
        }
        return true;
    }
    turn_off(f, "macOS 26 required");
    return false;
}

static bool is_8bit_biplanar(OSType fmt)
{
    return fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
           fmt == kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_422YpCbCr8BiPlanarFullRange ||
           fmt == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange;
}

static bool is_10bit_biplanar(OSType fmt)
{
    return fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
           fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange ||
           fmt == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange;
}

typedef uint8_t byte16 __attribute__((ext_vector_type(16)));
typedef uint16_t word16 __attribute__((ext_vector_type(16)));

static inline byte16 samples16(const uint8_t *row, int x, bool wide)
{
    if (wide) {
        word16 v;
        memcpy(&v, row + 2 * x, sizeof(v));
        return __builtin_convertvector(v >> 8, byte16);
    }
    byte16 v;
    memcpy(&v, row + x, sizeof(v));
    return v;
}

// Only inspect low-difference candidates in detail. Test every sample: a mouth
// or eyelid can move entirely between the points of the sparse scene grid.
static bool quiet_plane(CVPixelBufferRef a, CVPixelBufferRef b, size_t plane, bool wide)
{
    const uint8_t *pa = CVPixelBufferGetBaseAddressOfPlane(a, plane);
    const uint8_t *pb = CVPixelBufferGetBaseAddressOfPlane(b, plane);
    size_t sa = CVPixelBufferGetBytesPerRowOfPlane(a, plane);
    size_t sb = CVPixelBufferGetBytesPerRowOfPlane(b, plane);
    int w = CVPixelBufferGetWidthOfPlane(a, plane) * (plane ? 2 : 1);
    int h = CVPixelBufferGetHeightOfPlane(a, plane);
    if (!pa || !pb || w < 16 || !h)
        return false;

    // Check 16x16 luma and 16x8 interleaved chroma blocks at 8-bit scale.
    int block = plane ? 8 : 16;
    for (int y = 0; y < h; y += block) {
        int rows = MPMIN(block, h - y);
        for (int left = 0; left < w; left += 16) {
            int x = MPMIN(left, w - 16);
            word16 sum = {0};
            byte16 peak = {0};
            for (int r = y; r < y + rows; r++) {
                byte16 u = samples16(pa + r * sa, x, wide);
                byte16 v = samples16(pb + r * sb, x, wide);
                byte16 d = __builtin_elementwise_max(u, v) - __builtin_elementwise_min(u, v);
                peak = __builtin_elementwise_max(peak, d);
                sum += __builtin_convertvector(d, word16);
            }
            if (__builtin_reduce_max(peak) > 24 || __builtin_reduce_add(sum) > rows * 16 * 2)
                return false;
        }
    }
    return true;
}

// Combined mean absolute Y luma + CbCr chroma difference on a sparse grid.
static double scene_diff(CVPixelBufferRef a, CVPixelBufferRef b, bool *still)
{
    *still = false;
    OSType fa = CVPixelBufferGetPixelFormatType(a);
    OSType fb = CVPixelBufferGetPixelFormatType(b);
    bool wide_a = is_10bit_biplanar(fa);
    bool wide_b = is_10bit_biplanar(fb);
    if ((!wide_a && !is_8bit_biplanar(fa)) || (!wide_b && !is_8bit_biplanar(fb)))
        return 0;
    if (CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return 0;
    if (CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
        return 0;
    }
    const uint8_t *pa0 = CVPixelBufferGetBaseAddressOfPlane(a, 0);
    const uint8_t *pb0 = CVPixelBufferGetBaseAddressOfPlane(b, 0);
    size_t sa0 = CVPixelBufferGetBytesPerRowOfPlane(a, 0);
    size_t sb0 = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    int wa0 = (int)CVPixelBufferGetWidthOfPlane(a, 0);
    int ha0 = (int)CVPixelBufferGetHeightOfPlane(a, 0);
    int wb0 = (int)CVPixelBufferGetWidthOfPlane(b, 0);
    int hb0 = (int)CVPixelBufferGetHeightOfPlane(b, 0);
    int w0 = wa0 < wb0 ? wa0 : wb0;
    int h0 = ha0 < hb0 ? ha0 : hb0;
    long y_sum = 0, y_n = 0;
    if (pa0 && pb0) {
        for (int y = 0; y < h0; y += 16) {
            for (int x = 0; x < w0; x += 16) {
                int va = wide_a ? ((const uint16_t *)(pa0 + y * sa0))[x] >> 8 : pa0[y * sa0 + x];
                int vb = wide_b ? ((const uint16_t *)(pb0 + y * sb0))[x] >> 8 : pb0[y * sb0 + x];
                y_sum += abs(va - vb);
                y_n++;
            }
        }
    }
    long c_sum = 0, c_n = 0;
    if (CVPixelBufferGetPlaneCount(a) >= 2 && CVPixelBufferGetPlaneCount(b) >= 2) {
        const uint8_t *pa1 = CVPixelBufferGetBaseAddressOfPlane(a, 1);
        const uint8_t *pb1 = CVPixelBufferGetBaseAddressOfPlane(b, 1);
        size_t sa1 = CVPixelBufferGetBytesPerRowOfPlane(a, 1);
        size_t sb1 = CVPixelBufferGetBytesPerRowOfPlane(b, 1);
        int wa1 = (int)CVPixelBufferGetWidthOfPlane(a, 1);
        int ha1 = (int)CVPixelBufferGetHeightOfPlane(a, 1);
        int wb1 = (int)CVPixelBufferGetWidthOfPlane(b, 1);
        int hb1 = (int)CVPixelBufferGetHeightOfPlane(b, 1);
        int w1 = wa1 < wb1 ? wa1 : wb1;
        int h1 = ha1 < hb1 ? ha1 : hb1;
        int step_x = (w0 > 0 && w1 > 0) ? (16 * w1 + w0 - 1) / w0 : 8;
        int step_y = (h0 > 0 && h1 > 0) ? (16 * h1 + h0 - 1) / h0 : 8;
        if (step_x < 1) step_x = 1;
        if (step_y < 1) step_y = 1;
        if (pa1 && pb1) {
            for (int y = 0; y < h1; y += step_y) {
                for (int x = 0; x < w1; x += step_x) {
                    int cba, cra, cbb, crb;
                    if (wide_a) {
                        const uint16_t *ra = (const uint16_t *)(pa1 + y * sa1);
                        cba = ra[2 * x] >> 8;
                        cra = ra[2 * x + 1] >> 8;
                    } else {
                        cba = pa1[y * sa1 + 2 * x];
                        cra = pa1[y * sa1 + 2 * x + 1];
                    }
                    if (wide_b) {
                        const uint16_t *rb = (const uint16_t *)(pb1 + y * sb1);
                        cbb = rb[2 * x] >> 8;
                        crb = rb[2 * x + 1] >> 8;
                    } else {
                        cbb = pb1[y * sb1 + 2 * x];
                        crb = pb1[y * sb1 + 2 * x + 1];
                    }
                    c_sum += abs(cba - cbb) + abs(cra - crb);
                    c_n += 2;
                }
            }
        }
    }
    double y_diff = y_n ? (double)y_sum / y_n : 0;
    double c_diff = c_n ? (double)c_sum / c_n : 0;
    if (fa == fb && y_n && c_n && y_diff < 0.9 && c_diff < 0.7 && wa0 == wb0 && ha0 == hb0 &&
        CVPixelBufferGetWidthOfPlane(a, 1) == CVPixelBufferGetWidthOfPlane(b, 1) &&
        CVPixelBufferGetHeightOfPlane(a, 1) == CVPixelBufferGetHeightOfPlane(b, 1)) {
        *still = quiet_plane(a, b, 0, wide_a) && quiet_plane(a, b, 1, wide_a);
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return y_diff + c_diff;
}

// A source buffer in a format the processor takes: the decoder's own when it fits, else a hardware conversion.
static CVPixelBufferRef source_buffer(struct priv *p, CVPixelBufferRef src)
{
    if ([p->src_formats containsObject:@(CVPixelBufferGetPixelFormatType(src))])
        return CVPixelBufferRetain(src);
    CVPixelBufferRef conv = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, p->in_pool, &conv);
    if (!conv)
        return NULL;
    CVBufferPropagateAttachments(src, conv);
    if (VTPixelTransferSessionTransferImage(p->xfer, src, conv) != noErr) {
        CVPixelBufferRelease(conv);
        return NULL;
    }
    return conv;
}

// Synthesizes `n` frames between a and b at `phases`. outs[] get retained buffers in the decoder's format.
static bool synthesize(struct mp_filter *f, CVPixelBufferRef a, CVPixelBufferRef b, double ta, double tb,
                       const float *phases, int n, CVPixelBufferRef *outs)
{
    struct priv *p = f->priv;
    bool ok = false;
    for (int i = 0; i < n; i++)
        outs[i] = NULL;
    if (@available(macOS 26.0, *)) {
        @autoreleasepool {
            // Every skipped pair clears prepared. Only a successful preceding
            // submission can supply A and allow sequential FRC cache reuse.
            bool continuous = p->prepared && p->prepared_pts == ta;
            CVPixelBufferRef sa = continuous ? CVPixelBufferRetain(p->prepared) : source_buffer(p, a);
            reset_history(p);
            CVPixelBufferRef sb = source_buffer(p, b);
            CVPixelBufferRef raw[MAX_OUT] = {0};
            NSMutableArray *dst = [NSMutableArray array];
            NSMutableArray *ph = [NSMutableArray array];
            ok = sa && sb;
            for (int i = 0; ok && i < n; i++) {
                CVPixelBufferPoolCreatePixelBuffer(NULL, p->out_pool, &raw[i]);
                if (!raw[i]) {
                    ok = false;
                    break;
                }
                CMTime t = CMTimeMakeWithSeconds(ta + phases[i] * (tb - ta), 90000);
                VTFrameProcessorFrame *fr = [[[VTFrameProcessorFrame alloc] initWithBuffer:raw[i]
                                                                      presentationTimeStamp:t] autorelease];
                if (!fr) {
                    ok = false;
                    break;
                }
                [dst addObject:fr];
                [ph addObject:@(phases[i])];
            }
            if (ok) {
                VTFrameProcessorFrame *fa = [[[VTFrameProcessorFrame alloc] initWithBuffer:sa
                                                presentationTimeStamp:CMTimeMakeWithSeconds(ta, 90000)] autorelease];
                VTFrameProcessorFrame *fb = [[[VTFrameProcessorFrame alloc] initWithBuffer:sb
                                                presentationTimeStamp:CMTimeMakeWithSeconds(tb, 90000)] autorelease];
                id params = nil;
                if (p->low_latency) {
                    params = [[[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fb previousFrame:fa
                                  interpolationPhase:ph destinationFrames:dst] autorelease];
                } else {
                    VTFrameRateConversionParametersSubmissionMode mode = continuous
                        ? VTFrameRateConversionParametersSubmissionModeSequential
                        : VTFrameRateConversionParametersSubmissionModeRandom;
                    params = [[[VTFrameRateConversionParameters alloc] initWithSourceFrame:fa nextFrame:fb opticalFlow:nil
                                  interpolationPhase:ph submissionMode:mode
                                  destinationFrames:dst] autorelease];
                }
                NSError *err = nil;
                ok = fa && fb && params && [(VTFrameProcessor *)p->proc processWithParameters:params error:&err];
                if (!ok && err)
                    MP_WARN(f, "process: %s\n", [[err description] UTF8String]);
            }
            for (int i = 0; i < n; i++) {
                if (!ok || !raw[i]) {
                    if (raw[i]) CVPixelBufferRelease(raw[i]);
                    continue;
                }
                CVBufferPropagateAttachments(a, raw[i]);
                if (!p->back_pool) {
                    outs[i] = raw[i];
                    continue;
                }
                CVPixelBufferRef back = NULL;
                CVPixelBufferPoolCreatePixelBuffer(NULL, p->back_pool, &back);
                if (!back || VTPixelTransferSessionTransferImage(p->xfer, raw[i], back) != noErr) {
                    if (back) CVPixelBufferRelease(back);
                    ok = false;
                } else {
                    CVBufferPropagateAttachments(a, back);
                    outs[i] = back;
                }
                CVPixelBufferRelease(raw[i]);
            }
            if (sa) CVPixelBufferRelease(sa);
            if (ok) {
                p->prepared = sb; // transfer ownership; released on reuse, skip or teardown
                p->prepared_pts = tb;
            } else if (sb) {
                CVPixelBufferRelease(sb);
            }
        }
    }
    if (!ok) {
        for (int i = 0; i < n; i++) {
            if (outs[i]) CVPixelBufferRelease(outs[i]);
            outs[i] = NULL;
        }
    }
    return ok;
}

static void queue_out(struct priv *p, struct mp_image *img)
{
    if (!img)
        return;
    if (p->num_out >= MAX_OUT) {
        talloc_free(img);
        return;
    }
    // The VO needs the output grid rate even for held originals. Source
    // packet durations cannot distinguish a 24 fps frame from its 2x view.
    if (!p->off)
        img->nominal_fps = p->opts->fps;
    p->out[p->num_out++] = img;
}

static struct mp_image *ref_at(struct mp_image *src, double pts)
{
    struct mp_image *img = mp_image_new_ref(src);
    if (img)
        img->pts = pts;
    return img;
}

static struct mp_image *wrap(struct mp_image *tmpl, CVPixelBufferRef pb, double pts)
{
    struct mp_image *img = mp_image_new_custom_ref(tmpl, pb, release_pb);
    if (!img) {
        CVPixelBufferRelease(pb);
        return NULL;
    }
    img->planes[3] = (uint8_t *)pb;
    if (tmpl->hwctx)
        img->hwctx = av_buffer_ref(tmpl->hwctx);
    img->pts = pts;
    return img;
}

static bool usable(struct mp_image *img)
{
    return img->imgfmt == IMGFMT_VIDEOTOOLBOX && img->planes[3] && !img->dovi && img->pts != MP_NOPTS_VALUE;
}

// Emits every grid point in [a, b) of the pair (prev, cur); cur becomes prev.
static void handle_pair(struct mp_filter *f, struct mp_image *cur)
{
    struct priv *p = f->priv;
    struct mp_image *a = p->prev;
    double ta = a->pts, tb = cur->pts, dt = tb - ta;
    double T = 1.0 / p->opts->fps;

    // During exact seeks the decoder can emit only sparse reference pictures.
    // Pass them on for mpv's own discard/backstep logic, never interpolate the
    // gaps. Start a fresh grid at the first potentially visible original.
    if (a->seek_preroll || cur->seek_preroll) {
        queue_out(p, ref_at(a, ta));
        p->anchor = tb;
        p->next_k = 0;
        reset_history(p);
        return;
    }

    CVPixelBufferRef pa = (CVPixelBufferRef)a->planes[3], pb = (CVPixelBufferRef)cur->planes[3];
    if (!(dt > 0) || dt > 0.5 || a->w != cur->w || a->h != cur->h ||
        CVPixelBufferGetPixelFormatType(pa) != CVPixelBufferGetPixelFormatType(pb)) {
        // Discontinuity: show a once at its own time and restart the grid at cur.
        if (p->anchor + p->next_k * T <= ta + 1e-6)
            queue_out(p, ref_at(a, ta));
        p->anchor = tb;
        p->next_k = 0;
        reset_history(p);
        return;
    }

    double ratio = dt / T;
    if (ratio < 1.01) {
        // Source already at or above the target rate: pass through.
        if (p->anchor + p->next_k * T <= ta + 1e-6)
            queue_out(p, ref_at(a, ta));
        p->anchor = tb;
        p->next_k = 0;
        reset_history(p);
        return;
    }

    float phases[MAX_OUT];
    double times[MAX_OUT];
    int n_synth = 0;
    struct mp_image *plan[MAX_OUT] = {0}; // source refs, NULL = synthesized slot
    int n = 0;
    bool still;
    bool scene = scene_diff(pa, pb, &still) > p->opts->scene;
    if (still)
        p->stills++;

    // Match BOTH endpoints against the clock. Cumulative drift / rate changes
    // must leave the low-latency path even if each local dt looks plausible.
    int mult = p->opts->cadence;
    double t0_grid = p->anchor + p->next_k * T;
    const double tolerance = fmin(0.0011, T * 0.12);
    int locked = mult == 2 &&
                 fabs(dt - mult * T) <= tolerance &&
                 fabs(t0_grid - ta) <= tolerance &&
                 fabs(t0_grid + mult * T - tb) <= tolerance ? mult : 0;
    for (; n < MAX_OUT; p->next_k++) {
        double t = p->anchor + p->next_k * T;
        double ph = locked ? (double)n / locked : (t - ta) / dt;
        if (ph >= 0.98)
            break;
        if (ph < -0.02) // grid behind this pair (after a rate change): skip
            continue;
        if (scene || still || ph <= 0.02) {
            // On a scene cut, strictly hold `a` for all grid points in [ta, tb) so `cur` starts cleanly at tb.
            plan[n] = a;
            times[n++] = t;
            continue;
        }
        phases[n_synth++] = (float)ph;
        plan[n] = NULL;
        times[n++] = t;
    }
    if (!n_synth)
        reset_history(p);

    CVPixelBufferRef outs[MAX_OUT] = {0};
    bool ok = true;
    if (n_synth) {
        ok = session_ensure(f, a->w, a->h, ratio, CVPixelBufferGetPixelFormatType(pa), locked);
        if (ok && p->low_latency && n_synth != p->cfg_n)
            ok = false; // grid drifted off exact 2x/4x for this pair
        if (ok) {
            double t0 = now_ms();
            ok = synthesize(f, pa, pb, ta, tb, phases, n_synth, outs);
            double ms = now_ms() - t0;
            p->ms_last = ms;
            p->ms_avg = p->ms_avg ? p->ms_avg * 0.9 + ms * 0.1 : ms;
        }
        if (!ok) {
            p->fails++;
            reset_history(p);
        }
    }
    int si = 0;
    for (int i = 0; i < n; i++) {
        if (plan[i]) {
            queue_out(p, ref_at(plan[i], times[i]));
        } else if (ok && outs[si]) {
            queue_out(p, wrap(a, outs[si], times[i]));
            outs[si] = NULL;
            p->synth++;
            si++;
        } else {
            queue_out(p, ref_at(a, times[i]));
            si++;
        }
    }
}

static void f_process(struct mp_filter *f)
{
    struct priv *p = f->priv;

    if (!mp_pin_in_needs_data(f->ppins[1]))
        return;

    if (p->num_out) {
        struct mp_image *img = p->out[0];
        MP_TARRAY_REMOVE_AT(p->out, p->num_out, 0);
        mp_pin_in_write(f->ppins[1], MAKE_FRAME(MP_FRAME_VIDEO, img));
        if (p->num_out || p->eof_pending)
            mp_filter_internal_mark_progress(f);
        return;
    }
    if (p->eof_pending) {
        p->eof_pending = false;
        mp_pin_in_write(f->ppins[1], MP_EOF_FRAME);
        return;
    }

    struct mp_frame frame = mp_pin_out_read(f->ppins[0]);
    if (frame.type == MP_FRAME_NONE)
        return;

    if (frame.type == MP_FRAME_EOF) {
        reset_history(p);
        if (p->prev) {
            double T = 1.0 / p->opts->fps;
            // Keep the final original even if quantization put it just before
            // the last grid point. No invented neighbor at EOF.
            double tail = p->anchor + p->next_k * T;
            if (p->opts->cadence && fabs(tail - p->prev->pts) <= fmin(0.0011, T * 0.12))
                queue_out(p, ref_at(p->prev, tail));
            else if (tail <= p->prev->pts + 1e-6)
                queue_out(p, ref_at(p->prev, p->prev->pts));
            TA_FREEP(&p->prev);
        }
        p->next_k = 0;
        p->eof_pending = true;
        mp_filter_internal_mark_progress(f);
        return;
    }

    if (frame.type != MP_FRAME_VIDEO) {
        mp_pin_in_write(f->ppins[1], frame);
        return;
    }

    struct mp_image *cur = frame.data;
    if (p->off || !usable(cur)) {
        if (p->prev) {
            double T = 1.0 / p->opts->fps;
            if (p->anchor + p->next_k * T <= p->prev->pts + 1e-6)
                queue_out(p, ref_at(p->prev, p->prev->pts));
            TA_FREEP(&p->prev);
            p->next_k = 0;
        }
        if (!p->off && !usable(cur))
            snprintf(p->reason, sizeof(p->reason), "%s", cur->imgfmt != IMGFMT_VIDEOTOOLBOX ? "not-hwdec" : "frame");
        reset_history(p);
        queue_out(p, cur);
        mp_filter_internal_mark_progress(f);
        return;
    }
    p->reason[0] = '\0';

    if (!p->prev) {
        p->prev = cur;
        p->anchor = cur->pts;
        p->next_k = 0;
        mp_pin_out_request_data(f->ppins[0]);
        return;
    }

    handle_pair(f, cur);
    talloc_free(p->prev);
    p->prev = cur;
    if (p->num_out)
        mp_filter_internal_mark_progress(f);
    else
        mp_pin_out_request_data(f->ppins[0]);
}

static void f_reset(struct mp_filter *f)
{
    struct priv *p = f->priv;
    TA_FREEP(&p->prev);
    for (int i = 0; i < p->num_out; i++)
        talloc_free(p->out[i]);
    p->num_out = 0;
    p->next_k = 0;
    p->eof_pending = false;
    reset_history(p);
}

static void f_destroy(struct mp_filter *f)
{
    struct priv *p = f->priv;
    f_reset(f);
    session_end(p);
}

static bool f_command(struct mp_filter *f, struct mp_filter_command *cmd)
{
    struct priv *p = f->priv;
    if (cmd->type != MP_FILTER_COMMAND_GET_META)
        return false;
    struct mp_tags *t = talloc_zero(NULL, struct mp_tags);
    const char *mode = p->off ? "off" : !p->proc ? "idle" : p->low_latency ? "ll" : "frc";
    mp_tags_set_str(t, "aroha-mode", mode);
    mp_tags_set_str(t, "aroha-ms", mp_tprintf(32, "%.2f", p->ms_avg));
    mp_tags_set_str(t, "aroha-last-ms", mp_tprintf(32, "%.2f", p->ms_last));
    mp_tags_set_str(t, "aroha-synth", mp_tprintf(32, "%lld", (long long)p->synth));
    mp_tags_set_str(t, "aroha-still", mp_tprintf(32, "%lld", (long long)p->stills));
    mp_tags_set_str(t, "aroha-fail", mp_tprintf(32, "%lld", (long long)p->fails));
    mp_tags_set_str(t, "aroha-fps", mp_tprintf(32, "%.3f", p->opts->fps));
    mp_tags_set_str(t, "aroha-reason", p->reason);
    *(struct mp_tags **)cmd->res = t;
    return true;
}

static const struct mp_filter_info filter = {
    .name = "vtinterp",
    .process = f_process,
    .reset = f_reset,
    .destroy = f_destroy,
    .command = f_command,
    .priv_size = sizeof(struct priv),
};

static struct mp_filter *f_create(struct mp_filter *parent, void *options)
{
    struct mp_filter *f = mp_filter_create(parent, &filter);
    if (!f) {
        talloc_free(options);
        return NULL;
    }
    mp_filter_add_pin(f, MP_PIN_IN, "in");
    mp_filter_add_pin(f, MP_PIN_OUT, "out");
    struct priv *p = f->priv;
    p->opts = talloc_steal(p, options);
    if (@available(macOS 26.0, *)) {
    } else {
        turn_off(f, "macOS 26 required");
    }
    return f;
}

const struct mp_user_filter_entry vf_vtinterp = {
    .desc = {
        .description = "Aroha: VideoToolbox frame interpolation",
        .name = "vtinterp",
        .priv_size = sizeof(OPT_BASE_STRUCT),
        .priv_defaults = &f_opts_def,
        .options = f_opts_list,
    },
    .create = f_create,
};
