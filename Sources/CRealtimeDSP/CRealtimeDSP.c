#include "CRealtimeDSP.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

struct A3DSPContext {
    A3FilterBank banks[A3_DSP_BANK_SLOTS];
    _Atomic uint32_t publishedBankIndex;
    _Atomic uint32_t publishedGeneration;
    _Atomic uint32_t consumedBankIndex;
    _Atomic uint32_t fadingOutBankIndex;
    _Atomic uint32_t consumedGeneration;

    _Atomic uint32_t targetABMode;
    _Atomic uint32_t loudnessAlignOn;
    _Atomic uint64_t sampleRateBits;

    _Atomic(const float *) injectBuffer;
    _Atomic uint64_t injectLength;
    _Atomic uint64_t injectCursor;
    _Atomic uint32_t injectChannels;
    _Atomic uint32_t injectLoop;
    _Atomic uint32_t injectActive;
    _Atomic uint32_t injectTargetActive;
    _Atomic uint32_t injectGeneration;
    _Atomic uint32_t injectCompleted;

    _Atomic uint64_t totalBuffers;
    _Atomic uint64_t nonZeroBuffers;
    _Atomic uint64_t consecutiveZeroBuffers;
    _Atomic uint32_t inputPeakBits;
    _Atomic uint32_t outputPeakBits;
    _Atomic uint32_t formatErrorCount;
    _Atomic uint32_t maxOutputPeakBits;
    _Atomic uint64_t clippedSampleCount;
    _Atomic uint32_t maxSlewRateBits;
    _Atomic uint64_t nonFiniteCount;

    double stateCurrent[2][A3_DSP_MAX_STAGES][2];
    double statePrevious[2][A3_DSP_MAX_STAGES][2];
    double abFadePos;
    double bankFadePos;
    double injectFadePos;
    double startupFadePos;
    double injSwitchFadePos;
    double activeSampleRate;
    double fadeStep;
    double injectFadeStep;
    double lastInjL;
    double lastInjR;
    double prevInjL;
    double prevInjR;
    double lastOutL;
    double lastOutR;
    bool hasLastOut;
    uint32_t localActiveSlot;
    uint32_t localPreviousSlot;
    uint32_t localGeneration;
    uint32_t localInjectGeneration;
};

static inline uint32_t float_to_bits(float v) { uint32_t b = 0; memcpy(&b, &v, 4); return b; }
static inline float bits_to_float(uint32_t b) { float v = 0.0f; memcpy(&v, &b, 4); return v; }
static inline uint64_t double_to_bits(double v) { uint64_t b = 0; memcpy(&b, &v, 8); return b; }
static inline double bits_to_double(uint64_t b) { double v = 48000.0; memcpy(&v, &b, 8); return v; }

static inline void atomic_max_float(_Atomic uint32_t *slot, float candidate) {
    if (!isfinite(candidate) || candidate <= 0.0f) return;
    uint32_t oldBits = atomic_load_explicit(slot, memory_order_relaxed);
    while (bits_to_float(oldBits) < candidate) {
        uint32_t newBits = float_to_bits(candidate);
        if (atomic_compare_exchange_weak_explicit(slot, &oldBits, newBits, memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

static inline double flush_denormal(double v) { return fabs(v) < 1e-30 ? 0.0 : v; }
static inline double sanitize_input(double x) { return isfinite(x) ? x : 0.0; }
static inline double raised_cosine(double pos) {
    if (pos <= 0.0) return 0.0;
    if (pos >= 1.0) return 1.0;
    return 0.5 * (1.0 - cos(M_PI * pos));
}

static inline double soft_limit(double x) {
    if (!isfinite(x)) return 0.0;
    const double th = 0.9660508789898134; // -0.3 dBFS
    double ax = fabs(x);
    if (ax <= th) return x;
    double limited = th + (1.0 - th) * tanh((ax - th) / (1.0 - th));
    return x >= 0.0 ? limited : -limited;
}

static inline bool is_valid_biquad(const A3BiquadCoeffs *c) {
    if (!isfinite(c->b0) || !isfinite(c->b1) || !isfinite(c->b2) ||
        !isfinite(c->a1) || !isfinite(c->a2)) {
        return false;
    }
    // Jury stability criterion for 2nd-order IIR: |a2| < 1 and |a1| < 1 + a2
    return (fabs(c->a2) < 0.9999999) && (fabs(c->a1) < (1.0 + c->a2 - 1e-9));
}

static inline double run_bank_sample(const A3FilterBank *bank, double st[A3_DSP_MAX_STAGES][2], double x) {
    uint32_t n = bank->stageCount > A3_DSP_MAX_STAGES ? A3_DSP_MAX_STAGES : bank->stageCount;
    double y = x;
    for (uint32_t s = 0; s < n; ++s) {
        const A3BiquadCoeffs *c = &bank->stages[s];
        double out = c->b0 * y + st[s][0];
        if (!isfinite(out) || fabs(out) > 1e6) {
            st[s][0] = 0.0;
            st[s][1] = 0.0;
            y = 0.0;
            continue;
        }
        st[s][0] = flush_denormal(c->b1 * y - c->a1 * out + st[s][1]);
        st[s][1] = flush_denormal(c->b2 * y - c->a2 * out);
        y = out;
    }
    return isfinite(y) ? y : 0.0;
}

A3DSPContext *a3_dsp_create(double sampleRate) {
    A3DSPContext *ctx = (A3DSPContext *)calloc(1, sizeof(A3DSPContext));
    if (!ctx) return NULL;
    double sr = (sampleRate > 0.0 && isfinite(sampleRate)) ? sampleRate : 48000.0;
    for (uint32_t i = 0; i < A3_DSP_BANK_SLOTS; ++i) {
        ctx->banks[i].makeupGainLinear = 1.0;
    }
    atomic_store_explicit(&ctx->fadingOutBankIndex, A3_DSP_INVALID_SLOT, memory_order_relaxed);
    atomic_store_explicit(&ctx->loudnessAlignOn, 1U, memory_order_relaxed);
    atomic_store_explicit(&ctx->sampleRateBits, double_to_bits(sr), memory_order_relaxed);
    ctx->bankFadePos = 1.0;
    ctx->injectFadePos = 0.0;
    ctx->startupFadePos = 0.0;
    ctx->injSwitchFadePos = 1.0;
    ctx->activeSampleRate = sr;
    ctx->fadeStep = 1.0 / (A3_DSP_CROSSFADE_SECONDS * sr);
    ctx->injectFadeStep = 1.0 / (A3_DSP_INJECT_RAMP_SECONDS * sr);
    ctx->localPreviousSlot = A3_DSP_INVALID_SLOT;
    ctx->hasLastOut = false;
    return ctx;
}

void a3_dsp_destroy(A3DSPContext *ctx) { free(ctx); }

void a3_dsp_set_sample_rate(A3DSPContext *ctx, double sampleRate) {
    if (ctx && sampleRate > 0.0 && isfinite(sampleRate)) {
        atomic_store_explicit(&ctx->sampleRateBits, double_to_bits(sampleRate), memory_order_release);
    }
}

void a3_dsp_reset_states(A3DSPContext *ctx) {
    if (!ctx) return;
    memset(ctx->stateCurrent, 0, sizeof(ctx->stateCurrent));
    memset(ctx->statePrevious, 0, sizeof(ctx->statePrevious));
    ctx->bankFadePos = 1.0;
    ctx->localPreviousSlot = A3_DSP_INVALID_SLOT;
    atomic_store_explicit(&ctx->fadingOutBankIndex, A3_DSP_INVALID_SLOT, memory_order_release);
    ctx->startupFadePos = 0.0;
    ctx->injectFadePos = 0.0;
    ctx->injSwitchFadePos = 1.0;
    ctx->lastInjL = 0.0;
    ctx->lastInjR = 0.0;
    ctx->prevInjL = 0.0;
    ctx->prevInjR = 0.0;
    ctx->lastOutL = 0.0;
    ctx->lastOutR = 0.0;
    ctx->hasLastOut = false;
}

bool a3_dsp_publish_bank(A3DSPContext *ctx, const A3FilterBank *bank) {
    if (!ctx || !bank) return false;
    uint32_t consumed = atomic_load_explicit(&ctx->consumedBankIndex, memory_order_acquire);
    uint32_t fading = atomic_load_explicit(&ctx->fadingOutBankIndex, memory_order_acquire);
    uint32_t published = atomic_load_explicit(&ctx->publishedBankIndex, memory_order_acquire);

    uint32_t chosen = A3_DSP_INVALID_SLOT;
    for (uint32_t slot = 0; slot < A3_DSP_BANK_SLOTS; ++slot) {
        if (slot != consumed && slot != fading && slot != published) {
            chosen = slot;
            break;
        }
    }
    if (chosen == A3_DSP_INVALID_SLOT) {
        return false;
    }

    A3FilterBank sanitized = *bank;
    if (sanitized.stageCount > A3_DSP_MAX_STAGES) {
        sanitized.stageCount = A3_DSP_MAX_STAGES;
    }
    for (uint32_t s = 0; s < sanitized.stageCount; ++s) {
        if (!is_valid_biquad(&sanitized.stages[s])) {
            sanitized.stages[s].b0 = 1.0;
            sanitized.stages[s].b1 = 0.0;
            sanitized.stages[s].b2 = 0.0;
            sanitized.stages[s].a1 = 0.0;
            sanitized.stages[s].a2 = 0.0;
        }
    }
    if (!(sanitized.makeupGainLinear > 0.0) || !isfinite(sanitized.makeupGainLinear)) {
        sanitized.makeupGainLinear = 1.0;
    }

    ctx->banks[chosen] = sanitized;
    atomic_store_explicit(&ctx->publishedBankIndex, chosen, memory_order_release);
    atomic_fetch_add_explicit(&ctx->publishedGeneration, 1U, memory_order_release);
    return true;
}

void a3_dsp_set_ab_mode(A3DSPContext *ctx, uint32_t mode) {
    if (ctx) atomic_store_explicit(&ctx->targetABMode, mode ? 1U : 0U, memory_order_release);
}

void a3_dsp_set_loudness_align(A3DSPContext *ctx, uint32_t enabled) {
    if (ctx) atomic_store_explicit(&ctx->loudnessAlignOn, enabled ? 1U : 0U, memory_order_release);
}

void a3_dsp_start_injection(
    A3DSPContext *ctx,
    const float *buffer,
    uint64_t frameCount,
    uint32_t channels,
    uint32_t loop
) {
    if (!ctx || !buffer) return;
    // Pause buffer reads during pointer/metadata update; audio thread holds lastInj smoothly without popping.
    atomic_store_explicit(&ctx->injectTargetActive, 0U, memory_order_release);
    atomic_store_explicit(&ctx->injectBuffer, buffer, memory_order_release);
    atomic_store_explicit(&ctx->injectLength, frameCount, memory_order_release);
    atomic_store_explicit(&ctx->injectCursor, 0ULL, memory_order_release);
    atomic_store_explicit(&ctx->injectChannels, channels == 2U ? 2U : 1U, memory_order_release);
    atomic_store_explicit(&ctx->injectLoop, loop ? 1U : 0U, memory_order_release);
    atomic_store_explicit(&ctx->injectCompleted, 0U, memory_order_release);
    atomic_fetch_add_explicit(&ctx->injectGeneration, 1U, memory_order_release);
    uint32_t active = frameCount > 0ULL ? 1U : 0U;
    atomic_store_explicit(&ctx->injectActive, active, memory_order_release);
    atomic_store_explicit(&ctx->injectTargetActive, active, memory_order_release);
}

void a3_dsp_stop_injection(A3DSPContext *ctx) {
    if (!ctx) return;
    // Request smooth 20 ms raised-cosine fade-out on audio thread (no abrupt step pop, no further buffer reads).
    atomic_store_explicit(&ctx->injectTargetActive, 0U, memory_order_release);
}

void a3_dsp_reset_telemetry(A3DSPContext *ctx) {
    if (!ctx) return;
    atomic_store_explicit(&ctx->totalBuffers, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&ctx->nonZeroBuffers, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&ctx->consecutiveZeroBuffers, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&ctx->inputPeakBits, 0U, memory_order_relaxed);
    atomic_store_explicit(&ctx->outputPeakBits, 0U, memory_order_relaxed);
    atomic_store_explicit(&ctx->formatErrorCount, 0U, memory_order_relaxed);
    atomic_store_explicit(&ctx->maxOutputPeakBits, 0U, memory_order_relaxed);
    atomic_store_explicit(&ctx->clippedSampleCount, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&ctx->maxSlewRateBits, 0U, memory_order_relaxed);
    atomic_store_explicit(&ctx->nonFiniteCount, 0ULL, memory_order_relaxed);
}

A3DSPTelemetry a3_dsp_read_telemetry(const A3DSPContext *ctx) {
    A3DSPTelemetry t;
    memset(&t, 0, sizeof(t));
    if (!ctx) return t;
    t.totalBuffers = atomic_load_explicit(&ctx->totalBuffers, memory_order_relaxed);
    t.nonZeroBuffers = atomic_load_explicit(&ctx->nonZeroBuffers, memory_order_relaxed);
    t.consecutiveZeroBuffers = atomic_load_explicit(&ctx->consecutiveZeroBuffers, memory_order_relaxed);
    t.inputPeak = bits_to_float(atomic_load_explicit(&ctx->inputPeakBits, memory_order_relaxed));
    t.outputPeak = bits_to_float(atomic_load_explicit(&ctx->outputPeakBits, memory_order_relaxed));
    t.publishedGeneration = atomic_load_explicit(&ctx->publishedGeneration, memory_order_acquire);
    t.consumedGeneration = atomic_load_explicit(&ctx->consumedGeneration, memory_order_acquire);
    t.targetABMode = atomic_load_explicit(&ctx->targetABMode, memory_order_relaxed);
    t.loudnessAlignOn = atomic_load_explicit(&ctx->loudnessAlignOn, memory_order_relaxed);
    t.injectActive = atomic_load_explicit(&ctx->injectActive, memory_order_relaxed);
    t.injectCompleted = atomic_load_explicit(&ctx->injectCompleted, memory_order_relaxed);
    t.injectCursor = atomic_load_explicit(&ctx->injectCursor, memory_order_relaxed);
    t.injectLength = atomic_load_explicit(&ctx->injectLength, memory_order_relaxed);
    t.formatErrorCount = atomic_load_explicit(&ctx->formatErrorCount, memory_order_relaxed);
    t.maxOutputPeak = bits_to_float(atomic_load_explicit(&ctx->maxOutputPeakBits, memory_order_relaxed));
    t.clippedSampleCount = atomic_load_explicit(&ctx->clippedSampleCount, memory_order_relaxed);
    t.maxSlewRate = bits_to_float(atomic_load_explicit(&ctx->maxSlewRateBits, memory_order_relaxed));
    t.nonFiniteCount = atomic_load_explicit(&ctx->nonFiniteCount, memory_order_relaxed);
    return t;
}

static inline void sync_audio_params(A3DSPContext *ctx) {
    double sr = bits_to_double(atomic_load_explicit(&ctx->sampleRateBits, memory_order_acquire));
    if (sr > 0.0 && isfinite(sr) && sr != ctx->activeSampleRate) {
        ctx->activeSampleRate = sr;
        ctx->fadeStep = 1.0 / (A3_DSP_CROSSFADE_SECONDS * sr);
        ctx->injectFadeStep = 1.0 / (A3_DSP_INJECT_RAMP_SECONDS * sr);
    }
    uint32_t pubGen = atomic_load_explicit(&ctx->publishedGeneration, memory_order_acquire);
    if (pubGen != ctx->localGeneration && ctx->bankFadePos >= 1.0) {
        uint32_t nextSlot = atomic_load_explicit(&ctx->publishedBankIndex, memory_order_acquire);
        if (nextSlot < A3_DSP_BANK_SLOTS && nextSlot != ctx->localActiveSlot) {
            ctx->localPreviousSlot = ctx->localActiveSlot;
            memcpy(ctx->statePrevious, ctx->stateCurrent, sizeof(ctx->stateCurrent));
            memset(ctx->stateCurrent, 0, sizeof(ctx->stateCurrent));
            ctx->localActiveSlot = nextSlot;
            ctx->bankFadePos = 0.0;
            atomic_store_explicit(&ctx->fadingOutBankIndex, ctx->localPreviousSlot, memory_order_release);
            atomic_store_explicit(&ctx->consumedBankIndex, ctx->localActiveSlot, memory_order_release);
        }
        ctx->localGeneration = pubGen;
        atomic_store_explicit(&ctx->consumedGeneration, pubGen, memory_order_release);
    }
    uint32_t injGen = atomic_load_explicit(&ctx->injectGeneration, memory_order_acquire);
    if (injGen != ctx->localInjectGeneration) {
        if (ctx->injectFadePos > 0.0) {
            ctx->prevInjL = ctx->lastInjL;
            ctx->prevInjR = ctx->lastInjR;
            ctx->injSwitchFadePos = 0.0;
        }
        ctx->localInjectGeneration = injGen;
    }
}

static inline void process_pair(A3DSPContext *ctx, double xL, double xR, double *oL, double *oR, double targetAB, uint32_t loudOn) {
    xL = sanitize_input(xL);
    xR = sanitize_input(xR);

    if (ctx->abFadePos < targetAB) {
        ctx->abFadePos = fmin(1.0, ctx->abFadePos + ctx->fadeStep);
    } else if (ctx->abFadePos > targetAB) {
        ctx->abFadePos = fmax(0.0, ctx->abFadePos - ctx->fadeStep);
    }

    const A3FilterBank *cur = &ctx->banks[ctx->localActiveSlot];
    double gCur = loudOn ? cur->makeupGainLinear : 1.0;
    double yL = soft_limit(run_bank_sample(cur, ctx->stateCurrent[0], xL) * gCur);
    double yR = soft_limit(run_bank_sample(cur, ctx->stateCurrent[1], xR) * gCur);

    if (ctx->bankFadePos < 1.0 && ctx->localPreviousSlot < A3_DSP_BANK_SLOTS) {
        const A3FilterBank *prev = &ctx->banks[ctx->localPreviousSlot];
        double gPrev = loudOn ? prev->makeupGainLinear : 1.0;
        double pL = soft_limit(run_bank_sample(prev, ctx->statePrevious[0], xL) * gPrev);
        double pR = soft_limit(run_bank_sample(prev, ctx->statePrevious[1], xR) * gPrev);
        double wb = raised_cosine(ctx->bankFadePos);
        yL = (1.0 - wb) * pL + wb * yL;
        yR = (1.0 - wb) * pR + wb * yR;
        ctx->bankFadePos += ctx->fadeStep;
        if (ctx->bankFadePos >= 1.0) {
            ctx->bankFadePos = 1.0;
            ctx->localPreviousSlot = A3_DSP_INVALID_SLOT;
            atomic_store_explicit(&ctx->fadingOutBankIndex, A3_DSP_INVALID_SLOT, memory_order_release);
        }
    }

    double wa = raised_cosine(ctx->abFadePos);
    double outL = soft_limit((1.0 - wa) * xL + wa * yL);
    double outR = soft_limit((1.0 - wa) * xR + wa * yR);

    if (ctx->startupFadePos < 1.0) {
        double ws = raised_cosine(ctx->startupFadePos);
        outL *= ws;
        outR *= ws;
        ctx->startupFadePos = fmin(1.0, ctx->startupFadePos + ctx->injectFadeStep);
    }

    *oL = outL;
    *oR = outR;
}

typedef struct {
    uint32_t targetActive;
    const float *buf;
    uint64_t len;
    uint64_t cursor;
    uint32_t channels;
    uint32_t loop;
    bool finished;
} A3InjectState;

static inline A3InjectState begin_inject(A3DSPContext *ctx) {
    A3InjectState s = {0};
    s.targetActive = atomic_load_explicit(&ctx->injectTargetActive, memory_order_acquire);
    if (s.targetActive) {
        s.buf = atomic_load_explicit(&ctx->injectBuffer, memory_order_acquire);
        s.len = atomic_load_explicit(&ctx->injectLength, memory_order_acquire);
        s.cursor = atomic_load_explicit(&ctx->injectCursor, memory_order_relaxed);
        s.channels = atomic_load_explicit(&ctx->injectChannels, memory_order_acquire);
        s.loop = atomic_load_explicit(&ctx->injectLoop, memory_order_acquire);
    }
    return s;
}

static inline void next_injected(A3InjectState *s, double *xL, double *xR) {
    if (!s->buf || s->len == 0ULL) {
        *xL = 0.0;
        *xR = 0.0;
        return;
    }
    if (s->cursor >= s->len) {
        if (s->loop) {
            s->cursor = 0ULL;
        } else {
            *xL = 0.0;
            *xR = 0.0;
            s->finished = true;
            return;
        }
    }
    uint64_t idx = s->cursor++;
    if (s->channels == 2U) {
        *xL = (double)s->buf[idx * 2ULL];
        *xR = (double)s->buf[idx * 2ULL + 1ULL];
    } else {
        double v = (double)s->buf[idx];
        *xL = v;
        *xR = v;
    }
    if (s->cursor >= s->len && !s->loop) {
        s->finished = true;
    }
}

static inline void mix_input_with_injection(
    A3DSPContext *ctx,
    A3InjectState *inj,
    double tapL,
    double tapR,
    double *outXL,
    double *outXR
) {
    bool readingInj = (inj->targetActive != 0U) && !inj->finished;
    double injL = ctx->lastInjL;
    double injR = ctx->lastInjR;

    if (readingInj) {
        next_injected(inj, &injL, &injR);
        injL = sanitize_input(injL);
        injR = sanitize_input(injR);
        if (ctx->injSwitchFadePos < 1.0) {
            double ws = raised_cosine(ctx->injSwitchFadePos);
            injL = (1.0 - ws) * ctx->prevInjL + ws * injL;
            injR = (1.0 - ws) * ctx->prevInjR + ws * injR;
            ctx->injSwitchFadePos = fmin(1.0, ctx->injSwitchFadePos + ctx->injectFadeStep);
        }
        ctx->lastInjL = injL;
        ctx->lastInjR = injR;
        if (ctx->injectFadePos < 1.0) {
            ctx->injectFadePos = fmin(1.0, ctx->injectFadePos + ctx->injectFadeStep);
        }
    } else {
        if (ctx->injectFadePos > 0.0) {
            ctx->injectFadePos = fmax(0.0, ctx->injectFadePos - ctx->injectFadeStep);
        } else {
            ctx->lastInjL = 0.0;
            ctx->lastInjR = 0.0;
        }
    }

    if (ctx->injectFadePos <= 0.0) {
        *outXL = tapL;
        *outXR = tapR;
    } else if (ctx->injectFadePos >= 1.0) {
        *outXL = injL;
        *outXR = injR;
    } else {
        double wi = raised_cosine(ctx->injectFadePos);
        *outXL = (1.0 - wi) * tapL + wi * injL;
        *outXR = (1.0 - wi) * tapR + wi * injR;
    }
}

typedef struct {
    float inPk;
    float outPk;
    float maxSlew;
    uint64_t clipped;
    uint64_t nonFinite;
} A3BufferStats;

static inline void record_output_sample(A3DSPContext *ctx, A3BufferStats *st, double *oL, double *oR) {
    if (!isfinite(*oL)) {
        st->nonFinite++;
        *oL = 0.0;
    }
    if (!isfinite(*oR)) {
        st->nonFinite++;
        *oR = 0.0;
    }
    float fl = (float)(*oL);
    float fr = (float)(*oR);
    float absL = fabsf(fl);
    float absR = fabsf(fr);
    st->outPk = fmaxf(st->outPk, fmaxf(absL, absR));
    if (absL >= 0.98f) st->clipped++;
    if (absR >= 0.98f) st->clipped++;
    if (ctx->hasLastOut) {
        float slewL = fabsf(fl - (float)ctx->lastOutL);
        float slewR = fabsf(fr - (float)ctx->lastOutR);
        st->maxSlew = fmaxf(st->maxSlew, fmaxf(slewL, slewR));
    }
    ctx->lastOutL = (double)fl;
    ctx->lastOutR = (double)fr;
    ctx->hasLastOut = true;
}

static inline void finish_buffer_telemetry(A3DSPContext *ctx, const A3InjectState *inj, const A3BufferStats *st) {
    if (inj->targetActive) {
        atomic_store_explicit(&ctx->injectCursor, inj->cursor, memory_order_relaxed);
        if (inj->finished) {
            atomic_store_explicit(&ctx->injectCompleted, 1U, memory_order_release);
            atomic_store_explicit(&ctx->injectTargetActive, 0U, memory_order_release);
            atomic_store_explicit(&ctx->injectActive, 0U, memory_order_release);
        }
    } else if (ctx->injectFadePos <= 0.0) {
        atomic_store_explicit(&ctx->injectActive, 0U, memory_order_release);
    }

    atomic_fetch_add_explicit(&ctx->totalBuffers, 1ULL, memory_order_relaxed);
    if (st->inPk >= 1e-7f) {
        atomic_fetch_add_explicit(&ctx->nonZeroBuffers, 1ULL, memory_order_relaxed);
        atomic_store_explicit(&ctx->consecutiveZeroBuffers, 0ULL, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&ctx->consecutiveZeroBuffers, 1ULL, memory_order_relaxed);
    }
    atomic_store_explicit(&ctx->inputPeakBits, float_to_bits(st->inPk), memory_order_relaxed);
    atomic_store_explicit(&ctx->outputPeakBits, float_to_bits(st->outPk), memory_order_relaxed);
    atomic_max_float(&ctx->maxOutputPeakBits, st->outPk);
    atomic_max_float(&ctx->maxSlewRateBits, st->maxSlew);
    if (st->clipped > 0ULL) {
        atomic_fetch_add_explicit(&ctx->clippedSampleCount, st->clipped, memory_order_relaxed);
    }
    if (st->nonFinite > 0ULL) {
        atomic_fetch_add_explicit(&ctx->nonFiniteCount, st->nonFinite, memory_order_relaxed);
    }
}

void a3_dsp_process_planar(A3DSPContext *ctx, const float *inL, const float *inR, float *outL, float *outR, uint32_t frameCount) {
    if (!ctx || !outL || !outR || frameCount == 0U) return;
    sync_audio_params(ctx);
    double targetAB = atomic_load_explicit(&ctx->targetABMode, memory_order_acquire) ? 1.0 : 0.0;
    uint32_t loudOn = atomic_load_explicit(&ctx->loudnessAlignOn, memory_order_acquire);
    A3InjectState inj = begin_inject(ctx);
    A3BufferStats st = {0};

    for (uint32_t i = 0; i < frameCount; ++i) {
        double tapL = inL ? (double)inL[i] : 0.0;
        double tapR = inR ? (double)inR[i] : tapL;
        double xL = 0.0, xR = 0.0, oL = 0.0, oR = 0.0;
        mix_input_with_injection(ctx, &inj, tapL, tapR, &xL, &xR);
        st.inPk = fmaxf(st.inPk, (float)fmax(fabs(xL), fabs(xR)));
        process_pair(ctx, xL, xR, &oL, &oR, targetAB, loudOn);
        record_output_sample(ctx, &st, &oL, &oR);
        outL[i] = (float)oL;
        outR[i] = (float)oR;
    }
    finish_buffer_telemetry(ctx, &inj, &st);
}

void a3_dsp_process_interleaved(A3DSPContext *ctx, const float *inBuf, float *outBuf, uint32_t frameCount, uint32_t inCh, uint32_t outCh) {
    if (!ctx || outCh == 0U || !outBuf || frameCount == 0U) return;
    sync_audio_params(ctx);
    double targetAB = atomic_load_explicit(&ctx->targetABMode, memory_order_acquire) ? 1.0 : 0.0;
    uint32_t loudOn = atomic_load_explicit(&ctx->loudnessAlignOn, memory_order_acquire);
    A3InjectState inj = begin_inject(ctx);
    A3BufferStats st = {0};

    for (uint32_t i = 0; i < frameCount; ++i) {
        double tapL = 0.0, tapR = 0.0;
        if (inBuf && inCh >= 1U) {
            tapL = (double)inBuf[i * inCh];
            tapR = inCh >= 2U ? (double)inBuf[i * inCh + 1U] : tapL;
        }
        double xL = 0.0, xR = 0.0, oL = 0.0, oR = 0.0;
        mix_input_with_injection(ctx, &inj, tapL, tapR, &xL, &xR);
        st.inPk = fmaxf(st.inPk, (float)fmax(fabs(xL), fabs(xR)));
        process_pair(ctx, xL, xR, &oL, &oR, targetAB, loudOn);
        record_output_sample(ctx, &st, &oL, &oR);
        outBuf[i * outCh] = (float)oL;
        if (outCh >= 2U) {
            outBuf[i * outCh + 1U] = (float)oR;
        }
        bool muteAux = (inj.targetActive != 0U) || (ctx->injectFadePos > 0.0);
        for (uint32_t ch = 2U; ch < outCh; ++ch) {
            outBuf[i * outCh + ch] = (!muteAux && inBuf && ch < inCh) ? inBuf[i * inCh + ch] : 0.0f;
        }
    }
    finish_buffer_telemetry(ctx, &inj, &st);
}

OSStatus a3_dsp_io_proc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime,
    AudioBufferList *outOutputData,
    const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    (void)inDevice; (void)inNow; (void)inInputTime; (void)inOutputTime;
    A3DSPContext *ctx = (A3DSPContext *)inClientData;
    if (!ctx || !outOutputData || outOutputData->mNumberBuffers == 0U) return noErr;

    if (outOutputData->mNumberBuffers == 1U) {
        AudioBuffer *ob = &outOutputData->mBuffers[0];
        if (!ob->mData || ob->mNumberChannels == 0U) {
            atomic_fetch_add_explicit(&ctx->formatErrorCount, 1U, memory_order_relaxed);
            return noErr;
        }
        uint32_t stride = (uint32_t)(sizeof(float) * ob->mNumberChannels);
        if ((ob->mDataByteSize % stride) != 0U) {
            atomic_fetch_add_explicit(&ctx->formatErrorCount, 1U, memory_order_relaxed);
            return noErr;
        }
        uint32_t frames = ob->mDataByteSize / stride;
        const float *inPtr = (inInputData && inInputData->mNumberBuffers >= 1U)
            ? (const float *)inInputData->mBuffers[0].mData : NULL;
        uint32_t inCh = (inInputData && inInputData->mNumberBuffers >= 1U)
            ? inInputData->mBuffers[0].mNumberChannels : 0U;
        a3_dsp_process_interleaved(ctx, inPtr, (float *)ob->mData, frames, inCh, ob->mNumberChannels);
        return noErr;
    }

    AudioBuffer *outL = &outOutputData->mBuffers[0];
    AudioBuffer *outR = &outOutputData->mBuffers[1];
    if (!outL->mData || !outR->mData || (outL->mDataByteSize % (uint32_t)sizeof(float)) != 0U) {
        atomic_fetch_add_explicit(&ctx->formatErrorCount, 1U, memory_order_relaxed);
        return noErr;
    }
    uint32_t minBytes = outL->mDataByteSize < outR->mDataByteSize ? outL->mDataByteSize : outR->mDataByteSize;
    uint32_t frames = minBytes / (uint32_t)sizeof(float);
    const float *inL = (inInputData && inInputData->mNumberBuffers >= 1U)
        ? (const float *)inInputData->mBuffers[0].mData : NULL;
    const float *inR = (inInputData && inInputData->mNumberBuffers >= 2U)
        ? (const float *)inInputData->mBuffers[1].mData : inL;
    uint32_t injActiveBefore = atomic_load_explicit(&ctx->injectActive, memory_order_relaxed);
    a3_dsp_process_planar(ctx, inL, inR, (float *)outL->mData, (float *)outR->mData, frames);

    for (uint32_t b = 2U; b < outOutputData->mNumberBuffers; ++b) {
        AudioBuffer *ob = &outOutputData->mBuffers[b];
        if (!ob->mData) continue;
        if (!injActiveBefore && inInputData && b < inInputData->mNumberBuffers && inInputData->mBuffers[b].mData) {
            uint32_t n = ob->mDataByteSize < inInputData->mBuffers[b].mDataByteSize
                ? ob->mDataByteSize : inInputData->mBuffers[b].mDataByteSize;
            memcpy(ob->mData, inInputData->mBuffers[b].mData, n);
            if (ob->mDataByteSize > n) {
                memset((uint8_t *)ob->mData + n, 0, ob->mDataByteSize - n);
            }
        } else {
            memset(ob->mData, 0, ob->mDataByteSize);
        }
    }
    return noErr;
}
