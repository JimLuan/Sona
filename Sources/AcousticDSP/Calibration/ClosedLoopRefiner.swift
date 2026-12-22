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
    public static let maxAllowedMidbandOffsetDB: Double = 6.0
    public static let midbandCheckMinHz: Double = 400.0
    public static let midbandCheckMaxHz: Double = 2_000.0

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
        let lfCutoffHz = PEQSolver.detectLowFrequencyCutoffHz(from: H_A_avg)
        let effectiveMinHz = min(PEQSolver.maxFilterHz - 5.0, max(PEQSolver.minFilterHz, lfCutoffHz))
        let evalGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: effectiveMinHz, maxHz: 300.0)

        let primary = findPrimaryPeak(
            sections: initialPreset.sections,
            H_A_avg: H_A_avg,
            targetCurve: targetCurve,
            evalGrid: evalGrid,
            sampleRate: sampleRate
        )

        var currentPreset = LoudnessMatcher.verificationPreset(from: initialPreset)
        var latestHBCenter = try await measureBStateCenter(currentPreset)
        var midbandOffsetDB = computeMidbandOffsetDB(H_A_center: H_A_center, H_B_center: latestHBCenter)

        // Midband level consistency gate (400 Hz - 2 kHz): reject > 6.0 dB full-band drift
        if abs(midbandOffsetDB) > maxAllowedMidbandOffsetDB {
            let report = buildReport(
                H_A_center: H_A_center,
                H_A_avg: H_A_avg,
                H_B_center: latestHBCenter,
                H_B_est: H_A_avg,
                targetCurve: targetCurve,
                primaryFreqHz: primary.frequencyHz,
                predictedCutDB: primary.predictedCutDB,
                effectiveCutDB: 0.0,
                flatRoomBypass: false,
                convergedRounds: 1,
                verified: false,
                failureReason: midbandOffsetFailureReason(offsetDB: midbandOffsetDB)
            )
            return ClosedLoopRefinementOutcome(finalPreset: initialPreset, report: report)
        }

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
                H_B_center: latestHBCenter,
                midbandOffsetDB: midbandOffsetDB,
                appliedSections: currentPreset.sections,
                sampleRate: sampleRate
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
                effectiveCutDB: ((latestHBCenter.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
                    - (H_A_center.magnitudeDB(at: primary.frequencyHz) ?? 0.0)) - midbandOffsetDB,
                flatRoomBypass: true,
                convergedRounds: 1,
                verified: passed,
                failureReason: passed ? nil : "平直房间校验偏差超过 1.5 dB，请检查音箱或麦克风链路"
            )
            return ClosedLoopRefinementOutcome(finalPreset: finalPreset, report: report)
        }

        // Branch B: Physical effectiveness gate via midband-aligned same-point differential
        let deltaObs = ((latestHBCenter.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
            - (H_A_center.magnitudeDB(at: primary.frequencyHz) ?? 0.0)) - midbandOffsetDB
        let ratio = abs(deltaObs) / max(abs(primary.predictedCutDB), 1e-6)
        if deltaObs > minEffectiveCutDB || ratio < minEffectiveRatio {
            let latestHBEst = projectToSpatialAverage(
                H_A_avg: H_A_avg,
                H_A_center: H_A_center,
                H_B_center: latestHBCenter,
                midbandOffsetDB: midbandOffsetDB,
                appliedSections: currentPreset.sections,
                sampleRate: sampleRate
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
            H_B_center: latestHBCenter,
            midbandOffsetDB: midbandOffsetDB,
            appliedSections: currentPreset.sections,
            sampleRate: sampleRate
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
                evalGrid: evalGrid,
                sampleRate: sampleRate
            )
            currentPreset = FilterPreset(
                intensity: intensity,
                sections: refinedSections,
                makeupGainDB: 0.0
            )
            latestHBCenter = try await measureBStateCenter(currentPreset)
            midbandOffsetDB = computeMidbandOffsetDB(H_A_center: H_A_center, H_B_center: latestHBCenter)
            if abs(midbandOffsetDB) > maxAllowedMidbandOffsetDB {
                let report = buildReport(
                    H_A_center: H_A_center,
                    H_A_avg: H_A_avg,
                    H_B_center: latestHBCenter,
                    H_B_est: H_A_avg,
                    targetCurve: targetCurve,
                    primaryFreqHz: primary.frequencyHz,
                    predictedCutDB: primary.predictedCutDB,
                    effectiveCutDB: 0.0,
                    flatRoomBypass: false,
                    convergedRounds: completedRounds + 1,
                    verified: false,
                    failureReason: midbandOffsetFailureReason(offsetDB: midbandOffsetDB)
                )
                return ClosedLoopRefinementOutcome(finalPreset: initialPreset, report: report)
            }
            latestHBEst = projectToSpatialAverage(
                H_A_avg: H_A_avg,
                H_A_center: H_A_center,
                H_B_center: latestHBCenter,
                midbandOffsetDB: midbandOffsetDB,
                appliedSections: currentPreset.sections,
                sampleRate: sampleRate
            )
            completedRounds += 1
        }

        // Re-enable loudness alignment for final audition delivery
        let finalPreset = LoudnessMatcher.auditionPreset(from: currentPreset, sampleRate: sampleRate)
        let finalEffectiveCut = ((latestHBCenter.magnitudeDB(at: primary.frequencyHz) ?? 0.0)
            - (H_A_center.magnitudeDB(at: primary.frequencyHz) ?? 0.0)) - midbandOffsetDB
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

    /// Median level difference (H_B_center - H_A_center) across untouched 400 Hz – 2 kHz midband.
    public static func computeMidbandOffsetDB(
        H_A_center: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve
    ) -> Double {
        let midGrid = Deconvolver.canonicalFrequencyGrid(
            count: 64,
            minHz: midbandCheckMinHz,
            maxHz: midbandCheckMaxHz
        )
        var diffs: [Double] = []
        diffs.reserveCapacity(midGrid.count)
        for f in midGrid {
            guard let a = H_A_center.magnitudeDB(at: f),
                  let b = H_B_center.magnitudeDB(at: f),
                  a.isFinite, b.isFinite else {
                continue
            }
            diffs.append(b - a)
        }
        guard !diffs.isEmpty else { return 0.0 }
        diffs.sort()
        let mid = diffs.count / 2
        if diffs.count % 2 == 1 {
            return diffs[mid]
        }
        return 0.5 * (diffs[mid - 1] + diffs[mid])
    }

    public static func midbandOffsetFailureReason(offsetDB: Double) -> String {
        "B 态复测中频电平异常偏移（\(String(format: "%+.1f", offsetDB)) dB），请保持麦克风位置和音箱音量稳定后重新测量"
    }

    /// Projects closed-loop B-state measurement onto the spatial average H_A_avg with strict 400 Hz+ decoupling:
    /// - `f <= 300 Hz`: 100% real physical closed-loop differential `(H_B_center - midbandOffsetDB) - H_A_center`
    /// - `300 Hz < f < 450 Hz`: cosine-blended transition between physical differential and true DSP response
    /// - `f >= 450 Hz`: 100% exact cascaded filter response `PEQSolver.combinedMagnitudeDB(of: appliedSections, at: f)`,
    ///   eliminating 1-10 kHz handheld mic displacement comb-filtering artifacts while preserving DSP transparency metrics.
    public static func projectToSpatialAverage(
        H_A_avg: FrequencyResponseCurve,
        H_A_center: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve,
        midbandOffsetDB: Double = 0.0,
        appliedSections: [BiquadSection] = [],
        sampleRate: Double = 48_000.0
    ) -> FrequencyResponseCurve {
        let freqs = H_A_avg.frequenciesHz
        let refDB = midbandReferenceDB(of: H_A_center) ?? midbandReferenceDB(of: H_A_avg) ?? 0.0
        let deepNullFloorDB = refDB - 45.0
        let sr = (sampleRate > 0 && sampleRate.isFinite) ? sampleRate : H_A_avg.sampleRate

        var mags = [Double](repeating: 0.0, count: freqs.count)
        for i in 0..<freqs.count {
            let f = freqs[i]
            let aAvg = H_A_avg.magnitudesDB[i]
            let aCenter = H_A_center.magnitudeDB(at: f) ?? aAvg
            let bCenter = H_B_center.magnitudeDB(at: f) ?? aCenter
            let alignedBCenter = bCenter - midbandOffsetDB

            let physDelta: Double
            if !aCenter.isFinite || !alignedBCenter.isFinite || aCenter < deepNullFloorDB || alignedBCenter < deepNullFloorDB {
                physDelta = 0.0
            } else {
                physDelta = max(-30.0, min(18.0, alignedBCenter - aCenter))
            }

            let delta: Double
            if f <= 300.0 {
                delta = physDelta
            } else if f >= 450.0 {
                delta = PEQSolver.combinedMagnitudeDB(of: appliedSections, at: f, sampleRate: sr)
            } else {
                let t = (f - 300.0) / 150.0
                let wDSP = 0.5 * (1.0 - cos(.pi * t))
                let dspDelta = PEQSolver.combinedMagnitudeDB(of: appliedSections, at: f, sampleRate: sr)
                delta = (1.0 - wDSP) * physDelta + wDSP * dspDelta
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

    /// Computes the 30th-percentile residual in the active low-shelf passband below the shelf corner frequency.
    private static func lowShelfPassbandResidualDB(
        section: BiquadSection,
        H_B_est: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        evalGrid: [Double]
    ) -> Double {
        let passbandMaxHz = min(PEQSolver.boundaryEvalMaxHz, max(PEQSolver.minFilterHz + 10.0, section.frequencyHz * 0.90))
        let passbandFreqs = evalGrid.filter { $0 <= passbandMaxHz }
        let probeFreqs = passbandFreqs.count >= 4 ? passbandFreqs : [section.frequencyHz]
        var residuals = probeFreqs.map { f in
            (H_B_est.magnitudeDB(at: f) ?? 0.0) - (targetCurve.magnitudeDB(at: f) ?? 0.0)
        }.filter(\.isFinite)
        guard !residuals.isEmpty else { return 0.0 }
        residuals.sort()
        let p30Index = Int(Double(residuals.count - 1) * 0.30)
        return residuals[p30Index]
    }

    /// Single damped residual update step (alpha = 0.65), preserving `.lowShelf` vs `.peaking` types,
    /// enforcing type-specific Q bounds, combined cut cap, over-cut guard, and 400 Hz+ isolation.
    public static func refineSectionsOnce(
        sections: [BiquadSection],
        H_B_est: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        intensity: CalibrationIntensity,
        evalGrid: [Double],
        sampleRate: Double = 48_000.0
    ) -> [BiquadSection] {
        let peakingMinGain = max(intensity.maxCutDB, intensity.maxCombinedCutDB)
        let shelfMinGain = max(intensity.maxLowShelfCutDB, intensity.maxCombinedCutDB)
        let stageBudget = min(intensity.maxStages, A3Constants.maxFilterStages)

        var updated = sections.map { s -> BiquadSection in
            switch s.type {
            case .lowShelf:
                let residual = lowShelfPassbandResidualDB(
                    section: s,
                    H_B_est: H_B_est,
                    targetCurve: targetCurve,
                    evalGrid: evalGrid
                )
                var newGain = s.gainDB
                if residual > 1.0 {
                    newGain = max(shelfMinGain, s.gainDB - dampingAlpha * 0.7 * residual)
                } else if residual < -1.0 {
                    newGain = min(0.0, s.gainDB - dampingAlpha * 0.7 * residual)
                }
                let clampedQ = min(PEQSolver.lowShelfMaxQ, max(PEQSolver.lowShelfMinQ, s.q))
                return BiquadSection(id: s.id, type: .lowShelf, frequencyHz: s.frequencyHz, gainDB: newGain, q: clampedQ)

            case .peaking:
                let hb = H_B_est.magnitudeDB(at: s.frequencyHz) ?? 0.0
                let t = targetCurve.magnitudeDB(at: s.frequencyHz) ?? 0.0
                let residual = hb - t
                var newGain = s.gainDB
                if residual > 1.0 {
                    // Under-cut: deepen attenuation with damping
                    newGain = max(peakingMinGain, s.gainDB - dampingAlpha * residual)
                } else if residual < -1.0 {
                    // Over-cut: pull back toward 0 dB with damping
                    newGain = min(0.0, s.gainDB - dampingAlpha * residual)
                }
                let clampedQ = min(intensity.maxQ, max(PEQSolver.minQ, s.q))
                return BiquadSection(id: s.id, type: .peaking, frequencyHz: s.frequencyHz, gainDB: newGain, q: clampedQ)
            }
        }

        // Uncovered secondary peak > +2.5 dB when stage budget allows
        if updated.count < stageBudget {
            var bestFreq: Double?
            var bestResidual = 2.5
            for f in evalGrid {
                let nearbyPeakings = updated.filter { sec in
                    sec.type == .peaking && abs(log2(f / sec.frequencyHz)) < (1.0 / 6.0)
                }
                // Covered if >= 2 stacked peaking filters already exist here, or any nearby peaking
                // filter still has headroom before hitting the single-stage cut cap.
                let isCovered = nearbyPeakings.count >= 2
                    || nearbyPeakings.contains { $0.gainDB > peakingMinGain + 0.5 }
                if isCovered { continue }
                let r = (H_B_est.magnitudeDB(at: f) ?? 0.0) - (targetCurve.magnitudeDB(at: f) ?? 0.0)
                if r > bestResidual {
                    bestResidual = r
                    bestFreq = f
                }
            }
            if let fNew = bestFreq {
                let gNew = max(peakingMinGain, -dampingAlpha * bestResidual)
                let qNew = min(intensity.maxQ, max(PEQSolver.minQ, 4.0))
                updated.append(BiquadSection(type: .peaking, frequencyHz: fNew, gainDB: gNew, q: qNew))
                updated.sort { lhs, rhs in
                    if lhs.type != rhs.type {
                        return lhs.type == .lowShelf
                    }
                    return lhs.frequencyHz < rhs.frequencyHz
                }
            }
        }
        PEQSolver.enforceCombinedCutCap(sections: &updated, intensity: intensity, sampleRate: sampleRate)
        let reconstructedA = FrequencyResponseCurve(
            frequenciesHz: H_B_est.frequenciesHz,
            magnitudesDB: zip(H_B_est.frequenciesHz, H_B_est.magnitudesDB).map { f, bDB in
                bDB - PEQSolver.combinedMagnitudeDB(of: sections, at: f, sampleRate: sampleRate)
            },
            sampleRate: H_B_est.sampleRate
        )
        PEQSolver.enforceOverCutGuard(
            sections: &updated,
            response: reconstructedA,
            target: targetCurve,
            evalGrid: evalGrid,
            intensity: intensity,
            sampleRate: sampleRate
        )
        PEQSolver.enforceHighBandIsolation(sections: &updated, intensity: intensity, sampleRate: sampleRate)
        PEQSolver.enforceCombinedCutCap(sections: &updated, intensity: intensity, sampleRate: sampleRate)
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
            let r: Double
            switch s.type {
            case .lowShelf:
                r = lowShelfPassbandResidualDB(
                    section: s,
                    H_B_est: H_B_est,
                    targetCurve: targetCurve,
                    evalGrid: evalGrid
                )
            case .peaking:
                r = (H_B_est.magnitudeDB(at: s.frequencyHz) ?? 0.0)
                    - (targetCurve.magnitudeDB(at: s.frequencyHz) ?? 0.0)
            }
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
        if !sections.isEmpty {
            var probeFreqs = evalGrid
            for s in sections where s.type == .peaking {
                probeFreqs.append(s.frequencyHz)
            }
            var bestFreq = sections[0].frequencyHz
            var deepestCut = 0.0
            for f in probeFreqs {
                let cut = PEQSolver.combinedMagnitudeDB(of: sections, at: f, sampleRate: sampleRate)
                if cut < deepestCut {
                    deepestCut = cut
                    bestFreq = f
                }
            }
            return (bestFreq, deepestCut)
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
        let lfCutoffHz = PEQSolver.detectLowFrequencyCutoffHz(from: H_A_avg)
        let effectiveLowMinHz = min(295.0, max(25.0, lfCutoffHz))
        let lowGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: effectiveLowMinHz, maxHz: 300.0)
        let midHighGrid = Deconvolver.canonicalFrequencyGrid(count: 64, minHz: 400.0, maxHz: 4_000.0)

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
