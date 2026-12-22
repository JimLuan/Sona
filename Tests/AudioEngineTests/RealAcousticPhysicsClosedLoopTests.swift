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

        init(highPassCutoffHz: Double, q: Double, sampleRate: Double) {
            let omega = 2.0 * Double.pi * highPassCutoffHz / sampleRate
            let sinW = sin(omega)
            let cosW = cos(omega)
            let alpha = sinW / (2.0 * q)
            let a0 = 1.0 + alpha
            self.b0 = ((1.0 + cosW) * 0.5) / a0
            self.b1 = (-(1.0 + cosW)) / a0
            self.b2 = ((1.0 + cosW) * 0.5) / a0
            self.a1 = (-2.0 * cosW) / a0
            self.a2 = (1.0 - alpha) / a0
        }

        init(allPassCenterHz: Double, q: Double, sampleRate: Double) {
            let omega = 2.0 * Double.pi * allPassCenterHz / sampleRate
            let sinW = sin(omega)
            let cosW = cos(omega)
            let alpha = sinW / (2.0 * q)
            let a0 = 1.0 + alpha
            self.b0 = (1.0 - alpha) / a0
            self.b1 = (-2.0 * cosW) / a0
            self.b2 = (1.0 + alpha) / a0
            self.a1 = (-2.0 * cosW) / a0
            self.a2 = (1.0 - alpha) / a0
        }

        init(lowShelfFrequencyHz: Double, gainDB: Double, q: Double, sampleRate: Double) {
            let a = pow(10.0, gainDB / 40.0)
            let omega = 2.0 * Double.pi * lowShelfFrequencyHz / sampleRate
            let sinW = sin(omega)
            let cosW = cos(omega)
            let alpha = sinW / (2.0 * q)
            let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
            let a0 = (a + 1.0) + (a - 1.0) * cosW + twoSqrtAAlpha
            self.b0 = (a * ((a + 1.0) - (a - 1.0) * cosW + twoSqrtAAlpha)) / a0
            self.b1 = (2.0 * a * ((a - 1.0) - (a + 1.0) * cosW)) / a0
            self.b2 = (a * ((a + 1.0) - (a - 1.0) * cosW - twoSqrtAAlpha)) / a0
            self.a1 = (-2.0 * ((a - 1.0) + (a + 1.0) * cosW)) / a0
            self.a2 = ((a + 1.0) + (a - 1.0) * cosW - twoSqrtAAlpha) / a0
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

    private final class DeconvBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _result: DeconvolutionResult?
        var result: DeconvolutionResult? {
            get { lock.withLock { _result } }
            set { lock.withLock { _result = newValue } }
        }
    }

    private struct LowBandTransientMetrics {
        let tailRatioDB: Double
        let edcDecay20dBMs: Double
        let preRingingRatioDB: Double
    }

    /// Simulates a realistic compact desktop soundbar in a small room:
    /// (1) 75 Hz 4th-order Butterworth HPF physical roll-off (F3)
    /// (2) Desktop reflection non-minimum-phase SBIR cancellation dip (~380 Hz -8 dB)
    /// (3) Strong multi-mode minimum-phase standing waves (e.g., 105 Hz +14 dB, 142 Hz +18 dB)
    /// (4) 192 kHz -> 48 kHz anti-aliased decimation + realistic room noise floor
    private static func simulateDesktopSoundbarRoomCapture(
        playbackSignal192k: [Float],
        roomModes: [(frequencyHz: Double, gainDB: Double, q: Double)],
        boundaryShelf: (frequencyHz: Double, gainDB: Double, q: Double)? = nil,
        sbirDipHz: Double = 380.0,
        sbirDipDB: Double = -8.0,
        speakerF3Hz: Double = 75.0,
        playbackSampleRate: Double = 192_000.0,
        micSampleRate: Double = 48_000.0,
        acousticGain: Double = 0.10,
        noiseFloorRMS: Float = 0.0003,
        noiseSeed: UInt64 = 0xD357_0B01
    ) -> CapturedAudioBuffer {
        // 4th-order Butterworth HPF at speakerF3Hz (75 Hz compact soundbar physical roll-off)
        var hpf1 = BiquadFilter(highPassCutoffHz: speakerF3Hz, q: 0.5412, sampleRate: playbackSampleRate)
        var hpf2 = BiquadFilter(highPassCutoffHz: speakerF3Hz, q: 1.3066, sampleRate: playbackSampleRate)

        // Non-minimum-phase desktop SBIR cancellation dip (2nd-order all-pass + peaking notch at 380 Hz)
        var sbirAllPass = BiquadFilter(allPassCenterHz: sbirDipHz, q: 2.5, sampleRate: playbackSampleRate)
        var sbirDip = BiquadFilter(
            coeffs: RealtimeDSPEngine.computePeakingBiquad(
                frequencyHz: sbirDipHz,
                gainDB: sbirDipDB,
                q: 3.2,
                sampleRate: playbackSampleRate
            )
        )

        // Optional quarter/eighth-space broadband wall/desk boundary loading low-shelf
        var boundaryFilter: BiquadFilter? = boundaryShelf.map { shelf in
            BiquadFilter(
                lowShelfFrequencyHz: shelf.frequencyHz,
                gainDB: shelf.gainDB,
                q: shelf.q,
                sampleRate: playbackSampleRate
            )
        }

        // Minimum-phase room standing wave modes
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

        // 4th-order Butterworth anti-aliasing LPF at 19 kHz before 4:1 decimation
        var aa1 = BiquadFilter(lowPassCutoffHz: 19_000.0, q: 0.5412, sampleRate: playbackSampleRate)
        var aa2 = BiquadFilter(lowPassCutoffHz: 19_000.0, q: 1.3066, sampleRate: playbackSampleRate)

        let decimation = Int((playbackSampleRate / micSampleRate).rounded())
        var captured: [Float] = []
        captured.reserveCapacity(playbackSignal192k.count / decimation + 1)

        var noise = DeterministicNoise(seed: noiseSeed)

        for idx in 0..<playbackSignal192k.count {
            var s = Double(playbackSignal192k[idx]) * acousticGain
            s = hpf1.process(s)
            s = hpf2.process(s)
            if boundaryFilter != nil {
                s = boundaryFilter!.process(s)
            }
            s = sbirAllPass.process(s)
            s = sbirDip.process(s)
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

    /// Extracts causal 20-300 Hz band-limited impulse response and computes:
    /// 1. Low-frequency tail energy ratio (+20 ms..+180 ms vs 0..+20 ms direct peak, dB)
    /// 2. Schroeder backward-integrated EDC T20 decay time (ms to reach -20 dB)
    /// 3. Pre-ringing energy ratio (-25 ms..-2 ms vs direct peak, dB)
    private static func computeLowBandTransientMetrics(
        impulseResponse: [Float],
        peakIndex: Int,
        sampleRate: Double
    ) -> LowBandTransientMetrics {
        // Causal minimum-phase 4th-order Butterworth bandpass (20-300 Hz)
        var hpf1 = BiquadFilter(highPassCutoffHz: 20.0, q: 0.5412, sampleRate: sampleRate)
        var hpf2 = BiquadFilter(highPassCutoffHz: 20.0, q: 1.3066, sampleRate: sampleRate)
        var lpf1 = BiquadFilter(lowPassCutoffHz: 300.0, q: 0.5412, sampleRate: sampleRate)
        var lpf2 = BiquadFilter(lowPassCutoffHz: 300.0, q: 1.3066, sampleRate: sampleRate)

        var bandIR = [Double](repeating: 0.0, count: impulseResponse.count)
        for i in 0..<impulseResponse.count {
            var x = Double(impulseResponse[i])
            x = hpf1.process(x)
            x = hpf2.process(x)
            x = lpf1.process(x)
            x = lpf2.process(x)
            bandIR[i] = x
        }

        // Anchor to causal broadband impulse arrival (peakIndex) so pre-ringing strictly measures acausal energy before t = 0
        let p0 = min(max(0, peakIndex), max(0, bandIR.count - 1))
        let ms = sampleRate / 1_000.0
        let directStart = p0
        let directEnd = min(bandIR.count, p0 + Int((20.0 * ms).rounded()))
        let tailStart = directEnd
        let tailEnd = min(bandIR.count, p0 + Int((180.0 * ms).rounded()))
        let preStart = max(0, p0 - Int((25.0 * ms).rounded()))
        let preEnd = max(0, p0 - Int((1.0 * ms).rounded()))

        var directEnergy = 0.0
        if directStart < directEnd {
            for i in directStart..<directEnd { directEnergy += bandIR[i] * bandIR[i] }
        }
        var tailEnergy = 0.0
        if tailStart < tailEnd {
            for i in tailStart..<tailEnd { tailEnergy += bandIR[i] * bandIR[i] }
        }
        var preEnergy = 0.0
        if preStart < preEnd {
            for i in preStart..<preEnd { preEnergy += bandIR[i] * bandIR[i] }
        }

        let tailRatioDB = 10.0 * log10(max(tailEnergy, 1e-24) / max(directEnergy, 1e-24))
        let preRingingRatioDB = 10.0 * log10(max(preEnergy, 1e-24) / max(directEnergy, 1e-24))

        // Schroeder backward-integrated Energy Decay Curve (EDC) from p0 to p0 + 250 ms
        let edcEnd = min(bandIR.count - 1, p0 + Int((250.0 * ms).rounded()))
        let edcCount = max(1, edcEnd - p0 + 1)
        var edc = [Double](repeating: 0.0, count: edcCount)
        var running = 0.0
        for offset in stride(from: edcCount - 1, through: 0, by: -1) {
            let v = bandIR[p0 + offset]
            running += v * v
            edc[offset] = running
        }
        let edc0 = max(edc[0], 1e-24)
        var decay20Ms = Double(edcCount - 1) / ms
        for offset in 1..<edcCount {
            let curDB = 10.0 * log10(max(edc[offset] / edc0, 1e-24))
            if curDB <= -20.0 {
                let prevDB = 10.0 * log10(max(edc[offset - 1] / edc0, 1e-24))
                let denom = prevDB - curDB
                let frac = denom > 1e-9 ? max(0.0, min(1.0, (prevDB - (-20.0)) / denom)) : 0.0
                decay20Ms = (Double(offset - 1) + frac) / ms
                break
            }
        }

        return LowBandTransientMetrics(
            tailRatioDB: tailRatioDB,
            edcDecay20dBMs: decay20Ms,
            preRingingRatioDB: preRingingRatioDB
        )
    }

    @Test("Real desktop soundbar (75 Hz 4th-order F3 + 380 Hz SBIR + 105/142 Hz strong modes + 1-10 kHz handheld comb) passes frequency, decoupling, and time-domain transient/EDC hard gates")
    func desktopSoundbar75HzRolloffAndTransientDecayClosedLoop() async throws {
        let playbackSR = 192_000.0
        let micSR = 48_000.0
        let centerModes: [(frequencyHz: Double, gainDB: Double, q: Double)] = [
            (frequencyHz: 105.0, gainDB: 14.0, q: 4.5),
            (frequencyHz: 142.0, gainDB: 18.0, q: 5.0),
        ]

        let sweep192k = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: playbackSR)
        ).fullSignal
        let stimulus48k = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: micSR)
        )

        let analyzer = DefaultCalibrationAcousticAnalyzer()
        let dsp = try RealtimeDSPEngine(sampleRate: playbackSR)

        // 3-point A-state physical capture (192 kHz -> 48 kHz)
        let captureCenterA = Self.simulateDesktopSoundbarRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: centerModes,
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0xA101
        )
        let captureLeftA = Self.simulateDesktopSoundbarRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [
                (frequencyHz: 105.0, gainDB: 13.6, q: 4.5),
                (frequencyHz: 142.0, gainDB: 17.6, q: 5.0),
            ],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0xA202
        )
        let captureRightA = Self.simulateDesktopSoundbarRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [
                (frequencyHz: 105.0, gainDB: 14.3, q: 4.5),
                (frequencyHz: 142.0, gainDB: 18.2, q: 5.0),
            ],
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            noiseSeed: 0xA303
        )

        // Real deconvolution for A-state (preserve raw impulseResponse for time-domain EDC gate)
        let deconvCenterA = Deconvolver.deconvolve(
            recording: captureCenterA.samples,
            recordingSampleRate: micSR,
            stimulus: stimulus48k
        )
        let measCenterA = analyzer.analyzeSweepCapture(captureCenterA, position: .center)
        let measLeftA = analyzer.analyzeSweepCapture(captureLeftA, position: .left)
        let measRightA = analyzer.analyzeSweepCapture(captureRightA, position: .right)

        let avgCurve = analyzer.computePowerAverageCurve(from: [measCenterA, measLeftA, measRightA])
        let lfCutoffHz = PEQSolver.detectLowFrequencyCutoffHz(from: avgCurve)
        #expect(
            lfCutoffHz >= 60.0 && lfCutoffHz <= 90.0,
            Comment(rawValue: "Desktop soundbar 75 Hz F3 must be detected in 60-90 Hz, got \(lfCutoffHz) Hz")
        )

        let targetCurve = analyzer.computeTargetCurve(from: avgCurve)
        let solvedPresets = analyzer.solveInitialPresets(averagedCurve: avgCurve, targetCurve: targetCurve)
        let initialStandard = try #require(solvedPresets[.standard])
        #expect(!initialStandard.sections.isEmpty)

        // Closed-loop B-state verification through real CRealtimeDSP + injected +-8 dB 1-10 kHz handheld mic comb filtering
        let lastDeconvBBox = DeconvBox()
        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: measCenterA.curve,
            H_A_avg: avgCurve,
            targetCurve: targetCurve,
            initialPreset: initialStandard,
            intensity: .standard,
            sampleRate: playbackSR,
            maxRounds: 2
        ) { verificationPreset in
            #expect(verificationPreset.makeupGainDB == 0.0)
            #expect(dsp.applyPreset(verificationPreset, sampleRate: playbackSR))

            let filteredSweep192k = Self.processThroughCRealtimeDSP(
                signal: sweep192k,
                dsp: dsp,
                calibratedB: true,
                loudnessAlign: false
            )
            let captureCenterB = Self.simulateDesktopSoundbarRoomCapture(
                playbackSignal192k: filteredSweep192k,
                roomModes: centerModes,
                playbackSampleRate: playbackSR,
                micSampleRate: micSR,
                noiseSeed: 0xB404
            )
            let deconvB = Deconvolver.deconvolve(
                recording: captureCenterB.samples,
                recordingSampleRate: micSR,
                stimulus: stimulus48k
            )
            lastDeconvBBox.result = deconvB

            // Inject realistic +-8 dB 1-10 kHz handheld phone displacement comb-filtering artifact
            let perturbedMags = zip(deconvB.curve.frequenciesHz, deconvB.curve.magnitudesDB).map { f, db -> Double in
                guard f >= 1_000.0 && f <= 10_000.0 else { return db }
                let combRipple = 8.0 * sin(2.0 * Double.pi * f / 1_200.0)
                return db + combRipple
            }
            return FrequencyResponseCurve(
                frequenciesHz: deconvB.curve.frequenciesHz,
                magnitudesDB: perturbedMags,
                sampleRate: deconvB.curve.sampleRate
            )
        }

        let deconvCenterB = try #require(lastDeconvBBox.result)

        // FREQUENCY-DOMAIN & DECOUPLING HARD GATES
        #expect(outcome.report.verified, "Desktop soundbar closed-loop verification must pass")
        #expect(!outcome.report.flatRoomBypass, "Resonant room must not trigger flat-room bypass")

        // 1. Strong modes (105 Hz +14 dB, 142 Hz +18 dB) effectively reduced
        #expect(
            outcome.report.peakExcessAfterDB < outcome.report.peakExcessBeforeDB - 5.0,
            Comment(rawValue: "Peak excess must drop > 5 dB (before=\(outcome.report.peakExcessBeforeDB), after=\(outcome.report.peakExcessAfterDB))")
        )

        // 2. No over-cutting below Harman target curve (max over-cut <= 1.5 dB across active [lfCutoffHz, 300 Hz])
        let activeLowGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: max(25.0, lfCutoffHz), maxHz: 300.0)
        var maxOverCutDB = 0.0
        for f in activeLowGrid {
            let aDB = avgCurve.magnitudeDB(at: f) ?? 0.0
            let bDB = outcome.report.H_B_est.magnitudeDB(at: f) ?? 0.0
            let tDB = targetCurve.magnitudeDB(at: f) ?? 0.0
            let preExistingDip = max(0.0, tDB - aDB)
            let afterDip = max(0.0, tDB - bDB)
            let overCut = max(0.0, afterDip - preExistingDip)
            maxOverCutDB = max(maxOverCutDB, overCut)
        }
        #expect(
            maxOverCutDB <= 1.5,
            Comment(rawValue: "Standard preset must not over-cut below Harman target by > 1.5 dB, got \(maxOverCutDB) dB")
        )

        // 3. 450 Hz+ strictly decoupled: midHighDeltaDB <= 0.5 dB even with +-8 dB handheld comb filtering in 1-10 kHz
        #expect(
            outcome.report.midHighDeltaDB <= 0.5,
            Comment(rawValue: "Decoupled 400 Hz - 4 kHz midHighDeltaDB must be <= 0.5 dB despite +-8 dB comb ripple, got \(outcome.report.midHighDeltaDB) dB")
        )

        // 4. Effective low-frequency stdDev significantly improved
        #expect(
            outcome.report.stdDevAfterDB < outcome.report.stdDevBeforeDB * 0.75,
            Comment(rawValue: "Effective low-band stdDev must improve significantly (before=\(outcome.report.stdDevBeforeDB), after=\(outcome.report.stdDevAfterDB))")
        )

        // TIME-DOMAIN TRANSIENT & SCHROEDER EDC HARD GATES
        let transientBefore = Self.computeLowBandTransientMetrics(
            impulseResponse: deconvCenterA.impulseResponse,
            peakIndex: deconvCenterA.peakIndex,
            sampleRate: micSR
        )
        let transientAfter = Self.computeLowBandTransientMetrics(
            impulseResponse: deconvCenterB.impulseResponse,
            peakIndex: deconvCenterB.peakIndex,
            sampleRate: micSR
        )

        print(
            String(
                format: "[DesktopSoundbarPhysics] lfCutoff=%.1fHz stdDev=%.2f->%.2fdB peakExcess=%.2f->%.2fdB maxOverCut=%.2fdB midHighDelta=%.3fdB | tailRatio=%.2f->%.2fdB EDC_T20=%.1f->%.1fms preRing=%.2f->%.2fdB",
                lfCutoffHz,
                outcome.report.stdDevBeforeDB,
                outcome.report.stdDevAfterDB,
                outcome.report.peakExcessBeforeDB,
                outcome.report.peakExcessAfterDB,
                maxOverCutDB,
                outcome.report.midHighDeltaDB,
                transientBefore.tailRatioDB,
                transientAfter.tailRatioDB,
                transientBefore.edcDecay20dBMs,
                transientAfter.edcDecay20dBMs,
                transientBefore.preRingingRatioDB,
                transientAfter.preRingingRatioDB
            )
        )

        // 5. Low-frequency tail energy ratio (+20 ms..+180 ms vs 0..+20 ms) drops by >= 2.0 dB
        #expect(
            transientAfter.tailRatioDB <= transientBefore.tailRatioDB - 2.0,
            Comment(rawValue: "Low-frequency tail energy ratio must drop >= 2.0 dB (before=\(transientBefore.tailRatioDB) dB, after=\(transientAfter.tailRatioDB) dB)")
        )

        // 6. Schroeder backward-integrated EDC T20 decay time strictly shortens after calibration
        #expect(
            transientAfter.edcDecay20dBMs < transientBefore.edcDecay20dBMs,
            Comment(rawValue: "Schroeder EDC T20 must shorten after calibration (before=\(transientBefore.edcDecay20dBMs) ms, after=\(transientAfter.edcDecay20dBMs) ms)")
        )

        // 7. Minimum-phase EQ introduces no abnormal acausal pre-ringing (strictly <= -25 dB below direct peak)
        #expect(
            transientAfter.preRingingRatioDB <= -25.0,
            Comment(rawValue: "Pre-ringing must remain strictly controlled <= -25 dB (before=\(transientBefore.preRingingRatioDB) dB, after=\(transientAfter.preRingingRatioDB) dB)")
        )
    }

    @Test("Wall/desk strong boundary-loaded soundbar (+12 dB <180 Hz shelf + 105/145 Hz modes ~+25 dB peak + 1-10 kHz comb) converges to Harman target via two-stage Low-Shelf + PEQ")
    func wallDeskBoundaryLoadedSoundbarClosedLoop() async throws {
        let playbackSR = 192_000.0
        let micSR = 48_000.0
        let boundaryShelf = (frequencyHz: 180.0, gainDB: 12.0, q: PEQSolver.lowShelfDefaultQ)
        let centerModes: [(frequencyHz: Double, gainDB: Double, q: Double)] = [
            (frequencyHz: 105.0, gainDB: 13.0, q: 4.5),
            (frequencyHz: 145.0, gainDB: 14.0, q: 5.0),
        ]

        let sweep192k = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: playbackSR)
        ).fullSignal
        let stimulus48k = SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: micSR)
        )

        let analyzer = DefaultCalibrationAcousticAnalyzer()
        let dsp = try RealtimeDSPEngine(sampleRate: playbackSR)

        // 3-point A-state physical capture (192 kHz -> 48 kHz) with quarter/eighth-space boundary loading
        let captureCenterA = Self.simulateDesktopSoundbarRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: centerModes,
            boundaryShelf: boundaryShelf,
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            acousticGain: 0.04,
            noiseFloorRMS: 0.00004,
            noiseSeed: 0xC101
        )
        let captureLeftA = Self.simulateDesktopSoundbarRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [
                (frequencyHz: 105.0, gainDB: 12.6, q: 4.5),
                (frequencyHz: 145.0, gainDB: 13.6, q: 5.0),
            ],
            boundaryShelf: boundaryShelf,
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            acousticGain: 0.04,
            noiseFloorRMS: 0.00004,
            noiseSeed: 0xC202
        )
        let captureRightA = Self.simulateDesktopSoundbarRoomCapture(
            playbackSignal192k: sweep192k,
            roomModes: [
                (frequencyHz: 105.0, gainDB: 13.3, q: 4.5),
                (frequencyHz: 145.0, gainDB: 14.2, q: 5.0),
            ],
            boundaryShelf: boundaryShelf,
            playbackSampleRate: playbackSR,
            micSampleRate: micSR,
            acousticGain: 0.04,
            noiseFloorRMS: 0.00004,
            noiseSeed: 0xC303
        )

        let deconvCenterA = Deconvolver.deconvolve(
            recording: captureCenterA.samples,
            recordingSampleRate: micSR,
            stimulus: stimulus48k
        )
        let measCenterA = analyzer.analyzeSweepCapture(captureCenterA, position: .center)
        let measLeftA = analyzer.analyzeSweepCapture(captureLeftA, position: .left)
        let measRightA = analyzer.analyzeSweepCapture(captureRightA, position: .right)

        let avgCurve = analyzer.computePowerAverageCurve(from: [measCenterA, measLeftA, measRightA])
        let lfCutoffHz = PEQSolver.detectLowFrequencyCutoffHz(from: avgCurve)
        let targetCurve = analyzer.computeTargetCurve(from: avgCurve)
        let solvedPresets = analyzer.solveInitialPresets(averagedCurve: avgCurve, targetCurve: targetCurve)
        let initialStandard = try #require(solvedPresets[.standard])

        // 1. Auto-triggers 1 .lowShelf + >= 1 .peaking section
        let initialShelves = initialStandard.sections.filter { $0.type == .lowShelf }
        let initialPeakings = initialStandard.sections.filter { $0.type == .peaking }
        #expect(initialShelves.count == 1, "Boundary-loaded room must trigger exactly 1 .lowShelf, got \(initialShelves.count)")
        #expect(!initialPeakings.isEmpty, "Boundary-loaded room must also engage narrowband .peaking filters")

        // Closed-loop B-state verification through real CRealtimeDSP + +-8 dB 1-10 kHz handheld mic comb filtering
        let lastDeconvBBox = DeconvBox()
        let outcome = try await ClosedLoopRefiner.verifyAndRefine(
            H_A_center: measCenterA.curve,
            H_A_avg: avgCurve,
            targetCurve: targetCurve,
            initialPreset: initialStandard,
            intensity: .standard,
            sampleRate: playbackSR,
            maxRounds: 2
        ) { verificationPreset in
            #expect(verificationPreset.makeupGainDB == 0.0)
            #expect(dsp.applyPreset(verificationPreset, sampleRate: playbackSR))

            let filteredSweep192k = Self.processThroughCRealtimeDSP(
                signal: sweep192k,
                dsp: dsp,
                calibratedB: true,
                loudnessAlign: false
            )
            let captureCenterB = Self.simulateDesktopSoundbarRoomCapture(
                playbackSignal192k: filteredSweep192k,
                roomModes: centerModes,
                boundaryShelf: boundaryShelf,
                playbackSampleRate: playbackSR,
                micSampleRate: micSR,
                acousticGain: 0.04,
                noiseFloorRMS: 0.00004,
                noiseSeed: 0xD404
            )
            let deconvB = Deconvolver.deconvolve(
                recording: captureCenterB.samples,
                recordingSampleRate: micSR,
                stimulus: stimulus48k
            )
            lastDeconvBBox.result = deconvB

            let perturbedMags = zip(deconvB.curve.frequenciesHz, deconvB.curve.magnitudesDB).map { f, db -> Double in
                guard f >= 1_000.0 && f <= 10_000.0 else { return db }
                let combRipple = 8.0 * sin(2.0 * Double.pi * f / 1_200.0)
                return db + combRipple
            }
            return FrequencyResponseCurve(
                frequenciesHz: deconvB.curve.frequenciesHz,
                magnitudesDB: perturbedMags,
                sampleRate: deconvB.curve.sampleRate
            )
        }

        let deconvCenterB = try #require(lastDeconvBBox.result)
        let finalSections = outcome.finalPreset.sections
        #expect(finalSections.filter { $0.type == .lowShelf }.count == 1)
        #expect(!finalSections.filter { $0.type == .peaking }.isEmpty)

        // 2. Frequency-domain industry-standard convergence gates
        #expect(outcome.report.verified, "Boundary-loaded closed-loop verification must pass")
        #expect(!outcome.report.flatRoomBypass, "Boundary-loaded room must not trigger flat-room bypass")
        #expect(
            outcome.report.peakExcessAfterDB <= 4.5,
            Comment(rawValue: "peakExcessAfterDB must be <= 4.5 dB, got \(outcome.report.peakExcessAfterDB) dB (before=\(outcome.report.peakExcessBeforeDB) dB)")
        )
        #expect(
            outcome.report.stdDevAfterDB <= 2.8,
            Comment(rawValue: "stdDevAfterDB must be <= 2.8 dB, got \(outcome.report.stdDevAfterDB) dB (before=\(outcome.report.stdDevBeforeDB) dB)")
        )

        let activeLowGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: max(25.0, lfCutoffHz), maxHz: 300.0)
        var maxOverCutDB = 0.0
        for f in activeLowGrid {
            let aDB = avgCurve.magnitudeDB(at: f) ?? 0.0
            let bDB = outcome.report.H_B_est.magnitudeDB(at: f) ?? 0.0
            let tDB = targetCurve.magnitudeDB(at: f) ?? 0.0
            let preExistingDip = max(0.0, tDB - aDB)
            let afterDip = max(0.0, tDB - bDB)
            let overCut = max(0.0, afterDip - preExistingDip)
            maxOverCutDB = max(maxOverCutDB, overCut)
        }
        #expect(
            maxOverCutDB <= 1.5,
            Comment(rawValue: "maxOverCut must be <= 1.5 dB, got \(maxOverCutDB) dB")
        )
        #expect(
            outcome.report.midHighDeltaDB <= 0.5,
            Comment(rawValue: "midHighDeltaDB must be <= 0.5 dB, got \(outcome.report.midHighDeltaDB) dB")
        )
        var maxHighBandFilterShift = 0.0
        for fHigh in [400.0, 500.0, 750.0, 1_000.0, 2_000.0, 4_000.0] {
            let shift = abs(PEQSolver.combinedMagnitudeDB(of: finalSections, at: fHigh, sampleRate: playbackSR))
            maxHighBandFilterShift = max(maxHighBandFilterShift, shift)
            #expect(
                shift <= 0.5 + 1e-6,
                Comment(rawValue: "Filter shift at \(fHigh) Hz must be <= 0.5 dB, got \(shift) dB")
            )
        }

        // 3. Time-domain transient & Schroeder EDC gates
        let transientBefore = Self.computeLowBandTransientMetrics(
            impulseResponse: deconvCenterA.impulseResponse,
            peakIndex: deconvCenterA.peakIndex,
            sampleRate: micSR
        )
        let transientAfter = Self.computeLowBandTransientMetrics(
            impulseResponse: deconvCenterB.impulseResponse,
            peakIndex: deconvCenterB.peakIndex,
            sampleRate: micSR
        )

        print(
            String(
                format: "[WallDeskBoundaryPhysics] sections=%d(shelf=%d,peq=%d) lfCutoff=%.1fHz stdDev=%.2f->%.2fdB peakExcess=%.2f->%.2fdB maxOverCut=%.2fdB midHighDelta=%.3fdB highShift=%.3fdB | tailRatio=%.2f->%.2fdB EDC_T20=%.1f->%.1fms preRing=%.2f->%.2fdB",
                finalSections.count,
                finalSections.filter { $0.type == .lowShelf }.count,
                finalSections.filter { $0.type == .peaking }.count,
                lfCutoffHz,
                outcome.report.stdDevBeforeDB,
                outcome.report.stdDevAfterDB,
                outcome.report.peakExcessBeforeDB,
                outcome.report.peakExcessAfterDB,
                maxOverCutDB,
                outcome.report.midHighDeltaDB,
                maxHighBandFilterShift,
                transientBefore.tailRatioDB,
                transientAfter.tailRatioDB,
                transientBefore.edcDecay20dBMs,
                transientAfter.edcDecay20dBMs,
                transientBefore.preRingingRatioDB,
                transientAfter.preRingingRatioDB
            )
        )

        #expect(
            transientAfter.tailRatioDB <= transientBefore.tailRatioDB - 2.0,
            Comment(rawValue: "Low-frequency tail energy ratio must drop >= 2.0 dB (before=\(transientBefore.tailRatioDB) dB, after=\(transientAfter.tailRatioDB) dB)")
        )
        #expect(
            transientAfter.edcDecay20dBMs < transientBefore.edcDecay20dBMs,
            Comment(rawValue: "Schroeder EDC T20 must shorten (before=\(transientBefore.edcDecay20dBMs) ms, after=\(transientAfter.edcDecay20dBMs) ms)")
        )
        #expect(
            transientAfter.preRingingRatioDB <= -60.0,
            Comment(rawValue: "Pre-ringing must remain <= -60 dB (before=\(transientBefore.preRingingRatioDB) dB, after=\(transientAfter.preRingingRatioDB) dB)")
        )
    }
}
