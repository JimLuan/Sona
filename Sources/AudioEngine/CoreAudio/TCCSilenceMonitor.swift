import Foundation

/// State of TCC system audio capture silence detection (Red Team P1-2).
public enum TCCSilenceState: Sendable, Equatable {
    case idle
    case healthy
    case silenceRecoveryRequired
}

/// Pure, deterministic state machine for detecting macOS TCC all-zero PCM silence traps.
/// Strictly requires an external process reporting kAudioProcessPropertyIsRunningOutput == 1
/// and >= 1.5s of continuous all-zero frames (nonZeroBuffers == 0); never injects self-process probes.
public struct TCCSilenceEvaluator: Sendable {
    public let silenceThresholdSeconds: TimeInterval
    private var zeroStreakStartedAt: Date?
    private var lastObservedTotalBuffers: UInt64 = 0

    public init(silenceThresholdSeconds: TimeInterval = 1.5) {
        self.silenceThresholdSeconds = max(0.1, silenceThresholdSeconds)
    }

    public mutating func reset() {
        zeroStreakStartedAt = nil
        lastObservedTotalBuffers = 0
    }

    public mutating func evaluate(
        snapshot: TapHealthSnapshot,
        externalPlaybackActive: Bool,
        isSystemMuted: Bool = false,
        now: Date = Date()
    ) -> TCCSilenceState {
        // Non-zero input audio proves TCC audio capture permission is granted and flowing.
        if snapshot.nonZeroBuffers > 0 {
            zeroStreakStartedAt = nil
            lastObservedTotalBuffers = snapshot.totalBuffers
            return .healthy
        }

        // Only evaluate while Tap is actively running, system is not muted, and an external app is playing.
        guard snapshot.isRunning,
              externalPlaybackActive,
              !isSystemMuted,
              snapshot.consecutiveZeroBuffers > 0 else {
            zeroStreakStartedAt = nil
            lastObservedTotalBuffers = snapshot.totalBuffers
            return .idle
        }

        // Ensure IOProc is actually advancing buffers (or already observed advancing).
        if zeroStreakStartedAt == nil {
            zeroStreakStartedAt = now
            lastObservedTotalBuffers = snapshot.totalBuffers
            return .idle
        }

        if snapshot.totalBuffers < lastObservedTotalBuffers {
            // Counters were reset (e.g. Tap restarted); restart timing window cleanly.
            zeroStreakStartedAt = now
            lastObservedTotalBuffers = snapshot.totalBuffers
            return .idle
        }

        lastObservedTotalBuffers = snapshot.totalBuffers
        if let startedAt = zeroStreakStartedAt,
           now.timeIntervalSince(startedAt) >= silenceThresholdSeconds {
            return .silenceRecoveryRequired
        }
        return .idle
    }
}

/// Background monitor polling CoreAudio external playback status and DSP telemetry every 500 ms.
public actor TCCSilenceMonitor {
    public typealias ExternalPlaybackProbe = @Sendable () -> Bool
    public typealias SystemMuteProbe = @Sendable () -> Bool
    public typealias ClockProvider = @Sendable () -> Date

    /// Deep link to macOS System Settings -> Privacy & Security -> System Audio Recording Only.
    public static let systemSettingsAudioCaptureURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
    )!

    private let dspEngine: RealtimeDSPEngine
    private let externalPlaybackProbe: ExternalPlaybackProbe
    private let systemMuteProbe: SystemMuteProbe
    private let clock: ClockProvider
    private let pollIntervalSeconds: TimeInterval

    private var evaluator: TCCSilenceEvaluator
    private var currentState: TCCSilenceState = .idle
    private var monitoringTask: Task<Void, Never>?
    private var continuations: [UUID: AsyncStream<TCCSilenceState>.Continuation] = [:]

    public init(
        dspEngine: RealtimeDSPEngine,
        silenceThresholdSeconds: TimeInterval = 1.5,
        pollIntervalSeconds: TimeInterval = 0.5,
        externalPlaybackProbe: @escaping ExternalPlaybackProbe = {
            CoreAudioHelpers.hasExternalProcessRunningOutput()
        },
        systemMuteProbe: @escaping SystemMuteProbe = {
            guard let devID = CoreAudioHelpers.defaultOutputDeviceID() else { return false }
            return CoreAudioHelpers.isDeviceMutedOrZeroVolume(deviceID: devID)
        },
        clock: @escaping ClockProvider = { Date() }
    ) {
        self.dspEngine = dspEngine
        self.evaluator = TCCSilenceEvaluator(silenceThresholdSeconds: silenceThresholdSeconds)
        self.pollIntervalSeconds = max(0.05, pollIntervalSeconds)
        self.externalPlaybackProbe = externalPlaybackProbe
        self.systemMuteProbe = systemMuteProbe
        self.clock = clock
    }

    public func state() -> TCCSilenceState {
        currentState
    }

    public func stateStream() -> AsyncStream<TCCSilenceState> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(currentState)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    /// Executes a single deterministic evaluation step (useful for both polling loop and unit tests).
    @discardableResult
    public func pollOnce() -> TCCSilenceState {
        let snapshot = dspEngine.readTelemetry()
        let externalActive = externalPlaybackProbe()
        let muted = systemMuteProbe()
        let nextState = evaluator.evaluate(
            snapshot: snapshot,
            externalPlaybackActive: externalActive,
            isSystemMuted: muted,
            now: clock()
        )
        if nextState != currentState {
            currentState = nextState
            dspEngine.setTCCSilenceDetected(nextState == .silenceRecoveryRequired)
            for continuation in continuations.values {
                continuation.yield(nextState)
            }
        }
        return nextState
    }

    public func startMonitoring() {
        guard monitoringTask == nil else { return }
        let intervalNs = UInt64(pollIntervalSeconds * 1_000_000_000.0)
        monitoringTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.pollOnce()
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    public func stopMonitoring() {
        monitoringTask?.cancel()
        monitoringTask = nil
        evaluator.reset()
        currentState = .idle
        dspEngine.setTCCSilenceDetected(false)
    }
}
