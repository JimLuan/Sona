import Foundation
import Testing
@testable import AcousticDSP
@testable import AudioEngine
import CRealtimeDSP

@Suite("Layer 1 - Real Acoustic Physics Closed-Loop Simulation (192 kHz -> 48 kHz)")
struct RealAcousticPhysicsClosedLoopTests {

    private final class CurveBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _curve: FrequencyResponseCurve?
        var curve: FrequencyResponseCurve? {
            get { lock.withLock { _curve } }
            set { lock.withLock { _curve = newValue } }
        }
    }


    /// Deterministic xorshift64* PRNG for reproducible low-level room noise floor (~ -60 dBFS).
    private struct DeterministicNoise {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        }

        mutating func nextUniform() -> Float {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let v = state &* 2685821657736338717
            // Map to [-1, 1]
            let unit = Double(v >> 11) / Double(1 << 53)
            return Float(unit * 2.0 - 1.0)
        }

        mutating func nextGaussian() -> Float {
            // Irwin-Hall approximation (sum of 4 uniforms -> approx normal, bounded)
            return (nextUniform() + nextUniform() + nextUniform() + nextUniform()) * 0.5
        }
    }

    /// Direct-Form II Transposed biquad filter for synthetic room impulse response & anti-aliasing.
    private struct BiquadFilter {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double
        var z1: Double = 0.0
        var z2: Double = 0.0

        init(coeffs: A3BiquadCoeffs) {
            self.b0 = coeffs.b0
            self.b1 = coeffs.b1
            self.b2 = coeffs.b2
            self.a1 = coeffs.a1
            self.a2 = coeffs.a2
        }

        init(lowPassCutoffHz: Double, q: Double, sampleRate: Double) {
            let omega = 2.0 * Double.pi * lowPassCutoffHz / sampleRate
            let sinW = sin(omega)
            let cosW = cos(omega)
            let alpha = sinW / (2.0 * q)
            let a0 = 1.0 + alpha
            self.b0 = ((1.0 - cosW) * 0.5) / a0
            self.b1 = (1.0 - cosW) / a0
            self.b2 = ((1.0 - cosW) * 0.5) / a0
            self.a1 = (-2.0 * cosW) / a0
            self.a2 = (1.0 - alpha) / a0
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    /// Simulates a real physical acoustic path at 192 kHz playback rate -> room modes -> anti-alias LPF -> 48 kHz mic capture + room noise floor.
    private static func simulateHeterogeneousRoomCapture(
        playbackSignal192k: [Float],
        roomModes: [(frequencyHz: Double, gainDB: Double, q: Double)],
        playbackSampleRate: Double = 192_000.0,
        micSampleRate: Double = 48_000.0,
        noiseFloorRMS: Float = 0.0005, // ~ -66 dBFS realistic quiet room noise floor
        noiseSeed: UInt64 = 0xA301_55118
    ) -> CapturedAudioBuffer {
        var modeFilters = roomModes.map { mode in
            BiquadFilter(
                coeffs: RealtimeDSPEngine.computePeakingBiquad(
                    frequencyHz: mode.frequencyHz,
                    gainDB: mode.gainDB,
                    q: mode.q,
                    sampleRate: playbackSampleRate
                )
            )
        }
        // 4th-order Butterworth anti-aliasing low-pass at 19 kHz before 4:1 decimation (192 kHz -> 48 kHz)
        var aa1 = BiquadFilter(lowPassCutoffHz: 19_000.0, q: 0.5412, sampleRate: playbackSampleRate)
        var aa2 = BiquadFilter(lowPassCutoffHz: 19_000.0, q: 1.3066, sampleRate: playbackSampleRate)

        let decimation = Int((playbackSampleRate / micSampleRate).rounded())
        var captured: [Float] = []
        captured.reserveCapacity(playbackSignal192k.count / decimation + 1)

        var noise = DeterministicNoise(seed: noiseSeed)
        // Attenuate slightly (-12 dB) so +11 dB room peaks never clip 0 dBFS during physical capture
        let acousticGain = 0.25

        for idx in 0..<playbackSignal192k.count {
            var s = Double(playbackSignal192k[idx]) * acousticGain
            for fIdx in modeFilters.indices {
                s = modeFilters[fIdx].process(s)
            }
            s = aa1.process(s)
            s = aa2.process(s)
            if idx % decimation == 0 {
                let sample = Float(s) + noise.nextGaussian() * noiseFloorRMS
                captured.append(max(-0.999, min(0.999, sample)))
            }
        }

        return CapturedAudioBuffer(
            samples: captured,
            sampleRate: micSampleRate,
            sourceKind: .usbMeasurement,
            compensationApplied: true
        )
    }

    /// Processes a mono signal through real CRealtimeDSP (`RealtimeDSPEngine`) at 192 kHz in realistic 512-frame audio blocks.
    private static func processThroughCRealtimeDSP(
        signal: [Float],
        dsp: RealtimeDSPEngine,
        calibratedB: Bool,
        loudnessAlign: Bool
    ) -> [Float] {
        dsp.resetStates()
        dsp.setLoudnessAlign(enabled: loudnessAlign)
        dsp.setABMode(calibratedB: calibratedB)

        // Warm up crossfade (40 ms at 192 kHz = 7680 frames) with silence so steady-state filter is active from sample 0
        let warmupFrames = 8_192
        let zeros = [Float](repeating: 0.0, count: warmupFrames)
        var warmOutL = [Float](repeating: 0.0, count: warmupFrames)
        var warmOutR = [Float](repeating: 0.0, count: warmupFrames)
        dsp.processPlanar(inL: zeros, inR: zeros, outL: &warmOutL, outR: &warmOutR)

        let blockSize = 512
        var output = [Float](repeating: 0.0, count: signal.count)
        var outL = [Float](repeating: 0.0, count: blockSize)
        var outR = [Float](repeating: 0.0, count: blockSize)

        var offset = 0
        while offset < signal.count {
            let count = min(blockSize, signal.count - offset)
            let chunk = Array(signal[offset..<(offset + count)])
            if count == blockSize {
                dsp.processPlanar(inL: chunk, inR: chunk, outL: &outL, outR: &outR)
                output.replaceSubrange(offset..<(offset + count), with: outL)
            } else {
                var subOutL = [Float](repeating: 0.0, count: count)
                var subOutR = [Float](repeating: 0.0, count: count)
                dsp.processPlanar(inL: chunk, inR: chunk, outL: &subOutL, outR: &subOutR)
                output.replaceSubrange(offset..<(offset + count), with: subOutL)
            }
            offset += count
        }
        return output
    }

    @Test("Dual-resonance room (55 Hz +11 dB, 118 Hz +8 dB) 192 kHz -> 48 kHz full closed loop meets all acoustic hard thresholds")
    func dualResonanceRoom192kTo48kFullClosedLoop() async throws {
        let playbackSR = 192_000.0
        let micSR = 48_000.0
        let roomModes: [(frequencyHz: Double, gainDB: Double, q: Double)] = [
            (frequencyHz: 55.0, gainDB: 11.0, q: 4.5),
            (frequencyHz: 118.0, gainDB: 8.0, q: 4.0),
        ]

        // 1. Real SweepGenerator at 192 kHz playback rate
        let sweep192k = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: playbackSR)
        ).fullSignal
        #expect(sweep192k.count > Int(playbackSR * 4.0))

        // 2. Real room convolution + 4:1 anti-aliased decimation (192 kHz -> 48 kHz) + room noise floor
        let analyzer = DefaultCalibrationAcousticAnalyzer()
        let dsp = try RealtimeDSPEngine(sampleRate: playbackSR)

        let captureCenterA = Self.simulateHeterogeneousRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: roomModes,
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0x1111
        )
        let captureLeftA = Self.simulateHeterogeneousRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [
                (frequencyHz: 55.0, gainDB: 10.6, q: 4.5),
                (frequencyHz: 118.0, gainDB: 7.8, q: 4.0),
            ],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0x2222
        )
        let captureRightA = Self.simulateHeterogeneousRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [
                (frequencyHz: 55.0, gainDB: 10.8, q: 4.5),
                (frequencyHz: 118.0, gainDB: 8.2, q: 4.0),
            ],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0x3333
        )

        // 3. Real Deconvolver + SignalQualityGate via DefaultCalibrationAcousticAnalyzer
        let measCenterA = analyzer.analyzeSweepCapture(captureCenterA, position: .center)
        let measLeftA = analyzer.analyzeSweepCapture(captureLeftA, position: .left)
        let measRightA = analyzer.analyzeSweepCapture(captureRightA, position: .right)

        #expect(measCenterA.snrDB >= A3Constants.minSNR20To300HzDB)
        #expect(measCenterA.coherence20To300Hz >= A3Constants.minCoherence20To300Hz)

        // Verify real deconvolution accurately recovered both 55 Hz (+11 dB) and 118 Hz (+8 dB) resonances
        let mag55A = measCenterA.curve.magnitudeDB(at: 55.0) ?? 0.0
        let mag118A = measCenterA.curve.magnitudeDB(at: 118.0) ?? 0.0
        let mag1kA = measCenterA.curve.magnitudeDB(at: 1_000.0) ?? 0.0
        #expect(mag55A - mag1kA >= 8.0, Comment(rawValue: "Expected 55 Hz resonance >= +8 dB above 1 kHz, got \(mag55A - mag1kA) dB"))
        #expect(mag118A - mag1kA >= 5.5, Comment(rawValue: "Expected 118 Hz resonance >= +5.5 dB above 1 kHz, got \(mag118A - mag1kA) dB"))

        // 4. Spatial average + real PEQSolver
        let avgCurve = analyzer.computePowerAverageCurve(from: [measCenterA, measLeftA, measRightA])
        let targetCurve = analyzer.computeTargetCurve(from: avgCurve)
        let solvedPresets = analyzer.solveInitialPresets(averagedCurve: avgCurve, targetCurve: targetCurve)
        let initialStandard = try #require(solvedPresets[.standard])
        #expect(!initialStandard.sections.isEmpty)

        // 5. Real CRealtimeDSP + ClosedLoopRefiner physical B-state verification & refinement
        let lastBStateBox = CurveBox()
        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: measCenterA.curve,
            H_A_avg: avgCurve,
            targetCurve: targetCurve,
            initialPreset: initialStandard,
            intensity: .standard,
            sampleRate: playbackSR,
            maxRounds: 2
        ) { verificationPreset in
            #expect(abs(verificationPreset.makeupGainDB) < 1e-6)
            #expect(dsp.applyPreset(verificationPreset, sampleRate: playbackSR))

            let filteredSweep192k = Self.processThroughCRealtimeDSP(
                signal: sweep192k,
                dsp: dsp,
                calibratedB: true,
                loudnessAlign: false
            )
            let captureCenterB = Self.simulateHeterogeneousRoomCapture(
                playbackSignal192k: filteredSweep192k,
                roomModes: roomModes,
                playbackSampleRate: playbackSR,
                micSampleRate: micSR,
                noiseSeed: 0x4444
            )
            let measB = analyzer.analyzeSweepCapture(captureCenterB, position: .center)
            lastBStateBox.curve = measB.curve
            return measB.curve
        }

        let finalBCurve = try #require(lastBStateBox.curve)

        // HARD ASSERTION 1: Primary peak cut >= 5.0 dB
        #expect(outcome.report.verified, "Closed-loop verification must pass")
        #expect(!outcome.report.flatRoomBypass, "Resonant room must not trigger flat-room bypass")
        #expect(
            outcome.report.effectivePeakReductionDB <= -5.0,
            Comment(rawValue: "Primary peak reduction must be >= 5.0 dB (effectivePeakReductionDB <= -5.0), got \(outcome.report.effectivePeakReductionDB) dB")
        )
        let direct55CutDB = (measCenterA.curve.magnitudeDB(at: 55.0) ?? 0.0) - (finalBCurve.magnitudeDB(at: 55.0) ?? 0.0)
        #expect(
            direct55CutDB >= 5.0,
            Comment(rawValue: "Direct 55 Hz peak attenuation must be >= 5.0 dB, got \(direct55CutDB) dB")
        )

        // HARD ASSERTION 2: 400 Hz - 4 kHz mid-high band deviation <= 0.3 dB
        let midHighGrid = Deconvolver.canonicalFrequencyGrid(count: 48, minHz: 400.0, maxHz: 4_000.0)
        var maxMidHighDeviationDB = 0.0
        for freq in midHighGrid {
            let aVal = measCenterA.curve.magnitudeDB(at: freq) ?? 0.0
            let bVal = finalBCurve.magnitudeDB(at: freq) ?? 0.0
            maxMidHighDeviationDB = max(maxMidHighDeviationDB, abs(bVal - aVal))
        }
        #expect(
            maxMidHighDeviationDB <= 0.3,
            Comment(rawValue: "400 Hz - 4 kHz mid-high deviation must be <= 0.3 dB, got \(maxMidHighDeviationDB) dB")
        )

        // HARD ASSERTION 3: Broadband loudness alignment error <= 0.5 dB through real CRealtimeDSP
        #expect(dsp.applyPreset(outcome.finalPreset, sampleRate: playbackSR))
        let pink192k = SweepGenerator.generatePinkNoiseCheck(
            durationSeconds: 1.5,
            sampleRate: playbackSR,
            targetRMSDBFS: -18.0
        )
        let pinkOutA = Self.processThroughCRealtimeDSP(
            signal: pink192k,
            dsp: dsp,
            calibratedB: false,
            loudnessAlign: true
        )
        let pinkOutB = Self.processThroughCRealtimeDSP(
            signal: pink192k,
            dsp: dsp,
            calibratedB: true,
            loudnessAlign: true
        )
        // Measure steady-state RMS after initial filter settle
        let steadyStart = 16_384
        let rmsA = SignalQualityGate.rmsDBFS(Array(pinkOutA[steadyStart...]))
        let rmsB = SignalQualityGate.rmsDBFS(Array(pinkOutB[steadyStart...]))
        let loudnessErrorDB = abs(rmsB - rmsA)
        #expect(
            loudnessErrorDB <= 0.5,
            Comment(rawValue: "Broadband loudness alignment error must be <= 0.5 dB, got \(loudnessErrorDB) dB (A=\(rmsA), B=\(rmsB))")
        )
    }

    @Test("Flat room (0 dB resonance + noise floor) 192 kHz -> 48 kHz does not falsely cut and passes verification")
    func flatRoom192kTo48kNoFalseCutAndPasses() async throws {
        let playbackSR = 192_000.0
        let micSR = 48_000.0
        let sweep192k = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: playbackSR)
        ).fullSignal

        let analyzer = DefaultCalibrationAcousticAnalyzer()
        let dsp = try RealtimeDSPEngine(sampleRate: playbackSR)

        let captureCenterA = Self.simulateHeterogeneousRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0x5555
        )
        let captureLeftA = Self.simulateHeterogeneousRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0x6666
        )
        let captureRightA = Self.simulateHeterogeneousRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0x7777
        )

        let measCenterA = analyzer.analyzeSweepCapture(captureCenterA, position: .center)
        let measLeftA = analyzer.analyzeSweepCapture(captureLeftA, position: .left)
        let measRightA = analyzer.analyzeSweepCapture(captureRightA, position: .right)

        let avgCurve = analyzer.computePowerAverageCurve(from: [measCenterA, measLeftA, measRightA])
        let targetCurve = analyzer.computeTargetCurve(from: avgCurve)
        let solvedPresets = analyzer.solveInitialPresets(averagedCurve: avgCurve, targetCurve: targetCurve)
        let initialStandard = try #require(solvedPresets[.standard])

        let lastBStateBox = CurveBox()
        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: measCenterA.curve,
            H_A_avg: avgCurve,
            targetCurve: targetCurve,
            initialPreset: initialStandard,
            intensity: .standard,
            sampleRate: playbackSR,
            maxRounds: 2
        ) { verificationPreset in
            #expect(dsp.applyPreset(verificationPreset, sampleRate: playbackSR))
            let filteredSweep192k = Self.processThroughCRealtimeDSP(
                signal: sweep192k,
                dsp: dsp,
                calibratedB: true,
                loudnessAlign: false
            )
            let captureB = Self.simulateHeterogeneousRoomCapture(
                playbackSignal192k: filteredSweep192k,
                roomModes: [],
                playbackSampleRate: playbackSR,
                micSampleRate: micSR,
                noiseSeed: 0x8888
            )
            let measB = analyzer.analyzeSweepCapture(captureB, position: .center)
            lastBStateBox.curve = measB.curve
            return measB.curve
        }

        let finalBCurve = try #require(lastBStateBox.curve)

        // HARD ASSERTION 4: Flat room must bypass without false cutting and pass verification
        #expect(outcome.report.verified, "Flat room closed-loop verification must pass")
        #expect(outcome.report.flatRoomBypass, "Flat room must trigger flat-room bypass without false cuts")
        #expect(
            abs(outcome.report.effectivePeakReductionDB) < 2.0,
            Comment(rawValue: "Flat room must not incur >= 2.0 dB cut, got \(outcome.report.effectivePeakReductionDB) dB")
        )

        let midHighGrid = Deconvolver.canonicalFrequencyGrid(count: 48, minHz: 400.0, maxHz: 4_000.0)
        var maxMidHighDeviationDB = 0.0
        for freq in midHighGrid {
            let aVal = measCenterA.curve.magnitudeDB(at: freq) ?? 0.0
            let bVal = finalBCurve.magnitudeDB(at: freq) ?? 0.0
            maxMidHighDeviationDB = max(maxMidHighDeviationDB, abs(bVal - aVal))
        }
        #expect(
            maxMidHighDeviationDB <= 0.3,
            Comment(rawValue: "Flat room 400 Hz - 4 kHz deviation must be <= 0.3 dB, got \(maxMidHighDeviationDB) dB")
        )
    }
}
