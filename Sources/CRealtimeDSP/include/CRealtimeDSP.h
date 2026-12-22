#ifndef A3_C_REALTIME_DSP_H
#define A3_C_REALTIME_DSP_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define A3_DSP_MAX_STAGES 8U
#define A3_DSP_BANK_SLOTS 3U
#define A3_DSP_INVALID_SLOT 0xFFFFFFFFU
#define A3_DSP_CROSSFADE_SECONDS 0.030
#define A3_DSP_INJECT_RAMP_SECONDS 0.020

typedef struct {
    double b0;
    double b1;
    double b2;
    double a1;
    double a2;
} A3BiquadCoeffs;

typedef struct {
    uint32_t stageCount;
    uint32_t _reserved;
    A3BiquadCoeffs stages[A3_DSP_MAX_STAGES];
    double makeupGainLinear;
} A3FilterBank;

typedef struct {
    uint64_t totalBuffers;
    uint64_t nonZeroBuffers;
    uint64_t consecutiveZeroBuffers;
    float inputPeak;
    float outputPeak;
    uint32_t publishedGeneration;
    uint32_t consumedGeneration;
    uint32_t targetABMode;
    uint32_t loudnessAlignOn;
    uint32_t injectActive;
    uint32_t injectCompleted;
    uint64_t injectCursor;
    uint64_t injectLength;
    uint32_t formatErrorCount;
    float maxOutputPeak;
    uint64_t clippedSampleCount;
    float maxSlewRate;
    uint64_t nonFiniteCount;
} A3DSPTelemetry;

typedef struct A3DSPContext A3DSPContext;

/// Allocates and initializes a lock-free realtime DSP context (control thread only).
A3DSPContext * _Nullable a3_dsp_create(double sampleRate);

/// Destroys a previously created DSP context (control thread only, after IOProc stops).
void a3_dsp_destroy(A3DSPContext * _Nullable ctx);

/// Updates sample rate and recomputes 30 ms cosine-squared crossfade & 20 ms ramp steps.
void a3_dsp_set_sample_rate(A3DSPContext * _Nonnull ctx, double sampleRate);

/// Clears audio-thread biquad delay lines and re-arms startup anti-pop ramp (call only when IOProc is stopped).
void a3_dsp_reset_states(A3DSPContext * _Nonnull ctx);

/// Triple-buffer lock-free publish of a new filter bank.
/// Selects a slot neither actively read nor fading out, writes bank, and publishes atomically.
/// Returns true if published into a free slot, false if no free slot was available.
bool a3_dsp_publish_bank(A3DSPContext * _Nonnull ctx, const A3FilterBank * _Nonnull bank);

/// Sets target A/B mode: 0 = original (A), 1 = calibrated (B).
/// Triggers orthogonal 30 ms cosine-squared abFade transition on the audio thread.
void a3_dsp_set_ab_mode(A3DSPContext * _Nonnull ctx, uint32_t mode);

/// Enables (1) or disables (0) loudness alignment makeup gain.
/// Must be set to 0 during B-state closed-loop verification sweep.
void a3_dsp_set_loudness_align(A3DSPContext * _Nonnull ctx, uint32_t enabled);

/// Starts lock-free injection of a pre-allocated Float32 buffer (calibration sweep or audition track).
/// While injectActive == 1, injected samples smoothly crossfade over Tap input with a 20 ms raised-cosine ramp.
/// channels: 1 (mono duplicated to L/R) or 2 (interleaved stereo).
/// loop: 0 (one-shot) or 1 (continuous loop).
void a3_dsp_start_injection(
    A3DSPContext * _Nonnull ctx,
    const float * _Nonnull buffer,
    uint64_t frameCount,
    uint32_t channels,
    uint32_t loop
);

/// Requests smooth 20 ms raised-cosine fade-out of active injection and restores Tap input.
void a3_dsp_stop_injection(A3DSPContext * _Nonnull ctx);

/// Resets TCC zero-frame, peak, clipping, slew, and non-finite telemetry counters.
void a3_dsp_reset_telemetry(A3DSPContext * _Nonnull ctx);

/// Reads an atomic snapshot of telemetry and generation confirmation counters.
A3DSPTelemetry a3_dsp_read_telemetry(const A3DSPContext * _Nonnull ctx);

/// Deterministic planar stereo DSP entry point (lock-free, zero-allocation; used by tests and IOProc).
void a3_dsp_process_planar(
    A3DSPContext * _Nonnull ctx,
    const float * _Nullable inL,
    const float * _Nullable inR,
    float * _Nonnull outL,
    float * _Nonnull outR,
    uint32_t frameCount
);

/// Deterministic interleaved DSP entry point (lock-free, zero-allocation).
/// For > 2 channels, applies DSP only to L/R (channels 0 and 1); remaining channels pass through or zero.
void a3_dsp_process_interleaved(
    A3DSPContext * _Nonnull ctx,
    const float * _Nullable inBuf,
    float * _Nonnull outBuf,
    uint32_t frameCount,
    uint32_t inChannels,
    uint32_t outChannels
);

/// CoreAudio AudioDeviceIOProc callback (strictly lock-free, zero heap allocation, no ObjC/Swift dispatch).
OSStatus a3_dsp_io_proc(
    AudioObjectID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);

#ifdef __cplusplus
}
#endif

#endif /* A3_C_REALTIME_DSP_H */
