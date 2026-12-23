import AcousticDSP
import AudioEngine
import Foundation
import Testing
@testable import SonaApp

@Suite("SonaApp Wave 9 State Machine & Permission Probe Tests")
struct AppViewModelStateMachineTests {

    private final class StubPermissionProbe: SystemPermissionProbing, @unchecked Sendable {
        var micState: PermissionAuthorizationState
        var requestMicResult: PermissionAuthorizationState
        var audioResult: AudioCaptureProbeResult
        var audioProbeCallCount = 0
        var micRequestCallCount = 0

        init(
            micState: PermissionAuthorizationState = .notDetermined,
            requestMicResult: PermissionAuthorizationState = .granted,
            audioResult: AudioCaptureProbeResult = AudioCaptureProbeResult(state: .notDetermined)
        ) {
            self.micState = micState
            self.requestMicResult = requestMicResult
            self.audioResult = audioResult
        }

        func microphoneAuthorizationState() -> PermissionAuthorizationState { micState }

        func requestMicrophoneAccess() async -> PermissionAuthorizationState {
            micRequestCallCount += 1
            micState = requestMicResult
            return requestMicResult
        }

        func probeAudioCaptureAccess(targetOutputDeviceUID: String?) async -> AudioCaptureProbeResult {
            audioProbeCallCount += 1
            return audioResult
        }
    }

    private final class SpyDSP: RealtimeDSPControlling, @unchecked Sendable {
        var appliedPresetCount = 0
        var lastABMode: Bool?
        var injectionStartedCount = 0
        var injectionStoppedCount = 0
        var telemetry = TapHealthSnapshot(isRunning: true, tccSilenceDetected: false, totalBuffers: 10, nonZeroBuffers: 10, consecutiveZeroBuffers: 0, inputPeak: 0.25, outputPeak: 0.25, publishedGeneration: 1, consumedGeneration: 1, sampleRate: 48_000)

        func updateSampleRate(_ sampleRate: Double) {}
        @discardableResult
        func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool {
            appliedPresetCount += 1
            return true
        }
        func setABMode(calibratedB: Bool) { lastABMode = calibratedB }
        func setLoudnessAlign(enabled: Bool) {}
        func startInjection(samples: [Float], channels: Int, loop: Bool) { injectionStartedCount += 1 }
        func stopInjection() { injectionStoppedCount += 1 }
        func readTelemetry() -> TapHealthSnapshot { telemetry }
        func resetStates() {}
    }

    private actor SpyTap: ProcessTapControlling {
        var isRunning: Bool = false
        var activeDeviceUID: String?
        var startCount = 0
        var stopCount = 0
        var shouldFailStart = false
        var simulatedSilence = false

        func start(targetOutputDeviceUID: String) async throws {
            startCount += 1
            if shouldFailStart {
                throw AudioEngineError.processTapCreationFailed(-10868)
            }
            isRunning = true
            activeDeviceUID = targetOutputDeviceUID
        }

        func stop() async {
            stopCount += 1
            isRunning = false
            activeDeviceUID = nil
        }

        func healthSnapshot() async -> TapHealthSnapshot {
            TapHealthSnapshot(
                isRunning: isRunning,
                tccSilenceDetected: simulatedSilence,
                totalBuffers: isRunning ? 32 : 0,
                nonZeroBuffers: isRunning ? 32 : 0,
                consecutiveZeroBuffers: simulatedSilence ? 32 : 0,
                inputPeak: isRunning ? 0.3 : 0,
                outputPeak: isRunning ? 0.3 : 0,
                publishedGeneration: 1,
                consumedGeneration: 1,
                sampleRate: 48_000
            )
        }
    }

    private final class StubDeviceMonitor: OutputDeviceMonitoring, @unchecked Sendable {
        let output: AudioDeviceDescriptor
        init(output: AudioDeviceDescriptor = A3SampleAcousticFixtures.sampleSpeaker) {
            self.output = output
        }
        func listOutputDevices() async -> [AudioDeviceDescriptor] { [output] }
        func listInputDevices() async -> [AudioDeviceDescriptor] { [A3SampleAcousticFixtures.sampleBuiltInMic] }
        func defaultOutputDevice() async -> AudioDeviceDescriptor? { output }
        func deviceChangesStream() -> AsyncStream<AudioDeviceDescriptor?> { AsyncStream { $0.finish() } }
    }

    private final class InMemoryProfileStore: ProfileStoring, @unchecked Sendable {
        var savedProfile: CalibrationProfile?
        var skippedMacMic = false
        var lastVerifiedAt: Date?

        func loadProfile() throws -> CalibrationProfile? { savedProfile }
        func saveProfile(_ profile: CalibrationProfile) throws { savedProfile = profile }
        func clearAllData() throws {
            savedProfile = nil
            skippedMacMic = false
            lastVerifiedAt = nil
        }
        func loadSkippedMacMicrophoneForPhone() -> Bool { skippedMacMic }
        func saveSkippedMacMicrophoneForPhone(_ skipped: Bool) { skippedMacMic = skipped }
        func loadLastVerifiedAudioCaptureAt() -> Date? { lastVerifiedAt }
        func saveLastVerifiedAudioCaptureAt(_ date: Date?) { lastVerifiedAt = date }
    }

    private actor SlowCancellableOrchestrator: CalibrationOrchestrating {
        nonisolated let progressStream: AsyncStream<CalibrationProgressEvent>
        private let continuation: AsyncStream<CalibrationProgressEvent>.Continuation
        var cancelled = false

        init() {
            var cont: AsyncStream<CalibrationProgressEvent>.Continuation!
            self.progressStream = AsyncStream { cont = $0 }
            self.continuation = cont
        }

        func runEnvironmentCheck(mic: any AudioCaptureProvider) async throws -> EnvironmentCheckResult {
            continuation.yield(CalibrationProgressEvent(step: .environmentCheck, progress: 0.65, statusText: "正在播放 1 秒试音粉红噪声…"))
            try? await Task.sleep(for: .milliseconds(250))
            if cancelled { throw CalibrationOrchestratorError.cancelled }
            return EnvironmentCheckResult(noiseFloorDBFS: -60, playbackPeakDBFS: -15, issue: nil, passed: true)
        }

        func capturePoint(_ position: MeasurementPosition, mic: any AudioCaptureProvider) async throws -> MeasurementPoint {
            try? await Task.sleep(for: .milliseconds(250))
            if cancelled { throw CalibrationOrchestratorError.cancelled }
            let sample = A3SampleAcousticFixtures.makeSampleProfile()
            return sample.measurements.first { $0.position == position }!
        }

        func runClosedLoopCalibration(
            points: [MeasurementPoint],
            mic: any AudioCaptureProvider,
            targetDevice: OutputDeviceBinding,
            intensity: CalibrationIntensity
        ) async throws -> CalibrationProfile {
            A3SampleAcousticFixtures.makeSampleProfile()
        }

        func cancel() async { cancelled = true }
    }

    private final class DummyMic: AudioCaptureProvider, @unchecked Sendable {
        let sourceKind: MicSourceKind = .builtInMac
        let displayName = "Mac 内置麦克风"
        func prepare() async throws {}
        func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
            CapturedAudioBuffer(samples: [Float](repeating: 0.001, count: 4800), sampleRate: 48_000, sourceKind: .builtInMac)
        }
        func currentInputLevelDBFS() async -> Double { -50 }
        func stop() async {}
    }

    @Test("Scenario B: Already authorized uncalibrated host auto-skips onboarding straight to emptyUncalibrated")
    @MainActor
    func authorizedColdStartSkipsOnboarding() async {
        let probe = StubPermissionProbe(
            micState: .granted,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let store = InMemoryProfileStore()
        let vm = AppViewModel(
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        await vm.bootstrap()
        #expect(vm.audioCaptureGranted)
        #expect(vm.microphoneGranted)
        #expect(vm.appState == .emptyUncalibrated)
        #expect(store.lastVerifiedAt != nil)
    }

    @Test("Scenario A: Failed audio capture probe never falsely marks granted, and didBecomeActive auto-advances once granted")
    @MainActor
    func failedProbeNeverFakesGreenAndDidBecomeActiveAdvances() async {
        let probe = StubPermissionProbe(
            micState: .denied,
            requestMicResult: .denied,
            audioResult: AudioCaptureProbeResult(state: .denied, diagnosticMessage: "请勾选系统音频录制权限")
        )
        let vm = AppViewModel(
            deviceMonitor: StubDeviceMonitor(),
            profileStore: InMemoryProfileStore(),
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        await vm.bootstrap()
        #expect(vm.appState == .onboardingPermissions)
        #expect(!vm.audioCaptureGranted)
        #expect(vm.microphonePermissionState == .denied)

        // Clicking request audio capture must await real probe and stay ungranted on failure (D-02)
        await vm.requestAudioCapturePermission()
        #expect(!vm.audioCaptureGranted)
        #expect(vm.appState == .onboardingPermissions)
        #expect(vm.lastAudioErrorMessage?.contains("系统音频录制") == true)

        // Clicking request mic while denied must not falsely grant (D-03)
        await vm.requestMicrophonePermission()
        #expect(!vm.microphoneGranted)
        #expect(probe.micRequestCallCount == 0)

        // User grants permissions in System Settings and switches back to app (D-10)
        probe.micState = .granted
        probe.audioResult = AudioCaptureProbeResult(state: .granted)
        await vm.handleApplicationDidBecomeActive()
        #expect(vm.audioCaptureGranted)
        #expect(vm.microphoneGranted)
        #expect(vm.appState == .emptyUncalibrated)
    }

    @Test("Scenario C: Calibrated reentry auto-starts Tap + bypass then re-enable restarts Tap + cancelWizard restores losslessly")
    @MainActor
    func calibratedReentryBypassReenableAndCancelWizard() async {
        let probe = StubPermissionProbe(
            micState: .granted,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let dsp = SpyDSP()
        let tap = SpyTap()
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        // Reentry skips onboarding and starts Tap + loads preset (D-01, D-04)
        await vm.bootstrap()
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(await tap.isRunning == true)
        #expect(dsp.appliedPresetCount >= 1)

        // Restore original sound stops Tap; re-enabling B must automatically restart Tap (D-06)
        await vm.restoreOriginalSound()
        #expect(vm.appState == .bypassedOriginal)
        #expect(await tap.isRunning == false)

        await vm.setABModeAsync(calibratedB: true)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(await tap.isRunning == true)

        // Stop tap again and verify toggleReferenceTrackAsync also restarts Tap (D-06)
        await vm.restoreOriginalSound()
        #expect(await tap.isRunning == false)
        await vm.toggleReferenceTrackAsync()
        #expect(await tap.isRunning == true)
        #expect(vm.isPlayingReferenceTrack == true)
        vm.stopReferenceTrackIfNeeded()

        // Re-enable B, enter recalibration wizard, then cancel -> must exit wizard & restore B + Tap (D-05)
        await vm.setABModeAsync(calibratedB: true)
        await vm.startWizard()
        #expect(vm.appState == .wizard(step: .selectMic, issue: nil))

        await vm.cancelWizard()
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(vm.activeProfile != nil)
        #expect(await tap.isRunning == true)
    }

    @Test("Scenario D: Cancelling mid-environment-check suppresses stale error callback and returnToSelectMic resets issue")
    @MainActor
    func cancelMidCheckSuppressesRaceAndReturnToSelectMic() async {
        let probe = StubPermissionProbe(
            micState: .granted,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let tap = SpyTap()
        let dsp = SpyDSP()
        let orch = SlowCancellableOrchestrator()
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            orchestrator: orch,
            captureProviderFactory: { _, _ in DummyMic() },
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        await vm.bootstrap()
        await vm.startWizard()

        let checkTask = Task { await vm.beginEnvironmentCheck() }
        try? await Task.sleep(for: .milliseconds(60))
        await vm.cancelWizard()
        await checkTask.value

        // Must stay restored in activeABPreview, never snapped back to wizard error state
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))

        // Verify simulated .outputNotReady + returnToSelectMic()
        vm.simulatedEnvironmentIssue = .outputNotReady
        await vm.startWizard()
        await vm.beginEnvironmentCheck()
        #expect(vm.appState == .wizard(step: .environmentCheck, issue: .outputNotReady))

        await vm.returnToSelectMic()
        #expect(vm.appState == .wizard(step: .selectMic, issue: nil))
    }

    @Test("Orchestrator distinguishes silent output (.outputNotReady) from quiet audible playback (.volumeTooLow)")
    func orchestratorDistinguishesOutputNotReadyFromVolumeTooLow() async throws {
        let dsp = SpyDSP()
        let orch = CalibrationOrchestrator(dspController: dsp)

        struct FixedMic: AudioCaptureProvider {
            let sourceKind: MicSourceKind = .builtInMac
            let displayName = "TestMic"
            let noiseDB: Double
            let playDB: Double
            func prepare() async throws {}
            func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
                let db = (phase == .noiseCheck) ? noiseDB : playDB
                let amp = Float(pow(10.0, db / 20.0))
                return CapturedAudioBuffer(samples: [Float](repeating: amp, count: 4800), sampleRate: 48_000, sourceKind: .builtInMac)
            }
            func currentInputLevelDBFS() async -> Double { noiseDB }
            func stop() async {}
        }

        // No acoustic rise over noise floor (-60 dB -> -59 dB, delta = +1 dB) => .outputNotReady
        let silentOutResult = try await orch.runEnvironmentCheck(mic: FixedMic(noiseDB: -60, playDB: -59))
        #expect(!silentOutResult.passed)
        #expect(silentOutResult.issue == .outputNotReady)

        // Real audible rise (-60 dB -> -45 dB, delta = +15 dB) but below -42 dB floor => .volumeTooLow
        let quietOutResult = try await orch.runEnvironmentCheck(mic: FixedMic(noiseDB: -60, playDB: -45))
        #expect(!quietOutResult.passed)
        #expect(quietOutResult.issue == .volumeTooLow)
    }

    @Test("CLI --profile-dir isolates storage path and UserDefaults suite away from production defaults")
    @MainActor
    func cliProfileDirIsolatesStorage() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-wave9-isolation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vm = SonaAppDependencyAssembly.makeViewModel(
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            permissionProbe: StubPermissionProbe(),
            arguments: ["Sona", "--profile-dir", tmpDir.path]
        )
        let store = vm.profileStore as? ProfileStore
        #expect(store?.baseDirectoryURL.standardizedFileURL.path == tmpDir.standardizedFileURL.path)
        #expect(store?.userDefaultsSuiteName != AudioEngineConstants.bundleIdentifier)
        #expect(store?.userDefaultsSuiteName.contains("isolated") == true)
    }

    @Test("Device-change callback during bypassedOriginal never auto-restarts ProcessTap")
    @MainActor
    func deviceChangeCallbackDuringBypassedOriginalDoesNotRestartTap() async {
        let probe = StubPermissionProbe(
            micState: .granted,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let dsp = SpyDSP()
        let tap = SpyTap()
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        await vm.bootstrap()
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(await tap.isRunning == true)
        let startsAfterBootstrap = await tap.startCount

        // Click "恢复原声" -> enters .bypassedOriginal and stops Tap
        await vm.restoreOriginalSound()
        #expect(vm.appState == .bypassedOriginal)
        #expect(vm.isCalibratedB == false)
        #expect(await tap.isRunning == false)

        // Simulate CoreAudio firing default-output-device change callback when
        // AggregateDevice / ProcessTap is destroyed during stop().
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleSpeaker)
        await vm.reconcileActiveDeviceAndProfile()

        #expect(vm.appState == .bypassedOriginal)
        #expect(vm.isCalibratedB == false)
        #expect(await tap.isRunning == false)
        #expect(await tap.startCount == startsAfterBootstrap)

        // Re-enabling calibrated B must still cleanly restart Tap
        await vm.setABModeAsync(calibratedB: true)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(vm.isCalibratedB == true)
        #expect(await tap.isRunning == true)
        #expect(await tap.startCount == startsAfterBootstrap + 1)
    }

    @Test("Wave 10: Calibrated cold start without Mac mic permission lands directly in activeABPreview and never flashes onboarding")
    @MainActor
    func calibratedColdStartWithoutMicPermissionLandsDirectlyInWorkspace() async {
        let probe = StubPermissionProbe(
            micState: .denied,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let dsp = SpyDSP()
        let tap = SpyTap()
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()
        store.skippedMacMic = false

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        // Pre-bootstrap: must be in bootstrapping state and must NEVER default to .onboardingPermissions
        #expect(vm.isBootstrapping == true)
        #expect(vm.appState != .onboardingPermissions)
        #expect(vm.activeProfile != nil)

        await vm.bootstrap()
        #expect(vm.isBootstrapping == false)
        #expect(vm.audioCaptureGranted == true)
        #expect(vm.microphoneGranted == false)
        #expect(vm.skippedMacMicrophoneForPhone == false)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(await tap.isRunning == true)
    }

    @Test("Wave 10: Calibrated cold start without audio capture permission enters silentTapRecovery (never onboardingPermissions)")
    @MainActor
    func calibratedColdStartWithoutAudioCaptureEntersSilentTapRecovery() async {
        let probe = StubPermissionProbe(
            micState: .denied,
            audioResult: AudioCaptureProbeResult(state: .denied, diagnosticMessage: "系统声音权限未放行")
        )
        let dsp = SpyDSP()
        let tap = SpyTap()
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        #expect(vm.appState != .onboardingPermissions)
        await vm.bootstrap()
        #expect(vm.isBootstrapping == false)
        #expect(vm.appState == .silentTapRecovery)
        #expect(vm.activeProfile != nil)

        // Restoring system audio capture permission alone (still no mic permission) recovers straight to calibrated workspace
        probe.audioResult = AudioCaptureProbeResult(state: .granted)
        await vm.recheckSilentTapRecovery()
        #expect(vm.audioCaptureGranted == true)
        #expect(vm.microphoneGranted == false)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
    }

    @Test("Wave 10: Uncalibrated cold start with audio capture granted skips onboarding straight to emptyUncalibrated even without Mac mic")
    @MainActor
    func uncalibratedColdStartWithAudioCaptureOnlySkipsOnboarding() async {
        let probe = StubPermissionProbe(
            micState: .notDetermined,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let vm = AppViewModel(
            deviceMonitor: StubDeviceMonitor(),
            profileStore: InMemoryProfileStore(),
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        #expect(vm.isBootstrapping == true)
        #expect(vm.appState != .onboardingPermissions)

        await vm.bootstrap()
        #expect(vm.isBootstrapping == false)
        #expect(vm.audioCaptureGranted == true)
        #expect(vm.microphoneGranted == false)
        #expect(vm.appState == .emptyUncalibrated)
    }

    @Test("Wave 10: Switching 3 intensity tiers updates activeDisplayMetrics curves and measured flags")
    @MainActor
    func threeTierSwitchingUpdatesActiveDisplayMetrics() async {
        let probe = StubPermissionProbe(
            micState: .granted,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()

        let vm = AppViewModel(
            dspController: SpyDSP(),
            tapController: SpyTap(),
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )
        await vm.bootstrap()

        let stdMetrics = vm.activeDisplayMetrics
        #expect(stdMetrics?.isMeasuredForCurrentTier == true)

        vm.setIntensity(.gentle)
        let gentleMetrics = vm.activeDisplayMetrics
        #expect(gentleMetrics?.isMeasuredForCurrentTier == false)

        vm.setIntensity(.strong)
        let strongMetrics = vm.activeDisplayMetrics
        #expect(strongMetrics?.isMeasuredForCurrentTier == false)

        #expect(gentleMetrics?.afterCurve != stdMetrics?.afterCurve)
        #expect(strongMetrics?.afterCurve != stdMetrics?.afterCurve)
        #expect(gentleMetrics?.afterCurve != strongMetrics?.afterCurve)
        #expect(gentleMetrics?.effectivePeakReductionDB != stdMetrics?.effectivePeakReductionDB)
        #expect(strongMetrics?.effectivePeakReductionDB != stdMetrics?.effectivePeakReductionDB)
    }

    @Test("Switching to another output device and switching back automatically resumes calibration when previously active")
    @MainActor
    func switchingAwayAndBackResumesCalibrationWhenPreviouslyActive() async {
        let probe = StubPermissionProbe(
            micState: .granted,
            audioResult: AudioCaptureProbeResult(state: .granted)
        )
        let dsp = SpyDSP()
        let tap = SpyTap()
        let store = InMemoryProfileStore()
        store.savedProfile = A3SampleAcousticFixtures.makeSampleProfile()

        let vm = AppViewModel(
            dspController: dsp,
            tapController: tap,
            deviceMonitor: StubDeviceMonitor(),
            profileStore: store,
            permissionProbe: probe,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil)
        )

        await vm.bootstrap()
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(await tap.isRunning == true)
        let startsAfterBootstrap = await tap.startCount

        // 1. Switch away to built-in speakers -> enters .deviceDisconnected and stops Tap
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleBuiltInSpeaker)
        #expect(vm.appState == .deviceDisconnected(boundDeviceName: A3SampleAcousticFixtures.sampleSpeaker.name))
        #expect(await tap.isRunning == false)

        // Duplicate callback while still on another device must not lose resume intent
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleBuiltInSpeaker)
        #expect(vm.appState == .deviceDisconnected(boundDeviceName: A3SampleAcousticFixtures.sampleSpeaker.name))

        // 2. Switch back to bound calibrated speaker -> must auto-resume B-mode and restart Tap
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleSpeaker)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
        #expect(vm.isCalibratedB == true)
        #expect(await tap.isRunning == true)
        #expect(await tap.startCount == startsAfterBootstrap + 1)

        // 3. Explicit bypass before switching away must remain bypassed when switching back
        await vm.restoreOriginalSound()
        #expect(vm.appState == .bypassedOriginal)
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleBuiltInSpeaker)
        #expect(vm.appState == .deviceDisconnected(boundDeviceName: A3SampleAcousticFixtures.sampleSpeaker.name))
        await vm.handleOutputDeviceChanged(A3SampleAcousticFixtures.sampleSpeaker)
        #expect(vm.appState == .bypassedOriginal)
        #expect(vm.isCalibratedB == false)
        #expect(await tap.isRunning == false)
    }
}
