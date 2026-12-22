import AcousticDSP
import AppKit
import AudioEngine
import AVFoundation
import Foundation
import ServiceManagement
import SwiftUI

/// Main application view model strictly dependent on AudioEngineProtocols.
@MainActor
public final class AppViewModel: ObservableObject {
    @Published public var appState: AppCalibrationState = .onboardingPermissions
    @Published public var audioCaptureGranted: Bool = false
    @Published public var microphoneGranted: Bool = false
    @Published public var skippedMacMicrophoneForPhone: Bool = false

    @Published public var availableOutputDevices: [AudioDeviceDescriptor] = []
    @Published public var availableInputDevices: [AudioDeviceDescriptor] = []
    @Published public var currentOutputDevice: AudioDeviceDescriptor?

    @Published public var activeProfile: CalibrationProfile?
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

    private var deviceMonitorTask: Task<Void, Never>?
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
        self.launchConfig = launchConfig
        self.audioCaptureGranted = audioCaptureGranted
        self.microphoneGranted = microphoneGranted
        if let snapshotState = launchConfig.state {
            applySnapshotState(snapshotState)
        }
    }

    deinit { deviceMonitorTask?.cancel() }

    // MARK: - Computed Helpers

    public var boundDeviceName: String {
        activeProfile?.deviceBinding.deviceName
            ?? currentOutputDevice?.name
            ?? A3SampleAcousticFixtures.sampleSpeaker.name
    }

    public var isOnboardingReady: Bool {
        audioCaptureGranted && (microphoneGranted || skippedMacMicrophoneForPhone)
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
        await refreshDevices()
        if let saved = try? profileStore?.loadProfile() {
            activeProfile = saved
            selectedIntensity = saved.selectedIntensity
            loudnessAlignEnabled = saved.loudnessAlignEnabled
            autoEnableOnConnect = saved.deviceBinding.autoEnableOnConnect
        }
        if !isOnboardingReady {
            appState = .onboardingPermissions
            startDeviceMonitoring()
            return
        }
        await reconcileActiveDeviceAndProfile()
        startDeviceMonitoring()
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

    public func handleOutputDeviceChanged(_ device: AudioDeviceDescriptor?) async {
        currentOutputDevice = device
        await reconcileActiveDeviceAndProfile()
    }

    public func reconcileActiveDeviceAndProfile() async {
        guard let profile = activeProfile else {
            if isOnboardingReady {
                if case .onboardingPermissions = appState { appState = .emptyUncalibrated }
                else if case .deviceDisconnected = appState { appState = .emptyUncalibrated }
            }
            return
        }
        if autoEnableOnConnect && currentOutputDevice?.uid != profile.deviceBinding.deviceUID {
            stopReferenceTrackIfNeeded()
            dspController?.setABMode(calibratedB: false)
            await tapController?.stop()
            isCalibratedB = false
            appState = .deviceDisconnected(boundDeviceName: profile.deviceBinding.deviceName)
            return
        }
        if case .wizard = appState { return }
        if case .silentTapRecovery = appState { return }

        if let preset = profile.presets[selectedIntensity] {
            let sr = currentOutputDevice?.sampleRate ?? profile.deviceBinding.sampleRate
            dspController?.updateSampleRate(sr)
            dspController?.applyPreset(preset, sampleRate: sr)
            dspController?.setLoudnessAlign(enabled: loudnessAlignEnabled)
        }
        if let targetUID = currentOutputDevice?.uid ?? Optional(profile.deviceBinding.deviceUID) {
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
            appState = .silentTapRecovery
            return
        }
        dspController?.setABMode(calibratedB: isCalibratedB)
        appState = isCalibratedB
            ? .activeABPreview(isCalibratedB: true, intensity: selectedIntensity)
            : .bypassedOriginal
    }

    // MARK: - Onboarding & TCC Silent Tap Recovery

    public func requestAudioCapturePermission() {
        if launchConfig.state == nil, let tap = tapController {
            Task { [weak self] in
                guard let self else { return }
                if self.currentOutputDevice == nil { await self.refreshDevices() }
                if let target = self.currentOutputDevice {
                    // Trigger macOS System Audio Capture TCC prompt once cleanly.
                    do {
                        try await tap.start(targetOutputDeviceUID: target.uid)
                        await tap.stop()
                        self.lastAudioErrorMessage = nil
                    } catch {
                        self.lastAudioErrorMessage = Self.friendlyDiagnosticMessage(for: error)
                    }
                }
            }
        }
        audioCaptureGranted = true
        completeOnboardingIfReady()
    }

    public func requestMicrophonePermission() async {
        if launchConfig.state != nil || orchestrator == nil {
            microphoneGranted = true
            completeOnboardingIfReady()
            return
        }
        microphoneGranted = await AVCaptureDevice.requestAccess(for: .audio)
        completeOnboardingIfReady()
    }

    public func skipMacMicrophoneForPhone() {
        skippedMacMicrophoneForPhone = true
        selectedMicSource = .lanPhoneWeb
        completeOnboardingIfReady()
    }

    public func completeOnboardingIfReady() {
        guard isOnboardingReady else { return }
        if let profile = activeProfile {
            if autoEnableOnConnect && currentOutputDevice?.uid != profile.deviceBinding.deviceUID {
                appState = .deviceDisconnected(boundDeviceName: profile.deviceBinding.deviceName)
            } else {
                appState = .activeABPreview(isCalibratedB: isCalibratedB, intensity: selectedIntensity)
            }
        } else {
            appState = .emptyUncalibrated
        }
    }

    public func handleTapHealthUpdate(_ snapshot: TapHealthSnapshot) {
        if snapshot.tccSilenceDetected {
            stopReferenceTrackIfNeeded()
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

    public func recheckSilentTapRecovery() async {
        if let health = await tapController?.healthSnapshot(), health.tccSilenceDetected {
            appState = .silentTapRecovery
            return
        }
        audioCaptureGranted = true
        if activeProfile != nil { await reconcileActiveDeviceAndProfile() }
        else { appState = .emptyUncalibrated }
    }

    // MARK: - Calibration Wizard Flow

    public func startWizard() async {
        stopReferenceTrackIfNeeded()
        completedPoints = []
        wizardProgress = 0
        wizardStatusText = ""
        await refreshDevices()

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
        if source == .lanPhoneWeb {
            await startLanMicSessionIfNeeded()
        } else {
            await lanMicProvider?.stopSession()
            lanSessionInfo = nil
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
        await orchestrator?.cancel()
        await lanMicProvider?.stopSession()
        isWizardBusy = false
        if activeProfile != nil { await reconcileActiveDeviceAndProfile() }
        else { appState = .emptyUncalibrated }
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
        appState = .wizard(step: .environmentCheck, issue: nil)
        isWizardBusy = true
        lastAudioErrorMessage = nil
        wizardStatusText = "正在检测环境安静度与音箱音量…"
        wizardProgress = 0.35

        do {
            try await ensureTapRunningForMeasurement()
        } catch {
            isWizardBusy = false
            let msg = Self.friendlyDiagnosticMessage(for: error)
            lastAudioErrorMessage = msg
            wizardStatusText = msg
            appState = .wizard(step: .environmentCheck, issue: .loopbackMismatch)
            return
        }

        guard let orchestrator, let mic = makeCaptureProvider() else {
            wizardProgress = 1.0
            wizardStatusText = "环境安静度与音量状态良好"
            isWizardBusy = false
            appState = .wizard(step: .measuringPoint(.center), issue: nil)
            return
        }
        do {
            let result = try await orchestrator.runEnvironmentCheck(mic: mic)
            isWizardBusy = false
            if result.passed {
                wizardProgress = 1.0
                lastAudioErrorMessage = nil
                wizardStatusText = "环境安静度与音量状态良好"
                appState = .wizard(step: .measuringPoint(.center), issue: nil)
            } else {
                lastAudioErrorMessage = nil
                appState = .wizard(step: .environmentCheck, issue: result.issue ?? .tooNoisy)
            }
        } catch {
            isWizardBusy = false
            let (issue, detail) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = detail
            wizardStatusText = detail
            appState = .wizard(step: .environmentCheck, issue: issue)
        }
    }

    public func measureCurrentPoint() async {
        guard case .wizard(let step, _) = appState, case .measuringPoint(let position) = step else { return }
        isWizardBusy = true
        lastAudioErrorMessage = nil
        wizardStatusText = "正在听取「\(position.displayName)」声音… 请保持安静"

        do {
            try await ensureTapRunningForMeasurement()
        } catch {
            isWizardBusy = false
            let msg = Self.friendlyDiagnosticMessage(for: error)
            lastAudioErrorMessage = msg
            wizardStatusText = msg
            appState = .wizard(step: .measuringPoint(position), issue: .loopbackMismatch)
            return
        }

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
            lastAudioErrorMessage = nil
            recordAndAdvance(point, from: position)
            if position == .right { await runClosedLoopVerification() }
        } catch {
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
        appState = .wizard(step: .closedLoopVerifying(round: 1), issue: nil)
        isWizardBusy = true
        wizardProgress = 0.55
        wizardStatusText = "正在开启实时校准，播放验证音实测真实效果…"

        lastAudioErrorMessage = nil
        do {
            try await ensureTapRunningForMeasurement()
        } catch {
            isWizardBusy = false
            let (issue, message) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = message
            appState = .wizard(step: .closedLoopVerifying(round: 1), issue: issue)
            return
        }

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
            if profile.verificationReport.verified {
                finishClosedLoop(with: profile)
            } else {
                isWizardBusy = false
                appState = .wizard(step: .closedLoopVerifying(round: profile.verificationReport.convergedRounds), issue: .loopbackMismatch)
            }
        } catch {
            isWizardBusy = false
            let (issue, message) = Self.classifyMeasurementError(error, selectedMicSource: selectedMicSource)
            lastAudioErrorMessage = message
            appState = .wizard(step: .closedLoopVerifying(round: 1), issue: issue)
        }
    }

    private func finishClosedLoop(with profile: CalibrationProfile) {
        activeProfile = profile
        selectedIntensity = profile.selectedIntensity
        loudnessAlignEnabled = profile.loudnessAlignEnabled
        previewBeforeCurve = profile.verificationReport.H_A_avg
        previewAfterCurve = profile.verificationReport.H_B_est
        isCalibratedB = true
        isWizardBusy = false
        showFirstTimeBanner = true
        wizardProgress = 1.0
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

    public func setABMode(calibratedB: Bool) {
        guard activeProfile != nil else { return }
        if case .deviceDisconnected = appState { return }
        isCalibratedB = calibratedB
        dspController?.setABMode(calibratedB: calibratedB)
        appState = calibratedB ? .activeABPreview(isCalibratedB: true, intensity: selectedIntensity) : .bypassedOriginal
    }

    public func setIntensity(_ intensity: CalibrationIntensity) {
        selectedIntensity = intensity
        guard var profile = activeProfile else { return }
        profile.selectedIntensity = intensity
        profile.updatedAt = Date()
        activeProfile = profile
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
            try? profileStore?.saveProfile(profile)
        }
    }

    public func toggleReferenceTrack() {
        if isPlayingReferenceTrack {
            stopReferenceTrackIfNeeded()
        } else {
            let telemetryRate = dspController?.readTelemetry().sampleRate ?? 0
            let sr = currentOutputDevice?.sampleRate
                ?? (telemetryRate > 0 ? telemetryRate : nil)
                ?? activeProfile?.deviceBinding.sampleRate
                ?? 48_000
            let track = ReferenceTrackSynthesizer.synthesizeAuditionLoop(sampleRate: sr)
            dspController?.startInjection(samples: track, channels: 2, loop: true)
            isPlayingReferenceTrack = true
        }
    }

    public static func friendlyDiagnosticMessage(for error: Error) -> String {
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
            return (.loopbackMismatch, message)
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
            case .physicalVerificationFailed, .presetApplicationFailed, .outputEngineNotLive:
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
        isCalibratedB = false
        dspController?.setABMode(calibratedB: false)
        await tapController?.stop()
        if activeProfile != nil { appState = .bypassedOriginal }
    }
}
