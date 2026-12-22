import Foundation

/// Global frozen constants shared across all modules.
public enum A3Constants {
    public static let bundleIdentifier = "com.a3acoustic.calibrator"
    public static let appDisplayName = "A3 声学校准"
    public static let appBundleName = "A3AcousticCalibrator.app"
    public static let appSupportFolderName = "A3AcousticCalibrator"
    public static let maxFilterStages = 8
    public static let crossfadeDurationSeconds: Double = 0.030
    public static let threePointShiftDistanceCM: Double = 30.0
    public static let levelCheckDurationSeconds: Double = 1.0
    public static let levelCheckTargetDBFS: Double = -18.0
    public static let minCoherence20To300Hz: Double = 0.85
    public static let minSNR20To300HzDB: Double = 15.0
    public static let minPSNRDB: Double = 20.0
    public static let flatRoomPeakThresholdDB: Double = 2.0
    public static let flatRoomMaxDeltaDB: Double = 1.5
    public static let tccSilenceThresholdSeconds: Double = 1.5
}

/// Three user-facing calibration intensity tiers (cut-only 20–300 Hz).
public enum CalibrationIntensity: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case gentle
    case standard
    case strong

    public var displayName: String {
        switch self {
        case .gentle: return "柔和"
        case .standard: return "标准"
        case .strong: return "强力去轰头"
        }
    }

    public var shortName: String {
        switch self {
        case .gentle: return "柔和"
        case .standard: return "标准"
        case .strong: return "强力"
        }
    }

    public var descriptionText: String {
        switch self {
        case .gentle:
            return "保留更多低频量感，轻度收敛桌面嗡嗡声"
        case .standard:
            return "平衡压平嗡嗡声，低音紧致不发散"
        case .strong:
            return "针对靠墙或强共振桌面深度压平轰头低音"
        }
    }

    public var maxStages: Int {
        switch self {
        case .gentle: return 5
        case .standard: return 6
        case .strong: return 7
        }
    }

    /// Maximum attenuation per narrowband peaking cut filter (negative dB).
    public var maxCutDB: Double {
        switch self {
        case .gentle: return -6.0
        case .standard: return -11.0
        case .strong: return -14.0
        }
    }

    /// Maximum attenuation for the automatic boundary low-shelf filter (negative dB).
    public var maxLowShelfCutDB: Double {
        switch self {
        case .gentle: return -6.0
        case .standard: return -12.0
        case .strong: return -15.0
        }
    }

    /// Hard cap on combined cascaded attenuation across 25–300 Hz (negative dB).
    public var maxCombinedCutDB: Double {
        switch self {
        case .gentle: return -12.0
        case .standard: return -22.0
        case .strong: return -26.0
        }
    }

    public var maxQ: Double {
        switch self {
        case .gentle: return 5.0
        case .standard: return 7.0
        case .strong: return 8.0
        }
    }

    public var triggerThresholdDB: Double {
        switch self {
        case .gentle: return 2.5
        case .standard: return 1.5
        case .strong: return 1.0
        }
    }
}

/// Supported minimum-phase biquad filter topologies.
public enum BiquadFilterType: String, Codable, Sendable, Equatable, Hashable {
    case peaking
    case lowShelf
}

/// Single minimum-phase biquad section (cut-only: gainDB <= 0).
public struct BiquadSection: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: UUID
    public let type: BiquadFilterType
    public let frequencyHz: Double
    public let gainDB: Double
    public let q: Double

    public init(
        id: UUID = UUID(),
        type: BiquadFilterType = .peaking,
        frequencyHz: Double,
        gainDB: Double,
        q: Double
    ) {
        self.id = id
        self.type = type
        self.frequencyHz = frequencyHz
        self.gainDB = gainDB
        self.q = q
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case type
        case frequencyHz
        case gainDB
        case q
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.type = try container.decodeIfPresent(BiquadFilterType.self, forKey: .type) ?? .peaking
        self.frequencyHz = try container.decode(Double.self, forKey: .frequencyHz)
        self.gainDB = try container.decode(Double.self, forKey: .gainDB)
        self.q = try container.decode(Double.self, forKey: .q)
    }
}

/// Complete filter bank preset for a given intensity tier.
public struct FilterPreset: Codable, Sendable, Equatable, Hashable {
    public let intensity: CalibrationIntensity
    public let sections: [BiquadSection]
    public let makeupGainDB: Double

    public init(
        intensity: CalibrationIntensity,
        sections: [BiquadSection],
        makeupGainDB: Double
    ) {
        self.intensity = intensity
        self.sections = sections
        self.makeupGainDB = makeupGainDB
    }

    public var makeupGainLinear: Double {
        pow(10.0, makeupGainDB / 20.0)
    }
}

/// Frequency response curve represented on a monotonic frequency grid.
public struct FrequencyResponseCurve: Codable, Sendable, Equatable {
    public let frequenciesHz: [Double]
    public let magnitudesDB: [Double]
    public let sampleRate: Double

    public init(
        frequenciesHz: [Double],
        magnitudesDB: [Double],
        sampleRate: Double = 48_000.0
    ) {
        self.frequenciesHz = frequenciesHz
        self.magnitudesDB = magnitudesDB
        self.sampleRate = sampleRate
    }

    /// Log-frequency linear interpolation of magnitude in dB.
    public func magnitudeDB(at frequencyHz: Double) -> Double? {
        guard frequenciesHz.count == magnitudesDB.count, !frequenciesHz.isEmpty else {
            return nil
        }
        if frequencyHz <= frequenciesHz[0] {
            return magnitudesDB[0]
        }
        if frequencyHz >= frequenciesHz[frequenciesHz.count - 1] {
            return magnitudesDB[magnitudesDB.count - 1]
        }
        for i in 0..<(frequenciesHz.count - 1) {
            let f0 = frequenciesHz[i]
            let f1 = frequenciesHz[i + 1]
            if frequencyHz >= f0 && frequencyHz <= f1 {
                guard f0 > 0, f1 > f0 else { return magnitudesDB[i] }
                let t = (log(frequencyHz) - log(f0)) / (log(f1) - log(f0))
                return magnitudesDB[i] + t * (magnitudesDB[i + 1] - magnitudesDB[i])
            }
        }
        return magnitudesDB.last
    }
}

/// Three spatial listening positions separated by 30 cm.
public enum MeasurementPosition: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case center
    case left
    case right

    public var displayName: String {
        switch self {
        case .center: return "正中位置"
        case .left: return "稍微偏左"
        case .right: return "稍微偏右"
        }
    }

    public var guidanceText: String {
        switch self {
        case .center: return "请把手机拿在平时坐着听歌的正中位置，保持不动"
        case .left: return "向左挪动约 30 厘米，保持不动"
        case .right: return "向右挪动约 30 厘米，最后一次测音"
        }
    }
}

/// Single spatial acoustic measurement point with quality metrics.
public struct MeasurementPoint: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let position: MeasurementPosition
    public let curve: FrequencyResponseCurve
    public let snrDB: Double
    public let psnrDB: Double
    public let coherence20To300Hz: Double
    public let clockDriftRatio: Double
    public let capturedAt: Date

    public init(
        id: UUID = UUID(),
        position: MeasurementPosition,
        curve: FrequencyResponseCurve,
        snrDB: Double,
        psnrDB: Double,
        coherence20To300Hz: Double,
        clockDriftRatio: Double = 1.0,
        capturedAt: Date = Date()
    ) {
        self.id = id
        self.position = position
        self.curve = curve
        self.snrDB = snrDB
        self.psnrDB = psnrDB
        self.coherence20To300Hz = coherence20To300Hz
        self.clockDriftRatio = clockDriftRatio
        self.capturedAt = capturedAt
    }
}

/// Closed-loop A/B physical verification & residual refinement report.
/// Follows frozen-spec-addendum.md section 2 exactly:
/// - delta_obs(f*) = H_B_center(f*) - H_A_center(f*)
/// - H_B_est(f) = H_A_avg(f) + (H_B_center(f) - H_A_center(f))
public struct ClosedLoopVerificationReport: Codable, Sendable, Equatable {
    public let H_A_center: FrequencyResponseCurve
    public let H_A_avg: FrequencyResponseCurve
    public let H_B_center: FrequencyResponseCurve
    public let H_B_est: FrequencyResponseCurve
    public let targetCurve: FrequencyResponseCurve
    public let primaryPeakFrequencyHz: Double
    public let predictedPeakReductionDB: Double
    public let effectivePeakReductionDB: Double
    public let peakExcessBeforeDB: Double
    public let peakExcessAfterDB: Double
    public let stdDevBeforeDB: Double
    public let stdDevAfterDB: Double
    public let midHighDeltaDB: Double
    public let smoothnessImprovementPercent: Int
    public let flatRoomBypass: Bool
    public let convergedRounds: Int
    public let verified: Bool
    public let failureReason: String?

    public init(
        H_A_center: FrequencyResponseCurve,
        H_A_avg: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve,
        H_B_est: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        primaryPeakFrequencyHz: Double,
        predictedPeakReductionDB: Double,
        effectivePeakReductionDB: Double,
        peakExcessBeforeDB: Double,
        peakExcessAfterDB: Double,
        stdDevBeforeDB: Double,
        stdDevAfterDB: Double,
        midHighDeltaDB: Double,
        smoothnessImprovementPercent: Int,
        flatRoomBypass: Bool = false,
        convergedRounds: Int,
        verified: Bool,
        failureReason: String? = nil
    ) {
        self.H_A_center = H_A_center
        self.H_A_avg = H_A_avg
        self.H_B_center = H_B_center
        self.H_B_est = H_B_est
        self.targetCurve = targetCurve
        self.primaryPeakFrequencyHz = primaryPeakFrequencyHz
        self.predictedPeakReductionDB = predictedPeakReductionDB
        self.effectivePeakReductionDB = effectivePeakReductionDB
        self.peakExcessBeforeDB = peakExcessBeforeDB
        self.peakExcessAfterDB = peakExcessAfterDB
        self.stdDevBeforeDB = stdDevBeforeDB
        self.stdDevAfterDB = stdDevAfterDB
        self.midHighDeltaDB = midHighDeltaDB
        self.smoothnessImprovementPercent = smoothnessImprovementPercent
        self.flatRoomBypass = flatRoomBypass
        self.convergedRounds = convergedRounds
        self.verified = verified
        self.failureReason = failureReason
    }
}

/// Supported microphone capture source kinds ordered by user recommendation priority.
public enum MicSourceKind: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case continuityCamera
    case lanPhoneWeb
    case usbMeasurement
    case builtInMac

    public var displayName: String {
        switch self {
        case .continuityCamera: return "iPhone 连续互通麦克风"
        case .lanPhoneWeb: return "手机扫码网页麦克风"
        case .usbMeasurement: return "外接 USB 麦克风"
        case .builtInMac: return "Mac 内置麦克风"
        }
    }

    public var priorityRank: Int {
        switch self {
        case .continuityCamera: return 1
        case .usbMeasurement: return 1
        case .lanPhoneWeb: return 2
        case .builtInMac: return 3
        }
    }

    public var requiresBuiltInCompensation: Bool {
        self == .builtInMac
    }
}

/// Output speaker binding persisted with a calibration profile.
public struct OutputDeviceBinding: Codable, Sendable, Equatable, Hashable {
    public let deviceUID: String
    public let deviceName: String
    public let sampleRate: Double
    public let autoEnableOnConnect: Bool
    public let boundAt: Date

    public init(
        deviceUID: String,
        deviceName: String,
        sampleRate: Double,
        autoEnableOnConnect: Bool = true,
        boundAt: Date = Date()
    ) {
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.sampleRate = sampleRate
        self.autoEnableOnConnect = autoEnableOnConnect
        self.boundAt = boundAt
    }
}

/// Persisted calibration profile bound to an output speaker UID.
public struct CalibrationProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let schemaVersion: Int
    public var deviceBinding: OutputDeviceBinding
    public var selectedIntensity: CalibrationIntensity
    public var verifiedIntensity: CalibrationIntensity
    public var presets: [CalibrationIntensity: FilterPreset]
    public var micSource: MicSourceKind
    public var measurements: [MeasurementPoint]
    public var verificationReport: ClosedLoopVerificationReport
    public var loudnessAlignEnabled: Bool
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        schemaVersion: Int = 1,
        deviceBinding: OutputDeviceBinding,
        selectedIntensity: CalibrationIntensity = .standard,
        verifiedIntensity: CalibrationIntensity = .standard,
        presets: [CalibrationIntensity: FilterPreset],
        micSource: MicSourceKind,
        measurements: [MeasurementPoint],
        verificationReport: ClosedLoopVerificationReport,
        loudnessAlignEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.deviceBinding = deviceBinding
        self.selectedIntensity = selectedIntensity
        self.verifiedIntensity = verifiedIntensity
        self.presets = presets
        self.micSource = micSource
        self.measurements = measurements
        self.verificationReport = verificationReport
        self.loudnessAlignEnabled = loudnessAlignEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case schemaVersion
        case deviceBinding
        case selectedIntensity
        case verifiedIntensity
        case presets
        case micSource
        case measurements
        case verificationReport
        case loudnessAlignEnabled
        case createdAt
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.deviceBinding = try container.decode(OutputDeviceBinding.self, forKey: .deviceBinding)
        self.selectedIntensity = try container.decode(CalibrationIntensity.self, forKey: .selectedIntensity)
        self.verifiedIntensity = try container.decodeIfPresent(CalibrationIntensity.self, forKey: .verifiedIntensity) ?? .standard
        self.presets = try container.decode([CalibrationIntensity: FilterPreset].self, forKey: .presets)
        self.micSource = try container.decode(MicSourceKind.self, forKey: .micSource)
        self.measurements = try container.decode([MeasurementPoint].self, forKey: .measurements)
        self.verificationReport = try container.decode(ClosedLoopVerificationReport.self, forKey: .verificationReport)
        self.loudnessAlignEnabled = try container.decode(Bool.self, forKey: .loudnessAlignEnabled)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public var activePreset: FilterPreset? {
        presets[selectedIntensity]
    }

    /// Computes display curve and acoustic summary metrics for the currently selected intensity tier.
    public func displayMetrics(
        for intensity: CalibrationIntensity? = nil,
        sampleRate: Double? = nil
    ) -> TierCurveDisplayMetrics {
        let tier = intensity ?? selectedIntensity
        return TierCurveDisplayMetrics.evaluate(
            report: verificationReport,
            activePreset: presets[tier],
            verifiedIntensity: verifiedIntensity,
            sampleRate: sampleRate ?? deviceBinding.sampleRate
        )
    }
}

/// Recoverable acoustic/environment issues surfaced during the wizard.
public enum AudioEnvironmentIssue: String, Codable, Sendable, Equatable, Hashable {
    case tooNoisy
    case micSilent
    case outputNotReady
    case volumeTooLow
    case volumeTooLoud
    case phoneDisconnected
    case sweepFailed
    case loopbackMismatch
}

/// Sub-steps of the guided calibration wizard (S3).
public enum WizardStep: Codable, Sendable, Equatable, Hashable {
    case selectMic
    case environmentCheck
    case measuringPoint(MeasurementPosition)
    case closedLoopVerifying(round: Int)
    case completed
}

/// Top-level application state machine driving both main window and menu bar popover.
public enum AppCalibrationState: Codable, Sendable, Equatable, Hashable {
    case onboardingPermissions
    case silentTapRecovery
    case emptyUncalibrated
    case deviceDisconnected(boundDeviceName: String)
    case wizard(step: WizardStep, issue: AudioEnvironmentIssue?)
    case activeABPreview(isCalibratedB: Bool, intensity: CalibrationIntensity)
    case bypassedOriginal
}
