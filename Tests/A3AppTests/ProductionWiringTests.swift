import AcousticDSP
import AudioEngine
import Foundation
import Testing
@testable import A3App

@Suite("A3App Production Wiring Integration")
@MainActor
struct ProductionWiringTests {
    @Test("Normal launch assembles all concrete AudioEngine dependencies without physical hardware")
    func productionAssemblyWiresAllConcreteDependencies() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-wiring-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let customUninstaller = CleanUninstaller(
            appSupportURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            cachesURL: tempRoot.appendingPathComponent("Caches", isDirectory: true),
            preferencesPlistURL: tempRoot.appendingPathComponent("Prefs.plist"),
            userDefaultsSuiteName: "com.a3acoustic.calibrator.test.\(UUID().uuidString)"
        )

        let vm = A3AppDependencyAssembly.makeViewModel(
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            profileBaseDirectoryURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            cleanUninstaller: customUninstaller
        )

        #expect(vm.dspController is RealtimeDSPEngine)
        #expect(vm.tapController is ProcessTapController)
        #expect(vm.deviceMonitor is OutputDeviceMonitor)
        #expect(vm.lanMicProvider is LanWebMicServer)
        #expect(vm.profileStore is ProfileStore)
        #expect(vm.orchestrator is CalibrationOrchestrator)
        #expect(vm.cleanUninstaller != nil)
        #expect(vm.captureProviderFactory != nil)

        let factory = try #require(vm.captureProviderFactory)
        let lanProvider = factory(.lanPhoneWeb, nil)
        #expect(lanProvider is LanWebMicCaptureProvider)
        #expect(lanProvider.sourceKind == .lanPhoneWeb)

        let continuityProvider = factory(.continuityCamera, A3SampleAcousticFixtures.sampleIPhoneMic)
        #expect(continuityProvider is LocalMicCapture)
        #expect(continuityProvider.sourceKind == .continuityCamera)
        #expect(continuityProvider.displayName == A3SampleAcousticFixtures.sampleIPhoneMic.name)

        let builtInFallback = factory(.builtInMac, nil)
        #expect(builtInFallback is LocalMicCapture)
        #expect(builtInFallback.sourceKind == .builtInMac)
    }

    @Test("Snapshot launch bypasses real hardware taps, servers, storage, and uninstaller")
    func snapshotLaunchRemainsDeterministicAndIsolated() {
        let config = SnapshotLaunchConfig.parse(arguments: [
            "A3AcousticCalibrator", "--snapshot-state", "active-ab", "--snapshot-appearance", "dark",
        ])
        let vm = A3AppDependencyAssembly.makeViewModel(launchConfig: config)

        #expect(vm.launchConfig.state == .activeAB)
        #expect(vm.launchConfig.appearance == .dark)
        #expect(vm.dspController == nil)
        #expect(vm.tapController == nil)
        #expect(vm.deviceMonitor == nil)
        #expect(vm.lanMicProvider == nil)
        #expect(vm.profileStore == nil)
        #expect(vm.orchestrator == nil)
        #expect(vm.captureProviderFactory == nil)
        #expect(vm.cleanUninstaller == nil)
        #expect(vm.activeProfile != nil)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .standard))
    }

    @Test("Production performFullUninstall delegates to CleanUninstaller and clears isolated profile storage")
    func productionCleanUninstallWipesIsolatedStorage() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-uninstall-test-\(UUID().uuidString)", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let cachesDir = tempRoot.appendingPathComponent("Caches", isDirectory: true)
        let prefsFile = tempRoot.appendingPathComponent("com.a3acoustic.calibrator.test.plist")
        let suiteName = "com.a3acoustic.calibrator.test.\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: cachesDir.appendingPathComponent("dummy.bin"))
        try Data("prefs".utf8).write(to: prefsFile)

        let uninstaller = CleanUninstaller(
            appSupportURL: appSupportDir,
            cachesURL: cachesDir,
            preferencesPlistURL: prefsFile,
            userDefaultsSuiteName: suiteName
        )

        let vm = A3AppDependencyAssembly.makeViewModel(
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            profileBaseDirectoryURL: appSupportDir,
            cleanUninstaller: uninstaller
        )

        let sampleProfile = A3SampleAcousticFixtures.makeSampleProfile()
        try vm.profileStore?.saveProfile(sampleProfile)
        vm.activeProfile = sampleProfile
        vm.isCalibratedB = true
        vm.appState = .activeABPreview(isCalibratedB: true, intensity: .standard)

        #expect(FileManager.default.fileExists(atPath: appSupportDir.path))
        #expect(FileManager.default.fileExists(atPath: cachesDir.path))
        #expect(FileManager.default.fileExists(atPath: prefsFile.path))

        await vm.performFullUninstall(recycleAppBundle: false)

        #expect(vm.activeProfile == nil)
        #expect(vm.isCalibratedB == false)
        #expect(vm.appState == .emptyUncalibrated)
        #expect(vm.uninstallStatusMessage != nil)
        #expect(!FileManager.default.fileExists(atPath: appSupportDir.path))
        #expect(!FileManager.default.fileExists(atPath: cachesDir.path))
        #expect(!FileManager.default.fileExists(atPath: prefsFile.path))
    }
}
