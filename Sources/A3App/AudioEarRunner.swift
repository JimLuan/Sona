import AcousticDSP
import AudioEngine
import CRealtimeDSP
import Foundation

/// Structured report emitted by `--run-audio-ear-check`.
public struct AudioEarGateStatus: Codable, Sendable {
    public let passed: Bool
    public let detail: String
}

public struct AudioEarReport: Codable, Sendable {
    public let timestampISO8601: String
    public let status: String // "passed" | "failed" | "tcc_blocked"
    public let exitCode: Int32
    public let outputDeviceName: String
    public let outputSampleRateHz: Double
    public let inputDeviceName: String
    public let inputSampleRateHz: Double

    // Gate 1: Idle no self-feedback
    public let idleMaxOutputPeak: Float
    public let idleClippedSamples: UInt64
    public let idleNonFiniteCount: UInt64
    public let idleFormatErrorCount: UInt64
    public let idleTotalBuffers: UInt64
    public let gate1IdleNoFeedback: AudioEarGateStatus

    // Gate 2: Reference track anti-clipping & anti-pop (A, B, A<->B, start/stop)
    public let refMaxOutputPeak: Float
    public let refClippedSamples: UInt64
    public let refNonFiniteCount: UInt64
    public let refMaxSlewRate: Float
    public let refFormatErrorCount: UInt64
    public let micAmbientRMSDBFS: Double
    public let micRefActiveRMSDBFS: Double
    public let micRefActivePeakDBFS: Double
    public let micRefCrestFactorDB: Double
    public let micTransitionClickExcessDB: Double
    public let gate2ReferenceAntiClipAndPop: AudioEarGateStatus

    // Gate 3: Spectral balance & low-frequency bass listening gate (real mic air capture)
    public let refABass40To250HzDB: Double
    public let refAMid400To2kHzDB: Double
    public let refAHigh6kTo16kHzDB: Double
    public let refAHighVsBassDB: Double
    public let refBBass40To250HzDB: Double
    public let refBMid400To2kHzDB: Double
    public let refBHigh6kTo16kHzDB: Double
    public let refBHighVsBassDB: Double
    public let solvedFilterSectionCount: Int
    public let solvedMakeupGainDB: Double
    public let primaryPeakHz: Double
    public let sweepBassPeakDeltaDB: Double
    public let sweepMidBandDriftDB: Double
    public let refBassBandDeltaDB: Double
    public let refMidBandDeltaDB: Double
    public let gate3SpectralBalanceAndAB: AudioEarGateStatus

    // Gate 4: Tap stop -> concurrent restart idle 500ms + B-mode playback + tier switch regression gate
    public let restartIdleMaxOutputPeak: Float
    public let restartIdleClippedSamples: UInt64
    public let restartPlayMaxOutputPeak: Float
    public let restartPlayClippedSamples: UInt64
    public let restartPlayMaxSlewRate: Float
    public let restartPlayNonFiniteCount: UInt64
    public let gate4TapRestartStability: AudioEarGateStatus

    // Diagnostic chart artifact paths
    public let waveformRawPath: String
    public let diagnosticDataPath: String
    public let diagnosticPlotPath: String
    public let note: String?
}

struct AudioEarDiagnosticData: Codable, Sendable {
    let sampleRateHz: Double
    let sampleCount: Int
    let outputDeviceName: String
    let outputSampleRateHz: Double
    let inputDeviceName: String
    let eventsSec: [String: Double]
    let frequenciesHz: [Double]
    let curveADB: [Double]
    let curveBDB: [Double]
    let targetDB: [Double]
    let primaryPeakHz: Double
    let refMaxOutputPeak: Float
    let refClippedSamples: UInt64
    let refMaxSlewRate: Float
    let refAHighVsBassDB: Double
    let refBHighVsBassDB: Double
    let sweepBassPeakDeltaDB: Double
    let sweepMidBandDriftDB: Double
}

public enum AudioEarRunner {
    public static func runAndExit() -> Never {
        let outDir = parseOutputDir(arguments: CommandLine.arguments)
        final class ExitBox: @unchecked Sendable { var code: Int32 = 1 }
        let semaphore = DispatchSemaphore(value: 0)
        let exitBox = ExitBox()

        Task.detached(priority: .userInitiated) {
            let report = await execute(outputDirectory: outDir)
            exitBox.code = report.exitCode
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report) {
                let reportURL = URL(fileURLWithPath: outDir, isDirectory: true)
                    .appendingPathComponent("audio_ear_report.json")
                try? FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: reportURL, options: .atomic)
                if let str = String(data: data, encoding: .utf8) {
                    print(str)
                    fflush(stdout)
                }
            }
            semaphore.signal()
        }

        semaphore.wait()
        exit(exitBox.code)
    }

    private static func parseOutputDir(arguments: [String]) -> String {
        if let idx = arguments.firstIndex(of: "--audio-ear-dir"), idx + 1 < arguments.count {
            return arguments[idx + 1]
        }
        return "/tmp/a3-audio-ear"
    }

    public static func execute(outputDirectory: String) async -> AudioEarReport {
        let iso = ISO8601DateFormatter().string(from: Date())
        let dirURL = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let waveformPath = dirURL.appendingPathComponent("audio_ear_waveform.f32").path
        let dataPath = dirURL.appendingPathComponent("audio_ear_data.json").path
        let plotPath = dirURL.appendingPathComponent("audio_ear_diagnostic.png").path

        let monitor = OutputDeviceMonitor()
        let outputs = await monitor.listOutputDevices()
        let inputs = LocalMicDeviceEnumerator.enumerateInputDevices()
        guard let outDev = outputs.first(where: { $0.isDefault }) ?? outputs.first,
              let inDev = inputs.first(where: { $0.isDefault }) ?? inputs.first else {
            return makeErrorReport(
                iso: iso, status: "failed", exitCode: 1,
                outName: outputs.first?.name ?? "none", outSR: outputs.first?.sampleRate ?? 0,
                inName: inputs.first?.name ?? "none", inSR: inputs.first?.sampleRate ?? 0,
                waveformPath: waveformPath, dataPath: dataPath, plotPath: plotPath,
                note: "Missing real default output or input audio device."
            )
        }

        let mic = LocalMicCapture(descriptor: inDev)
        let dsp: RealtimeDSPEngine
        do {
            dsp = try RealtimeDSPEngine(sampleRate: outDev.sampleRate)
        } catch {
            return makeErrorReport(
                iso: iso, status: "failed", exitCode: 1,
                outName: outDev.name, outSR: outDev.sampleRate,
                inName: inDev.name, inSR: inDev.sampleRate,
                waveformPath: waveformPath, dataPath: dataPath, plotPath: plotPath,
                note: "RealtimeDSPEngine init failed: \(error.localizedDescription)"
            )
        }
        let tap = ProcessTapController(dspEngine: dsp)

        do {
            // Check mic permission & warm up capture
            try await mic.prepare()

            // Start real CoreAudio Process Tap
            fputs("[audio-ear 1/4] Starting ProcessTap on \(outDev.name) (\(Int(outDev.sampleRate)) Hz) for idle feedback check...\n", stderr)
            fflush(stderr)
            try await tap.start(targetOutputDeviceUID: outDev.uid)
            let effectiveSR = dsp.currentSampleRate() > 0 ? dsp.currentSampleRate() : outDev.sampleRate

            // Gate 1: Idle no self-feedback check (0.7 s with zero injection)
            dsp.stopInjection()
            dsp.setABMode(calibratedB: false)
            dsp.setLoudnessAlign(enabled: false)
            try await Task.sleep(nanoseconds: 150_000_000)
            dsp.resetTelemetry()
            try await Task.sleep(nanoseconds: 700_000_000)
            let idleTel = dsp.readRawTelemetry()

            let gate1Pass = idleTel.totalBuffers > 0
                && idleTel.formatErrorCount == 0
                && idleTel.maxOutputPeak < 0.01
                && idleTel.clippedSampleCount == 0
                && idleTel.nonFiniteCount == 0
            let gate1 = AudioEarGateStatus(
                passed: gate1Pass,
                detail: String(
                    format: "buffers=%llu maxPeak=%.5f clipped=%llu nonFinite=%llu fmtErr=%u",
                    idleTel.totalBuffers, idleTel.maxOutputPeak, idleTel.clippedSampleCount,
                    idleTel.nonFiniteCount, idleTel.formatErrorCount
                )
            )

            // Ambient noise baseline
            let ambientBuf = try await mic.record(durationSeconds: 0.7, phase: .noiseCheck)
            let ambientRMS = SignalQualityGate.rmsDBFS(ambientBuf.samples)

            // Step 2: Real room A-state sweep -> solve B-state preset -> B-state sweep
            fputs("[audio-ear 2/4] Running real room A-state & B-state sweeps for realistic calibration preset...\n", stderr)
            fflush(stderr)
            let sweepCfg = SweepConfiguration(sampleRate: effectiveSR)
            let sweepBundle = SweepGenerator.generateCalibrationSweep(config: sweepCfg)
            let analyzer = DefaultCalibrationAcousticAnalyzer()
            let captureSec = sweepCfg.totalDurationSeconds + 0.55

            // A-state sweep
            dsp.setLoudnessAlign(enabled: false)
            dsp.setABMode(calibratedB: false)
            dsp.startInjection(samples: sweepBundle.fullSignal, channels: 1, loop: false)
            let capA = try await mic.record(durationSeconds: captureSec, phase: .recordingCenter)
            dsp.stopInjection()
            try await Task.sleep(nanoseconds: 120_000_000)

            let pointA = analyzer.analyzeSweepCapture(capA, position: .center)
            let (rawSolvedPreset, targetCurve) = PEQSolver.solve(
                response: pointA.curve,
                intensity: .standard,
                sampleRate: effectiveSR
            )
            _ = targetCurve
            let auditionPreset = LoudnessMatcher.auditionPreset(from: rawSolvedPreset, sampleRate: effectiveSR)
            _ = dsp.applyPreset(auditionPreset, sampleRate: effectiveSR)

            // B-state sweep (loudnessAlign=false per closed-loop rule)
            dsp.setLoudnessAlign(enabled: false)
            dsp.setABMode(calibratedB: true)
            try await Task.sleep(nanoseconds: 80_000_000)
            dsp.startInjection(samples: sweepBundle.fullSignal, channels: 1, loop: false)
            let capB = try await mic.record(durationSeconds: captureSec, phase: .verifyingB)
            dsp.stopInjection()
            try await Task.sleep(nanoseconds: 150_000_000)

            let pointB = analyzer.analyzeSweepCapture(capB, position: .center)

            // Step 3: Reference track continuous air-path recording with Start, A->B, B->A, A->B, Stop
            fputs("[audio-ear 3/4] Recording 5.2s continuous real-room reference bass timeline (Start -> A -> B -> A -> B -> Stop)...\n", stderr)
            fflush(stderr)
            let refTrack = ReferenceTrackSynthesizer.synthesizeAuditionLoop(
                sampleRate: effectiveSR,
                durationSeconds: 8.0,
                channels: 2
            )
            dsp.setLoudnessAlign(enabled: true)
            dsp.setABMode(calibratedB: false)
            try await Task.sleep(nanoseconds: 80_000_000)
            dsp.resetTelemetry()

            let tStart = 0.30
            let tAToB1 = 2.10
            let tBToA = 3.90
            let tAToB2 = 4.40
            let tStop = 4.80
            let totalRecordSec = 5.20

            let micTask = Task {
                try await mic.record(durationSeconds: totalRecordSec, phase: .verifyingB)
            }

            try await Task.sleep(nanoseconds: UInt64(tStart * 1_000_000_000))
            dsp.startInjection(samples: refTrack, channels: 2, loop: true)

            try await Task.sleep(nanoseconds: UInt64((tAToB1 - tStart) * 1_000_000_000))
            dsp.setABMode(calibratedB: true)

            try await Task.sleep(nanoseconds: UInt64((tBToA - tAToB1) * 1_000_000_000))
            dsp.setABMode(calibratedB: false)

            try await Task.sleep(nanoseconds: UInt64((tAToB2 - tBToA) * 1_000_000_000))
            dsp.setABMode(calibratedB: true)

            try await Task.sleep(nanoseconds: UInt64((tStop - tAToB2) * 1_000_000_000))
            dsp.stopInjection()

            let micTimeline = try await micTask.value
            let refTel = dsp.readRawTelemetry()

            await tap.stop()
            await mic.stop()

            // Step 4: Tap stop -> concurrent restart idle 500ms + B-mode playback + tier switching
            fputs("[audio-ear 4/5] Running Tap stop->restart anti-oscillation & tier-switch regression gate...\n", stderr)
            fflush(stderr)
            try await Task.sleep(nanoseconds: 300_000_000)

            let gentlePreset = LoudnessMatcher.auditionPreset(
                from: PEQSolver.solve(response: pointA.curve, intensity: .gentle, sampleRate: effectiveSR).preset,
                sampleRate: effectiveSR
            )
            let strongPreset = LoudnessMatcher.auditionPreset(
                from: PEQSolver.solve(response: pointA.curve, intensity: .strong, sampleRate: effectiveSR).preset,
                sampleRate: effectiveSR
            )

            // Deliberately fire two concurrent tap.start() calls to guard against actor-reentrancy IOProc duplication.
            async let restartA: Void = tap.start(targetOutputDeviceUID: outDev.uid)
            async let restartB: Void = tap.start(targetOutputDeviceUID: outDev.uid)
            try await restartA
            try await restartB

            _ = dsp.applyPreset(gentlePreset, sampleRate: effectiveSR)
            dsp.setLoudnessAlign(enabled: true)
            dsp.setABMode(calibratedB: true)
            try await Task.sleep(nanoseconds: 50_000_000)
            dsp.resetTelemetry()
            try await Task.sleep(nanoseconds: 500_000_000)
            let restartIdleTel = dsp.readRawTelemetry()

            dsp.resetTelemetry()
            dsp.startInjection(samples: refTrack, channels: 2, loop: true)
            try await Task.sleep(nanoseconds: 400_000_000)
            _ = dsp.applyPreset(auditionPreset, sampleRate: effectiveSR)
            try await Task.sleep(nanoseconds: 350_000_000)
            _ = dsp.applyPreset(strongPreset, sampleRate: effectiveSR)
            try await Task.sleep(nanoseconds: 350_000_000)
            _ = dsp.applyPreset(gentlePreset, sampleRate: effectiveSR)
            try await Task.sleep(nanoseconds: 350_000_000)
            dsp.stopInjection()
            try await Task.sleep(nanoseconds: 200_000_000)
            let restartPlayTel = dsp.readRawTelemetry()

            await tap.stop()

            let restartIdleOK = restartIdleTel.totalBuffers > 5
                && restartIdleTel.maxOutputPeak <= 0.10
                && restartIdleTel.clippedSampleCount == 0
                && restartIdleTel.nonFiniteCount == 0
                && restartIdleTel.formatErrorCount == 0
            let restartPlayOK = restartPlayTel.maxOutputPeak > 0.05
                && restartPlayTel.maxOutputPeak <= 0.85
                && restartPlayTel.clippedSampleCount == 0
                && restartPlayTel.nonFiniteCount == 0
                && restartPlayTel.maxSlewRate <= 0.25
                && restartPlayTel.formatErrorCount == 0
            let gate4Pass = restartIdleOK && restartPlayOK
            let gate4 = AudioEarGateStatus(
                passed: gate4Pass,
                detail: String(
                    format: "idlePeak=%.4f idleClip=%llu idleBufs=%llu playPeak=%.4f playClip=%llu playSlew=%.4f playNF=%llu err=%d",
                    restartIdleTel.maxOutputPeak, restartIdleTel.clippedSampleCount, restartIdleTel.totalBuffers,
                    restartPlayTel.maxOutputPeak, restartPlayTel.clippedSampleCount, restartPlayTel.maxSlewRate,
                    restartPlayTel.nonFiniteCount, restartPlayTel.formatErrorCount
                )
            )

            // Analyze real room mic timeline
            fputs("[audio-ear 4/4] Analyzing digital telemetry + real-room waveform & spectrum...\n", stderr)
            fflush(stderr)
            let micSR = micTimeline.sampleRate
            let micSamples = micTimeline.samples

            let activeSlice = sliceSamples(micSamples, sampleRate: micSR, startSec: 0.45, endSec: 4.65)
            let micActiveRMS = SignalQualityGate.rmsDBFS(activeSlice)
            let micActivePeak = SignalQualityGate.peakDBFS(activeSlice)
            let micCrestDB = micActivePeak - micActiveRMS

            // Check transition windows (+/- 60 ms around Start, A->B, B->A, A->B, Stop) for pop spikes vs steady-state peak
            let steadyA = sliceSamples(micSamples, sampleRate: micSR, startSec: 0.55, endSec: 1.95)
            let steadyB = sliceSamples(micSamples, sampleRate: micSR, startSec: 2.35, endSec: 3.75)
            let steadyPeakDB = max(SignalQualityGate.peakDBFS(steadyA), SignalQualityGate.peakDBFS(steadyB))
            let transitionTimes = [tStart, tAToB1, tBToA, tAToB2, tStop]
            var maxTransitionPeakDB = -120.0
            for tt in transitionTimes {
                let win = sliceSamples(micSamples, sampleRate: micSR, startSec: max(0.0, tt - 0.06), endSec: min(totalRecordSec, tt + 0.06))
                maxTransitionPeakDB = max(maxTransitionPeakDB, SignalQualityGate.peakDBFS(win))
            }
            let transitionExcessDB = maxTransitionPeakDB - steadyPeakDB

            let digitalOK = refTel.maxOutputPeak > 0.05
                && refTel.maxOutputPeak <= 0.85
                && refTel.clippedSampleCount == 0
                && refTel.nonFiniteCount == 0
                && refTel.maxSlewRate <= 0.25
                && refTel.formatErrorCount == 0
            let micTransientOK = micCrestDB <= 24.0 && transitionExcessDB <= 4.5
            let gate2Pass = digitalOK && micTransientOK
            let gate2 = AudioEarGateStatus(
                passed: gate2Pass,
                detail: String(
                    format: "digitalPeak=%.4f clipped=%llu nonFinite=%llu maxSlew=%.4f micCrest=%.1fdB transExcess=%.1fdB",
                    refTel.maxOutputPeak, refTel.clippedSampleCount, refTel.nonFiniteCount,
                    refTel.maxSlewRate, micCrestDB, transitionExcessDB
                )
            )

            // Gate 3: Spectral balance & A/B real-room convergence
            let bandsA = measureBandPowersDB(steadyA, sampleRate: micSR)
            let bandsB = measureBandPowersDB(steadyB, sampleRate: micSR)
            let highVsBassA = bandsA.highDB - bandsA.bassDB
            let highVsBassB = bandsB.highDB - bandsB.bassDB
            let refBassDeltaDB = bandsB.bassDB - bandsA.bassDB
            let refMidDeltaDB = bandsB.midDB - bandsA.midDB

            // Primary low-frequency peak & A->B convergence from real room sweeps
            var primaryPeakHz = 80.0
            var maxExcess = -Double.infinity
            var primaryIdx = 0
            for (idx, f) in pointA.curve.frequenciesHz.enumerated() where f >= 40.0 && f <= 250.0 {
                let excess = pointA.curve.magnitudesDB[idx] - targetCurve.magnitudesDB[idx]
                if excess > maxExcess {
                    maxExcess = excess
                    primaryPeakHz = f
                    primaryIdx = idx
                }
            }
            let sweepBassPeakDeltaDB = (primaryIdx < pointB.curve.magnitudesDB.count)
                ? (pointB.curve.magnitudesDB[primaryIdx] - pointA.curve.magnitudesDB[primaryIdx])
                : 0.0
            var midDiffs: [Double] = []
            for (idx, f) in pointA.curve.frequenciesHz.enumerated() where f >= 400.0 && f <= 2_000.0 {
                if idx < pointB.curve.magnitudesDB.count {
                    midDiffs.append(pointB.curve.magnitudesDB[idx] - pointA.curve.magnitudesDB[idx])
                }
            }
            midDiffs.sort()
            let sweepMidDriftDB = midDiffs.isEmpty ? 0.0 : midDiffs[midDiffs.count / 2]

            let spectralBalanceOK = highVsBassA <= -12.0 && highVsBassB <= -12.0
            let abConvergenceOK: Bool
            if !auditionPreset.sections.isEmpty {
                abConvergenceOK = (sweepBassPeakDeltaDB <= -0.5 || refBassDeltaDB <= -0.3)
                    && abs(sweepMidDriftDB) <= 3.5
            } else {
                abConvergenceOK = abs(sweepMidDriftDB) <= 3.5
            }
            let couplingOK = (micActiveRMS - ambientRMS) >= 3.0
            let gate3Pass = couplingOK && spectralBalanceOK && abConvergenceOK
            let gate3 = AudioEarGateStatus(
                passed: gate3Pass,
                detail: String(
                    format: "highVsBassA=%.1fdB highVsBassB=%.1fdB peak@%.0fHz_delta=%.2fdB refBassDelta=%.2fdB midDrift=%.2fdB coupling=+%.1fdB",
                    highVsBassA, highVsBassB, primaryPeakHz, sweepBassPeakDeltaDB,
                    refBassDeltaDB, sweepMidDriftDB, micActiveRMS - ambientRMS
                )
            )

            // Save raw Float32 mic waveform and JSON metadata for Python diagnostic plot
            let rawData = micSamples.withUnsafeBytes { Data($0) }
            try rawData.write(to: URL(fileURLWithPath: waveformPath), options: .atomic)

            let diagData = AudioEarDiagnosticData(
                sampleRateHz: micSR,
                sampleCount: micSamples.count,
                outputDeviceName: outDev.name,
                outputSampleRateHz: effectiveSR,
                inputDeviceName: inDev.name,
                eventsSec: [
                    "start": tStart,
                    "a_to_b_1": tAToB1,
                    "b_to_a": tBToA,
                    "a_to_b_2": tAToB2,
                    "stop": tStop
                ],
                frequenciesHz: pointA.curve.frequenciesHz,
                curveADB: pointA.curve.magnitudesDB,
                curveBDB: pointB.curve.magnitudesDB,
                targetDB: targetCurve.magnitudesDB,
                primaryPeakHz: primaryPeakHz,
                refMaxOutputPeak: refTel.maxOutputPeak,
                refClippedSamples: refTel.clippedSampleCount,
                refMaxSlewRate: refTel.maxSlewRate,
                refAHighVsBassDB: highVsBassA,
                refBHighVsBassDB: highVsBassB,
                sweepBassPeakDeltaDB: sweepBassPeakDeltaDB,
                sweepMidBandDriftDB: sweepMidDriftDB
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let diagJSON = try encoder.encode(diagData)
            try diagJSON.write(to: URL(fileURLWithPath: dataPath), options: .atomic)

            let allPassed = gate1Pass && gate2Pass && gate3Pass && gate4Pass
            return AudioEarReport(
                timestampISO8601: iso,
                status: allPassed ? "passed" : "failed",
                exitCode: allPassed ? 0 : 1,
                outputDeviceName: outDev.name,
                outputSampleRateHz: effectiveSR,
                inputDeviceName: inDev.name,
                inputSampleRateHz: micSR,
                idleMaxOutputPeak: idleTel.maxOutputPeak,
                idleClippedSamples: idleTel.clippedSampleCount,
                idleNonFiniteCount: idleTel.nonFiniteCount,
                idleFormatErrorCount: UInt64(idleTel.formatErrorCount),
                idleTotalBuffers: idleTel.totalBuffers,
                gate1IdleNoFeedback: gate1,
                refMaxOutputPeak: refTel.maxOutputPeak,
                refClippedSamples: refTel.clippedSampleCount,
                refNonFiniteCount: refTel.nonFiniteCount,
                refMaxSlewRate: refTel.maxSlewRate,
                refFormatErrorCount: UInt64(refTel.formatErrorCount),
                micAmbientRMSDBFS: ambientRMS,
                micRefActiveRMSDBFS: micActiveRMS,
                micRefActivePeakDBFS: micActivePeak,
                micRefCrestFactorDB: micCrestDB,
                micTransitionClickExcessDB: transitionExcessDB,
                gate2ReferenceAntiClipAndPop: gate2,
                refABass40To250HzDB: bandsA.bassDB,
                refAMid400To2kHzDB: bandsA.midDB,
                refAHigh6kTo16kHzDB: bandsA.highDB,
                refAHighVsBassDB: highVsBassA,
                refBBass40To250HzDB: bandsB.bassDB,
                refBMid400To2kHzDB: bandsB.midDB,
                refBHigh6kTo16kHzDB: bandsB.highDB,
                refBHighVsBassDB: highVsBassB,
                solvedFilterSectionCount: auditionPreset.sections.count,
                solvedMakeupGainDB: auditionPreset.makeupGainDB,
                primaryPeakHz: primaryPeakHz,
                sweepBassPeakDeltaDB: sweepBassPeakDeltaDB,
                sweepMidBandDriftDB: sweepMidDriftDB,
                refBassBandDeltaDB: refBassDeltaDB,
                refMidBandDeltaDB: refMidDeltaDB,
                gate3SpectralBalanceAndAB: gate3,
                restartIdleMaxOutputPeak: restartIdleTel.maxOutputPeak,
                restartIdleClippedSamples: restartIdleTel.clippedSampleCount,
                restartPlayMaxOutputPeak: restartPlayTel.maxOutputPeak,
                restartPlayClippedSamples: restartPlayTel.clippedSampleCount,
                restartPlayMaxSlewRate: restartPlayTel.maxSlewRate,
                restartPlayNonFiniteCount: restartPlayTel.nonFiniteCount,
                gate4TapRestartStability: gate4,
                waveformRawPath: waveformPath,
                diagnosticDataPath: dataPath,
                diagnosticPlotPath: plotPath,
                note: allPassed
                    ? "All Audio Ear real-hardware digital & air-capture gates PASSED."
                    : "One or more Audio Ear gates failed; inspect gate details and audio_ear_diagnostic.png."
            )
        } catch {
            await tap.stop()
            await mic.stop()
            let errText = error.localizedDescription
            let isTCC = errText.contains("permission") || errText.contains("权限") || errText.contains("TCC")
            return makeErrorReport(
                iso: iso,
                status: isTCC ? "tcc_blocked" : "failed",
                exitCode: isTCC ? 2 : 1,
                outName: outDev.name, outSR: outDev.sampleRate,
                inName: inDev.name, inSR: inDev.sampleRate,
                waveformPath: waveformPath, dataPath: dataPath, plotPath: plotPath,
                note: errText
            )
        }
    }

    private static func sliceSamples(_ samples: [Float], sampleRate: Double, startSec: Double, endSec: Double) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let s = max(0, min(samples.count, Int((startSec * sampleRate).rounded())))
        let e = max(s, min(samples.count, Int((endSec * sampleRate).rounded())))
        return Array(samples[s..<e])
    }

    private static func measureBandPowersDB(
        _ samples: [Float],
        sampleRate: Double
    ) -> (bassDB: Double, midDB: Double, highDB: Double) {
        let fftLen = sampleRate > 80_000 ? 16_384 : 8_192
        guard samples.count >= fftLen else {
            return (-120.0, -120.0, -120.0)
        }
        let hop = fftLen / 2
        let binHz = sampleRate / Double(fftLen)
        let half = fftLen / 2
        var bassSum = 0.0
        var midSum = 0.0
        var highSum = 0.0
        var framesCount = 0

        var win = [Float](repeating: 0, count: fftLen)
        for i in 0..<fftLen {
            win[i] = Float(0.5 * (1.0 - cos(2.0 * .pi * Double(i) / Double(fftLen - 1))))
        }

        var offset = 0
        var buf = [Float](repeating: 0, count: fftLen)
        while offset + fftLen <= samples.count {
            for i in 0..<fftLen {
                buf[i] = samples[offset + i] * win[i]
            }
            let spec = SweepGenerator.realFFT(buf, fftLength: fftLen)
            for k in 1..<half {
                let f = Double(k) * binHz
                let re = Double(spec.real[k])
                let im = Double(spec.imag[k])
                let p = re * re + im * im
                if f >= 40.0 && f <= 250.0 {
                    bassSum += p
                } else if f >= 400.0 && f <= 2_000.0 {
                    midSum += p
                } else if f >= 6_000.0 && f <= 16_000.0 {
                    highSum += p
                }
            }
            framesCount += 1
            offset += hop
        }

        let norm = max(1.0, Double(framesCount) * Double(fftLen) * Double(fftLen))
        let bassDB = 10.0 * log10(max(bassSum / norm, 1e-18))
        let midDB = 10.0 * log10(max(midSum / norm, 1e-18))
        let highDB = 10.0 * log10(max(highSum / norm, 1e-18))
        return (bassDB, midDB, highDB)
    }

    private static func makeErrorReport(
        iso: String,
        status: String,
        exitCode: Int32,
        outName: String,
        outSR: Double,
        inName: String,
        inSR: Double,
        waveformPath: String,
        dataPath: String,
        plotPath: String,
        note: String
    ) -> AudioEarReport {
        let failed = AudioEarGateStatus(passed: false, detail: note)
        return AudioEarReport(
            timestampISO8601: iso, status: status, exitCode: exitCode,
            outputDeviceName: outName, outputSampleRateHz: outSR,
            inputDeviceName: inName, inputSampleRateHz: inSR,
            idleMaxOutputPeak: 0, idleClippedSamples: 0, idleNonFiniteCount: 0,
            idleFormatErrorCount: 0, idleTotalBuffers: 0, gate1IdleNoFeedback: failed,
            refMaxOutputPeak: 0, refClippedSamples: 0, refNonFiniteCount: 0,
            refMaxSlewRate: 0, refFormatErrorCount: 0,
            micAmbientRMSDBFS: -120, micRefActiveRMSDBFS: -120, micRefActivePeakDBFS: -120,
            micRefCrestFactorDB: 0, micTransitionClickExcessDB: 0,
            gate2ReferenceAntiClipAndPop: failed,
            refABass40To250HzDB: -120, refAMid400To2kHzDB: -120, refAHigh6kTo16kHzDB: -120, refAHighVsBassDB: 0,
            refBBass40To250HzDB: -120, refBMid400To2kHzDB: -120, refBHigh6kTo16kHzDB: -120, refBHighVsBassDB: 0,
            solvedFilterSectionCount: 0, solvedMakeupGainDB: 0, primaryPeakHz: 0,
            sweepBassPeakDeltaDB: 0, sweepMidBandDriftDB: 0, refBassBandDeltaDB: 0, refMidBandDeltaDB: 0,
            gate3SpectralBalanceAndAB: failed,
            restartIdleMaxOutputPeak: 0, restartIdleClippedSamples: 0,
            restartPlayMaxOutputPeak: 0, restartPlayClippedSamples: 0,
            restartPlayMaxSlewRate: 0, restartPlayNonFiniteCount: 0,
            gate4TapRestartStability: failed,
            waveformRawPath: waveformPath, diagnosticDataPath: dataPath, diagnosticPlotPath: plotPath,
            note: note
        )
    }
}
