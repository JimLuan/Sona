import AcousticDSP
import AudioEngine
import Foundation
import Testing
@testable import A3App

@Suite("A3App Production Wiring Integration")
@MainActor
struct ProductionWiringTests {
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

    @Test("Normal launch assembles all concrete AudioEngine dependencies without physical hardware")
    func productionAssemblyWiresAllConcreteDependencies() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-wiring-test-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.a3acoustic.calibrator.test.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            cleanupTestUserDefaultsSuite(suiteName)
        }

        let customUninstaller = CleanUninstaller(
            appSupportURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            cachesURL: tempRoot.appendingPathComponent("Caches", isDirectory: true),
            preferencesPlistURL: tempRoot.appendingPathComponent("Prefs.plist"),
            userDefaultsSuiteName: suiteName
        )

        let vm = A3AppDependencyAssembly.makeViewModel(
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            profileBaseDirectoryURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            tlsStorageDirectory: tempRoot.appendingPathComponent("TLS", isDirectory: true),
            cleanUninstaller: customUninstaller
        )

        #expect(vm.dspController is RealtimeDSPEngine)
        #expect(vm.tapController is ProcessTapController)
        #expect(vm.deviceMonitor is OutputDeviceMonitor)
        #expect(vm.lanMicProvider is LanWebMicServer)
        let wiredStore = try #require(vm.profileStore as? ProfileStore)
        #expect(wiredStore.userDefaultsSuiteName == customUninstaller.userDefaultsSuiteName)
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
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            cleanupTestUserDefaultsSuite(suiteName)
        }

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
            tlsStorageDirectory: tempRoot.appendingPathComponent("TLS", isDirectory: true),
            cleanUninstaller: uninstaller
        )

        let wiredStore = try #require(vm.profileStore as? ProfileStore)
        #expect(wiredStore.userDefaultsSuiteName == suiteName)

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

    @Test("Mock performFullUninstall preserves external sentinel files and makeViewModel forwards cleanUninstaller UserDefaults suite")
    func mockUninstallPreservesSentinelAndWiringForwardsUserDefaultsSuite() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-isolation-guard-\(UUID().uuidString)", isDirectory: true)
        let externalSentinelDir = tempRoot.appendingPathComponent("ExternalUserSupport", isDirectory: true)
        let externalSentinelFile = externalSentinelDir.appendingPathComponent("calibration-profile.json")
        let isolatedAppSupport = tempRoot.appendingPathComponent("IsolatedAppSupport", isDirectory: true)
        let isolatedCaches = tempRoot.appendingPathComponent("IsolatedCaches", isDirectory: true)
        let isolatedPrefs = tempRoot.appendingPathComponent("IsolatedPrefs.plist")
        let isolatedTLS = tempRoot.appendingPathComponent("IsolatedTLS", isDirectory: true)
        let isolatedSuite = "com.a3acoustic.calibrator.test.\(UUID().uuidString)"
        let explicitSuite = "com.a3acoustic.calibrator.test.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            cleanupTestUserDefaultsSuite(isolatedSuite)
            cleanupTestUserDefaultsSuite(explicitSuite)
        }

        // 1. Sentinel file in an external directory must remain untouched when cleanUninstaller == nil
        try FileManager.default.createDirectory(at: externalSentinelDir, withIntermediateDirectories: true)
        let sentinelBytes = Data("{\"sentinel\":\"real-user-profile\"}".utf8)
        try sentinelBytes.write(to: externalSentinelFile)

        let realAppSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(A3Constants.appSupportFolderName, isDirectory: true)
        let realAppSupportExistedBefore = realAppSupport.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        final class SpyProfileStore: ProfileStoring, @unchecked Sendable {
            var clearCount = 0
            func loadProfile() throws -> CalibrationProfile? { nil }
            func saveProfile(_ profile: CalibrationProfile) throws {}
            func clearAllData() throws { clearCount += 1 }
        }
        let spyStore = SpyProfileStore()
        let mockVM = AppViewModel(
            profileStore: spyStore,
            cleanUninstaller: nil,
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            audioCaptureGranted: true,
            microphoneGranted: true
        )
        await mockVM.performFullUninstall(recycleAppBundle: false)

        #expect(spyStore.clearCount == 1)
        #expect(FileManager.default.fileExists(atPath: externalSentinelFile.path))
        #expect(try Data(contentsOf: externalSentinelFile) == sentinelBytes)
        if let realAppSupport, realAppSupportExistedBefore {
            #expect(FileManager.default.fileExists(atPath: realAppSupport.path))
        }

        // 2. makeViewModel forwards cleanUninstaller.userDefaultsSuiteName to ProfileStore
        let customUninstaller = CleanUninstaller(
            appSupportURL: isolatedAppSupport,
            cachesURL: isolatedCaches,
            preferencesPlistURL: isolatedPrefs,
            userDefaultsSuiteName: isolatedSuite
        )
        let wiredVM = A3AppDependencyAssembly.makeViewModel(
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            profileBaseDirectoryURL: isolatedAppSupport,
            tlsStorageDirectory: isolatedTLS,
            cleanUninstaller: customUninstaller
        )
        let wiredStore = try #require(wiredVM.profileStore as? ProfileStore)
        #expect(wiredStore.userDefaultsSuiteName == isolatedSuite)
        #expect(wiredStore.userDefaultsSuiteName != A3Constants.bundleIdentifier)

        let sampleProfile = A3SampleAcousticFixtures.makeSampleProfile()
        try wiredStore.saveProfile(sampleProfile)
        let isolatedDefaults = UserDefaults(suiteName: isolatedSuite)
        #expect(isolatedDefaults?.string(forKey: ProfileStore.DefaultsKey.boundDeviceUID) == sampleProfile.deviceBinding.deviceUID)

        // 3. Explicit userDefaultsSuiteName parameter is also honored by makeViewModel
        let explicitVM = A3AppDependencyAssembly.makeViewModel(
            launchConfig: SnapshotLaunchConfig(state: nil, appearance: nil),
            profileBaseDirectoryURL: isolatedAppSupport,
            userDefaultsSuiteName: explicitSuite,
            tlsStorageDirectory: isolatedTLS,
            cleanUninstaller: customUninstaller
        )
        let explicitStore = try #require(explicitVM.profileStore as? ProfileStore)
        #expect(explicitStore.userDefaultsSuiteName == explicitSuite)
    }
}
