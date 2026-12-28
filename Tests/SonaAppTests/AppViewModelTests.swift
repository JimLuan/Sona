import AcousticDSP
import AudioEngine
import Foundation
import Testing
@testable import SonaApp

// MARK: - Protocol Mocks (Strict Swift 6 Sendable)

private final class MockDSPController: RealtimeDSPControlling, @unchecked Sendable {
    private let lock = NSLock()
    var lastSampleRate: Double?
    var appliedPresets: [FilterPreset] = []
    var abModes: [Bool] = []
    var loudnessAlignHistory: [Bool] = []
    var injectionStartedCount = 0
    var injectionStoppedCount = 0
    var lastInjectedSampleCount = 0

    func updateSampleRate(_ sampleRate: Double) {
        lock.withLock { lastSampleRate = sampleRate }
    }

    @discardableResult
    func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool {
        lock.withLock {
            appliedPresets.append(preset)
            lastSampleRate = sampleRate
            return true
        }
    }

    func setABMode(calibratedB: Bool) {
        lock.withLock { abModes.append(calibratedB) }
    }

    func setLoudnessAlign(enabled: Bool) {
        lock.withLock { loudnessAlignHistory.append(enabled) }
    }

    func startInjection(samples: [Float], channels: Int, loop: Bool) {
        lock.withLock {
            injectionStartedCount += 1
            lastInjectedSampleCount = samples.count
        }
    }

    func stopInjection() {
        lock.withLock { injectionStoppedCount += 1 }
    }

    func readTelemetry() -> TapHealthSnapshot {
        TapHealthSnapshot(
            isRunning: true,
            tccSilenceDetected: false,
            totalBuffers: 100,
            nonZeroBuffers: 100,
            consecutiveZeroBuffers: 0,
            inputPeak: 0.4,
            outputPeak: 0.35,
            publishedGeneration: 1,
            consumedGeneration: 1,
            sampleRate: 48_000
        )
    }

    func resetStates() {}
}

private actor MockTapController: ProcessTapControlling {
    var running = false
    var uid: String?
    var startCount = 0
    var stopCount = 0
    var simulatedSilence = false

    var isRunning: Bool { running }
    var activeDeviceUID: String? { uid }

    func setSimulatedSilence(_ value: Bool) {
        simulatedSilence = value
    }

    func start(targetOutputDeviceUID: String) async throws {
        running = true
        uid = targetOutputDeviceUID
        startCount += 1
    }

    func stop() async {
        running = false
        stopCount += 1
    }

    func healthSnapshot() async -> TapHealthSnapshot {
        TapHealthSnapshot(
            isRunning: running,
            tccSilenceDetected: simulatedSilence,
            totalBuffers: 50,
            nonZeroBuffers: simulatedSilence ? 0 : 50,
            consecutiveZeroBuffers: simulatedSilence ? 50 : 0,
            inputPeak: simulatedSilence ? 0.0 : 0.3,
            outputPeak: simulatedSilence ? 0.0 : 0.25,
            publishedGeneration: 1,
            consumedGeneration: 1,
            sampleRate: 48_000
        )
    }
}

private final class MockDeviceMonitor: OutputDeviceMonitoring, @unchecked Sendable {
    var outputs: [AudioDeviceDescriptor]
    var inputs: [AudioDeviceDescriptor]
    var defaultOutput: AudioDeviceDescriptor?

    init(
        outputs: [AudioDeviceDescriptor] = [
            A3SampleAcousticFixtures.sampleSpeaker,
            A3SampleAcousticFixtures.sampleBuiltInSpeaker,
        ],
        inputs: [AudioDeviceDescriptor] = [
            A3SampleAcousticFixtures.sampleIPhoneMic,
            A3SampleAcousticFixtures.sampleBuiltInMic,
        ],
        defaultOutput: AudioDeviceDescriptor? = A3SampleAcousticFixtures.sampleSpeaker
    ) {
        self.outputs = outputs
        self.inputs = inputs
        self.defaultOutput = defaultOutput
    }

    func listOutputDevices() async -> [AudioDeviceDescriptor] { outputs }
    func listInputDevices() async -> [AudioDeviceDescriptor] { inputs }
    func defaultOutputDevice() async -> AudioDeviceDescriptor? { defaultOutput }
    func deviceChangesStream() -> AsyncStream<AudioDeviceDescriptor?> {
        AsyncStream { continuation in continuation.finish() }
    }
}

private final class MockProfileStore: ProfileStoring, @unchecked Sendable {
    private let lock = NSLock()
    var stored: CalibrationProfile?
    var clearCount = 0

    init(initial: CalibrationProfile? = nil) {
        self.stored = initial
    }

    func loadProfile() throws -> CalibrationProfile? {
        lock.withLock { stored }
    }

    func saveProfile(_ profile: CalibrationProfile) throws {
        lock.withLock { stored = profile }
    }

    func clearAllData() throws {
        lock.withLock {
            stored = nil
            clearCount += 1
        }
    }
}

private final class MockCaptureProvider: AudioCaptureProvider, @unchecked Sendable {
    let sourceKind: MicSourceKind
    let displayName: String

    init(sourceKind: MicSourceKind) {
        self.sourceKind = sourceKind
        self.displayName = sourceKind.displayName
    }

    func prepare() async throws {}
    func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
        CapturedAudioBuffer(samples: [Float](repeating: 0.01, count: 4800), sampleRate: 48_000, sourceKind: sourceKind)
    }
    func currentInputLevelDBFS() async -> Double { -35.0 }
    func stop() async {}
}

private final class MockOrchestrator: CalibrationOrchestrating, @unchecked Sendable {
    var envCheckPassed = true
    var envIssue: AudioEnvironmentIssue?
    var capturedPositions: [MeasurementPosition] = []
    var verifySuccess = true

    var progressStream: AsyncStream<CalibrationProgressEvent> {
        AsyncStream { $0.finish() }
    }

    func runEnvironmentCheck(mic: any AudioCaptureProvider) async throws -> EnvironmentCheckResult {
        EnvironmentCheckResult(
            noiseFloorDBFS: envCheckPassed ? -54.0 : -28.0,
            playbackPeakDBFS: -18.0,
            issue: envCheckPassed ? nil : (envIssue ?? .tooNoisy),
            passed: envCheckPassed
        )
    }

    func capturePoint(
        _ position: MeasurementPosition,
        mic: any AudioCaptureProvider
    ) async throws -> MeasurementPoint {
        capturedPositions.append(position)
        let sample = A3SampleAcousticFixtures.makeSampleProfile()
        return MeasurementPoint(
            position: position,
            curve: sample.verificationReport.H_A_avg,
            snrDB: 28.0,
            psnrDB: 35.0,
            coherence20To300Hz: 0.94
        )
    }

    func runClosedLoopCalibration(
        points: [MeasurementPoint],
        mic: any AudioCaptureProvider,
        targetDevice: OutputDeviceBinding,
        intensity: CalibrationIntensity
    ) async throws -> CalibrationProfile {
        var profile = A3SampleAcousticFixtures.makeSampleProfile(intensity: intensity)
        profile.deviceBinding = targetDevice
        if !verifySuccess {
            let r = profile.verificationReport
            profile.verificationReport = ClosedLoopVerificationReport(
                H_A_center: r.H_A_center,
                H_A_avg: r.H_A_avg,
                H_B_center: r.H_B_center,
                H_B_est: r.H_B_est,
                targetCurve: r.targetCurve,
                primaryPeakFrequencyHz: r.primaryPeakFrequencyHz,
                predictedPeakReductionDB: r.predictedPeakReductionDB,
                effectivePeakReductionDB: 0.0,
                peakExcessBeforeDB: r.peakExcessBeforeDB,
                peakExcessAfterDB: r.peakExcessBeforeDB,
                stdDevBeforeDB: r.stdDevBeforeDB,
                stdDevAfterDB: r.stdDevBeforeDB,
                midHighDeltaDB: 0.0,
                smoothnessImprovementPercent: 0,
                flatRoomBypass: false,
                convergedRounds: 1,
                verified: false,
                failureReason: "loopback_mismatch"
            )
        }
        return profile
    }

    func cancel() async {}
}

// MARK: - Swift Testing Suite

@Suite("AppViewModel State Machine & Controls")
@MainActor
struct AppViewModelTests {
    @Test("Bootstrap enters emptyUncalibrated when permissions granted and no saved profile")
    func bootstrapEntersEmptyUncalibrated() async {
        let store = MockProfileStore(initial: nil)
        let monitor = MockDeviceMonitor()
        let vm = AppViewModel(
            deviceMonitor: monitor,
            profileStore: store,
            launchConfig: SnapshotLaunchConfig(),
            audioCaptureGranted: true,
            microphoneGranted: true
        )

        await vm.bootstrap()

        #expect(vm.appState == .emptyUncalibrated)
        #expect(vm.activeProfile == nil)
        #expect(vm.currentOutputDevice?.uid == A3SampleAcousticFixtures.sampleSpeaker.uid)
    }

    @Test("Onboarding permissions and S0b silent tap recovery flow")
    func onboardingAndSilentTapRecovery() async {
        let tap = MockTapController()
        let store = MockProfileStore(initial: nil)
        let vm = AppViewModel(
            tapController: tap,
            deviceMonitor: MockDeviceMonitor(),
            profileStore: store,
            launchConfig: SnapshotLaunchConfig(),
            audioCaptureGranted: false,
            microphoneGranted: false
        )

        await vm.bootstrap()
        #expect(vm.appState == .onboardingPermissions)
        #expect(!vm.isOnboardingReady)

        // Skipping Mac mic while system audio capture is still ungranted keeps onboarding blocked
        vm.skipMacMicrophoneForPhone()
        #expect(vm.skippedMacMicrophoneForPhone)
        #expect(!vm.isOnboardingReady)
        #expect(vm.appState == .onboardingPermissions)

        // Once system audio capture is granted, onboarding completes immediately without needing Mac mic
        await vm.requestAudioCapturePermission()
        #expect(vm.isOnboardingReady)
        #expect(vm.appState == .emptyUncalibrated)

        // Trigger S0b silent tap recovery
        await tap.setSimulatedSilence(true)
        let silentHealth = await tap.healthSnapshot()
        vm.handleTapHealthUpdate(silentHealth)
        #expect(vm.appState == .silentTapRecovery)

        // Recheck while still silent keeps S0b
        await vm.recheckSilentTapRecovery()
        #expect(vm.appState == .silentTapRecovery)

        // Grant TCC -> non-zero frames -> recovers cleanly
        await tap.setSimulatedSilence(false)
        await vm.recheckSilentTapRecovery()
        #expect(vm.appState == .emptyUncalibrated)
    }

    @Test("Output device disconnect bypasses DSP & stops Tap; reconnect restores calibration")
    func deviceDisconnectAndReconnect() async {
        let dsp = MockDSPController()
        let tap = MockTapController()
        let saved = A3SampleAcousticFixtures.makeSampleProfile()
        let store = MockProfileStore(initial: saved)
        let monitor = MockDeviceMonitor(defaultOutput: A3SampleAcousticFixtures.sampleSpeaker)

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: monitor,
            profileStore: store,
            launchConfig: SnapshotLaunchConfig(),
            audioCaptureGranted: true,
            microphoneGranted: true
        )

        await vm.bootstrap()
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))

        // Switch away to uncalibrated MacBook Speakers -> bypasses DSP, stops Tap, enters emptyUncalibrated
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleBuiltInSpeaker)
        #expect(vm.appState == .emptyUncalibrated)
        #expect(vm.activeProfile == nil)
        #expect(!vm.isCalibratedB)
        #expect(dsp.abModes.last == false)
        let stopCountAfterDisconnect = await tap.stopCount
        #expect(stopCountAfterDisconnect >= 1)

        // Reconnect calibrated speaker -> restarts Tap & restores its saved profile automatically
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleSpeaker)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(vm.activeProfile?.deviceBinding.deviceUID == A3SampleAcousticFixtures.sampleSpeaker.uid)
        let startCountAfterReconnect = await tap.startCount
        #expect(startCountAfterReconnect >= 2)
    }

    @Test("Closed-loop wizard completes 3 points, verifies B-state, and persists profile")
    func closedLoopWizardCompletes() async {
        let dsp = MockDSPController()
        let store = MockProfileStore(initial: nil)
        let orchestrator = MockOrchestrator()
        let monitor = MockDeviceMonitor()

        let vm = AppViewModel(
            dspController: dsp,
            deviceMonitor: monitor,
            profileStore: store,
            orchestrator: orchestrator,
            captureProviderFactory: { kind, _ in MockCaptureProvider(sourceKind: kind) },
            launchConfig: SnapshotLaunchConfig(),
            audioCaptureGranted: true,
            microphoneGranted: true
        )

        await vm.bootstrap()
        await vm.startWizard()
        #expect(vm.selectedMicSource == .continuityCamera)
        #expect(vm.appState == .wizard(step: .selectMic, issue: nil))

        await vm.beginEnvironmentCheck()
        #expect(vm.appState == .wizard(step: .measuringPoint(.center), issue: nil))

        await vm.measureCurrentPoint()
        #expect(vm.appState == .wizard(step: .measuringPoint(.left), issue: nil))

        await vm.measureCurrentPoint()
        #expect(vm.appState == .wizard(step: .measuringPoint(.right), issue: nil))

        await vm.measureCurrentPoint()
        #expect(orchestrator.capturedPositions == [.center, .left, .right])
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(vm.activeProfile != nil)
        #expect(store.stored != nil)
        #expect(dsp.abModes.last == true)
    }

    @Test("A/B toggle, 3-tier intensity switching, reference bass track, and full uninstall")
    func abToggleThreeTiersAndFullUninstall() async {
        let dsp = MockDSPController()
        let tap = MockTapController()
        let saved = A3SampleAcousticFixtures.makeSampleProfile()
        let store = MockProfileStore(initial: saved)

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: MockDeviceMonitor(),
            profileStore: store,
            launchConfig: SnapshotLaunchConfig(),
            audioCaptureGranted: true,
            microphoneGranted: true
        )

        await vm.bootstrap()
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))

        vm.setIntensity(.gentle)
        #expect(vm.selectedIntensity == .gentle)
        #expect(dsp.appliedPresets.last?.intensity == .gentle)

        vm.setIntensity(.strong)
        #expect(vm.selectedIntensity == .strong)
        #expect(dsp.appliedPresets.last?.intensity == .strong)

        vm.setABMode(calibratedB: false)
        #expect(vm.appState == .bypassedOriginal)
        #expect(dsp.abModes.last == false)

        vm.setABMode(calibratedB: true)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .strong))
        #expect(dsp.abModes.last == true)

        await vm.toggleReferenceTrackAsync()
        #expect(vm.isPlayingReferenceTrack)
        #expect(dsp.injectionStartedCount == 1)
        #expect(dsp.lastInjectedSampleCount > 48_000)

        vm.toggleReferenceTrack()
        #expect(!vm.isPlayingReferenceTrack)
        #expect(dsp.injectionStoppedCount == 1)

        await vm.performFullUninstall(recycleAppBundle: false)
        #expect(store.clearCount == 1)
        #expect(vm.activeProfile == nil)
        #expect(vm.appState == .emptyUncalibrated)
        #expect(vm.uninstallStatusMessage != nil)
    }

    @Test("Snapshot launch config parses CLI flags and initializes deterministic states")
    func snapshotLaunchConfigParsing() {
        let cfg = SnapshotLaunchConfig.parse(arguments: [
            "Sona",
            "--snapshot-state", "menubar-popover",
            "--snapshot-appearance", "dark",
        ])
        #expect(cfg.state == .menubarPopover)
        #expect(cfg.appearance == .dark)
        #expect(cfg.shouldAutoShowMenuBarPopover)

        let vmPro = AppViewModel(launchConfig: SnapshotLaunchConfig(state: .activeABPro, appearance: .light))
        #expect(vmPro.showProCurveDetails)
        #expect(vmPro.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))

        let vmQR = AppViewModel(launchConfig: SnapshotLaunchConfig(state: .wizardQR, appearance: .dark))
        #expect(vmQR.selectedMicSource == .lanPhoneWeb)
        #expect(vmQR.lanSessionInfo != nil)
    }
}
