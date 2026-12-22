import AcousticDSP
import CRealtimeDSP
import Foundation
import Testing

@Suite("Closed-Loop A/B Verification & Residual Refinement Tests")
struct ClosedLoopRefinerTests {
    @Test("Synthetic strong-standing-wave room passes real CRealtimeDSP closed-loop verification")
    func strongStandingWaveRoomClosedLoopSimulation() async throws {
        let sr = 48_000.0
        let stimulus = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: sr)
        )

        // Synthetic room modes: +11 dB @ 63 Hz, +8 dB @ 125 Hz, deep -9 dB null @ 95 Hz
        let roomA = simulateRoomResponse(signal: stimulus.fullSignal, sampleRate: sr, offsetDB: 0.0)
        let roomLeft = simulateRoomResponse(signal: stimulus.fullSignal, sampleRate: sr, offsetDB: -1.0)
        let roomRight = simulateRoomResponse(signal: stimulus.fullSignal, sampleRate: sr, offsetDB: 1.0)

        let deconvCenter = Deconvolver.deconvolve(recording: roomA, recordingSampleRate: sr, stimulus: stimulus)
        let deconvLeft = Deconvolver.deconvolve(recording: roomLeft, recordingSampleRate: sr, stimulus: stimulus)
        let deconvRight = Deconvolver.deconvolve(recording: roomRight, recordingSampleRate: sr, stimulus: stimulus)

        let points = [
            MeasurementPoint(position: .center, curve: deconvCenter.curve, snrDB: deconvCenter.snrDB, psnrDB: deconvCenter.psnrDB, coherence20To300Hz: deconvCenter.coherence20To300Hz),
            MeasurementPoint(position: .left, curve: deconvLeft.curve, snrDB: deconvLeft.snrDB, psnrDB: deconvLeft.psnrDB, coherence20To300Hz: deconvLeft.coherence20To300Hz),
            MeasurementPoint(position: .right, curve: deconvRight.curve, snrDB: deconvRight.snrDB, psnrDB: deconvRight.psnrDB, coherence20To300Hz: deconvRight.coherence20To300Hz),
        ]
        let spatial = try #require(Deconvolver.spatialPowerAverage(points: points))
        let solved = PEQSolver.solve(response: spatial.H_A_avg, intensity: .standard, sampleRate: sr)

        // Run closed-loop verification through real CRealtimeDSP kernel!
        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: spatial.H_A_center,
            H_A_avg: spatial.H_A_avg,
            targetCurve: solved.targetCurve,
            initialPreset: solved.preset,
            intensity: .standard,
            sampleRate: sr,
            maxRounds: 2
        ) { verificationPreset in
            // Verify frozen-spec-addendum P0-2: makeup gain MUST be 0 during closed-loop B sweep
            #expect(verificationPreset.makeupGainDB == 0.0)

            let ctx = try #require(a3_dsp_create(sr))
            defer { a3_dsp_destroy(ctx) }
            var bank = PEQSolver.makeFilterBank(
                from: verificationPreset,
                sampleRate: sr,
                isClosedLoopVerification: true
            )
            #expect(a3_dsp_publish_bank(ctx, &bank))
            a3_dsp_set_ab_mode(ctx, 1)
            a3_dsp_set_loudness_align(ctx, 0)

            // Warm up 30 ms fade with silence so sweep starts cleanly in B mode
            let warmup = [Float](repeating: 0.0, count: 2048)
            var wOutL = [Float](repeating: 0.0, count: 2048)
            var wOutR = [Float](repeating: 0.0, count: 2048)
            a3_dsp_process_planar(ctx, warmup, warmup, &wOutL, &wOutR, 2048)

            let total = stimulus.fullSignal.count
            var dspOutL = [Float](repeating: 0.0, count: total)
            var dspOutR = [Float](repeating: 0.0, count: total)
            stimulus.fullSignal.withUnsafeBufferPointer { buf in
                a3_dsp_start_injection(ctx, buf.baseAddress!, UInt64(total), 1, 0)
                a3_dsp_process_planar(ctx, nil, nil, &dspOutL, &dspOutR, UInt32(total))
            }

            let roomB = simulateRoomResponse(signal: dspOutL, sampleRate: sr, offsetDB: 0.0)
            return Deconvolver.deconvolve(
                recording: roomB,
                recordingSampleRate: sr,
                stimulus: stimulus
            ).curve
        }

        #expect(outcome.report.verified)
        #expect(!outcome.report.flatRoomBypass)
        #expect(outcome.report.failureReason == nil)
        #expect(outcome.report.effectivePeakReductionDB <= -1.5)
        #expect(outcome.report.peakExcessAfterDB < outcome.report.peakExcessBeforeDB)
        #expect(outcome.report.stdDevAfterDB < outcome.report.stdDevBeforeDB)
        #expect(outcome.report.midHighDeltaDB < 0.6)
        #expect(outcome.report.convergedRounds >= 1 && outcome.report.convergedRounds <= 2)
        // Final audition preset restores loudness alignment makeup gain
        #expect(outcome.finalPreset.makeupGainDB > 0.0)
        for s in outcome.finalPreset.sections {
            #expect(s.gainDB <= 0.0)
        }
    }

    @Test("ClosedLoopRefiner rejects broken physical DSP path when B-state shows no reduction")
    func brokenPhysicalLinkFailsVerificationGate() async throws {
        let grid = Deconvolver.canonicalFrequencyGrid()
        let mags = grid.map { f in 10.0 * exp(-pow(log2(f / 65.0) / 0.14, 2.0)) }
        let curveA = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: mags)
        let solved = PEQSolver.solve(response: curveA, intensity: .standard)

        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: curveA,
            H_A_avg: curveA,
            targetCurve: solved.targetCurve,
            initialPreset: solved.preset,
            intensity: .standard
        ) { _ in
            // Simulate bypassed DSP: H_B_center is identical to H_A_center
            return curveA
        }

        #expect(!outcome.report.verified)
        #expect(!outcome.report.flatRoomBypass)
        #expect(outcome.report.failureReason != nil)
        #expect(abs(outcome.report.effectivePeakReductionDB) < 0.5)
    }

    @Test("Flat room bypass skips cut-ratio gate and checks |H_B_center - H_A_center| < 1.5 dB")
    func flatRoomBypassBoundary() async throws {
        let grid = Deconvolver.canonicalFrequencyGrid()
        let flatMags = grid.map { f -> Double in
            f >= 300.0 ? 0.0 : 0.8 * log2(300.0 / max(f, 40.0))
        }
        let flatCurve = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: flatMags)
        let solved = PEQSolver.solve(response: flatCurve, intensity: .standard)

        // Pass case: measurement drift within 0.4 dB
        let passOutcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: flatCurve,
            H_A_avg: flatCurve,
            targetCurve: solved.targetCurve,
            initialPreset: solved.preset,
            intensity: .standard
        ) { _ in
            FrequencyResponseCurve(
                frequenciesHz: grid,
                magnitudesDB: flatMags.map { $0 + 0.4 }
            )
        }
        #expect(passOutcome.report.flatRoomBypass)
        #expect(passOutcome.report.verified)
        #expect(passOutcome.report.convergedRounds == 1)

        // Fail case: unexpected 2.2 dB jump (> 1.5 dB limit)
        let failOutcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: flatCurve,
            H_A_avg: flatCurve,
            targetCurve: solved.targetCurve,
            initialPreset: solved.preset,
            intensity: .standard
        ) { _ in
            FrequencyResponseCurve(
                frequenciesHz: grid,
                magnitudesDB: flatMags.map { $0 + 2.2 }
            )
        }
        #expect(failOutcome.report.flatRoomBypass)
        #expect(!failOutcome.report.verified)
        #expect(failOutcome.report.failureReason != nil)
    }

    @Test("Damped residual refinement converges under-cut response in round 2")
    func dampedResidualRefinementConvergesInRoundTwo() async throws {
        let grid = Deconvolver.canonicalFrequencyGrid()
        // Strong +11 dB peak at 70 Hz (relative to Harman +3.75 dB target -> +7.25 dB excess)
        let magsA = grid.map { f in 11.0 * exp(-pow(log2(f / 70.0) / 0.22, 2.0)) }
        let curveA = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsA)
        let target = PEQSolver.buildTargetCurve(from: curveA)
        // Intentionally under-cut initial preset (-4.0 dB instead of ~ -7.5 dB)
        let underCutPreset = FilterPreset(
            intensity: .standard,
            sections: [BiquadSection(frequencyHz: 70.0, gainDB: -4.0, q: 3.8)],
            makeupGainDB: 0.3
        )

        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: curveA,
            H_A_avg: curveA,
            targetCurve: target,
            initialPreset: underCutPreset,
            intensity: .standard,
            maxRounds: 2
        ) { preset in
            let magsB = grid.map { f in
                let a = curveA.magnitudeDB(at: f) ?? 0.0
                let eq = PEQSolver.combinedMagnitudeDB(of: preset.sections, at: f)
                return a + eq
            }
            return FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsB)
        }

        #expect(outcome.report.verified)
        #expect(outcome.report.convergedRounds == 2)
        // Round 2 deepened the 70 Hz cut beyond -4.0 dB
        let refinedGain = outcome.finalPreset.sections.first?.gainDB ?? 0.0
        #expect(refinedGain < -5.5)
        #expect(outcome.report.peakExcessAfterDB < outcome.report.peakExcessBeforeDB - 4.0)
    }

    @Test("ClosedLoopRefiner rejects -40 dB full-band B-state level drop without creating fake bass trap")
    func rejectsSevereMidbandLevelDrop() async throws {
        let grid = Deconvolver.canonicalFrequencyGrid()
        let magsA = grid.map { f in 9.5 * exp(-pow(log2(f / 88.9) / 0.14, 2.0)) }
        let curveA = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsA)
        let solved = PEQSolver.solve(response: curveA, intensity: .standard)

        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: curveA,
            H_A_avg: curveA,
            targetCurve: solved.targetCurve,
            initialPreset: solved.preset,
            intensity: .standard
        ) { preset in
            // Simulate -40.6 dB full-band level drop during B-state sweep
            let magsB = grid.map { f in
                let a = curveA.magnitudeDB(at: f) ?? 0.0
                let eq = PEQSolver.combinedMagnitudeDB(of: preset.sections, at: f)
                return a + eq - 40.6
            }
            return FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsB)
        }

        #expect(!outcome.report.verified)
        #expect(!outcome.report.flatRoomBypass)
        let reason = try #require(outcome.report.failureReason)
        #expect(reason.contains("偏移"))
        #expect(reason.contains("麦克风") || reason.contains("音量"))
        // Must not project -40 dB drop into a fake bass trap on H_B_est
        #expect(outcome.report.H_B_est == curveA)
    }

    @Test("ClosedLoopRefiner aligns small +-2 dB midband drift without creating fake bass trap")
    func alignsSmallMidbandDriftWithoutFakeBassTrap() async throws {
        let grid = Deconvolver.canonicalFrequencyGrid()
        let magsA = grid.map { f in 9.0 * exp(-pow(log2(f / 88.9) / 0.14, 2.0)) }
        let curveA = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsA)
        let solved = PEQSolver.solve(response: curveA, intensity: .standard)

        for driftDB in [-2.0, 2.0] {
            let outcome = try await ClosedLoopRefiner.verifyAndRefine(
                H_A_center: curveA,
                H_A_avg: curveA,
                targetCurve: solved.targetCurve,
                initialPreset: solved.preset,
                intensity: .standard,
                maxRounds: 1
            ) { preset in
                let magsB = grid.map { f in
                    let a = curveA.magnitudeDB(at: f) ?? 0.0
                    let eq = PEQSolver.combinedMagnitudeDB(of: preset.sections, at: f)
                    return a + eq + driftDB
                }
                return FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsB)
            }

            #expect(outcome.report.verified)
            #expect(outcome.report.failureReason == nil)
            // Untouched midband (400 Hz - 2 kHz) must remain aligned to H_A_avg
            for fMid in [400.0, 600.0, 1_000.0, 2_000.0] {
                let aVal = curveA.magnitudeDB(at: fMid) ?? 0.0
                let bEstVal = outcome.report.H_B_est.magnitudeDB(at: fMid) ?? 0.0
                #expect(abs(bEstVal - aVal) < 0.35)
            }
            // 160-280 Hz region must reflect true filter effect without fake -2 dB trap
            for fUpperBass in [160.0, 200.0, 240.0, 280.0] {
                let aVal = curveA.magnitudeDB(at: fUpperBass) ?? 0.0
                let eqVal = PEQSolver.combinedMagnitudeDB(of: solved.preset.sections, at: fUpperBass)
                let bEstVal = outcome.report.H_B_est.magnitudeDB(at: fUpperBass) ?? 0.0
                #expect(abs(bEstVal - (aVal + eqVal)) < 0.35)
            }
        }
    }


    @Test("projectToSpatialAverage uses 100% physical delta <= 300 Hz, cosine blend 300-450 Hz, and 100% DSP response >= 450 Hz")
    func projectToSpatialAverageCosineBlendAndHighBandDecoupling() {
        let grid = Deconvolver.canonicalFrequencyGrid()
        let sections = [BiquadSection(frequencyHz: 110.0, gainDB: -7.0, q: 4.0)]
        let haAvg = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: grid.map { _ in -20.0 })
        let haCenter = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: grid.map { _ in -20.0 })
        // B-state has real -7 dB cut at 110 Hz plus +-9 dB comb-filtering artifact across 350 Hz - 10 kHz
        let hbCenter = FrequencyResponseCurve(
            frequenciesHz: grid,
            magnitudesDB: grid.map { f in
                let dsp = PEQSolver.combinedMagnitudeDB(of: sections, at: f)
                let artifact = f >= 350.0 ? 9.0 * sin(2.0 * Double.pi * f / 900.0) : 0.0
                return -20.0 + dsp + artifact
            }
        )

        let projected = ClosedLoopRefiner.projectToSpatialAverage(
            H_A_avg: haAvg,
            H_A_center: haCenter,
            H_B_center: hbCenter,
            midbandOffsetDB: 0.0,
            appliedSections: sections,
            sampleRate: 48_000.0
        )

        // <= 300 Hz preserves exact physical differential
        let cut110 = (projected.magnitudeDB(at: 110.0) ?? 0.0) - (-20.0)
        #expect(abs(cut110 - (-7.0)) < 0.25)

        // >= 450 Hz strictly follows DSP combinedMagnitudeDB (zero +-9 dB handheld artifact)
        for fHigh in [500.0, 1_000.0, 2_500.0, 6_000.0] {
            let delta = (projected.magnitudeDB(at: fHigh) ?? 0.0) - (-20.0)
            let expectedDSP = PEQSolver.combinedMagnitudeDB(of: sections, at: fHigh)
            #expect(abs(delta - expectedDSP) < 0.05)
        }
    }

    @Test("Real wall-adjacent A3 broadband 75-160 Hz mound (+16..+24 dB) converges cleanly with zero 400 Hz+ drift")
    func wallAdjacentA3BroadbandMoundRegression() async throws {
        let grid = Deconvolver.canonicalFrequencyGrid()

        // Models a real wall-adjacent A3 speaker response:
        // - Natural sub-bass roll-off below ~55 Hz
        // - Broadband wall-boundary mound across 75-160 Hz peaking around +21 dB (span +16..+24 dB)
        // - Secondary room mode ridge around 135 Hz
        // - Flat anechoic/nearfield response above 400 Hz (0 dB reference)
        let wallMags = grid.map { f -> Double in
            // Natural A3 port/woofer roll-off below ~58 Hz + broadband +11 dB wall-boundary shelf below 180 Hz
            let subRolloff = f < 58.0 ? -24.0 * pow(log2(58.0 / max(f, 20.0)), 1.7) : 0.0
            let boundaryShelf = 11.0 / (1.0 + pow(f / 175.0, 4.0))
            let mainWallMound = 9.5 * exp(-pow(log2(f / 105.0) / 0.30, 2.0))
            let upperWallMode = 7.5 * exp(-pow(log2(f / 145.0) / 0.16, 2.0))
            let lowerWallShoulder = 5.5 * exp(-pow(log2(f / 80.0) / 0.18, 2.0))
            let highBandFlat = f >= 400.0 ? 0.15 * sin(2.0 * Double.pi * log2(f / 400.0)) : 0.0
            return subRolloff + boundaryShelf + mainWallMound + upperWallMode + lowerWallShoulder + highBandFlat
        }

        let curveA = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: wallMags)

        // Sanity-check input reflects real wall-adjacent A3 profile (+16..+24 dB in 75-160 Hz, flat >= 400 Hz)
        let peak75To160 = zip(grid, wallMags)
            .filter { $0.0 >= 75.0 && $0.0 <= 160.0 }
            .map(\.1)
            .max() ?? 0.0
        #expect(peak75To160 >= 16.0 && peak75To160 <= 25.0)

        let solved = PEQSolver.solve(response: curveA, intensity: .standard)
        #expect(!solved.preset.sections.isEmpty)
        #expect(solved.preset.sections.contains(where: { $0.type == .lowShelf }))
        for section in solved.preset.sections {
            #expect(section.gainDB <= 0.0)
        }

        // End-to-end closed-loop B-state refinement with realistic 88% physical coupling efficiency
        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: curveA,
            H_A_avg: curveA,
            targetCurve: solved.targetCurve,
            initialPreset: solved.preset,
            intensity: .standard
        ) { candidatePreset in
            let bMags = zip(grid, wallMags).map { f, magA in
                let filterDB = PEQSolver.combinedMagnitudeDB(of: candidatePreset.sections, at: f)
                return magA + 0.88 * filterDB
            }
            return FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: bMags)
        }

        // Must converge cleanly in 1-2 rounds and pass verification gate
        #expect(outcome.report.verified)
        #expect(!outcome.report.flatRoomBypass)
        #expect(outcome.report.convergedRounds >= 1 && outcome.report.convergedRounds <= 2)

        // Must deeply attenuate the 75-180 Hz wall mound
        #expect(outcome.report.effectivePeakReductionDB <= -8.0)
        #expect(outcome.report.peakExcessAfterDB < outcome.report.peakExcessBeforeDB - 8.0)
        #expect(outcome.report.stdDevAfterDB < outcome.report.stdDevBeforeDB)

        let maxCut75To180 = grid
            .filter { $0 >= 75.0 && $0 <= 180.0 }
            .map { PEQSolver.combinedMagnitudeDB(of: outcome.finalPreset.sections, at: $0) }
            .min() ?? 0.0
        #expect(maxCut75To180 <= -10.0)

        // Strictly zero drift above 400 Hz (<= 0.5 dB everywhere >= 400 Hz)
        #expect(outcome.report.midHighDeltaDB <= 0.5)
        for fHigh in grid where fHigh >= 400.0 {
            let filterDelta = abs(PEQSolver.combinedMagnitudeDB(of: outcome.finalPreset.sections, at: fHigh))
            #expect(filterDelta <= 0.5)
        }
        for section in outcome.finalPreset.sections {
            #expect(section.gainDB <= 0.0)
        }
    }

    // MARK: - Synthetic Room Simulator

    private func simulateRoomResponse(
        signal: [Float],
        sampleRate: Double,
        offsetDB: Double
    ) -> [Float] {
        var x = signal
        x = applyBiquad(x, frequencyHz: 63.0, gainDB: 11.0 + offsetDB, q: 4.5, sampleRate: sampleRate)
        x = applyBiquad(x, frequencyHz: 125.0, gainDB: 8.0 - offsetDB * 0.5, q: 4.2, sampleRate: sampleRate)
        x = applyBiquad(x, frequencyHz: 95.0, gainDB: -9.0, q: 6.0, sampleRate: sampleRate)
        return x
    }

    private func applyBiquad(
        _ signal: [Float],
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
            let v = Double(signal[i])
            let y = b0 * v + z1
            z1 = b1 * v - a1 * y + z2
            z2 = b2 * v - a2 * y
            out[i] = Float(y)
        }
        return out
    }
}
