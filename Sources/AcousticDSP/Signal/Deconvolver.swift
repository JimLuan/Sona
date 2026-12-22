import Accelerate
import Foundation

/// Output of acoustic sweep deconvolution and frequency response extraction.
public struct DeconvolutionResult: Sendable, Equatable {
    public let curve: FrequencyResponseCurve
    public let impulseResponse: [Float]
    public let peakIndex: Int
    public let leadChirpLagSamples: Int
    public let clockDriftRatio: Double
    public let snrDB: Double
    public let psnrDB: Double
    public let coherence20To300Hz: Double
    public let builtInCompensationApplied: Bool

    public init(
        curve: FrequencyResponseCurve,
        impulseResponse: [Float],
        peakIndex: Int,
        leadChirpLagSamples: Int,
        clockDriftRatio: Double,
        snrDB: Double,
        psnrDB: Double,
        coherence20To300Hz: Double,
        builtInCompensationApplied: Bool
    ) {
        self.curve = curve
        self.impulseResponse = impulseResponse
        self.peakIndex = peakIndex
        self.leadChirpLagSamples = leadChirpLagSamples
        self.clockDriftRatio = clockDriftRatio
        self.snrDB = snrDB
        self.psnrDB = psnrDB
        self.coherence20To300Hz = coherence20To300Hz
        self.builtInCompensationApplied = builtInCompensationApplied
    }
}

/// 3-point spatial power average plus preserved center baseline (frozen-spec-addendum P0-2).
public struct SpatialAverageResult: Sendable, Equatable {
    public let H_A_center: FrequencyResponseCurve
    public let H_A_avg: FrequencyResponseCurve

    public init(H_A_center: FrequencyResponseCurve, H_A_avg: FrequencyResponseCurve) {
        self.H_A_center = H_A_center
        self.H_A_avg = H_A_avg
    }
}

/// Accelerate/vDSP-backed sweep alignment, drift resampling, Farina deconvolution,
/// variable fractional-octave smoothing, and 3-point spatial power averaging.
public enum Deconvolver {
    public static let canonicalGridCount: Int = 256
    public static let canonicalMinHz: Double = 20.0
    public static let canonicalMaxHz: Double = 20_000.0

    /// Canonical 256-point log-spaced frequency grid from 20 Hz to 20 kHz.
    public static func canonicalFrequencyGrid(
        count: Int = canonicalGridCount,
        minHz: Double = canonicalMinHz,
        maxHz: Double = canonicalMaxHz
    ) -> [Double] {
        guard count > 1 else { return [minHz] }
        let logMin = log(minHz)
        let logMax = log(maxHz)
        return (0..<count).map { i in
            let frac = Double(i) / Double(count - 1)
            return exp(logMin + frac * (logMax - logMin))
        }
    }

    /// Resamples a mono Float signal by ratio = targetRate / sourceRate using vDSP_vlint.
    public static func resample(
        _ samples: [Float],
        fromRate: Double,
        toRate: Double
    ) -> [Float] {
        guard !samples.isEmpty, fromRate > 0, toRate > 0 else { return samples }
        if abs(fromRate - toRate) / toRate < 1e-6 { return samples }
        let ratio = fromRate / toRate
        return resampleByStep(samples, step: ratio)
    }

    /// Resamples signal where output[i] = input[i * step] using Accelerate vDSP_vlint.
    public static func resampleByStep(_ samples: [Float], step: Double) -> [Float] {
        guard samples.count >= 2, step > 0, step.isFinite else { return samples }
        let outCount = max(1, Int(floor(Double(samples.count - 1) / step)) + 1)
        var indices = [Float](repeating: 0.0, count: outCount)
        let maxIdx = Float(samples.count - 1) - 1e-4
        for i in 0..<outCount {
            indices[i] = min(maxIdx, Float(Double(i) * step))
        }
        var output = [Float](repeating: 0.0, count: outCount)
        vDSP_vlint(samples, indices, 1, &output, 1, vDSP_Length(outCount), vDSP_Length(samples.count))
        return output
    }

    /// Full deconvolution pipeline from a recorded sweep buffer.
    public static func deconvolve(
        recording: [Float],
        recordingSampleRate: Double,
        stimulus: CalibrationSweepSignals,
        enableClockDriftCorrection: Bool = true,
        applyBuiltInMicCompensation: Bool = false
    ) -> DeconvolutionResult {
        let cfg = stimulus.config
        let targetSR = cfg.sampleRate

        // 1. Resample recording to stimulus analysis sample rate
        var aligned = resample(recording, fromRate: recordingSampleRate, toRate: targetSR)

        // 2. Acoustic sync chirp cross-correlation for lead alignment & optional drift estimation
        let leadSearchEnd = min(aligned.count, cfg.sweepStartOffset + Int(targetSR * 1.5))
        let leadSlice = Array(aligned.prefix(max(stimulus.syncChirp.count, leadSearchEnd)))
        var leadLag = findCrossCorrelationPeak(signal: leadSlice, template: stimulus.syncChirp)
        var driftRatio = 1.0

        if enableClockDriftCorrection && aligned.count > leadLag + cfg.expectedChirpLagSamples {
            let expectedTrail = leadLag + cfg.expectedChirpLagSamples
            let searchRadius = Int(targetSR * 0.12)
            let searchStart = max(0, expectedTrail - searchRadius)
            let searchEnd = min(aligned.count, expectedTrail + stimulus.syncChirp.count + searchRadius)
            if searchEnd > searchStart + stimulus.syncChirp.count {
                let trailSlice = Array(aligned[searchStart..<searchEnd])
                let localTrailLag = findCrossCorrelationPeak(signal: trailSlice, template: stimulus.syncChirp)
                let observedLag = (searchStart + localTrailLag) - leadLag
                let ratio = Double(observedLag) / Double(max(1, cfg.expectedChirpLagSamples))
                if abs(ratio - 1.0) > 5e-5 && abs(ratio - 1.0) < 0.02 {
                    driftRatio = ratio
                    aligned = resampleByStep(aligned, step: ratio)
                    let reSliceEnd = min(aligned.count, cfg.sweepStartOffset + Int(targetSR * 1.5))
                    let reSlice = Array(aligned.prefix(max(stimulus.syncChirp.count, reSliceEnd)))
                    leadLag = findCrossCorrelationPeak(signal: reSlice, template: stimulus.syncChirp)
                }
            }
        }

        // 3. Slice aligned sweep + reverb tail
        let sweepRelativeOffset = cfg.sweepStartOffset - cfg.leadChirpStartOffset
        let sliceStart = max(0, leadLag + sweepRelativeOffset)
        let desiredLen = cfg.sweepSamples + cfg.tailSilenceSamples
        var sweepSegment = [Float](repeating: 0.0, count: desiredLen)
        if sliceStart < aligned.count {
            let avail = min(desiredLen, aligned.count - sliceStart)
            for i in 0..<avail {
                sweepSegment[i] = aligned[sliceStart + i]
            }
        }

        // 4. FFT linear deconvolution h = y * s^-1
        let rawIR = fftConvolve(sweepSegment, stimulus.inverseFilter)
        let expectedPeak = max(0, stimulus.inverseFilter.count - 1)
        let peakWindowStart = max(0, expectedPeak - Int(targetSR * 0.08))
        let peakWindowEnd = min(rawIR.count, expectedPeak + Int(targetSR * 0.25))
        var peakIdx = expectedPeak
        var peakAbs: Float = 0.0
        if peakWindowStart < peakWindowEnd {
            for i in peakWindowStart..<peakWindowEnd {
                let a = abs(rawIR[i])
                if a > peakAbs {
                    peakAbs = a
                    peakIdx = i
                }
            }
        }

        // 5. Windowed IR [-10 ms, +200 ms] with 5 ms rise / 40 ms fall half-Hann tapers
        let preSamples = Int((0.010 * targetSR).rounded())
        let postSamples = Int((0.200 * targetSR).rounded())
        let riseSamples = Int((0.005 * targetSR).rounded())
        let fallSamples = Int((0.040 * targetSR).rounded())
        let winLen = preSamples + postSamples
        var windowedIR = [Float](repeating: 0.0, count: winLen)

        let irStart = peakIdx - preSamples
        for i in 0..<winLen {
            let src = irStart + i
            guard src >= 0 && src < rawIR.count else { continue }
            var w = 1.0
            if i < riseSamples && riseSamples > 1 {
                w = 0.5 * (1.0 - cos(.pi * Double(i) / Double(riseSamples - 1)))
            } else if i >= winLen - fallSamples && fallSamples > 1 {
                let rem = winLen - 1 - i
                w = 0.5 * (1.0 - cos(.pi * Double(rem) / Double(fallSamples - 1)))
            }
            windowedIR[i] = Float(Double(rawIR[src]) * w)
        }

        // 6. Noise window from far tail (+250 ms to +450 ms) for PSNR, band SNR & coherence
        let noiseStart = peakIdx + Int((0.250 * targetSR).rounded())
        var noiseWindow = [Float](repeating: 0.0, count: winLen)
        if noiseStart < rawIR.count {
            let avail = min(winLen, rawIR.count - noiseStart)
            for i in 0..<avail {
                noiseWindow[i] = rawIR[noiseStart + i]
            }
        }
        var noiseSqSum: Float = 0.0
        vDSP_svesq(noiseWindow, 1, &noiseSqSum, vDSP_Length(winLen))
        let noiseRMS = sqrt(Double(noiseSqSum) / Double(max(1, winLen)))
        let psnrDB = 20.0 * log10(max(Double(peakAbs), 1e-12) / max(noiseRMS, 1e-12))

        // 7. High-resolution FFT of windowed IR and noise window
        let irFFTLen = SweepGenerator.nextPowerOfTwo(max(16_384, winLen * 2))
        let irSpec = SweepGenerator.realFFT(windowedIR, fftLength: irFFTLen)
        let noiseSpec = SweepGenerator.realFFT(noiseWindow, fftLength: irFFTLen)
        let half = irFFTLen / 2
        let binHz = targetSR / Double(irFFTLen)

        var irPower = [Double](repeating: 0.0, count: half)
        var noisePower = [Double](repeating: 0.0, count: half)
        for k in 0..<half {
            let r = Double(irSpec.real[k]), im = Double(irSpec.imag[k])
            irPower[k] = r * r + im * im
            let nr = Double(noiseSpec.real[k]), ni = Double(noiseSpec.imag[k])
            noisePower[k] = nr * nr + ni * ni
        }

        // 8. Compute 20-300 Hz band SNR and equivalent coherence gamma2 = SNR / (1 + SNR)
        let lowBinStart = max(1, Int((20.0 / binHz).rounded()))
        let lowBinEnd = min(half - 1, Int((300.0 / binHz).rounded()))
        var sigBandPower = 0.0
        var noiseBandPower = 0.0
        var cohSum = 0.0
        var cohCount = 0
        if lowBinStart <= lowBinEnd {
            for k in lowBinStart...lowBinEnd {
                let sP = max(irPower[k], 1e-24)
                let nP = max(noisePower[k], 1e-24)
                sigBandPower += sP
                noiseBandPower += nP
                let snrLin = max(0.0, (sP - nP) / nP)
                cohSum += snrLin / (1.0 + snrLin)
                cohCount += 1
            }
        }
        let bandSNRLin = max(1e-6, (sigBandPower - noiseBandPower) / max(noiseBandPower, 1e-24))
        let snrDB = min(90.0, 10.0 * log10(bandSNRLin))
        let coherence = cohCount > 0 ? (cohSum / Double(cohCount)) : 0.0

        // 9. Industry-standard variable fractional-octave smoothing (REW / Genelec GLM):
        //    <= 300 Hz: 1/12 oct (high-resolution room mode localization)
        //    300-500 Hz: 1/6 oct (transition band)
        //    > 500 Hz: 1/3 oct (psychoacoustic perceptual reference)
        let grid = canonicalFrequencyGrid()
        var magsDB = [Double](repeating: 0.0, count: grid.count)
        for (idx, f) in grid.enumerated() {
            let octFrac: Double
            if f <= 300.0 {
                octFrac = 1.0 / 12.0
            } else if f <= 500.0 {
                octFrac = 1.0 / 6.0
            } else {
                octFrac = 1.0 / 3.0
            }
            let halfFactor = pow(2.0, octFrac * 0.5)
            let fLow = f / halfFactor
            let fHigh = f * halfFactor
            let kStart = max(1, Int(floor(fLow / binHz)))
            let kEnd = min(half - 1, Int(ceil(fHigh / binHz)))
            var pSum = 0.0
            var count = 0
            if kStart <= kEnd {
                for k in kStart...kEnd {
                    pSum += irPower[k]
                    count += 1
                }
            }
            let avgPower = count > 0 ? (pSum / Double(count)) : 1e-24
            magsDB[idx] = 10.0 * log10(max(avgPower, 1e-24))
        }

        // 10. Optional Mac built-in mic low-frequency rolloff compensation (<80 Hz: +3 dB/oct, cap +6 dB)
        if applyBuiltInMicCompensation {
            for idx in 0..<grid.count where grid[idx] < 80.0 {
                let comp = min(6.0, 3.0 * log2(80.0 / max(grid[idx], 10.0)))
                magsDB[idx] += comp
            }
        }

        let curve = FrequencyResponseCurve(
            frequenciesHz: grid,
            magnitudesDB: magsDB,
            sampleRate: targetSR
        )

        return DeconvolutionResult(
            curve: curve,
            impulseResponse: windowedIR,
            peakIndex: preSamples,
            leadChirpLagSamples: leadLag,
            clockDriftRatio: driftRatio,
            snrDB: snrDB,
            psnrDB: min(90.0, psnrDB),
            coherence20To300Hz: coherence,
            builtInCompensationApplied: applyBuiltInMicCompensation
        )
    }

    /// Computes 3-point spatial power average while strictly preserving H_A_center (P0-2).
    public static func spatialPowerAverage(
        points: [MeasurementPoint]
    ) -> SpatialAverageResult? {
        guard !points.isEmpty else { return nil }
        let centerPoint = points.first(where: { $0.position == .center }) ?? points[0]
        let grid = centerPoint.curve.frequenciesHz
        guard !grid.isEmpty else { return nil }

        var avgMags = [Double](repeating: 0.0, count: grid.count)
        let invN = 1.0 / Double(points.count)
        for (i, f) in grid.enumerated() {
            var powerSum = 0.0
            for pt in points {
                let db = pt.curve.magnitudeDB(at: f) ?? centerPoint.curve.magnitudesDB[i]
                powerSum += pow(10.0, db / 10.0)
            }
            avgMags[i] = 10.0 * log10(max(powerSum * invN, 1e-24))
        }

        let avgCurve = FrequencyResponseCurve(
            frequenciesHz: grid,
            magnitudesDB: avgMags,
            sampleRate: centerPoint.curve.sampleRate
        )
        return SpatialAverageResult(H_A_center: centerPoint.curve, H_A_avg: avgCurve)
    }

    // MARK: - FFT Convolution & Cross-Correlation

    public static func fftConvolve(_ a: [Float], _ b: [Float]) -> [Float] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let outLen = a.count + b.count - 1
        let fftLen = SweepGenerator.nextPowerOfTwo(outLen)
        let half = fftLen / 2
        let specA = SweepGenerator.realFFT(a, fftLength: fftLen)
        let specB = SweepGenerator.realFFT(b, fftLength: fftLen)

        var outR = [Float](repeating: 0.0, count: half)
        var outI = [Float](repeating: 0.0, count: half)
        outR[0] = specA.real[0] * specB.real[0]
        outI[0] = specA.imag[0] * specB.imag[0]
        for k in 1..<half {
            let ar = specA.real[k], ai = specA.imag[k]
            let br = specB.real[k], bi = specB.imag[k]
            outR[k] = ar * br - ai * bi
            outI[k] = ar * bi + ai * br
        }
        let full = inverseRealFFT(real: outR, imag: outI, fftLength: fftLen)
        return Array(full.prefix(outLen))
    }

    /// Finds lag >= 0 maximizing cross-correlation sum_n signal[n + lag] * template[n].
    public static func findCrossCorrelationPeak(signal: [Float], template: [Float]) -> Int {
        guard !signal.isEmpty, !template.isEmpty else { return 0 }
        let fftLen = SweepGenerator.nextPowerOfTwo(signal.count + template.count)
        let half = fftLen / 2
        let specS = SweepGenerator.realFFT(signal, fftLength: fftLen)
        let specT = SweepGenerator.realFFT(template, fftLength: fftLen)

        var outR = [Float](repeating: 0.0, count: half)
        var outI = [Float](repeating: 0.0, count: half)
        outR[0] = specS.real[0] * specT.real[0]
        outI[0] = specS.imag[0] * specT.imag[0]
        for k in 1..<half {
            let sr = specS.real[k], si = specS.imag[k]
            let tr = specT.real[k], ti = specT.imag[k]
            // S * conj(T)
            outR[k] = sr * tr + si * ti
            outI[k] = si * tr - sr * ti
        }
        let corr = inverseRealFFT(real: outR, imag: outI, fftLength: fftLen)
        let maxLag = max(1, signal.count - template.count + 1)
        var bestIdx = 0
        var bestVal: Float = -Float.greatestFiniteMagnitude
        for i in 0..<min(maxLag, corr.count) {
            if corr[i] > bestVal {
                bestVal = corr[i]
                bestIdx = i
            }
        }
        return bestIdx
    }

    private static func inverseRealFFT(real: [Float], imag: [Float], fftLength: Int) -> [Float] {
        let log2n = vDSP_Length(round(log2(Double(fftLength))))
        let half = fftLength / 2
        var r = real
        var im = imag
        var out = [Float](repeating: 0.0, count: fftLength)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return out
        }
        defer { vDSP_destroy_fftsetup(setup) }

        r.withUnsafeMutableBufferPointer { rBuf in
            im.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                out.withUnsafeMutableBufferPointer { outBuf in
                    outBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cPtr in
                        vDSP_ztoc(&split, 1, cPtr, 2, vDSP_Length(half))
                    }
                }
            }
        }
        var norm = Float(1.0 / Double(fftLength))
        vDSP_vsmul(out, 1, &norm, &out, 1, vDSP_Length(fftLength))
        return out
    }
}
