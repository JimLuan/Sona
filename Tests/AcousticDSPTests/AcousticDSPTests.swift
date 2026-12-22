import AcousticDSP
import CRealtimeDSP
import Foundation
import Testing

@Suite("AcousticDSP Signal, Gate & PEQ Solver Tests")
struct AcousticDSPTests {
    @Test("SweepGenerator creates 4.45 s dual-chirp log sweep and -18 dBFS pink noise check")
    func sweepAndPinkNoiseSpecifications() {
        let stimulus = SweepGenerator.generateCalibrationSweep()
        #expect(abs(stimulus.config.totalDurationSeconds - 4.45) < 1e-6)
        #expect(stimulus.fullSignal.count == stimulus.config.totalSamples)
        #expect(stimulus.inverseFilter.count == stimulus.logSweep.count)

        let pink = SweepGenerator.generatePinkNoiseCheck(durationSeconds: 1.0, sampleRate: 48_000.0)
        #expect(pink.count == 48_000)
        let rmsDB = SignalQualityGate.rmsDBFS(pink)
        let peakDB = SignalQualityGate.peakDBFS(pink)
        #expect(abs(rmsDB - (-18.0)) < 0.5)
        #expect(peakDB < -0.5)
    }

    @Test("Farina inverse filter is normalized to 0 dB direct-through and aligns delayed recordings")
    func farinaDirectThroughZeroDBAndDelayAlignment() {
        let stimulus = SweepGenerator.generateCalibrationSweep()
        let delaySamples = 1_200
        var delayed = [Float](repeating: 0.0, count: delaySamples)
        delayed.append(contentsOf: stimulus.fullSignal)
        delayed.append(contentsOf: [Float](repeating: 0.0, count: 4_800))

        let res = Deconvolver.deconvolve(
            recording: delayed,
            recordingSampleRate: 48_000.0,
            stimulus: stimulus,
            enableClockDriftCorrection: true,
            applyBuiltInMicCompensation: false
        )

        #expect(abs(res.leadChirpLagSamples - (stimulus.config.leadChirpStartOffset + delaySamples)) <= 2)
        for freq in [100.0, 250.0, 1_000.0, 4_000.0] {
            let mag = res.curve.magnitudeDB(at: freq) ?? -99.0
            #expect(abs(mag) < 0.75)
        }
        #expect(res.snrDB >= 30.0)
        #expect(res.psnrDB >= 30.0)
        #expect(res.coherence20To300Hz >= 0.95)
    }

    @Test("Deconvolver recovers synthetic room resonance and applies 3-point spatial power average")
    func syntheticRoomRecoveryAndSpatialAverage() {
        let stimulus = SweepGenerator.generateCalibrationSweep()
        // Build a synthetic room with a +8 dB peaking resonance at 75 Hz
        let roomResonance = applyPeakingBiquad(
            signal: stimulus.fullSignal,
            frequencyHz: 75.0,
            gainDB: 8.0,
            q: 4.5,
            sampleRate: 48_000.0
        )

        let centerDeconv = Deconvolver.deconvolve(
            recording: roomResonance,
            recordingSampleRate: 48_000.0,
            stimulus: stimulus
        )
        let peak75 = centerDeconv.curve.magnitudeDB(at: 75.0) ?? 0.0
        let ref1k = centerDeconv.curve.magnitudeDB(at: 1_000.0) ?? 0.0
        #expect(abs((peak75 - ref1k) - 8.0) < 1.5)

        // Spatial 3-point average must preserve H_A_center verbatim
        let shiftedLeft = FrequencyResponseCurve(
            frequenciesHz: centerDeconv.curve.frequenciesHz,
            magnitudesDB: centerDeconv.curve.magnitudesDB.map { $0 - 2.0 }
        )
        let shiftedRight = FrequencyResponseCurve(
            frequenciesHz: centerDeconv.curve.frequenciesHz,
            magnitudesDB: centerDeconv.curve.magnitudesDB.map { $0 + 2.0 }
        )
        let points = [
            MeasurementPoint(position: .center, curve: centerDeconv.curve, snrDB: 40, psnrDB: 45, coherence20To300Hz: 0.99),
            MeasurementPoint(position: .left, curve: shiftedLeft, snrDB: 40, psnrDB: 45, coherence20To300Hz: 0.99),
            MeasurementPoint(position: .right, curve: shiftedRight, snrDB: 40, psnrDB: 45, coherence20To300Hz: 0.99),
        ]
        let avgResult = Deconvolver.spatialPowerAverage(points: points)
        #expect(avgResult != nil)
        #expect(avgResult?.H_A_center == centerDeconv.curve)

        // Power average of (0, -2, +2) dB is > 0 dB (~ +0.34 dB)
        let center1k = avgResult!.H_A_center.magnitudeDB(at: 1_000.0)!
        let avg1k = avgResult!.H_A_avg.magnitudeDB(at: 1_000.0)!
        #expect(abs((avg1k - center1k) - 0.34) < 0.1)

        // Built-in Mac mic compensation boosts 40 Hz by +3 dB and caps at +6 dB relative to dry
        let dryDeconv = Deconvolver.deconvolve(
            recording: stimulus.fullSignal,
            recordingSampleRate: 48_000.0,
            stimulus: stimulus,
            applyBuiltInMicCompensation: false
        )
        let compDeconv = Deconvolver.deconvolve(
            recording: stimulus.fullSignal,
            recordingSampleRate: 48_000.0,
            stimulus: stimulus,
            applyBuiltInMicCompensation: true
        )
        let delta40 = (compDeconv.curve.magnitudeDB(at: 40.0) ?? 0.0) - (dryDeconv.curve.magnitudeDB(at: 40.0) ?? 0.0)
        let delta20 = (compDeconv.curve.magnitudeDB(at: 20.0) ?? 0.0) - (dryDeconv.curve.magnitudeDB(at: 20.0) ?? 0.0)
        #expect(compDeconv.builtInCompensationApplied)
        #expect(abs(delta40 - 3.0) < 0.15)
        #expect(abs(delta20 - 6.0) < 0.15)
    }

    @Test("SignalQualityGate enforces noise floor, playback level, clipping, SNR, and coherence")
    func signalQualityGateThresholds() {
        let silent = [Float](repeating: 0.0, count: 4_096)
        #expect(SignalQualityGate.evaluateNoiseFloor(samples: silent).issue == .micSilent)

        let loudNoise = [Float](repeating: 0.1, count: 4_096) // -20 dBFS
        #expect(SignalQualityGate.evaluateNoiseFloor(samples: loudNoise).issue == .tooNoisy)

        let quietRoom = [Float](repeating: 0.001, count: 4_096) // -60 dBFS
        let quietReport = SignalQualityGate.evaluateNoiseFloor(samples: quietRoom)
        #expect(quietReport.passed && quietReport.issue == nil)

        let tooLow = [Float](repeating: 0.01, count: 4_096) // -40 dBFS
        #expect(SignalQualityGate.evaluatePlaybackLevel(samples: tooLow).issue == .volumeTooLow)

        let idealLevel = [Float](repeating: 0.2, count: 4_096) // -14 dBFS
        #expect(SignalQualityGate.evaluatePlaybackLevel(samples: idealLevel).passed)

        let clipped = [Float](repeating: 0.99, count: 4_096)
        let clipReport = SignalQualityGate.evaluatePlaybackLevel(samples: clipped)
        #expect(!clipReport.passed && clipReport.clipped && clipReport.issue == .volumeTooLoud)

        // gamma^2(15 dB) = 31.62 / 32.62 = 0.969 >= 0.85; gamma^2(3 dB) = 0.666 < 0.85
        #expect(SignalQualityGate.equivalentCoherence(snrDB: 15.0) > 0.96)
        #expect(SignalQualityGate.equivalentCoherence(snrDB: 3.0) < 0.70)
    }

    @Test("PEQSolver generates cut-only 20-300 Hz filters, preserves 400 Hz+, and maps 3 tiers")
    func peqSolverConstraintsAndThreeTiers() {
        let grid = Deconvolver.canonicalFrequencyGrid()
        let mags = grid.map { f -> Double in
            var db = 0.0
            // Strong standing waves at 58 Hz (+10 dB), 118 Hz (+8 dB), 215 Hz (+5.5 dB)
            db += 10.0 * exp(-pow(log2(f / 58.0) / 0.12, 2.0))
            db += 8.0 * exp(-pow(log2(f / 118.0) / 0.14, 2.0))
            db += 5.5 * exp(-pow(log2(f / 215.0) / 0.15, 2.0))
            // Deep cancellation null at 90 Hz (-10 dB) — MUST NOT be boosted
            db -= 10.0 * exp(-pow(log2(f / 90.0) / 0.10, 2.0))
            return db
        }
        let roomCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: mags)
        let solved = PEQSolver.solveAllPresets(response: roomCurve, sampleRate: 48_000.0)

        for tier in CalibrationIntensity.allCases {
            let preset = solved.presets[tier]!
            #expect(!preset.sections.isEmpty)
            #expect(preset.sections.count <= tier.maxStages)

            for s in preset.sections {
                #expect(s.frequencyHz >= 25.0 && s.frequencyHz <= 300.0)
                #expect(s.gainDB <= 0.0 && s.gainDB >= (s.type == .lowShelf ? tier.maxLowShelfCutDB : tier.maxCutDB) - 1e-6)
                #expect(s.q >= 0.8 && s.q <= tier.maxQ + 1e-6)
            }

            // 400 Hz+ timbre preservation <= 0.5 dB
            for fHigh in [400.0, 600.0, 1_000.0, 2_000.0, 8_000.0] {
                let shift = abs(PEQSolver.combinedMagnitudeDB(of: preset.sections, at: fHigh))
                #expect(shift <= 0.51)
            }

            // Makeup gain bounded in [0, 3] dB and disabled during closed-loop verification
            #expect(preset.makeupGainDB >= 0.0 && preset.makeupGainDB <= 3.0)
            #expect(LoudnessMatcher.effectiveMakeupGainLinear(preset: preset, isClosedLoopVerification: true, loudnessAlignEnabled: true) == 1.0)
            #expect(LoudnessMatcher.effectiveMakeupGainLinear(preset: preset, isClosedLoopVerification: false, loudnessAlignEnabled: true) >= 1.0)
        }

        // Strong preset cuts at least as deeply as gentle at 58 Hz
        let gentleCut58 = PEQSolver.combinedMagnitudeDB(of: solved.presets[.gentle]!.sections, at: 58.0)
        let strongCut58 = PEQSolver.combinedMagnitudeDB(of: solved.presets[.strong]!.sections, at: 58.0)
        #expect(strongCut58 <= gentleCut58)
    }

    @Test("ReferenceTrackSynthesizer generates warm, click-free, zero-harshness bass loop at 48 kHz and 192 kHz")
    func referenceTrackSynthesizerFormatAndLevels() throws {
        for sr in [48_000.0, 192_000.0] {
            let track = ReferenceTrackSynthesizer.synthesizeAuditionLoop(
                sampleRate: sr,
                durationSeconds: 4.0,
                channels: 2
            )
            let frames = Int((4.0 * sr).rounded())
            #expect(track.count == frames * 2)

            let rmsDB = SignalQualityGate.rmsDBFS(track)
            let peakDB = SignalQualityGate.peakDBFS(track)
            let maxAbs = track.reduce(Float(0)) { max($0, abs($1)) }
            #expect(rmsDB > -22.5 && rmsDB < -16.0)
            #expect(peakDB <= -5.9)
            #expect(maxAbs <= 0.51)

            // Loop boundaries are faded to near-zero for seamless looping
            #expect(abs(track[0]) < 1e-4)
            #expect(abs(track[track.count - 1]) < 1e-4)

            // Check sample-to-sample slew rate (left channel) is completely pop-free
            var maxSlew: Float = 0
            for i in 1..<frames {
                maxSlew = max(maxSlew, abs(track[i * 2] - track[(i - 1) * 2]))
            }
            #expect(maxSlew < (sr > 100_000 ? 0.03 : 0.08))

            // FFT spectral check on 1.0 s slice: warm bass (40-250 Hz) must dominate 6-16 kHz by >= 30 dB
            let fftLen = sr > 100_000 ? 65_536 : 16_384
            var slice = [Float](repeating: 0, count: fftLen)
            let startFrame = frames / 4
            for i in 0..<fftLen {
                let w = 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / Double(fftLen - 1)))
                slice[i] = track[(startFrame + i) * 2] * Float(w)
            }
            let spec = SweepGenerator.realFFT(slice, fftLength: fftLen)
            let binHz = sr / Double(fftLen)
            var bassPower = 0.0
            var highPower = 0.0
            let half = fftLen / 2
            for k in 1..<half {
                let f = Double(k) * binHz
                let re = Double(spec.real[k]); let im = Double(spec.imag[k]); let p = re * re + im * im
                if f >= 40.0 && f <= 250.0 {
                    bassPower += p
                } else if f >= 6_000.0 && f <= 16_000.0 {
                    highPower += p
                }
            }
            let highVsBassDB = 10.0 * log10(max(highPower, 1e-20) / max(bassPower, 1e-20))
            #expect(highVsBassDB < -30.0)
        }
    }

    @Test("PEQSolver enforces Harman target curve, F3 rolloff adaptation, minQ >= 1.2, 3.0x over-cut penalty, and -14/-24/-28 dB combined cut caps")
    func peqSolverCombinedCutCapAndMinQ() {
        #expect(PEQSolver.minQ == 1.2)
        #expect(PEQSolver.overCutPenaltyWeight == 3.0)
        #expect(abs(PEQSolver.harmanTargetOffsetDB(at: 100.0) - 3.5) < 1e-6)
        #expect(abs(PEQSolver.harmanTargetOffsetDB(at: 300.0) - 0.5) < 1e-6)
        let slopePerOct = (PEQSolver.harmanTargetOffsetDB(at: 16_000.0) - PEQSolver.harmanTargetOffsetDB(at: 500.0)) / 5.0
        #expect(abs(slopePerOct - (-0.5)) < 1e-6)

        let grid = Deconvolver.canonicalFrequencyGrid()
        // Clustered bass peaks mimicking strong room boom (88 Hz, 127 Hz, 145 Hz, 195 Hz) + 380 Hz SBIR dip
        let mags = grid.map { f -> Double in
            var db = 0.0
            db += 16.0 * exp(-pow(log2(f / 88.9) / 0.14, 2.0))
            db += 15.5 * exp(-pow(log2(f / 126.9) / 0.16, 2.0))
            db += 13.0 * exp(-pow(log2(f / 145.5) / 0.15, 2.0))
            db += 7.0 * exp(-pow(log2(f / 194.9) / 0.14, 2.0))
            db -= 8.0 * exp(-pow(log2(f / 380.0) / 0.12, 2.0)) // 380 Hz SBIR must not bias 500-2000 Hz reference
            return db
        }
        let roomCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: mags)
        #expect(abs(PEQSolver.midbandReferenceDB(from: roomCurve)) < 0.2)
        let solved = PEQSolver.solveAllPresets(response: roomCurve, sampleRate: 48_000.0)
        let denseLowGrid = Deconvolver.canonicalFrequencyGrid(count: 256, minHz: 25.0, maxHz: 300.0)

        let expectedCaps: [CalibrationIntensity: Double] = [
            .gentle: -14.0,
            .standard: -24.0,
            .strong: -28.0,
        ]

        for tier in CalibrationIntensity.allCases {
            let preset = solved.presets[tier]!
            let cap = expectedCaps[tier]!
            #expect(tier.maxCombinedCutDB == cap)
            #expect(!preset.sections.isEmpty)

            for s in preset.sections {
                if s.type == .lowShelf {
                    #expect(s.q >= PEQSolver.lowShelfMinQ - 1e-6 && s.q <= PEQSolver.lowShelfMaxQ + 1e-6)
                    #expect(s.gainDB <= 0.0 && s.gainDB >= tier.maxLowShelfCutDB - 1e-6)
                } else {
                    #expect(s.q >= PEQSolver.minQ - 1e-6)
                    #expect(s.gainDB <= 0.0 && s.gainDB >= tier.maxCutDB - 1e-6)
                }
            }

            let minCombined = denseLowGrid
                .map { PEQSolver.combinedMagnitudeDB(of: preset.sections, at: $0, sampleRate: 48_000.0) }
                .min() ?? 0.0
            #expect(minCombined >= cap - 0.05)

            for fHigh in [400.0, 500.0, 1_000.0, 2_000.0] {
                let shift = abs(PEQSolver.combinedMagnitudeDB(of: preset.sections, at: fHigh, sampleRate: 48_000.0))
                #expect(shift <= 0.51)
            }

            // Also verify ClosedLoopRefiner.refineSectionsOnce obeys minQ >= 1.2 and combined cut cap
            let aggressiveLowQ = [
                BiquadSection(frequencyHz: 88.9, gainDB: -9.0, q: 0.7),
                BiquadSection(frequencyHz: 112.0, gainDB: -9.0, q: 0.8),
                BiquadSection(frequencyHz: 135.0, gainDB: -8.0, q: 0.9),
            ]
            let refined = ClosedLoopRefiner.refineSectionsOnce(
                sections: aggressiveLowQ,
                H_B_est: roomCurve,
                targetCurve: solved.targetCurve,
                intensity: tier,
                evalGrid: denseLowGrid,
                sampleRate: 48_000.0
            )
            for s in refined {
                #expect(s.q >= PEQSolver.minQ - 1e-6)
                #expect(s.gainDB <= 0.0)
            }
            let minRefinedCombined = denseLowGrid
                .map { PEQSolver.combinedMagnitudeDB(of: refined, at: $0, sampleRate: 48_000.0) }
                .min() ?? 0.0
            #expect(minRefinedCombined >= cap - 0.05)
        }
    }

    // MARK: - Helper

    private func applyPeakingBiquad(
        signal: [Float],
        frequencyHz: Double,
        gainDB: Double,
        q: Double,
        sampleRate: Double
    ) -> [Float] {
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * .pi * frequencyHz / sampleRate
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha / a
        let b0 = (1.0 + alpha * a) / a0
        let b1 = (-2.0 * cos(w0)) / a0
        let b2 = (1.0 - alpha * a) / a0
        let a1 = (-2.0 * cos(w0)) / a0
        let a2 = (1.0 - alpha / a) / a0

        var z1 = 0.0, z2 = 0.0
        var out = [Float](repeating: 0.0, count: signal.count)
        for i in 0..<signal.count {
            let x = Double(signal[i])
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            out[i] = Float(y)
        }
        return out
    }

    @Test("PEQSolver.detectLowFrequencyCutoffHz distinguishes compact soundbar F3, floorstander F3, and localized SBIR dips")
    func lowFrequencyCutoffDetectionCases() {
        let grid = Deconvolver.canonicalFrequencyGrid()

        // 1. Compact soundbar with 75 Hz 4th-order Butterworth HPF
        let soundbarMags = grid.map { f in -10.0 * log10(1.0 + pow(75.0 / f, 8.0)) }
        let soundbarCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: soundbarMags)
        let soundbarF3 = PEQSolver.detectLowFrequencyCutoffHz(from: soundbarCurve)
        #expect(soundbarF3 >= 65.0 && soundbarF3 <= 85.0)
        let soundbarTarget = PEQSolver.buildTargetCurve(from: soundbarCurve)
        // Below F3, target tracks speaker roll-off rather than demanding unreachable +3.5 dB sub-bass
        #expect((soundbarTarget.magnitudeDB(at: 35.0) ?? 0.0) <= (soundbarCurve.magnitudeDB(at: 35.0) ?? 0.0) + 0.5)

        // 2. Floorstander / subwoofer with 30 Hz 4th-order Butterworth HPF
        let towerMags = grid.map { f in -10.0 * log10(1.0 + pow(30.0 / f, 8.0)) }
        let towerCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: towerMags)
        let towerF3 = PEQSolver.detectLowFrequencyCutoffHz(from: towerCurve)
        #expect(towerF3 >= 25.0 && towerF3 <= 38.0)

        // 3. Localized -14 dB SBIR dip at 90 Hz that recovers below 60 Hz must NOT falsely trigger F3
        let sbirMags = grid.map { f in -14.0 * exp(-pow(log2(f / 90.0) / 0.10, 2.0)) }
        let sbirCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: sbirMags)
        let sbirF3 = PEQSolver.detectLowFrequencyCutoffHz(from: sbirCurve)
        #expect(sbirF3 == PEQSolver.minFilterHz)
    }

    @Test("Open room with isolated narrowband standing waves does NOT false-trigger boundary low-shelf")
    func isolatedStandingWavesDoNotTriggerLowShelf() {
        let grid = Deconvolver.canonicalFrequencyGrid()
        // Open-room response matching Harman baseline + two isolated narrowband standing waves (68 Hz, 138 Hz)
        let mags = grid.map { f -> Double in
            var db = PEQSolver.harmanTargetOffsetDB(at: f)
            db += 11.0 * exp(-pow(log2(f / 68.0) / 0.09, 2.0))
            db += 9.5 * exp(-pow(log2(f / 138.0) / 0.08, 2.0))
            return db
        }
        let openRoomCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: mags)
        let solved = PEQSolver.solveAllPresets(response: openRoomCurve, sampleRate: 48_000.0)

        for tier in CalibrationIntensity.allCases {
            let preset = solved.presets[tier]!
            #expect(!preset.sections.isEmpty)
            #expect(
                preset.sections.allSatisfy { $0.type == .peaking },
                "Isolated narrowband modes in an open room must not trigger .lowShelf (tier=\(tier))"
            )
        }
    }

    @Test("Legacy BiquadSection JSON without type field decodes seamlessly as .peaking and lowShelf round-trips")
    func legacyBiquadSectionJSONBackwardCompatibility() throws {
        let id = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "frequencyHz": 112.5,
          "gainDB": -7.5,
          "q": 4.2
        }
        """
        let decodedLegacy = try JSONDecoder().decode(BiquadSection.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.id == id)
        #expect(decodedLegacy.type == .peaking)
        #expect(abs(decodedLegacy.frequencyHz - 112.5) < 1e-9)
        #expect(abs(decodedLegacy.gainDB - (-7.5)) < 1e-9)
        #expect(abs(decodedLegacy.q - 4.2) < 1e-9)

        let shelf = BiquadSection(type: .lowShelf, frequencyHz: 175.0, gainDB: -10.5, q: PEQSolver.lowShelfDefaultQ)
        let encoded = try JSONEncoder().encode(shelf)
        let decodedShelf = try JSONDecoder().decode(BiquadSection.self, from: encoded)
        #expect(decodedShelf == shelf)
        #expect(decodedShelf.type == .lowShelf)

        // Verify RBJ low-shelf DC attenuation matches gainDB and Nyquist/high-band approaches 0 dB
        let magDC = PEQSolver.magnitudeDB(of: shelf, at: 20.0, sampleRate: 48_000.0)
        let magCorner = PEQSolver.magnitudeDB(of: shelf, at: 175.0, sampleRate: 48_000.0)
        let magHigh = PEQSolver.magnitudeDB(of: shelf, at: 2_000.0, sampleRate: 48_000.0)
        #expect(abs(magDC - (-10.5)) < 0.15)
        #expect(abs(magCorner - (-5.25)) < 0.25)
        #expect(abs(magHigh) < 0.05)
    }

    @Test("TierCurveDisplayMetrics differentiates gentle, standard, and strong curves and marks only verified tier as measured")
    func tierCurveDisplayMetricsDifferentiatesAllThreeTiers() {
        let freqs = Deconvolver.canonicalFrequencyGrid(count: 256, minHz: 20.0, maxHz: 20_000.0)
        // Wall-adjacent resonant room with strong 72 Hz (+12 dB) and 145 Hz (+7.5 dB) peaks
        let mags = freqs.map { f -> Double in
            let lowRoll = f < 55.0 ? -12.0 * log2(55.0 / f) : 0.0
            let peak1 = 12.0 * exp(-pow(log2(f / 72.0) / 0.18, 2))
            let peak2 = 7.5 * exp(-pow(log2(f / 145.0) / 0.20, 2))
            let peak3 = 3.2 * exp(-pow(log2(f / 220.0) / 0.22, 2))
            return lowRoll + peak1 + peak2 + peak3
        }
        let curveA = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: mags)
        let solved = PEQSolver.solveAllPresets(response: curveA, sampleRate: 48_000.0)
        let stdPreset = solved.presets[.standard]!
        let gentlePreset = solved.presets[.gentle]!
        let strongPreset = solved.presets[.strong]!

        let stdMags = freqs.map { f in
            (curveA.magnitudeDB(at: f) ?? 0.0) + PEQSolver.combinedMagnitudeDB(of: stdPreset.sections, at: f, sampleRate: 48_000.0)
        }
        let curveBStd = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: stdMags)
        let report = ClosedLoopVerificationReport(
            H_A_center: curveA,
            H_A_avg: curveA,
            H_B_center: curveBStd,
            H_B_est: curveBStd,
            targetCurve: solved.targetCurve,
            primaryPeakFrequencyHz: 72.0,
            predictedPeakReductionDB: PEQSolver.combinedMagnitudeDB(of: stdPreset.sections, at: 72.0, sampleRate: 48_000.0),
            effectivePeakReductionDB: PEQSolver.combinedMagnitudeDB(of: stdPreset.sections, at: 72.0, sampleRate: 48_000.0),
            peakExcessBeforeDB: 12.0,
            peakExcessAfterDB: 1.5,
            stdDevBeforeDB: 4.1,
            stdDevAfterDB: 1.2,
            midHighDeltaDB: 0.08,
            smoothnessImprovementPercent: 71,
            flatRoomBypass: false,
            convergedRounds: 1,
            verified: true
        )

        let gentleMetrics = TierCurveDisplayMetrics.evaluate(
            report: report, activePreset: gentlePreset, verifiedIntensity: .standard, sampleRate: 48_000.0
        )
        let standardMetrics = TierCurveDisplayMetrics.evaluate(
            report: report, activePreset: stdPreset, verifiedIntensity: .standard, sampleRate: 48_000.0
        )
        let strongMetrics = TierCurveDisplayMetrics.evaluate(
            report: report, activePreset: strongPreset, verifiedIntensity: .standard, sampleRate: 48_000.0
        )

        #expect(standardMetrics.isMeasuredForCurrentTier == true)
        #expect(gentleMetrics.isMeasuredForCurrentTier == false)
        #expect(strongMetrics.isMeasuredForCurrentTier == false)
        #expect(standardMetrics.afterCurve == report.H_B_est)
        #expect(gentleMetrics.afterCurve != standardMetrics.afterCurve)
        #expect(strongMetrics.afterCurve != standardMetrics.afterCurve)
        #expect(gentleMetrics.afterCurve != strongMetrics.afterCurve)

        let peakGentle = gentleMetrics.afterCurve.magnitudeDB(at: 72.0) ?? 0
        let peakStd = standardMetrics.afterCurve.magnitudeDB(at: 72.0) ?? 0
        let peakStrong = strongMetrics.afterCurve.magnitudeDB(at: 72.0) ?? 0
        // Stronger tier cuts more deeply at the 72 Hz primary peak
        #expect(peakGentle > peakStd + 1.0)
        #expect(peakStd > peakStrong + 0.5)
        #expect(abs(gentleMetrics.effectivePeakReductionDB - standardMetrics.effectivePeakReductionDB) > 1.0)
        #expect(abs(strongMetrics.effectivePeakReductionDB - standardMetrics.effectivePeakReductionDB) > 0.5)
        #expect(gentleMetrics.midHighDeltaDB < 0.5)
        #expect(strongMetrics.midHighDeltaDB < 0.5)
    }

    @Test("Legacy CalibrationProfile JSON without verifiedIntensity decodes cleanly defaulting to .standard")
    func legacyCalibrationProfileDecodesWithoutVerifiedIntensity() throws {
        let curve = FrequencyResponseCurve(frequenciesHz: [20, 68, 1000, 20000], magnitudesDB: [-2, 8, 0, -1])
        let report = ClosedLoopVerificationReport(
            H_A_center: curve, H_A_avg: curve, H_B_center: curve, H_B_est: curve, targetCurve: curve,
            primaryPeakFrequencyHz: 68, predictedPeakReductionDB: -6, effectivePeakReductionDB: -6,
            peakExcessBeforeDB: 8, peakExcessAfterDB: 2, stdDevBeforeDB: 3.0, stdDevAfterDB: 1.0,
            midHighDeltaDB: 0.1, smoothnessImprovementPercent: 67, flatRoomBypass: false,
            convergedRounds: 1, verified: true
        )
        let profile = CalibrationProfile(
            deviceBinding: OutputDeviceBinding(deviceUID: "a3-uid", deviceName: "A3", sampleRate: 48_000),
            selectedIntensity: .gentle,
            verifiedIntensity: .strong,
            presets: [.gentle: FilterPreset(intensity: .gentle, sections: [BiquadSection(frequencyHz: 68, gainDB: -5, q: 3.5)], makeupGainDB: 0.5)],
            micSource: .builtInMac,
            measurements: [],
            verificationReport: report
        )
        let encoded = try JSONEncoder().encode(profile)
        var obj = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        obj.removeValue(forKey: "verifiedIntensity")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)

        let decoded = try JSONDecoder().decode(CalibrationProfile.self, from: legacyData)
        #expect(decoded.verifiedIntensity == .standard)
        #expect(decoded.selectedIntensity == .gentle)
        #expect(decoded.deviceBinding.deviceUID == "a3-uid")
    }

    @Test("Wave 11 extreme wall-mounted desk prototype (95 Hz +23 dB, 133 Hz +27 dB, 200 Hz valley) achieves layered peak taming across all 3 tiers")
    func wave11ExtremeWallMountedDeskLayeredPeakTaming() {
        let grid = Deconvolver.canonicalFrequencyGrid()
        // Prototype modeled after real wall-mounted desktop measurement:
        // - 95 Hz room mode +23 dB
        // - 133 Hz primary room mode +27 dB (~+24.3 dB above Harman target)
        // - 190-220 Hz natural boundary cancellation dip (~0 dB)
        // - 500-2000 Hz clean midband reference (~0 dB)
        let mags = grid.map { f -> Double in
            let subRolloff = f < 58.0 ? -24.0 * pow(log2(58.0 / max(f, 20.0)), 1.7) : 0.0
            let boundaryMound = 11.5 * exp(-pow(log2(f / 112.0) / 0.42, 2.0))
            let mode95 = 14.6 * exp(-pow(log2(f / 95.0) / 0.17, 2.0))
            let mode133 = 18.8 * exp(-pow(log2(f / 133.0) / 0.17, 2.0))
            // Natural desk/wall cancellation valley at 195-220 Hz bringing response to ~0 dB
            let valley200 = -0.6 * exp(-pow(log2(f / 205.0) / 0.18, 2.0))
            return subRolloff + boundaryMound + mode95 + mode133 + valley200
        }
        let wallCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: mags, sampleRate: 48_000.0)

        // Confirm prototype matches real measured extreme landmarks
        let raw95 = wallCurve.magnitudeDB(at: 95.0) ?? 0.0
        let raw133 = wallCurve.magnitudeDB(at: 133.0) ?? 0.0
        let raw200 = wallCurve.magnitudeDB(at: 200.0) ?? 0.0
        #expect(raw95 >= 22.0 && raw95 <= 24.5)
        #expect(raw133 >= 26.0 && raw133 <= 28.5)
        #expect(abs(raw200) <= 2.5)

        let solved = PEQSolver.solveAllPresets(response: wallCurve, sampleRate: 48_000.0)
        let target = solved.targetCurve
        let target133 = target.magnitudeDB(at: 133.0) ?? 0.0
        let target95 = target.magnitudeDB(at: 95.0) ?? 0.0
        let target200 = target.magnitudeDB(at: 200.0) ?? 0.0

        var cut133ByTier: [CalibrationIntensity: Double] = [:]

        for tier in CalibrationIntensity.allCases {
            let preset = solved.presets[tier]!
            #expect(!preset.sections.isEmpty)
            #expect(preset.sections.count <= tier.maxStages)
            #expect(preset.sections.count <= A3Constants.maxFilterStages)

            // 1. Cut-only iron law + valid Q bounds
            for s in preset.sections {
                #expect(s.gainDB <= 0.0)
                if s.type == .lowShelf {
                    #expect(s.gainDB >= tier.maxLowShelfCutDB - 1e-6)
                    #expect(s.q >= PEQSolver.lowShelfMinQ - 1e-6 && s.q <= PEQSolver.lowShelfMaxQ + 1e-6)
                } else {
                    #expect(s.gainDB >= tier.maxCutDB - 1e-6)
                    #expect(s.q >= PEQSolver.minQ - 1e-6 && s.q <= tier.maxQ + 1e-6)
                }
            }

            // 2. 400 Hz+ mid/high timbre zero-contamination iron law (<= 0.5 dB)
            for fHigh in [400.0, 500.0, 750.0, 1_000.0, 2_000.0] {
                let shift = abs(PEQSolver.combinedMagnitudeDB(of: preset.sections, at: fHigh, sampleRate: 48_000.0))
                #expect(shift <= 0.50 + 1e-3, "Tier \(tier.rawValue) exceeded 0.5 dB at \(fHigh) Hz: \(shift)")
            }

            // 3. 200 Hz valley over-cut protection
            let cut200 = PEQSolver.combinedMagnitudeDB(of: preset.sections, at: 200.0, sampleRate: 48_000.0)
            let pred200 = raw200 + cut200
            let preExistingDip200 = max(0.0, target200 - raw200)
            let postDip200 = max(0.0, target200 - pred200)
            let overCut200 = max(0.0, postDip200 - preExistingDip200)
            #expect(overCut200 <= 1.5, "Tier \(tier.rawValue) over-cut 200 Hz valley by \(overCut200) dB")

            // 4. Combined cut cap compliance
            let denseLow = Deconvolver.canonicalFrequencyGrid(count: 256, minHz: 25.0, maxHz: 300.0)
            let minCombined = denseLow
                .map { PEQSolver.combinedMagnitudeDB(of: preset.sections, at: $0, sampleRate: 48_000.0) }
                .min() ?? 0.0
            #expect(minCombined >= tier.maxCombinedCutDB - 0.05)

            // 5. Record primary 133 Hz cut depth and check loudness makeup safety
            let cut133 = PEQSolver.combinedMagnitudeDB(of: preset.sections, at: 133.0, sampleRate: 48_000.0)
            cut133ByTier[tier] = cut133
            #expect(preset.makeupGainDB >= 0.0 && preset.makeupGainDB <= LoudnessMatcher.maxMakeupGainDB)
        }

        let gentleCut133 = cut133ByTier[.gentle]!
        let standardCut133 = cut133ByTier[.standard]!
        let strongCut133 = cut133ByTier[.strong]!

        let gentleCut95 = PEQSolver.combinedMagnitudeDB(of: solved.presets[.gentle]!.sections, at: 95.0, sampleRate: 48_000.0)
        let standardCut95 = PEQSolver.combinedMagnitudeDB(of: solved.presets[.standard]!.sections, at: 95.0, sampleRate: 48_000.0)
        let strongCut95 = PEQSolver.combinedMagnitudeDB(of: solved.presets[.strong]!.sections, at: 95.0, sampleRate: 48_000.0)

        // AC-W11-02: standard tier 133 Hz net cut >= 18 dB (residual <= +6 dB), 95 Hz substantially flattened
        #expect(standardCut133 <= -18.0, "standard cut at 133 Hz was \(standardCut133) dB")
        #expect((raw133 + standardCut133) - target133 <= 6.0)
        #expect(standardCut95 <= -12.0, "standard cut at 95 Hz was \(standardCut95) dB")
        #expect((raw95 + standardCut95) - target95 <= 8.0)

        // AC-W11-02: strong tier 133 Hz net cut >= 20 dB (residual <= +4 dB)
        #expect(strongCut133 <= -20.0, "strong cut at 133 Hz was \(strongCut133) dB")
        #expect((raw133 + strongCut133) - target133 <= 4.0)
        #expect(strongCut95 <= -13.0, "strong cut at 95 Hz was \(strongCut95) dB")

        // AC-W11-02: gentle < standard < strong strictly monotonic and clearly distinguishable
        #expect(gentleCut133 > standardCut133, "Expected gentle (\(gentleCut133)) less aggressive than standard (\(standardCut133))")
        #expect(standardCut133 > strongCut133, "Expected standard (\(standardCut133)) less aggressive than strong (\(strongCut133))")
        #expect(gentleCut95 > standardCut95 && standardCut95 > strongCut95)
        #expect(abs(standardCut133 - gentleCut133) >= 4.0)
        #expect(abs(strongCut133 - standardCut133) >= 1.0)
    }
}
