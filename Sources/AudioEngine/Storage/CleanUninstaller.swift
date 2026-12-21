import AcousticDSP
import Foundation

/// Summary of actions completed during a full uninstall cleanup.
public struct CleanupReport: Sendable, Equatable {
    public let tapStopped: Bool
    public let removedPaths: [String]
    public let clearedUserDefaultsSuite: String

    public init(
        tapStopped: Bool,
        removedPaths: [String],
        clearedUserDefaultsSuite: String
    ) {
        self.tapStopped = tapStopped
        self.removedPaths = removedPaths
        self.clearedUserDefaultsSuite = clearedUserDefaultsSuite
    }
}

/// Implements one-click restore-to-original audio and full clean uninstall (Tap release + storage/cache/prefs wipe).
public final class CleanUninstaller: Sendable {
    public let appSupportURL: URL
    public let cachesURL: URL
    public let preferencesPlistURL: URL
    public let userDefaultsSuiteName: String

    public init(
        appSupportURL: URL? = nil,
        cachesURL: URL? = nil,
        preferencesPlistURL: URL? = nil,
        userDefaultsSuiteName: String = AudioEngineConstants.bundleIdentifier
    ) {
        let fm = FileManager.default
        let libraryURL = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library", isDirectory: true)

        self.appSupportURL = appSupportURL
            ?? libraryURL
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent(AudioEngineConstants.appSupportFolderName, isDirectory: true)

        self.cachesURL = cachesURL
            ?? libraryURL
                .appendingPathComponent("Caches", isDirectory: true)
                .appendingPathComponent(AudioEngineConstants.bundleIdentifier, isDirectory: true)

        self.preferencesPlistURL = preferencesPlistURL
            ?? libraryURL
                .appendingPathComponent("Preferences", isDirectory: true)
                .appendingPathComponent("\(AudioEngineConstants.bundleIdentifier).plist")

        self.userDefaultsSuiteName = userDefaultsSuiteName
    }

    /// Immediately stops injection, switches DSP to original (A), releases Process Tap,
    /// and disables auto-enable on any persisted profile so the system stays in original audio.
    public func restoreOriginalAudio(
        tapController: any ProcessTapControlling,
        dspEngine: any RealtimeDSPControlling,
        profileStore: (any ProfileStoring)? = nil
    ) async throws {
        dspEngine.stopInjection()
        dspEngine.setABMode(calibratedB: false)
        await tapController.stop()

        if let store = profileStore, var profile = try store.loadProfile() {
            let updatedBinding = OutputDeviceBinding(
                deviceUID: profile.deviceBinding.deviceUID,
                deviceName: profile.deviceBinding.deviceName,
                sampleRate: profile.deviceBinding.sampleRate,
                autoEnableOnConnect: false,
                boundAt: profile.deviceBinding.boundAt
            )
            profile.deviceBinding = updatedBinding
            profile.updatedAt = Date()
            try store.saveProfile(profile)
        }
    }

    /// Releases Process Tap and wipes Application Support, Caches, Preferences plist, and UserDefaults suite.
    public func performFullUninstallCleanup(
        tapController: any ProcessTapControlling,
        dspEngine: any RealtimeDSPControlling,
        profileStore: any ProfileStoring
    ) async throws -> CleanupReport {
        dspEngine.stopInjection()
        dspEngine.setABMode(calibratedB: false)
        await tapController.stop()

        try profileStore.clearAllData()

        let fm = FileManager.default
        var removed: [String] = []
        let targets = [appSupportURL, cachesURL, preferencesPlistURL]
        for url in targets {
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
                removed.append(url.path)
            }
        }

        if let defaults = UserDefaults(suiteName: userDefaultsSuiteName) {
            defaults.removePersistentDomain(forName: userDefaultsSuiteName)
            defaults.synchronize()
        }

        let stillRunning = await tapController.isRunning
        return CleanupReport(
            tapStopped: !stillRunning,
            removedPaths: removed,
            clearedUserDefaultsSuite: userDefaultsSuiteName
        )
    }
}
