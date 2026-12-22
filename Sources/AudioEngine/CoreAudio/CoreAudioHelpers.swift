import AcousticDSP
import AudioToolbox
import CoreAudio
import Foundation

/// Shared identifiers and defaults aligned with frozen-spec-addendum P0-1.
public enum AudioEngineConstants {
    public static let bundleIdentifier = "com.a3acoustic.calibrator"
    public static let appSupportFolderName = "A3AcousticCalibrator"
    public static let privateAggregateUIDPrefix = "com.a3acoustic.calibrator.agg."
    public static let defaultSampleRate: Double = 48_000.0
}

/// Errors emitted by the CoreAudio Process Tap and realtime DSP engine.
public enum AudioEngineError: Error, LocalizedError, Sendable, Equatable {
    case deviceNotFound(uid: String)
    case selfProcessObjectUnavailable(OSStatus)
    case processTapCreationFailed(OSStatus)
    case tapUIDUnavailable(OSStatus)
    case tapFormatUnavailable(OSStatus)
    case unsupportedStreamFormat(formatID: UInt32, formatFlags: UInt32, bitsPerChannel: UInt32)
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case ioProcNotDeliveringCallbacks
    case dspContextUnavailable

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let uid):
            return "未找到指定的音频输出设备（UID: \(uid)）"
        case .selfProcessObjectUnavailable(let status):
            return "无法获取当前应用的音频进程标识（错误码: \(status)）"
        case .processTapCreationFailed(let status):
            return "创建系统音频接管 Tap 失败（错误码: \(status)）"
        case .tapUIDUnavailable(let status):
            return "读取 Process Tap 标识失败（错误码: \(status)）"
        case .tapFormatUnavailable(let status):
            return "读取 Process Tap 音频流格式失败（错误码: \(status)）"
        case .unsupportedStreamFormat(let formatID, let formatFlags, let bitsPerChannel):
            return "音频流格式非 Float32（formatID=\(formatID), flags=\(formatFlags), bits=\(bitsPerChannel)）"
        case .aggregateDeviceCreationFailed(let status):
            return "创建私有聚合音频设备失败（错误码: \(status)）"
        case .ioProcCreationFailed(let status):
            return "注册实时音频处理回调失败（错误码: \(status)）"
        case .deviceStartFailed(let status):
            return "启动实时音频输出链路失败（错误码: \(status)）"
        case .ioProcNotDeliveringCallbacks:
            return "实时音频输出回调未启动（CoreAudio IOProc 无回调），请检查输出设备连接与系统音频录制权限"
        case .dspContextUnavailable:
            return "实时 DSP 内核上下文初始化失败"
        }
    }
}

/// Low-level CoreAudio property accessors and stream format validators.
public enum CoreAudioHelpers {
    public static let systemObjectID = AudioObjectID(kAudioObjectSystemObject)

    public static func makeAddress(
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func allDeviceIDs() -> [AudioObjectID] {
        var addr = makeAddress(selector: kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObjectID, &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var devices = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        let status = AudioObjectGetPropertyData(systemObjectID, &addr, 0, nil, &size, &devices)
        guard status == noErr else { return [] }
        return devices
    }

    public static func defaultOutputDeviceID() -> AudioObjectID? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    public static func defaultInputDeviceID() -> AudioObjectID? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var addr = makeAddress(selector: selector)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(systemObjectID, &addr, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    public static func deviceID(forUID uid: String) -> AudioObjectID? {
        for id in allDeviceIDs() {
            if deviceUID(for: id) == uid {
                return id
            }
        }
        return nil
    }

    public static func stringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = makeAddress(selector: selector, scope: scope)
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let retained = cfStr?.takeRetainedValue() else { return nil }
        return retained as String
    }

    public static func deviceUID(for deviceID: AudioObjectID) -> String? {
        stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    public static func deviceName(for deviceID: AudioObjectID) -> String? {
        stringProperty(objectID: deviceID, selector: kAudioObjectPropertyName)
    }

    public static func nominalSampleRate(for deviceID: AudioObjectID) -> Double? {
        var addr = makeAddress(selector: kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        guard status == noErr, rate > 0 else { return nil }
        return rate
    }

    public static func transportType(for deviceID: AudioObjectID) -> UInt32? {
        var addr = makeAddress(selector: kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport)
        guard status == noErr else { return nil }
        return transport
    }

    public static func channelCount(for deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = makeAddress(selector: kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw)
        guard status == noErr else { return 0 }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    public static func streamFormat(
        for objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> (AudioStreamBasicDescription?, OSStatus) {
        var addr = makeAddress(selector: selector, scope: scope)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &asbd)
        guard status == noErr else { return (nil, status) }
        return (asbd, noErr)
    }

    /// Validates that a CoreAudio stream format is linear PCM Float32 with >= 1 channel.
    public static func validateFloat32Format(_ asbd: AudioStreamBasicDescription) throws {
        let isLinearPCM = asbd.mFormatID == kAudioFormatLinearPCM
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let is32Bit = asbd.mBitsPerChannel == 32
        let hasChannels = asbd.mChannelsPerFrame >= 1
        guard isLinearPCM && isFloat && is32Bit && hasChannels else {
            throw AudioEngineError.unsupportedStreamFormat(
                formatID: asbd.mFormatID,
                formatFlags: asbd.mFormatFlags,
                bitsPerChannel: asbd.mBitsPerChannel
            )
        }
    }

    /// Classifies input devices strictly via CoreAudio transport type & name (P1-1: no AVCaptureDevice.continuityMicrophone).
    public static func classifyMicSourceKind(transportType: UInt32?, name: String) -> MicSourceKind {
        if let transport = transportType {
            if transport == kAudioDeviceTransportTypeContinuityCaptureWired ||
                transport == kAudioDeviceTransportTypeContinuityCaptureWireless {
                return .continuityCamera
            }
            if transport == kAudioDeviceTransportTypeBuiltIn {
                return .builtInMac
            }
            if transport == kAudioDeviceTransportTypeUSB {
                return .usbMeasurement
            }
        }
        let lower = name.lowercased()
        if lower.contains("iphone") || lower.contains("continuity") || lower.contains("连续互通") {
            return .continuityCamera
        }
        if lower.contains("built-in") || lower.contains("macbook") || lower.contains("内置") {
            return .builtInMac
        }
        return .usbMeasurement
    }

    /// Translates a POSIX PID to its CoreAudio Process ObjectID after warming up HAL client state.
    public static func translatePIDToProcessObject(pid: pid_t = getpid()) -> (AudioObjectID?, OSStatus) {
        _ = allDeviceIDs()
        var addr = makeAddress(selector: kAudioHardwarePropertyTranslatePIDToProcessObject)
        var targetPID = pid
        var processObj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            systemObjectID,
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &targetPID,
            &size,
            &processObj
        )
        guard status == noErr, processObj != AudioObjectID(kAudioObjectUnknown) else {
            return (nil, status)
        }
        return (processObj, noErr)
    }

    public static func listProcessObjectIDs() -> [AudioObjectID] {
        var addr = makeAddress(selector: kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObjectID, &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var list = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        let status = AudioObjectGetPropertyData(systemObjectID, &addr, 0, nil, &size, &list)
        guard status == noErr else { return [] }
        return list
    }

    public static func processPID(for processObjectID: AudioObjectID) -> pid_t? {
        var addr = makeAddress(selector: kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(processObjectID, &addr, 0, nil, &size, &pid)
        guard status == noErr else { return nil }
        return pid
    }

    public static func isProcessRunningOutput(_ processObjectID: AudioObjectID) -> Bool {
        var addr = makeAddress(selector: kAudioProcessPropertyIsRunningOutput)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(processObjectID, &addr, 0, nil, &size, &running)
        return status == noErr && running == 1
    }

    /// Returns true iff any external process (PID != excludingPID) currently reports kAudioProcessPropertyIsRunningOutput == 1.
    public static func hasExternalProcessRunningOutput(excludingPID: pid_t = getpid()) -> Bool {
        for objID in listProcessObjectIDs() {
            if let pid = processPID(for: objID), pid == excludingPID {
                continue
            }
            if isProcessRunningOutput(objID) {
                return true
            }
        }
        return false
    }

    public static func isDeviceMutedOrZeroVolume(deviceID: AudioObjectID) -> Bool {
        var muteAddr = makeAddress(selector: kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput)
        if AudioObjectHasProperty(deviceID, &muteAddr) {
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &size, &muted) == noErr, muted != 0 {
                return true
            }
        }
        var volAddr = makeAddress(
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput
        )
        if AudioObjectHasProperty(deviceID, &volAddr) {
            var volume: Float32 = 1.0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceID, &volAddr, 0, nil, &size, &volume) == noErr, volume <= 0.0001 {
                return true
            }
        }
        return false
    }

    public static func describeDevice(
        _ deviceID: AudioObjectID,
        defaultOutputID: AudioObjectID?,
        defaultInputID: AudioObjectID?
    ) -> AudioDeviceDescriptor? {
        guard let uid = deviceUID(for: deviceID),
              !uid.hasPrefix(AudioEngineConstants.privateAggregateUIDPrefix) else {
            return nil
        }
        let name = deviceName(for: deviceID) ?? uid
        let outCh = channelCount(for: deviceID, scope: kAudioDevicePropertyScopeOutput)
        let inCh = channelCount(for: deviceID, scope: kAudioDevicePropertyScopeInput)
        guard outCh > 0 || inCh > 0 else { return nil }
        let sampleRate = nominalSampleRate(for: deviceID) ?? AudioEngineConstants.defaultSampleRate
        let isOutput = outCh > 0
        let isInput = inCh > 0
        let micKind = isInput ? classifyMicSourceKind(transportType: transportType(for: deviceID), name: name) : nil
        let isDefault = (isOutput && deviceID == defaultOutputID) || (isInput && deviceID == defaultInputID)
        return AudioDeviceDescriptor(
            deviceID: deviceID,
            uid: uid,
            name: name,
            sampleRate: sampleRate,
            channelCount: isOutput ? outCh : inCh,
            isInput: isInput,
            isOutput: isOutput,
            micSourceKind: micKind,
            isDefault: isDefault
        )
    }
}
