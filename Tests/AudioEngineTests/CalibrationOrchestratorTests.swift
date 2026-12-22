import AcousticDSP
@testable import AudioEngine
import Foundation
import os
import Testing

@Suite("CalibrationOrchestratorTests")
struct CalibrationOrchestratorTests {
    // MARK: - Test Doubles & Synthetic Room Simulator

    private final class MockDSPController: RealtimeDSPControlling, @unchecked Sendable {
        struct State {
            var sampleRate: Double = 48_000.0
            var activePreset: FilterPreset?
            var calibratedB: Bool = false
            var loudnessAlignEnabled: Bool = false
            var isInjecting: Bool = false
            var appliedPresets: [FilterPreset] = []
            var loudnessStatesDuringBSweep: [Bool] = []
            var abModesDuringBSweep: [Bool] = []
        }

        let lock = OSAllocatedUnfairLock(initialState: State())

        func updateSampleRate(_ sampleRate: Double) {
            lock.withLock { $0.sampleRate = sampleRate }
        }

        @discardableResult
        func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool {
            lock.withLock {
                $0.sampleRate = sampleRate
                $0.activePreset = preset
                $0.appliedPresets.append(preset)
            }
            return true
        }

        func setABMode(calibratedB: Bool) {
            lock.withLock { $0.calibratedB = calibratedB }
        }

        func setLoudnessAlign(enabled: Bool) {
            lock.withLock { $0.loudnessAlignEnabled = enabled }
        }

        func startInjection(samples: [Float], channels: Int, loop: Bool) {
            lock.withLock {
                $0.isInjecting = true
                if $0.calibratedB {
                    $0.loudnessStatesDuringBSweep.append($0.loudnessAlignEnabled)
                    $0.abModesDuringBSweep.append($0.calibratedB)
                }
            }
        }

        func stopInjection() {
            lock.withLock { $0.isInjecting = false }
        }

        func readTelemetry() -> TapHealthSnapshot {
            let sr = lock.withLock { $0.sampleRate }
            return TapHealthSnapshot(
                isRunning: true,
                tccSilenceDetected: false,
                totalBuffers: 100,
                nonZeroBuffers: 100,
                consecutiveZeroBuffers: 0,
                inputPeak: 0.2,
                outputPeak: 0.2,
                publishedGeneration: 1,
                consumedGeneration: 1,
                sampleRate: sr
            )
        }

        func resetStates() {}

        var snapshot: State { lock.withLock { $0 } }
    }

    private final class MockProfileStore: ProfileStoring, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<CalibrationProfile?>(initialState: nil)

        func loadProfile() throws -> CalibrationProfile? {
            lock.withLock { $0 }
        }

        func saveProfile(_ profile: CalibrationProfile) throws {
            lock.withLock { $0 = profile }
        }

        func clearAllData() throws {
            lock.withLock { $0 = nil }
        }
    }

    private final class SyntheticMicProvider: AudioCaptureProvider, @unchecked Sendable {
        let sourceKind: MicSourceKind
        let displayName: String
        private let handler: @Sendable (Double, LanMicPhase) async throws -> CapturedAudioBuffer

        init(
            sourceKind: MicSourceKind = .continuityCamera,
            displayName: String = "模拟 iPhone 麦",
            handler: @escaping @Sendable (Double, LanMicPhase) async throws -> CapturedAudioBuffer
        ) {
            self.sourceKind = sourceKind
            self.displayName = displayName
            self.handler = handler
        }

        func prepare() async throws {}

        func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
            try await handler(durationSeconds, phase)
        }

        func currentInputLevelDBFS() async -> Double { -24.0 }
        func stop() async {}
    }

    private final class SyntheticRoomAnalyzer: CalibrationAcousticAnalyzing, @unchecked Sendable {
        struct RoomMode: Sendable {
            let frequencyHz: Double
            let centerGainDB: Double
            let leftGainDB: Double
            let rightGainDB: Double
            let q: Double
        }

        private let base = DefaultCalibrationAcousticAnalyzer()
        private let dsp: MockDSPController
        private let modes: [RoomMode]
        private let filterEffectivenessScale: Double
        private let forceLowQualityFirstCount: Int
        private let captureCounter = OSAllocatedUnfairLock(initialState: 0)

        init(
            dsp: MockDSPController,
            modes: [RoomMode],
            filterEffectivenessScale: Double = 1.0,
            forceLowQualityFirstCount: Int = 0
        ) {
            self.dsp = dsp
            self.modes = modes
            self.filterEffectivenessScale = filterEffectivenessScale
            self.forceLowQualityFirstCount = forceLowQualityFirstCount
        }

        func generatePinkNoise(durationSeconds: Double, targetDBFS: Double, sampleRate: Double) -> [Float] {
            base.generatePinkNoise(durationSeconds: durationSeconds, targetDBFS: targetDBFS, sampleRate: sampleRate)
        }

        func generateMeasurementSweep(sampleRate: Double) -> [Float] {
            base.generateMeasurementSweep(sampleRate: sampleRate)
        }

        func measureNoiseFloorDBFS(_ buffer: CapturedAudioBuffer) -> Double {
            base.measureNoiseFloorDBFS(buffer)
        }

        func measurePeakDBFS(_ buffer: CapturedAudioBuffer) -> Double {
            base.measurePeakDBFS(buffer)
        }

        func analyzeSweepCapture(
            _ buffer: CapturedAudioBuffer,
            position: MeasurementPosition
        ) -> MeasurementPoint {
            let callNum = captureCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if callNum <= forceLowQualityFirstCount {
                let emptyCurve = FrequencyResponseCurve(
                    frequenciesHz: DefaultCalibrationAcousticAnalyzer.defaultGridFrequencies,
                    magnitudesDB: DefaultCalibrationAcousticAnalyzer.defaultGridFrequencies.map { _ in 0.0 }
                )
                return MeasurementPoint(
                    position: position,
                    curve: emptyCurve,
                    snrDB: 8.0,
                    psnrDB: 12.0,
                    coherence20To300Hz: 0.65
                )
            }

            let dspState = dsp.snapshot
            let freqs = DefaultCalibrationAcousticAnalyzer.defaultGridFrequencies
            let mags: [Double] = freqs.map { f in
                var db = 0.0
                for mode in modes {
                    let ratio = f / mode.frequencyHz
                    let detune = (ratio - 1.0 / ratio) * mode.q
                    let weight = 1.0 / (1.0 + detune * detune)
                    let gain: Double
                    switch position {
                    case .center: gain = mode.centerGainDB
                    case .left: gain = mode.leftGainDB
                    case .right: gain = mode.rightGainDB
                    }
                    db += gain * weight
                }
                if dspState.calibratedB, let preset = dspState.activePreset {
                    let filterDB = DefaultCalibrationAcousticAnalyzer.combinedFilterResponseDB(
                        sections: preset.sections,
                        at: f
                    )
                    db += filterDB * filterEffectivenessScale
                }
                return db
            }

            let curve = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: mags, sampleRate: buffer.sampleRate)
            return MeasurementPoint(
                position: position,
                curve: curve,
                snrDB: 32.0,
                psnrDB: 38.0,
                coherence20To300Hz: 0.97
            )
        }

        func computePowerAverageCurve(from points: [MeasurementPoint]) -> FrequencyResponseCurve {
            base.computePowerAverageCurve(from: points)
        }

        func computeTargetCurve(from averagedCurve: FrequencyResponseCurve) -> FrequencyResponseCurve {
            base.computeTargetCurve(from: averagedCurve)
        }

        func solveInitialPresets(
            averagedCurve: FrequencyResponseCurve,
            targetCurve: FrequencyResponseCurve
        ) -> [CalibrationIntensity: FilterPreset] {
            base.solveInitialPresets(averagedCurve: averagedCurve, targetCurve: targetCurve)
        }

        func evaluateAndRefineClosedLoop(
            H_A_center: FrequencyResponseCurve,
            H_A_avg: FrequencyResponseCurve,
            H_B_center: FrequencyResponseCurve,
            targetCurve: FrequencyResponseCurve,
            currentPreset: FilterPreset,
            round: Int,
            maxRounds: Int
        ) -> ClosedLoopEvaluationOutcome {
            base.evaluateAndRefineClosedLoop(
                H_A_center: H_A_center,
                H_A_avg: H_A_avg,
                H_B_center: H_B_center,
                targetCurve: targetCurve,
                currentPreset: currentPreset,
                round: round,
                maxRounds: maxRounds
            )
        }
    }

    // MARK: - Tests

    @Test("Environment check passes clean room and flags noisy, quiet, or clipping conditions")
    func environmentCheckPassesAndDetectsIssues() async throws {
        let dsp = MockDSPController()
        let orchestrator = CalibrationOrchestrator(dspController: dsp)

        let goodMic = SyntheticMicProvider { _, phase in
            let amp: Float = (phase == .noiseCheck) ? pow(10.0, -55.0 / 20.0) : pow(10.0, -12.0 / 20.0)
            return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .continuityCamera)
        }
        let passResult = try await orchestrator.runEnvironmentCheck(mic: goodMic)
        #expect(passResult.passed)
        #expect(passResult.issue == nil)
        #expect(abs(passResult.noiseFloorDBFS - (-55.0)) < 0.5)
        #expect(abs(passResult.playbackPeakDBFS - (-12.0)) < 0.5)

        let noisyMic = SyntheticMicProvider { _, _ in
            let amp: Float = pow(10.0, -30.0 / 20.0)
            return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .builtInMac)
        }
        let noisyResult = try await orchestrator.runEnvironmentCheck(mic: noisyMic)
        #expect(!noisyResult.passed)
        #expect(noisyResult.issue == .tooNoisy)

        let quietPlaybackMic = SyntheticMicProvider { _, phase in
            let amp: Float = (phase == .noiseCheck) ? pow(10.0, -60.0 / 20.0) : pow(10.0, -45.0 / 20.0)
            return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
        }
        let lowVolResult = try await orchestrator.runEnvironmentCheck(mic: quietPlaybackMic)
        #expect(!lowVolResult.passed)
        #expect(lowVolResult.issue == .volumeTooLow)

        let clipMic = SyntheticMicProvider { _, phase in
            let amp: Float = (phase == .noiseCheck) ? pow(10.0, -60.0 / 20.0) : 0.99
            return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
        }
        let clipResult = try await orchestrator.runEnvironmentCheck(mic: clipMic)
        #expect(!clipResult.passed)
        #expect(clipResult.issue == .volumeTooLoud)
    }

    @Test("Environment check uses SNR-aware volume threshold in quiet vs noisy rooms")
    func environmentCheckSNRAwareVolumeThreshold() async throws {
        let dsp = MockDSPController()
        let orchestrator = CalibrationOrchestrator(dspController: dsp)

        @Sendable func makeBuffer(rmsDBFS: Double, peakDBFS: Double) -> CapturedAudioBuffer {
            let rmsAmp = Float(pow(10.0, rmsDBFS / 20.0))
            let peakAmp = Float(pow(10.0, peakDBFS / 20.0))
            var samples = [Float](repeating: rmsAmp, count: 4800)
            samples[0] = max(rmsAmp, peakAmp)
            return CapturedAudioBuffer(samples: samples, sampleRate: 48_000, sourceKind: .usbMeasurement)
        }

        // 1. Quiet room (-67 dBFS) + modest absolute peak (-35 dBFS) with clear pink-noise RMS rise (-48 dBFS, +19 dB) => PASS
        let quietRoomClearRiseMic = SyntheticMicProvider { _, phase in
            if phase == .noiseCheck {
                let amp = Float(pow(10.0, -67.0 / 20.0))
                return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
            }
            return makeBuffer(rmsDBFS: -48.0, peakDBFS: -35.0)
        }
        let quietRoomResult = try await orchestrator.runEnvironmentCheck(mic: quietRoomClearRiseMic)
        #expect(quietRoomResult.passed)
        #expect(quietRoomResult.issue == nil)

        // 1b. Quiet room (-65 dBFS) with gentle -18 dBFS pink noise (playbackRMS = -52 dBFS, peak = -42.5 dBFS;
        // rmsRise = +13 dB >= 10 dB, delta = +22.5 dB >= 16 dB) => PASS
        let gentlePinkNoiseQuietRoomMic = SyntheticMicProvider { _, phase in
            if phase == .noiseCheck {
                let amp = Float(pow(10.0, -65.0 / 20.0))
                return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
            }
            return makeBuffer(rmsDBFS: -52.0, peakDBFS: -42.5)
        }
        let gentlePinkResult = try await orchestrator.runEnvironmentCheck(mic: gentlePinkNoiseQuietRoomMic)
        #expect(gentlePinkResult.passed)
        #expect(gentlePinkResult.issue == nil)

        // 2. Very weak absolute signal (< -48 dBFS, e.g. -49 dBFS) still blocked as .volumeTooLow even in a quiet room
        let veryWeakMic = SyntheticMicProvider { _, phase in
            if phase == .noiseCheck {
                let amp = Float(pow(10.0, -67.0 / 20.0))
                return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
            }
            return makeBuffer(rmsDBFS: -54.0, peakDBFS: -49.0)
        }
        let veryWeakResult = try await orchestrator.runEnvironmentCheck(mic: veryWeakMic)
        #expect(!veryWeakResult.passed)
        #expect(veryWeakResult.issue == .volumeTooLow)

        // 3. Noisier room (-45 dBFS) with insufficient relative rise (playbackRMS = -39 dBFS, +6 dB < 10 dB;
        // peak = -36 dBFS, +9 dB < 16 dB) => .volumeTooLow
        let insufficientRiseMic = SyntheticMicProvider { _, phase in
            if phase == .noiseCheck {
                let amp = Float(pow(10.0, -45.0 / 20.0))
                return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
            }
            return makeBuffer(rmsDBFS: -39.0, peakDBFS: -36.0)
        }
        let insufficientRiseResult = try await orchestrator.runEnvironmentCheck(mic: insufficientRiseMic)
        #expect(!insufficientRiseResult.passed)
        #expect(insufficientRiseResult.issue == .volumeTooLow)

        // 4. Peak-only spike (-35 dBFS peak, +32 dB) without sustained RMS rise (-59 dBFS RMS, +8 dB < 10 dB) => .volumeTooLow
        let lowRMSRiseMic = SyntheticMicProvider { _, phase in
            if phase == .noiseCheck {
                let amp = Float(pow(10.0, -67.0 / 20.0))
                return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
            }
            return makeBuffer(rmsDBFS: -59.0, peakDBFS: -35.0)
        }
        let lowRMSRiseResult = try await orchestrator.runEnvironmentCheck(mic: lowRMSRiseMic)
        #expect(!lowRMSRiseResult.passed)
        #expect(lowRMSRiseResult.issue == .volumeTooLow)

        // 5. Silent / no acoustic rise (noise = -41.5 dBFS, peak = -40.0 dBFS, delta = +1.5 dB < 3 dB) => .outputNotReady
        let noAcousticRiseMic = SyntheticMicProvider { _, phase in
            let amp: Float = (phase == .noiseCheck) ? pow(10.0, -41.5 / 20.0) : pow(10.0, -40.0 / 20.0)
            return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .usbMeasurement)
        }
        let noAcousticRiseResult = try await orchestrator.runEnvironmentCheck(mic: noAcousticRiseMic)
        #expect(!noAcousticRiseResult.passed)
        #expect(noAcousticRiseResult.issue == .outputNotReady)
    }

    @Test("Full A/B closed-loop calibration converges across 2 rounds in resonant synthetic room")
    func fullClosedLoopConvergenceInSyntheticResonantRoom() async throws {
        let dsp = MockDSPController()
        let store = MockProfileStore()
        let analyzer = SyntheticRoomAnalyzer(
            dsp: dsp,
            modes: [
                .init(frequencyHz: 63.0, centerGainDB: 10.5, leftGainDB: 8.5, rightGainDB: 9.0, q: 3.5),
                .init(frequencyHz: 125.0, centerGainDB: 6.5, leftGainDB: 5.5, rightGainDB: 6.0, q: 3.0),
            ],
            filterEffectivenessScale: 0.72
        )
        let orchestrator = CalibrationOrchestrator(
            dspController: dsp,
            profileStore: store,
            analyzer: analyzer,
            sweepCaptureDurationSeconds: 0.05
        )
        let mic = SyntheticMicProvider { _, _ in
            CapturedAudioBuffer(samples: [Float](repeating: 0.1, count: 2400), sampleRate: 48_000, sourceKind: .continuityCamera)
        }

        let center = try await orchestrator.capturePoint(.center, mic: mic)
        let left = try await orchestrator.capturePoint(.left, mic: mic)
        let right = try await orchestrator.capturePoint(.right, mic: mic)

        let binding = OutputDeviceBinding(deviceUID: "a3-uid-01", deviceName: "理性派 A3", sampleRate: 48_000)
        let profile = try await orchestrator.runClosedLoopCalibration(
            points: [center, left, right],
            mic: mic,
            targetDevice: binding,
            intensity: .standard
        )

        let report = profile.verificationReport
        #expect(report.verified)
        #expect(!report.flatRoomBypass)
        #expect(report.convergedRounds == 2)
        #expect(report.H_A_center != report.H_A_avg)
        #expect(report.peakExcessAfterDB < report.peakExcessBeforeDB)
        #expect(report.stdDevAfterDB < report.stdDevBeforeDB)
        #expect(report.midHighDeltaDB < 0.5)

        let activePreset = try #require(profile.activePreset)
        #expect(!activePreset.sections.isEmpty)
        for section in activePreset.sections {
            #expect(section.gainDB <= 0.0)
            #expect(section.frequencyHz >= 25.0)
            #expect(section.frequencyHz <= 300.0)
        }

        // Loudness align must be OFF during B verification sweeps and ON after convergence.
        let dspSnapshot = dsp.snapshot
        #expect(dspSnapshot.loudnessStatesDuringBSweep == [false, false])
        #expect(dspSnapshot.abModesDuringBSweep == [true, true])
        #expect(dspSnapshot.loudnessAlignEnabled)
        #expect(dspSnapshot.calibratedB)
        #expect(try store.loadProfile()?.id == profile.id)
    }

    @Test("Flat room bypasses peak-cut ratio gate and passes closed-loop verification")
    func flatRoomBoundaryBypassesRatioGateAndVerifies() async throws {
        let dsp = MockDSPController()
        let analyzer = SyntheticRoomAnalyzer(
            dsp: dsp,
            modes: [
                .init(frequencyHz: 70.0, centerGainDB: 0.6, leftGainDB: 0.4, rightGainDB: 0.5, q: 2.5),
            ],
            filterEffectivenessScale: 1.0
        )
        let orchestrator = CalibrationOrchestrator(
            dspController: dsp,
            analyzer: analyzer,
            sweepCaptureDurationSeconds: 0.05
        )
        let mic = SyntheticMicProvider { _, _ in
            CapturedAudioBuffer(samples: [Float](repeating: 0.1, count: 2400), sampleRate: 48_000, sourceKind: .usbMeasurement)
        }

        let points = [
            try await orchestrator.capturePoint(.center, mic: mic),
            try await orchestrator.capturePoint(.left, mic: mic),
            try await orchestrator.capturePoint(.right, mic: mic),
        ]

        let binding = OutputDeviceBinding(deviceUID: "a3-flat", deviceName: "理性派 A3", sampleRate: 48_000)
        let profile = try await orchestrator.runClosedLoopCalibration(
            points: points,
            mic: mic,
            targetDevice: binding,
            intensity: .standard
        )

        #expect(profile.verificationReport.flatRoomBypass)
        #expect(profile.verificationReport.verified)
        #expect(profile.verificationReport.convergedRounds == 1)
        #expect(dsp.snapshot.loudnessAlignEnabled)
    }

    @Test("Broken physical routing fails closed-loop gate and restores original sound")
    func physicalVerificationFailureRestoresOriginalSound() async throws {
        let dsp = MockDSPController()
        let store = MockProfileStore()
        let analyzer = SyntheticRoomAnalyzer(
            dsp: dsp,
            modes: [
                .init(frequencyHz: 65.0, centerGainDB: 9.0, leftGainDB: 8.5, rightGainDB: 8.8, q: 3.5),
            ],
            filterEffectivenessScale: 0.0
        )
        let orchestrator = CalibrationOrchestrator(
            dspController: dsp,
            profileStore: store,
            analyzer: analyzer,
            sweepCaptureDurationSeconds: 0.05
        )
        let mic = SyntheticMicProvider { _, _ in
            CapturedAudioBuffer(samples: [Float](repeating: 0.1, count: 2400), sampleRate: 48_000, sourceKind: .builtInMac)
        }

        let points = [
            try await orchestrator.capturePoint(.center, mic: mic),
            try await orchestrator.capturePoint(.left, mic: mic),
            try await orchestrator.capturePoint(.right, mic: mic),
        ]
        let binding = OutputDeviceBinding(deviceUID: "a3-broken", deviceName: "理性派 A3", sampleRate: 48_000)

        var caughtVerificationFailure = false
        do {
            _ = try await orchestrator.runClosedLoopCalibration(
                points: points,
                mic: mic,
                targetDevice: binding,
                intensity: .standard
            )
        } catch let error as CalibrationOrchestratorError {
            if case .physicalVerificationFailed(let report) = error {
                caughtVerificationFailure = true
                #expect(!report.verified)
                #expect(report.failureReason != nil)
            }
        }

        #expect(caughtVerificationFailure)
        #expect(!dsp.snapshot.calibratedB)
        #expect(!dsp.snapshot.loudnessAlignEnabled)
        #expect(try store.loadProfile() == nil)
    }

    @Test("Capture point auto-retries after quality gate failure and cancel restores A-mode")
    func capturePointAutoRetriesAndCancellationRecovery() async throws {
        let dsp = MockDSPController()
        let analyzer = SyntheticRoomAnalyzer(
            dsp: dsp,
            modes: [.init(frequencyHz: 80.0, centerGainDB: 5.0, leftGainDB: 4.0, rightGainDB: 4.5, q: 3.0)],
            forceLowQualityFirstCount: 1
        )
        let orchestrator = CalibrationOrchestrator(
            dspController: dsp,
            analyzer: analyzer,
            sweepCaptureDurationSeconds: 0.05,
            maxCaptureRetries: 2
        )
        let mic = SyntheticMicProvider { _, _ in
            CapturedAudioBuffer(samples: [Float](repeating: 0.1, count: 2400), sampleRate: 48_000, sourceKind: .continuityCamera)
        }

        let point = try await orchestrator.capturePoint(.center, mic: mic)
        #expect(point.snrDB >= A3Constants.minSNR20To300HzDB)
        #expect(point.coherence20To300Hz >= A3Constants.minCoherence20To300Hz)

        await orchestrator.cancel()
        #expect(!dsp.snapshot.calibratedB)
        #expect(!dsp.snapshot.isInjecting)
    }

    @Test("DefaultCalibrationAcousticAnalyzer rejects -40 dB full-band drift and aligns +-2 dB drift")
    func orchestratorAnalyzerMidbandOffsetGuard() {
        let analyzer = DefaultCalibrationAcousticAnalyzer()
        let grid = DefaultCalibrationAcousticAnalyzer.defaultGridFrequencies
        let magsA = grid.map { f in 9.5 * exp(-pow(log2(f / 88.9) / 0.14, 2.0)) }
        let curveA = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: magsA, sampleRate: 48_000.0)
        let target = analyzer.computeTargetCurve(from: curveA)
        let presets = analyzer.solveInitialPresets(averagedCurve: curveA, targetCurve: target)
        let stdPreset = presets[.standard]!

        // Case 1: -40 dB full-band drop must be rejected with clear Chinese reason and no fake bass trap
        let droppedMagsB = grid.map { f in
            (curveA.magnitudeDB(at: f) ?? 0.0)
                + DefaultCalibrationAcousticAnalyzer.combinedFilterResponseDB(sections: stdPreset.sections, at: f)
                - 40.0
        }
        let droppedCurveB = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: droppedMagsB, sampleRate: 48_000.0)
        let rejected = analyzer.evaluateAndRefineClosedLoop(
            H_A_center: curveA,
            H_A_avg: curveA,
            H_B_center: droppedCurveB,
            targetCurve: target,
            currentPreset: stdPreset,
            round: 1,
            maxRounds: 2
        )
        #expect(!rejected.report.verified)
        #expect(rejected.report.failureReason != nil)
        #expect(rejected.report.H_B_est == curveA)

        // Case 2: -2.0 dB small drift is aligned in midband so H_B_est stays accurate without fake bass trap
        let driftedMagsB = grid.map { f in
            (curveA.magnitudeDB(at: f) ?? 0.0)
                + DefaultCalibrationAcousticAnalyzer.combinedFilterResponseDB(sections: stdPreset.sections, at: f)
                - 2.0
        }
        let driftedCurveB = FrequencyResponseCurve(frequenciesHz: grid, magnitudesDB: driftedMagsB, sampleRate: 48_000.0)
        let accepted = analyzer.evaluateAndRefineClosedLoop(
            H_A_center: curveA,
            H_A_avg: curveA,
            H_B_center: driftedCurveB,
            targetCurve: target,
            currentPreset: stdPreset,
            round: 1,
            maxRounds: 2
        )
        #expect(accepted.report.verified)
        #expect(accepted.report.midHighDeltaDB < 0.5)
        for fCheck in [180.0, 220.0, 500.0, 1_000.0] {
            let expected = (curveA.magnitudeDB(at: fCheck) ?? 0.0)
                + DefaultCalibrationAcousticAnalyzer.combinedFilterResponseDB(sections: stdPreset.sections, at: fCheck)
            let actual = accepted.report.H_B_est.magnitudeDB(at: fCheck) ?? 0.0
            #expect(abs(actual - expected) < 0.35)
        }
    }

    @Test("CalibrationOrchestrator fails fast with outputEngineNotLive when IOProc has 0 buffers")
    func stalledOutputEngineFailsFastDuringEnvironmentCheck() async {
        final class StalledDSPController: RealtimeDSPControlling, @unchecked Sendable {
            func updateSampleRate(_ sampleRate: Double) {}
            func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool { true }
            func setABMode(calibratedB: Bool) {}
            func setLoudnessAlign(enabled: Bool) {}
            func startInjection(samples: [Float], channels: Int, loop: Bool) {}
            func stopInjection() {}
            func readTelemetry() -> TapHealthSnapshot {
                TapHealthSnapshot(
                    isRunning: true,
                    tccSilenceDetected: false,
                    totalBuffers: 0,
                    nonZeroBuffers: 0,
                    consecutiveZeroBuffers: 0,
                    inputPeak: 0,
                    outputPeak: 0,
                    publishedGeneration: 0,
                    consumedGeneration: 0,
                    sampleRate: 48_000.0
                )
            }
            func resetStates() {}
        }

        final class QuietRoomMic: AudioCaptureProvider, @unchecked Sendable {
            let sourceKind: MicSourceKind = .builtInMac
            var displayName: String { "QuietRoomMic" }
            var isConnected: Bool { true }
            func prepare() async throws {}
            func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
                // -60 dBFS quiet ambient room floor
                let amp: Float = 0.001
                let count = max(1, Int(durationSeconds * 48_000.0))
                let samples = (0..<count).map { i in amp * sin(Float(i) * 0.05) }
                return CapturedAudioBuffer(samples: samples, sampleRate: 48_000.0, sourceKind: .builtInMac, compensationApplied: true)
            }
            func currentInputLevelDBFS() async -> Double { -60.0 }
            func stop() async {}
            func cancelCurrentRecording() async {}
        }

        let orchestrator = CalibrationOrchestrator(dspController: StalledDSPController())
        do {
            _ = try await orchestrator.runEnvironmentCheck(mic: QuietRoomMic())
            Issue.record("Expected CalibrationOrchestratorError.outputEngineNotLive when totalBuffers == 0")
        } catch let error as CalibrationOrchestratorError {
            if case .outputEngineNotLive(let isRunning, let totalBuffers) = error {
                #expect(isRunning == true)
                #expect(totalBuffers == 0)
            } else {
                Issue.record("Unexpected CalibrationOrchestratorError: \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("CalibrationOrchestrator does not falsely flag .outputNotReady when outputPeak drops to 0 after nonZeroBuffers incremented")
    func environmentCheckAcceptsIncrementedNonZeroBuffersWhenInstantaneousPeakIsZero() async throws {
        final class ZeroTailPeakDSPController: RealtimeDSPControlling, @unchecked Sendable {
            struct State: Sendable {
                var totalBuffers: UInt64 = 50
                var nonZeroBuffers: UInt64 = 10
                var outputPeak: Float = 0.0
                var lastInjectionLoop: Bool?
                var stopInjectionCount: Int = 0
                var simulateBufferProgress: Bool = true
            }

            let lock = OSAllocatedUnfairLock(initialState: State())

            func updateSampleRate(_ sampleRate: Double) {}
            func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool { true }
            func setABMode(calibratedB: Bool) {}
            func setLoudnessAlign(enabled: Bool) {}

            func startInjection(samples: [Float], channels: Int, loop: Bool) {
                lock.withLock { state in
                    state.lastInjectionLoop = loop
                    if state.simulateBufferProgress {
                        // Simulate real hardware: buffers advance with non-zero playback,
                        // but instantaneous outputPeak happens to read 0.0 right as mic.record returns.
                        state.totalBuffers += 80
                        state.nonZeroBuffers += 75
                        state.outputPeak = 0.0
                    } else {
                        state.totalBuffers += 80
                        state.outputPeak = 0.0
                    }
                }
            }

            func stopInjection() {
                lock.withLock { $0.stopInjectionCount += 1 }
            }

            func readTelemetry() -> TapHealthSnapshot {
                let s = lock.withLock { $0 }
                return TapHealthSnapshot(
                    isRunning: true,
                    tccSilenceDetected: false,
                    totalBuffers: s.totalBuffers,
                    nonZeroBuffers: s.nonZeroBuffers,
                    consecutiveZeroBuffers: 0,
                    inputPeak: 0.0,
                    outputPeak: s.outputPeak,
                    publishedGeneration: 1,
                    consumedGeneration: 1,
                    sampleRate: 48_000.0
                )
            }

            func resetStates() {}
        }

        final class StubTapController: ProcessTapControlling, @unchecked Sendable {
            var isRunning: Bool { get async { true } }
            var activeDeviceUID: String? { get async { "stub-output-uid" } }
            func start(targetOutputDeviceUID: String) async throws {}
            func stop() async {}
            func healthSnapshot() async -> TapHealthSnapshot {
                TapHealthSnapshot(
                    isRunning: true,
                    tccSilenceDetected: false,
                    totalBuffers: 130,
                    nonZeroBuffers: 85,
                    consecutiveZeroBuffers: 0,
                    inputPeak: 0.0,
                    outputPeak: 0.0,
                    publishedGeneration: 1,
                    consumedGeneration: 1,
                    sampleRate: 48_000.0
                )
            }
        }

        let dsp = ZeroTailPeakDSPController()
        let tap = StubTapController()
        final class AudibleCheckMic: AudioCaptureProvider, @unchecked Sendable {
            let sourceKind: MicSourceKind = .builtInMac
            var displayName: String { "AudibleCheckMic" }
            func prepare() async throws {}
            func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
                let count = max(1, Int(durationSeconds * 48_000.0))
                // -60 dBFS quiet ambient floor during noiseCheck; -20 dBFS audible pink noise during levelCheck
                let amp: Float = (phase == .noiseCheck) ? 0.001 : 0.1
                let samples = (0..<count).map { i in amp * sin(Float(i) * 0.05) }
                return CapturedAudioBuffer(samples: samples, sampleRate: 48_000.0, sourceKind: .builtInMac, compensationApplied: true)
            }
            func currentInputLevelDBFS() async -> Double { -20.0 }
            func stop() async {}
        }
        let mic = AudibleCheckMic()

        let orchestrator = CalibrationOrchestrator(dspController: dsp, tapController: tap)
        let result = try await orchestrator.runEnvironmentCheck(mic: mic)
        #expect(result.passed == true)
        #expect(result.issue == nil)
        let state = dsp.lock.withLock { $0 }
        #expect(state.lastInjectionLoop == true)
        #expect(state.stopInjectionCount >= 2)

        // Contrast: when nonZeroBuffers does NOT increment and outputPeak stays 0.0, still flags .outputNotReady
        dsp.lock.withLock { $0.simulateBufferProgress = false }
        let silentResult = try await orchestrator.runEnvironmentCheck(mic: mic)
        #expect(silentResult.passed == false)
        #expect(silentResult.issue == .outputNotReady)
    }
}
