import CRealtimeDSP
import AcousticDSP
import AudioEngine
import Foundation
import Testing

@Suite("Heterogeneous 192kHz/48kHz Acoustic Pipeline & Real DSP Orchestration Tests")
struct HeterogeneousPipelineTests {
    @Test("CalibrationOrchestrator queries live 192 kHz output sample rate for pink noise and sweep generation")
    func orchestratorUsesLive192kOutputSampleRate() async throws {
        final class RecordingDSP: RealtimeDSPControlling, @unchecked Sendable {
            private let lock = NSLock()
            var rate: Double = 192_000.0
            var injectedLengths: [Int] = []

            func updateSampleRate(_ sampleRate: Double) { lock.withLock { rate = sampleRate } }
            @discardableResult func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool { true }
            func setABMode(calibratedB: Bool) {}
            func setLoudnessAlign(enabled: Bool) {}
            func startInjection(samples: [Float], channels: Int, loop: Bool) {
                lock.withLock { injectedLengths.append(samples.count) }
            }
            func stopInjection() {}
            func readTelemetry() -> TapHealthSnapshot {
                let r = lock.withLock { rate }
                return TapHealthSnapshot(
                    isRunning: true,
                    tccSilenceDetected: false,
                    totalBuffers: 10,
                    nonZeroBuffers: 10,
                    consecutiveZeroBuffers: 0,
                    inputPeak: 0.1,
                    outputPeak: 0.1,
                    publishedGeneration: 1,
                    consumedGeneration: 1,
                    sampleRate: r
                )
            }
            func resetStates() {}
        }

        final class Mic48k: AudioCaptureProvider, @unchecked Sendable {
            let sourceKind: MicSourceKind = .builtInMac
            let displayName: String = "MacBook Air Microphone"
            func prepare() async throws {}
            func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
                let amp: Float = phase == .noiseCheck ? pow(10.0, -55.0 / 20.0) : pow(10.0, -14.0 / 20.0)
                return CapturedAudioBuffer(
                    samples: [Float](repeating: amp, count: 4_800),
                    sampleRate: 48_000.0,
                    sourceKind: .builtInMac
                )
            }
            func currentInputLevelDBFS() async -> Double { -55.0 }
            func stop() async {}
        }

        let dsp = RecordingDSP()
        let orchestrator = CalibrationOrchestrator(dspController: dsp)
        let result = try await orchestrator.runEnvironmentCheck(mic: Mic48k())
        #expect(result.passed)

        // 1.0 s pink noise at 192 kHz must be ~192,000 samples (NOT 48,000!).
        #expect(dsp.injectedLengths.count == 1)
        #expect(dsp.injectedLengths[0] == Int((A3Constants.levelCheckDurationSeconds * 192_000.0).rounded()))
    }

    @Test("Real AcousticDSP full pipeline solves and verifies 192 kHz playback -> 48 kHz capture closed loop")
    func fullHeterogeneous192kTo48kClosedLoopWithRealCRealtimeDSP() async throws {
        let playbackSR = 192_000.0
        let micSR = 48_000.0
        let dsp = try RealtimeDSPEngine(sampleRate: playbackSR)
        let analyzer = DefaultCalibrationAcousticAnalyzer()

        // +10 dB standing-wave peak at 68 Hz (Q = 4.0) at 192 kHz
        let roomPeak = RealtimeDSPEngine.computePeakingBiquad(
            frequencyHz: 68.0,
            gainDB: 10.0,
            q: 4.0,
            sampleRate: playbackSR
        )

        final class LoopbackRoomMic: AudioCaptureProvider, @unchecked Sendable {
            let sourceKind: MicSourceKind = .usbMeasurement
            let displayName: String = "Synthetic 48kHz Mic"
            let dsp: RealtimeDSPEngine
            let playbackSR: Double
            let micSR: Double
            let roomPeak: A3BiquadCoeffs
            let sweep192k: [Float]

            init(dsp: RealtimeDSPEngine, playbackSR: Double, micSR: Double, roomPeak: A3BiquadCoeffs, sweep192k: [Float]) {
                self.dsp = dsp
                self.playbackSR = playbackSR
                self.micSR = micSR
                self.roomPeak = roomPeak
                self.sweep192k = sweep192k
            }

            func prepare() async throws {}
            func stop() async {}
            func currentInputLevelDBFS() async -> Double { -30.0 }

            func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
                let leadPad = Int(0.05 * playbackSR)
                let tailPad = Int(0.35 * playbackSR)
                let totalFrames = leadPad + sweep192k.count + tailPad
                var inL = [Float](repeating: 0, count: totalFrames)
                for i in 0..<sweep192k.count {
                    inL[leadPad + i] = sweep192k[i]
                }
                var outL = [Float](repeating: 0, count: totalFrames)
                var outR = [Float](repeating: 0, count: totalFrames)
                // Run through real CRealtimeDSP (using whatever A/B state and preset orchestrator set)
                dsp.processPlanar(inL: inL, inR: inL, outL: &outL, outR: &outR)

                var z1 = 0.0
                var z2 = 0.0
                var roomOut = [Float](repeating: 0, count: totalFrames)
                for i in 0..<totalFrames {
                    let x = Double(outL[i])
                    let y = roomPeak.b0 * x + z1
                    z1 = roomPeak.b1 * x - roomPeak.a1 * y + z2
                    z2 = roomPeak.b2 * x - roomPeak.a2 * y
                    roomOut[i] = Float(y)
                }

                // 4:1 box decimation from 192 kHz to 48 kHz
                let micFrames = totalFrames / 4
                var micSamples = [Float](repeating: 0, count: micFrames)
                for i in 0..<micFrames {
                    let base = i * 4
                    micSamples[i] = 0.25 * (roomOut[base] + roomOut[base + 1] + roomOut[base + 2] + roomOut[base + 3])
                }
                return CapturedAudioBuffer(samples: micSamples, sampleRate: micSR, sourceKind: .usbMeasurement)
            }
        }

        let sweep192k = analyzer.generateMeasurementSweep(sampleRate: playbackSR)
        #expect(sweep192k.count == SweepConfiguration(sampleRate: playbackSR).totalSamples)

        let mic = LoopbackRoomMic(
            dsp: dsp,
            playbackSR: playbackSR,
            micSR: micSR,
            roomPeak: roomPeak,
            sweep192k: sweep192k
        )
        let orchestrator = CalibrationOrchestrator(
            dspController: dsp,
            analyzer: analyzer,
            sampleRate: playbackSR,
            sweepCaptureDurationSeconds: 5.0
        )

        let center = try await orchestrator.capturePoint(.center, mic: mic)
        // Confirm real deconvolution recovered the 68 Hz peak (not a flat dummy curve!)
        let mag68 = center.curve.magnitudeDB(at: 68.0) ?? 0.0
        let mag500 = center.curve.magnitudeDB(at: 500.0) ?? 0.0
        #expect(mag68 - mag500 > 6.0)
        #expect(center.snrDB >= A3Constants.minSNR20To300HzDB)
        #expect(center.coherence20To300Hz >= A3Constants.minCoherence20To300Hz)

        let left = try await orchestrator.capturePoint(.left, mic: mic)
        let right = try await orchestrator.capturePoint(.right, mic: mic)

        let binding = OutputDeviceBinding(
            deviceUID: "fiio-ka3-192k",
            deviceName: "FiiO KA3",
            sampleRate: playbackSR
        )
        let profile = try await orchestrator.runClosedLoopCalibration(
            points: [center, left, right],
            mic: mic,
            targetDevice: binding,
            intensity: .standard
        )

        #expect(profile.verificationReport.verified)
        #expect(!profile.verificationReport.flatRoomBypass)
        #expect(profile.verificationReport.effectivePeakReductionDB <= -1.5)
        #expect(profile.verificationReport.peakExcessAfterDB < profile.verificationReport.peakExcessBeforeDB)
        #expect((profile.presets[.standard]?.sections.count ?? 0) >= 1)
    }

    @Test("CRealtimeDSP remains numerically stable at 192 kHz for 20 Hz Q=8 biquad and large injection buffers")
    func cRealtimeDSP192kHzStabilityAndInjection() throws {
        let sr = 192_000.0
        let dsp = try RealtimeDSPEngine(sampleRate: sr)
        let extremePreset = FilterPreset(
            intensity: .strong,
            sections: [
                BiquadSection(frequencyHz: 20.0, gainDB: -12.0, q: 8.0),
                BiquadSection(frequencyHz: 68.0, gainDB: -9.0, q: 4.5),
            ],
            makeupGainDB: 1.2
        )
        #expect(dsp.applyPreset(extremePreset, sampleRate: sr))
        dsp.setLoudnessAlign(enabled: false)
        dsp.setABMode(calibratedB: true)

        // Process 0.25 s at 192 kHz (48,000 frames) of 68 Hz sine and confirm finite output & attenuation.
        let frames = 48_000
        let input: [Float] = (0..<frames).map { i in
            0.5 * sin(Float(2.0 * Double.pi * 68.0 * Double(i) / sr))
        }
        var outL = [Float](repeating: 0, count: frames)
        var outR = [Float](repeating: 0, count: frames)
        dsp.processPlanar(inL: input, inR: input, outL: &outL, outR: &outR)

        #expect(outL.allSatisfy { $0.isFinite && abs($0) <= 1.0 })
        // Steady-state tail (after 30 ms = 5760 frames crossfade) must show strong cut at 68 Hz.
        let tailInRMS = SignalQualityGate.rmsDBFS(Array(input.suffix(24_000)))
        let tailOutRMS = SignalQualityGate.rmsDBFS(Array(outL.suffix(24_000)))
        #expect(tailOutRMS - tailInRMS < -7.0)

        // Verify 192 kHz injection buffer (1.0 s = 192,000 samples) completes without truncation.
        let injectBuf = [Float](repeating: 0.1, count: 192_000)
        dsp.setABMode(calibratedB: false)
        dsp.startInjection(samples: injectBuf, channels: 1, loop: false)
        let blockSize = 4096
        var blockOutL = [Float](repeating: 0, count: blockSize)
        var blockOutR = [Float](repeating: 0, count: blockSize)
        let zeros = [Float](repeating: 0, count: blockSize)
        for _ in 0..<50 {
            dsp.processPlanar(inL: zeros, inR: zeros, outL: &blockOutL, outR: &blockOutR)
        }
        let raw = dsp.readRawTelemetry()
        #expect(raw.injectCompleted == 1)
        #expect(raw.injectCursor == 192_000)
        #expect(raw.formatErrorCount == 0)
    }
}
