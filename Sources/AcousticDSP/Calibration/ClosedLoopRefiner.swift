import Foundation

/// Output of the A/B closed-loop physical verification and residual refinement engine.
public struct ClosedLoopRefinementOutcome: Sendable, Equatable {
    public let finalPreset: FilterPreset
    public let report: ClosedLoopVerificationReport

    public init(finalPreset: FilterPreset, report: ClosedLoopVerificationReport) {
        self.finalPreset = finalPreset
        self.report = report
    }
}

/// Closed-loop A/B physical verification and damped residual refinement engine.
/// Strictly enforces frozen-spec-addendum.md section 2 (P0-2):
/// 1. Forces makeupGainDB = 0.0 during B-state verification sweeps.
/// 2. Verifies physical DSP effectiveness via same-point differential:
///    delta_obs(f*) = H_B_center(f*) - H_A_center(f*).
/// 3. Projects residual back onto spatial average:
///    H_B_est(f) = H_A_avg(f) + (H_B_center(f) - H_A_center(f)), R(f) = H_B_est(f) - T(f).
/// 4. Handles flat-room bypass when max predicted cut < 2.0 dB.
public enum ClosedLoopRefiner {
    public static let dampingAlpha: Double = 0.65
    public static let flatRoomThresholdDB: Double = 2.0
    public static let flatRoomMaxDeltaDB: Double = 1.5
    public static let minEffectiveCutDB: Double = -1.5
    public static let minEffectiveRatio: Double = 0.35

    /// Executes physical B-state verification and 1-2 rounds of damped residual convergence.
    /// `measureBStateCenter` receives a verification preset with `makeupGainDB == 0.0`,
    /// applies it to the real DSP with `loudnessAlignOn = false`, plays the sweep, and returns `H_B_center`.
    public static func verifyAndRefine(
        H_A_center: FrequencyResponseCurve,
        H_A_avg: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        initialPreset: FilterPreset,
        intensity: CalibrationIntensity,
        sampleRate: Double = 48_000.0,
        maxRounds: Int = 2,
        measureBStateCenter: @Sendable (FilterPreset) async throws -> FrequencyResponseCurve
    ) async throws -> ClosedLoopRefinementOutcome {
        let clampedMaxRounds = max(1, min(2, maxRounds))
        let evalGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: 25.0, maxHz: 300.0)

        let primary = findPrimaryPeak(
            sections: initialPreset.sections,
            H_A_avg: H_A_avg,
            targetCurve: targetCurve,
            evalGrid: evalGrid,
            sampleRate: sampleRate
        )

        var currentPreset = LoudnessMatcher.verificationPreset(from: initialPreset)
        var latestHBCenter = try await measureBStateCenter(currentPreset)

        // Branch A: Flat room bypass (max theoretical cut < 2.0 dB)
        if abs(primary.predictedCutDB) < flatRoomThresholdDB || currentPreset.sections.isEmpty {
            let maxAbsDelta = maxAbsDifference(
                curveA: H_A_center,
                curveB: latestHBCenter,
                over: evalGrid
            )
            let passed = maxAbsDelta < flatRoomMaxDeltaDB
            let latestHBEst = projectToSpatialAverage(
                H_A_avg: H_A_avg,
                H_A_center: H_A_center,
                H_B_center: latestHBCenter
            )
            let finalPreset = LoudnessMatcher.auditionPreset(from: currentPreset, sampleRate: sampleRate)
            let report = buildReport(
                H_A_center: H_A_center,
                H_A_avg: H_A_avg,
                H_B_center: latestHBCenter,
                H_B_est: latestHBEst,
                targetCurve: targetCurve,
                primaryFreqHz: primary.frequencyHz,
                predictedCutDB: primary.predictedCutDB,
                effectiveCutDB: (latestHBCenter.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
                    - (H_A_center.magnitudeDB(at: primary.frequencyHz) ?? 0.0),
                flatRoomBypass: true,
                convergedRounds: 1,
                verified: passed,
                failureReason: passed ? nil : "平直房间校验偏差超过 1.5 dB，请检查音箱或麦克风链路"
            )
            return ClosedLoopRefinementOutcome(finalPreset: finalPreset, report: report)
        }

        // Branch B: Physical effectiveness gate via same-point differential
        let deltaObs = (latestHBCenter.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
            - (H_A_center.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
        let ratio = abs(deltaObs) / max(abs(primary.predictedCutDB), 1e-6)
        if deltaObs > minEffectiveCutDB || ratio < minEffectiveRatio {
            let latestHBEst = projectToSpatialAverage(
                H_A_avg: H_A_avg,
                H_A_center: H_A_center,
                H_B_center: latestHBCenter
            )
            let report = buildReport(
                H_A_center: H_A_center,
                H_A_avg: H_A_avg,
                H_B_center: latestHBCenter,
                H_B_est: latestHBEst,
                targetCurve: targetCurve,
                primaryFreqHz: primary.frequencyHz,
                predictedCutDB: primary.predictedCutDB,
                effectiveCutDB: deltaObs,
                flatRoomBypass: false,
                convergedRounds: 1,
                verified: false,
                failureReason: "DSP 物理链路未生效：实测主驻波衰减不足（目标 \(String(format: "%.1f", primary.predictedCutDB)) dB，实测 \(String(format: "%.1f", deltaObs)) dB），请确认输出设备与麦克风位置"
            )
            return ClosedLoopRefinementOutcome(finalPreset: initialPreset, report: report)
        }

        // Spatial-average residual projection & 1-2 round damped refinement
        var latestHBEst = projectToSpatialAverage(
            H_A_avg: H_A_avg,
            H_A_center: H_A_center,
            H_B_center: latestHBCenter
        )
        var completedRounds = 1

        while completedRounds < clampedMaxRounds {
            if isConverged(
                H_B_est: latestHBEst,
                targetCurve: targetCurve,
                sections: currentPreset.sections,
                intensity: intensity,
                evalGrid: evalGrid
            ) {
                break
            }
            let refinedSections = refineSectionsOnce(
                sections: currentPreset.sections,
                H_B_est: latestHBEst,
                targetCurve: targetCurve,
                intensity: intensity,
                evalGrid: evalGrid
            )
            currentPreset = FilterPreset(
                intensity: intensity,
                sections: refinedSections,
                makeupGainDB: 0.0
            )
            latestHBCenter = try await measureBStateCenter(currentPreset)
            latestHBEst = projectToSpatialAverage(
                H_A_avg: H_A_avg,
                H_A_center: H_A_center,
                H_B_center: latestHBCenter
            )
            completedRounds += 1
        }

        // Re-enable loudness alignment for final audition delivery
        let finalPreset = LoudnessMatcher.auditionPreset(from: currentPreset, sampleRate: sampleRate)
        let finalEffectiveCut = (latestHBCenter.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
            - (H_A_center.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
        let report = buildReport(
            H_A_center: H_A_center,
            H_A_avg: H_A_avg,
            H_B_center: latestHBCenter,
            H_B_est: latestHBEst,
            targetCurve: targetCurve,
            primaryFreqHz: primary.frequencyHz,
            predictedCutDB: primary.predictedCutDB,
            effectiveCutDB: finalEffectiveCut,
            flatRoomBypass: false,
            convergedRounds: completedRounds,
            verified: true,
            failureReason: nil
        )
        return ClosedLoopRefinementOutcome(finalPreset: finalPreset, report: report)
    }

    // MARK: - Pure Math Building Blocks

    /// H_B_est(f) = H_A_avg(f) + (H_B_center(f) - H_A_center(f))
    /// Guards against deep-null noise-floor subtraction artifacts (e.g., -144 dB vs -26 dB -> +118 dB).
    public static func projectToSpatialAverage(
        H_A_avg: FrequencyResponseCurve,
        H_A_center: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve
    ) -> FrequencyResponseCurve {
        let freqs = H_A_avg.frequenciesHz
        let refDB = midbandReferenceDB(of: H_A_center) ?? midbandReferenceDB(of: H_A_avg) ?? 0.0
        let deepNullFloorDB = refDB - 45.0

        var mags = [Double](repeating: 0.0, count: freqs.count)
        for i in 0..<freqs.count {
            let f = freqs[i]
            let aAvg = H_A_avg.magnitudesDB[i]
            let aCenter = H_A_center.magnitudeDB(at: f) ?? aAvg
            let bCenter = H_B_center.magnitudeDB(at: f) ?? aCenter

            let delta: Double
            if !aCenter.isFinite || !bCenter.isFinite || aCenter < deepNullFloorDB || bCenter < deepNullFloorDB {
                delta = 0.0
            } else {
                let rawDelta = bCenter - aCenter
                if f > 400.0 && abs(rawDelta) > 12.0 {
                    delta = max(-6.0, min(6.0, rawDelta))
                } else {
                    delta = max(-24.0, min(18.0, rawDelta))
                }
            }
            mags[i] = aAvg + delta
        }
        return FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: mags,
            sampleRate: H_A_avg.sampleRate
        )
    }

    private static func midbandReferenceDB(of curve: FrequencyResponseCurve) -> Double? {
        let midVals = zip(curve.frequenciesHz, curve.magnitudesDB)
            .filter { $0.0 >= 300.0 && $0.0 <= 2_000.0 && $0.1.isFinite }
            .map(\.1)
            .sorted()
        if !midVals.isEmpty {
            return midVals[midVals.count / 2]
        }
        let allVals = curve.magnitudesDB.filter(\.isFinite).sorted()
        guard !allVals.isEmpty else { return nil }
        return allVals[allVals.count / 2]
    }

    /// Single damped residual update step (alpha = 0.65).
    public static func refineSectionsOnce(
        sections: [BiquadSection],
        H_B_est: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        intensity: CalibrationIntensity,
        evalGrid: [Double]
    ) -> [BiquadSection] {
        var updated = sections.map { s -> BiquadSection in
            let hb = H_B_est.magnitudeDB(at: s.frequencyHz) ?? 0.0
            let t = targetCurve.magnitudeDB(at: s.frequencyHz) ?? 0.0
            let residual = hb - t
            var newGain = s.gainDB
            if residual > 1.0 {
                // Under-cut: deepen attenuation with damping
                newGain = max(intensity.maxCutDB, s.gainDB - dampingAlpha * residual)
            } else if residual < -1.5 {
                // Over-cut: pull back toward 0 dB with damping
                newGain = min(0.0, s.gainDB - dampingAlpha * residual)
            }
            return BiquadSection(id: s.id, frequencyHz: s.frequencyHz, gainDB: newGain, q: s.q)
        }

        // Uncovered secondary peak > +2.5 dB when stage budget allows
        if updated.count < intensity.maxStages {
            var bestFreq: Double?
            var bestResidual = 2.5
            for f in evalGrid {
                let isCovered = updated.contains { abs(log2(f / $0.frequencyHz)) < (1.0 / 6.0) }
                if isCovered { continue }
                let r = (H_B_est.magnitudeDB(at: f) ?? 0.0) - (targetCurve.magnitudeDB(at: f) ?? 0.0)
                if r > bestResidual {
                    bestResidual = r
                    bestFreq = f
                }
            }
            if let fNew = bestFreq {
                let gNew = max(intensity.maxCutDB, -dampingAlpha * bestResidual)
                let qNew = min(intensity.maxQ, 4.0)
                updated.append(BiquadSection(frequencyHz: fNew, gainDB: gNew, q: qNew))
                updated.sort { $0.frequencyHz < $1.frequencyHz }
            }
        }
        return updated
    }

    private static func isConverged(
        H_B_est: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        sections: [BiquadSection],
        intensity: CalibrationIntensity,
        evalGrid: [Double]
    ) -> Bool {
        let maxAllowedPositive = intensity.triggerThresholdDB + 0.5
        for f in evalGrid {
            let r = (H_B_est.magnitudeDB(at: f) ?? 0.0) - (targetCurve.magnitudeDB(at: f) ?? 0.0)
            if r > maxAllowedPositive { return false }
        }
        for s in sections {
            let r = (H_B_est.magnitudeDB(at: s.frequencyHz) ?? 0.0)
                - (targetCurve.magnitudeDB(at: s.frequencyHz) ?? 0.0)
            if r < -2.0 { return false }
        }
        return true
    }

    private static func findPrimaryPeak(
        sections: [BiquadSection],
        H_A_avg: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        evalGrid: [Double],
        sampleRate: Double
    ) -> (frequencyHz: Double, predictedCutDB: Double) {
        if let deepest = sections.min(by: { $0.gainDB < $1.gainDB }) {
            let cut = PEQSolver.combinedMagnitudeDB(
                of: sections,
                at: deepest.frequencyHz,
                sampleRate: sampleRate
            )
            return (deepest.frequencyHz, cut)
        }
        var bestFreq = 80.0
        var bestExcess = -Double.greatestFiniteMagnitude
        for f in evalGrid {
            let ex = (H_A_avg.magnitudeDB(at: f) ?? 0.0) - (targetCurve.magnitudeDB(at: f) ?? 0.0)
            if ex > bestExcess {
                bestExcess = ex
                bestFreq = f
            }
        }
        return (bestFreq, 0.0)
    }

    private static func maxAbsDifference(
        curveA: FrequencyResponseCurve,
        curveB: FrequencyResponseCurve,
        over freqs: [Double]
    ) -> Double {
        var maxDiff = 0.0
        for f in freqs {
            let a = curveA.magnitudeDB(at: f) ?? 0.0
            let b = curveB.magnitudeDB(at: f) ?? 0.0
            maxDiff = max(maxDiff, abs(b - a))
        }
        return maxDiff
    }

    private static func buildReport(
        H_A_center: FrequencyResponseCurve,
        H_A_avg: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve,
        H_B_est: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        primaryFreqHz: Double,
        predictedCutDB: Double,
        effectiveCutDB: Double,
        flatRoomBypass: Bool,
        convergedRounds: Int,
        verified: Bool,
        failureReason: String?
    ) -> ClosedLoopVerificationReport {
        let lowGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: 25.0, maxHz: 300.0)
        let midHighGrid = Deconvolver.canonicalFrequencyGrid(count: 64, minHz: 300.0, maxHz: 4_000.0)

        let beforeRes = lowGrid.map { (H_A_avg.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0) }
        let afterRes = lowGrid.map { (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0) }

        let peakBefore = max(0.0, beforeRes.max() ?? 0.0)
        let peakAfter = max(0.0, afterRes.max() ?? 0.0)
        let stdBefore = standardDeviation(beforeRes)
        let stdAfter = standardDeviation(afterRes)

        var midHighSum = 0.0
        for f in midHighGrid {
            let a = H_A_avg.magnitudeDB(at: f) ?? 0.0
            let b = H_B_est.magnitudeDB(at: f) ?? a
            midHighSum += abs(b - a)
        }
        let midHighDelta = midHighGrid.isEmpty ? 0.0 : (midHighSum / Double(midHighGrid.count))

        let improvementPct: Int
        if stdBefore > 1e-6 {
            let rawPct = ((stdBefore - stdAfter) / stdBefore) * 100.0
            improvementPct = Int(max(0.0, min(100.0, rawPct)).rounded())
        } else {
            improvementPct = 0
        }

        return ClosedLoopVerificationReport(
            H_A_center: H_A_center,
            H_A_avg: H_A_avg,
            H_B_center: H_B_center,
            H_B_est: H_B_est,
            targetCurve: targetCurve,
            primaryPeakFrequencyHz: primaryFreqHz,
            predictedPeakReductionDB: predictedCutDB,
            effectivePeakReductionDB: effectiveCutDB,
            peakExcessBeforeDB: peakBefore,
            peakExcessAfterDB: peakAfter,
            stdDevBeforeDB: stdBefore,
            stdDevAfterDB: stdAfter,
            midHighDeltaDB: midHighDelta,
            smoothnessImprovementPercent: improvementPct,
            flatRoomBypass: flatRoomBypass,
            convergedRounds: convergedRounds,
            verified: verified,
            failureReason: failureReason
        )
    }

    private static func standardDeviation(_ values: [Double]) -> Double {
        guard values.count > 1 else { return 0.0 }
        let mean = values.reduce(0.0, +) / Double(values.count)
        let variance = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(variance)
    }
}
