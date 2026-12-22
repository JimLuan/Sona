import AcousticDSP
import CRealtimeDSP
import Foundation
import os

/// Thread-safe Swift control bridge over the lock-free CRealtimeDSP C kernel.
/// Owns A3DSPContext lifetime, RBJ biquad coefficient computation, and pinned injection buffers.
public final class RealtimeDSPEngine: RealtimeDSPControlling, @unchecked Sendable {
    private struct PinnedFloatBuffer: @unchecked Sendable {
        let storage: UnsafeMutableBufferPointer<Float>
        func deallocate() { storage.deallocate() }
    }

    private struct ControlState: @unchecked Sendable {
        var sampleRate: Double
        var currentPreset: FilterPreset?
        var isRunning: Bool = false
        var tccSilenceDetected: Bool = false
        var activeInjectionBuffer: PinnedFloatBuffer?
        var retiredInjectionBuffers: [PinnedFloatBuffer] = []
    }

    private let context: OpaquePointer
    private let stateLock: OSAllocatedUnfairLock<ControlState>

    public init(sampleRate: Double = AudioEngineConstants.defaultSampleRate) throws {
        let safeRate = sampleRate > 0 ? sampleRate : AudioEngineConstants.defaultSampleRate
        guard let ctx = a3_dsp_create(safeRate) else {
            throw AudioEngineError.dspContextUnavailable
        }
        self.context = ctx
        self.stateLock = OSAllocatedUnfairLock(initialState: ControlState(sampleRate: safeRate))
    }

    deinit {
        a3_dsp_stop_injection(context)
        stateLock.withLock { state in
            state.activeInjectionBuffer?.deallocate()
            state.activeInjectionBuffer = nil
            for buf in state.retiredInjectionBuffers {
                buf.deallocate()
            }
            state.retiredInjectionBuffers.removeAll()
        }
        a3_dsp_destroy(context)
    }

    /// Raw opaque pointer passed directly to AudioDeviceCreateIOProcID(..., a3_dsp_io_proc, ptr, ...).
    internal var rawContextPointer: UnsafeMutableRawPointer {
        UnsafeMutableRawPointer(context)
    }

    public func updateSampleRate(_ sampleRate: Double) {
        guard sampleRate > 0 else { return }
        // Serialize publish_bank under stateLock so concurrent control threads
        // (@MainActor, ProcessTapController, HAL sample-rate listener) can never
        // race on slot selection. Skip redundant republish when sampleRate is unchanged.
        stateLock.withLock { state in
            let rateChanged = abs(state.sampleRate - sampleRate) >= 1e-6
            state.sampleRate = sampleRate
            a3_dsp_set_sample_rate(context, sampleRate)
            if rateChanged, let preset = state.currentPreset {
                var bank = Self.buildFilterBank(from: preset, sampleRate: sampleRate)
                _ = a3_dsp_publish_bank(context, &bank)
            }
        }
    }

    @discardableResult
    public func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool {
        return stateLock.withLock { state in
            let effectiveRate = sampleRate > 0 ? sampleRate : state.sampleRate
            state.currentPreset = preset
            state.sampleRate = effectiveRate
            a3_dsp_set_sample_rate(context, effectiveRate)
            var bank = Self.buildFilterBank(from: preset, sampleRate: effectiveRate)
            return a3_dsp_publish_bank(context, &bank)
        }
    }

    public func setABMode(calibratedB: Bool) {
        a3_dsp_set_ab_mode(context, calibratedB ? 1 : 0)
    }

    public func setLoudnessAlign(enabled: Bool) {
        a3_dsp_set_loudness_align(context, enabled ? 1 : 0)
    }

    /// Pins a copy of the Float32 samples so the C audio thread never observes a dangling pointer.
    public func startInjection(samples: [Float], channels: Int, loop: Bool) {
        let safeChannels = channels == 2 ? 2 : 1
        let frameCount = samples.count / safeChannels
        guard frameCount > 0 else {
            stopInjection()
            return
        }

        let totalSamples = frameCount * safeChannels
        let storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: totalSamples)
        for i in 0..<totalSamples {
            storage[i] = samples[i]
        }
        let pinned = PinnedFloatBuffer(storage: storage)

        // Stop any previous injection before retiring old buffer and installing the new one.
        a3_dsp_stop_injection(context)
        stateLock.withLock { state in
            if let previous = state.activeInjectionBuffer {
                state.retiredInjectionBuffers.append(previous)
                if state.retiredInjectionBuffers.count > 4 {
                    let oldest = state.retiredInjectionBuffers.removeFirst()
                    oldest.deallocate()
                }
            }
            state.activeInjectionBuffer = pinned
        }

        if let base = pinned.storage.baseAddress {
            a3_dsp_start_injection(
                context,
                base,
                UInt64(frameCount),
                UInt32(safeChannels),
                loop ? 1 : 0
            )
        }
    }

    public func stopInjection() {
        a3_dsp_stop_injection(context)
    }

    public func readTelemetry() -> TapHealthSnapshot {
        let raw = a3_dsp_read_telemetry(context)
        let (running, tccDetected, rate) = stateLock.withLock { state in
            (state.isRunning, state.tccSilenceDetected, state.sampleRate)
        }
        return TapHealthSnapshot(
            isRunning: running,
            tccSilenceDetected: tccDetected,
            totalBuffers: raw.totalBuffers,
            nonZeroBuffers: raw.nonZeroBuffers,
            consecutiveZeroBuffers: raw.consecutiveZeroBuffers,
            inputPeak: raw.inputPeak,
            outputPeak: raw.outputPeak,
            publishedGeneration: raw.publishedGeneration,
            consumedGeneration: raw.consumedGeneration,
            sampleRate: rate,
            maxOutputPeak: raw.maxOutputPeak,
            clippedSampleCount: raw.clippedSampleCount,
            maxSlewRate: raw.maxSlewRate,
            nonFiniteCount: raw.nonFiniteCount
        )
    }

    public func readRawTelemetry() -> A3DSPTelemetry {
        a3_dsp_read_telemetry(context)
    }

    public func resetTelemetry() {
        a3_dsp_reset_telemetry(context)
    }

    public func resetStates() {
        a3_dsp_reset_states(context)
        a3_dsp_reset_telemetry(context)
    }

    public func currentSampleRate() -> Double {
        stateLock.withLock { $0.sampleRate }
    }

    public func setRunningState(_ running: Bool) {
        stateLock.withLock { state in
            state.isRunning = running
            if !running {
                state.tccSilenceDetected = false
            }
        }
    }

    public func setTCCSilenceDetected(_ detected: Bool) {
        stateLock.withLock { state in
            state.tccSilenceDetected = detected
        }
    }

    /// Deterministic planar stereo DSP helper for unit tests and offline verification.
    public func processPlanar(
        inL: [Float],
        inR: [Float],
        outL: inout [Float],
        outR: inout [Float]
    ) {
        let frames = min(inL.count, inR.count, outL.count, outR.count)
        guard frames > 0 else { return }
        inL.withUnsafeBufferPointer { pInL in
            inR.withUnsafeBufferPointer { pInR in
                outL.withUnsafeMutableBufferPointer { pOutL in
                    outR.withUnsafeMutableBufferPointer { pOutR in
                        a3_dsp_process_planar(
                            context,
                            pInL.baseAddress,
                            pInR.baseAddress,
                            pOutL.baseAddress!,
                            pOutR.baseAddress!,
                            UInt32(frames)
                        )
                    }
                }
            }
        }
    }

    /// Deterministic interleaved DSP helper for multi-channel verification (>2ch L/R only).
    public func processInterleaved(
        input: [Float],
        output: inout [Float],
        frameCount: Int,
        inChannels: Int,
        outChannels: Int
    ) {
        guard frameCount > 0, inChannels > 0, outChannels > 0 else { return }
        input.withUnsafeBufferPointer { pIn in
            output.withUnsafeMutableBufferPointer { pOut in
                a3_dsp_process_interleaved(
                    context,
                    pIn.baseAddress,
                    pOut.baseAddress!,
                    UInt32(frameCount),
                    UInt32(inChannels),
                    UInt32(outChannels)
                )
            }
        }
    }

    /// Computes double-precision RBJ Peaking EQ biquad coefficients.
    public static func computePeakingBiquad(
        frequencyHz: Double,
        gainDB: Double,
        q: Double,
        sampleRate: Double
    ) -> A3BiquadCoeffs {
        guard sampleRate > 0, abs(gainDB) > 1e-6 else {
            return A3BiquadCoeffs(b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0)
        }
        let clampedFreq = min(max(frequencyHz, 10.0), sampleRate * 0.45)
        let clampedQ = max(q, 0.1)
        let aAmp = pow(10.0, gainDB / 40.0)
        let omega = 2.0 * Double.pi * clampedFreq / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * clampedQ)

        let b0 = 1.0 + alpha * aAmp
        let b1 = -2.0 * cosW
        let b2 = 1.0 - alpha * aAmp
        let a0 = 1.0 + alpha / aAmp
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha / aAmp

        return A3BiquadCoeffs(
            b0: b0 / a0,
            b1: b1 / a0,
            b2: b2 / a0,
            a1: a1 / a0,
            a2: a2 / a0
        )
    }

    /// Converts a FilterPreset into a C A3FilterBank for a specific hardware sample rate.
    /// Delegates directly to `PEQSolver.biquadCoefficients(for:sampleRate:)` so real-time CoreAudio DSP
    /// is 100% bit-identical to the offline solver/simulator across both `.peaking` and `.lowShelf` sections.
    public static func buildFilterBank(from preset: FilterPreset, sampleRate: Double) -> A3FilterBank {
        var bank = A3FilterBank()
        let count = min(preset.sections.count, Int(A3_DSP_MAX_STAGES))
        bank.stageCount = UInt32(count)
        bank.makeupGainLinear = preset.makeupGainLinear

        withUnsafeMutablePointer(to: &bank.stages) { tuplePtr in
            tuplePtr.withMemoryRebound(to: A3BiquadCoeffs.self, capacity: Int(A3_DSP_MAX_STAGES)) { arr in
                for i in 0..<count {
                    arr[i] = PEQSolver.biquadCoefficients(for: preset.sections[i], sampleRate: sampleRate)
                }
            }
        }
        return bank
    }
}
