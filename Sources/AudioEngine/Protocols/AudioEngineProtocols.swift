import AcousticDSP
import Foundation

/// Metadata descriptor for a macOS CoreAudio input or output device.
public struct AudioDeviceDescriptor: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { uid }
    public let deviceID: UInt32
    public let uid: String
    public let name: String
    public let sampleRate: Double
    public let channelCount: Int
    public let isInput: Bool
    public let isOutput: Bool
    public let micSourceKind: MicSourceKind?
    public let isDefault: Bool

    public init(
        deviceID: UInt32,
        uid: String,
        name: String,
        sampleRate: Double,
        channelCount: Int,
        isInput: Bool,
        isOutput: Bool,
        micSourceKind: MicSourceKind? = nil,
        isDefault: Bool = false
    ) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.isInput = isInput
        self.isOutput = isOutput
        self.micSourceKind = micSourceKind
        self.isDefault = isDefault
    }
}

/// Normalized mono PCM buffer returned by any microphone capture provider.
public struct CapturedAudioBuffer: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double
    public let sourceKind: MicSourceKind
    public let compensationApplied: Bool

    public init(
        samples: [Float],
        sampleRate: Double,
        sourceKind: MicSourceKind,
        compensationApplied: Bool = false
    ) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.sourceKind = sourceKind
        self.compensationApplied = compensationApplied
    }
}

/// Result of pre-measurement ambient noise & playback level check.
public struct EnvironmentCheckResult: Codable, Sendable, Equatable {
    public let noiseFloorDBFS: Double
    public let playbackPeakDBFS: Double
    public let issue: AudioEnvironmentIssue?
    public let passed: Bool

    public init(
        noiseFloorDBFS: Double,
        playbackPeakDBFS: Double,
        issue: AudioEnvironmentIssue?,
        passed: Bool
    ) {
        self.noiseFloorDBFS = noiseFloorDBFS
        self.playbackPeakDBFS = playbackPeakDBFS
        self.issue = issue
        self.passed = passed
    }
}

/// Atomic health & TCC silence telemetry snapshot from the realtime DSP Tap.
public struct TapHealthSnapshot: Codable, Sendable, Equatable {
    public let isRunning: Bool
    public let tccSilenceDetected: Bool
    public let totalBuffers: UInt64
    public let nonZeroBuffers: UInt64
    public let consecutiveZeroBuffers: UInt64
    public let inputPeak: Float
    public let outputPeak: Float
    public let publishedGeneration: UInt32
    public let consumedGeneration: UInt32
    public let sampleRate: Double
    public let maxOutputPeak: Float
    public let clippedSampleCount: UInt64
    public let maxSlewRate: Float
    public let nonFiniteCount: UInt64

    public init(
        isRunning: Bool,
        tccSilenceDetected: Bool,
        totalBuffers: UInt64,
        nonZeroBuffers: UInt64,
        consecutiveZeroBuffers: UInt64,
        inputPeak: Float,
        outputPeak: Float,
        publishedGeneration: UInt32,
        consumedGeneration: UInt32,
        sampleRate: Double,
        maxOutputPeak: Float = 0,
        clippedSampleCount: UInt64 = 0,
        maxSlewRate: Float = 0,
        nonFiniteCount: UInt64 = 0
    ) {
        self.isRunning = isRunning
        self.tccSilenceDetected = tccSilenceDetected
        self.totalBuffers = totalBuffers
        self.nonZeroBuffers = nonZeroBuffers
        self.consecutiveZeroBuffers = consecutiveZeroBuffers
        self.inputPeak = inputPeak
        self.outputPeak = outputPeak
        self.publishedGeneration = publishedGeneration
        self.consumedGeneration = consumedGeneration
        self.sampleRate = sampleRate
        self.maxOutputPeak = maxOutputPeak
        self.clippedSampleCount = clippedSampleCount
        self.maxSlewRate = maxSlewRate
        self.nonFiniteCount = nonFiniteCount
    }
}

/// Phase synchronized between Mac host and LAN phone web microphone client.
public enum LanMicPhase: String, Codable, Sendable, Equatable, Hashable {
    case idle
    case noiseCheck
    case levelCheck
    case recordingCenter
    case recordingLeft
    case recordingRight
    case verifyingB
    case done
}

/// Active LAN HTTPS web microphone session info for QR display.
public struct LanMicSessionInfo: Codable, Sendable, Equatable {
    public let url: URL
    public let token: String
    public let isClientConnected: Bool
    public let lastClientPing: Date?

    public init(
        url: URL,
        token: String,
        isClientConnected: Bool = false,
        lastClientPing: Date? = nil
    ) {
        self.url = url
        self.token = token
        self.isClientConnected = isClientConnected
        self.lastClientPing = lastClientPing
    }
}

/// Progress updates streamed from CalibrationOrchestrating to UI layers.
public struct CalibrationProgressEvent: Codable, Sendable, Equatable {
    public let step: WizardStep
    public let progress: Double
    public let statusText: String
    public let issue: AudioEnvironmentIssue?

    public init(
        step: WizardStep,
        progress: Double,
        statusText: String,
        issue: AudioEnvironmentIssue? = nil
    ) {
        self.step = step
        self.progress = progress
        self.statusText = statusText
        self.issue = issue
    }
}

/// Unified microphone capture interface (Continuity iPhone, LAN Web, USB, Built-in Mac).
public protocol AudioCaptureProvider: Sendable {
    var sourceKind: MicSourceKind { get }
    var displayName: String { get }

    func prepare() async throws
    func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer
    func currentInputLevelDBFS() async -> Double
    func stop() async
}

/// Thread-safe control bridge over the lock-free CRealtimeDSP kernel.
public protocol RealtimeDSPControlling: Sendable {
    func updateSampleRate(_ sampleRate: Double)
    @discardableResult
    func applyPreset(_ preset: FilterPreset, sampleRate: Double) -> Bool
    func setABMode(calibratedB: Bool)
    func setLoudnessAlign(enabled: Bool)
    func startInjection(samples: [Float], channels: Int, loop: Bool)
    func stopInjection()
    func readTelemetry() -> TapHealthSnapshot
    func resetStates()
}

/// Lifecycle controller for CoreAudio Process Tap + Private Aggregate Device.
public protocol ProcessTapControlling: Sendable {
    var isRunning: Bool { get async }
    var activeDeviceUID: String? { get async }

    func start(targetOutputDeviceUID: String) async throws
    func stop() async
    func healthSnapshot() async -> TapHealthSnapshot
}

/// Monitors CoreAudio input/output devices and default output route changes.
public protocol OutputDeviceMonitoring: Sendable {
    func listOutputDevices() async -> [AudioDeviceDescriptor]
    func listInputDevices() async -> [AudioDeviceDescriptor]
    func defaultOutputDevice() async -> AudioDeviceDescriptor?
    func deviceChangesStream() -> AsyncStream<AudioDeviceDescriptor?>
}

/// Local HTTPS server for QR-code mobile browser microphone capture.
public protocol LanMicSessionProviding: Sendable {
    func startSession() async throws -> LanMicSessionInfo
    func setPhase(_ phase: LanMicPhase) async
    func waitForClientConnection(timeoutSeconds: Double) async throws
    func receiveAudioBuffer(
        for phase: LanMicPhase,
        timeoutSeconds: Double
    ) async throws -> CapturedAudioBuffer
    func stopSession() async
}

/// OS-level authorization state for microphone or system audio capture.
public enum PermissionAuthorizationState: String, Codable, Sendable, Equatable, Hashable {
    case notDetermined
    case granted
    case denied
}

/// Live result from probing CoreAudio Process Tap system audio capture readiness.
public struct AudioCaptureProbeResult: Sendable, Equatable {
    public let state: PermissionAuthorizationState
    public let diagnosticMessage: String?

    public init(state: PermissionAuthorizationState, diagnosticMessage: String? = nil) {
        self.state = state
        self.diagnosticMessage = diagnosticMessage
    }
}

/// Abstracts live macOS permission queries and probes so AppViewModel is deterministic in tests.
public protocol SystemPermissionProbing: Sendable {
    func microphoneAuthorizationState() -> PermissionAuthorizationState
    func requestMicrophoneAccess() async -> PermissionAuthorizationState
    func probeAudioCaptureAccess(targetOutputDeviceUID: String?) async -> AudioCaptureProbeResult
}

/// Persistent storage for calibration profiles, per-device bindings, and full uninstall cleanup.
public protocol ProfileStoring: Sendable {
    func loadProfile() throws -> CalibrationProfile?
    func loadAllProfiles() throws -> [CalibrationProfile]
    func loadProfile(forDeviceUID deviceUID: String) throws -> CalibrationProfile?
    func saveProfile(_ profile: CalibrationProfile) throws
    func deleteProfile(forDeviceUID deviceUID: String) throws
    func clearAllData() throws

    func loadSkippedMacMicrophoneForPhone() -> Bool
    func saveSkippedMacMicrophoneForPhone(_ skipped: Bool)
    func loadLastVerifiedAudioCaptureAt() -> Date?
    func saveLastVerifiedAudioCaptureAt(_ date: Date?)
}

public extension ProfileStoring {
    func loadAllProfiles() throws -> [CalibrationProfile] {
        if let profile = try loadProfile() {
            return [profile]
        }
        return []
    }
    func loadProfile(forDeviceUID deviceUID: String) throws -> CalibrationProfile? {
        try loadAllProfiles().first { $0.deviceBinding.deviceUID == deviceUID }
    }
    func deleteProfile(forDeviceUID deviceUID: String) throws {}
    func loadSkippedMacMicrophoneForPhone() -> Bool { false }
    func saveSkippedMacMicrophoneForPhone(_ skipped: Bool) {}
    func loadLastVerifiedAudioCaptureAt() -> Date? { nil }
    func saveLastVerifiedAudioCaptureAt(_ date: Date?) {}
}

/// End-to-end closed-loop calibration coordinator (check -> 3-point A -> solve -> B verify & refine).
public protocol CalibrationOrchestrating: Sendable {
    var progressStream: AsyncStream<CalibrationProgressEvent> { get }

    func runEnvironmentCheck(mic: any AudioCaptureProvider) async throws -> EnvironmentCheckResult
    func capturePoint(
        _ position: MeasurementPosition,
        mic: any AudioCaptureProvider
    ) async throws -> MeasurementPoint
    func runClosedLoopCalibration(
        points: [MeasurementPoint],
        mic: any AudioCaptureProvider,
        targetDevice: OutputDeviceBinding,
        intensity: CalibrationIntensity
    ) async throws -> CalibrationProfile
    func cancel() async
}
