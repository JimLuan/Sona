import AcousticDSP
import AudioToolbox
@preconcurrency import AVFoundation
import CoreAudio
import Foundation

/// Errors thrown by local CoreAudio / AVAudioEngine microphone capture.
public enum LocalMicCaptureError: Error, LocalizedError, Sendable, Equatable {
    case invalidDuration(Double)
    case deviceNotFound(String)
    case failedToBindInputDevice(OSStatus)
    case engineStartFailed(String)
    case invalidInputFormat
    case captureTimedOut
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidDuration(let seconds): return "录音时长无效（\(seconds) 秒）"
        case .deviceNotFound(let uid): return "未找到指定的麦克风设备（\(uid)）"
        case .failedToBindInputDevice(let status): return "无法绑定麦克风输入设备（OSStatus: \(status)）"
        case .engineStartFailed(let reason): return "麦克风录音引擎启动失败：\(reason)"
        case .invalidInputFormat: return "麦克风输入流格式无效"
        case .captureTimedOut: return "麦克风录音超时，请检查麦克风权限与连接状态"
        case .cancelled: return "麦克风录音已取消"
        }
    }
}

/// Enumerates and classifies macOS CoreAudio input devices without referencing
/// unavailable AVCaptureDevice continuity device types.
public enum LocalMicDeviceEnumerator {
    private static let legacyContinuityTransport: UInt32 = 0x63636170

    /// Pure classifier for CoreAudio transport type and device name.
    public static func classifyMicSource(transportType: UInt32, name: String) -> MicSourceKind {
        let wired = UInt32(kAudioDeviceTransportTypeContinuityCaptureWired)
        let wireless = UInt32(kAudioDeviceTransportTypeContinuityCaptureWireless)
        if transportType == wired || transportType == wireless || transportType == legacyContinuityTransport {
            return .continuityCamera
        }
        let lowered = name.lowercased()
        if lowered.contains("iphone") || lowered.contains("continuity") || name.contains("连续互通") {
            return .continuityCamera
        }
        if transportType == UInt32(kAudioDeviceTransportTypeUSB)
            || lowered.contains("umik") || lowered.contains("usb") || lowered.contains("measurement")
        {
            return .usbMeasurement
        }
        if transportType == UInt32(kAudioDeviceTransportTypeBuiltIn)
            || lowered.contains("macbook") || lowered.contains("built-in") || name.contains("内置")
        {
            return .builtInMac
        }
        return .usbMeasurement
    }

    /// Lists all active CoreAudio input devices sorted by calibration priority.
    public static func enumerateInputDevices() -> [AudioDeviceDescriptor] {
        let defaultInputID = defaultInputDeviceID()
        let descriptors: [AudioDeviceDescriptor] = allDeviceIDs().compactMap { deviceID in
            let inputChannels = channelCount(for: deviceID, scope: kAudioDevicePropertyScopeInput)
            guard inputChannels > 0 else { return nil }
            let outputChannels = channelCount(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
            let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? "device-\(deviceID)"
            let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) ?? "未知麦克风"
            let sampleRate = nominalSampleRate(for: deviceID) ?? 48_000.0
            let transport = transportType(for: deviceID) ?? 0
            return AudioDeviceDescriptor(
                deviceID: deviceID,
                uid: uid,
                name: name,
                sampleRate: sampleRate,
                channelCount: inputChannels,
                isInput: true,
                isOutput: outputChannels > 0,
                micSourceKind: classifyMicSource(transportType: transport, name: name),
                isDefault: deviceID == defaultInputID
            )
        }

        return descriptors.sorted { lhs, rhs in
            let lRank = lhs.micSourceKind?.priorityRank ?? 99
            let rRank = rhs.micSourceKind?.priorityRank ?? 99
            if lRank != rRank { return lRank < rRank }
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func findInputDevice(uid: String) -> AudioDeviceDescriptor? {
        enumerateInputDevices().first { $0.uid == uid }
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(dataSize) / MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids) == noErr ? ids : []
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceID)
        return status == noErr ? deviceID : kAudioObjectUnknown
    }

    private static func channelCount(for deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr, dataSize > 0 else { return 0 }
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawBuffer) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(rawBuffer.bindMemory(to: AudioBufferList.self, capacity: 1))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue()
        else { return nil }
        return value as String
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &rate) == noErr && rate > 0 ? rate : nil
    }

    private static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &value) == noErr ? value : nil
    }
}

/// Captures raw Float32 PCM from a local macOS CoreAudio input device
/// (iPhone Continuity mic, USB measurement mic, or Built-in Mac mic).
public final class LocalMicCapture: AudioCaptureProvider, @unchecked Sendable {
    public let sourceKind: MicSourceKind
    public let displayName: String
    public let deviceID: AudioDeviceID
    public let deviceUID: String

    /// Indicates whether DSP deconvolution should apply the conservative
    /// built-in Mac low-frequency rolloff compensation curve.
    public var requiresLowFrequencyCompensation: Bool {
        sourceKind.requiresBuiltInCompensation
    }

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var isPrepared: Bool = false
    private var isTapInstalled: Bool = false
    private var latestLevelDBFS: Double = -120.0
    private var recordedSamples: [Float] = []
    private var targetSampleCount: Int = 0
    private var recordingContinuation: CheckedContinuation<([Float], Double), Error>?
    private var capturedSampleRate: Double = 48_000.0
    private var timeoutWorkItem: DispatchWorkItem?

    public init(descriptor: AudioDeviceDescriptor) {
        self.deviceID = descriptor.deviceID
        self.deviceUID = descriptor.uid
        self.displayName = descriptor.name
        self.sourceKind = descriptor.micSourceKind ?? .usbMeasurement
    }

    public init(
        deviceID: AudioDeviceID,
        deviceUID: String,
        displayName: String,
        sourceKind: MicSourceKind
    ) {
        self.deviceID = deviceID
        self.deviceUID = deviceUID
        self.displayName = displayName
        self.sourceKind = sourceKind
    }

    public func prepare() async throws {
        try prepareLocked()
    }

    private func prepareLocked() throws {
        try lock.withLock {
            if isPrepared, engine != nil { return }

            let newEngine = AVAudioEngine()
            let inputNode = newEngine.inputNode
            if deviceID != kAudioObjectUnknown, let audioUnit = inputNode.audioUnit {
                var targetID = deviceID
                let status = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &targetID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if status != noErr {
                    throw LocalMicCaptureError.failedToBindInputDevice(status)
                }
            }
            if inputNode.isVoiceProcessingEnabled {
                try? inputNode.setVoiceProcessingEnabled(false)
            }
            newEngine.prepare()
            self.engine = newEngine
            self.isPrepared = true
        }
    }

    public func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
        guard durationSeconds > 0 else {
            throw LocalMicCaptureError.invalidDuration(durationSeconds)
        }
        try Task.checkCancellation()
        try prepareLocked()

        let (activeEngine, hwSampleRate): (AVAudioEngine, Double) = try lock.withLock {
            guard let activeEngine = engine else {
                throw LocalMicCaptureError.engineStartFailed("引擎未初始化")
            }
            // Query the hardware input format (inputFormat) rather than outputFormat so we never
            // hit AVAudioEngineGraph's `format.sampleRate == inputHWFormat.sampleRate` NSException
            // after binding a non-default CoreAudio input device.
            let hwFormat = activeEngine.inputNode.inputFormat(forBus: 0)
            let outFormat = activeEngine.inputNode.outputFormat(forBus: 0)
            let effectiveRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : outFormat.sampleRate
            let effectiveChannels = hwFormat.channelCount > 0 ? hwFormat.channelCount : outFormat.channelCount
            guard effectiveRate > 0, effectiveChannels > 0 else {
                throw LocalMicCaptureError.invalidInputFormat
            }
            return (activeEngine, effectiveRate)
        }

        let targetCount = max(1, Int((durationSeconds * hwSampleRate).rounded()))

        let (samples, actualSampleRate): ([Float], Double) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    if isTapInstalled {
                        activeEngine.inputNode.removeTap(onBus: 0)
                        isTapInstalled = false
                    }
                    timeoutWorkItem?.cancel()
                    timeoutWorkItem = nil
                    recordedSamples.removeAll(keepingCapacity: true)
                    recordedSamples.reserveCapacity(targetCount)
                    capturedSampleRate = hwSampleRate
                    targetSampleCount = targetCount
                    recordingContinuation = continuation
                }

                // Passing `format: nil` instructs AVAudioEngine to use the input node's native
                // bus format directly, preventing ObjC NSException on sample-rate / channel mismatch.
                activeEngine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                    self?.handleTapBuffer(buffer)
                }

                let timeout = DispatchWorkItem { [weak self] in
                    self?.timeoutActiveRecording()
                }
                lock.withLock {
                    isTapInstalled = true
                    timeoutWorkItem = timeout
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + durationSeconds + 5.0,
                    execute: timeout
                )

                do {
                    if !activeEngine.isRunning {
                        try activeEngine.start()
                    }
                } catch {
                    let pending: CheckedContinuation<([Float], Double), Error>? = lock.withLock {
                        timeoutWorkItem?.cancel()
                        timeoutWorkItem = nil
                        if isTapInstalled {
                            activeEngine.inputNode.removeTap(onBus: 0)
                            isTapInstalled = false
                        }
                        let cont = recordingContinuation
                        recordingContinuation = nil
                        return cont
                    }
                    pending?.resume(throwing: LocalMicCaptureError.engineStartFailed(error.localizedDescription))
                }
            }
        } onCancel: { [weak self] in
            self?.cancelActiveRecording()
        }

        return CapturedAudioBuffer(
            samples: samples,
            sampleRate: actualSampleRate,
            sourceKind: sourceKind,
            compensationApplied: false
        )
    }

    public func currentInputLevelDBFS() async -> Double {
        lock.withLock { latestLevelDBFS }
    }

    public func stop() async {
        cancelActiveRecording()
        lock.withLock {
            if let activeEngine = engine {
                if isTapInstalled {
                    activeEngine.inputNode.removeTap(onBus: 0)
                    isTapInstalled = false
                }
                if activeEngine.isRunning {
                    activeEngine.stop()
                }
            }
            isPrepared = false
            engine = nil
            latestLevelDBFS = -120.0
        }
    }

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData else { return }
        let ch0 = channelData[0]
        let bufSampleRate = buffer.format.sampleRate

        var sumSquares: Double = 0
        for i in 0..<frameLength {
            let v = Double(ch0[i])
            sumSquares += v * v
        }
        let rms = sqrt(sumSquares / Double(frameLength))
        let levelDB = rms > 1e-9 ? 20.0 * log10(rms) : -120.0

        var completed: (CheckedContinuation<([Float], Double), Error>, [Float], Double)?
        var shouldRemoveTapAsync = false
        lock.lock()
        latestLevelDBFS = levelDB
        if recordingContinuation != nil {
            if bufSampleRate > 0 {
                capturedSampleRate = bufSampleRate
            }
            let remaining = targetSampleCount - recordedSamples.count
            let toCopy = min(remaining, frameLength)
            if toCopy > 0 {
                recordedSamples.append(contentsOf: UnsafeBufferPointer(start: ch0, count: toCopy))
            }
            if recordedSamples.count >= targetSampleCount {
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
                shouldRemoveTapAsync = isTapInstalled
                isTapInstalled = false
                let result = recordedSamples
                let rate = capturedSampleRate
                recordedSamples.removeAll(keepingCapacity: false)
                if let cont = recordingContinuation {
                    recordingContinuation = nil
                    completed = (cont, result, rate)
                }
            }
        }
        lock.unlock()

        if shouldRemoveTapAsync {
            // Never call removeTap synchronously inside CoreAudio's real-time tap callback.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    if !self.isTapInstalled, let activeEngine = self.engine {
                        activeEngine.inputNode.removeTap(onBus: 0)
                    }
                }
            }
        }

        if let (cont, result, rate) = completed {
            cont.resume(returning: (result, rate))
        }
    }

    private func timeoutActiveRecording() {
        lock.lock()
        timeoutWorkItem = nil
        if let activeEngine = engine, isTapInstalled {
            activeEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        recordedSamples.removeAll(keepingCapacity: false)
        let pending = recordingContinuation
        recordingContinuation = nil
        lock.unlock()
        pending?.resume(throwing: LocalMicCaptureError.captureTimedOut)
    }

    private func cancelActiveRecording() {
        lock.lock()
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        if let activeEngine = engine, isTapInstalled {
            activeEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        recordedSamples.removeAll(keepingCapacity: false)
        let pending = recordingContinuation
        recordingContinuation = nil
        lock.unlock()
        pending?.resume(throwing: LocalMicCaptureError.cancelled)
    }
}
