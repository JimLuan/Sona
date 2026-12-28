import AcousticDSP
import AppKit
import AudioEngine
import Foundation
import SwiftUI
import Testing
@testable import SonaApp

@Suite("Multi-Device Calibration Profiles & Auto-Matching Tests")
struct MultiDeviceProfileTests {
    @Test("ProfileStore persists multiple device profiles independently and migrates legacy single profile")
    func profileStoreMultiDeviceAndMigration() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sona-multidevice-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.jimluan.sona.test.\(UUID().uuidString)"
        let store = ProfileStore(baseDirectoryURL: tempDir, userDefaultsSuiteName: suiteName)
        defer { try? store.clearAllData() }

        let profileA = A3SampleAcousticFixtures.makeSampleProfile(
            device: A3SampleAcousticFixtures.sampleSpeaker,
            intensity: .gentle
        )
        let profileB = A3SampleAcousticFixtures.makeSampleProfile(
            device: A3SampleAcousticFixtures.sampleBuiltInSpeaker,
            intensity: .strong
        )

        // Simulate legacy single calibration-profile.json on disk
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(profileA).write(to: store.profileFileURL, options: .atomic)

        // loadAllProfiles() must migrate legacy profileA
        let migrated = try store.loadAllProfiles()
        #expect(migrated.count == 1)
        #expect(migrated.first?.deviceBinding.deviceUID == profileA.deviceBinding.deviceUID)

        // Saving profileB must keep BOTH profileA and profileB
        try store.saveProfile(profileB)
        let both = try store.loadAllProfiles()
        #expect(both.count == 2)
        #expect(try store.loadProfile(forDeviceUID: profileA.deviceBinding.deviceUID)?.selectedIntensity == .gentle)
        #expect(try store.loadProfile(forDeviceUID: profileB.deviceBinding.deviceUID)?.selectedIntensity == .strong)

        // Deleting profileA preserves profileB
        try store.deleteProfile(forDeviceUID: profileA.deviceBinding.deviceUID)
        let remaining = try store.loadAllProfiles()
        #expect(remaining.count == 1)
        #expect(remaining.first?.deviceBinding.deviceUID == profileB.deviceBinding.deviceUID)
    }

    @Test("AppViewModel switches seamlessly between two calibrated devices and an uncalibrated third device")
    @MainActor
    func appViewModelSwitchesBetweenMultipleDevices() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sona-vm-multi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.jimluan.sona.vmtest.\(UUID().uuidString)"
        let store = ProfileStore(baseDirectoryURL: tempDir, userDefaultsSuiteName: suiteName)
        defer { try? store.clearAllData() }

        let deviceA = A3SampleAcousticFixtures.sampleSpeaker
        let deviceB = A3SampleAcousticFixtures.sampleBuiltInSpeaker
        let deviceC = AudioDeviceDescriptor(
            deviceID: 103, uid: "airpods-pro-bt-003", name: "AirPods Pro",
            sampleRate: 48_000, channelCount: 2, isInput: false, isOutput: true, isDefault: false
        )

        let profileA = A3SampleAcousticFixtures.makeSampleProfile(device: deviceA, intensity: .gentle)
        let profileB = A3SampleAcousticFixtures.makeSampleProfile(device: deviceB, intensity: .strong)
        try store.saveProfile(profileA)
        try store.saveProfile(profileB)

        let vm = AppViewModel(
            profileStore: store,
            launchConfig: SnapshotLaunchConfig(),
            audioCaptureGranted: true,
            microphoneGranted: true
        )
        vm.availableOutputDevices = [deviceA, deviceB, deviceC]
        vm.currentOutputDevice = deviceA
        await vm.bootstrap()

        // Device A -> calibrated with .gentle
        #expect(vm.savedProfiles.count == 2)
        #expect(vm.activeProfile?.deviceBinding.deviceUID == deviceA.uid)
        #expect(vm.selectedIntensity == .gentle)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .gentle))

        // Switch to Device B -> automatically loads Device B's .strong profile
        await vm.handleOutputDeviceChanged(deviceB)
        #expect(vm.activeProfile?.deviceBinding.deviceUID == deviceB.uid)
        #expect(vm.selectedIntensity == .strong)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .strong))

        // Switch to uncalibrated Device C -> enters .emptyUncalibrated (never locked to Device A/B)
        await vm.handleOutputDeviceChanged(deviceC)
        #expect(vm.activeProfile == nil)
        #expect(vm.appState == .emptyUncalibrated)
        #expect(vm.boundDeviceName == "AirPods Pro")

        // Optionally capture real rendered main window PNG for visual verification
        if let captureDir = ProcessInfo.processInfo.environment["SONA_CAPTURE_POPOVER_DIR"] {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.accessory)
            NSApp.appearance = NSAppearance(named: .aqua)
            let dirURL = URL(fileURLWithPath: captureDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

            let host = NSHostingView(rootView: RootContentView(viewModel: vm))
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: DesignTokens.windowDefaultWidth, height: DesignTokens.windowDefaultHeight),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.contentView = host
            win.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            win.displayIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: dirURL.appendingPathComponent("main_uncalibrated_multidevice.png"))
                }
            }
            win.orderOut(nil)
        }

        // Switch back to Device A -> automatically restores Device A's .gentle profile
        await vm.handleOutputDeviceChanged(deviceA)
        #expect(vm.activeProfile?.deviceBinding.deviceUID == deviceA.uid)
        #expect(vm.selectedIntensity == .gentle)
        #expect(vm.appState == .activeABPreview(isCalibratedB: true, intensity: .gentle))
    }
}
