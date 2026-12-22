import AcousticDSP
import Foundation

/// Errors thrown during orchestrated measurement or closed-loop verification.
public enum CalibrationOrchestratorError: Error, LocalizedError, Sendable {
    case cancelled
    case missingCenterMeasurement
    case measurementQualityGateFailed(position: MeasurementPosition, snrDB: Double, coherence: Double)
    case physicalVerificationFailed(ClosedLoopVerificationReport)
    case presetApplicationFailed
    case outputEngineNotLive(isRunning: Bool, totalBuffers: UInt64)

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "校准流程已取消"
        case .missingCenterMeasurement:
            return "缺少正中听音位测音数据，无法执行闭环校准"
        case .measurementQualityGateFailed(let pos, let snr, let coh):
            return "\(pos.displayName) 测音信噪比或相干度不足（SNR \(String(format: "%.1f", snr)) dB, 相干度 \(String(format: "%.2f", coh))），请保持环境安静后重试"
        case .physicalVerificationFailed(let report):
            return report.failureReason ?? "B 态实测未检测到有效声学变化，请检查输出音箱与麦克风位置"
        case .presetApplicationFailed:
            return "无法将校准滤波器加载到实时音频引擎"
        case .outputEngineNotLive(let isRunning, let totalBuffers):
            return "实时音频输出引擎未就绪（运行状态: \(isRunning ? "运行中" : "已停止")，已处理缓冲: \(totalBuffers)），测试音无法发出，请检查输出设备连接或系统音频录制权限"
        }
    }
}

/// Output of one closed-loop B-state evaluation and optional damped residual refinement step.
public struct ClosedLoopEvaluationOutcome: Sendable, Equatable {
    public let report: ClosedLoopVerificationReport
    public let refinedPreset: FilterPreset?
    public let converged: Bool

    public init(report: ClosedLoopVerificationReport, refinedPreset: FilterPreset?, converged: Bool) {
        self.report = report
        self.refinedPreset = refinedPreset
        self.converged = converged
    }
}

/// Pure DSP analysis & solving boundary used by `CalibrationOrchestrator`.
public protocol CalibrationAcousticAnalyzing: Sendable {
    func generatePinkNoise(durationSeconds: Double, targetDBFS: Double, sampleRate: Double) -> [Float]
    func generateMeasurementSweep(sampleRate: Double) -> [Float]
    func measureNoiseFloorDBFS(_ buffer: CapturedAudioBuffer) -> Double
    func measurePeakDBFS(_ buffer: CapturedAudioBuffer) -> Double
    func analyzeSweepCapture(_ buffer: CapturedAudioBuffer, position: MeasurementPosition) -> MeasurementPoint
    func computePowerAverageCurve(from points: [MeasurementPoint]) -> FrequencyResponseCurve
    func computeTargetCurve(from averagedCurve: FrequencyResponseCurve) -> FrequencyResponseCurve
    func solveInitialPresets(averagedCurve: FrequencyResponseCurve, targetCurve: FrequencyResponseCurve) -> [CalibrationIntensity: FilterPreset]
    func evaluateAndRefineClosedLoop(
        H_A_center: FrequencyResponseCurve,
        H_A_avg: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        currentPreset: FilterPreset,
        round: Int,
        maxRounds: Int
    ) -> ClosedLoopEvaluationOutcome
}

/// Production acoustic analyzer backed by the full `AcousticDSP` pipeline:
/// `SweepGenerator` -> `Deconvolver` (with automatic heterogeneous sample-rate resampling) ->
/// `SignalQualityGate` -> `PEQSolver` -> `LoudnessMatcher` -> `ClosedLoopRefiner`.
public struct DefaultCalibrationAcousticAnalyzer: CalibrationAcousticAnalyzing, Sendable {
    /// Canonical acoustic analysis sample rate covering 20 Hz - 20 kHz cleanly.
    /// Playback may run at any hardware rate (44.1 / 48 / 96 / 192 kHz) and capture may run at
    /// any microphone native rate (e.g. 48 kHz); `Deconvolver.deconvolve` automatically resamples
    /// the recorded waveform to `analysisSampleRate` before dual-chirp alignment and Farina FFT deconvolution.
    public static let analysisSampleRate: Double = 48_000.0

    public static let defaultGridFrequencies: [Double] = Deconvolver.canonicalFrequencyGrid(
        count: 128,
        minHz: 20.0,
        maxHz: 20_000.0
    )

    private static let canonicalStimulus48k: CalibrationSweepSignals = SweepGenerator.generateCalibrationSweep(
        config: SweepConfiguration(sampleRate: analysisSampleRate)
    )

    public init() {}

    public func generatePinkNoise(durationSeconds: Double, targetDBFS: Double, sampleRate: Double) -> [Float] {
        let sr = (sampleRate > 0 && sampleRate.isFinite) ? sampleRate : Self.analysisSampleRate
        return SweepGenerator.generatePinkNoiseCheck(
            durationSeconds: durationSeconds,
            sampleRate: sr,
            targetRMSDBFS: targetDBFS
        )
    }

    public func generateMeasurementSweep(sampleRate: Double) -> [Float] {
        let sr = (sampleRate > 0 && sampleRate.isFinite) ? sampleRate : Self.analysisSampleRate
        if abs(sr - Self.analysisSampleRate) < 1e-3 {
            return Self.canonicalStimulus48k.fullSignal
        }
        return SweepGenerator.generateCalibrationSweep(
            config: SweepConfiguration(sampleRate: sr)
        ).fullSignal
    }

    public func measureNoiseFloorDBFS(_ buffer: CapturedAudioBuffer) -> Double {
        SignalQualityGate.rmsDBFS(buffer.samples)
    }

    public func measurePeakDBFS(_ buffer: CapturedAudioBuffer) -> Double {
        SignalQualityGate.peakDBFS(buffer.samples)
    }

    public func analyzeSweepCapture(_ buffer: CapturedAudioBuffer, position: MeasurementPosition) -> MeasurementPoint {
        let recordingSR = (buffer.sampleRate > 0 && buffer.sampleRate.isFinite)
            ? buffer.sampleRate
            : Self.analysisSampleRate

        let deconv = Deconvolver.deconvolve(
            recording: buffer.samples,
            recordingSampleRate: recordingSR,
            stimulus: Self.canonicalStimulus48k,
            enableClockDriftCorrection: true,
            applyBuiltInMicCompensation: buffer.sourceKind == .builtInMac && !buffer.compensationApplied
        )
        let quality = SignalQualityGate.evaluateSweepQuality(
            rawRecording: buffer.samples,
            deconvolution: deconv
        )

        // If the raw capture clipped, fail quality gate explicitly by zeroing coherence/SNR.
        let effectiveSNR = quality.clipped ? 0.0 : quality.snr20To300HzDB
        let effectivePSNR = quality.clipped ? 0.0 : quality.psnrDB
        let effectiveCoh = quality.clipped ? 0.0 : quality.coherence20To300Hz

        return MeasurementPoint(
            position: position,
            curve: deconv.curve,
            snrDB: effectiveSNR,
            psnrDB: effectivePSNR,
            coherence20To300Hz: effectiveCoh
        )
    }

    public func computePowerAverageCurve(from points: [MeasurementPoint]) -> FrequencyResponseCurve {
        guard !points.isEmpty else {
            return FrequencyResponseCurve(frequenciesHz: [], magnitudesDB: [])
        }
        if let avg = Deconvolver.spatialPowerAverage(points: points) {
            return avg.H_A_avg
        }

        let first = points[0]
        let freqs = first.curve.frequenciesHz
        let avgMags = freqs.enumerated().map { idx, freq -> Double in
            let powerSum = points.reduce(0.0) { acc, pt in
                let db = pt.curve.magnitudeDB(at: freq)
                    ?? pt.curve.magnitudesDB[min(idx, max(0, pt.curve.magnitudesDB.count - 1))]
                return acc + pow(10.0, db / 10.0)
            }
            return 10.0 * log10(max(1e-12, powerSum / Double(points.count)))
        }
        return FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: avgMags,
            sampleRate: first.curve.sampleRate
        )
    }

    public func computeTargetCurve(from averagedCurve: FrequencyResponseCurve) -> FrequencyResponseCurve {
        PEQSolver.buildTargetCurve(from: averagedCurve)
    }

    public func solveInitialPresets(
        averagedCurve: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve
    ) -> [CalibrationIntensity: FilterPreset] {
        _ = targetCurve
        let sr = (averagedCurve.sampleRate > 0 && averagedCurve.sampleRate.isFinite)
            ? averagedCurve.sampleRate
            : Self.analysisSampleRate
        return PEQSolver.solveAllPresets(response: averagedCurve, sampleRate: sr).presets
    }

    public func evaluateAndRefineClosedLoop(
        H_A_center: FrequencyResponseCurve,
        H_A_avg: FrequencyResponseCurve,
        H_B_center: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve,
        currentPreset: FilterPreset,
        round: Int,
        maxRounds: Int
    ) -> ClosedLoopEvaluationOutcome {
        let sr = (H_A_avg.sampleRate > 0 && H_A_avg.sampleRate.isFinite)
            ? H_A_avg.sampleRate
            : Self.analysisSampleRate
        let lfCutoffHz = PEQSolver.detectLowFrequencyCutoffHz(from: H_A_avg)
        let effectiveMinHz = min(PEQSolver.maxFilterHz - 5.0, max(PEQSolver.minFilterHz, lfCutoffHz))
        let evalGrid = Deconvolver.canonicalFrequencyGrid(count: 128, minHz: effectiveMinHz, maxHz: 300.0)

        let midbandOffsetDB = ClosedLoopRefiner.computeMidbandOffsetDB(
            H_A_center: H_A_center,
            H_B_center: H_B_center
        )
        let midbandInvalid = abs(midbandOffsetDB) > ClosedLoopRefiner.maxAllowedMidbandOffsetDB
        let H_B_est = midbandInvalid
            ? H_A_avg
            : ClosedLoopRefiner.projectToSpatialAverage(
                H_A_avg: H_A_avg,
                H_A_center: H_A_center,
                H_B_center: H_B_center,
                midbandOffsetDB: midbandOffsetDB,
                appliedSections: currentPreset.sections,
                sampleRate: sr
            )

        let deepest = evalGrid
            .map { f in (f, PEQSolver.combinedMagnitudeDB(of: currentPreset.sections, at: f, sampleRate: sr)) }
            .min { $0.1 < $1.1 } ?? (80.0, 0.0)
        let primaryFreq = deepest.0
        let predictedCutDB = deepest.1
        let deltaObsDB = midbandInvalid
            ? 0.0
            : (((H_B_center.magnitudeDB(at: primaryFreq) ?? 0.0)
                - (H_A_center.magnitudeDB(at: primaryFreq) ?? 0.0)) - midbandOffsetDB)

        let peakBefore = evalGrid
            .map { max(0.0, (H_A_avg.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)) }
            .max() ?? 0.0
        let peakAfter = evalGrid
            .map { max(0.0, (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)) }
            .max() ?? 0.0
        let stdBefore = Self.standardDeviation(evalGrid.map {
            (H_A_avg.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)
        })
        let stdAfter = Self.standardDeviation(evalGrid.map {
            (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)
        })
        let improvementPct = stdBefore > 1e-6
            ? max(0, min(100, Int(((stdBefore - stdAfter) / stdBefore * 100.0).rounded())))
            : 0

        let midHighFreqs = H_A_avg.frequenciesHz.filter { $0 >= 400.0 && $0 <= 4_000.0 }
        let midHighDeltaDB = midHighFreqs.map {
            abs((H_B_est.magnitudeDB(at: $0) ?? 0.0) - (H_A_avg.magnitudeDB(at: $0) ?? 0.0))
        }.max() ?? 0.0

        func makeReport(flatBypass: Bool, verified: Bool, failure: String?) -> ClosedLoopVerificationReport {
            ClosedLoopVerificationReport(
                H_A_center: H_A_center,
                H_A_avg: H_A_avg,
                H_B_center: H_B_center,
                H_B_est: H_B_est,
                targetCurve: targetCurve,
                primaryPeakFrequencyHz: primaryFreq,
                predictedPeakReductionDB: predictedCutDB,
                effectivePeakReductionDB: deltaObsDB,
                peakExcessBeforeDB: peakBefore,
                peakExcessAfterDB: peakAfter,
                stdDevBeforeDB: stdBefore,
                stdDevAfterDB: stdAfter,
                midHighDeltaDB: midHighDeltaDB,
                smoothnessImprovementPercent: improvementPct,
                flatRoomBypass: flatBypass,
                convergedRounds: round,
                verified: verified,
                failureReason: failure
            )
        }

        // Midband level consistency gate (400 Hz - 2 kHz): reject > 6.0 dB full-band drift
        if midbandInvalid {
            return ClosedLoopEvaluationOutcome(
                report: makeReport(
                    flatBypass: false,
                    verified: false,
                    failure: ClosedLoopRefiner.midbandOffsetFailureReason(offsetDB: midbandOffsetDB)
                ),
                refinedPreset: nil,
                converged: false
            )
        }

        // Flat-room boundary (frozen-spec-addendum.md §2)
        if abs(predictedCutDB) < A3Constants.flatRoomPeakThresholdDB || currentPreset.sections.isEmpty {
            let maxDelta = evalGrid
                .map { abs((H_B_center.magnitudeDB(at: $0) ?? 0.0) - (H_A_center.magnitudeDB(at: $0) ?? 0.0)) }
                .max() ?? 0.0
            let ok = maxDelta < A3Constants.flatRoomMaxDeltaDB
            let failure = ok ? nil : "平直房间校验偏差过大（\(String(format: "%.2f", maxDelta)) dB）"
            return ClosedLoopEvaluationOutcome(
                report: makeReport(flatBypass: true, verified: ok, failure: failure),
                refinedPreset: nil,
                converged: ok
            )
        }

        // Physical effectiveness gate: delta_obs <= -1.5 dB AND |delta_obs| / |delta_pred| >= 0.35
        let ratio = abs(predictedCutDB) > 1e-6 ? abs(deltaObsDB) / abs(predictedCutDB) : 0.0
        guard deltaObsDB <= ClosedLoopRefiner.minEffectiveCutDB && ratio >= ClosedLoopRefiner.minEffectiveRatio else {
            let reason = "物理链路未检测到足够削峰（主峰 \(Int(primaryFreq.rounded())) Hz 实测变化 \(String(format: "%.1f", deltaObsDB)) dB，预期 \(String(format: "%.1f", predictedCutDB)) dB）"
            return ClosedLoopEvaluationOutcome(
                report: makeReport(flatBypass: false, verified: false, failure: reason),
                refinedPreset: nil,
                converged: false
            )
        }

        let maxResidual = evalGrid
            .map { (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0) }
            .max() ?? 0.0
        let worstOverCut = currentPreset.sections
            .map { (H_B_est.magnitudeDB(at: $0.frequencyHz) ?? 0.0) - (targetCurve.magnitudeDB(at: $0.frequencyHz) ?? 0.0) }
            .min() ?? 0.0
        let isConverged = (maxResidual <= currentPreset.intensity.triggerThresholdDB + 0.5) && (worstOverCut >= -2.0)

        let refined: FilterPreset?
        if !isConverged && round < maxRounds {
            let nextSections = ClosedLoopRefiner.refineSectionsOnce(
                sections: currentPreset.sections,
                H_B_est: H_B_est,
                targetCurve: targetCurve,
                intensity: currentPreset.intensity,
                evalGrid: evalGrid,
                sampleRate: sr
            )
            let makeup = LoudnessMatcher.computeMakeupGainDB(sections: nextSections, sampleRate: sr)
            refined = FilterPreset(
                intensity: currentPreset.intensity,
                sections: nextSections,
                makeupGainDB: makeup
            )
        } else {
            refined = nil
        }

        return ClosedLoopEvaluationOutcome(
            report: makeReport(flatBypass: false, verified: true, failure: nil),
            refinedPreset: refined,
            converged: isConverged || refined == nil
        )
    }

    public static func combinedFilterResponseDB(sections: [BiquadSection], at frequencyHz: Double) -> Double {
        PEQSolver.combinedMagnitudeDB(of: sections, at: frequencyHz, sampleRate: analysisSampleRate)
    }

    private static func standardDeviation(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let mean = values.reduce(0.0, +) / Double(values.count)
        let variance = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(variance)
    }
}

/// Coordinates environment check, 3-point measurement, closed-loop B-state verification
/// (with `loudnessAlignOn = false`), and final profile persistence.
public actor CalibrationOrchestrator: CalibrationOrchestrating {
    public nonisolated let progressStream: AsyncStream<CalibrationProgressEvent>

    private let progressContinuation: AsyncStream<CalibrationProgressEvent>.Continuation
    private let dspController: any RealtimeDSPControlling
    private let tapController: (any ProcessTapControlling)?
    private let profileStore: (any ProfileStoring)?
    private let analyzer: any CalibrationAcousticAnalyzing
    private let fallbackSampleRate: Double
    private let sweepCaptureDurationSeconds: Double
    private let maxCaptureRetries: Int
    private let maxRefinementRounds: Int
    private var isCancelled: Bool = false

    public init(
        dspController: any RealtimeDSPControlling,
        tapController: (any ProcessTapControlling)? = nil,
        profileStore: (any ProfileStoring)? = nil,
        analyzer: any CalibrationAcousticAnalyzing = DefaultCalibrationAcousticAnalyzer(),
        sampleRate: Double = 48_000.0,
        sweepCaptureDurationSeconds: Double = 5.0,
        maxCaptureRetries: Int = 2,
        maxRefinementRounds: Int = 2
    ) {
        self.dspController = dspController
        self.tapController = tapController
        self.profileStore = profileStore
        self.analyzer = analyzer
        self.fallbackSampleRate = sampleRate > 0 ? sampleRate : 48_000.0
        self.sweepCaptureDurationSeconds = sweepCaptureDurationSeconds
        self.maxCaptureRetries = max(0, maxCaptureRetries)
        self.maxRefinementRounds = max(1, min(2, maxRefinementRounds))

        var captured: AsyncStream<CalibrationProgressEvent>.Continuation?
        self.progressStream = AsyncStream { captured = $0 }
        self.progressContinuation = captured!
    }

    deinit { progressContinuation.finish() }

    /// Resolves the live playback sample rate of the real DSP engine / output DAC
    /// (e.g. 192,000 Hz for FiiO KA3) so injected pink noise and sweeps never pitch-shift.
    private func effectiveOutputSampleRate(override: Double? = nil) -> Double {
        if let override, override > 0, override.isFinite {
            return override
        }
        let liveRate = dspController.readTelemetry().sampleRate
        if liveRate > 0, liveRate.isFinite {
            return liveRate
        }
        return fallbackSampleRate
    }

    private func verifyOutputEngineLive() throws {
        let telemetry = dspController.readTelemetry()
        let requiresLiveBuffers = (tapController != nil) || telemetry.isRunning
        guard !requiresLiveBuffers || (telemetry.isRunning && telemetry.totalBuffers > 0) else {
            throw CalibrationOrchestratorError.outputEngineNotLive(
                isRunning: telemetry.isRunning,
                totalBuffers: telemetry.totalBuffers
            )
        }
    }

    public func runEnvironmentCheck(mic: any AudioCaptureProvider) async throws -> EnvironmentCheckResult {
        isCancelled = false
        try checkCancelled()
        try await mic.prepare()

        emit(step: .environmentCheck, progress: 0.15, statusText: "正在检查环境底噪，请保持安静 1 秒…")
        dspController.stopInjection()
        dspController.setABMode(calibratedB: false)
        dspController.setLoudnessAlign(enabled: false)

        let noiseBuffer = try await mic.record(durationSeconds: A3Constants.levelCheckDurationSeconds, phase: .noiseCheck)
        try checkCancelled()
        let noiseFloorDB = analyzer.measureNoiseFloorDBFS(noiseBuffer)
        if noiseFloorDB < -90.0 {
            emit(step: .environmentCheck, progress: 0.5, statusText: "未检测到麦克风声音，请检查权限或连接", issue: .micSilent)
            return EnvironmentCheckResult(noiseFloorDBFS: noiseFloorDB, playbackPeakDBFS: -120.0, issue: .micSilent, passed: false)
        }
        if noiseFloorDB > -38.0 {
            emit(step: .environmentCheck, progress: 0.5, statusText: "环境偏吵，建议暂时关闭空调或风扇", issue: .tooNoisy)
            return EnvironmentCheckResult(noiseFloorDBFS: noiseFloorDB, playbackPeakDBFS: -120.0, issue: .tooNoisy, passed: false)
        }

        let playbackSR = effectiveOutputSampleRate()
        emit(step: .environmentCheck, progress: 0.6, statusText: "正在播放 1 秒试音粉红噪声检查音箱音量…")
        let pinkNoise = analyzer.generatePinkNoise(
            durationSeconds: A3Constants.levelCheckDurationSeconds,
            targetDBFS: A3Constants.levelCheckTargetDBFS,
            sampleRate: playbackSR
        )
        try verifyOutputEngineLive()
        let baselineTelemetry = dspController.readTelemetry()
        let baselineNonZeroBuffers = baselineTelemetry.nonZeroBuffers
        let baselineTotalBuffers = baselineTelemetry.totalBuffers
        dspController.startInjection(samples: pinkNoise, channels: 1, loop: true)
        defer { dspController.stopInjection() }

        let levelBuffer = try await mic.record(durationSeconds: A3Constants.levelCheckDurationSeconds, phase: .levelCheck)
        try checkCancelled()

        let peakDB = analyzer.measurePeakDBFS(levelBuffer)
        let playbackRMSDB = SignalQualityGate.rmsDBFS(levelBuffer.samples)
        let deltaDB = peakDB - noiseFloorDB
        let rmsRiseDB = playbackRMSDB - noiseFloorDB
        let outputTelemetry = dspController.readTelemetry()
        let buffersProgressed = outputTelemetry.totalBuffers >= baselineTotalBuffers
        let producedNonZeroOutput = (buffersProgressed && outputTelemetry.nonZeroBuffers > baselineNonZeroBuffers)
            || (outputTelemetry.outputPeak >= 1e-4)
        let outputSilentAtTap = (tapController != nil) && !producedNonZeroOutput
        let noAcousticRise = (peakDB < -33.0) && (deltaDB < 3.0)
        // SNR-aware low-volume check aligned to -18.0 dBFS gentle pink noise:
        // below -48 dBFS is always too weak; between -48 and -33 dBFS, allow quiet-room captures
        // when both sustained RMS rise (>= 10 dB) and peak rise (>= 16 dB) above ambient noise floor
        // confirm clear physical acoustic coupling and sufficient FFT processing gain for sweeps.
        let hasClearAcousticRise = (rmsRiseDB >= 10.0) && (deltaDB >= 16.0)
        let isVolumeTooLow = (peakDB < -48.0) || (peakDB < -33.0 && !hasClearAcousticRise)

        let (issue, status): (AudioEnvironmentIssue?, String)
        if peakDB >= -0.5 {
            issue = .volumeTooLoud
            status = "音箱音量偏大，请稍微调小后再测"
        } else if outputSilentAtTap || noAcousticRise {
            issue = .outputNotReady
            status = "音箱音频输出未就绪或未检测到发声，请检查音箱音量、静音状态与系统音频权限"
        } else if isVolumeTooLow {
            issue = .volumeTooLow
            status = "音箱声音偏小，请适当调大音量后再测"
        } else {
            issue = nil
            status = "环境与音量体检通过，可以开始测音"
        }

        emit(step: .environmentCheck, progress: 1.0, statusText: status, issue: issue)
        return EnvironmentCheckResult(noiseFloorDBFS: noiseFloorDB, playbackPeakDBFS: peakDB, issue: issue, passed: issue == nil)
    }

    public func capturePoint(_ position: MeasurementPosition, mic: any AudioCaptureProvider) async throws -> MeasurementPoint {
        try checkCancelled()
        try await mic.prepare()
        dspController.setABMode(calibratedB: false)
        dspController.setLoudnessAlign(enabled: false)

        let playbackSR = effectiveOutputSampleRate()
        let sweep = analyzer.generateMeasurementSweep(sampleRate: playbackSR)
        let lanPhase: LanMicPhase = position == .center ? .recordingCenter : (position == .left ? .recordingLeft : .recordingRight)
        var lastPoint: MeasurementPoint?

        for attempt in 0...maxCaptureRetries {
            try checkCancelled()
            let suffix = attempt == 0 ? "" : "（第 \(attempt) 次自动重试）"
            emit(
                step: .measuringPoint(position),
                progress: Double(attempt) / Double(maxCaptureRetries + 1),
                statusText: "正在采集\(position.displayName)\(suffix)…"
            )

            try verifyOutputEngineLive()
            dspController.startInjection(samples: sweep, channels: 1, loop: false)
            let captured: CapturedAudioBuffer
            do {
                captured = try await mic.record(durationSeconds: sweepCaptureDurationSeconds, phase: lanPhase)
            } catch {
                dspController.stopInjection()
                throw error
            }
            dspController.stopInjection()
            try checkCancelled()

            let point = analyzer.analyzeSweepCapture(captured, position: position)
            lastPoint = point
            if point.snrDB >= A3Constants.minSNR20To300HzDB
                && point.psnrDB >= A3Constants.minPSNRDB
                && point.coherence20To300Hz >= A3Constants.minCoherence20To300Hz {
                emit(step: .measuringPoint(position), progress: 1.0, statusText: "\(position.displayName)采集完成")
                return point
            }
            emit(
                step: .measuringPoint(position),
                progress: 0.5,
                statusText: "\(position.displayName)受环境干扰，准备自动重测…",
                issue: .sweepFailed
            )
        }

        let failed = lastPoint!
        throw CalibrationOrchestratorError.measurementQualityGateFailed(
            position: position,
            snrDB: failed.snrDB,
            coherence: failed.coherence20To300Hz
        )
    }

    public func runClosedLoopCalibration(
        points: [MeasurementPoint],
        mic: any AudioCaptureProvider,
        targetDevice: OutputDeviceBinding,
        intensity: CalibrationIntensity
    ) async throws -> CalibrationProfile {
        try checkCancelled()
        guard let centerPoint = points.first(where: { $0.position == .center }) else {
            throw CalibrationOrchestratorError.missingCenterMeasurement
        }

        try await mic.prepare()
        let liveRate = dspController.readTelemetry().sampleRate
        let activeSampleRate = effectiveOutputSampleRate(
            override: (liveRate > 0 && liveRate.isFinite)
                ? liveRate
                : (targetDevice.sampleRate > 0 ? targetDevice.sampleRate : nil)
        )
        dspController.updateSampleRate(activeSampleRate)

        let H_A_center = centerPoint.curve
        let H_A_avg = analyzer.computePowerAverageCurve(from: points)
        let targetCurve = analyzer.computeTargetCurve(from: H_A_avg)
        var presets = analyzer.solveInitialPresets(averagedCurve: H_A_avg, targetCurve: targetCurve)
        var workingPreset = presets[intensity] ?? FilterPreset(intensity: intensity, sections: [], makeupGainDB: 0.0)

        let initialVerifyPreset = LoudnessMatcher.verificationPreset(from: workingPreset)
        dspController.setLoudnessAlign(enabled: false)
        guard dspController.applyPreset(initialVerifyPreset, sampleRate: activeSampleRate) else {
            dspController.setABMode(calibratedB: false)
            throw CalibrationOrchestratorError.presetApplicationFailed
        }
        dspController.setABMode(calibratedB: true)
        // Allow 25 ms A/B and filter-bank crossfade to settle completely before sweep injection
        try await Task.sleep(nanoseconds: 50_000_000)

        let sweep = analyzer.generateMeasurementSweep(sampleRate: activeSampleRate)
        var finalReport: ClosedLoopVerificationReport?

        for round in 1...maxRefinementRounds {
            try checkCancelled()
            emit(
                step: .closedLoopVerifying(round: round),
                progress: Double(round - 1) / Double(maxRefinementRounds),
                statusText: round == 1 ? "正在开启校准效果自动复测验证…" : "正在进行第 \(round) 轮自动残差微调复测…"
            )

            var bestBPoint: MeasurementPoint?
            for attempt in 0...maxCaptureRetries {
                try checkCancelled()
                dspController.setLoudnessAlign(enabled: false)
                dspController.setABMode(calibratedB: true)
                dspController.startInjection(samples: sweep, channels: 1, loop: false)

                let capturedB: CapturedAudioBuffer
                do {
                    capturedB = try await mic.record(durationSeconds: sweepCaptureDurationSeconds, phase: .verifyingB)
                } catch {
                    dspController.stopInjection()
                    dspController.setABMode(calibratedB: false)
                    throw error
                }
                dspController.stopInjection()
                try checkCancelled()

                let candidate = analyzer.analyzeSweepCapture(capturedB, position: .center)
                bestBPoint = candidate
                if candidate.snrDB >= A3Constants.minSNR20To300HzDB
                    && candidate.psnrDB >= A3Constants.minPSNRDB
                    && candidate.coherence20To300Hz >= A3Constants.minCoherence20To300Hz {
                    break
                }
                if attempt < maxCaptureRetries {
                    emit(
                        step: .closedLoopVerifying(round: round),
                        progress: Double(round - 1) / Double(maxRefinementRounds),
                        statusText: "复测扫频受干扰，正在自动重试（第 \(attempt + 1) 次）…",
                        issue: .sweepFailed
                    )
                }
            }

            let bPoint = bestBPoint!
            let outcome = analyzer.evaluateAndRefineClosedLoop(
                H_A_center: H_A_center,
                H_A_avg: H_A_avg,
                H_B_center: bPoint.curve,
                targetCurve: targetCurve,
                currentPreset: workingPreset,
                round: round,
                maxRounds: maxRefinementRounds
            )
            finalReport = outcome.report

            guard outcome.report.verified else {
                dspController.setABMode(calibratedB: false)
                dspController.setLoudnessAlign(enabled: false)
                emit(
                    step: .closedLoopVerifying(round: round),
                    progress: 1.0,
                    statusText: outcome.report.failureReason ?? "闭环复测未通过，已自动恢复原声",
                    issue: .loopbackMismatch
                )
                throw CalibrationOrchestratorError.physicalVerificationFailed(outcome.report)
            }
            if outcome.converged { break }
            if let refined = outcome.refinedPreset {
                workingPreset = refined
                let verifyRefined = LoudnessMatcher.verificationPreset(from: workingPreset)
                guard dspController.applyPreset(verifyRefined, sampleRate: activeSampleRate) else {
                    dspController.setABMode(calibratedB: false)
                    throw CalibrationOrchestratorError.presetApplicationFailed
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            } else { break }
        }

        guard let verifiedReport = finalReport, verifiedReport.verified else {
            dspController.setABMode(calibratedB: false)
            throw CalibrationOrchestratorError.cancelled
        }

        let finalAuditionPreset = LoudnessMatcher.auditionPreset(from: workingPreset, sampleRate: activeSampleRate)
        presets[intensity] = finalAuditionPreset
        _ = dspController.applyPreset(finalAuditionPreset, sampleRate: activeSampleRate)
        dspController.setLoudnessAlign(enabled: true)
        dspController.setABMode(calibratedB: true)

        let profile = CalibrationProfile(
            deviceBinding: targetDevice,
            selectedIntensity: intensity,
            verifiedIntensity: intensity,
            presets: presets,
            micSource: mic.sourceKind,
            measurements: points,
            verificationReport: verifiedReport,
            loudnessAlignEnabled: true
        )
        try profileStore?.saveProfile(profile)
        emit(step: .completed, progress: 1.0, statusText: "闭环校准验证完成，已开启 A/B 实时对比试听")
        return profile
    }

    public func cancel() async {
        isCancelled = true
        dspController.stopInjection()
        dspController.setABMode(calibratedB: false)
        dspController.setLoudnessAlign(enabled: false)
    }

    private func checkCancelled() throws {
        if isCancelled || Task.isCancelled {
            dspController.stopInjection()
            dspController.setABMode(calibratedB: false)
            throw CalibrationOrchestratorError.cancelled
        }
    }

    private func emit(step: WizardStep, progress: Double, statusText: String, issue: AudioEnvironmentIssue? = nil) {
        progressContinuation.yield(
            CalibrationProgressEvent(
                step: step,
                progress: min(1.0, max(0.0, progress)),
                statusText: statusText,
                issue: issue
            )
        )
    }
}
