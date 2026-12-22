import Foundation

/// Display-ready frequency response curve and acoustic summary metrics for a specific intensity tier.
public struct TierCurveDisplayMetrics: Sendable, Equatable {
    public let afterCurve: FrequencyResponseCurve
    public let smoothnessImprovementPercent: Int
    public let effectivePeakReductionDB: Double
    public let stdDevAfterDB: Double
    public let midHighDeltaDB: Double
    public let isMeasuredForCurrentTier: Bool

    public init(
        afterCurve: FrequencyResponseCurve,
        smoothnessImprovementPercent: Int,
        effectivePeakReductionDB: Double,
        stdDevAfterDB: Double,
        midHighDeltaDB: Double,
        isMeasuredForCurrentTier: Bool
    ) {
        self.afterCurve = afterCurve
        self.smoothnessImprovementPercent = smoothnessImprovementPercent
        self.effectivePeakReductionDB = effectivePeakReductionDB
        self.stdDevAfterDB = stdDevAfterDB
        self.midHighDeltaDB = midHighDeltaDB
        self.isMeasuredForCurrentTier = isMeasuredForCurrentTier
    }

    /// Evaluates the display curve and metrics for `activePreset` against `report`.
    /// - When `activePreset` matches `verifiedIntensity` (and `report.verified` is true), returns the
    ///   real closed-loop measured curve `report.H_B_est` and measured metrics (`isMeasuredForCurrentTier = true`).
    /// - When switched to any other tier (e.g. `.gentle` or `.strong`), synthesizes
    ///   `H_A_avg(f) + PEQSolver.combinedMagnitudeDB(of: activePreset.sections, at: f, sampleRate: sampleRate)`
    ///   and recomputes smoothness improvement, primary peak reduction, low-frequency std dev, and mid-high delta
    ///   (`isMeasuredForCurrentTier = false`).
    public static func evaluate(
        report: ClosedLoopVerificationReport,
        activePreset: FilterPreset?,
        verifiedIntensity: CalibrationIntensity = .standard,
        sampleRate: Double = 48_000.0
    ) -> TierCurveDisplayMetrics {
        guard let preset = activePreset else {
            return TierCurveDisplayMetrics(
                afterCurve: report.H_B_est,
                smoothnessImprovementPercent: report.smoothnessImprovementPercent,
                effectivePeakReductionDB: report.effectivePeakReductionDB,
                stdDevAfterDB: report.stdDevAfterDB,
                midHighDeltaDB: report.midHighDeltaDB,
                isMeasuredForCurrentTier: report.verified
            )
        }

        if preset.intensity == verifiedIntensity && report.verified {
            return TierCurveDisplayMetrics(
                afterCurve: report.H_B_est,
                smoothnessImprovementPercent: report.smoothnessImprovementPercent,
                effectivePeakReductionDB: report.effectivePeakReductionDB,
                stdDevAfterDB: report.stdDevAfterDB,
                midHighDeltaDB: report.midHighDeltaDB,
                isMeasuredForCurrentTier: true
            )
        }

        let effectiveSampleRate = sampleRate > 0 ? sampleRate : 48_000.0
        let baseFreqs = report.H_A_avg.frequenciesHz
        let evalFreqs: [Double]
        if baseFreqs.count >= 128 {
            evalFreqs = baseFreqs
        } else {
            let minF = max(20.0, baseFreqs.first ?? 20.0)
            let maxF = max(minF * 1.1, baseFreqs.last ?? 20_000.0)
            evalFreqs = Deconvolver.canonicalFrequencyGrid(count: 192, minHz: minF, maxHz: maxF)
        }

        let synthesizedMags = evalFreqs.map { f -> Double in
            let beforeDB = report.H_A_avg.magnitudeDB(at: f) ?? 0.0
            let filterDB = PEQSolver.combinedMagnitudeDB(
                of: preset.sections,
                at: f,
                sampleRate: effectiveSampleRate
            )
            return beforeDB + filterDB
        }
        let afterCurve = FrequencyResponseCurve(frequenciesHz: evalFreqs, magnitudesDB: synthesizedMags)

        let lfCutoffHz = PEQSolver.detectLowFrequencyCutoffHz(from: report.H_A_avg)
        let effectiveLowMinHz = min(295.0, max(25.0, lfCutoffHz))
        let lowGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: effectiveLowMinHz, maxHz: 300.0)
        let midHighGrid = Deconvolver.canonicalFrequencyGrid(count: 64, minHz: 400.0, maxHz: 4_000.0)

        let beforeRes = lowGrid.map {
            (report.H_A_avg.magnitudeDB(at: $0) ?? 0.0) - (report.targetCurve.magnitudeDB(at: $0) ?? 0.0)
        }
        let afterRes = lowGrid.map {
            (afterCurve.magnitudeDB(at: $0) ?? 0.0) - (report.targetCurve.magnitudeDB(at: $0) ?? 0.0)
        }

        let stdBefore = standardDeviation(beforeRes)
        let stdAfter = standardDeviation(afterRes)

        let improvementPct: Int
        if stdBefore > 1e-6 {
            let rawPct = ((stdBefore - stdAfter) / stdBefore) * 100.0
            improvementPct = Int(max(0.0, min(100.0, rawPct)).rounded())
        } else {
            improvementPct = 0
        }

        let peakCutDB = PEQSolver.combinedMagnitudeDB(
            of: preset.sections,
            at: report.primaryPeakFrequencyHz,
            sampleRate: effectiveSampleRate
        )

        var midHighSum = 0.0
        for f in midHighGrid {
            midHighSum += abs(
                PEQSolver.combinedMagnitudeDB(
                    of: preset.sections,
                    at: f,
                    sampleRate: effectiveSampleRate
                )
            )
        }
        let midHighDelta = midHighGrid.isEmpty ? 0.0 : (midHighSum / Double(midHighGrid.count))

        return TierCurveDisplayMetrics(
            afterCurve: afterCurve,
            smoothnessImprovementPercent: improvementPct,
            effectivePeakReductionDB: peakCutDB,
            stdDevAfterDB: stdAfter,
            midHighDeltaDB: midHighDelta,
            isMeasuredForCurrentTier: false
        )
    }

    private static func standardDeviation(_ values: [Double]) -> Double {
        guard values.count > 1 else { return 0.0 }
        let mean = values.reduce(0.0, +) / Double(values.count)
        let variance = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(variance)
    }
}
