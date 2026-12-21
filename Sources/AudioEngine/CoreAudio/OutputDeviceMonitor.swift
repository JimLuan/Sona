import AcousticDSP
import CoreAudio
import Foundation
import os

/// Decision produced by evaluating current system audio routing against a persisted speaker binding.
public enum AutoBindingDecision: Sendable, Equatable {
    case activate(device: AudioDeviceDescriptor)
    case bypass(reason: String, currentDevice: AudioDeviceDescriptor?)
    case disconnected(boundDeviceName: String)
}

/// Monitors macOS CoreAudio input/output devices, default output route changes, and UID auto-binding.
public final class OutputDeviceMonitor: OutputDeviceMonitoring, Sendable {
    private let listenerQueue = DispatchQueue(label: "com.a3acoustic.calibrator.device.monitor")

    public init() {}

    public func listOutputDevices() async -> [AudioDeviceDescriptor] {
        let defaultOut = CoreAudioHelpers.defaultOutputDeviceID()
        let defaultIn = CoreAudioHelpers.defaultInputDeviceID()
        return CoreAudioHelpers.allDeviceIDs()
            .compactMap { CoreAudioHelpers.describeDevice($0, defaultOutputID: defaultOut, defaultInputID: defaultIn) }
            .filter(\.isOutput)
    }

    public func listInputDevices() async -> [AudioDeviceDescriptor] {
        let defaultOut = CoreAudioHelpers.defaultOutputDeviceID()
        let defaultIn = CoreAudioHelpers.defaultInputDeviceID()
        return CoreAudioHelpers.allDeviceIDs()
            .compactMap { CoreAudioHelpers.describeDevice($0, defaultOutputID: defaultOut, defaultInputID: defaultIn) }
            .filter(\.isInput)
    }

    public func defaultOutputDevice() async -> AudioDeviceDescriptor? {
        guard let defaultOut = CoreAudioHelpers.defaultOutputDeviceID() else { return nil }
        let defaultIn = CoreAudioHelpers.defaultInputDeviceID()
        return CoreAudioHelpers.describeDevice(defaultOut, defaultOutputID: defaultOut, defaultInputID: defaultIn)
    }

    public func deviceChangesStream() -> AsyncStream<AudioDeviceDescriptor?> {
        let queue = listenerQueue
        return AsyncStream { continuation in
            let systemObj = CoreAudioHelpers.systemObjectID
            var defaultOutAddr = CoreAudioHelpers.makeAddress(selector: kAudioHardwarePropertyDefaultOutputDevice)
            var devicesAddr = CoreAudioHelpers.makeAddress(selector: kAudioHardwarePropertyDevices)

            let emitCurrent: @Sendable () -> Void = {
                if let outID = CoreAudioHelpers.defaultOutputDeviceID() {
                    let inID = CoreAudioHelpers.defaultInputDeviceID()
                    let desc = CoreAudioHelpers.describeDevice(outID, defaultOutputID: outID, defaultInputID: inID)
                    continuation.yield(desc)
                } else {
                    continuation.yield(nil)
                }
            }

            let block: AudioObjectPropertyListenerBlock = { _, _ in
                emitCurrent()
            }

            struct ListenerBox: @unchecked Sendable {
                var block: AudioObjectPropertyListenerBlock?
            }
            let listenerBox = OSAllocatedUnfairLock(initialState: ListenerBox(block: block))
            AudioObjectAddPropertyListenerBlock(systemObj, &defaultOutAddr, queue, block)
            AudioObjectAddPropertyListenerBlock(systemObj, &devicesAddr, queue, block)

            continuation.onTermination = { _ in
                let saved = listenerBox.withLock { current -> ListenerBox in
                    let snapshot = current
                    current.block = nil
                    return snapshot
                }
                guard let b = saved.block else { return }
                var dAddr = CoreAudioHelpers.makeAddress(selector: kAudioHardwarePropertyDefaultOutputDevice)
                var lAddr = CoreAudioHelpers.makeAddress(selector: kAudioHardwarePropertyDevices)
                AudioObjectRemovePropertyListenerBlock(systemObj, &dAddr, queue, b)
                AudioObjectRemovePropertyListenerBlock(systemObj, &lAddr, queue, b)
            }
        }
    }

    /// Heuristic matcher for identifying the Rationale A3 Soundbar automatically.
    public static func isLikelyRationaleA3(deviceName: String) -> Bool {
        let lower = deviceName.lowercased()
        if lower.contains("理性派") || lower.contains("rationale") {
            return true
        }
        let tokens = lower.split { !$0.isLetter && !$0.isNumber }
        if tokens.contains("a3") {
            return true
        }
        return false
    }

    /// Finds the best candidate A3 output device from a list of available outputs.
    public static func preferredA3Device(in outputs: [AudioDeviceDescriptor]) -> AudioDeviceDescriptor? {
        if let defaultA3 = outputs.first(where: { $0.isDefault && isLikelyRationaleA3(deviceName: $0.name) }) {
            return defaultA3
        }
        return outputs.first(where: { isLikelyRationaleA3(deviceName: $0.name) })
    }

    /// Evaluates whether Process Tap should activate, bypass (headphones/other speaker), or show disconnected.
    public static func evaluateAutoBinding(
        currentDefault: AudioDeviceDescriptor?,
        availableOutputs: [AudioDeviceDescriptor],
        binding: OutputDeviceBinding
    ) -> AutoBindingDecision {
        guard binding.autoEnableOnConnect else {
            return .bypass(reason: "已关闭自动绑定接管", currentDevice: currentDefault)
        }

        if let current = currentDefault, current.uid == binding.deviceUID {
            return .activate(device: current)
        }

        let boundStillConnected = availableOutputs.contains { $0.uid == binding.deviceUID }
        if !boundStillConnected {
            return .disconnected(boundDeviceName: binding.deviceName)
        }

        let switchedName = currentDefault?.name ?? "其他音频设备"
        return .bypass(
            reason: "当前输出已切换至「\(switchedName)」，已自动旁路恢复原声",
            currentDevice: currentDefault
        )
    }
}
