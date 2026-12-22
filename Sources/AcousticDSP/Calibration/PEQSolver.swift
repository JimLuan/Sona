import CRealtimeDSP
import Foundation

/// Minimum-phase RBJ biquad math (Peaking EQ & Low-Shelf), Harman/B&K in-room target curve construction,
/// and two-stage (automatic boundary low-shelf + narrowband cut-only PEQ) 20-300 Hz solver across gentle/standard/strong presets.
public enum PEQSolver {
    public static let minFilterHz: Double = 25.0
    public static let maxFilterHz: Double = 300.0
    public static let minQ: Double = 1.2
    public static let lowShelfMinQ: Double = 0.55
    public static let lowShelfMaxQ: Double = 0.85
    public static let lowShelfDefaultQ: Double = 0.7071067811865476
    public static let lowShelfMinHz: Double = 130.0
    public static let lowShelfMaxHz: Double = 240.0
    public static let boundaryShelfTriggerDB: Double = 3.0
    public static let boundaryEvalMaxHz: Double = 220.0
    public static let harmanTarget100HzBoostDB: Double = 3.5
    public static let harmanTarget300HzOffsetDB: Double = 0.5
    public static let harmanHighBandSlopeDBPerOctave: Double = -0.5
    public static let midbandReferenceMinHz: Double = 500.0
    public static let midbandReferenceMaxHz: Double = 2_000.0
    public static let lfCutoffScanMaxHz: Double = 150.0
    public static let lfCutoffDropThresholdDB: Double = -10.0
    public static let overCutPenaltyWeight: Double = 3.0
    public static let maxHighBandDeviationDB: Double = 0.5

    // MARK: - RBJ Minimum-Phase Biquad Math (Peaking & Low-Shelf)

    /// Double-precision RBJ minimum-phase biquad coefficients normalized by a0 (strictly cut-only: gainDB <= 0).
    public static func biquadCoefficients(
        for section: BiquadSection,
        sampleRate: Double
    ) -> A3BiquadCoeffs {
        let sr = max(8_000.0, sampleRate)
        let f0 = min(sr * 0.45, max(5.0, section.frequencyHz))
        let q = max(0.1, section.q)
        let gainDB = min(0.0, section.gainDB) // Enforce cut-only safety

        if abs(gainDB) < 1e-6 {
            return A3BiquadCoeffs(b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0)
        }

        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * .pi * f0 / sr
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)

        let b0: Double
        let b1: Double
        let b2: Double
        let a0: Double
        let a1: Double
        let a2: Double

        switch section.type {
        case .peaking:
            b0 = 1.0 + alpha * a
            b1 = -2.0 * cosW0
            b2 = 1.0 - alpha * a
            a0 = 1.0 + alpha / a
            a1 = -2.0 * cosW0
            a2 = 1.0 - alpha / a

        case .lowShelf:
            let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
            b0 = a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha)
            b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0)
            b2 = a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha)
            a0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha
            a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW0)
            a2 = (a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha
        }

        let invA0 = 1.0 / a0
        return A3BiquadCoeffs(
            b0: b0 * invA0,
            b1: b1 * invA0,
            b2: b2 * invA0,
            a1: a1 * invA0,
            a2: a2 * invA0
        )
    }

    /// Converts a FilterPreset into a CRealtimeDSP A3FilterBank at the active sample rate.
    public static func makeFilterBank(
        from preset: FilterPreset,
        sampleRate: Double,
        isClosedLoopVerification: Bool = false
    ) -> A3FilterBank {
        var bank = A3FilterBank()
        let count = min(preset.sections.count, Int(A3_DSP_MAX_STAGES))
        bank.stageCount = UInt32(count)
        bank.makeupGainLinear = isClosedLoopVerification ? 1.0 : preset.makeupGainLinear

        withUnsafeMutablePointer(to: &bank.stages) { ptr in
            ptr.withMemoryRebound(to: A3BiquadCoeffs.self, capacity: Int(A3_DSP_MAX_STAGES)) { arr in
                for i in 0..<count {
                    arr[i] = biquadCoefficients(for: preset.sections[i], sampleRate: sampleRate)
                }
            }
        }
        return bank
    }

    /// Exact magnitude response (dB) of a single biquad section at frequencyHz.
    public static func magnitudeDB(
        of section: BiquadSection,
        at frequencyHz: Double,
        sampleRate: Double = 48_000.0
    ) -> Double {
        let c = biquadCoefficients(for: section, sampleRate: sampleRate)
        let w = 2.0 * .pi * frequencyHz / max(8_000.0, sampleRate)
        let cosW = cos(w)
        let sinW = sin(w)
        let cos2W = cos(2.0 * w)
        let sin2W = sin(2.0 * w)

        let numRe = c.b0 + c.b1 * cosW + c.b2 * cos2W
        let numIm = -(c.b1 * sinW + c.b2 * sin2W)
        let denRe = 1.0 + c.a1 * cosW + c.a2 * cos2W
        let denIm = -(c.a1 * sinW + c.a2 * sin2W)

        let numMag2 = numRe * numRe + numIm * numIm
        let denMag2 = max(denRe * denRe + denIm * denIm, 1e-24)
        return 10.0 * log10(max(numMag2 / denMag2, 1e-24))
    }

    /// Combined magnitude response (dB) of cascaded biquad sections at frequencyHz.
    public static func combinedMagnitudeDB(
        of sections: [BiquadSection],
        at frequencyHz: Double,
        sampleRate: Double = 48_000.0
    ) -> Double {
        var total = 0.0
        for s in sections {
            total += magnitudeDB(of: s, at: frequencyHz, sampleRate: sampleRate)
        }
        return total
    }

    // MARK: - Harman / B&K In-Room Target Curve & F3 Roll-Off Detection

    /// Median midband reference level over 500 Hz - 2000 Hz (avoids 300-500 Hz desktop SBIR dip bias).
    public static func midbandReferenceDB(from response: FrequencyResponseCurve) -> Double {
        let freqs = response.frequenciesHz
        let mags = response.magnitudesDB
        guard freqs.count == mags.count, !freqs.isEmpty else { return 0.0 }

        var refSamples: [Double] = []
        for i in 0..<freqs.count {
            let f = freqs[i]
            let m = mags[i]
            if f >= midbandReferenceMinHz && f <= midbandReferenceMaxHz && m.isFinite {
                refSamples.append(m)
            }
        }
        if refSamples.isEmpty {
            refSamples = mags.filter(\.isFinite)
        }
        guard !refSamples.isEmpty else { return 0.0 }
        refSamples.sort()
        let mid = refSamples.count / 2
        if refSamples.count % 2 == 1 {
            return refSamples[mid]
        }
        return 0.5 * (refSamples[mid - 1] + refSamples[mid])
    }

    /// Industry-standard Harman / B&K in-room target offset relative to 500-2000 Hz midband reference:
    /// - ~ +3.5 dB at 100 Hz (gentle +0.5 dB/oct sub-bass shelf below 100 Hz, capped at +4.5 dB)
    /// - Smooth log-frequency transition from +3.5 dB at 100 Hz to +0.5 dB at 300 Hz
    /// - Gentle -0.5 dB/oct downward tilt from 300/400 Hz to 20 kHz
    public static func harmanTargetOffsetDB(at frequencyHz: Double) -> Double {
        let f = max(20.0, frequencyHz)
        if f <= 100.0 {
            return harmanTarget100HzBoostDB
        } else if f <= 300.0 {
            let t = log2(f / 100.0) / log2(300.0 / 100.0)
            return harmanTarget100HzBoostDB + (harmanTarget300HzOffsetDB - harmanTarget100HzBoostDB) * t
        } else {
            return harmanTarget300HzOffsetDB + harmanHighBandSlopeDBPerOctave * log2(f / 300.0)
        }
    }

    /// Automatically detects the speaker physical low-frequency roll-off knee `lfCutoffHz` (F3):
    /// Scans downward from 150 Hz for sustained monotonic roll-off below `lRef - 10 dB`,
    /// then traces back up to the physical -3 dB knee (e.g., ~75 Hz for compact soundbars,
    /// ~25-35 Hz for full-range floorstanders/subwoofers).
    public static func detectLowFrequencyCutoffHz(
        from response: FrequencyResponseCurve
    ) -> Double {
        let freqs = response.frequenciesHz
        let mags = response.magnitudesDB
        guard freqs.count == mags.count, !freqs.isEmpty else { return minFilterHz }

        let lRef = midbandReferenceDB(from: response)
        // Account for quarter/eighth-space broadband boundary plateau (90-200 Hz 25th percentile)
        // so +10~15 dB wall/desk boundary lift does not mask the speaker physical F3 roll-off knee.
        var bassPlateauSamples: [Double] = []
        for i in 0..<freqs.count {
            let f = freqs[i]
            let m = mags[i]
            if f >= 90.0 && f <= 200.0 && m.isFinite {
                bassPlateauSamples.append(m)
            }
        }
        let effectiveBassRef: Double
        if bassPlateauSamples.count >= 4 {
            bassPlateauSamples.sort()
            let p25 = bassPlateauSamples[Int(Double(bassPlateauSamples.count - 1) * 0.25)]
            // Only lift F3 reference when broadband bass plateau exceeds midband + boundaryShelfTriggerDB
            effectiveBassRef = (p25 - lRef >= boundaryShelfTriggerDB) ? p25 : lRef
        } else {
            effectiveBassRef = lRef
        }
        let dropThreshold = effectiveBassRef + lfCutoffDropThresholdDB // -10.0 dB below passband
        let f3Threshold = effectiveBassRef - 3.0

        var lowPoints: [(f: Double, db: Double)] = []
        for i in 0..<freqs.count {
            let f = freqs[i]
            let m = mags[i]
            if f <= lfCutoffScanMaxHz && m.isFinite {
                lowPoints.append((f: f, db: m))
            }
        }
        guard !lowPoints.isEmpty else { return minFilterHz }
        lowPoints.sort { $0.f < $1.f }

        // Find highest index <= 150 Hz below which ALL points stay <= lRef - 10 dB (sustained roll-off)
        var dropIdx: Int?
        for i in stride(from: lowPoints.count - 1, through: 0, by: -1) {
            if lowPoints[i].db <= dropThreshold {
                var allBelow = true
                for j in 0...i {
                    if lowPoints[j].db > dropThreshold {
                        allBelow = false
                        break
                    }
                }
                if allBelow {
                    // Verify overall falling / non-recovering roll-off trend (tolerant of deep noise floor ripple)
                    let monotonicOK: Bool
                    if i >= 2 {
                        let lowerHalfCount = max(1, (i + 1) / 2)
                        let lowerHalfMean = lowPoints[0..<lowerHalfCount].map(\.db).reduce(0.0, +) / Double(lowerHalfCount)
                        monotonicOK = lowerHalfMean <= lowPoints[i].db + 1.5 && lowPoints[0].db <= lowPoints[i].db + 2.0
                    } else {
                        monotonicOK = true
                    }
                    if monotonicOK {
                        dropIdx = i
                        break
                    }
                }
            }
        }

        guard let dIdx = dropIdx else {
            return minFilterHz
        }

        let fDrop10 = lowPoints[dIdx].f
        let maxWalkHz = min(lfCutoffScanMaxHz, fDrop10 * 1.65)
        var kneeHz = min(lfCutoffScanMaxHz, fDrop10 * 1.3)

        // Walk upward from the -10 dB point to locate the physical F3 (-3 dB) knee
        if dIdx + 1 < lowPoints.count {
            for k in (dIdx + 1)..<lowPoints.count {
                let cur = lowPoints[k]
                if cur.f > maxWalkHz { break }
                if cur.db >= f3Threshold {
                    let prev = lowPoints[k - 1]
                    let denom = cur.db - prev.db
                    if denom > 1e-6 {
                        let frac = max(0.0, min(1.0, (f3Threshold - prev.db) / denom))
                        kneeHz = exp(log(prev.f) + frac * (log(cur.f) - log(prev.f)))
                    } else {
                        kneeHz = cur.f
                    }
                    break
                }
            }
        }

        return min(lfCutoffScanMaxHz, max(minFilterHz, kneeHz))
    }

    /// Builds the industry-standard Harman / B&K In-Room target curve T(f) with F3 speaker roll-off adaptation:
    /// - Anchored at 500 Hz - 2000 Hz median midband reference (avoids 300-500 Hz SBIR dip bias)
    /// - +3.5 dB at 100 Hz transitioning smoothly to +0.5 dB at 300 Hz, then -0.5 dB/oct to 20 kHz
    /// - Below detected physical `lfCutoffHz`, naturally tracks speaker roll-off without penalizing unreachable sub-bass
    public static func buildTargetCurve(
        from response: FrequencyResponseCurve
    ) -> FrequencyResponseCurve {
        let freqs = response.frequenciesHz
        guard freqs.count == response.magnitudesDB.count, !freqs.isEmpty else {
            return response
        }

        let lRef = midbandReferenceDB(from: response)
        let lfCutoffHz = detectLowFrequencyCutoffHz(from: response)
        var targetMags = [Double](repeating: lRef, count: freqs.count)

        for i in 0..<freqs.count {
            let f = freqs[i]
            let harmanDB = lRef + harmanTargetOffsetDB(at: f)
            if f >= lfCutoffHz {
                targetMags[i] = harmanDB
            } else {
                // Below speaker physical F3 roll-off knee, follow speaker roll-off naturally
                let respDB = response.magnitudesDB[i]
                targetMags[i] = respDB.isFinite ? min(harmanDB, respDB) : harmanDB
            }
        }

        return FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: targetMags,
            sampleRate: response.sampleRate
        )
    }

    // MARK: - Two-Stage Cut-Only Solver (Automatic Boundary Low-Shelf + Narrowband PEQ)

    /// Evaluates broadband low-frequency boundary loading excess (30th percentile over [max(minFilterHz, lfCutoffHz), 220 Hz]).
    /// Returns a 1-stage minimum-phase `.lowShelf` section when broadband lift >= `boundaryShelfTriggerDB` (3.0 dB),
    /// and `nil` for open/normal rooms or isolated narrowband modes.
    public static func detectBoundaryLowShelf(
        response: FrequencyResponseCurve,
        target: FrequencyResponseCurve,
        lfCutoffHz: Double,
        evalGrid: [Double],
        respGrid: [Double],
        targetGrid: [Double],
        intensity: CalibrationIntensity,
        sampleRate: Double = 48_000.0
    ) -> BiquadSection? {
        let bandMinHz = max(minFilterHz, lfCutoffHz)
        guard bandMinHz < boundaryEvalMaxHz - 20.0 else { return nil }

        let shelfEvalGrid = Deconvolver.canonicalFrequencyGrid(
            count: 64,
            minHz: bandMinHz,
            maxHz: boundaryEvalMaxHz
        )
        var excesses = shelfEvalGrid.map { f -> Double in
            (response.magnitudeDB(at: f) ?? 0.0) - (target.magnitudeDB(at: f) ?? 0.0)
        }.filter(\.isFinite)
        guard excesses.count >= 8 else { return nil }

        excesses.sort()
        let p30Index = Int(Double(excesses.count - 1) * 0.30)
        let baselineExcess = excesses[p30Index]
        guard baselineExcess >= boundaryShelfTriggerDB else { return nil }

        let maxShelfCut = max(intensity.maxLowShelfCutDB, intensity.maxCombinedCutDB)
        guard maxShelfCut <= -1.5 else { return nil }

        func shelfCost(for candidate: BiquadSection?) -> Double {
            var cost = 0.0
            for i in 0..<evalGrid.count {
                let filterDB = candidate.map { magnitudeDB(of: $0, at: evalGrid[i], sampleRate: sampleRate) } ?? 0.0
                let hPred = respGrid[i] + filterDB
                let underCut = max(0.0, hPred - targetGrid[i])
                let preExistingDip = max(0.0, targetGrid[i] - respGrid[i])
                let currentDip = max(0.0, targetGrid[i] - hPred)
                let overCut = max(0.0, currentDip - preExistingDip)
                cost += underCut * underCut + 12.0 * overCut * overCut
                if overCut > 1.0 {
                    let ex = overCut - 1.0
                    cost += 60.0 * ex * ex
                }
            }
            if let cand = candidate {
                for fCheck in [400.0, 500.0, 800.0] {
                    let shift = abs(magnitudeDB(of: cand, at: fCheck, sampleRate: sampleRate))
                    if shift > 0.42 {
                        let ex = shift - 0.42
                        cost += 240.0 * ex * ex
                    }
                }
            }
            return cost
        }

        let noShelfCost = shelfCost(for: nil)
        var bestCost = noShelfCost
        var bestSection: BiquadSection?

        let fcCandidates: [Double] = [130.0, 145.0, 160.0, 175.0, 190.0, 205.0, 220.0, 240.0]
        let qCandidates: [Double] = [0.62, lowShelfDefaultQ, 0.80]
        let deepestGain = max(maxShelfCut, -(baselineExcess + 3.0))

        var gainCandidates: [Double] = []
        var g = deepestGain
        while g <= -2.0 + 1e-6 {
            gainCandidates.append(g)
            g += 1.0
        }
        let targetBaselineGain = min(-2.0, max(maxShelfCut, -baselineExcess))
        gainCandidates.append(targetBaselineGain)
        if !gainCandidates.contains(where: { abs($0 - maxShelfCut) < 0.05 }) {
            gainCandidates.append(maxShelfCut)
        }

        for fc in fcCandidates {
            for q in qCandidates {
                for gainDB in gainCandidates {
                    let cand = BiquadSection(
                        type: .lowShelf,
                        frequencyHz: fc,
                        gainDB: gainDB,
                        q: q
                    )
                    // Keep 400 Hz shift strictly controlled with headroom for Stage 2 peaking filters
                    let shift400 = abs(magnitudeDB(of: cand, at: 400.0, sampleRate: sampleRate))
                    if shift400 > maxHighBandDeviationDB { continue }
                    let c = shelfCost(for: cand)
                    if c < bestCost {
                        bestCost = c
                        bestSection = cand
                    }
                }
            }
        }

        guard let chosen = bestSection, chosen.gainDB <= -1.5, bestCost < noShelfCost * 0.95 else {
            return nil
        }
        return chosen
    }

    /// Solves two-stage cut-only 20-300 Hz sections (optional automatic boundary low-shelf + narrowband PEQ)
    /// for the requested intensity preset.
    public static func solve(
        response: FrequencyResponseCurve,
        intensity: CalibrationIntensity,
        sampleRate: Double = 48_000.0
    ) -> (preset: FilterPreset, targetCurve: FrequencyResponseCurve) {
        let target = buildTargetCurve(from: response)
        let lfCutoffHz = detectLowFrequencyCutoffHz(from: response)
        let effectiveMinHz = min(maxFilterHz - 5.0, max(minFilterHz, lfCutoffHz))
        let grid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: effectiveMinHz, maxHz: maxFilterHz)
        let respGrid = grid.map { response.magnitudeDB(at: $0) ?? 0.0 }
        let targetGrid = grid.map { target.magnitudeDB(at: $0) ?? 0.0 }

        var sections: [BiquadSection] = []
        let stageBudget = min(intensity.maxStages, A3Constants.maxFilterStages)
        let maxPeakingCut = max(intensity.maxCutDB, intensity.maxCombinedCutDB) // negative
        let maxQ = intensity.maxQ
        let trigger = intensity.triggerThresholdDB

        // Stage 1: Automatic Boundary Low-Shelf (only when broadband low-frequency lift >= 3.0 dB)
        if stageBudget > 0,
           let boundaryShelf = detectBoundaryLowShelf(
               response: response,
               target: target,
               lfCutoffHz: lfCutoffHz,
               evalGrid: grid,
               respGrid: respGrid,
               targetGrid: targetGrid,
               intensity: intensity,
               sampleRate: sampleRate
           ) {
            sections.append(boundaryShelf)
        }

        // Stage 2: Narrowband minimum-phase cut-only peaking PEQ on the residual curve
        let remainingPeakingStages = max(0, stageBudget - sections.count)
        for _ in 0..<remainingPeakingStages {
            let pred = predictedCurve(respGrid: respGrid, grid: grid, sections: sections, sampleRate: sampleRate)
            var bestIdx = -1
            var bestExcess = trigger
            for i in 0..<grid.count {
                let excess = pred[i] - targetGrid[i]
                if excess > bestExcess {
                    bestExcess = excess
                    bestIdx = i
                }
            }
            guard bestIdx >= 0 else { break }

            let peakFreq = grid[bestIdx]
            let initGain = max(maxPeakingCut, -bestExcess)
            let initQ = estimateFWHM_Q(
                grid: grid,
                excess: zip(pred, targetGrid).map { max(0.0, $0 - $1) },
                peakIndex: bestIdx,
                gainDB: initGain,
                maxQ: maxQ
            )
            sections.append(BiquadSection(type: .peaking, frequencyHz: peakFreq, gainDB: initGain, q: initQ))

            coordinateDescent(
                sections: &sections,
                respGrid: respGrid,
                targetGrid: targetGrid,
                grid: grid,
                minHz: effectiveMinHz,
                intensity: intensity,
                sampleRate: sampleRate,
                iterations: 4
            )
        }

        sections = mergeRedundantSections(sections, intensity: intensity)
        if !sections.isEmpty {
            coordinateDescent(
                sections: &sections,
                respGrid: respGrid,
                targetGrid: targetGrid,
                grid: grid,
                minHz: effectiveMinHz,
                intensity: intensity,
                sampleRate: sampleRate,
                iterations: 2
            )
        }
        enforceCombinedCutCap(sections: &sections, intensity: intensity, sampleRate: sampleRate)
        enforceOverCutGuard(
            sections: &sections,
            response: response,
            target: target,
            evalGrid: grid,
            intensity: intensity,
            sampleRate: sampleRate
        )
        enforceHighBandIsolation(sections: &sections, intensity: intensity, sampleRate: sampleRate)
        enforceCombinedCutCap(sections: &sections, intensity: intensity, sampleRate: sampleRate)
        sections.sort { lhs, rhs in
            if lhs.type != rhs.type {
                return lhs.type == .lowShelf
            }
            return lhs.frequencyHz < rhs.frequencyHz
        }

        let makeupDB = LoudnessMatcher.computeMakeupGainDB(sections: sections, sampleRate: sampleRate)
        let preset = FilterPreset(intensity: intensity, sections: sections, makeupGainDB: makeupDB)
        return (preset, target)
    }

    /// Solves all three intensity presets (gentle, standard, strong) from a single response.
    public static func solveAllPresets(
        response: FrequencyResponseCurve,
        sampleRate: Double = 48_000.0
    ) -> (presets: [CalibrationIntensity: FilterPreset], targetCurve: FrequencyResponseCurve) {
        let target = buildTargetCurve(from: response)
        var map: [CalibrationIntensity: FilterPreset] = [:]
        for tier in CalibrationIntensity.allCases {
            let result = solve(response: response, intensity: tier, sampleRate: sampleRate)
            map[tier] = result.preset
        }
        return (map, target)
    }

    // MARK: - Optimization Internals

    private static func predictedCurve(
        respGrid: [Double],
        grid: [Double],
        sections: [BiquadSection],
        sampleRate: Double
    ) -> [Double] {
        var out = respGrid
        for i in 0..<grid.count {
            out[i] += combinedMagnitudeDB(of: sections, at: grid[i], sampleRate: sampleRate)
        }
        return out
    }

    private static func objective(
        sections: [BiquadSection],
        respGrid: [Double],
        targetGrid: [Double],
        grid: [Double],
        intensity: CalibrationIntensity,
        sampleRate: Double
    ) -> Double {
        var cost = 0.0
        let combinedCap = intensity.maxCombinedCutDB
        let maxRoomExcess = zip(respGrid, targetGrid).map { $0 - $1 }.max() ?? 0.0
        let extremeRoomMode = maxRoomExcess > 22.0
        for i in 0..<grid.count {
            let filterDB = combinedMagnitudeDB(of: sections, at: grid[i], sampleRate: sampleRate)
            let hPred = respGrid[i] + filterDB
            let underCut = max(0.0, hPred - targetGrid[i])
            let preExistingDip = max(0.0, targetGrid[i] - respGrid[i])
            let currentDip = max(0.0, targetGrid[i] - hPred)
            let overCut = max(0.0, currentDip - preExistingDip)
            cost += underCut * underCut + overCutPenaltyWeight * overCut * overCut
            let overCutCliff = (!extremeRoomMode || preExistingDip > 1.8) ? 1.2 : 2.5
            if overCut > overCutCliff {
                let excessOver = overCut - overCutCliff
                cost += 30.0 * excessOver * excessOver
            }
            if filterDB < combinedCap {
                let excessCut = combinedCap - filterDB
                cost += 120.0 * excessCut * excessCut
            }
        }
        // Softly penalize 400 Hz+ timbre shift exceeding 0.45 dB
        for fCheck in [400.0, 500.0, 800.0] {
            let shift = abs(combinedMagnitudeDB(of: sections, at: fCheck, sampleRate: sampleRate))
            if shift > 0.45 {
                let excess = shift - 0.45
                cost += 80.0 * excess * excess
            }
        }
        return cost
    }

    private static func estimateFWHM_Q(
        grid: [Double],
        excess: [Double],
        peakIndex: Int,
        gainDB: Double,
        maxQ: Double
    ) -> Double {
        let halfHeight = excess[peakIndex] * 0.5
        var leftIdx = peakIndex
        while leftIdx > 0 && excess[leftIdx] > halfHeight { leftIdx -= 1 }
        var rightIdx = peakIndex
        while rightIdx < grid.count - 1 && excess[rightIdx] > halfHeight { rightIdx += 1 }
        let bw = max(grid[rightIdx] - grid[leftIdx], grid[peakIndex] / maxQ)
        // Compensate for RBJ peaking cut half-gain bandwidth scaling (~1/sqrt(A))
        let a = pow(10.0, min(0.0, gainDB) / 40.0)
        let rbjComp = 1.0 / max(0.35, sqrt(a))
        let qEst = (grid[peakIndex] / bw) * rbjComp
        return min(maxQ, max(minQ, qEst))
    }

    private static func coordinateDescent(
        sections: inout [BiquadSection],
        respGrid: [Double],
        targetGrid: [Double],
        grid: [Double],
        minHz: Double,
        intensity: CalibrationIntensity,
        sampleRate: Double,
        iterations: Int
    ) {
        let fSteps: [Double] = [0.95, 1.05, 0.98, 1.02]
        let gSteps: [Double] = [-2.5, 2.5, -1.0, 1.0, -0.4, 0.4]
        let qSteps: [Double] = [0.72, 1.38, 0.85, 1.18, 0.93, 1.07]
        let shelfQSteps: [Double] = [0.92, 1.08, 0.96, 1.04]

        let peakingCap = max(intensity.maxCutDB, intensity.maxCombinedCutDB)
        let shelfCap = max(intensity.maxLowShelfCutDB, intensity.maxCombinedCutDB)
        var bestCost = objective(
            sections: sections,
            respGrid: respGrid,
            targetGrid: targetGrid,
            grid: grid,
            intensity: intensity,
            sampleRate: sampleRate
        )

        for _ in 0..<iterations {
            for idx in 0..<sections.count {
                let sectionType = sections[idx].type
                let fLow = (sectionType == .lowShelf) ? lowShelfMinHz : minHz
                let fHigh = (sectionType == .lowShelf) ? lowShelfMaxHz : maxFilterHz
                let gCap = (sectionType == .lowShelf) ? shelfCap : peakingCap
                let qLow = (sectionType == .lowShelf) ? lowShelfMinQ : minQ
                let qHigh = (sectionType == .lowShelf) ? lowShelfMaxQ : intensity.maxQ
                let activeQSteps = (sectionType == .lowShelf) ? shelfQSteps : qSteps

                for mult in fSteps {
                    let cur = sections[idx]
                    let candF = min(fHigh, max(fLow, cur.frequencyHz * mult))
                    sections[idx] = BiquadSection(id: cur.id, type: cur.type, frequencyHz: candF, gainDB: cur.gainDB, q: cur.q)
                    let c = objective(sections: sections, respGrid: respGrid, targetGrid: targetGrid, grid: grid, intensity: intensity, sampleRate: sampleRate)
                    if c < bestCost { bestCost = c } else { sections[idx] = cur }
                }
                for multQ in activeQSteps {
                    let cur = sections[idx]
                    let candQ = min(qHigh, max(qLow, cur.q * multQ))
                    sections[idx] = BiquadSection(id: cur.id, type: cur.type, frequencyHz: cur.frequencyHz, gainDB: cur.gainDB, q: candQ)
                    let c = objective(sections: sections, respGrid: respGrid, targetGrid: targetGrid, grid: grid, intensity: intensity, sampleRate: sampleRate)
                    if c < bestCost { bestCost = c } else { sections[idx] = cur }
                }
                let gUpper = (sectionType == .lowShelf) ? -1.5 : 0.0
                for deltaG in gSteps {
                    let cur = sections[idx]
                    let candG = min(gUpper, max(gCap, cur.gainDB + deltaG))
                    sections[idx] = BiquadSection(id: cur.id, type: cur.type, frequencyHz: cur.frequencyHz, gainDB: candG, q: cur.q)
                    let c = objective(sections: sections, respGrid: respGrid, targetGrid: targetGrid, grid: grid, intensity: intensity, sampleRate: sampleRate)
                    if c < bestCost { bestCost = c } else { sections[idx] = cur }
                }
            }
        }
    }

    private static func mergeRedundantSections(
        _ sections: [BiquadSection],
        intensity: CalibrationIntensity
    ) -> [BiquadSection] {
        let stageBudget = min(intensity.maxStages, A3Constants.maxFilterStages)
        let shelves = Array(
            sections
                .filter { $0.type == .lowShelf && $0.gainDB <= -0.3 }
                .prefix(1)
        )
        let sortedPeakings = sections
            .filter { $0.type == .peaking && $0.gainDB <= -0.3 }
            .sorted { $0.frequencyHz < $1.frequencyHz }
        var mergedPeakings: [BiquadSection] = []
        let minOctaveGap = 1.0 / 6.0

        let redundantQRatioLimit = 1.8

        for s in sortedPeakings {
            if let last = mergedPeakings.last, abs(log2(s.frequencyHz / last.frequencyHz)) < minOctaveGap {
                let qRatio = max(last.q, s.q) / max(min(last.q, s.q), 1e-6)
                let fitsSingleStage = (last.gainDB + s.gainDB) >= (intensity.maxCutDB * 0.85)
                // Preserve layered wide-pedestal + narrow-notch or stacked extreme-peak cuts;
                // only merge genuinely redundant same-Q sections that comfortably fit within one stage.
                if qRatio < redundantQRatioLimit && fitsSingleStage {
                    let w1 = abs(last.gainDB)
                    let w2 = abs(s.gainDB)
                    let wSum = max(w1 + w2, 1e-6)
                    let newF = exp((w1 * log(last.frequencyHz) + w2 * log(s.frequencyHz)) / wSum)
                    let newG = max(intensity.maxCutDB, last.gainDB + s.gainDB * 0.85)
                    let newQ = min(intensity.maxQ, max(minQ, min(last.q, s.q)))
                    mergedPeakings[mergedPeakings.count - 1] = BiquadSection(type: .peaking, frequencyHz: newF, gainDB: newG, q: newQ)
                } else {
                    mergedPeakings.append(s)
                }
            } else {
                mergedPeakings.append(s)
            }
        }

        let peakingBudget = max(0, stageBudget - shelves.count)
        return shelves + Array(mergedPeakings.prefix(peakingBudget))
    }

    /// Enforces type-specific Q and per-stage gain bounds, and hard-caps combined cascaded attenuation across 25–300 Hz
    /// to `intensity.maxCombinedCutDB` (-14.0 / -24.0 / -28.0 dB).
    public static func enforceCombinedCutCap(
        sections: inout [BiquadSection],
        intensity: CalibrationIntensity,
        sampleRate: Double = 48_000.0
    ) {
        guard !sections.isEmpty else { return }
        let capDB = intensity.maxCombinedCutDB
        let peakingMinGain = max(intensity.maxCutDB, capDB)
        let shelfMinGain = max(intensity.maxLowShelfCutDB, capDB)

        for i in sections.indices {
            let s = sections[i]
            let clampedQ: Double
            let clampedG: Double
            switch s.type {
            case .lowShelf:
                clampedQ = min(lowShelfMaxQ, max(lowShelfMinQ, s.q))
                clampedG = min(0.0, max(shelfMinGain, s.gainDB))
            case .peaking:
                clampedQ = min(intensity.maxQ, max(minQ, s.q))
                clampedG = min(0.0, max(peakingMinGain, s.gainDB))
            }
            sections[i] = BiquadSection(id: s.id, type: s.type, frequencyHz: s.frequencyHz, gainDB: clampedG, q: clampedQ)
        }

        var checkFreqs = Deconvolver.canonicalFrequencyGrid(count: 256, minHz: minFilterHz, maxHz: maxFilterHz)
        for s in sections {
            checkFreqs.append(min(maxFilterHz, max(minFilterHz, s.frequencyHz)))
        }

        for _ in 0..<24 {
            var worstFreq = minFilterHz
            var minCombined = 0.0
            for f in checkFreqs {
                let mag = combinedMagnitudeDB(of: sections, at: f, sampleRate: sampleRate)
                if mag < minCombined {
                    minCombined = mag
                    worstFreq = f
                }
            }
            if minCombined >= capDB - 1e-4 {
                break
            }

            let excess = capDB - minCombined // positive dB to pull back
            let contribs = sections.map { min(0.0, magnitudeDB(of: $0, at: worstFreq, sampleRate: sampleRate)) }
            let sumC = contribs.reduce(0.0, +)
            guard sumC < -1e-9 else { break }

            for i in sections.indices {
                let c = contribs[i]
                guard c < -1e-6 else { continue }
                let share = c / sumC
                let pullBack = excess * share * 1.05
                let s = sections[i]
                let newGain = min(0.0, s.gainDB + pullBack)
                sections[i] = BiquadSection(id: s.id, type: s.type, frequencyHz: s.frequencyHz, gainDB: newGain, q: s.q)
            }
        }
    }

    /// Guarantees combined filter shift at >= 400 Hz never exceeds 0.5 dB.
    public static func enforceHighBandIsolation(
        sections: inout [BiquadSection],
        intensity: CalibrationIntensity,
        sampleRate: Double
    ) {
        let checkFreqs = [400.0, 500.0, 750.0, 1_000.0, 2_000.0]
        for _ in 0..<32 {
            var worstFreq = 400.0
            var maxShift = 0.0
            for f in checkFreqs {
                let shift = abs(combinedMagnitudeDB(of: sections, at: f, sampleRate: sampleRate))
                if shift > maxShift {
                    maxShift = shift
                    worstFreq = f
                }
            }
            if maxShift <= maxHighBandDeviationDB { break }

            // Adjust the section contributing the most magnitude shift at worstFreq
            guard let idx = sections.indices.max(by: {
                abs(magnitudeDB(of: sections[$0], at: worstFreq, sampleRate: sampleRate))
                    < abs(magnitudeDB(of: sections[$1], at: worstFreq, sampleRate: sampleRate))
            }) else { break }

            let s = sections[idx]
            switch s.type {
            case .peaking:
                if s.q < intensity.maxQ * 0.95 {
                    let nextQ = min(intensity.maxQ, s.q * 1.25)
                    sections[idx] = BiquadSection(id: s.id, type: .peaking, frequencyHz: s.frequencyHz, gainDB: s.gainDB, q: nextQ)
                } else {
                    sections[idx] = BiquadSection(id: s.id, type: .peaking, frequencyHz: s.frequencyHz, gainDB: s.gainDB * 0.85, q: s.q)
                }
            case .lowShelf:
                if s.frequencyHz > lowShelfMinHz + 2.0 {
                    let nextF = max(lowShelfMinHz, s.frequencyHz * 0.92)
                    sections[idx] = BiquadSection(id: s.id, type: .lowShelf, frequencyHz: nextF, gainDB: s.gainDB, q: s.q)
                } else if s.q < lowShelfMaxQ * 0.96 {
                    let nextQ = min(lowShelfMaxQ, s.q * 1.08)
                    sections[idx] = BiquadSection(id: s.id, type: .lowShelf, frequencyHz: s.frequencyHz, gainDB: s.gainDB, q: nextQ)
                } else {
                    sections[idx] = BiquadSection(id: s.id, type: .lowShelf, frequencyHz: s.frequencyHz, gainDB: s.gainDB * 0.90, q: s.q)
                }
            }
        }
    }

    /// Prevents wide filter skirts from cutting normal bass below the Harman target curve (> maxOverCutDB).
    /// Respects `.lowShelf` vs `.peaking` Q bounds while protecting the target curve.
    public static func enforceOverCutGuard(
        sections: inout [BiquadSection],
        response: FrequencyResponseCurve,
        target: FrequencyResponseCurve,
        evalGrid: [Double],
        intensity: CalibrationIntensity,
        sampleRate: Double = 48_000.0,
        maxOverCutDB: Double = 1.35
    ) {
        guard !sections.isEmpty, !evalGrid.isEmpty else { return }
        let respGrid = evalGrid.map { response.magnitudeDB(at: $0) ?? 0.0 }
        let targetGrid = evalGrid.map { target.magnitudeDB(at: $0) ?? 0.0 }
        let maxRoomExcess = zip(respGrid, targetGrid).map { $0 - $1 }.max() ?? 0.0
        let shoulderOverCutCap: Double
        if maxRoomExcess > 22.0 {
            switch intensity {
            case .gentle: shoulderOverCutCap = max(maxOverCutDB, 1.8)
            case .standard: shoulderOverCutCap = max(maxOverCutDB, 2.8)
            case .strong: shoulderOverCutCap = max(maxOverCutDB, 3.4)
            }
        } else {
            shoulderOverCutCap = maxOverCutDB
        }

        for _ in 0..<32 {
            var worstViolation = 0.0
            var worstFreq = evalGrid[0]
            for i in 0..<evalGrid.count {
                let f = evalGrid[i]
                let filterDB = combinedMagnitudeDB(of: sections, at: f, sampleRate: sampleRate)
                let hPred = respGrid[i] + filterDB
                let preExistingDip = max(0.0, targetGrid[i] - respGrid[i])
                let currentDip = max(0.0, targetGrid[i] - hPred)
                let overCut = max(0.0, currentDip - preExistingDip)
                // Strictly protect pre-existing valleys (e.g. 200 Hz SBIR dip) at maxOverCutDB (1.35 dB);
                // allow unavoidable 2nd-order skirt margin on non-valley shoulders of extreme (>16 dB) room peaks.
                let allowedOverCut = (preExistingDip > 1.8) ? maxOverCutDB : shoulderOverCutCap
                let violation = overCut - allowedOverCut
                if violation > worstViolation {
                    worstViolation = violation
                    worstFreq = f
                }
            }
            if worstViolation <= 0.0 { break }

            // Find the section contributing the most attenuation at worstFreq
            var worstIdx: Int?
            var worstContrib = 0.0
            for i in sections.indices {
                let c = magnitudeDB(of: sections[i], at: worstFreq, sampleRate: sampleRate)
                if c < worstContrib {
                    worstContrib = c
                    worstIdx = i
                }
            }
            guard let idx = worstIdx else { break }
            let s = sections[idx]
            switch s.type {
            case .peaking:
                if s.q < intensity.maxQ * 0.96 {
                    let nextQ = min(intensity.maxQ, s.q * 1.15)
                    sections[idx] = BiquadSection(id: s.id, type: .peaking, frequencyHz: s.frequencyHz, gainDB: s.gainDB, q: nextQ)
                } else {
                    sections[idx] = BiquadSection(id: s.id, type: .peaking, frequencyHz: s.frequencyHz, gainDB: min(0.0, s.gainDB * 0.94), q: s.q)
                }
            case .lowShelf:
                if worstFreq > s.frequencyHz * 0.85 && s.frequencyHz > lowShelfMinHz + 2.0 {
                    let nextF = max(lowShelfMinHz, s.frequencyHz * 0.94)
                    sections[idx] = BiquadSection(id: s.id, type: .lowShelf, frequencyHz: nextF, gainDB: s.gainDB, q: s.q)
                } else if worstFreq > s.frequencyHz * 0.85 && s.q < lowShelfMaxQ * 0.96 {
                    let nextQ = min(lowShelfMaxQ, s.q * 1.06)
                    sections[idx] = BiquadSection(id: s.id, type: .lowShelf, frequencyHz: s.frequencyHz, gainDB: s.gainDB, q: nextQ)
                } else {
                    sections[idx] = BiquadSection(id: s.id, type: .lowShelf, frequencyHz: s.frequencyHz, gainDB: min(0.0, s.gainDB * 0.94), q: s.q)
                }
            }
        }
    }
}
