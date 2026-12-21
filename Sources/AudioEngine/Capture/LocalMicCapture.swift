import AcousticDSP
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// Errors thrown by `LocalMicCapture` when binding or recording from macOS input devices.
public enum LocalMicCaptureError: Error, LocalizedError, Sendable {
    case deviceNotFound(uid: String)
    case microphonePermissionDenied
    case failedToBindInputDevice(OSStatus)
    case engineStartFailed(String)
    case invalidInputFormat
    case captureTimedOut
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let uid):
            return "未找到指定的麦克风设备（\(uid.isEmpty ? "系统默认麦克风" : uid)）"
        case .microphonePermissionDenied:
            return "尚未开启麦克风权限，请在“系统设置 → 隐私与安全性 → 麦克风”中允许本应用，或改用手机扫码收音"
        case .failedToBindInputDevice(let status):
            return "无法绑定麦克风输入设备（OSStatus: \(status)）"
        case .engineStartFailed(let reason):
            return "麦克风录音启动失败：\(reason)"
        case .invalidInputFormat:
            return "麦克风输入流格式无效"
        case .captureTimedOut:
            return "麦克风录音超时，请检查麦克风权限与连接状态"
        case .cancelled:
            return "麦克风录音已取消"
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

    public static func defaultInputDevice() -> AudioDeviceDescriptor? {
        enumerateInputDevices().first { $0.isDefault } ?? enumerateInputDevices().first
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids
        ) == noErr else {
            return []
        }
        return ids
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr else {
            return 0
        }
        return deviceID
    }

    private static func channelCount(for deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, raw) == noErr else {
            return 0
        }
        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr,
              rate > 0 else {
            return nil
        }
        return rate
    }

    private static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return nil
        }
        return transport
    }
}

/// Pure-input CoreAudio AudioQueue microphone capture provider.
///
/// Completely decoupled from AVAudioEngine and from the system default output device clock:
/// even when the output DAC runs at 192 kHz while the built-in MacBook Air microphone runs at
/// 48 kHz mono, AudioQueueNewInputWithDispatchQueue binds strictly to the input device UID
/// at the microphone's own native sample rate and delivers Float32 mono PCM without ever
/// triggering AVAudioEngineGraph format mismatch errors (-10868 / -10877).
public final class LocalMicCapture: AudioCaptureProvider, @unchecked Sendable {
    public let sourceKind: MicSourceKind
    public var requiresLowFrequencyCompensation: Bool {
        sourceKind == .builtInMac
    }
    public let displayName: String
    public let deviceUID: String
    public let deviceID: AudioDeviceID

    private let stateLock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.a3calibrator.localmic.audioqueue.callback", qos: .userInteractive)
    private let teardownQueue = DispatchQueue(label: "com.a3calibrator.localmic.audioqueue.teardown", qos: .userInitiated)

    private var resolvedDevice: AudioDeviceDescriptor?
    private var latestLevelDBFS: Double = -120.0
    private var activeSession: ActiveAudioQueueSession?

    public init(descriptor: AudioDeviceDescriptor) {
        self.deviceID = descriptor.deviceID
        self.deviceUID = descriptor.uid
        self.displayName = descriptor.name
        self.sourceKind = descriptor.micSourceKind ?? .builtInMac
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

    deinit {
        let session = stateLock.withLock { () -> ActiveAudioQueueSession? in
            let current = activeSession
            activeSession = nil
            return current
        }
        session?.abort(error: LocalMicCaptureError.cancelled)
    }

    public func prepare() async throws {
        // 1. Verify macOS Microphone TCC permission before touching AudioQueue hardware.
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch authStatus {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                throw LocalMicCaptureError.microphonePermissionDenied
            }
        case .denied, .restricted:
            throw LocalMicCaptureError.microphonePermissionDenied
        @unknown default:
            throw LocalMicCaptureError.microphonePermissionDenied
        }

        // 2. Resolve target input device and its true native sample rate (never touching output DAC).
        let target = try resolveTargetInputDevice()
        guard target.sampleRate > 0, target.sampleRate.isFinite else {
            throw LocalMicCaptureError.invalidInputFormat
        }
        stateLock.withLock {
            resolvedDevice = target
        }
    }

    public func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
        _ = phase
        let cachedDevice = stateLock.withLock { resolvedDevice }
        if cachedDevice == nil {
            try await prepare()
        }

        let target = try stateLock.withLock { () -> AudioDeviceDescriptor in
            if let cached = resolvedDevice {
                return cached
            }
            return try resolveTargetInputDevice()
        }

        let nativeSampleRate = target.sampleRate
        guard nativeSampleRate > 0, nativeSampleRate.isFinite else {
            throw LocalMicCaptureError.invalidInputFormat
        }
        let targetCount = max(1, Int((max(0.05, durationSeconds) * nativeSampleRate).rounded()))

        // Abort any stale session before starting a fresh pure-input AudioQueue.
        let previous = stateLock.withLock { () -> ActiveAudioQueueSession? in
            let old = activeSession
            activeSession = nil
            return old
        }
        previous?.abort(error: LocalMicCaptureError.cancelled)

        let session = ActiveAudioQueueSession(
            targetSampleCount: targetCount,
            sampleRate: nativeSampleRate,
            teardownQueue: teardownQueue,
            onLevelUpdate: { [weak self] levelDB in
                self?.stateLock.withLock {
                    self?.latestLevelDBFS = levelDB
                }
            }
        )

        stateLock.withLock {
            activeSession = session
        }

        let samples: [Float]
        do {
            samples = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    do {
                        try session.start(
                            deviceUID: target.uid,
                            durationSeconds: durationSeconds,
                            callbackQueue: callbackQueue,
                            continuation: continuation
                        )
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            } onCancel: {
                session.abort(error: LocalMicCaptureError.cancelled)
            }
        } catch {
            stateLock.withLock {
                if activeSession === session {
                    activeSession = nil
                }
            }
            throw error
        }

        stateLock.withLock {
            if activeSession === session {
                activeSession = nil
            }
        }

        return CapturedAudioBuffer(
            samples: samples,
            sampleRate: nativeSampleRate,
            sourceKind: sourceKind,
            compensationApplied: false
        )
    }

    public func currentInputLevelDBFS() async -> Double {
        stateLock.withLock { latestLevelDBFS }
    }

    public func stop() async {
        let session = stateLock.withLock { () -> ActiveAudioQueueSession? in
            let current = activeSession
            activeSession = nil
            return current
        }
        session?.abort(error: LocalMicCaptureError.cancelled)
    }

    private func resolveTargetInputDevice() throws -> AudioDeviceDescriptor {
        let allInputs = LocalMicDeviceEnumerator.enumerateInputDevices()
        if !deviceUID.isEmpty, let byUID = allInputs.first(where: { $0.uid == deviceUID }) {
            return byUID
        }
        if deviceID != 0, let byID = allInputs.first(where: { $0.deviceID == deviceID }) {
            return byID
        }
        if deviceUID.isEmpty && deviceID == 0,
           let fallback = allInputs.first(where: { $0.isDefault }) ?? allInputs.first {
            return fallback
        }
        throw LocalMicCaptureError.deviceNotFound(uid: deviceUID)
    }
}

/// Thread-safe single-capture AudioQueue session.
/// Guarantees every continuation is resumed exactly once and AudioQueueDispose
/// is always invoked off the AudioQueue callback queue.
private struct SendableAudioQueueRef: @unchecked Sendable {
    let raw: AudioQueueRef
}

private final class ActiveAudioQueueSession: @unchecked Sendable {
    private let lock = NSLock()
    private let targetSampleCount: Int
    private let sampleRate: Double
    private let teardownQueue: DispatchQueue
    private let onLevelUpdate: @Sendable (Double) -> Void

    private var audioQueue: AudioQueueRef?
    private var recordedSamples: [Float] = []
    private var continuation: CheckedContinuation<[Float], Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var finished: Bool = false

    init(
        targetSampleCount: Int,
        sampleRate: Double,
        teardownQueue: DispatchQueue,
        onLevelUpdate: @escaping @Sendable (Double) -> Void
    ) {
        self.targetSampleCount = targetSampleCount
        self.sampleRate = sampleRate
        self.teardownQueue = teardownQueue
        self.onLevelUpdate = onLevelUpdate
        self.recordedSamples.reserveCapacity(targetSampleCount)
    }

    func start(
        deviceUID: String,
        durationSeconds: Double,
        callbackQueue: DispatchQueue,
        continuation: CheckedContinuation<[Float], Error>
    ) throws {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var createdQueue: AudioQueueRef?
        let createStatus = AudioQueueNewInputWithDispatchQueue(
            &createdQueue,
            &asbd,
            0,
            callbackQueue
        ) { [weak self] queue, buffer, _, _, _ in
            self?.handleInputBuffer(queue: queue, buffer: buffer)
        }

        guard createStatus == noErr, let queue = createdQueue else {
            throw LocalMicCaptureError.engineStartFailed("AudioQueueNewInput 失败（OSStatus: \(createStatus)）")
        }

        // Bind strictly to the requested input device UID so output DAC sample rate has zero influence.
        if !deviceUID.isEmpty {
            var cfUIDRef = Unmanaged.passUnretained(deviceUID as CFString)
            let bindStatus = withUnsafePointer(to: &cfUIDRef) { ptr in
                AudioQueueSetProperty(
                    queue,
                    kAudioQueueProperty_CurrentDevice,
                    ptr,
                    UInt32(MemoryLayout<Unmanaged<CFString>>.size)
                )
            }
            if bindStatus != noErr {
                AudioQueueDispose(queue, true)
                throw LocalMicCaptureError.failedToBindInputDevice(bindStatus)
            }
        }

        // Allocate 4 input buffers (~40 ms each at 48 kHz).
        let framesPerBuffer = max(512, min(4096, Int((sampleRate * 0.04).rounded())))
        let bufferByteSize = UInt32(framesPerBuffer * MemoryLayout<Float>.size)
        for _ in 0..<4 {
            var bufRef: AudioQueueBufferRef?
            let allocStatus = AudioQueueAllocateBuffer(queue, bufferByteSize, &bufRef)
            guard allocStatus == noErr, let buf = bufRef else {
                AudioQueueDispose(queue, true)
                throw LocalMicCaptureError.engineStartFailed("AudioQueueAllocateBuffer 失败（OSStatus: \(allocStatus)）")
            }
            let enqStatus = AudioQueueEnqueueBuffer(queue, buf, 0, nil)
            guard enqStatus == noErr else {
                AudioQueueDispose(queue, true)
                throw LocalMicCaptureError.engineStartFailed("AudioQueueEnqueueBuffer 失败（OSStatus: \(enqStatus)）")
            }
        }

        let timeoutSeconds = max(4.0, durationSeconds + 3.5)
        let workItem = DispatchWorkItem { [weak self] in
            self?.abort(error: LocalMicCaptureError.captureTimedOut)
        }

        lock.lock()
        if finished {
            lock.unlock()
            AudioQueueDispose(queue, true)
            throw LocalMicCaptureError.cancelled
        }
        self.audioQueue = queue
        self.continuation = continuation
        self.timeoutWorkItem = workItem
        lock.unlock()

        let startStatus = AudioQueueStart(queue, nil)
        if startStatus != noErr {
            // Take back continuation before throwing so it is not double-resumed.
            lock.lock()
            self.finished = true
            self.continuation = nil
            self.timeoutWorkItem = nil
            let q = self.audioQueue
            self.audioQueue = nil
            lock.unlock()
            if let q {
                AudioQueueDispose(q, true)
            }
            throw LocalMicCaptureError.engineStartFailed("AudioQueueStart 失败（OSStatus: \(startStatus)）")
        }

        teardownQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: workItem)
    }

    private func handleInputBuffer(queue: AudioQueueRef, buffer: AudioQueueBufferRef) {
        let byteSize = Int(buffer.pointee.mAudioDataByteSize)
        let sampleCount = byteSize / MemoryLayout<Float>.size
        if sampleCount <= 0 {
            let shouldReenqueue = lock.withLock { !finished }
            if shouldReenqueue {
                _ = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            }
            return
        }

        let floatPtr = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
        var sumSquares = 0.0
        for i in 0..<sampleCount {
            let v = Double(floatPtr[i])
            sumSquares += v * v
        }
        let rms = sqrt(sumSquares / Double(sampleCount))
        let levelDB = rms > 1e-9 ? 20.0 * log10(rms) : -120.0
        onLevelUpdate(levelDB)

        var completedContinuation: CheckedContinuation<[Float], Error>?
        var completedSamples: [Float]?
        var queueToDispose: AudioQueueRef?
        var shouldReenqueue = false

        lock.lock()
        if !finished {
            let remaining = targetSampleCount - recordedSamples.count
            let toCopy = min(remaining, sampleCount)
            if toCopy > 0 {
                recordedSamples.append(contentsOf: UnsafeBufferPointer(start: floatPtr, count: toCopy))
            }
            if recordedSamples.count >= targetSampleCount {
                finished = true
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
                completedSamples = recordedSamples
                recordedSamples.removeAll(keepingCapacity: false)
                completedContinuation = continuation
                continuation = nil
                queueToDispose = audioQueue
                audioQueue = nil
            } else {
                shouldReenqueue = true
            }
        }
        lock.unlock()

        if shouldReenqueue {
            _ = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }

        if let q = queueToDispose {
            let box = SendableAudioQueueRef(raw: q)
            // Never call AudioQueueStop/Dispose synchronously on the callback queue.
            teardownQueue.async {
                AudioQueueStop(box.raw, true)
                AudioQueueDispose(box.raw, true)
            }
        }

        if let cont = completedContinuation, let samples = completedSamples {
            cont.resume(returning: samples)
        }
    }

    func abort(error: Error) {
        var pendingContinuation: CheckedContinuation<[Float], Error>?
        var queueToDispose: AudioQueueRef?

        lock.lock()
        if !finished {
            finished = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            recordedSamples.removeAll(keepingCapacity: false)
            pendingContinuation = continuation
            continuation = nil
            queueToDispose = audioQueue
            audioQueue = nil
        }
        lock.unlock()

        if let q = queueToDispose {
            let box = SendableAudioQueueRef(raw: q)
            teardownQueue.async {
                AudioQueueStop(box.raw, true)
                AudioQueueDispose(box.raw, true)
            }
        }

        pendingContinuation?.resume(throwing: error)
    }
}
