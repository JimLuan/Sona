import AcousticDSP
import AppKit
import ServiceManagement
import AudioEngine
import Foundation
import SwiftUI

/// Hidden CLI launch states for deterministic native UI pixel verification.
public enum SnapshotStateKind: String, Sendable, Equatable, CaseIterable {
    case onboarding = "onboarding"
    case silentTap = "silent-tap"
    case empty = "empty"
    case disconnected = "disconnected"
    case wizardQR = "wizard-qr"
    case wizardVerify = "wizard-verify"
    case activeAB = "active-ab"
    case activeABPro = "active-ab-pro"
    case menubarPopover = "menubar-popover"
}

public enum SnapshotAppearanceKind: String, Sendable, Equatable {
    case light
    case dark
}

public struct SnapshotLaunchConfig: Sendable, Equatable {
    public let state: SnapshotStateKind?
    public let appearance: SnapshotAppearanceKind?

    public init(state: SnapshotStateKind? = nil, appearance: SnapshotAppearanceKind? = nil) {
        self.state = state
        self.appearance = appearance
    }

    public var shouldAutoShowMenuBarPopover: Bool { state == .menubarPopover }

    public static func parse(arguments: [String] = CommandLine.arguments) -> SnapshotLaunchConfig {
        var parsedState: SnapshotStateKind?
        var parsedAppearance: SnapshotAppearanceKind?
        var i = 1
        while i < arguments.count {
            if arguments[i] == "--snapshot-state", i + 1 < arguments.count {
                parsedState = SnapshotStateKind(rawValue: arguments[i + 1])
                i += 2
            } else if arguments[i] == "--snapshot-appearance", i + 1 < arguments.count {
                parsedAppearance = SnapshotAppearanceKind(rawValue: arguments[i + 1])
                i += 2
            } else {
                i += 1
            }
        }
        return SnapshotLaunchConfig(state: parsedState, appearance: parsedAppearance)
    }
}

/// Deterministic acoustic fixtures used by snapshot verification and protocol-only previews.
public enum A3SampleAcousticFixtures {
    public static let sampleSpeaker = AudioDeviceDescriptor(
        deviceID: 101, uid: "a3-soundbar-usb-001", name: "桌面音箱",
        sampleRate: 48_000, channelCount: 2, isInput: false, isOutput: true, isDefault: true
    )
    public static let sampleBuiltInSpeaker = AudioDeviceDescriptor(
        deviceID: 102, uid: "builtin-macbook-speakers", name: "MacBook 扬声器",
        sampleRate: 48_000, channelCount: 2, isInput: false, isOutput: true, isDefault: false
    )
    public static let sampleIPhoneMic = AudioDeviceDescriptor(
        deviceID: 201, uid: "continuity-iphone-mic", name: "iPhone 连续互通麦克风",
        sampleRate: 48_000, channelCount: 1, isInput: true, isOutput: false,
        micSourceKind: .continuityCamera, isDefault: false
    )
    public static let sampleBuiltInMic = AudioDeviceDescriptor(
        deviceID: 202, uid: "builtin-mac-mic", name: "Mac 内置麦克风",
        sampleRate: 48_000, channelCount: 1, isInput: true, isOutput: false,
        micSourceKind: .builtInMac, isDefault: true
    )

    public static func makeDemoLanURL(token: String) -> URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = "a3-mic.local"
        c.port = 54_888
        c.path = "/"
        c.queryItems = [URLQueryItem(name: "token", value: token)]
        return c.url!
    }

    public static func makeSampleProfile(
        device: AudioDeviceDescriptor = sampleSpeaker,
        intensity: CalibrationIntensity = .standard
    ) -> CalibrationProfile {
        let freqs: [Double] = [
            20, 25, 31.5, 40, 50, 63, 68, 80, 100, 125, 142, 160,
            200, 250, 315, 400, 500, 630, 800, 1000, 1600, 2500, 4000, 8000, 12500, 16000, 20000
        ]
        let targetDB = freqs.map { f in
            f <= 200 ? (1.2 - 0.5 * log2(f / 20.0) * 0.25) : max(-1.8, -0.45 * log2(f / 200.0))
        }
        let beforeDB = freqs.enumerated().map { i, f in
            targetDB[i]
                + 8.4 * exp(-pow((log2(f / 68.0)) / 0.22, 2))
                + 5.6 * exp(-pow((log2(f / 142.0)) / 0.20, 2))
                - 2.6 * exp(-pow((log2(f / 102.0)) / 0.14, 2))
        }
        let afterDB = freqs.enumerated().map { i, f in
            targetDB[i]
                + 1.1 * exp(-pow((log2(f / 68.0)) / 0.22, 2))
                + 0.8 * exp(-pow((log2(f / 142.0)) / 0.20, 2))
                - 2.4 * exp(-pow((log2(f / 102.0)) / 0.14, 2))
        }
        let curveA = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: beforeDB)
        let curveB = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: afterDB)
        let curveT = FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: targetDB)
        let report = ClosedLoopVerificationReport(
            H_A_center: curveA, H_A_avg: curveA, H_B_center: curveB, H_B_est: curveB, targetCurve: curveT,
            primaryPeakFrequencyHz: 68.0, predictedPeakReductionDB: -7.5, effectivePeakReductionDB: -7.3,
            peakExcessBeforeDB: 8.4, peakExcessAfterDB: 1.1, stdDevBeforeDB: 3.4, stdDevAfterDB: 0.9,
            midHighDeltaDB: 0.12, smoothnessImprovementPercent: 74, flatRoomBypass: false,
            convergedRounds: 2, verified: true
        )
        let presets: [CalibrationIntensity: FilterPreset] = [
            .gentle: FilterPreset(intensity: .gentle, sections: [
                BiquadSection(frequencyHz: 68.0, gainDB: -5.2, q: 3.4),
                BiquadSection(frequencyHz: 142.0, gainDB: -3.6, q: 4.1),
            ], makeupGainDB: 0.8),
            .standard: FilterPreset(intensity: .standard, sections: [
                BiquadSection(frequencyHz: 68.0, gainDB: -7.4, q: 3.8),
                BiquadSection(frequencyHz: 142.0, gainDB: -4.9, q: 4.4),
                BiquadSection(frequencyHz: 215.0, gainDB: -2.1, q: 3.2),
            ], makeupGainDB: 1.2),
            .strong: FilterPreset(intensity: .strong, sections: [
                BiquadSection(frequencyHz: 68.0, gainDB: -8.6, q: 4.1),
                BiquadSection(frequencyHz: 142.0, gainDB: -5.8, q: 4.6),
                BiquadSection(frequencyHz: 215.0, gainDB: -2.9, q: 3.6),
            ], makeupGainDB: 1.5),
        ]
        let binding = OutputDeviceBinding(
            deviceUID: device.uid, deviceName: device.name,
            sampleRate: device.sampleRate, autoEnableOnConnect: true
        )
        let points = MeasurementPosition.allCases.map {
            MeasurementPoint(position: $0, curve: curveA, snrDB: 28.5, psnrDB: 36.2, coherence20To300Hz: 0.94)
        }
        return CalibrationProfile(
            deviceBinding: binding, selectedIntensity: intensity, verifiedIntensity: .standard, presets: presets,
            micSource: .continuityCamera, measurements: points,
            verificationReport: report, loudnessAlignEnabled: true
        )
    }

    /// Synthesizes a 4-second rhythmic bass/kick reference loop routed through the live DSP injector.
    public static func makeReferenceBassTrack(sampleRate: Double = 48_000) -> [Float] {
        let count = Int(sampleRate * 4.0)
        var samples = [Float](repeating: 0, count: count)
        let bassNotes: [Double] = [55.0, 68.0, 82.4, 110.0, 68.0, 73.4, 98.0, 65.4]
        let beatLength = Int(sampleRate * 0.5)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let localT = Double(i % beatLength) / sampleRate
            let kick = sin(2.0 * .pi * (46.0 + 74.0 * exp(-localT * 28.0)) * localT) * exp(-localT * 14.0) * 0.42
            let f = bassNotes[min(bassNotes.count - 1, i / beatLength)]
            let bass = (sin(2.0 * .pi * f * t) + 0.35 * sin(4.0 * .pi * f * t)) * min(1.0, localT / 0.02) * exp(-localT * 2.2) * 0.28
            samples[i] = Float(max(-0.85, min(0.85, kick + bass)))
        }
        return samples
    }
}

/// Root router view connecting AppViewModel state machine to the native macOS views.
public struct RootContentView: View {
    @ObservedObject var viewModel: AppViewModel

    public init(viewModel: AppViewModel) { self.viewModel = viewModel }

    public var body: some View {
        Group {
            if viewModel.isBootstrapping {
                VStack(spacing: 14) {
                    Spacer()
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(DesignTokens.accentCalibrated)
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        viewModel.activeProfile != nil
                            ? "正在恢复「\(viewModel.boundDeviceName)」校准状态…"
                            : "正在检测音频环境…"
                    )
                    .font(DesignTokens.fontBodyMedium)
                    .foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch viewModel.appState {
                case .onboardingPermissions:
                    OnboardingView(viewModel: viewModel, isSilentTapRecovery: false)
                case .silentTapRecovery:
                    OnboardingView(viewModel: viewModel, isSilentTapRecovery: true)
                case .wizard(let step, let issue):
                    WizardView(viewModel: viewModel, step: step, issue: issue)
                case .emptyUncalibrated, .deviceDisconnected, .activeABPreview, .bypassedOriginal:
                    ABWorkspaceView(viewModel: viewModel)
                }
            }
        }
        .padding(.leading, DesignTokens.windowHorizontalPadding)
        .padding(.trailing, DesignTokens.windowHorizontalPadding)
        .padding(.top, DesignTokens.windowTopPadding)
        .padding(.bottom, DesignTokens.windowBottomPadding)
        .frame(
            minWidth: DesignTokens.windowMinWidth, idealWidth: DesignTokens.windowDefaultWidth,
            minHeight: DesignTokens.windowMinHeight, idealHeight: DesignTokens.windowDefaultHeight
        )
        .background(DesignTokens.surfaceCanvas.ignoresSafeArea())
        .sheet(isPresented: $viewModel.showSettingsSheet) { SettingsSheetView(viewModel: viewModel) }
        .sheet(isPresented: $viewModel.showHelpSheet) { HelpPermissionsSheetView(viewModel: viewModel) }
        .task { await viewModel.bootstrap() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await viewModel.handleApplicationDidBecomeActive() }
        }
    }
}

/// Production dependency assembly for SonaApp.
/// Normal launches wire concrete `AudioEngine` implementations; deterministic `--snapshot-state`
/// launches intentionally bypass hardware taps, servers, and storage so UI snapshots remain pure.
public enum SonaAppDependencyAssembly {
    static func parseCLIValue(_ flag: String, arguments: [String] = CommandLine.arguments) -> String? {
        guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else { return nil }
        return arguments[idx + 1]
    }

    static func isolatedDefaultsSuiteName(for directoryURL: URL) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in directoryURL.standardizedFileURL.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return "\(AudioEngineConstants.bundleIdentifier).isolated.\(String(hash, radix: 16))"
    }

    @MainActor
    public static func makeViewModel(
        launchConfig: SnapshotLaunchConfig = .parse(),
        profileBaseDirectoryURL: URL? = nil,
        userDefaultsSuiteName: String? = nil,
        tlsStorageDirectory: URL? = nil,
        cleanUninstaller: CleanUninstaller? = nil,
        permissionProbe: (any SystemPermissionProbing)? = nil,
        arguments: [String] = CommandLine.arguments
    ) -> AppViewModel {
        if launchConfig.state != nil {
            return AppViewModel(launchConfig: launchConfig)
        }

        let cliProfileDir = parseCLIValue("--profile-dir", arguments: arguments).map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        let resolvedProfileDir = profileBaseDirectoryURL ?? cliProfileDir
        let resolvedSuiteName = userDefaultsSuiteName
            ?? cleanUninstaller?.userDefaultsSuiteName
            ?? (cliProfileDir.map { isolatedDefaultsSuiteName(for: $0) })
            ?? AudioEngineConstants.bundleIdentifier
        let resolvedTLSDir = tlsStorageDirectory ?? cliProfileDir?.appendingPathComponent("tls", isDirectory: true)

        let dspEngine = try? RealtimeDSPEngine()
        let tapController = dspEngine.map { ProcessTapController(dspEngine: $0) }
        let deviceMonitor = OutputDeviceMonitor()
        let lanMicServer = LanWebMicServer(tlsStorageDirectory: resolvedTLSDir)
        let profileStore = ProfileStore(
            baseDirectoryURL: resolvedProfileDir,
            userDefaultsSuiteName: resolvedSuiteName
        )
        let orchestrator = dspEngine.map {
            CalibrationOrchestrator(
                dspController: $0,
                tapController: tapController,
                profileStore: profileStore
            )
        }
        let uninstaller = cleanUninstaller ?? CleanUninstaller(
            appSupportURL: resolvedProfileDir,
            userDefaultsSuiteName: resolvedSuiteName
        )
        let simulateUngranted = arguments.contains("--gui-e2e-simulate-ungranted")
        let resolvedProbe: any SystemPermissionProbing = permissionProbe
            ?? (simulateUngranted ? SimulatedUngrantedPermissionProbe() : LiveSystemPermissionProbe(tapController: tapController))
        let simulatedEnvIssue = parseCLIValue("--gui-e2e-simulate-env-issue", arguments: arguments)
            .flatMap { AudioEnvironmentIssue(rawValue: $0) }

        let captureFactory: @Sendable (MicSourceKind, AudioDeviceDescriptor?) -> any AudioCaptureProvider = { kind, descriptor in
            switch kind {
            case .lanPhoneWeb:
                return LanWebMicCaptureProvider(session: lanMicServer)
            case .continuityCamera, .usbMeasurement, .builtInMac:
                if let descriptor {
                    return LocalMicCapture(descriptor: descriptor)
                }
                return LocalMicCapture(
                    deviceID: 0,
                    deviceUID: "",
                    displayName: kind.displayName,
                    sourceKind: kind
                )
            }
        }

        return AppViewModel(
            dspController: dspEngine,
            tapController: tapController,
            deviceMonitor: deviceMonitor,
            lanMicProvider: lanMicServer,
            profileStore: profileStore,
            orchestrator: orchestrator,
            captureProviderFactory: captureFactory,
            cleanUninstaller: uninstaller,
            permissionProbe: resolvedProbe,
            simulatedEnvironmentIssue: simulatedEnvIssue,
            launchConfig: launchConfig
        )
    }
}

@MainActor
final class SonaAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let viewModel: AppViewModel

    init(launchConfig: SnapshotLaunchConfig = .parse()) {
        self.viewModel = SonaAppDependencyAssembly.makeViewModel(launchConfig: launchConfig)
        super.init()
    }
    internal private(set) var mainWindow: NSWindow?
    private var menuBarController: MenuBarController?
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let appearance = viewModel.launchConfig.appearance {
            NSApp.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        }
        setupSignalHandlers()
        menuBarController = MenuBarController(
            viewModel: viewModel,
            onOpenMainWindow: { [weak self] in self?.showMainWindow() },
            onQuitApp: { [weak self] in
                Task { @MainActor in
                    await self?.viewModel.restoreOriginalSound()
                    NSApp.terminate(nil)
                }
            }
        )
        setupMainWindow()

        if viewModel.launchConfig.shouldAutoShowMenuBarPopover {
            mainWindow?.orderOut(nil)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.menuBarController?.showPopoverProgrammatically()
            }
        } else {
            showMainWindow()
            if let guiOutDir = LiveGUIEndToEndRunner.parseOutputDir(), let window = mainWindow {
                LiveGUIEndToEndRunner.run(window: window, viewModel: viewModel, outputDir: guiOutDir)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor in
            await viewModel.handleApplicationDidBecomeActive()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel.stopReferenceTrackIfNeeded()
        let vm = viewModel
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor in
            await vm.restoreOriginalSound()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 0.4)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    private func setupMainWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: DesignTokens.windowDefaultWidth, height: DesignTokens.windowDefaultHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = A3Constants.appDisplayName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        let hostingController = NSHostingController(rootView: RootContentView(viewModel: viewModel))
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        window.minSize = NSSize(width: DesignTokens.windowMinWidth, height: DesignTokens.windowMinHeight)
        window.setContentSize(NSSize(width: DesignTokens.windowDefaultWidth, height: DesignTokens.windowDefaultHeight))
        window.delegate = self
        window.center()
        self.mainWindow = window
    }

    private func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                await self?.viewModel.restoreOriginalSound()
                NSApp.terminate(nil)
            }
        }
        source.resume()
        self.sigtermSource = source
    }
}

@main
struct SonaMain {
    static func main() {
        if CommandLine.arguments.contains("--run-real-selftest") {
            RealSelfTestRunner.runAndExit()
        }
        if CommandLine.arguments.contains("--serve-lan-mic-selftest") {
            RealSelfTestRunner.runLanMicServerForLiveVerification()
        }
        if CommandLine.arguments.contains("--run-live-acoustic-wizard-test") {
            RealSelfTestRunner.runLiveAcousticWizardTestAndExit()
        }
        if CommandLine.arguments.contains("--run-audio-ear-check") {
            AudioEarRunner.runAndExit()
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = SonaAppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            app.run()
        }
    }
}

// MARK: - AppViewModel Settings, Uninstall & Snapshot Helpers

extension AppViewModel {
    public func setAutoEnableOnConnect(_ enabled: Bool) async {
        autoEnableOnConnect = enabled
        if var profile = activeProfile {
            let b = profile.deviceBinding
            profile.deviceBinding = OutputDeviceBinding(
                deviceUID: b.deviceUID, deviceName: b.deviceName, sampleRate: b.sampleRate,
                autoEnableOnConnect: enabled, boundAt: b.boundAt
            )
            profile.updatedAt = Date()
            activeProfile = profile
            upsertSavedProfile(profile)
            try? profileStore?.saveProfile(profile)
        }
        await reconcileActiveDeviceAndProfile()
    }

    public func rebindOutputDevice(_ device: AudioDeviceDescriptor) async {
        currentOutputDevice = device
        if var profile = activeProfile {
            let oldUID = profile.deviceBinding.deviceUID
            profile.deviceBinding = OutputDeviceBinding(
                deviceUID: device.uid, deviceName: device.name,
                sampleRate: device.sampleRate, autoEnableOnConnect: autoEnableOnConnect
            )
            profile.updatedAt = Date()
            if oldUID != device.uid {
                try? profileStore?.deleteProfile(forDeviceUID: oldUID)
                savedProfiles.removeAll { $0.deviceBinding.deviceUID == oldUID }
            }
            activeProfile = profile
            upsertSavedProfile(profile)
            try? profileStore?.saveProfile(profile)
        }
        await reconcileActiveDeviceAndProfile()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLogin = enabled
        guard launchConfig.state == nil else { return }
        if enabled { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
    }

    public func performFullUninstall(recycleAppBundle: Bool = true) async {
        stopReferenceTrackIfNeeded()
        await lanMicProvider?.stopSession()
        if launchAtLogin { setLaunchAtLogin(false) }

        if launchConfig.state == nil,
           let cleanUninstaller,
           let tapController,
           let dspController,
           let profileStore {
            _ = try? await cleanUninstaller.performFullUninstallCleanup(
                tapController: tapController,
                dspEngine: dspController,
                profileStore: profileStore
            )
            isCalibratedB = false
        } else {
            await restoreOriginalSound()
            try? profileStore?.clearAllData()
        }

        activeProfile = nil
        savedProfiles = []
        appState = .emptyUncalibrated
        guard recycleAppBundle, launchConfig.state == nil else {
            uninstallStatusMessage = "所有校准配置与缓存已彻底清理，已恢复系统原声。"
            return
        }
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            NSWorkspace.shared.recycle([bundleURL]) { [weak self] _, error in
                Task { @MainActor in
                    if error != nil {
                        self?.uninstallStatusMessage = "配置已全部清除并已恢复原声，请直接推出磁盘映像即可。"
                    } else {
                        NSApp.terminate(nil)
                    }
                }
            }
        } else {
            uninstallStatusMessage = "配置已全部清除并已恢复原声。"
        }
    }

    // MARK: - Deterministic Snapshot States

    func applySnapshotState(_ state: SnapshotStateKind) {
        availableOutputDevices = [A3SampleAcousticFixtures.sampleSpeaker, A3SampleAcousticFixtures.sampleBuiltInSpeaker]
        availableInputDevices = [A3SampleAcousticFixtures.sampleIPhoneMic, A3SampleAcousticFixtures.sampleBuiltInMic]
        currentOutputDevice = A3SampleAcousticFixtures.sampleSpeaker
        let sampleProfile = A3SampleAcousticFixtures.makeSampleProfile()
        audioCaptureGranted = (state != .onboarding)
        microphoneGranted = (state != .onboarding)
        audioCapturePermissionState = audioCaptureGranted ? .granted : .notDetermined
        microphonePermissionState = microphoneGranted ? .granted : .notDetermined

        switch state {
        case .onboarding:
            appState = .onboardingPermissions
        case .silentTap:
            appState = .silentTapRecovery
        case .empty:
            activeProfile = nil
            appState = .emptyUncalibrated
        case .disconnected:
            activeProfile = sampleProfile
            currentOutputDevice = A3SampleAcousticFixtures.sampleBuiltInSpeaker
            isCalibratedB = false
            appState = .deviceDisconnected(boundDeviceName: sampleProfile.deviceBinding.deviceName)
        case .wizardQR:
            selectedMicSource = .lanPhoneWeb
            lanSessionInfo = LanMicSessionInfo(
                url: A3SampleAcousticFixtures.makeDemoLanURL(token: "a3verify2026"),
                token: "a3verify2026", isClientConnected: false
            )
            appState = .wizard(step: .selectMic, issue: nil)
        case .wizardVerify:
            completedPoints = sampleProfile.measurements
            previewBeforeCurve = sampleProfile.verificationReport.H_A_avg
            previewAfterCurve = sampleProfile.verificationReport.H_B_est
            detectedPeakCount = 2
            wizardProgress = 0.68
            wizardStatusText = "请保持手机在正中位置不动（约 4 秒）"
            appState = .wizard(step: .closedLoopVerifying(round: 1), issue: nil)
        case .activeAB, .menubarPopover, .activeABPro:
            activeProfile = sampleProfile
            isCalibratedB = true
            selectedIntensity = .standard
            showProCurveDetails = (state == .activeABPro)
            appState = .activeABPreview(isCalibratedB: true, intensity: .standard)
        }
    }
}
