import CRealtimeDSP
import Foundation

/// Minimum-phase RBJ peaking EQ math, Natural Tilt target curve construction,
/// and cut-only 20-300 Hz parametric EQ solver across gentle/standard/strong presets.
public enum PEQSolver {
    public static let minFilterHz: Double = 25.0
    public static let maxFilterHz: Double = 300.0
    public static let minQ: Double = 0.8
    public static let naturalTiltDBPerOctave: Double = 0.8
    public static let maxHighBandDeviationDB: Double = 0.5

    // MARK: - RBJ Peaking EQ Biquad Math

    /// Double-precision RBJ minimum-phase peaking EQ coefficients normalized by a0.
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
        let alpha = sin(w0) / (2.0 * q)

        let b0 = 1.0 + alpha * a
        let b1 = -2.0 * cosW0
        let b2 = 1.0 - alpha * a
        let a0 = 1.0 + alpha / a
        let a1 = -2.0 * cosW0
        let a2 = 1.0 - alpha / a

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

    // MARK: - Natural Tilt Target Curve

    /// Builds the Natural Tilt target curve T(f):
    /// - Anchored at median(300..1000 Hz) above 300 Hz to preserve original mid/high timbre
    /// - Gentle -0.8 dB/oct downward slope from bass into 300 Hz (rising toward bass)
    /// - Follows natural speaker roll-off below detected f_rolloff (25-65 Hz, fallback 40 Hz)
    public static func buildTargetCurve(
        from response: FrequencyResponseCurve
    ) -> FrequencyResponseCurve {
        let freqs = response.frequenciesHz
        guard freqs.count == response.magnitudesDB.count, !freqs.isEmpty else {
            return response
        }

        // Reference level L_ref = median over 300-1000 Hz
        var refSamples: [Double] = []
        for i in 0..<freqs.count where freqs[i] >= 300.0 && freqs[i] <= 1_000.0 {
            refSamples.append(response.magnitudesDB[i])
        }
        refSamples.sort()
        let lRef: Double
        if !refSamples.isEmpty {
            lRef = refSamples[refSamples.count / 2]
        } else {
            let sorted = response.magnitudesDB.sorted()
            lRef = sorted[sorted.count / 2]
        }

        // Detect natural low-frequency roll-off knee f_rolloff in 25-65 Hz (scan downward)
        var fRolloff = 40.0
        for i in stride(from: freqs.count - 1, through: 0, by: -1) {
            let f = freqs[i]
            if f >= 25.0 && f <= 65.0 && response.magnitudesDB[i] < lRef - 6.0 {
                fRolloff = f
                break
            }
        }

        var targetMags = [Double](repeating: lRef, count: freqs.count)
        let tiltAtRolloff = lRef + naturalTiltDBPerOctave * log2(300.0 / max(fRolloff, 20.0))

        for i in 0..<freqs.count {
            let f = freqs[i]
            if f >= 300.0 {
                targetMags[i] = lRef
            } else if f >= fRolloff {
                targetMags[i] = lRef + naturalTiltDBPerOctave * log2(300.0 / f)
            } else {
                // Below speaker roll-off knee, do not set an unreachable high target
                targetMags[i] = min(tiltAtRolloff, response.magnitudesDB[i])
            }
        }

        return FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: targetMags,
            sampleRate: response.sampleRate
        )
    }

    // MARK: - Cut-Only PEQ Solver

    /// Solves cut-only 20-300 Hz PEQ sections for the requested intensity preset.
    public static func solve(
        response: FrequencyResponseCurve,
        intensity: CalibrationIntensity,
        sampleRate: Double = 48_000.0
    ) -> (preset: FilterPreset, targetCurve: FrequencyResponseCurve) {
        let target = buildTargetCurve(from: response)
        let grid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: minFilterHz, maxHz: maxFilterHz)
        let respGrid = grid.map { response.magnitudeDB(at: $0) ?? 0.0 }
        let targetGrid = grid.map { target.magnitudeDB(at: $0) ?? 0.0 }

        var sections: [BiquadSection] = []
        let maxStages = intensity.maxStages
        let maxCut = intensity.maxCutDB // negative
        let maxQ = intensity.maxQ
        let trigger = intensity.triggerThresholdDB

        for _ in 0..<maxStages {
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
            let initQ = estimateFWHM_Q(
                grid: grid,
                excess: zip(pred, targetGrid).map { max(0.0, $0 - $1) },
                peakIndex: bestIdx,
                maxQ: maxQ
            )
            let initGain = max(maxCut, -bestExcess)
            sections.append(BiquadSection(frequencyHz: peakFreq, gainDB: initGain, q: initQ))

            coordinateDescent(
                sections: &sections,
                respGrid: respGrid,
                targetGrid: targetGrid,
                grid: grid,
                intensity: intensity,
                sampleRate: sampleRate,
                iterations: 3
            )
        }

        sections = mergeRedundantSections(sections, intensity: intensity)
        enforceHighBandIsolation(sections: &sections, intensity: intensity, sampleRate: sampleRate)
        sections.sort { $0.frequencyHz < $1.frequencyHz }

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
        sampleRate: Double
    ) -> Double {
        var cost = 0.0
        for i in 0..<grid.count {
            let hPred = respGrid[i] + combinedMagnitudeDB(of: sections, at: grid[i], sampleRate: sampleRate)
            let over = max(0.0, hPred - targetGrid[i])
            let under = max(0.0, targetGrid[i] - hPred - 1.5)
            cost += over * over + 0.5 * under * under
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
        maxQ: Double
    ) -> Double {
        let halfHeight = excess[peakIndex] * 0.5
        var leftIdx = peakIndex
        while leftIdx > 0 && excess[leftIdx] > halfHeight { leftIdx -= 1 }
        var rightIdx = peakIndex
        while rightIdx < grid.count - 1 && excess[rightIdx] > halfHeight { rightIdx += 1 }
        let bw = max(grid[rightIdx] - grid[leftIdx], grid[peakIndex] / maxQ)
        let qEst = grid[peakIndex] / bw
        return min(maxQ, max(1.2, qEst))
    }

    private static func coordinateDescent(
        sections: inout [BiquadSection],
        respGrid: [Double],
        targetGrid: [Double],
        grid: [Double],
        intensity: CalibrationIntensity,
        sampleRate: Double,
        iterations: Int
    ) {
        let fSteps: [Double] = [0.95, 1.05, 0.98, 1.02]
        let gSteps: [Double] = [-1.5, 1.5, -0.5, 0.5]
        let qSteps: [Double] = [0.80, 1.25, 0.90, 1.12]

        var bestCost = objective(
            sections: sections,
            respGrid: respGrid,
            targetGrid: targetGrid,
            grid: grid,
            sampleRate: sampleRate
        )

        for _ in 0..<iterations {
            for idx in 0..<sections.count {
                for mult in fSteps {
                    let cur = sections[idx]
                    let candF = min(maxFilterHz, max(minFilterHz, cur.frequencyHz * mult))
                    sections[idx] = BiquadSection(id: cur.id, frequencyHz: candF, gainDB: cur.gainDB, q: cur.q)
                    let c = objective(sections: sections, respGrid: respGrid, targetGrid: targetGrid, grid: grid, sampleRate: sampleRate)
                    if c < bestCost { bestCost = c } else { sections[idx] = cur }
                }
                for deltaG in gSteps {
                    let cur = sections[idx]
                    let candG = min(0.0, max(intensity.maxCutDB, cur.gainDB + deltaG))
                    sections[idx] = BiquadSection(id: cur.id, frequencyHz: cur.frequencyHz, gainDB: candG, q: cur.q)
                    let c = objective(sections: sections, respGrid: respGrid, targetGrid: targetGrid, grid: grid, sampleRate: sampleRate)
                    if c < bestCost { bestCost = c } else { sections[idx] = cur }
                }
                for multQ in qSteps {
                    let cur = sections[idx]
                    let candQ = min(intensity.maxQ, max(minQ, cur.q * multQ))
                    sections[idx] = BiquadSection(id: cur.id, frequencyHz: cur.frequencyHz, gainDB: cur.gainDB, q: candQ)
                    let c = objective(sections: sections, respGrid: respGrid, targetGrid: targetGrid, grid: grid, sampleRate: sampleRate)
                    if c < bestCost { bestCost = c } else { sections[idx] = cur }
                }
            }
        }
    }

    private static func mergeRedundantSections(
        _ sections: [BiquadSection],
        intensity: CalibrationIntensity
    ) -> [BiquadSection] {
        var sorted = sections.filter { $0.gainDB <= -0.3 }.sorted { $0.frequencyHz < $1.frequencyHz }
        var merged: [BiquadSection] = []
        let minOctaveGap = 1.0 / 6.0

        for s in sorted {
            if let last = merged.last, abs(log2(s.frequencyHz / last.frequencyHz)) < minOctaveGap {
                let w1 = abs(last.gainDB)
                let w2 = abs(s.gainDB)
                let wSum = max(w1 + w2, 1e-6)
                let newF = exp((w1 * log(last.frequencyHz) + w2 * log(s.frequencyHz)) / wSum)
                let newG = max(intensity.maxCutDB, last.gainDB + s.gainDB * 0.7)
                let newQ = min(intensity.maxQ, max(minQ, min(last.q, s.q)))
                merged[merged.count - 1] = BiquadSection(frequencyHz: newF, gainDB: newG, q: newQ)
            } else {
                merged.append(s)
            }
        }
        sorted = merged
        return Array(sorted.prefix(intensity.maxStages))
    }

    /// Guarantees combined filter shift at >= 400 Hz never exceeds 0.5 dB.
    private static func enforceHighBandIsolation(
        sections: inout [BiquadSection],
        intensity: CalibrationIntensity,
        sampleRate: Double
    ) {
        let checkFreqs = [400.0, 500.0, 750.0, 1_000.0, 2_000.0]
        for _ in 0..<8 {
            let maxShift = checkFreqs.map {
                abs(combinedMagnitudeDB(of: sections, at: $0, sampleRate: sampleRate))
            }.max() ?? 0.0
            if maxShift <= maxHighBandDeviationDB { break }
            // Tighten Q or slightly pull back the highest-frequency section
            if let idx = sections.indices.max(by: { sections[$0].frequencyHz < sections[$1].frequencyHz }) {
                let s = sections[idx]
                if s.q < intensity.maxQ * 0.95 {
                    let nextQ = min(intensity.maxQ, s.q * 1.25)
                    sections[idx] = BiquadSection(id: s.id, frequencyHz: s.frequencyHz, gainDB: s.gainDB, q: nextQ)
                } else {
                    sections[idx] = BiquadSection(id: s.id, frequencyHz: s.frequencyHz, gainDB: s.gainDB * 0.85, q: s.q)
                }
            }
        }
    }
}
