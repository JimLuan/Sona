import AcousticDSP
import Foundation

/// Persists calibration profiles and speaker UID bindings under the unified com.jimluan.sona identity.
public final class ProfileStore: ProfileStoring, Sendable {
    public enum DefaultsKey {
        public static let boundDeviceUID = "com.jimluan.sona.boundDeviceUID"
        public static let boundDeviceName = "com.jimluan.sona.boundDeviceName"
        public static let autoEnableOnConnect = "com.jimluan.sona.autoEnableOnConnect"
        public static let selectedIntensity = "com.jimluan.sona.selectedIntensity"
        public static let loudnessAlignEnabled = "com.jimluan.sona.loudnessAlignEnabled"
        public static let skippedMacMicrophoneForPhone = "com.jimluan.sona.skippedMacMicrophoneForPhone"
        public static let lastVerifiedAudioCaptureAt = "com.jimluan.sona.lastVerifiedAudioCaptureAt"
    }

    public let baseDirectoryURL: URL
    public let profileFileURL: URL
    public let profilesFileURL: URL
    public let userDefaultsSuiteName: String

    public init(
        baseDirectoryURL: URL? = nil,
        userDefaultsSuiteName: String = AudioEngineConstants.bundleIdentifier
    ) {
        let resolvedDir: URL
        if let customDir = baseDirectoryURL {
            resolvedDir = customDir
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            resolvedDir = appSupport.appendingPathComponent(
                AudioEngineConstants.appSupportFolderName,
                isDirectory: true
            )
        }
        self.baseDirectoryURL = resolvedDir
        self.profileFileURL = resolvedDir.appendingPathComponent("calibration-profile.json")
        self.profilesFileURL = resolvedDir.appendingPathComponent("calibration-profiles.json")
        self.userDefaultsSuiteName = userDefaultsSuiteName
    }

    public func loadProfile() throws -> CalibrationProfile? {
        if let first = try loadAllProfiles().first {
            return first
        }
        return nil
    }

    public func loadAllProfiles() throws -> [CalibrationProfile] {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var profiles: [CalibrationProfile] = []
        if fm.fileExists(atPath: profilesFileURL.path) {
            let data = try Data(contentsOf: profilesFileURL)
            profiles = try decoder.decode([CalibrationProfile].self, from: data)
        }

        // Migrate / merge legacy single-profile file if present and not yet in the list
        if fm.fileExists(atPath: profileFileURL.path) {
            let data = try Data(contentsOf: profileFileURL)
            let legacy = try decoder.decode(CalibrationProfile.self, from: data)
            if !profiles.contains(where: { $0.deviceBinding.deviceUID == legacy.deviceBinding.deviceUID }) {
                profiles.append(legacy)
            }
        }

        return profiles.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func loadProfile(forDeviceUID deviceUID: String) throws -> CalibrationProfile? {
        try loadAllProfiles().first { $0.deviceBinding.deviceUID == deviceUID }
    }

    public func saveProfile(_ profile: CalibrationProfile) throws {
        try FileManager.default.createDirectory(
            at: baseDirectoryURL,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        var profiles = (try? loadAllProfiles()) ?? []
        profiles.removeAll { $0.deviceBinding.deviceUID == profile.deviceBinding.deviceUID }
        profiles.insert(profile, at: 0)

        let listData = try encoder.encode(profiles)
        try listData.write(to: profilesFileURL, options: .atomic)

        // Keep legacy single-profile file updated with the most recent profile for compatibility
        let singleData = try encoder.encode(profile)
        try singleData.write(to: profileFileURL, options: .atomic)

        if let defaults = UserDefaults(suiteName: userDefaultsSuiteName) {
            defaults.set(profile.deviceBinding.deviceUID, forKey: DefaultsKey.boundDeviceUID)
            defaults.set(profile.deviceBinding.deviceName, forKey: DefaultsKey.boundDeviceName)
            defaults.set(profile.deviceBinding.autoEnableOnConnect, forKey: DefaultsKey.autoEnableOnConnect)
            defaults.set(profile.selectedIntensity.rawValue, forKey: DefaultsKey.selectedIntensity)
            defaults.set(profile.loudnessAlignEnabled, forKey: DefaultsKey.loudnessAlignEnabled)
        }
    }

    public func deleteProfile(forDeviceUID deviceUID: String) throws {
        let fm = FileManager.default
        var profiles = (try? loadAllProfiles()) ?? []
        profiles.removeAll { $0.deviceBinding.deviceUID == deviceUID }

        if profiles.isEmpty {
            if fm.fileExists(atPath: profilesFileURL.path) {
                try fm.removeItem(at: profilesFileURL)
            }
            if fm.fileExists(atPath: profileFileURL.path) {
                try fm.removeItem(at: profileFileURL)
            }
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let listData = try encoder.encode(profiles)
        try listData.write(to: profilesFileURL, options: .atomic)
        if let latest = profiles.first {
            let singleData = try encoder.encode(latest)
            try singleData.write(to: profileFileURL, options: .atomic)
        }
    }

    public func clearAllData() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: profilesFileURL.path) {
            try fm.removeItem(at: profilesFileURL)
        }
        if fm.fileExists(atPath: profileFileURL.path) {
            try fm.removeItem(at: profileFileURL)
        }
        if fm.fileExists(atPath: baseDirectoryURL.path) {
            try fm.removeItem(at: baseDirectoryURL)
        }
        if let defaults = UserDefaults(suiteName: userDefaultsSuiteName) {
            defaults.removePersistentDomain(forName: userDefaultsSuiteName)
            defaults.synchronize()
        }
    }

    public func loadSkippedMacMicrophoneForPhone() -> Bool {
        UserDefaults(suiteName: userDefaultsSuiteName)?
            .bool(forKey: DefaultsKey.skippedMacMicrophoneForPhone) ?? false
    }

    public func saveSkippedMacMicrophoneForPhone(_ skipped: Bool) {
        if let defaults = UserDefaults(suiteName: userDefaultsSuiteName) {
            defaults.set(skipped, forKey: DefaultsKey.skippedMacMicrophoneForPhone)
        }
    }

    public func loadLastVerifiedAudioCaptureAt() -> Date? {
        guard let timestamp = UserDefaults(suiteName: userDefaultsSuiteName)?
            .object(forKey: DefaultsKey.lastVerifiedAudioCaptureAt) as? Double
        else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    public func saveLastVerifiedAudioCaptureAt(_ date: Date?) {
        guard let defaults = UserDefaults(suiteName: userDefaultsSuiteName) else { return }
        if let date {
            defaults.set(date.timeIntervalSince1970, forKey: DefaultsKey.lastVerifiedAudioCaptureAt)
        } else {
            defaults.removeObject(forKey: DefaultsKey.lastVerifiedAudioCaptureAt)
        }
    }
}
