import Accelerate
import Foundation

/// Ambient noise floor diagnostic result before sweep playback.
public struct NoiseCheckReport: Sendable, Equatable {
    public let broadbandNoiseDBFS: Double
    public let lowBandNoiseDBFS: Double
    public let issue: AudioEnvironmentIssue?
    public let passed: Bool

    public init(
        broadbandNoiseDBFS: Double,
        lowBandNoiseDBFS: Double,
        issue: AudioEnvironmentIssue?,
        passed: Bool
    ) {
        self.broadbandNoiseDBFS = broadbandNoiseDBFS
        self.lowBandNoiseDBFS = lowBandNoiseDBFS
        self.issue = issue
        self.passed = passed
    }
}

/// Playback volume & clipping diagnostic result during 1.0 s -18 dBFS pink noise check.
public struct LevelCheckReport: Sendable, Equatable {
    public let peakDBFS: Double
    public let rmsDBFS: Double
    public let clipped: Bool
    public let issue: AudioEnvironmentIssue?
    public let passed: Bool

    public init(
        peakDBFS: Double,
        rmsDBFS: Double,
        clipped: Bool,
        issue: AudioEnvironmentIssue?,
        passed: Bool
    ) {
        self.peakDBFS = peakDBFS
        self.rmsDBFS = rmsDBFS
        self.clipped = clipped
        self.issue = issue
        self.passed = passed
    }
}

/// Post-sweep SNR, PSNR, clipping, and equivalent coherence gate report.
public struct SweepQualityReport: Sendable, Equatable {
    public let snr20To300HzDB: Double
    public let psnrDB: Double
    public let coherence20To300Hz: Double
    public let clipped: Bool
    public let passed: Bool
    public let issue: AudioEnvironmentIssue?
    public let failureMessage: String?

    public init(
        snr20To300HzDB: Double,
        psnrDB: Double,
        coherence20To300Hz: Double,
        clipped: Bool,
        passed: Bool,
        issue: AudioEnvironmentIssue?,
        failureMessage: String?
    ) {
        self.snr20To300HzDB = snr20To300HzDB
        self.psnrDB = psnrDB
        self.coherence20To300Hz = coherence20To300Hz
        self.clipped = clipped
        self.passed = passed
        self.issue = issue
        self.failureMessage = failureMessage
    }
}

/// Pre-measurement noise/level checks and sweep SNR/coherence quality gating
/// aligned with frozen-spec-addendum.md section 2.
public enum SignalQualityGate {
    public static let micSilentThresholdDBFS: Double = -90.0
    public static let maxAmbientNoiseDBFS: Double = -38.0
    public static let minPlaybackPeakDBFS: Double = -28.0
    public static let maxPlaybackPeakDBFS: Double = -3.0
    public static let clippingThresholdDBFS: Double = -0.5

    public static let minSweepSNRDB: Double = 15.0
    public static let minSweepPSNRDB: Double = 20.0
    public static let minCoherence20To300Hz: Double = 0.85

    /// Equivalent coherence gamma^2 = SNR / (1 + SNR) from SNR in dB.
    public static func equivalentCoherence(snrDB: Double) -> Double {
        if !snrDB.isFinite { return 0.0 }
        let snrLin = pow(10.0, snrDB / 10.0)
        return snrLin / (1.0 + snrLin)
    }

    /// Evaluates ambient noise floor (broadband and 20-300 Hz band).
    public static func evaluateNoiseFloor(
        samples: [Float],
        sampleRate: Double = 48_000.0
    ) -> NoiseCheckReport {
        guard !samples.isEmpty else {
            return NoiseCheckReport(
                broadbandNoiseDBFS: -120.0,
                lowBandNoiseDBFS: -120.0,
                issue: .micSilent,
                passed: false
            )
        }
        let broadbandDB = rmsDBFS(samples)
        let lowBandDB = bandRMSDBFS(samples, sampleRate: sampleRate, fLow: 20.0, fHigh: 300.0)

        if broadbandDB < micSilentThresholdDBFS {
            return NoiseCheckReport(
                broadbandNoiseDBFS: broadbandDB,
                lowBandNoiseDBFS: lowBandDB,
                issue: .micSilent,
                passed: false
            )
        }
        if broadbandDB > maxAmbientNoiseDBFS {
            return NoiseCheckReport(
                broadbandNoiseDBFS: broadbandDB,
                lowBandNoiseDBFS: lowBandDB,
                issue: .tooNoisy,
                passed: false
            )
        }
        return NoiseCheckReport(
            broadbandNoiseDBFS: broadbandDB,
            lowBandNoiseDBFS: lowBandDB,
            issue: nil,
            passed: true
        )
    }

    /// Evaluates recorded playback level and clipping during the pink noise check.
    public static func evaluatePlaybackLevel(samples: [Float]) -> LevelCheckReport {
        guard !samples.isEmpty else {
            return LevelCheckReport(
                peakDBFS: -120.0,
                rmsDBFS: -120.0,
                clipped: false,
                issue: .micSilent,
                passed: false
            )
        }
        let peakDB = peakDBFS(samples)
        let rmsDB = rmsDBFS(samples)
        let clipped = peakDB >= clippingThresholdDBFS

        if clipped || peakDB > maxPlaybackPeakDBFS {
            return LevelCheckReport(
                peakDBFS: peakDB,
                rmsDBFS: rmsDB,
                clipped: clipped,
                issue: .volumeTooLoud,
                passed: false
            )
        }
        if peakDB < minPlaybackPeakDBFS {
            return LevelCheckReport(
                peakDBFS: peakDB,
                rmsDBFS: rmsDB,
                clipped: false,
                issue: .volumeTooLow,
                passed: false
            )
        }
        return LevelCheckReport(
            peakDBFS: peakDB,
            rmsDBFS: rmsDB,
            clipped: false,
            issue: nil,
            passed: true
        )
    }

    /// Evaluates sweep recording quality: clipping, 20-300 Hz SNR >= 15 dB, PSNR >= 20 dB,
    /// and equivalent coherence gamma^2 >= 0.85.
    public static func evaluateSweepQuality(
        rawRecording: [Float],
        deconvolution: DeconvolutionResult
    ) -> SweepQualityReport {
        let peakDB = peakDBFS(rawRecording)
        let clipped = peakDB >= clippingThresholdDBFS
        let snr = deconvolution.snrDB
        let psnr = deconvolution.psnrDB
        let coh = deconvolution.coherence20To300Hz

        if clipped {
            return SweepQualityReport(
                snr20To300HzDB: snr,
                psnrDB: psnr,
                coherence20To300Hz: coh,
                clipped: true,
                passed: false,
                issue: .volumeTooLoud,
                failureMessage: "测音音量过大发生削波，请稍微调低音箱音量后重试"
            )
        }
        if snr < minSweepSNRDB || coh < minCoherence20To300Hz || psnr < minSweepPSNRDB {
            return SweepQualityReport(
                snr20To300HzDB: snr,
                psnrDB: psnr,
                coherence20To300Hz: coh,
                clipped: false,
                passed: false,
                issue: .sweepFailed,
                failureMessage: "测音信噪比或相干度不足，请保持环境安静并重测该点"
            )
        }
        return SweepQualityReport(
            snr20To300HzDB: snr,
            psnrDB: psnr,
            coherence20To300Hz: coh,
            clipped: false,
            passed: true,
            issue: nil,
            failureMessage: nil
        )
    }

    // MARK: - Helpers

    public static func rmsDBFS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -120.0 }
        var sumSq: Float = 0.0
        vDSP_svesq(samples, 1, &sumSq, vDSP_Length(samples.count))
        let rms = sqrt(Double(sumSq) / Double(samples.count))
        return max(-120.0, 20.0 * log10(max(rms, 1e-6)))
    }

    public static func peakDBFS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -120.0 }
        var maxVal: Float = 0.0
        vDSP_maxmgv(samples, 1, &maxVal, vDSP_Length(samples.count))
        return max(-120.0, 20.0 * log10(max(Double(maxVal), 1e-6)))
    }

    private static func bandRMSDBFS(
        _ samples: [Float],
        sampleRate: Double,
        fLow: Double,
        fHigh: Double
    ) -> Double {
        guard samples.count >= 64, sampleRate > 0 else { return rmsDBFS(samples) }
        let fftLen = SweepGenerator.nextPowerOfTwo(min(samples.count, 16_384))
        let slice = Array(samples.prefix(fftLen))
        let spec = SweepGenerator.realFFT(slice, fftLength: fftLen)
        let binHz = sampleRate / Double(fftLen)
        let kStart = max(1, Int(floor(fLow / binHz)))
        let kEnd = min(fftLen / 2 - 1, Int(ceil(fHigh / binHz)))
        guard kStart <= kEnd else { return -120.0 }

        // Parseval: sum |X[k]|^2 * 2 / N^2 for one-sided bins k in [1, N/2 - 1]
        var powerSum = 0.0
        for k in kStart...kEnd {
            let r = Double(spec.real[k])
            let i = Double(spec.imag[k])
            powerSum += (r * r + i * i)
        }
        let bandMS = (2.0 * powerSum) / Double(fftLen * fftLen)
        return max(-120.0, 10.0 * log10(max(bandMS, 1e-12)))
    }
}
