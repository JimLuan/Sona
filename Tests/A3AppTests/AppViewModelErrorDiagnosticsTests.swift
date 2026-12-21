import AcousticDSP
import AudioEngine
import Foundation
import Testing
@testable import A3App

@Suite("AppViewModel Error Diagnostics & Live Sample Rate Tests")
struct AppViewModelErrorDiagnosticsTests {
    private actor FailingTapController: ProcessTapControlling {
        var isRunning: Bool = false
        var activeDeviceUID: String?
        func start(targetOutputDeviceUID: String) async throws {
            throw AudioEngineError.processTapCreationFailed(-50)
        }
        func stop() async { isRunning = false }
        func healthSnapshot() async -> TapHealthSnapshot {
            TapHealthSnapshot(
                isRunning: false, tccSilenceDetected: false,
                totalBuffers: 0, nonZeroBuffers: 0, consecutiveZeroBuffers: 0,
                inputPeak: 0, outputPeak: 0, publishedGeneration: 0, consumedGeneration: 0,
                sampleRate: 192_000
            )
        }
    }

    private final class CapturingDSP: RealtimeDSPControlling, @unchecked Sendable {
        var lastInjectedChannels: Int = 0
        var lastInjectedCount: Int = 0
        var rate: Double = 192_000
        func updateSampleRate(_ sampleRate: Double) { rate = sampleRate }
        @discardableResult func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool { true }
        func setABMode(calibratedB: Bool) {}
        func setLoudnessAlign(enabled: Bool) {}
        func startInjection(samples: [Float], channels: Int, loop: Bool) {
            lastInjectedChannels = channels
            lastInjectedCount = samples.count
        }
        func stopInjection() {}
        func readTelemetry() -> TapHealthSnapshot {
            TapHealthSnapshot(
                isRunning: true, tccSilenceDetected: false,
                totalBuffers: 1, nonZeroBuffers: 1, consecutiveZeroBuffers: 0,
                inputPeak: 0, outputPeak: 0, publishedGeneration: 0, consumedGeneration: 0,
                sampleRate: rate
            )
        }
        func resetStates() {}
    }

    @Test("Tap start failure is surfaced as loopbackMismatch with clear Chinese diagnostic instead of micSilent")
    @MainActor
    func tapStartFailureIsNeverSwallowed() async {
        let vm = AppViewModel(
            dspController: CapturingDSP(),
            tapController: FailingTapController()
        )
        vm.currentOutputDevice = AudioDeviceDescriptor(
            deviceID: 42, uid: "fiio-ka3", name: "FiiO KA3",
            sampleRate: 192_000, channelCount: 2, isInput: false, isOutput: true, isDefault: true
        )

        await vm.beginEnvironmentCheck()

        #expect(vm.appState == .wizard(step: .environmentCheck, issue: .loopbackMismatch))
        #expect(vm.lastAudioErrorMessage != nil)
        #expect(vm.lastAudioErrorMessage?.contains("屏幕与系统音频录制") == true)
        #expect(vm.wizardStatusText == vm.lastAudioErrorMessage)
    }

    @Test("Measurement error classifier distinguishes microphone permission vs engine failure vs quality gate")
    @MainActor
    func errorClassifierDistinguishesRootCauses() {
        let perm = AppViewModel.classifyMeasurementError(
            LocalMicCaptureError.microphonePermissionDenied,
            selectedMicSource: .builtInMac
        )
        #expect(perm.0 == .micSilent)
        #expect(perm.1.contains("麦克风权限"))

        let engineFail = AppViewModel.classifyMeasurementError(
            LocalMicCaptureError.engineStartFailed("AudioQueueStart 失败"),
            selectedMicSource: .builtInMac
        )
        #expect(engineFail.0 == .sweepFailed)
        #expect(engineFail.1.contains("麦克风未能正常开启"))

        let tapFail = AppViewModel.classifyMeasurementError(
            AudioEngineError.deviceStartFailed(-10868),
            selectedMicSource: .builtInMac
        )
        #expect(tapFail.0 == .loopbackMismatch)
        #expect(tapFail.1.contains("音箱音频通道启动失败"))
    }

    @Test("Reference track uses stereo ReferenceTrackSynthesizer at live 192 kHz output rate")
    @MainActor
    func referenceTrackUses192kStereo() {
        let dsp = CapturingDSP()
        let vm = AppViewModel(dspController: dsp)
        vm.currentOutputDevice = AudioDeviceDescriptor(
            deviceID: 42, uid: "fiio-ka3", name: "FiiO KA3",
            sampleRate: 192_000, channelCount: 2, isInput: false, isOutput: true, isDefault: true
        )

        vm.toggleReferenceTrack()
        #expect(vm.isPlayingReferenceTrack)
        #expect(dsp.lastInjectedChannels == 2)
        // Stereo loop at 192 kHz should be much larger than 48 kHz (4x frames * 2 channels).
        #expect(dsp.lastInjectedCount > 1_000_000)

        vm.toggleReferenceTrack()
        #expect(!vm.isPlayingReferenceTrack)
    }
}
