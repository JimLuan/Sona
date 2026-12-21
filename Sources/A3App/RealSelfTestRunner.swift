import AcousticDSP
import AudioEngine
import AVFoundation
import CoreAudio
import Foundation
import CryptoKit

public struct SelfTestDeviceInfo: Codable, Sendable {
    public let name: String
    public let uid: String
    public let sampleRate: Double
    public let channelCount: Int
    public let isDefault: Bool
}

public struct SelfTestDevicesReport: Codable, Sendable {
    public let status: String
    public let defaultOutput: SelfTestDeviceInfo?
    public let defaultInput: SelfTestDeviceInfo?
    public let outputDevices: [SelfTestDeviceInfo]
    public let inputDevices: [SelfTestDeviceInfo]
}

public struct SelfTestMicReport: Codable, Sendable {
    public let status: String
    public let authorizationStatus: String
    public let deviceName: String?
    public let deviceUID: String?
    public let sampleRate: Double?
    public let sampleCount: Int?
    public let rmsDBFS: Double?
    public let peakDBFS: Double?
    public let error: String?
}

public struct SelfTestTapReport: Codable, Sendable {
    public let status: String
    public let targetDeviceName: String?
    public let targetDeviceUID: String?
    public let effectiveSampleRate: Double?
    public let totalBuffers: UInt64?
    public let nonZeroBuffers: UInt64?
    public let injectLength: UInt64?
    public let injectCursor: UInt64?
    public let injectCompleted: Bool?
    public let outputPeak: Float?
    public let formatErrorCount: UInt64?
    public let stoppedCleanly: Bool?
    public let error: String?
}

public struct SelfTestLanMicReport: Codable, Sendable {
    public let status: String
    public let sessionURL: String?
    public let tlsHandshakeHTTPStatus: Int?
    public let uploadHTTPStatus: Int?
    public let sentSamples: Int?
    public let receivedSamples: Int?
    public let maxSampleError: Float?
    public let error: String?
}

public struct SelfTestHeterogeneousClosedLoopReport: Codable, Sendable {
    public let status: String
    public let playbackSampleRate: Double
    public let recordingSampleRate: Double
    public let sweepSamplesAtPlaybackRate: Int
    public let recordedSamplesAtMicRate: Int
    public let snrDB: Double
    public let psnrDB: Double
    public let coherence20To300Hz: Double
    public let solvedSectionCount: Int
    public let primaryPeakFrequencyHz: Double
    public let predictedCutDB: Double
    public let effectiveCutDB: Double
    public let peakExcessBeforeDB: Double
    public let peakExcessAfterDB: Double
    public let smoothnessImprovementPercent: Int
    public let verified: Bool
    public let dspConsumedGeneration: UInt32
    public let error: String?
}

public struct RealSelfTestReport: Codable, Sendable {
    public let timestampISO8601: String
    public let osVersion: String
    public let overallStatus: String
    public let exitCode: Int32
    public let devices: SelfTestDevicesReport
    public let localMicCapture: SelfTestMicReport
    public let processTap: SelfTestTapReport
    public let lanWebMic: SelfTestLanMicReport
    public let heterogeneousClosedLoop192kTo48k: SelfTestHeterogeneousClosedLoopReport
}

private final class SelfSignedTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

public enum RealSelfTestRunner {

    /// Runs a live LanWebMicServer over real TLS for external end-to-end verification
    /// (`scripts/verify_lan_mic_live.py`). Prints newline-delimited JSON events to stdout
    /// (`ready`, `received`, `error`) and exits cleanly on SIGTERM/SIGINT or after receiving
    /// the expected verification phases.
    public static func runLanMicServerForLiveVerification() -> Never {
        setbuf(stdout, nil)
        let semaphore = DispatchSemaphore(value: 0)

        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGTERM, SIG_IGN)
        sigTermSource.setEventHandler {
            semaphore.signal()
        }
        sigTermSource.resume()

        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        signal(SIGINT, SIG_IGN)
        sigIntSource.setEventHandler {
            semaphore.signal()
        }
        sigIntSource.resume()

        Task.detached(priority: .userInitiated) {
            let server = LanWebMicServer()
            do {
                let info = try await server.startSession()
                let readyPayload: [String: Any] = [
                    "event": "ready",
                    "url": info.url.absoluteString,
                    "token": info.token,
                    "pid": Int(ProcessInfo.processInfo.processIdentifier),
                ]
                if let data = try? JSONSerialization.data(withJSONObject: readyPayload),
                   let line = String(data: data, encoding: .utf8) {
                    print(line)
                    fflush(stdout)
                }

                // Wait sequentially for primary >= 1 MB sweep upload and post-disconnect recovery upload
                let phases: [LanMicPhase] = [.recordingCenter, .verifyingB]
                for phase in phases {
                    await server.setPhase(phase)
                    let buffer = try await server.receiveAudioBuffer(for: phase, timeoutSeconds: 45.0)
                    var rawBytes = Data(capacity: buffer.samples.count * 4)
                    for sample in buffer.samples {
                        var bits = sample.bitPattern.littleEndian
                        withUnsafeBytes(of: &bits) { rawBytes.append(contentsOf: $0) }
                    }
                    let digest = SHA256.hash(data: rawBytes)
                    let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
                    let recvPayload: [String: Any] = [
                        "event": "received",
                        "phase": phase.rawValue,
                        "samples": buffer.samples.count,
                        "sampleRate": buffer.sampleRate,
                        "sha256": sha256Hex,
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: recvPayload),
                       let line = String(data: data, encoding: .utf8) {
                        print(line)
                        fflush(stdout)
                    }
                }
                await server.stopSession()
                semaphore.signal()
            } catch {
                let errPayload: [String: Any] = [
                    "event": "error",
                    "error": error.localizedDescription,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: errPayload),
                   let line = String(data: data, encoding: .utf8) {
                    print(line)
                    fflush(stdout)
                }
                await server.stopSession()
                semaphore.signal()
            }
        }

        semaphore.wait()
        Foundation.exit(0)
    }

    public static func runAndExit() -> Never {
        let semaphore = DispatchSemaphore(value: 0)
        final class ExitCodeBox: @unchecked Sendable {
            var code: Int32 = 1
        }
        let exitBox = ExitCodeBox()

        Task.detached(priority: .userInitiated) {
            let report = await runAllChecks()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report),
               let json = String(data: data, encoding: .utf8) {
                FileHandle.standardOutput.write(Data((json + "\n").utf8))
            } else {
                FileHandle.standardOutput.write(Data("{\"overallStatus\":\"failed\",\"error\":\"json_encode_failed\"}\n".utf8))
            }
            exitBox.code = report.exitCode
            semaphore.signal()
        }

        semaphore.wait()
        Foundation.exit(exitBox.code)
    }

    public static func runAllChecks() async -> RealSelfTestReport {
        let devices = await checkDevices()
        let mic = await checkLocalMicCapture(defaultInput: devices.defaultInput)
        let tap = await checkProcessTap(defaultOutput: devices.defaultOutput)
        let lan = await checkLanWebMic()
        let dsp = checkHeterogeneousClosedLoop192kTo48k()

        let statuses = [devices.status, mic.status, tap.status, lan.status, dsp.status]
        let overallStatus: String
        let exitCode: Int32
        if statuses.contains("failed") {
            overallStatus = "failed"
            exitCode = 1
        } else if statuses.contains("tcc_blocked") {
            overallStatus = "tcc_blocked"
            exitCode = 2
        } else {
            overallStatus = "passed"
            exitCode = 0
        }

        let formatter = ISO8601DateFormatter()
        return RealSelfTestReport(
            timestampISO8601: formatter.string(from: Date()),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            overallStatus: overallStatus,
            exitCode: exitCode,
            devices: devices,
            localMicCapture: mic,
            processTap: tap,
            lanWebMic: lan,
            heterogeneousClosedLoop192kTo48k: dsp
        )
    }

    // MARK: - 1. Device Enumeration

    private static func checkDevices() async -> SelfTestDevicesReport {
        let monitor = OutputDeviceMonitor()
        let outputs = await monitor.listOutputDevices().map {
            SelfTestDeviceInfo(
                name: $0.name,
                uid: $0.uid,
                sampleRate: $0.sampleRate,
                channelCount: $0.channelCount,
                isDefault: $0.isDefault
            )
        }
        let inputs = LocalMicDeviceEnumerator.enumerateInputDevices().map {
            SelfTestDeviceInfo(
                name: $0.name,
                uid: $0.uid,
                sampleRate: $0.sampleRate,
                channelCount: $0.channelCount,
                isDefault: $0.isDefault
            )
        }
        let defOut = outputs.first(where: { $0.isDefault }) ?? outputs.first
        let defIn = inputs.first(where: { $0.isDefault }) ?? inputs.first
        let ok = defOut != nil && defIn != nil
        return SelfTestDevicesReport(
            status: ok ? "passed" : "failed",
            defaultOutput: defOut,
            defaultInput: defIn,
            outputDevices: outputs,
            inputDevices: inputs
        )
    }

    // MARK: - 2. Real LocalMicCapture (AudioQueue, decoupled from output DAC rate)

    private static func checkLocalMicCapture(defaultInput: SelfTestDeviceInfo?) async -> SelfTestMicReport {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        let authName: String
        switch auth {
        case .authorized: authName = "authorized"
        case .denied: authName = "denied"
        case .restricted: authName = "restricted"
        case .notDetermined: authName = "notDetermined"
        @unknown default: authName = "unknown"
        }

        guard auth == .authorized else {
            return SelfTestMicReport(
                status: "tcc_blocked",
                authorizationStatus: authName,
                deviceName: defaultInput?.name,
                deviceUID: defaultInput?.uid,
                sampleRate: defaultInput?.sampleRate,
                sampleCount: nil,
                rmsDBFS: nil,
                peakDBFS: nil,
                error: "Microphone TCC permission status is \(authName); refusing to fake capture success."
            )
        }

        guard let target = defaultInput,
              let descriptor = LocalMicDeviceEnumerator.findInputDevice(uid: target.uid) else {
            return SelfTestMicReport(
                status: "failed",
                authorizationStatus: authName,
                deviceName: defaultInput?.name,
                deviceUID: defaultInput?.uid,
                sampleRate: defaultInput?.sampleRate,
                sampleCount: nil,
                rmsDBFS: nil,
                peakDBFS: nil,
                error: "No default input device found."
            )
        }

        let capture = LocalMicCapture(descriptor: descriptor)
        do {
            let buffer = try await capture.record(durationSeconds: 0.4, phase: .noiseCheck)
            await capture.stop()
            let rms = SignalQualityGate.rmsDBFS(buffer.samples)
            let peak = SignalQualityGate.peakDBFS(buffer.samples)
            let expectedMin = Int(buffer.sampleRate * 0.35)
            let passed = buffer.samples.count >= expectedMin && buffer.sampleRate > 0
            return SelfTestMicReport(
                status: passed ? "passed" : "failed",
                authorizationStatus: authName,
                deviceName: descriptor.name,
                deviceUID: descriptor.uid,
                sampleRate: buffer.sampleRate,
                sampleCount: buffer.samples.count,
                rmsDBFS: rms,
                peakDBFS: peak,
                error: passed ? nil : "Captured sample count \(buffer.samples.count) below expected \(expectedMin)."
            )
        } catch {
            await capture.stop()
            return SelfTestMicReport(
                status: "failed",
                authorizationStatus: authName,
                deviceName: descriptor.name,
                deviceUID: descriptor.uid,
                sampleRate: descriptor.sampleRate,
                sampleCount: nil,
                rmsDBFS: nil,
                peakDBFS: nil,
                error: error.localizedDescription
            )
        }
    }

    // MARK: - 3. Real ProcessTapController + RealtimeDSPEngine injection check

    private static func checkProcessTap(defaultOutput: SelfTestDeviceInfo?) async -> SelfTestTapReport {
        guard let target = defaultOutput else {
            return SelfTestTapReport(
                status: "failed",
                targetDeviceName: nil,
                targetDeviceUID: nil,
                effectiveSampleRate: nil,
                totalBuffers: nil,
                nonZeroBuffers: nil,
                injectLength: nil,
                injectCursor: nil,
                injectCompleted: nil,
                outputPeak: nil,
                formatErrorCount: nil,
                stoppedCleanly: nil,
                error: "No default output device available."
            )
        }

        do {
            let dsp = try RealtimeDSPEngine(sampleRate: target.sampleRate)
            let tap = ProcessTapController(dspEngine: dsp)
            try await tap.start(targetOutputDeviceUID: target.uid)

            let activeSR = dsp.currentSampleRate()
            let durationSec = 0.35
            let frameCount = max(1, Int((durationSec * activeSR).rounded()))
            let amp = Float(pow(10.0, -36.0 / 20.0)) // quiet -36 dBFS verification tone
            var tone = [Float](repeating: 0, count: frameCount)
            for i in 0..<frameCount {
                tone[i] = amp * sin(Float(2.0 * Double.pi * 1_000.0 * Double(i) / activeSR))
            }

            dsp.setABMode(calibratedB: false)
            dsp.setLoudnessAlign(enabled: false)
            dsp.startInjection(samples: tone, channels: 1, loop: false)

            try? await Task.sleep(nanoseconds: 500_000_000)
            let raw = dsp.readRawTelemetry()
            dsp.stopInjection()
            await tap.stop()
            let stoppedCleanly = !(await tap.isRunning)

            let passed = raw.totalBuffers > 0
                && raw.injectCursor > 0
                && raw.formatErrorCount == 0
                && stoppedCleanly
            return SelfTestTapReport(
                status: passed ? "passed" : "failed",
                targetDeviceName: target.name,
                targetDeviceUID: target.uid,
                effectiveSampleRate: activeSR,
                totalBuffers: raw.totalBuffers,
                nonZeroBuffers: raw.nonZeroBuffers,
                injectLength: raw.injectLength,
                injectCursor: raw.injectCursor,
                injectCompleted: raw.injectCompleted != 0,
                outputPeak: raw.outputPeak,
                formatErrorCount: UInt64(raw.formatErrorCount),
                stoppedCleanly: stoppedCleanly,
                error: passed ? nil : "Tap started but injected frames did not flow cleanly (buffers=\(raw.totalBuffers), cursor=\(raw.injectCursor), fmtErr=\(raw.formatErrorCount))."
            )
        } catch let audioErr as AudioEngineError {
            let isTCC: Bool
            switch audioErr {
            case .processTapCreationFailed(let st) where st == 2003329396 || st == -50 || st == 1852797029:
                isTCC = true
            default:
                isTCC = false
            }
            return SelfTestTapReport(
                status: isTCC ? "tcc_blocked" : "failed",
                targetDeviceName: target.name,
                targetDeviceUID: target.uid,
                effectiveSampleRate: target.sampleRate,
                totalBuffers: nil,
                nonZeroBuffers: nil,
                injectLength: nil,
                injectCursor: nil,
                injectCompleted: nil,
                outputPeak: nil,
                formatErrorCount: nil,
                stoppedCleanly: true,
                error: audioErr.localizedDescription
            )
        } catch {
            return SelfTestTapReport(
                status: "failed",
                targetDeviceName: target.name,
                targetDeviceUID: target.uid,
                effectiveSampleRate: target.sampleRate,
                totalBuffers: nil,
                nonZeroBuffers: nil,
                injectLength: nil,
                injectCursor: nil,
                injectCompleted: nil,
                outputPeak: nil,
                formatErrorCount: nil,
                stoppedCleanly: true,
                error: error.localizedDescription
            )
        }
    }

    // MARK: - 4. Real LanWebMicServer TLS Handshake + PCM Upload

    private static func checkLanWebMic() async -> SelfTestLanMicReport {
        let server = LanWebMicServer()
        do {
            let info = try await server.startSession()
            await server.setPhase(.noiseCheck, durationSeconds: 1.0)

            let delegate = SelfSignedTrustDelegate()
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 5.0
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            // 1. HTTPS GET /?t=<token>
            let (htmlData, getResp) = try await session.data(from: info.url)
            let getStatus = (getResp as? HTTPURLResponse)?.statusCode ?? -1
            guard getStatus == 200, !htmlData.isEmpty else {
                await server.stopSession()
                return SelfTestLanMicReport(
                    status: "failed",
                    sessionURL: info.url.absoluteString,
                    tlsHandshakeHTTPStatus: getStatus,
                    uploadHTTPStatus: nil,
                    sentSamples: nil,
                    receivedSamples: nil,
                    maxSampleError: nil,
                    error: "TLS GET handshake returned status \(getStatus)."
                )
            }

            // 2. HTTPS POST /api/audio?t=<token>&phase=noiseCheck&sr=48000
            let sampleCount = 1024
            let sent: [Float] = (0..<sampleCount).map { i in
                0.25 * sin(Float(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
            }
            var payload = Data(capacity: sampleCount * 4)
            for s in sent {
                var bits = s.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { payload.append(contentsOf: $0) }
            }

            var comps = URLComponents(url: info.url, resolvingAgainstBaseURL: false)!
            comps.path = "/api/audio"
            comps.queryItems = [
                URLQueryItem(name: "t", value: info.token),
                URLQueryItem(name: "phase", value: LanMicPhase.noiseCheck.rawValue),
                URLQueryItem(name: "sr", value: "48000"),
            ]
            var req = URLRequest(url: comps.url!)
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = payload

            let receiveTask = Task {
                try await server.receiveAudioBuffer(for: .noiseCheck, timeoutSeconds: 5.0)
            }
            let (_, postResp) = try await session.data(for: req)
            let postStatus = (postResp as? HTTPURLResponse)?.statusCode ?? -1
            let received = try await receiveTask.value
            await server.stopSession()

            var maxErr: Float = 0.0
            if received.samples.count == sampleCount {
                for i in 0..<sampleCount {
                    maxErr = max(maxErr, abs(received.samples[i] - sent[i]))
                }
            } else {
                maxErr = 1.0
            }

            let passed = postStatus == 200 && received.samples.count == sampleCount && maxErr < 1e-5
            return SelfTestLanMicReport(
                status: passed ? "passed" : "failed",
                sessionURL: info.url.absoluteString,
                tlsHandshakeHTTPStatus: getStatus,
                uploadHTTPStatus: postStatus,
                sentSamples: sampleCount,
                receivedSamples: received.samples.count,
                maxSampleError: maxErr,
                error: passed ? nil : "Upload mismatch (status=\(postStatus), count=\(received.samples.count), err=\(maxErr))."
            )
        } catch {
            await server.stopSession()
            return SelfTestLanMicReport(
                status: "failed",
                sessionURL: nil,
                tlsHandshakeHTTPStatus: nil,
                uploadHTTPStatus: nil,
                sentSamples: nil,
                receivedSamples: nil,
                maxSampleError: nil,
                error: error.localizedDescription
            )
        }
    }

    // MARK: - 5. Real 192 kHz -> 48 kHz Heterogeneous Closed-Loop Acoustic Solve

    private static func checkHeterogeneousClosedLoop192kTo48k() -> SelfTestHeterogeneousClosedLoopReport {
        let playbackSR = 192_000.0
        let micSR = 48_000.0
        let analyzer = DefaultCalibrationAcousticAnalyzer()

        do {
            let dsp = try RealtimeDSPEngine(sampleRate: playbackSR)
            let sweep192k = analyzer.generateMeasurementSweep(sampleRate: playbackSR)

            // Synthetic room with +10 dB standing-wave peak at 68 Hz (Q = 4.0) simulated at 192 kHz.
            let roomPeak = RealtimeDSPEngine.computePeakingBiquad(
                frequencyHz: 68.0,
                gainDB: 10.0,
                q: 4.0,
                sampleRate: playbackSR
            )

            func simulatePlaybackAndMicRecord(calibratedB: Bool, preset: FilterPreset?) -> CapturedAudioBuffer {
                dsp.resetStates()
                if let preset {
                    _ = dsp.applyPreset(preset, sampleRate: playbackSR)
                }
                dsp.setLoudnessAlign(enabled: false)
                dsp.setABMode(calibratedB: calibratedB)

                // Prepend 0.05s silence + sweep192k + 0.35s tail at 192 kHz so abFade finishes before sweep.
                let leadPad = Int(0.05 * playbackSR)
                let tailPad = Int(0.35 * playbackSR)
                let totalFrames = leadPad + sweep192k.count + tailPad
                var inL = [Float](repeating: 0, count: totalFrames)
                for i in 0..<sweep192k.count {
                    inL[leadPad + i] = sweep192k[i]
                }
                var outL = [Float](repeating: 0, count: totalFrames)
                var outR = [Float](repeating: 0, count: totalFrames)
                dsp.processPlanar(inL: inL, inR: inL, outL: &outL, outR: &outR)

                // Pass real CRealtimeDSP output through the simulated 68 Hz room standing wave at 192 kHz.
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

                // Decimate 4:1 from 192 kHz to 48 kHz (with simple 4-tap box anti-alias filter) to simulate 48 kHz mic.
                let micFrames = totalFrames / 4
                var micSamples = [Float](repeating: 0, count: micFrames)
                for i in 0..<micFrames {
                    let base = i * 4
                    micSamples[i] = 0.25 * (roomOut[base] + roomOut[base + 1] + roomOut[base + 2] + roomOut[base + 3])
                }
                return CapturedAudioBuffer(
                    samples: micSamples,
                    sampleRate: micSR,
                    sourceKind: .usbMeasurement,
                    compensationApplied: false
                )
            }

            // A-state capture (192 kHz playback -> 48 kHz recording)
            let bufA = simulatePlaybackAndMicRecord(calibratedB: false, preset: nil)
            let pointA = analyzer.analyzeSweepCapture(bufA, position: .center)
            let target = analyzer.computeTargetCurve(from: pointA.curve)
            let presets = analyzer.solveInitialPresets(averagedCurve: pointA.curve, targetCurve: target)
            let solvedPreset = presets[.standard] ?? FilterPreset(intensity: .standard, sections: [], makeupGainDB: 0.0)

            // B-state capture (real CRealtimeDSP at 192 kHz applying solvedPreset -> 48 kHz recording)
            let bufB = simulatePlaybackAndMicRecord(calibratedB: true, preset: solvedPreset)
            let pointB = analyzer.analyzeSweepCapture(bufB, position: .center)
            let outcome = analyzer.evaluateAndRefineClosedLoop(
                H_A_center: pointA.curve,
                H_A_avg: pointA.curve,
                H_B_center: pointB.curve,
                targetCurve: target,
                currentPreset: solvedPreset,
                round: 1,
                maxRounds: 2
            )

            let telemetry = dsp.readRawTelemetry()
            let passed = pointA.snrDB >= A3Constants.minSNR20To300HzDB
                && pointA.coherence20To300Hz >= A3Constants.minCoherence20To300Hz
                && !solvedPreset.sections.isEmpty
                && outcome.report.verified
                && outcome.report.effectivePeakReductionDB <= -1.5
                && outcome.report.peakExcessAfterDB < outcome.report.peakExcessBeforeDB
                && telemetry.consumedGeneration > 0

            return SelfTestHeterogeneousClosedLoopReport(
                status: passed ? "passed" : "failed",
                playbackSampleRate: playbackSR,
                recordingSampleRate: micSR,
                sweepSamplesAtPlaybackRate: sweep192k.count,
                recordedSamplesAtMicRate: bufA.samples.count,
                snrDB: pointA.snrDB,
                psnrDB: pointA.psnrDB,
                coherence20To300Hz: pointA.coherence20To300Hz,
                solvedSectionCount: solvedPreset.sections.count,
                primaryPeakFrequencyHz: outcome.report.primaryPeakFrequencyHz,
                predictedCutDB: outcome.report.predictedPeakReductionDB,
                effectiveCutDB: outcome.report.effectivePeakReductionDB,
                peakExcessBeforeDB: outcome.report.peakExcessBeforeDB,
                peakExcessAfterDB: outcome.report.peakExcessAfterDB,
                smoothnessImprovementPercent: outcome.report.smoothnessImprovementPercent,
                verified: outcome.report.verified,
                dspConsumedGeneration: telemetry.consumedGeneration,
                error: passed ? nil : (outcome.report.failureReason ?? "Heterogeneous 192kHz->48kHz closed-loop check did not meet verification thresholds.")
            )
        } catch {
            return SelfTestHeterogeneousClosedLoopReport(
                status: "failed",
                playbackSampleRate: playbackSR,
                recordingSampleRate: micSR,
                sweepSamplesAtPlaybackRate: 0,
                recordedSamplesAtMicRate: 0,
                snrDB: 0,
                psnrDB: 0,
                coherence20To300Hz: 0,
                solvedSectionCount: 0,
                primaryPeakFrequencyHz: 0,
                predictedCutDB: 0,
                effectiveCutDB: 0,
                peakExcessBeforeDB: 0,
                peakExcessAfterDB: 0,
                smoothnessImprovementPercent: 0,
                verified: false,
                dspConsumedGeneration: 0,
                error: error.localizedDescription
            )
        }
    }
}
