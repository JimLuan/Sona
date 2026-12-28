import AcousticDSP
import AppKit
import AudioEngine
import AVFoundation
import Foundation
import ServiceManagement
import SwiftUI

/// Snapshot of workspace state prior to entering the calibration wizard so cancelling restores losslessly.
public struct PreWizardSnapshot: Equatable, Sendable {
    public let previousState: AppCalibrationState
    public let wasCalibratedB: Bool
    public let previousIntensity: CalibrationIntensity

    public init(
        previousState: AppCalibrationState,
        wasCalibratedB: Bool,
        previousIntensity: CalibrationIntensity
    ) {
        self.previousState = previousState
        self.wasCalibratedB = wasCalibratedB
        self.previousIntensity = previousIntensity
    }
}

/// Production macOS permission probe querying real AVCaptureDevice authorization and lightweight ProcessTap readiness.
public final class LiveSystemPermissionProbe: SystemPermissionProbing, @unchecked Sendable {
    private let tapController: (any ProcessTapControlling)?

    public init(tapController: (any ProcessTapControlling)?) {
        self.tapController = tapController
    }

    public func microphoneAuthorizationState() -> PermissionAuthorizationState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .granted
        case .denied, .restricted:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .notDetermined
        }
    }

    public func requestMicrophoneAccess() async -> PermissionAuthorizationState {
        let current = microphoneAuthorizationState()
        if current == .granted || current == .denied {
            return current
        }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        return granted ? .granted : .denied
    }

    public func probeAudioCaptureAccess(targetOutputDeviceUID: String?) async -> AudioCaptureProbeResult {
        guard let tap = tapController else {
            return AudioCaptureProbeResult(state: .notDetermined, diagnosticMessage: nil)
        }
        if await tap.isRunning {
            let health = await tap.healthSnapshot()
            if health.tccSilenceDetected {
                return AudioCaptureProbeResult(
                    state: .denied,
                    diagnosticMessage: "系统音频录制权限尚未放行（检测到静音保护），请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中勾选本应用。"
                )
            }
            return AudioCaptureProbeResult(state: .granted, diagnosticMessage: nil)
        }
        guard let targetUID = targetOutputDeviceUID, !targetUID.isEmpty else {
            return AudioCaptureProbeResult(
                state: .notDetermined,
                diagnosticMessage: "未检测到可用音箱输出设备，请连接音箱后重试。"
            )
        }
        let maxAttempts = 2
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                try await tap.start(targetOutputDeviceUID: targetUID)
                let health = await tap.healthSnapshot()
                await tap.stop()
                if health.tccSilenceDetected {
                    return AudioCaptureProbeResult(
                        state: .denied,
                        diagnosticMessage: "系统音频录制权限尚未放行（检测到静音保护），请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中勾选本应用。"
                    )
                }
                return AudioCaptureProbeResult(state: .granted, diagnosticMessage: nil)
            } catch {
                await tap.stop()
                lastError = error
                let isTransientStartupError: Bool
                if let audioErr = error as? AudioEngineError {
                    switch audioErr {
                    case .ioProcNotDeliveringCallbacks, .deviceStartFailed, .aggregateDeviceCreationFailed:
                        isTransientStartupError = true
                    default:
                        isTransientStartupError = false
                    }
                } else {
                    isTransientStartupError = false
                }
                if isTransientStartupError && attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                break
            }
        }
        return AudioCaptureProbeResult(
            state: .denied,
            diagnosticMessage: AppViewModel.friendlyDiagnosticMessage(for: lastError ?? AudioEngineError.ioProcNotDeliveringCallbacks)
        )
    }
}

/// Deterministic ungranted probe used exclusively by GUI E2E Matrix 3 (--gui-e2e-simulate-ungranted).
public final class SimulatedUngrantedPermissionProbe: SystemPermissionProbing, @unchecked Sendable {
    public init() {}

    public func microphoneAuthorizationState() -> PermissionAuthorizationState { .notDetermined }

    public func requestMicrophoneAccess() async -> PermissionAuthorizationState { .denied }

    public func probeAudioCaptureAccess(targetOutputDeviceUID: String?) async -> AudioCaptureProbeResult {
        AudioCaptureProbeResult(
            state: .notDetermined,
            diagnosticMessage: "请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许本应用接管系统声音输出。"
        )
    }
}

/// Main application view model strictly dependent on AudioEngineProtocols.
@MainActor
public final class AppViewModel: ObservableObject {
    @Published public var appState: AppCalibrationState = .emptyUncalibrated
    @Published public var isBootstrapping: Bool = false
    @Published public var audioCaptureGranted: Bool = false
    @Published public var microphoneGranted: Bool = false
    @Published public var audioCapturePermissionState: PermissionAuthorizationState = .notDetermined
    @Published public var microphonePermissionState: PermissionAuthorizationState = .notDetermined
    @Published public var isCheckingAudioCapturePermission: Bool = false
    @Published public var isCheckingMicrophonePermission: Bool = false
    @Published public var skippedMacMicrophoneForPhone: Bool = false

    @Published public var availableOutputDevices: [AudioDeviceDescriptor] = []
    @Published public var availableInputDevices: [AudioDeviceDescriptor] = []
    @Published public var currentOutputDevice: AudioDeviceDescriptor?

    @Published public var activeProfile: CalibrationProfile?
    @Published public var savedProfiles: [CalibrationProfile] = []
    @Published public var isCalibratedB: Bool = true
    @Published public var selectedIntensity: CalibrationIntensity = .standard
    @Published public var loudnessAlignEnabled: Bool = true
    @Published public var isPlayingReferenceTrack: Bool = false

    @Published public var showProCurveDetails: Bool = false
    @Published public var showSettingsSheet: Bool = false
    @Published public var showHelpSheet: Bool = false
    @Published public var showUninstallConfirm: Bool = false
    @Published public var showFirstTimeBanner: Bool = false
    @Published public var autoEnableOnConnect: Bool = true
    @Published public var launchAtLogin: Bool = false

    @Published public var selectedMicSource: MicSourceKind = .lanPhoneWeb
    @Published public var lanSessionInfo: LanMicSessionInfo?
    @Published public var completedPoints: [MeasurementPoint] = []
    @Published public var wizardStatusText: String = ""
    @Published public var wizardProgress: Double = 0.0
    @Published public var isWizardBusy: Bool = false
    @Published public var inputLevelNormalized: Double = 0.18
    @Published public var previewBeforeCurve: FrequencyResponseCurve?
    @Published public var previewAfterCurve: FrequencyResponseCurve?
    @Published public var detectedPeakCount: Int = 2
    @Published public var uninstallStatusMessage: String?
    @Published public var lastAudioErrorMessage: String?

    let dspController: (any RealtimeDSPControlling)?
    let tapController: (any ProcessTapControlling)?
    let deviceMonitor: (any OutputDeviceMonitoring)?
    let lanMicProvider: (any LanMicSessionProviding)?
    let profileStore: (any ProfileStoring)?
    let orchestrator: (any CalibrationOrchestrating)?
    let captureProviderFactory: (@Sendable (MicSourceKind, AudioDeviceDescriptor?) -> any AudioCaptureProvider)?
    let cleanUninstaller: CleanUninstaller?
    let permissionProbe: (any SystemPermissionProbing)?
    var simulatedEnvironmentIssue: AudioEnvironmentIssue?

    private var deviceMonitorTask: Task<Void, Never>?
    private var orchestratorProgressTask: Task<Void, Never>?
    private var preWizardSnapshot: PreWizardSnapshot?
    private var wizardSessionToken: UInt64 = 0
    private var bypassedDeviceUIDs: Set<String> = []
    private var shouldResumeCalibrationOnReconnect: Bool = false
    public let launchConfig: SnapshotLaunchConfig

    public init(
        dspController: (any RealtimeDSPControlling)? = nil,
        tapController: (any ProcessTapControlling)? = nil,
        deviceMonitor: (any OutputDeviceMonitoring)? = nil,
        lanMicProvider: (any LanMicSessionProviding)? = nil,
        profileStore: (any ProfileStoring)? = nil,
        orchestrator: (any CalibrationOrchestrating)? = nil,
        captureProviderFactory: (@Sendable (MicSourceKind, AudioDeviceDescriptor?) -> any AudioCaptureProvider)? = nil,
        cleanUninstaller: CleanUninstaller? = nil,
        permissionProbe: (any SystemPermissionProbing)? = nil,
        simulatedEnvironmentIssue: AudioEnvironmentIssue? = nil,
        launchConfig: SnapshotLaunchConfig = .parse(),
        audioCaptureGranted: Bool = false,
        microphoneGranted: Bool = false
    ) {
        self.dspController = dspController
        self.tapController = tapController
        self.deviceMonitor = deviceMonitor
        self.lanMicProvider = lanMicProvider
        self.profileStore = profileStore
        self.orchestrator = orchestrator
        self.captureProviderFactory = captureProviderFactory
        self.cleanUninstaller = cleanUninstaller
        self.permissionProbe = permissionProbe
        self.simulatedEnvironmentIssue = simulatedEnvironmentIssue
        self.launchConfig = launchConfig
        self.audioCaptureGranted = audioCaptureGranted
        self.microphoneGranted = microphoneGranted
        self.audioCapturePermissionState = audioCaptureGranted ? .granted : .notDetermined
        self.microphonePermissionState = microphoneGranted ? .granted : .notDetermined
        if let snapshotState = launchConfig.state {
            self.isBootstrapping = false
            applySnapshotState(snapshotState)
        } else {
            // Synchronously pre-read saved profile so cold launch never flashes first-run onboarding
            // before async bootstrap() finishes probing devices and permissions.
            if let store = profileStore {
                if store.loadSkippedMacMicrophoneForPhone() {
                    self.skippedMacMicrophoneForPhone = true
                }
                let allSaved = (try? store.loadAllProfiles()) ?? []
                self.savedProfiles = allSaved
                if let saved = allSaved.first {
                    self.activeProfile = saved
                    self.selectedIntensity = saved.selectedIntensity
                    self.loudnessAlignEnabled = saved.loudnessAlignEnabled
                    self.autoEnableOnConnect = saved.deviceBinding.autoEnableOnConnect
                    self.appState = audioCaptureGranted
                        ? .activeABPreview(isCalibratedB: true, intensity: saved.selectedIntensity)
                        : .silentTapRecovery
                }
            }
            self.isBootstrapping = (permissionProbe != nil)
            startOrchestratorProgressMonitoring()
        }
    }

    deinit {
        deviceMonitorTask?.cancel()
        orchestratorProgressTask?.cancel()
    }

    // MARK: - Computed Helpers

    public var boundDeviceName: String {
        activeProfile?.deviceBinding.deviceName
            ?? currentOutputDevice?.name
            ?? A3SampleAcousticFixtures.sampleSpeaker.name
    }

    public var isOnboardingReady: Bool {
        audioCaptureGranted
    }

    public var activeDisplayMetrics: TierCurveDisplayMetrics? {
        guard let profile = activeProfile else { return nil }
        let sampleRate = currentOutputDevice?.sampleRate ?? profile.deviceBinding.sampleRate
        return profile.displayMetrics(for: selectedIntensity, sampleRate: sampleRate)
    }

    public var hasContinuityIPhone: Bool {
        availableInputDevices.contains { $0.micSourceKind == .continuityCamera }
    }

    public var hasUSBMeasurementMic: Bool {
        availableInputDevices.contains { $0.micSourceKind == .usbMeasurement }
    }

    public var menuBarSymbolName: String {
        switch appState {
        case .activeABPreview(let isB, _): return isB ? "waveform.circle.fill" : "waveform.circle"
        case .bypassedOriginal, .emptyUncalibrated, .wizard: return "waveform.circle"
        case .deviceDisconnected, .silentTapRecovery, .onboardingPermissions: return "waveform.badge.exclamationmark"
        }
    }

    public var menuBarStatusBadgeText: String {
        switch appState {
        case .activeABPreview(let isB, _): return isB ? "已校准" : "原声"
        case .bypassedOriginal: return "原声"
        case .deviceDisconnected: return "未连接"
        case .silentTapRecovery, .onboardingPermissions: return "待授权"
        case .emptyUncalibrated: return "未校准"
        case .wizard: return "校准中"
        }
    }

    // MARK: - Bootstrap & Device Monitoring

    public func bootstrap() async {
        guard launchConfig.state == nil else { return }
        defer { isBootstrapping = false }
        await refreshDevices()
        if let store = profileStore {
            if store.loadSkippedMacMicrophoneForPhone() {
                skippedMacMicrophoneForPhone = true
            }
            savedProfiles = (try? store.loadAllProfiles()) ?? []
            if let currentUID = currentOutputDevice?.uid,
               let matched = savedProfiles.first(where: { $0.deviceBinding.deviceUID == currentUID }) {
                activeProfile = matched
                selectedIntensity = matched.selectedIntensity
                loudnessAlignEnabled = matched.loudnessAlignEnabled
                autoEnableOnConnect = matched.deviceBinding.autoEnableOnConnect
            } else {
                activeProfile = nil
            }
        }
        if permissionProbe != nil {
            await refreshPermissions(autoAdvance: false)
        }
        if !audioCaptureGranted {
            appState = (!savedProfiles.isEmpty || activeProfile != nil) ? .silentTapRecovery : .onboardingPermissions
            startDeviceMonitoring()
            return
        }
        if case .silentTapRecovery = appState {
            appState = .bypassedOriginal
        }
        await reconcileActiveDeviceAndProfile()
        startDeviceMonitoring()
    }

    public func refreshPermissions(autoAdvance: Bool = true) async {
        guard launchConfig.state == nil else { return }
        guard let probe = permissionProbe else {
            if autoAdvance && isOnboardingReady {
                await completeOnboardingIfReadyAsync()
            }
            return
        }

        if currentOutputDevice == nil {
            await refreshDevices()
        }

        let micState = probe.microphoneAuthorizationState()
        microphonePermissionState = micState
        microphoneGranted = (micState == .granted)

        let probeTargetUID = currentOutputDevice?.uid ?? availableOutputDevices.first?.uid
        let audioResult = await probe.probeAudioCaptureAccess(targetOutputDeviceUID: probeTargetUID)
        audioCapturePermissionState = audioResult.state
        audioCaptureGranted = (audioResult.state == .granted)

        if audioCaptureGranted {
            profileStore?.saveLastVerifiedAudioCaptureAt(Date())
            if case .onboardingPermissions = appState {
                lastAudioErrorMessage = nil
            } else if case .silentTapRecovery = appState {
                lastAudioErrorMessage = nil
            }
        } else if let diagnostic = audioResult.diagnosticMessage {
            lastAudioErrorMessage = diagnostic
        }

        if autoAdvance && isOnboardingReady {
            if case .onboardingPermissions = appState {
                await completeOnboardingIfReadyAsync()
            } else if case .silentTapRecovery = appState {
                await completeOnboardingIfReadyAsync()
            }
        }
    }

    public func handleApplicationDidBecomeActive() async {
        guard launchConfig.state == nil else { return }
        let shouldAutoRefresh: Bool
        switch appState {
        case .onboardingPermissions, .silentTapRecovery:
            shouldAutoRefresh = true
        default:
            shouldAutoRefresh = showHelpSheet
        }
        guard shouldAutoRefresh else { return }
        await refreshPermissions(autoAdvance: true)
    }

    public func refreshDevices() async {
        if let monitor = deviceMonitor {
            availableOutputDevices = await monitor.listOutputDevices()
            availableInputDevices = await monitor.listInputDevices()
            currentOutputDevice = await monitor.defaultOutputDevice()
        } else if availableOutputDevices.isEmpty {
            availableOutputDevices = [A3SampleAcousticFixtures.sampleSpeaker, A3SampleAcousticFixtures.sampleBuiltInSpeaker]
            availableInputDevices = [A3SampleAcousticFixtures.sampleIPhoneMic, A3SampleAcousticFixtures.sampleBuiltInMic]
            currentOutputDevice = A3SampleAcousticFixtures.sampleSpeaker
        }
    }

    private func startDeviceMonitoring() {
        guard let monitor = deviceMonitor else { return }
        deviceMonitorTask?.cancel()
        deviceMonitorTask = Task { [weak self] in
            for await newDefault in monitor.deviceChangesStream() {
                guard let self, !Task.isCancelled else { break }
                await self.handleOutputDeviceChanged(newDefault)
            }
        }
    }

    private func startOrchestratorProgressMonitoring() {
        guard let orchestrator else { return }
        orchestratorProgressTask?.cancel()
        orchestratorProgressTask = Task { [weak self] in
            for await event in orchestrator.progressStream {
                guard let self, !Task.isCancelled else { break }
                guard case .wizard = self.appState else { continue }
                self.wizardProgress = max(0.0, min(1.0, event.progress))
                if !event.statusText.isEmpty {
                    self.wizardStatusText = event.statusText
                }
            }
        }
    }

    public func handleOutputDeviceChanged(_ device: AudioDeviceDescriptor?) async {
        currentOutputDevice = device
        await reconcileActiveDeviceAndProfile()
    }

    public func reconcileActiveDeviceAndProfile() async {
        guard isOnboardingReady else { return }
        if case .wizard = appState { return }
        if case .silentTapRecovery = appState { return }

        let matchedProfile: CalibrationProfile?
        if let currentUID = currentOutputDevice?.uid {
            matchedProfile = savedProfiles.first { $0.deviceBinding.deviceUID == currentUID }
        } else {
            matchedProfile = activeProfile ?? savedProfiles.first
        }

        guard let profile = matchedProfile else {
            stopReferenceTrackIfNeeded()
            dspController?.setABMode(calibratedB: false)
            await tapController?.stop()
            isCalibratedB = false
            activeProfile = nil
            appState = .emptyUncalibrated
            return
        }

        let switchedProfile = (activeProfile?.deviceBinding.deviceUID != profile.deviceBinding.deviceUID)
        activeProfile = profile
        if switchedProfile {
            selectedIntensity = profile.selectedIntensity
            loudnessAlignEnabled = profile.loudnessAlignEnabled
            autoEnableOnConnect = profile.deviceBinding.autoEnableOnConnect
        }

        let isDeviceBypassed = bypassedDeviceUIDs.contains(profile.deviceBinding.deviceUID)
        if isDeviceBypassed {
            // User explicitly bypassed to original sound on this device:
            // never auto-restart ProcessTap on CoreAudio device-change callbacks.
            isCalibratedB = false
            dspController?.setABMode(calibratedB: false)
            appState = .bypassedOriginal
            return
        }

        isCalibratedB = true
        if let preset = profile.presets[selectedIntensity] {
            let sr = currentOutputDevice?.sampleRate ?? profile.deviceBinding.sampleRate
            dspController?.updateSampleRate(sr)
            dspController?.applyPreset(preset, sampleRate: sr)
            dspController?.setLoudnessAlign(enabled: loudnessAlignEnabled)
        }
        if let targetUID = currentOutputDevice?.uid ?? Optional(profile.deviceBinding.deviceUID) {
            if let tap = tapController, await tap.isRunning, await tap.activeDeviceUID != targetUID {
                await tap.stop()
            }
            do {
                try await tapController?.start(targetOutputDeviceUID: targetUID)
                lastAudioErrorMessage = nil
            } catch {
                lastAudioErrorMessage = Self.friendlyDiagnosticMessage(for: error)
                isCalibratedB = false
                dspController?.setABMode(calibratedB: false)
                appState = .silentTapRecovery
                return
            }
        }
        if let health = await tapController?.healthSnapshot(), health.tccSilenceDetected {
            lastAudioErrorMessage = "系统音频录制权限尚未放行（检测到静音保护），请在系统设置中勾选本应用后重试。"
            appState = .silentTapRecovery
            return
        }
        dspController?.setABMode(calibratedB: true)
        appState = .activeABPreview(isCalibratedB: true, intensity: selectedIntensity)
    }

    internal func upsertSavedProfile(_ profile: CalibrationProfile) {
        savedProfiles.removeAll { $0.deviceBinding.deviceUID == profile.deviceBinding.deviceUID }
        savedProfiles.insert(profile, at: 0)
    }

    public func deleteSavedProfile(forDeviceUID deviceUID: String) async {
        try? profileStore?.deleteProfile(forDeviceUID: deviceUID)
        savedProfiles.removeAll { $0.deviceBinding.deviceUID == deviceUID }
        bypassedDeviceUIDs.remove(deviceUID)
        if activeProfile?.deviceBinding.deviceUID == deviceUID {
            stopReferenceTrackIfNeeded()
            dspController?.setABMode(calibratedB: false)
            await tapController?.stop()
            isCalibratedB = false
            activeProfile = nil
            appState = .emptyUncalibrated
        }
    }

    // MARK: - Onboarding & TCC Silent Tap Recovery

    public func requestAudioCapturePermission() async {
        guard !isCheckingAudioCapturePermission else { return }
        isCheckingAudioCapturePermission = true
        defer { isCheckingAudioCapturePermission = false }

        if launchConfig.state != nil {
            audioCaptureGranted = true
            audioCapturePermissionState = .granted
            await completeOnboardingIfReadyAsync()
            return
        }

        if currentOutputDevice == nil {
            await refreshDevices()
        }

        if let probe = permissionProbe {
            let result = await probe.probeAudioCaptureAccess(targetOutputDeviceUID: currentOutputDevice?.uid)
            audioCapturePermissionState = result.state
            audioCaptureGranted = (result.state == .granted)
            if audioCaptureGranted {
                lastAudioErrorMessage = nil
                profileStore?.saveLastVerifiedAudioCaptureAt(Date())
                await completeOnboardingIfReadyAsync()
            } else {
                lastAudioErrorMessage = result.diagnosticMessage
                    ?? "无法接管系统声音输出，请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许本应用后重试。"
            }
            return
        }

        if let tap = tapController {
            guard let target = currentOutputDevice else {
                audioCaptureGranted = false
                audioCapturePermissionState = .denied
                lastAudioErrorMessage = "未找到当前音箱输出设备，请确认音箱已连接并在系统声音设置中选中。"
                return
            }
            do {
                try await tap.start(targetOutputDeviceUID: target.uid)
                let health = await tap.healthSnapshot()
                await tap.stop()
                if health.tccSilenceDetected {
                    audioCaptureGranted = false
                    audioCapturePermissionState = .denied
                    lastAudioErrorMessage = "系统音频录制权限尚未放行，请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中勾选本应用。"
                    return
                }
                audioCaptureGranted = true
                audioCapturePermissionState = .granted
                lastAudioErrorMessage = nil
                profileStore?.saveLastVerifiedAudioCaptureAt(Date())
                await completeOnboardingIfReadyAsync()
            } catch {
                await tap.stop()
                audioCaptureGranted = false
                audioCapturePermissionState = .denied
                lastAudioErrorMessage = Self.friendlyDiagnosticMessage(for: error)
            }
            return
        }

        // Pure in-memory unit test with no tapController and no permissionProbe
        audioCaptureGranted = true
        audioCapturePermissionState = .granted
        await completeOnboardingIfReadyAsync()
    }

    public func requestMicrophonePermission() async {
        guard !isCheckingMicrophonePermission else { return }
        isCheckingMicrophonePermission = true
        defer { isCheckingMicrophonePermission = false }

        if launchConfig.state != nil {
            microphoneGranted = true
            microphonePermissionState = .granted
            await completeOnboardingIfReadyAsync()
            return
        }

        if let probe = permissionProbe {
            let current = probe.microphoneAuthorizationState()
            if current == .denied {
                microphonePermissionState = .denied
                microphoneGranted = false
                lastAudioErrorMessage = "麦克风权限已被系统拒绝，请点击下方“打开麦克风设置”前往系统设置开启，或改用手机扫码测音。"
                return
            }
            let updated = await probe.requestMicrophoneAccess()
            microphonePermissionState = updated
            microphoneGranted = (updated == .granted)
            if microphoneGranted {
                lastAudioErrorMessage = nil
                await completeOnboardingIfReadyAsync()
            } else {
                lastAudioErrorMessage = "尚未开启麦克风权限，请前往“系统设置 → 隐私与安全性 → 麦克风”开启本应用，或改用手机扫码测音。"
            }
            return
        }

        if orchestrator == nil {
            microphoneGranted = true
            microphonePermissionState = .granted
            await completeOnboardingIfReadyAsync()
            return
        }

        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .denied || status == .restricted {
            microphonePermissionState = .denied
            microphoneGranted = false
            lastAudioErrorMessage = "麦克风权限已被系统拒绝，请前往“系统设置 → 隐私与安全性 → 麦克风”开启本应用，或改用手机扫码测音。"
            return
        }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        microphonePermissionState = granted ? .granted : .denied
        microphoneGranted = granted
        if granted {
            lastAudioErrorMessage = nil
            await completeOnboardingIfReadyAsync()
        } else {
            lastAudioErrorMessage = "尚未开启麦克风权限，请前往“系统设置 → 隐私与安全性 → 麦克风”开启本应用，或改用手机扫码测音。"
        }
    }

    public func skipMacMicrophoneForPhone() {
        skippedMacMicrophoneForPhone = true
        profileStore?.saveSkippedMacMicrophoneForPhone(true)
        selectedMicSource = .lanPhoneWeb
        completeOnboardingIfReady()
    }

    public func completeOnboardingIfReady() {
        guard isOnboardingReady else { return }
        if activeProfile == nil {
            appState = .emptyUncalibrated
        } else {
            Task { [weak self] in
                await self?.completeOnboardingIfReadyAsync()
            }
        }
    }

    public func completeOnboardingIfReadyAsync() async {
        guard isOnboardingReady else { return }
        if activeProfile != nil || !savedProfiles.isEmpty {
            if case .silentTapRecovery = appState {
                appState = .bypassedOriginal
            }
            await reconcileActiveDeviceAndProfile()
        } else {
            appState = .emptyUncalibrated
        }
    }

    public func handleTapHealthUpdate(_ snapshot: TapHealthSnapshot) {
        if snapshot.tccSilenceDetected {
            stopReferenceTrackIfNeeded()
            audioCaptureGranted = false
            audioCapturePermissionState = .denied
            lastAudioErrorMessage = "系统音频录制权限尚未放行（检测到静音保护），请在系统设置中勾选本应用后重新检测。"
            appState = .silentTapRecovery
        }
    }

    public func openAudioCaptureSystemSettings() {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.preference.security"
        components.query = "Privacy_AudioCapture"
        if let url = components.url { NSWorkspace.shared.open(url) }
    }

    public func openMicrophoneSystemSettings() {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.preference.security"
        components.query = "Privacy_Microphone"
        if let url = components.url { NSWorkspace.shared.open(url) }
    }

    public func recheckSilentTapRecovery() async {
        if permissionProbe != nil {
            await refreshPermissions(autoAdvance: true)
            if !audioCaptureGranted {
                appState = .silentTapRecovery
            }
            return
        }
        if let health = await tapController?.healthSnapshot(), health.tccSilenceDetected {
            audioCaptureGranted = false
            audioCapturePermissionState = .denied
            appState = .silentTapRecovery
            return
        }
        audioCaptureGranted = true
        audioCapturePermissionState = .granted
        lastAudioErrorMessage = nil
        if activeProfile != nil {
            if case .silentTapRecovery = appState {
                appState = .bypassedOriginal
            }
            await reconcileActiveDeviceAndProfile()
        } else {
            appState = .emptyUncalibrated
        }
    }

    // MARK: - Calibration Wizard Flow

    public func startWizard() async {
        if case .wizard = appState {
            // Keep original pre-wizard snapshot if already inside wizard.
        } else {
            preWizardSnapshot = PreWizardSnapshot(
                previousState: appState,
                wasCalibratedB: isCalibratedB,
                previousIntensity: selectedIntensity
            )
        }
        wizardSessionToken &+= 1
        stopReferenceTrackIfNeeded()
        completedPoints = []
        wizardProgress = 0
        wizardStatusText = ""
        lastAudioErrorMessage = nil
        previewBeforeCurve = nil
        previewAfterCurve = nil
        isWizardBusy = false
        await refreshDevices()

        if let probe = permissionProbe {
            let micState = probe.microphoneAuthorizationState()
            microphonePermissionState = micState
            microphoneGranted = (micState == .granted)
            let probeTargetUID = currentOutputDevice?.uid ?? availableOutputDevices.first?.uid
            let audioResult = await probe.probeAudioCaptureAccess(targetOutputDeviceUID: probeTargetUID)
            audioCapturePermissionState = audioResult.state
            audioCaptureGranted = (audioResult.state == .granted)
            if !audioCaptureGranted {
                lastAudioErrorMessage = audioResult.diagnosticMessage
                    ?? "系统声音权限已失效，请在系统设置中重新勾选后继续校准。"
                appState = .silentTapRecovery
                return
            }
        }

        if hasContinuityIPhone {
            selectedMicSource = .continuityCamera
        } else if hasUSBMeasurementMic {
            selectedMicSource = .usbMeasurement
        } else {
            selectedMicSource = .lanPhoneWeb
            await startLanMicSessionIfNeeded()
        }
        appState = .wizard(step: .selectMic, issue: nil)
    }

    public func selectMicSource(_ source: MicSourceKind) async {
        selectedMicSource = source
        lastAudioErrorMessage = nil
        if source == .lanPhoneWeb {
            await startLanMicSessionIfNeeded()
        } else {
            await lanMicProvider?.stopSession()
            lanSessionInfo = nil
        }
    }

    public func returnToSelectMic() async {
        wizardSessionToken &+= 1
        isWizardBusy = false
        lastAudioErrorMessage = nil
        wizardStatusText = ""
        wizardProgress = 0
        await orchestrator?.cancel()
        appState = .wizard(step: .selectMic, issue: nil)
        if selectedMicSource == .lanPhoneWeb {
            await startLanMicSessionIfNeeded()
        }
    }

    private func startLanMicSessionIfNeeded() async {
        if let provider = lanMicProvider {
            lanSessionInfo = try? await provider.startSession()
        } else if lanSessionInfo == nil {
            lanSessionInfo = LanMicSessionInfo(
                url: A3SampleAcousticFixtures.makeDemoLanURL(token: "a3demo"),
                token: "a3demo", isClientConnected: false
            )
        }
    }

    public func cancelWizard() async {
        wizardSessionToken &+= 1
        isWizardBusy = false
        lastAudioErrorMessage = nil
        await orchestrator?.cancel()
        await lanMicProvider?.stopSession()

        let snapshot = preWizardSnapshot
        preWizardSnapshot = nil

        guard activeProfile != nil else {
            appState = .emptyUncalibrated
            return
        }

        if let snapshot {
            selectedIntensity = snapshot.previousIntensity
            isCalibratedB = snapshot.wasCalibratedB
        }

        // Leave .wizard state FIRST so reconcileActiveDeviceAndProfile() is never blocked by the wizard guard.
        appState = .bypassedOriginal

        if let snapshot, case .deviceDisconnected(let boundName) = snapshot.previousState {
            isCalibratedB = false
            dspController?.setABMode(calibratedB: false)
            await tapController?.stop()
            appState = .deviceDisconnected(boundDeviceName: boundName)
            return
        }

        if isCalibratedB {
            await reconcileActiveDeviceAndProfile()
        } else {
            dspController?.setABMode(calibratedB: false)
            await tapController?.stop()
            appState = .bypassedOriginal
        }
    }

    private func ensureTapRunningForMeasurement() async throws {
        guard launchConfig.state == nil else { return }
        if currentOutputDevice == nil {
            await refreshDevices()
        }
        guard let target = currentOutputDevice else {
            throw AudioEngineError.deviceNotFound(uid: "")
        }
        dspController?.updateSampleRate(target.sampleRate)
        if let tap = tapController, !(await tap.isRunning) {
            try await tap.start(targetOutputDeviceUID: target.uid)
        }
        lastAudioErrorMessage = nil
    }

    public func beginEnvironmentCheck() async {
        let token = wizardSessionToken
        appState = .wizard(step: .environmentCheck, issue: nil)
        isWizardBusy = true
        lastAudioErrorMessage = nil
        wizardStatusText = "正在检测环境安静度与音箱音量…"
        wizardProgress = 0.25

        if let simIssue = simulatedEnvironmentIssue {
            isWizardBusy = false
            wizardProgress = 0.0
            let simMessage: String
            switch simIssue {
            case .outputNotReady:
                simMessage = "音箱音频输出未就绪，测试音未能正常发出。请检查音箱连接、音量与系统声音权限后重试。"
            case .micSilent:
                simMessage = "未检测到麦克风声音输入，请检查麦克风权限或切换其他麦克风。"
            default:
                simMessage = "环境检测未通过，请调整环境后重试。"
            }
            lastAudioErrorMessage = simMessage
            wizardStatusText = simMessage
            appState = .wizard(step: .environmentCheck, issue: simIssue)
            return
        }

        if selectedMicSource != .lanPhoneWeb, !microphoneGranted, launchConfig.state == nil, let probe = permissionProbe {
            let micState = probe.microphoneAuthorizationState()
            if micState == .granted {
                microphonePermissionState = .granted
                microphoneGranted = true
            } else if micState == .notDetermined {
                let updated = await probe.requestMicrophoneAccess()
                microphonePermissionState = updated
                microphoneGranted = (updated == .granted)
            } else {
                microphonePermissionState = micState
                microphoneGranted = false
            }
            guard token == wizardSessionToken else { return }
            if !microphoneGranted {
                isWizardBusy = false
                wizardProgress = 0.0
                let msg = "尚未开启麦克风权限，请前往“系统设置 → 隐私与安全性 → 麦克风”开启本应用，或返回切换手机扫码收音。"
                lastAudioErrorMessage = msg
                wizardStatusText = msg
                appState = .wizard(step: .environmentCheck, issue: .micSilent)
                return
            }
        }

        do {
            try await ensureTapRunningForMeasurement()
        } catch {
            guard token == wizardSessionToken else { return }
            isWizardBusy = false
            let msg = Self.friendlyDiagnosticMessage(for: error)
            lastAudioErrorMessage = msg
            wizardStatusText = msg
            appState = .wizard(step: .environmentCheck, issue: .outputNotReady)
            return
        }
        guard token == wizardSessionToken else { return }

        guard let orchestrator, let mic = makeCaptureProvider() else {
            wizardProgress = 1.0
            wizardStatusText = "环境安静度与音量状态良好"
            isWizardBusy = false
            appState = .wizard(step: .measuringPoint(.center), issue: nil)
            return
        }
        do {
            let result = try await orchestrator.runEnvironmentCheck(mic: mic)
            guard token == wizardSessionToken else { return }
            isWizardBusy = false
            if result.passed {
                wizardProgress = 1.0
                lastAudioErrorMessage = nil
                wizardStatusText = "环境安静度与音量状态良好"
                appState = .wizard(step: .measuringPoint(.center), issue: nil)
            } else {
                let resolvedIssue = result.issue ?? .tooNoisy
                if resolvedIssue == .outputNotReady {
                    lastAudioErrorMessage = "未检测到音箱测试音输出，请检查音箱是否静音、音量是否打开，以及系统声音权限是否已勾选。"
                } else {
                    lastAudioErrorMessage = nil
                }
                appState = .wizard(step: .environmentCheck, issue: resolvedIssue)
            }
        } catch {
            guard token == wizardSessionToken else { return }
            if Self.isCancellationError(error) { return }
            isWizardBusy = false
            let (issue, detail) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = detail
            wizardStatusText = detail
            appState = .wizard(step: .environmentCheck, issue: issue)
        }
    }

    public func measureCurrentPoint() async {
        guard case .wizard(let step, _) = appState, case .measuringPoint(let position) = step else { return }
        let token = wizardSessionToken
        isWizardBusy = true
        lastAudioErrorMessage = nil
        wizardStatusText = "正在播放扫频并听取\(position.displayName)…"
        wizardProgress = 0.2

        do {
            try await ensureTapRunningForMeasurement()
        } catch {
            guard token == wizardSessionToken else { return }
            isWizardBusy = false
            let msg = Self.friendlyDiagnosticMessage(for: error)
            lastAudioErrorMessage = msg
            wizardStatusText = msg
            appState = .wizard(step: .measuringPoint(position), issue: .outputNotReady)
            return
        }
        guard token == wizardSessionToken else { return }

        guard let orchestrator, let mic = makeCaptureProvider() else {
            let sample = A3SampleAcousticFixtures.makeSampleProfile()
            let point = sample.measurements.first { $0.position == position } ?? MeasurementPoint(
                position: position, curve: sample.verificationReport.H_A_avg,
                snrDB: 28.0, psnrDB: 35.0, coherence20To300Hz: 0.94
            )
            recordAndAdvance(point, from: position)
            if position == .right { await runClosedLoopVerification() }
            return
        }
        do {
            let point = try await orchestrator.capturePoint(position, mic: mic)
            guard token == wizardSessionToken else { return }
            lastAudioErrorMessage = nil
            recordAndAdvance(point, from: position)
            if position == .right { await runClosedLoopVerification() }
        } catch {
            guard token == wizardSessionToken else { return }
            if Self.isCancellationError(error) { return }
            isWizardBusy = false
            let (issue, detail) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = detail
            wizardStatusText = detail
            appState = .wizard(step: .measuringPoint(position), issue: issue)
        }
    }

    private func recordAndAdvance(_ point: MeasurementPoint, from position: MeasurementPosition) {
        completedPoints.removeAll { $0.position == point.position }
        completedPoints.append(point)
        isWizardBusy = false
        switch position {
        case .center: appState = .wizard(step: .measuringPoint(.left), issue: nil)
        case .left: appState = .wizard(step: .measuringPoint(.right), issue: nil)
        case .right: break
        }
    }

    public func runClosedLoopVerification() async {
        let token = wizardSessionToken
        appState = .wizard(step: .closedLoopVerifying(round: 1), issue: nil)
        isWizardBusy = true
        wizardProgress = 0.55
        wizardStatusText = "正在开启实时校准，播放验证音实测真实效果…"

        lastAudioErrorMessage = nil
        do {
            try await ensureTapRunningForMeasurement()
        } catch {
            guard token == wizardSessionToken else { return }
            isWizardBusy = false
            let (issue, message) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = message
            appState = .wizard(step: .closedLoopVerifying(round: 1), issue: issue)
            return
        }
        guard token == wizardSessionToken else { return }

        let target = currentOutputDevice ?? A3SampleAcousticFixtures.sampleSpeaker
        let binding = OutputDeviceBinding(
            deviceUID: target.uid, deviceName: target.name,
            sampleRate: target.sampleRate, autoEnableOnConnect: autoEnableOnConnect
        )
        guard let orchestrator, let mic = makeCaptureProvider() else {
            finishClosedLoop(with: A3SampleAcousticFixtures.makeSampleProfile(device: target, intensity: selectedIntensity))
            return
        }
        do {
            let profile = try await orchestrator.runClosedLoopCalibration(
                points: completedPoints, mic: mic, targetDevice: binding, intensity: selectedIntensity
            )
            guard token == wizardSessionToken else { return }
            if profile.verificationReport.verified {
                finishClosedLoop(with: profile)
            } else {
                isWizardBusy = false
                appState = .wizard(step: .closedLoopVerifying(round: profile.verificationReport.convergedRounds), issue: .loopbackMismatch)
            }
        } catch {
            guard token == wizardSessionToken else { return }
            if Self.isCancellationError(error) { return }
            isWizardBusy = false
            let (issue, message) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = message
            appState = .wizard(step: .closedLoopVerifying(round: 1), issue: issue)
        }
    }

    private func finishClosedLoop(with profile: CalibrationProfile) {
        preWizardSnapshot = nil
        bypassedDeviceUIDs.remove(profile.deviceBinding.deviceUID)
        activeProfile = profile
        upsertSavedProfile(profile)
        selectedIntensity = profile.selectedIntensity
        loudnessAlignEnabled = profile.loudnessAlignEnabled
        previewBeforeCurve = profile.verificationReport.H_A_avg
        previewAfterCurve = profile.verificationReport.H_B_est
        isCalibratedB = true
        isWizardBusy = false
        showFirstTimeBanner = true
        wizardProgress = 1.0
        lastAudioErrorMessage = nil
        try? profileStore?.saveProfile(profile)
        if let preset = profile.activePreset {
            dspController?.applyPreset(preset, sampleRate: profile.deviceBinding.sampleRate)
            dspController?.setLoudnessAlign(enabled: loudnessAlignEnabled)
            dspController?.setABMode(calibratedB: true)
        }
        appState = .activeABPreview(isCalibratedB: true, intensity: selectedIntensity)
    }

    private func makeCaptureProvider() -> (any AudioCaptureProvider)? {
        guard let factory = captureProviderFactory else { return nil }
        return factory(selectedMicSource, availableInputDevices.first { $0.micSourceKind == selectedMicSource })
    }

    // MARK: - A/B Preview, Tiers, Reference Track & Uninstall

    private func ensureTapRunningAndApplyActiveProfile() async -> Bool {
        guard launchConfig.state == nil else { return true }
        if currentOutputDevice == nil {
            await refreshDevices()
        }
        if let profile = activeProfile, let preset = profile.presets[selectedIntensity] {
            let sr = currentOutputDevice?.sampleRate ?? profile.deviceBinding.sampleRate
            dspController?.updateSampleRate(sr)
            dspController?.applyPreset(preset, sampleRate: sr)
            dspController?.setLoudnessAlign(enabled: loudnessAlignEnabled)
        }
        guard let tap = tapController else { return true }
        if await tap.isRunning {
            return true
        }
        guard let targetUID = currentOutputDevice?.uid ?? activeProfile?.deviceBinding.deviceUID else {
            lastAudioErrorMessage = "未找到当前音箱输出设备，请确认音箱已连接并在系统声音设置中选中。"
            return false
        }
        do {
            try await tap.start(targetOutputDeviceUID: targetUID)
            let health = await tap.healthSnapshot()
            if health.tccSilenceDetected {
                lastAudioErrorMessage = "系统音频录制权限尚未放行（检测到静音保护），请在系统设置中勾选本应用。"
                appState = .silentTapRecovery
                return false
            }
            lastAudioErrorMessage = nil
            return true
        } catch {
            lastAudioErrorMessage = Self.friendlyDiagnosticMessage(for: error)
            isCalibratedB = false
            dspController?.setABMode(calibratedB: false)
            appState = .silentTapRecovery
            return false
        }
    }

    public func setABMode(calibratedB: Bool) {
        guard let profile = activeProfile else { return }
        if case .deviceDisconnected = appState { return }
        if calibratedB {
            bypassedDeviceUIDs.remove(profile.deviceBinding.deviceUID)
        } else {
            shouldResumeCalibrationOnReconnect = false
            bypassedDeviceUIDs.insert(profile.deviceBinding.deviceUID)
        }
        isCalibratedB = calibratedB
        dspController?.setABMode(calibratedB: calibratedB)
        appState = calibratedB ? .activeABPreview(isCalibratedB: true, intensity: selectedIntensity) : .bypassedOriginal
        if calibratedB, tapController != nil, launchConfig.state == nil {
            Task { [weak self] in
                await self?.setABModeAsync(calibratedB: true)
            }
        }
    }

    public func setABModeAsync(calibratedB: Bool) async {
        guard let profile = activeProfile else { return }
        if case .deviceDisconnected = appState { return }
        if calibratedB {
            bypassedDeviceUIDs.remove(profile.deviceBinding.deviceUID)
            guard await ensureTapRunningAndApplyActiveProfile() else { return }
            isCalibratedB = true
            dspController?.setABMode(calibratedB: true)
            appState = .activeABPreview(isCalibratedB: true, intensity: selectedIntensity)
        } else {
            shouldResumeCalibrationOnReconnect = false
            bypassedDeviceUIDs.insert(profile.deviceBinding.deviceUID)
            isCalibratedB = false
            dspController?.setABMode(calibratedB: false)
            appState = .bypassedOriginal
        }
    }

    public func setIntensity(_ intensity: CalibrationIntensity) {
        selectedIntensity = intensity
        guard var profile = activeProfile else { return }
        profile.selectedIntensity = intensity
        profile.updatedAt = Date()
        activeProfile = profile
        upsertSavedProfile(profile)
        try? profileStore?.saveProfile(profile)
        if let preset = profile.presets[intensity] {
            dspController?.applyPreset(preset, sampleRate: profile.deviceBinding.sampleRate)
        }
        if isCalibratedB { appState = .activeABPreview(isCalibratedB: true, intensity: intensity) }
    }

    public func setLoudnessAlign(_ enabled: Bool) {
        loudnessAlignEnabled = enabled
        dspController?.setLoudnessAlign(enabled: enabled)
        if var profile = activeProfile {
            profile.loudnessAlignEnabled = enabled
            profile.updatedAt = Date()
            activeProfile = profile
            upsertSavedProfile(profile)
            try? profileStore?.saveProfile(profile)
        }
    }

    public func toggleReferenceTrack() {
        if isPlayingReferenceTrack {
            stopReferenceTrackIfNeeded()
        } else if tapController == nil || launchConfig.state != nil {
            startReferenceTrackInjection()
        } else {
            Task { [weak self] in
                await self?.toggleReferenceTrackAsync()
            }
        }
    }

    public func toggleReferenceTrackAsync() async {
        if isPlayingReferenceTrack {
            stopReferenceTrackIfNeeded()
            return
        }
        guard await ensureTapRunningAndApplyActiveProfile() else { return }
        dspController?.setABMode(calibratedB: isCalibratedB)
        startReferenceTrackInjection()
    }

    private func startReferenceTrackInjection() {
        let telemetryRate = dspController?.readTelemetry().sampleRate ?? 0
        let sr = currentOutputDevice?.sampleRate
            ?? (telemetryRate > 0 ? telemetryRate : nil)
            ?? activeProfile?.deviceBinding.sampleRate
            ?? 48_000
        let track = ReferenceTrackSynthesizer.synthesizeAuditionLoop(sampleRate: sr)
        dspController?.startInjection(samples: track, channels: 2, loop: true)
        isPlayingReferenceTrack = true
    }

    public static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let orchErr = error as? CalibrationOrchestratorError, case .cancelled = orchErr { return true }
        if let micErr = error as? LocalMicCaptureError, case .cancelled = micErr { return true }
        return false
    }

    nonisolated public static func friendlyDiagnosticMessage(for error: Error) -> String {
        if let audioErr = error as? AudioEngineError {
            switch audioErr {
            case .deviceNotFound:
                return "未找到当前音箱输出设备，请确认音箱已连接并在系统声音设置中选中。"
            case .processTapCreationFailed, .selfProcessObjectUnavailable, .tapUIDUnavailable, .tapFormatUnavailable:
                return "无法接管系统声音输出，请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许本应用后重试。"
            case .aggregateDeviceCreationFailed, .ioProcCreationFailed, .deviceStartFailed:
                return "音箱音频通道启动失败，请检查音箱是否被其他独占音频软件占用，然后重试。"
            case .ioProcNotDeliveringCallbacks:
                return "音箱音频输出通道未收到实时回调，测试音无法发出，请检查音箱连接与系统音频录制权限后重试。"
            case .unsupportedStreamFormat:
                return "当前音箱的音频流格式暂不兼容，请切换标准输出格式后重试。"
            default:
                return audioErr.localizedDescription
            }
        }
        if let micErr = error as? LocalMicCaptureError {
            switch micErr {
            case .microphonePermissionDenied:
                return "尚未开启麦克风权限，请在“系统设置 → 隐私与安全性 → 麦克风”中勾选本应用，或改用手机扫码收音。"
            case .deviceNotFound:
                return "未找到选中的麦克风，请检查连接状态，或切换其他麦克风 / 手机扫码收音。"
            case .failedToBindInputDevice, .engineStartFailed, .invalidInputFormat:
                return "麦克风未能正常开启，请确认麦克风未被其他应用独占后重试，或改用手机扫码收音。"
            case .captureTimedOut:
                return "麦克风长时间未收到声音数据，请检查麦克风权限和设备连接后重试。"
            case .cancelled:
                return "本次收音已取消。"
            }
        }
        if let orchErr = error as? CalibrationOrchestratorError {
            return orchErr.localizedDescription
        }
        return "音频检测未能顺利完成：\(error.localizedDescription)"
    }

    public static func classifyMeasurementError(
        _ error: Error,
        selectedMicSource: MicSourceKind
    ) -> (AudioEnvironmentIssue, String) {
        let message = friendlyDiagnosticMessage(for: error)
        if error is AudioEngineError {
            return (.outputNotReady, message)
        }
        if let micErr = error as? LocalMicCaptureError {
            switch micErr {
            case .microphonePermissionDenied, .deviceNotFound, .captureTimedOut:
                return (.micSilent, message)
            case .failedToBindInputDevice, .engineStartFailed, .invalidInputFormat:
                return (.sweepFailed, message)
            case .cancelled:
                return (.sweepFailed, message)
            }
        }
        if let orchErr = error as? CalibrationOrchestratorError {
            switch orchErr {
            case .outputEngineNotLive:
                return (.outputNotReady, message)
            case .physicalVerificationFailed, .presetApplicationFailed:
                return (.loopbackMismatch, message)
            case .measurementQualityGateFailed, .missingCenterMeasurement, .cancelled:
                return (.sweepFailed, message)
            }
        }
        if selectedMicSource == .lanPhoneWeb {
            return (.phoneDisconnected, message)
        }
        return (.sweepFailed, message)
    }

    public func stopReferenceTrackIfNeeded() {
        guard isPlayingReferenceTrack else { return }
        dspController?.stopInjection()
        isPlayingReferenceTrack = false
    }

    public func restoreOriginalSound() async {
        stopReferenceTrackIfNeeded()
        shouldResumeCalibrationOnReconnect = false
        if let uid = activeProfile?.deviceBinding.deviceUID {
            bypassedDeviceUIDs.insert(uid)
        }
        isCalibratedB = false
        dspController?.setABMode(calibratedB: false)
        if activeProfile != nil { appState = .bypassedOriginal }
        await tapController?.stop()
    }
}
