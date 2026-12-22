import Accelerate
import Foundation

/// Configuration for the dual-chirp + Farina logarithmic calibration sweep.
public struct SweepConfiguration: Sendable, Equatable {
    public let sampleRate: Double
    public let fStartHz: Double
    public let fEndHz: Double
    public let leadSilenceSeconds: Double
    public let syncChirpSeconds: Double
    public let guardSeconds: Double
    public let sweepSeconds: Double
    public let tailSilenceSeconds: Double
    public let trailingChirpSeconds: Double
    public let amplitudeLinear: Double
    public let syncChirpStartHz: Double
    public let syncChirpEndHz: Double
    public let tukeyFadeSeconds: Double

    public init(
        sampleRate: Double = 48_000.0,
        fStartHz: Double = 20.0,
        fEndHz: Double = 20_000.0,
        leadSilenceSeconds: Double = 0.30,
        syncChirpSeconds: Double = 0.20,
        guardSeconds: Double = 0.25,
        sweepSeconds: Double = 3.00,
        tailSilenceSeconds: Double = 0.50,
        trailingChirpSeconds: Double = 0.20,
        amplitudeDBFS: Double = -12.0,
        syncChirpStartHz: Double = 2_000.0,
        syncChirpEndHz: Double = 8_000.0,
        tukeyFadeSeconds: Double = 0.030
    ) {
        self.sampleRate = sampleRate
        self.fStartHz = fStartHz
        self.fEndHz = fEndHz
        self.leadSilenceSeconds = leadSilenceSeconds
        self.syncChirpSeconds = syncChirpSeconds
        self.guardSeconds = guardSeconds
        self.sweepSeconds = sweepSeconds
        self.tailSilenceSeconds = tailSilenceSeconds
        self.trailingChirpSeconds = trailingChirpSeconds
        self.amplitudeLinear = pow(10.0, amplitudeDBFS / 20.0)
        self.syncChirpStartHz = syncChirpStartHz
        self.syncChirpEndHz = syncChirpEndHz
        self.tukeyFadeSeconds = tukeyFadeSeconds
    }

    public var leadSilenceSamples: Int { Int((leadSilenceSeconds * sampleRate).rounded()) }
    public var syncChirpSamples: Int { Int((syncChirpSeconds * sampleRate).rounded()) }
    public var guardSamples: Int { Int((guardSeconds * sampleRate).rounded()) }
    public var sweepSamples: Int { Int((sweepSeconds * sampleRate).rounded()) }
    public var tailSilenceSamples: Int { Int((tailSilenceSeconds * sampleRate).rounded()) }
    public var trailingChirpSamples: Int { Int((trailingChirpSeconds * sampleRate).rounded()) }

    public var leadChirpStartOffset: Int { leadSilenceSamples }
    public var sweepStartOffset: Int { leadSilenceSamples + syncChirpSamples + guardSamples }
    public var trailingChirpStartOffset: Int { sweepStartOffset + sweepSamples + tailSilenceSamples }
    public var expectedChirpLagSamples: Int { trailingChirpStartOffset - leadChirpStartOffset }
    public var totalSamples: Int { trailingChirpStartOffset + trailingChirpSamples }
    public var totalDurationSeconds: Double { Double(totalSamples) / sampleRate }
}

/// Complete calibration stimulus bundle with matched 0 dB-normalized Farina inverse filter.
public struct CalibrationSweepSignals: Sendable {
    public let config: SweepConfiguration
    public let fullSignal: [Float]
    public let syncChirp: [Float]
    public let logSweep: [Float]
    public let inverseFilter: [Float]

    public init(
        config: SweepConfiguration,
        fullSignal: [Float],
        syncChirp: [Float],
        logSweep: [Float],
        inverseFilter: [Float]
    ) {
        self.config = config
        self.fullSignal = fullSignal
        self.syncChirp = syncChirp
        self.logSweep = logSweep
        self.inverseFilter = inverseFilter
    }
}

/// Generates Farina log sweeps, acoustic sync chirps, 0 dB normalized inverse filters,
/// and -18 dBFS pink noise level-check signals.
public enum SweepGenerator {
    /// Generates the full dual-chirp + Farina log sweep signal and its 0 dB-normalized inverse filter.
    public static func generateCalibrationSweep(
        config: SweepConfiguration = SweepConfiguration()
    ) -> CalibrationSweepSignals {
        let syncChirp = makeSyncChirp(config: config)
        let logSweep = makeFarinaLogSweep(config: config)
        let inverseFilter = makeNormalizedInverseFilter(logSweep: logSweep, config: config)

        var full = [Float](repeating: 0.0, count: config.totalSamples)
        let leadOffset = config.leadChirpStartOffset
        for i in 0..<syncChirp.count {
            full[leadOffset + i] = syncChirp[i]
        }
        let sweepOffset = config.sweepStartOffset
        for i in 0..<logSweep.count {
            full[sweepOffset + i] = logSweep[i]
        }
        let trailOffset = config.trailingChirpStartOffset
        for i in 0..<syncChirp.count {
            full[trailOffset + i] = syncChirp[i]
        }

        return CalibrationSweepSignals(
            config: config,
            fullSignal: full,
            syncChirp: syncChirp,
            logSweep: logSweep,
            inverseFilter: inverseFilter
        )
    }

    /// Generates a deterministic 1.0 s -18 dBFS RMS pink noise signal for playback level check.
    public static func generatePinkNoiseCheck(
        durationSeconds: Double = 1.0,
        sampleRate: Double = 48_000.0,
        targetRMSDBFS: Double = -18.0,
        seed: UInt64 = 0xA3C0_11CA_5EED_0001
    ) -> [Float] {
        let count = max(1, Int((durationSeconds * sampleRate).rounded()))
        var rng = SplitMix64(seed: seed)
        var raw = [Double](repeating: 0.0, count: count)

        // Paul Kellet refined 7-pole pinking filter (-3 dB/oct)
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
        for i in 0..<count {
            let white = rng.nextUniformMinusOneToOne()
            b0 = 0.99886 * b0 + white * 0.0555179
            b1 = 0.99332 * b1 + white * 0.0750759
            b2 = 0.96900 * b2 + white * 0.1538520
            b3 = 0.86650 * b3 + white * 0.3104856
            b4 = 0.55000 * b4 + white * 0.5329522
            b5 = -0.7616 * b5 - white * 0.0168980
            let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
            b6 = white * 0.115926
            raw[i] = pink
        }

        // Remove DC offset
        let mean = raw.reduce(0.0, +) / Double(count)
        for i in 0..<count { raw[i] -= mean }

        // Apply 20 ms cosine fade-in/out
        let fadeSamples = min(count / 4, Int((0.020 * sampleRate).rounded()))
        if fadeSamples > 1 {
            for i in 0..<fadeSamples {
                let w = 0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeSamples - 1)))
                raw[i] *= w
                raw[count - 1 - i] *= w
            }
        }

        // Scale to exact target RMS
        var sumSq = 0.0
        for v in raw { sumSq += v * v }
        let currentRMS = sqrt(sumSq / Double(count))
        let targetRMS = pow(10.0, targetRMSDBFS / 20.0)
        let gain = currentRMS > 1e-12 ? (targetRMS / currentRMS) : 0.0

        var out = [Float](repeating: 0.0, count: count)
        for i in 0..<count {
            let scaled = max(-0.75, min(0.75, raw[i] * gain))
            out[i] = Float(scaled)
        }
        return out
    }

    // MARK: - Internal Generators

    private static func makeSyncChirp(config: SweepConfiguration) -> [Float] {
        let n = max(1, config.syncChirpSamples)
        let duration = Double(n) / config.sampleRate
        let f1 = config.syncChirpStartHz
        let f2 = config.syncChirpEndHz
        let ratio = log(f2 / f1)
        let lVal = duration / ratio
        var out = [Float](repeating: 0.0, count: n)

        for i in 0..<n {
            let t = Double(i) / config.sampleRate
            let phase = 2.0 * .pi * f1 * lVal * (exp(t / lVal) - 1.0)
            let hann = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / Double(max(1, n - 1))))
            out[i] = Float(config.amplitudeLinear * hann * sin(phase))
        }
        return out
    }

    private static func makeFarinaLogSweep(config: SweepConfiguration) -> [Float] {
        let n = max(1, config.sweepSamples)
        let duration = Double(n) / config.sampleRate
        let f1 = config.fStartHz
        let f2 = config.fEndHz
        let lVal = duration / log(f2 / f1)
        let fadeSamples = min(n / 4, Int((config.tukeyFadeSeconds * config.sampleRate).rounded()))

        var out = [Float](repeating: 0.0, count: n)
        for i in 0..<n {
            let t = Double(i) / config.sampleRate
            let phase = 2.0 * .pi * f1 * lVal * (exp(t / lVal) - 1.0)
            var env = 1.0
            if fadeSamples > 1 {
                if i < fadeSamples {
                    env = 0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeSamples - 1)))
                } else if i >= n - fadeSamples {
                    let rem = n - 1 - i
                    env = 0.5 * (1.0 - cos(.pi * Double(rem) / Double(fadeSamples - 1)))
                }
            }
            out[i] = Float(config.amplitudeLinear * env * sin(phase))
        }
        return out
    }

    /// Farina inverse filter s^-1(t) = s(T - t) * exp(-t / L), normalized via direct FFT passband
    /// so direct-through convolution H(f) = S(f) * S^-1(f) equals 0.0 dB across 200-2000 Hz.
    private static func makeNormalizedInverseFilter(
        logSweep: [Float],
        config: SweepConfiguration
    ) -> [Float] {
        let n = logSweep.count
        guard n > 0 else { return [] }
        let duration = Double(n) / config.sampleRate
        let lVal = duration / log(config.fEndHz / config.fStartHz)

        var inv = [Float](repeating: 0.0, count: n)
        for i in 0..<n {
            let t = Double(i) / config.sampleRate
            let decay = exp(-t / lVal)
            inv[i] = Float(Double(logSweep[n - 1 - i]) * decay)
        }

        // Exact 0 dB direct-through normalization over 200-2000 Hz passband
        let fftLen = nextPowerOfTwo(2 * n)
        let sweepSpec = realFFT(logSweep, fftLength: fftLen)
        let invSpec = realFFT(inv, fftLength: fftLen)
        let binHz = config.sampleRate / Double(fftLen)
        let minBin = max(1, Int((200.0 / binHz).rounded()))
        let maxBin = min(fftLen / 2 - 1, Int((2_000.0 / binHz).rounded()))

        var mags: [Double] = []
        mags.reserveCapacity(max(0, maxBin - minBin + 1))
        for k in minBin...maxBin {
            let sr = Double(sweepSpec.real[k])
            let si = Double(sweepSpec.imag[k])
            let ir = Double(invSpec.real[k])
            let ii = Double(invSpec.imag[k])
            // Complex product magnitude = |S(k)| * |S^-1(k)|
            let mag = hypot(sr, si) * hypot(ir, ii)
            if mag.isFinite && mag > 1e-12 {
                mags.append(mag)
            }
        }
        mags.sort()
        let medianGain = mags.isEmpty ? 1.0 : mags[mags.count / 2]
        if medianGain > 1e-12 {
            var scale = Float(1.0 / medianGain)
            vDSP_vsmul(inv, 1, &scale, &inv, 1, vDSP_Length(n))
        }
        return inv
    }

    // MARK: - Lightweight FFT Helper

    public static func nextPowerOfTwo(_ n: Int) -> Int {
        var p = 1
        while p < n { p <<= 1 }
        return max(p, 2)
    }

    public static func realFFT(_ signal: [Float], fftLength: Int) -> (real: [Float], imag: [Float]) {
        let log2n = vDSP_Length(round(log2(Double(fftLength))))
        let half = fftLength / 2
        var padded = [Float](repeating: 0.0, count: fftLength)
        let copyCount = min(signal.count, fftLength)
        for i in 0..<copyCount { padded[i] = signal[i] }

        var real = [Float](repeating: 0.0, count: half)
        var imag = [Float](repeating: 0.0, count: half)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return (real, imag)
        }
        defer { vDSP_destroy_fftsetup(setup) }

        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                padded.withUnsafeBufferPointer { pBuf in
                    pBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                // vDSP forward real FFT scales by 2.0; normalize by 0.5 to match standard DFT
                var halfScale: Float = 0.5
                vDSP_vsmul(split.realp, 1, &halfScale, split.realp, 1, vDSP_Length(half))
                vDSP_vsmul(split.imagp, 1, &halfScale, split.imagp, 1, vDSP_Length(half))
            }
        }
        return (real, imag)
    }
}

/// Deterministic 64-bit SplitMix PRNG for reproducible test & pink noise synthesis.
struct SplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextUniformMinusOneToOne() -> Double {
        let u = Double(nextUInt64() >> 11) / Double(1 << 53)
        return u * 2.0 - 1.0
    }
}
