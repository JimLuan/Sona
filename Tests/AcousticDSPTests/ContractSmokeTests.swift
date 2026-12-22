import AcousticDSP
import AudioEngine
import CRealtimeDSP
import Foundation
import Testing

@Suite("Stage 0 Contract Smoke Tests")
struct ContractSmokeTests {
    @Test("Acoustic models Codable round-trip preserves closed-loop fields")
    func acousticModelsCodableRoundTrip() throws {
        let freqs: [Double] = [20, 50, 80, 120, 200, 300, 1000]
        let hACenter = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: [0.0, 4.5, 8.2, 3.0, 1.0, 0.2, 0.0],
            sampleRate: 48_000
        )
        let hAAvg = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: [0.0, 4.0, 7.6, 2.8, 0.8, 0.1, 0.0],
            sampleRate: 48_000
        )
        let hBCenter = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: [0.0, 1.8, 1.5, 1.2, 0.6, 0.1, 0.0],
            sampleRate: 48_000
        )
        let hBEst = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: [0.0, 1.3, 0.9, 1.0, 0.4, 0.0, 0.0],
            sampleRate: 48_000
        )
        let target = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: [2.0, 1.8, 1.4, 1.0, 0.5, 0.0, 0.0],
            sampleRate: 48_000
        )

        let report = ClosedLoopVerificationReport(
            H_A_center: hACenter,
            H_A_avg: hAAvg,
            H_B_center: hBCenter,
            H_B_est: hBEst,
            targetCurve: target,
            primaryPeakFrequencyHz: 80.0,
            predictedPeakReductionDB: -6.5,
            effectivePeakReductionDB: -6.7,
            peakExcessBeforeDB: 6.2,
            peakExcessAfterDB: 0.5,
            stdDevBeforeDB: 3.1,
            stdDevAfterDB: 0.7,
            midHighDeltaDB: 0.12,
            smoothnessImprovementPercent: 77,
            flatRoomBypass: false,
            convergedRounds: 1,
            verified: true,
            failureReason: nil
        )

        let section = BiquadSection(frequencyHz: 80.0, gainDB: -6.5, q: 4.2)
        let preset = FilterPreset(intensity: .standard, sections: [section], makeupGainDB: 1.2)
        let point = MeasurementPoint(
            position: .center,
            curve: hACenter,
            snrDB: 28.5,
            psnrDB: 36.0,
            coherence20To300Hz: 0.96,
            clockDriftRatio: 1.0
        )
        let binding = OutputDeviceBinding(
            deviceUID: "com.a3.usb.speaker.001",
            deviceName: "理性派 A3",
            sampleRate: 48_000
        )
        let profile = CalibrationProfile(
            deviceBinding: binding,
            selectedIntensity: .standard,
            presets: [.standard: preset],
            micSource: .continuityCamera,
            measurements: [point],
            verificationReport: report,
            loudnessAlignEnabled: true
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(profile)
        let decoded = try decoder.decode(CalibrationProfile.self, from: data)

        #expect(decoded == profile)
        #expect(decoded.verificationReport.H_A_center == hACenter)
        #expect(decoded.verificationReport.H_A_avg == hAAvg)
        #expect(decoded.verificationReport.H_B_center == hBCenter)
        #expect(decoded.verificationReport.H_B_est == hBEst)
        #expect(abs(decoded.verificationReport.effectivePeakReductionDB - (-6.7)) < 1e-6)
        #expect(decoded.verificationReport.convergedRounds == 1)
        #expect(decoded.verificationReport.verified)

        let state: AppCalibrationState = .activeABPreview(isCalibratedB: true, intensity: .strong)
        let stateData = try encoder.encode(state)
        let decodedState = try decoder.decode(AppCalibrationState.self, from: stateData)
        #expect(decodedState == state)
    }

    @Test("Intensity presets and frozen constants match spec addendum")
    func intensityConstraintsAndFrozenConstants() {
        #expect(A3Constants.bundleIdentifier == "com.a3acoustic.calibrator")
        #expect(A3Constants.threePointShiftDistanceCM == 30.0)
        #expect(A3Constants.levelCheckDurationSeconds == 1.0)
        #expect(A3Constants.levelCheckTargetDBFS == -18.0)
        #expect(A3Constants.minCoherence20To300Hz == 0.85)

        #expect(CalibrationIntensity.gentle.maxStages == 5)
        #expect(CalibrationIntensity.gentle.maxCutDB == -8.0)
        #expect(CalibrationIntensity.gentle.maxLowShelfCutDB == -6.0)
        #expect(CalibrationIntensity.gentle.maxCombinedCutDB == -14.0)
        #expect(CalibrationIntensity.gentle.maxQ == 5.0)

        #expect(CalibrationIntensity.standard.maxStages == 7)
        #expect(CalibrationIntensity.standard.maxCutDB == -16.0)
        #expect(CalibrationIntensity.standard.maxLowShelfCutDB == -12.0)
        #expect(CalibrationIntensity.standard.maxCombinedCutDB == -24.0)
        #expect(CalibrationIntensity.standard.maxQ == 7.0)

        #expect(CalibrationIntensity.strong.maxStages == 8)
        #expect(CalibrationIntensity.strong.maxCutDB == -18.0)
        #expect(CalibrationIntensity.strong.maxLowShelfCutDB == -15.0)
        #expect(CalibrationIntensity.strong.maxCombinedCutDB == -28.0)
        #expect(CalibrationIntensity.strong.maxQ == 8.0)
    }

    @Test("CRealtimeDSP struct layout, triple-buffer publish and consumedGeneration")
    func cRealtimeDSPStructLayoutAndTripleBufferPublish() throws {
        #expect(MemoryLayout<A3BiquadCoeffs>.size == 5 * MemoryLayout<Double>.size)
        #expect(
            MemoryLayout<A3FilterBank>.size
                >= Int(A3_DSP_MAX_STAGES) * MemoryLayout<A3BiquadCoeffs>.size
        )

        let ctx = try #require(a3_dsp_create(48_000.0))
        defer { a3_dsp_destroy(ctx) }

        var bank = A3FilterBank()
        bank.stageCount = 1
        bank.stages.0 = A3BiquadCoeffs(b0: 0.5, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0)
        bank.makeupGainLinear = 1.0

        #expect(a3_dsp_publish_bank(ctx, &bank))
        a3_dsp_set_ab_mode(ctx, 1)
        a3_dsp_set_loudness_align(ctx, 0)

        let frames = 2048
        let inL = [Float](repeating: 0.5, count: frames)
        let inR = [Float](repeating: 0.5, count: frames)
        var outL = [Float](repeating: 0.0, count: frames)
        var outR = [Float](repeating: 0.0, count: frames)

        a3_dsp_process_planar(ctx, inL, inR, &outL, &outR, UInt32(frames))

        let telemetry = a3_dsp_read_telemetry(ctx)
        #expect(telemetry.publishedGeneration == 1)
        #expect(telemetry.consumedGeneration == 1)
        #expect(telemetry.totalBuffers == 1)
        #expect(telemetry.nonZeroBuffers == 1)
        #expect(telemetry.consecutiveZeroBuffers == 0)
        #expect(telemetry.targetABMode == 1)
        #expect(telemetry.loudnessAlignOn == 0)
        #expect(abs(outL[frames - 1] - 0.25) < 0.01)
        #expect(abs(outR[frames - 1] - 0.25) < 0.01)
    }

    @Test("CRealtimeDSP injection replaces Tap input and signals completion")
    func cRealtimeDSPInjectionReplacesTapInput() throws {
        let ctx = try #require(a3_dsp_create(48_000.0))
        defer { a3_dsp_destroy(ctx) }

        a3_dsp_set_ab_mode(ctx, 0)
        let count = 2048 // 42.7 ms > 20 ms anti-pop ramp
        let injected = [Float](repeating: 0.4, count: count)
        let tapIn = [Float](repeating: -0.9, count: count)
        var outL = [Float](repeating: 0.0, count: count)
        var outR = [Float](repeating: 0.0, count: count)

        injected.withUnsafeBufferPointer { buf in
            a3_dsp_start_injection(ctx, buf.baseAddress!, UInt64(buf.count), 1, 0)
            a3_dsp_process_planar(ctx, tapIn, tapIn, &outL, &outR, UInt32(count))
        }

        #expect(abs(outL[0]) < 0.01)
        for i in (count - 512)..<count {
            #expect(abs(outL[i] - 0.4) < 1e-4)
            #expect(abs(outR[i] - 0.4) < 1e-4)
        }
        let telemetry = a3_dsp_read_telemetry(ctx)
        #expect(telemetry.injectActive == 0)
        #expect(telemetry.injectCompleted == 1)
    }

    @Test("AudioEngine protocol contracts conform cleanly under Swift 6 Sendable")
    func audioEngineProtocolContractsAreSendable() async throws {
        let mockMic = MockCaptureProvider()
        let buffer = try await mockMic.record(durationSeconds: 0.1, phase: .noiseCheck)
        #expect(buffer.sourceKind == .continuityCamera)
        #expect(buffer.samples.count == 4)
    }
}

private struct MockCaptureProvider: AudioCaptureProvider {
    let sourceKind: MicSourceKind = .continuityCamera
    let displayName: String = "Mock iPhone Mic"

    func prepare() async throws {}
    func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
        CapturedAudioBuffer(samples: [0.1, 0.2, 0.3, 0.4], sampleRate: 48_000, sourceKind: sourceKind)
    }
    func currentInputLevelDBFS() async -> Double { -45.0 }
    func stop() async {}
}
