import AcousticDSP
import CoreAudio
import CRealtimeDSP
import Foundation
import os

/// Manages macOS native CoreAudio Process Tap + Private Aggregate Device + C IOProc lifecycle.
/// Guarantees automatic teardown on error, deinit, or explicit stop so system audio always restores.
public actor ProcessTapController: ProcessTapControlling {
    private struct ActiveHandles: @unchecked Sendable {
        var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?
        var physicalDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        var sampleRateListener: AudioObjectPropertyListenerBlock?
    }

    private let dspEngine: RealtimeDSPEngine
    private let handlesLock = OSAllocatedUnfairLock(initialState: ActiveHandles())
    private let listenerQueue = DispatchQueue(label: "com.a3acoustic.calibrator.tap.samplerate")

    private var _isRunning: Bool = false
    private var _activeDeviceUID: String?
    /// Serializes async start()/stop() transitions across suspension points (e.g. verifyIOProcLiveness)
    /// so Swift actor reentrancy can NEVER spawn duplicate IOProcs on the same A3DSPContext.
    private var isLifecycleBusy: Bool = false
    private var lifecycleWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireLifecycleLock() async {
        if !isLifecycleBusy {
            isLifecycleBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            lifecycleWaiters.append(continuation)
        }
    }

    private func releaseLifecycleLock() {
        if !lifecycleWaiters.isEmpty {
            let next = lifecycleWaiters.removeFirst()
            next.resume()
        } else {
            isLifecycleBusy = false
        }
    }

    public init(dspEngine: RealtimeDSPEngine) {
        self.dspEngine = dspEngine
    }

    deinit {
        emergencyTeardownSync()
    }

    public var isRunning: Bool {
        _isRunning
    }

    public var activeDeviceUID: String? {
        _activeDeviceUID
    }

    /// Builds a self-excluding, private, mutedWhenTapped CATapDescription for a target physical output device.
    public static func buildTapDescription(
        excludingProcesses: [AudioObjectID],
        targetOutputDeviceUID: String
    ) -> CATapDescription {
        let tapDesc = CATapDescription(
            excludingProcesses: excludingProcesses,
            deviceUID: targetOutputDeviceUID,
            stream: 0
        )
        tapDesc.name = "A3AcousticCalibratorTap"
        tapDesc.isPrivate = true
        tapDesc.isExclusive = true
        tapDesc.muteBehavior = .mutedWhenTapped
        if #available(macOS 26.0, *), let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
            tapDesc.bundleIDs = [bid]
        }
        return tapDesc
    }

    /// Builds the private aggregate device dictionary pairing the Tap input with the target speaker output.
    public static func buildAggregateDeviceDescription(
        targetOutputDeviceUID: String,
        tapUID: String
    ) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "A3CalibratorPrivateAggregate",
            kAudioAggregateDeviceUIDKey: "\(AudioEngineConstants.privateAggregateUIDPrefix)\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: targetOutputDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // AudioHardware.h: TapAutoStart=true defers aggregate IOContext until an external tapped
            // app plays audio, leaving a3_dsp_io_proc with 0 callbacks while the system is idle.
            // False starts IOProc immediately on AudioDeviceStart while still tapping & muting external apps.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: targetOutputDeviceUID,
                    kAudioSubDeviceDriftCompensationKey: false,
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
    }

    /// Verifies that CoreAudio actually starts delivering IOProc callbacks after AudioDeviceStart.
    /// Prevents silent false-success starts when HAL suspends or stalls the aggregate IOContext.
    public static func verifyIOProcLiveness(
        baselineBuffers: UInt64,
        timeoutNanoseconds: UInt64 = 600_000_000,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        readBufferCount: @Sendable () -> UInt64
    ) async throws {
        if readBufferCount() > baselineBuffers {
            return
        }
        let step = max(UInt64(1_000_000), pollIntervalNanoseconds)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try await Task.sleep(nanoseconds: step)
            if readBufferCount() > baselineBuffers {
                return
            }
        }
        if readBufferCount() > baselineBuffers {
            return
        }
        throw AudioEngineError.ioProcNotDeliveringCallbacks
    }

    public func start(targetOutputDeviceUID: String) async throws {
        await acquireLifecycleLock()
        defer { releaseLifecycleLock() }

        if _isRunning {
            if _activeDeviceUID == targetOutputDeviceUID {
                return
            }
            emergencyTeardownSync()
            _isRunning = false
            _activeDeviceUID = nil
        } else {
            // Defensive: ensure no leftover handles exist before creating a new Tap/AggregateDevice.
            emergencyTeardownSync()
        }

        guard let physicalDeviceID = CoreAudioHelpers.deviceID(forUID: targetOutputDeviceUID) else {
            throw AudioEngineError.deviceNotFound(uid: targetOutputDeviceUID)
        }

        let (selfProcessObj, pidStatus) = CoreAudioHelpers.translatePIDToProcessObject()
        let excludeProcesses: [AudioObjectID]
        if let procObj = selfProcessObj {
            excludeProcesses = [procObj]
        } else if pidStatus == noErr {
            excludeProcesses = []
        } else {
            throw AudioEngineError.selfProcessObjectUnavailable(pidStatus)
        }

        let tapDesc = Self.buildTapDescription(
            excludingProcesses: excludeProcesses,
            targetOutputDeviceUID: targetOutputDeviceUID
        )

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapStatus == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw AudioEngineError.processTapCreationFailed(tapStatus)
        }

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        var ioProcID: AudioDeviceIOProcID?

        do {
            guard let tapUID = CoreAudioHelpers.stringProperty(
                objectID: tapID,
                selector: kAudioTapPropertyUID
            ) else {
                throw AudioEngineError.tapUIDUnavailable(kAudioHardwareUnspecifiedError)
            }

            // Frozen Spec §3: validate Tap stream format is Float32 before starting IOProc.
            let (tapFormat, fmtStatus) = CoreAudioHelpers.streamFormat(
                for: tapID,
                selector: kAudioTapPropertyFormat
            )
            guard let asbd = tapFormat else {
                throw AudioEngineError.tapFormatUnavailable(fmtStatus)
            }
            try CoreAudioHelpers.validateFloat32Format(asbd)

            let aggDesc = Self.buildAggregateDeviceDescription(
                targetOutputDeviceUID: targetOutputDeviceUID,
                tapUID: tapUID
            )
            let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregateID)
            guard aggStatus == noErr, aggregateID != AudioObjectID(kAudioObjectUnknown) else {
                throw AudioEngineError.aggregateDeviceCreationFailed(aggStatus)
            }

            // Validate aggregate output stream format when exposed by HAL.
            let (aggOutFmt, _) = CoreAudioHelpers.streamFormat(
                for: aggregateID,
                selector: kAudioDevicePropertyStreamFormat,
                scope: kAudioDevicePropertyScopeOutput
            )
            if let aggASBD = aggOutFmt {
                try CoreAudioHelpers.validateFloat32Format(aggASBD)
            }

            let effectiveRate = CoreAudioHelpers.nominalSampleRate(for: aggregateID)
                ?? CoreAudioHelpers.nominalSampleRate(for: physicalDeviceID)
                ?? asbd.mSampleRate
            dspEngine.resetStates()
            dspEngine.updateSampleRate(effectiveRate)

            let ioStatus = AudioDeviceCreateIOProcID(
                aggregateID,
                a3_dsp_io_proc,
                dspEngine.rawContextPointer,
                &ioProcID
            )
            guard ioStatus == noErr, let createdIOProc = ioProcID else {
                throw AudioEngineError.ioProcCreationFailed(ioStatus)
            }

            // Register handles BEFORE AudioDeviceStart so signal/deinit teardown can never leak an IOProc.
            let initialHandles = ActiveHandles(
                tapID: tapID,
                aggregateDeviceID: aggregateID,
                ioProcID: createdIOProc,
                physicalDeviceID: physicalDeviceID,
                sampleRateListener: nil
            )
            handlesLock.withLock { handles in
                handles = initialHandles
            }
            let handlesRegistered = true

            let baselineBuffers = dspEngine.readTelemetry().totalBuffers
            let startStatus = AudioDeviceStart(aggregateID, createdIOProc)
            guard startStatus == noErr else {
                throw AudioEngineError.deviceStartFailed(startStatus)
            }

            try await Self.verifyIOProcLiveness(
                baselineBuffers: baselineBuffers,
                readBufferCount: { [dsp = dspEngine] in dsp.readTelemetry().totalBuffers }
            )

            let dsp = dspEngine
            let rateBlock: AudioObjectPropertyListenerBlock = { _, _ in
                if let updatedRate = CoreAudioHelpers.nominalSampleRate(for: physicalDeviceID) {
                    dsp.updateSampleRate(updatedRate)
                }
            }
            var rateAddr = CoreAudioHelpers.makeAddress(selector: kAudioDevicePropertyNominalSampleRate)
            AudioObjectAddPropertyListenerBlock(physicalDeviceID, &rateAddr, listenerQueue, rateBlock)

            let updatedHandles = ActiveHandles(
                tapID: tapID,
                aggregateDeviceID: aggregateID,
                ioProcID: createdIOProc,
                physicalDeviceID: physicalDeviceID,
                sampleRateListener: rateBlock
            )
            handlesLock.withLock { handles in
                handles = updatedHandles
            }

            _isRunning = true
            _activeDeviceUID = targetOutputDeviceUID
            dspEngine.setRunningState(true)
            _ = handlesRegistered
        } catch {
            // Guaranteed cleanup on partial startup failure so audio never stays muted or leaked.
            let hadRegisteredHandles = handlesLock.withLock {
                $0.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown)
                    || $0.tapID != AudioObjectID(kAudioObjectUnknown)
            }
            if hadRegisteredHandles {
                emergencyTeardownSync()
            } else {
                if aggregateID != AudioObjectID(kAudioObjectUnknown) {
                    if let createdIOProc = ioProcID {
                        AudioDeviceStop(aggregateID, createdIOProc)
                        AudioDeviceDestroyIOProcID(aggregateID, createdIOProc)
                    }
                    AudioHardwareDestroyAggregateDevice(aggregateID)
                }
                if tapID != AudioObjectID(kAudioObjectUnknown) {
                    AudioHardwareDestroyProcessTap(tapID)
                }
            }
            _isRunning = false
            _activeDeviceUID = nil
            dspEngine.setRunningState(false)
            throw error
        }
    }

    public func stop() async {
        await acquireLifecycleLock()
        defer { releaseLifecycleLock() }
        emergencyTeardownSync()
        _isRunning = false
        _activeDeviceUID = nil
    }

    public func healthSnapshot() async -> TapHealthSnapshot {
        dspEngine.readTelemetry()
    }

    /// Synchronous teardown safe to call from deinit, applicationWillTerminate, or POSIX signal handlers.
    public nonisolated func emergencyTeardownSync() {
        let handles = handlesLock.withLock { current -> ActiveHandles in
            let snapshot = current
            current = ActiveHandles()
            return snapshot
        }

        if let listener = handles.sampleRateListener,
           handles.physicalDeviceID != AudioObjectID(kAudioObjectUnknown) {
            var rateAddr = CoreAudioHelpers.makeAddress(selector: kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(handles.physicalDeviceID, &rateAddr, listenerQueue, listener)
        }

        if let procID = handles.ioProcID,
           handles.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(handles.aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(handles.aggregateDeviceID, procID)
        }

        if handles.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(handles.aggregateDeviceID)
        }

        if handles.tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(handles.tapID)
        }

        dspEngine.stopInjection()
        dspEngine.setRunningState(false)
    }
}
