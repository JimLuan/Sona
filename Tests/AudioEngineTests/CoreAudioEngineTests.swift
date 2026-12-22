import AcousticDSP
import AudioEngine
import CoreAudio
import CRealtimeDSP
import Foundation
import Testing

@Suite("WP-2 CoreAudio Process Tap, Realtime DSP, Device Binding & Storage Tests")
struct CoreAudioEngineTests {

    // MARK: - 1. ProcessTapController & CoreAudioHelpers

    @Test("CATapDescription enforces mutedWhenTapped, private, exclusive, and self-PID exclusion")
    func tapDescriptionConfiguration() {
        let fakeSelfObj: AudioObjectID = 4242
        let targetUID = "BuiltInSpeakerDevice"
        let desc = ProcessTapController.buildTapDescription(
            excludingProcesses: [fakeSelfObj],
            targetOutputDeviceUID: targetUID
        )

        #expect(desc.name == "A3AcousticCalibratorTap")
        #expect(desc.isPrivate == true)
        #expect(desc.isExclusive == true)
        #expect(desc.muteBehavior == .mutedWhenTapped)
        #expect(desc.deviceUID == targetUID)
        #expect(desc.processes == [fakeSelfObj])
    }

    @Test("Private aggregate device dictionary pairs Tap input with target physical speaker")
    func aggregateDeviceDescriptionStructure() {
        let dict = ProcessTapController.buildAggregateDeviceDescription(
            targetOutputDeviceUID: "A3-USB-UID",
            tapUID: "TAP-UUID-1234"
        )
        let uid = dict[kAudioAggregateDeviceUIDKey] as? String
        #expect(uid?.hasPrefix(AudioEngineConstants.privateAggregateUIDPrefix) == true)
        #expect(dict[kAudioAggregateDeviceMainSubDeviceKey] as? String == "A3-USB-UID")
        #expect(dict[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect(dict[kAudioAggregateDeviceIsStackedKey] as? Bool == false)
        #expect(dict[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)

        let subDevices = dict[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
        let subTaps = dict[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        #expect(subDevices?.first?[kAudioSubDeviceUIDKey] as? String == "A3-USB-UID")
        #expect(subTaps?.first?[kAudioSubTapUIDKey] as? String == "TAP-UUID-1234")
    }

    @Test("ProcessTapController IOProc liveness guard passes when buffers advance and throws when stalled")
    func ioProcLivenessGuardrail() async throws {
        final class LockedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value: UInt64 = 0
            func next() -> UInt64 {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let counter = LockedCounter()
        try await ProcessTapController.verifyIOProcLiveness(
            baselineBuffers: 0,
            timeoutNanoseconds: 200_000_000,
            pollIntervalNanoseconds: 5_000_000,
            readBufferCount: {
                counter.next() >= 2 ? 3 : 0
            }
        )

        await #expect(throws: AudioEngineError.ioProcNotDeliveringCallbacks) {
            try await ProcessTapController.verifyIOProcLiveness(
                baselineBuffers: 5,
                timeoutNanoseconds: 40_000_000,
                pollIntervalNanoseconds: 5_000_000,
                readBufferCount: { 5 }
            )
        }
    }

    @Test("Float32 stream format validator accepts Float32 PCM and rejects non-Float32 formats")
    func float32StreamFormatValidation() throws {
        let validFloat32 = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        try CoreAudioHelpers.validateFloat32Format(validFloat32)

        let invalidInt16 = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        #expect(throws: AudioEngineError.unsupportedStreamFormat(
            formatID: kAudioFormatLinearPCM,
            formatFlags: invalidInt16.mFormatFlags,
            bitsPerChannel: 16
        )) {
            try CoreAudioHelpers.validateFloat32Format(invalidInt16)
        }
    }

    @Test("ProcessTapController fails cleanly on unknown device UID without lingering state")
    func processTapUnknownDeviceFailsCleanly() async throws {
        let engine = try RealtimeDSPEngine(sampleRate: 48_000)
        let controller = ProcessTapController(dspEngine: engine)
        let missingUID = "NON_EXISTENT_A3_DEVICE_\(UUID().uuidString)"

        await #expect(throws: AudioEngineError.deviceNotFound(uid: missingUID)) {
            try await controller.start(targetOutputDeviceUID: missingUID)
        }
        #expect(await controller.isRunning == false)
        #expect(await controller.activeDeviceUID == nil)
        #expect(await controller.healthSnapshot().isRunning == false)
    }

    @Test("CoreAudio HAL discovers real macOS audio devices and classifies mic transport types")
    func realCoreAudioDeviceDiscoveryAndClassification() async {
        let monitor = OutputDeviceMonitor()
        let outputs = await monitor.listOutputDevices()
        let inputs = await monitor.listInputDevices()

        #expect(!outputs.isEmpty || !inputs.isEmpty)
        for dev in outputs {
            #expect(dev.isOutput)
            #expect(dev.sampleRate > 0)
            #expect(!dev.uid.isEmpty)
        }

        #expect(
            CoreAudioHelpers.classifyMicSourceKind(
                transportType: kAudioDeviceTransportTypeContinuityCaptureWireless,
                name: "Jim 的 iPhone 麦克风"
            ) == .continuityCamera
        )
        #expect(
            CoreAudioHelpers.classifyMicSourceKind(
                transportType: kAudioDeviceTransportTypeContinuityCaptureWired,
                name: "iPhone"
            ) == .continuityCamera
        )
        #expect(
            CoreAudioHelpers.classifyMicSourceKind(
                transportType: kAudioDeviceTransportTypeBuiltIn,
                name: "MacBook Air Microphone"
            ) == .builtInMac
        )
        #expect(
            CoreAudioHelpers.classifyMicSourceKind(
                transportType: kAudioDeviceTransportTypeUSB,
                name: "UMIK-1"
            ) == .usbMeasurement
        )
    }

    // MARK: - 2. RealtimeDSPEngine

    @Test("RealtimeDSPEngine cuts target 80 Hz resonance while preserving 1000 Hz tone")
    func realtimeDSPBiquadFrequencySelectivity() throws {
        let sr = 48_000.0
        let engine = try RealtimeDSPEngine(sampleRate: sr)
        let preset = FilterPreset(
            intensity: .standard,
            sections: [BiquadSection(frequencyHz: 80.0, gainDB: -9.0, q: 5.0)],
            makeupGainDB: 0.0
        )

        #expect(engine.applyPreset(preset, sampleRate: sr))
        engine.setABMode(calibratedB: true)
        engine.setLoudnessAlign(enabled: false)

        let rms80 = measureSineGainDB(engine: engine, freqHz: 80.0, sampleRate: sr)
        let rms1000 = measureSineGainDB(engine: engine, freqHz: 1000.0, sampleRate: sr)

        #expect(abs(rms80 - (-9.0)) < 0.8)
        #expect(abs(rms1000) < 0.3)

        let snap = engine.readTelemetry()
        #expect(snap.publishedGeneration == 1)
        #expect(snap.consumedGeneration == 1)
    }

    @Test("RealtimeDSPEngine supports 3-tier hot-switching, loudness align toggle, and sample rate update")
    func realtimeDSPHotSwitchAndLoudnessAlign() throws {
        let sr = 48_000.0
        let engine = try RealtimeDSPEngine(sampleRate: sr)
        let gentle = FilterPreset(
            intensity: .gentle,
            sections: [BiquadSection(frequencyHz: 65.0, gainDB: -4.0, q: 4.0)],
            makeupGainDB: 1.5
        )
        let strong = FilterPreset(
            intensity: .strong,
            sections: [BiquadSection(frequencyHz: 65.0, gainDB: -10.0, q: 6.0)],
            makeupGainDB: 3.0
        )

        #expect(engine.applyPreset(gentle, sampleRate: sr))
        engine.setABMode(calibratedB: true)
        engine.setLoudnessAlign(enabled: true)

        let frames = 4096
        let dc = [Float](repeating: 0.25, count: frames)
        var outL = [Float](repeating: 0, count: frames)
        var outR = [Float](repeating: 0, count: frames)
        engine.processPlanar(inL: dc, inR: dc, outL: &outL, outR: &outR)
        let alignedLevel = outL[frames - 1]
        let expectedAligned = Float(0.25 * gentle.makeupGainLinear)
        #expect(abs(alignedLevel - expectedAligned) < 0.01)

        // Disable loudness align (required during B-state closed-loop verification sweep)
        engine.setLoudnessAlign(enabled: false)
        engine.processPlanar(inL: dc, inR: dc, outL: &outL, outR: &outR)
        #expect(abs(outL[frames - 1] - 0.25) < 0.01)

        // Hot-switch to strong preset and verify smooth click-free transition
        #expect(engine.applyPreset(strong, sampleRate: sr))
        engine.processPlanar(inL: dc, inR: dc, outL: &outL, outR: &outR)
        var maxStep: Float = 0
        for i in 1..<frames {
            maxStep = max(maxStep, abs(outL[i] - outL[i - 1]))
        }
        #expect(maxStep < 0.02)

        // Sample rate change recomputes and publishes a fresh filter bank
        let genBefore = engine.readTelemetry().publishedGeneration
        engine.updateSampleRate(96_000.0)
        #expect(engine.currentSampleRate() == 96_000.0)
        #expect(engine.readTelemetry().publishedGeneration == genBefore + 1)
    }

    @Test("RealtimeDSPEngine injection replaces Tap input and passes through Biquad in B mode")
    func realtimeDSPInjectionAndMultiChannel() throws {
        let engine = try RealtimeDSPEngine(sampleRate: 48_000)
        let preset = FilterPreset(
            intensity: .standard,
            sections: [BiquadSection(frequencyHz: 100.0, gainDB: -6.0, q: 3.0)],
            makeupGainDB: 0.0
        )
        #expect(engine.applyPreset(preset, sampleRate: 48_000))
        engine.setABMode(calibratedB: false)
        engine.setLoudnessAlign(enabled: false)

        let count = 2048 // 42.7 ms > 20 ms anti-pop ramp
        let injected = [Float](repeating: 0.35, count: count)
        let tapNoise = [Float](repeating: -0.8, count: count)
        var outL = [Float](repeating: 0, count: count)
        var outR = [Float](repeating: 0, count: count)

        engine.startInjection(samples: injected, channels: 1, loop: false)
        #expect(engine.readRawTelemetry().injectActive == 1)

        engine.processPlanar(inL: tapNoise, inR: tapNoise, outL: &outL, outR: &outR)
        // First sample starts smoothly near 0 (anti-pop ramp); steady-state tail reaches exact 0.35 replacing tapNoise
        #expect(abs(outL[0]) < 0.01)
        for sample in outL.suffix(512) {
            #expect(abs(sample - 0.35) < 1e-4)
        }
        #expect(engine.readRawTelemetry().maxSlewRate < 0.02)
        #expect(engine.readRawTelemetry().injectCompleted == 1)
        #expect(engine.readRawTelemetry().injectActive == 0)

        // Drain 20 ms injection fade-out back to Tap before verifying >2ch passthrough
        let drainSilence = [Float](repeating: 0, count: 1024)
        var drainOutL = [Float](repeating: 0, count: 1024)
        var drainOutR = [Float](repeating: 0, count: 1024)
        engine.processPlanar(inL: drainSilence, inR: drainSilence, outL: &drainOutL, outR: &drainOutR)

        // Verify >2 channel interleaved: channels 2 & 3 pass through unmodified
        let frameCount = 16
        var interleavedIn = [Float](repeating: 0, count: frameCount * 4)
        for f in 0..<frameCount {
            interleavedIn[f * 4 + 0] = 0.2
            interleavedIn[f * 4 + 1] = 0.2
            interleavedIn[f * 4 + 2] = 0.77
            interleavedIn[f * 4 + 3] = -0.66
        }
        var interleavedOut = [Float](repeating: 0, count: frameCount * 4)
        engine.processInterleaved(
            input: interleavedIn,
            output: &interleavedOut,
            frameCount: frameCount,
            inChannels: 4,
            outChannels: 4
        )
        #expect(abs(interleavedOut[(frameCount - 1) * 4 + 2] - 0.77) < 1e-5)
        #expect(abs(interleavedOut[(frameCount - 1) * 4 + 3] - (-0.66)) < 1e-5)
    }

    // MARK: - 3. OutputDeviceMonitor Auto-Binding

    @Test("OutputDeviceMonitor recognizes Rationale A3 and evaluates activate / bypass / disconnected")
    func outputDeviceAutoBindingRules() {
        #expect(OutputDeviceMonitor.isLikelyRationaleA3(deviceName: "理性派 A3 条形音箱"))
        #expect(OutputDeviceMonitor.isLikelyRationaleA3(deviceName: "Rationale A3 USB Audio"))
        #expect(!OutputDeviceMonitor.isLikelyRationaleA3(deviceName: "MacBook Air Speakers"))
        #expect(!OutputDeviceMonitor.isLikelyRationaleA3(deviceName: "AirPods Pro"))

        let a3 = AudioDeviceDescriptor(
            deviceID: 101,
            uid: "USB-A3-001",
            name: "理性派 A3",
            sampleRate: 48_000,
            channelCount: 2,
            isInput: false,
            isOutput: true,
            isDefault: true
        )
        let headphones = AudioDeviceDescriptor(
            deviceID: 102,
            uid: "BT-AIRPODS-002",
            name: "AirPods Pro",
            sampleRate: 48_000,
            channelCount: 2,
            isInput: false,
            isOutput: true,
            isDefault: false
        )
        let binding = OutputDeviceBinding(
            deviceUID: a3.uid,
            deviceName: a3.name,
            sampleRate: 48_000,
            autoEnableOnConnect: true
        )

        #expect(OutputDeviceMonitor.preferredA3Device(in: [headphones, a3]) == a3)

        // Case 1: default output is bound A3 -> activate
        #expect(
            OutputDeviceMonitor.evaluateAutoBinding(
                currentDefault: a3,
                availableOutputs: [a3, headphones],
                binding: binding
            ) == .activate(device: a3)
        )

        // Case 2: user switched to headphones while A3 still plugged in -> bypass
        let bypassDecision = OutputDeviceMonitor.evaluateAutoBinding(
            currentDefault: headphones,
            availableOutputs: [a3, headphones],
            binding: binding
        )
        if case .bypass(_, let current) = bypassDecision {
            #expect(current == headphones)
        } else {
            Issue.record("Expected bypass when switched to headphones, got \(bypassDecision)")
        }

        // Case 3: A3 unplugged -> disconnected
        #expect(
            OutputDeviceMonitor.evaluateAutoBinding(
                currentDefault: headphones,
                availableOutputs: [headphones],
                binding: binding
            ) == .disconnected(boundDeviceName: a3.name)
        )
    }

    // MARK: - 4. TCCSilenceMonitor (Red Team P1-2)

    @Test("TCCSilenceEvaluator triggers strictly when external audio plays AND >= 1.5s all-zero frames")
    func tccSilenceEvaluatorRedTeamP12() {
        var evaluator = TCCSilenceEvaluator(silenceThresholdSeconds: 1.5)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let zeroSnap1 = makeSnapshot(isRunning: true, total: 10, nonZero: 0, consecutiveZero: 10)
        let zeroSnap2 = makeSnapshot(isRunning: true, total: 120, nonZero: 0, consecutiveZero: 120)
        let zeroSnap3 = makeSnapshot(isRunning: true, total: 200, nonZero: 0, consecutiveZero: 200)
        let healthySnap = makeSnapshot(isRunning: true, total: 210, nonZero: 1, consecutiveZero: 0)

        // No external process playing -> must remain idle even after 5 seconds
        #expect(evaluator.evaluate(snapshot: zeroSnap1, externalPlaybackActive: false, now: t0) == .idle)
        #expect(evaluator.evaluate(snapshot: zeroSnap3, externalPlaybackActive: false, now: t0.addingTimeInterval(5.0)) == .idle)

        // External process playing, muted system -> must remain idle
        #expect(evaluator.evaluate(snapshot: zeroSnap1, externalPlaybackActive: true, isSystemMuted: true, now: t0) == .idle)
        #expect(evaluator.evaluate(snapshot: zeroSnap3, externalPlaybackActive: true, isSystemMuted: true, now: t0.addingTimeInterval(2.0)) == .idle)

        // External process playing, unmuted: < 1.5s stays idle, >= 1.5s triggers silenceRecoveryRequired
        #expect(evaluator.evaluate(snapshot: zeroSnap1, externalPlaybackActive: true, now: t0) == .idle)
        #expect(evaluator.evaluate(snapshot: zeroSnap2, externalPlaybackActive: true, now: t0.addingTimeInterval(1.0)) == .idle)
        #expect(evaluator.evaluate(snapshot: zeroSnap3, externalPlaybackActive: true, now: t0.addingTimeInterval(1.6)) == .silenceRecoveryRequired)

        // Non-zero audio arrives -> immediately recovers to healthy
        #expect(evaluator.evaluate(snapshot: healthySnap, externalPlaybackActive: true, now: t0.addingTimeInterval(2.0)) == .healthy)
    }

    @Test("TCCSilenceMonitor actor updates RealtimeDSPEngine tccSilenceDetected flag via pollOnce")
    func tccSilenceMonitorActorIntegration() async throws {
        let engine = try RealtimeDSPEngine(sampleRate: 48_000)
        engine.setRunningState(true)

        let clockBox = LockedDateBox(Date(timeIntervalSince1970: 5_000))
        let monitor = TCCSilenceMonitor(
            dspEngine: engine,
            silenceThresholdSeconds: 1.5,
            externalPlaybackProbe: { true },
            systemMuteProbe: { false },
            clock: { clockBox.now }
        )

        // Feed all-zero buffers through CRealtimeDSP
        let zeros = [Float](repeating: 0, count: 512)
        var outL = [Float](repeating: 0, count: 512)
        var outR = [Float](repeating: 0, count: 512)
        engine.processPlanar(inL: zeros, inR: zeros, outL: &outL, outR: &outR)

        #expect(await monitor.pollOnce() == .idle)
        #expect(engine.readTelemetry().tccSilenceDetected == false)

        clockBox.advance(by: 1.6)
        engine.processPlanar(inL: zeros, inR: zeros, outL: &outL, outR: &outR)

        #expect(await monitor.pollOnce() == .silenceRecoveryRequired)
        #expect(engine.readTelemetry().tccSilenceDetected == true)

        // Feed non-zero audio -> recovers cleanly
        let signal = [Float](repeating: 0.2, count: 512)
        engine.processPlanar(inL: signal, inR: signal, outL: &outL, outR: &outR)
        #expect(await monitor.pollOnce() == .healthy)
        #expect(engine.readTelemetry().tccSilenceDetected == false)
    }

    // MARK: - 5. ProfileStore & CleanUninstaller

    @Test("ProfileStore persists and clears CalibrationProfile under com.a3acoustic.calibrator")
    func profileStoreRoundTripAndClear() throws {
        #expect(AudioEngineConstants.bundleIdentifier == "com.a3acoustic.calibrator")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-profile-test-\(UUID().uuidString)", isDirectory: true)
        let suite = "com.a3acoustic.calibrator.test.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            cleanupTestUserDefaultsSuite(suite)
        }

        let store = ProfileStore(baseDirectoryURL: tempDir, userDefaultsSuiteName: suite)
        #expect(try store.loadProfile() == nil)

        let profile = makeSampleProfile()
        try store.saveProfile(profile)

        let loaded = try store.loadProfile()
        #expect(loaded?.id == profile.id)
        #expect(loaded?.deviceBinding.deviceUID == "USB-A3-UID")
        #expect(loaded?.selectedIntensity == .standard)

        let defaults = UserDefaults(suiteName: suite)
        #expect(defaults?.string(forKey: ProfileStore.DefaultsKey.boundDeviceUID) == "USB-A3-UID")

        try store.clearAllData()
        #expect(try store.loadProfile() == nil)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test("CleanUninstaller restores original audio and performs complete uninstall cleanup")
    func cleanUninstallerRestoreAndFullWipe() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-uninstall-test-\(UUID().uuidString)", isDirectory: true)
        let appSupport = root.appendingPathComponent("ApplicationSupport", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        let prefsPlist = root.appendingPathComponent("com.a3acoustic.calibrator.plist")
        let suite = "com.a3acoustic.calibrator.uninstall.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: root)
            cleanupTestUserDefaultsSuite(suite)
        }

        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: caches.appendingPathComponent("dummy.bin"))
        try Data("plist".utf8).write(to: prefsPlist)

        let store = ProfileStore(baseDirectoryURL: appSupport, userDefaultsSuiteName: suite)
        try store.saveProfile(makeSampleProfile())

        let engine = try RealtimeDSPEngine(sampleRate: 48_000)
        engine.setABMode(calibratedB: true)
        let fakeTap = FakeTapController(initiallyRunning: true)

        let uninstaller = CleanUninstaller(
            appSupportURL: appSupport,
            cachesURL: caches,
            preferencesPlistURL: prefsPlist,
            userDefaultsSuiteName: suite
        )

        // 1. One-click restore original audio
        try await uninstaller.restoreOriginalAudio(
            tapController: fakeTap,
            dspEngine: engine,
            profileStore: store
        )
        #expect(await fakeTap.isRunning == false)
        #expect(engine.readRawTelemetry().targetABMode == 0)
        #expect(try store.loadProfile()?.deviceBinding.autoEnableOnConnect == false)

        // 2. Full uninstall cleanup
        await fakeTap.simulateStart()
        let report = try await uninstaller.performFullUninstallCleanup(
            tapController: fakeTap,
            dspEngine: engine,
            profileStore: store
        )
        #expect(report.tapStopped == true)
        #expect(report.clearedUserDefaultsSuite == suite)
        #expect(!FileManager.default.fileExists(atPath: appSupport.path))
        #expect(!FileManager.default.fileExists(atPath: caches.path))
        #expect(!FileManager.default.fileExists(atPath: prefsPlist.path))
        #expect(try store.loadProfile() == nil)
    }

    // MARK: - Helpers

    private func cleanupTestUserDefaultsSuite(_ suiteName: String) {
        if let defaults = UserDefaults(suiteName: suiteName) {
            defaults.removePersistentDomain(forName: suiteName)
            defaults.synchronize()
        }
        if let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let plistURL = libraryURL
                .appendingPathComponent("Preferences", isDirectory: true)
                .appendingPathComponent("\(suiteName).plist")
            try? FileManager.default.removeItem(at: plistURL)
        }
    }

    private func measureSineGainDB(engine: RealtimeDSPEngine, freqHz: Double, sampleRate: Double) -> Double {
        let totalFrames = Int(sampleRate * 0.25)
        let settleFrames = Int(sampleRate * 0.12)
        var input = [Float](repeating: 0, count: totalFrames)
        for n in 0..<totalFrames {
            input[n] = 0.25 * Float(sin(2.0 * Double.pi * freqHz * Double(n) / sampleRate))
        }
        var outL = [Float](repeating: 0, count: totalFrames)
        var outR = [Float](repeating: 0, count: totalFrames)
        engine.processPlanar(inL: input, inR: input, outL: &outL, outR: &outR)

        var inEnergy = 0.0
        var outEnergy = 0.0
        for n in settleFrames..<totalFrames {
            inEnergy += Double(input[n] * input[n])
            outEnergy += Double(outL[n] * outL[n])
        }
        return 10.0 * log10(max(outEnergy, 1e-18) / max(inEnergy, 1e-18))
    }

    private func makeSnapshot(
        isRunning: Bool,
        total: UInt64,
        nonZero: UInt64,
        consecutiveZero: UInt64
    ) -> TapHealthSnapshot {
        TapHealthSnapshot(
            isRunning: isRunning,
            tccSilenceDetected: false,
            totalBuffers: total,
            nonZeroBuffers: nonZero,
            consecutiveZeroBuffers: consecutiveZero,
            inputPeak: nonZero > 0 ? 0.3 : 0.0,
            outputPeak: nonZero > 0 ? 0.3 : 0.0,
            publishedGeneration: 1,
            consumedGeneration: 1,
            sampleRate: 48_000
        )
    }

    private func makeSampleProfile() -> CalibrationProfile {
        let curve = FrequencyResponseCurve(frequenciesHz: [40, 80, 160, 1000], magnitudesDB: [0, 6, 1, 0])
        let report = ClosedLoopVerificationReport(
            H_A_center: curve,
            H_A_avg: curve,
            H_B_center: curve,
            H_B_est: curve,
            targetCurve: curve,
            primaryPeakFrequencyHz: 80,
            predictedPeakReductionDB: -6.0,
            effectivePeakReductionDB: -5.5,
            peakExcessBeforeDB: 6.0,
            peakExcessAfterDB: 0.5,
            stdDevBeforeDB: 3.0,
            stdDevAfterDB: 0.9,
            midHighDeltaDB: 0.1,
            smoothnessImprovementPercent: 70,
            convergedRounds: 1,
            verified: true
        )
        let preset = FilterPreset(
            intensity: .standard,
            sections: [BiquadSection(frequencyHz: 80, gainDB: -6.0, q: 4.5)],
            makeupGainDB: 1.0
        )
        return CalibrationProfile(
            deviceBinding: OutputDeviceBinding(
                deviceUID: "USB-A3-UID",
                deviceName: "理性派 A3",
                sampleRate: 48_000,
                autoEnableOnConnect: true
            ),
            selectedIntensity: .standard,
            presets: [.standard: preset],
            micSource: .continuityCamera,
            measurements: [
                MeasurementPoint(position: .center, curve: curve, snrDB: 30, psnrDB: 35, coherence20To300Hz: 0.95)
            ],
            verificationReport: report,
            loudnessAlignEnabled: true
        )
    }

    @Test("RealtimeDSPEngine skips redundant same-rate republish and serializes concurrent preset updates at 192 kHz")
    func realtimeDSPEngineConcurrentPublishAndSameRateSkip() async throws {
        let engine = try RealtimeDSPEngine(sampleRate: 192_000)
        let freqs = (0..<64).map { i in 20.0 * pow(1000.0, Double(i) / 63.0) }
        let mags = freqs.map { f in 8.0 * exp(-pow((f - 126.0) / 16.0, 2.0)) }
        let curve = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: mags)

        let gentle = PEQSolver.solve(response: curve, intensity: .gentle, sampleRate: 192_000).preset
        let strong = PEQSolver.solve(response: curve, intensity: .strong, sampleRate: 192_000).preset

        #expect(engine.applyPreset(gentle, sampleRate: 192_000))
        let gen1 = engine.readTelemetry().publishedGeneration
        #expect(gen1 > 0)

        // Calling updateSampleRate with the exact same sample rate must not spuriously republish
        engine.updateSampleRate(192_000)
        let telAfterSameSR = engine.readTelemetry()
        #expect(telAfterSameSR.publishedGeneration == gen1)

        // Concurrent applyPreset + updateSampleRate across multiple tasks must not race or produce NaN/clipping
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                let preset = (i % 2 == 0) ? gentle : strong
                group.addTask {
                    for _ in 0..<25 {
                        _ = engine.applyPreset(preset, sampleRate: 192_000)
                    }
                }
            }
            group.addTask {
                for rate in [48_000.0, 96_000.0, 192_000.0, 192_000.0] {
                    engine.updateSampleRate(rate)
                }
            }
        }

        engine.updateSampleRate(192_000)
        engine.setABMode(calibratedB: true)
        engine.resetStates()
        engine.resetTelemetry()

        let frames = 512
        let sine = (0..<frames).map { i -> Float in
            Float(0.25 * sin(2.0 * .pi * 126.0 * Double(i) / 192_000.0))
        }
        var outL = [Float](repeating: 0, count: frames)
        var outR = [Float](repeating: 0, count: frames)
        for _ in 0..<40 {
            engine.processPlanar(inL: sine, inR: sine, outL: &outL, outR: &outR)
        }
        let rawTel = engine.readRawTelemetry()
        #expect(rawTel.maxOutputPeak <= 0.85)
        #expect(rawTel.clippedSampleCount == 0)
        #expect(rawTel.nonFiniteCount == 0)
        #expect(rawTel.maxSlewRate <= 0.25)
    }

    @Test("ProcessTapController serializes concurrent start and stop calls without lingering state")
    func processTapControllerConcurrentStartStopSerialization() async throws {
        let engine = try RealtimeDSPEngine(sampleRate: 48_000)
        let controller = ProcessTapController(dspEngine: engine)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<6 {
                group.addTask {
                    if i % 2 == 0 {
                        try? await controller.start(targetOutputDeviceUID: "NON_EXISTENT_UID_\(i)")
                    } else {
                        await controller.stop()
                    }
                }
            }
        }

        let running = await controller.isRunning
        let uid = await controller.activeDeviceUID
        #expect(running == false)
        #expect(uid == nil)
    }
}

private final class LockedDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) {
        self.current = initial
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

private actor FakeTapController: ProcessTapControlling {
    var isRunning: Bool
    var activeDeviceUID: String?

    init(initiallyRunning: Bool) {
        self.isRunning = initiallyRunning
        self.activeDeviceUID = initiallyRunning ? "USB-A3-UID" : nil
    }

    func simulateStart() {
        isRunning = true
        activeDeviceUID = "USB-A3-UID"
    }

    func start(targetOutputDeviceUID: String) async throws {
        isRunning = true
        activeDeviceUID = targetOutputDeviceUID
    }

    func stop() async {
        isRunning = false
        activeDeviceUID = nil
    }

    func healthSnapshot() async -> TapHealthSnapshot {
        TapHealthSnapshot(
            isRunning: isRunning,
            tccSilenceDetected: false,
            totalBuffers: 0,
            nonZeroBuffers: 0,
            consecutiveZeroBuffers: 0,
            inputPeak: 0,
            outputPeak: 0,
            publishedGeneration: 0,
            consumedGeneration: 0,
            sampleRate: 48_000
        )
    }
}
