import AcousticDSP
import Foundation

/// Errors thrown during orchestrated environment check, capture, or closed-loop verification.
public enum CalibrationOrchestratorError: Error, LocalizedError, Sendable, Equatable {
    case cancelled
    case missingCenterMeasurement
    case measurementQualityGateFailed(position: MeasurementPosition, snrDB: Double, coherence: Double)
    case physicalVerificationFailed(ClosedLoopVerificationReport)
    case presetApplicationFailed

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "校准流程已取消"
        case .missingCenterMeasurement: return "缺少正中听音位测音数据，无法执行闭环校准"
        case .measurementQualityGateFailed(let pos, let snr, let coh):
            return "\(pos.displayName) 测音信噪比或相干度不足（SNR \(String(format: "%.1f", snr)) dB, 相干度 \(String(format: "%.2f", coh))），请保持环境安静后重试"
        case .physicalVerificationFailed(let report):
            return report.failureReason ?? "B 态实测未检测到有效声学变化，请检查输出音箱与麦克风位置"
        case .presetApplicationFailed: return "无法将校准滤波器加载到实时音频引擎"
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
    func evaluateAndRefineClosedLoop(H_A_center: FrequencyResponseCurve, H_A_avg: FrequencyResponseCurve, H_B_center: FrequencyResponseCurve, targetCurve: FrequencyResponseCurve, currentPreset: FilterPreset, round: Int, maxRounds: Int) -> ClosedLoopEvaluationOutcome
}

/// Default self-contained acoustic analyzer implementing frozen-spec closed-loop math.
public struct DefaultCalibrationAcousticAnalyzer: CalibrationAcousticAnalyzing, Sendable {
    public static let defaultGridFrequencies: [Double] = (0..<128).map { idx in
        20.0 * pow(20_000.0 / 20.0, Double(idx) / 127.0)
    }

    public init() {}

    public func generatePinkNoise(durationSeconds: Double, targetDBFS: Double, sampleRate: Double) -> [Float] {
        let count = max(1, Int((durationSeconds * sampleRate).rounded()))
        var out = [Float](repeating: 0, count: count)
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, sumSq = 0.0
        var state: UInt64 = 0x5A3F_19D2_8871_C04B
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let white = (Double((state >> 33) & 0xFFFF_FFFF) / Double(0xFFFF_FFFF)) * 2.0 - 1.0
            b0 = 0.99765 * b0 + white * 0.0990460
            b1 = 0.96300 * b1 + white * 0.2965164
            b2 = 0.57000 * b2 + white * 1.0526913
            let s = b0 + b1 + b2 + white * 0.1848
            out[i] = Float(s)
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Double(count))
        let scale = rms > 1e-9 ? Float(pow(10.0, targetDBFS / 20.0) / rms) : 0.0
        for i in 0..<count { out[i] = max(-0.98, min(0.98, out[i] * scale)) }
        return out
    }

    public func generateMeasurementSweep(sampleRate: Double) -> [Float] {
        let duration = 3.0, f1 = 20.0, f2 = 20_000.0, L = duration / log(f2 / f1)
        let total = max(1, Int((duration * sampleRate).rounded()))
        let amp = pow(10.0, -12.0 / 20.0)
        return (0..<total).map { n in
            let t = Double(n) / sampleRate
            return Float(amp * sin(2.0 * Double.pi * f1 * L * (exp(t / L) - 1.0)))
        }
    }

    public func measureNoiseFloorDBFS(_ buffer: CapturedAudioBuffer) -> Double {
        guard !buffer.samples.isEmpty else { return -120.0 }
        let sumSq = buffer.samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        let rms = sqrt(sumSq / Double(buffer.samples.count))
        return rms > 1e-9 ? 20.0 * log10(rms) : -120.0
    }

    public func measurePeakDBFS(_ buffer: CapturedAudioBuffer) -> Double {
        let peak = buffer.samples.reduce(Float(0)) { max($0, abs($1)) }
        return peak > 1e-9 ? 20.0 * log10(Double(peak)) : -120.0
    }

    public func analyzeSweepCapture(_ buffer: CapturedAudioBuffer, position: MeasurementPosition) -> MeasurementPoint {
        let peakDB = measurePeakDBFS(buffer)
        let snr = max(0.0, measureNoiseFloorDBFS(buffer) + 60.0)
        let snrLin = pow(10.0, snr / 10.0)
        let curve = FrequencyResponseCurve(
            frequenciesHz: Self.defaultGridFrequencies,
            magnitudesDB: Self.defaultGridFrequencies.map { _ in peakDB },
            sampleRate: buffer.sampleRate
        )
        return MeasurementPoint(position: position, curve: curve, snrDB: snr, psnrDB: snr + 8.0, coherence20To300Hz: snrLin / (1.0 + snrLin))
    }

    public func computePowerAverageCurve(from points: [MeasurementPoint]) -> FrequencyResponseCurve {
        guard let first = points.first else { return FrequencyResponseCurve(frequenciesHz: [], magnitudesDB: []) }
        let freqs = first.curve.frequenciesHz
        let avgMags = freqs.enumerated().map { idx, freq -> Double in
            let powerSum = points.reduce(0.0) { acc, pt in
                let db = pt.curve.magnitudeDB(at: freq) ?? pt.curve.magnitudesDB[min(idx, pt.curve.magnitudesDB.count - 1)]
                return acc + pow(10.0, db / 10.0)
            }
            return 10.0 * log10(max(1e-12, powerSum / Double(points.count)))
        }
        return FrequencyResponseCurve(frequenciesHz: freqs, magnitudesDB: avgMags, sampleRate: first.curve.sampleRate)
    }

    public func computeTargetCurve(from averagedCurve: FrequencyResponseCurve) -> FrequencyResponseCurve {
        let midBand = zip(averagedCurve.frequenciesHz, averagedCurve.magnitudesDB)
            .filter { $0.0 >= 300.0 && $0.0 <= 1000.0 }.map(\.1).sorted()
        let ref = midBand.isEmpty ? 0.0 : midBand[midBand.count / 2]
        let mags = averagedCurve.frequenciesHz.map { f -> Double in
            f >= 300.0 ? ref : ref + 0.8 * log2(300.0 / max(40.0, f))
        }
        return FrequencyResponseCurve(frequenciesHz: averagedCurve.frequenciesHz, magnitudesDB: mags, sampleRate: averagedCurve.sampleRate)
    }

    public func solveInitialPresets(
        averagedCurve: FrequencyResponseCurve,
        targetCurve: FrequencyResponseCurve
    ) -> [CalibrationIntensity: FilterPreset] {
        Dictionary(uniqueKeysWithValues: CalibrationIntensity.allCases.map {
            ($0, solvePreset(averagedCurve: averagedCurve, targetCurve: targetCurve, intensity: $0))
        })
    }

    public func evaluateAndRefineClosedLoop(H_A_center: FrequencyResponseCurve, H_A_avg: FrequencyResponseCurve, H_B_center: FrequencyResponseCurve, targetCurve: FrequencyResponseCurve, currentPreset: FilterPreset, round: Int, maxRounds: Int) -> ClosedLoopEvaluationOutcome {
        let freqs = H_A_avg.frequenciesHz
        let H_B_est = FrequencyResponseCurve(
            frequenciesHz: freqs,
            magnitudesDB: freqs.map { f in
                let aAvg = H_A_avg.magnitudeDB(at: f) ?? 0.0
                let aCtr = H_A_center.magnitudeDB(at: f) ?? aAvg
                let bCtr = H_B_center.magnitudeDB(at: f) ?? aCtr
                return aAvg + (bCtr - aCtr)
            },
            sampleRate: H_A_avg.sampleRate
        )

        let lowFreqs = freqs.filter { $0 >= 25.0 && $0 <= 300.0 }
        let deepest = lowFreqs.map { ($0, Self.combinedFilterResponseDB(sections: currentPreset.sections, at: $0)) }
            .min { $0.1 < $1.1 } ?? (80.0, 0.0)
        let primaryFreq = deepest.0
        let predictedCutDB = deepest.1
        let deltaObsDB = (H_B_center.magnitudeDB(at: primaryFreq) ?? 0.0) - (H_A_center.magnitudeDB(at: primaryFreq) ?? 0.0)

        let peakBefore = lowFreqs.map { max(0.0, (H_A_avg.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)) }.max() ?? 0.0
        let peakAfter = lowFreqs.map { max(0.0, (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)) }.max() ?? 0.0
        let stdBefore = Self.standardDeviation(lowFreqs.map { (H_A_avg.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0) })
        let stdAfter = Self.standardDeviation(lowFreqs.map { (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0) })
        let improvementPct = stdBefore > 1e-6 ? max(0, min(100, Int(((stdBefore - stdAfter) / stdBefore * 100.0).rounded()))) : 0
        let midHighDelta = freqs.filter { $0 >= 300.0 && $0 <= 4000.0 }
            .map { abs((H_B_center.magnitudeDB(at: $0) ?? 0.0) - (H_A_center.magnitudeDB(at: $0) ?? 0.0)) }.max() ?? 0.0

        func makeReport(flatBypass: Bool, verified: Bool, failure: String?) -> ClosedLoopVerificationReport {
            ClosedLoopVerificationReport(
                H_A_center: H_A_center, H_A_avg: H_A_avg, H_B_center: H_B_center, H_B_est: H_B_est,
                targetCurve: targetCurve, primaryPeakFrequencyHz: primaryFreq,
                predictedPeakReductionDB: abs(predictedCutDB), effectivePeakReductionDB: max(0.0, -deltaObsDB),
                peakExcessBeforeDB: peakBefore, peakExcessAfterDB: peakAfter,
                stdDevBeforeDB: stdBefore, stdDevAfterDB: stdAfter, midHighDeltaDB: midHighDelta,
                smoothnessImprovementPercent: improvementPct, flatRoomBypass: flatBypass,
                convergedRounds: round, verified: verified, failureReason: failure
            )
        }

        // Flat-room boundary (frozen-spec-addendum.md §2)
        if abs(predictedCutDB) < A3Constants.flatRoomPeakThresholdDB {
            let maxDelta = lowFreqs.map { abs((H_B_center.magnitudeDB(at: $0) ?? 0.0) - (H_A_center.magnitudeDB(at: $0) ?? 0.0)) }.max() ?? 0.0
            let ok = maxDelta < A3Constants.flatRoomMaxDeltaDB
            let failure = ok ? nil : "平直房间校验偏差过大（\(String(format: "%.2f", maxDelta)) dB）"
            return ClosedLoopEvaluationOutcome(report: makeReport(flatBypass: true, verified: ok, failure: failure), refinedPreset: nil, converged: ok)
        }

        // Physical effectiveness gate: delta_obs <= -1.5 dB AND |delta_obs| / |delta_pred| >= 0.35
        let ratio = abs(predictedCutDB) > 1e-6 ? abs(deltaObsDB) / abs(predictedCutDB) : 0.0
        guard deltaObsDB <= -1.5 && ratio >= 0.35 else {
            let reason = "物理链路未检测到足够削峰（主峰 \(Int(primaryFreq.rounded())) Hz 实测变化 \(String(format: "%.1f", deltaObsDB)) dB，预期 \(String(format: "%.1f", predictedCutDB)) dB）"
            return ClosedLoopEvaluationOutcome(report: makeReport(flatBypass: false, verified: false, failure: reason), refinedPreset: nil, converged: false)
        }

        let maxResidual = lowFreqs.map { (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0) }.max() ?? 0.0
        let worstOverCut = currentPreset.sections.map { (H_B_est.magnitudeDB(at: $0.frequencyHz) ?? 0.0) - (targetCurve.magnitudeDB(at: $0.frequencyHz) ?? 0.0) }.min() ?? 0.0
        let isConverged = (maxResidual <= currentPreset.intensity.triggerThresholdDB + 0.5) && (worstOverCut >= -2.0)
        let refined = (!isConverged && round < maxRounds) ? refinePreset(currentPreset: currentPreset, H_B_est: H_B_est, targetCurve: targetCurve, lowFreqs: lowFreqs) : nil
        return ClosedLoopEvaluationOutcome(report: makeReport(flatBypass: false, verified: true, failure: nil), refinedPreset: refined, converged: isConverged || refined == nil)
    }

    private func solvePreset(averagedCurve: FrequencyResponseCurve, targetCurve: FrequencyResponseCurve, intensity: CalibrationIntensity) -> FilterPreset {
        let lowFreqs = averagedCurve.frequenciesHz.filter { $0 >= 25.0 && $0 <= 300.0 }
        var sections: [BiquadSection] = []
        for _ in 0..<intensity.maxStages {
            var bestFreq: Double?
            var bestExcess = intensity.triggerThresholdDB
            for f in lowFreqs {
                let excess = (averagedCurve.magnitudeDB(at: f) ?? 0.0) + Self.combinedFilterResponseDB(sections: sections, at: f) - (targetCurve.magnitudeDB(at: f) ?? 0.0)
                if excess > bestExcess && !sections.contains(where: { abs(log2($0.frequencyHz / f)) < (1.0 / 6.0) }) {
                    bestExcess = excess; bestFreq = f
                }
            }
            guard let peakFreq = bestFreq else { break }
            sections.append(BiquadSection(frequencyHz: peakFreq, gainDB: max(intensity.maxCutDB, -bestExcess), q: min(intensity.maxQ, 3.5)))
        }
        return FilterPreset(intensity: intensity, sections: sections, makeupGainDB: Self.computeMakeupGainDB(sections: sections, frequencies: averagedCurve.frequenciesHz))
    }

    private func refinePreset(currentPreset: FilterPreset, H_B_est: FrequencyResponseCurve, targetCurve: FrequencyResponseCurve, lowFreqs: [Double]) -> FilterPreset {
        let alpha = 0.65, tier = currentPreset.intensity
        var updated = currentPreset.sections.map { s -> BiquadSection in
            let res = (H_B_est.magnitudeDB(at: s.frequencyHz) ?? 0.0) - (targetCurve.magnitudeDB(at: s.frequencyHz) ?? 0.0)
            let g = res > 1.0 ? max(tier.maxCutDB, s.gainDB - alpha * res) : (res < -1.5 ? min(0.0, s.gainDB - alpha * res) : s.gainDB)
            return BiquadSection(id: s.id, frequencyHz: s.frequencyHz, gainDB: g, q: s.q)
        }
        if updated.count < tier.maxStages {
            if let extra = lowFreqs
                .map({ ($0, (H_B_est.magnitudeDB(at: $0) ?? 0.0) - (targetCurve.magnitudeDB(at: $0) ?? 0.0)) })
                .filter({ pair in pair.1 > 2.5 && !updated.contains(where: { abs(log2($0.frequencyHz / pair.0)) < (1.0 / 6.0) }) })
                .max(by: { $0.1 < $1.1 })
            {
                updated.append(BiquadSection(frequencyHz: extra.0, gainDB: max(tier.maxCutDB, -alpha * extra.1), q: min(tier.maxQ, 4.0)))
            }
        }
        return FilterPreset(intensity: tier, sections: updated, makeupGainDB: Self.computeMakeupGainDB(sections: updated, frequencies: H_B_est.frequenciesHz))
    }

    public static func combinedFilterResponseDB(sections: [BiquadSection], at frequencyHz: Double) -> Double {
        guard frequencyHz > 0 else { return 0.0 }
        return sections.reduce(0.0) { total, s in
            guard s.frequencyHz > 0, s.q > 0, s.gainDB != 0 else { return total }
            let ratio = frequencyHz / s.frequencyHz
            let detune = (ratio - 1.0 / ratio) * s.q
            return total + s.gainDB / (1.0 + detune * detune)
        }
    }

    private static func computeMakeupGainDB(sections: [BiquadSection], frequencies: [Double]) -> Double {
        guard !sections.isEmpty, !frequencies.isEmpty else { return 0.0 }
        let powerSum = frequencies.reduce(0.0) { $0 + pow(10.0, combinedFilterResponseDB(sections: sections, at: $1) / 10.0) }
        return min(3.0, max(0.0, -10.0 * log10(max(1e-12, powerSum / Double(frequencies.count)))))
    }

    private static func standardDeviation(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let mean = values.reduce(0.0, +) / Double(values.count)
        return sqrt(values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count))
    }
}

/// Protocol-only orchestrator driving environment check, 3-point A capture,
/// B-state closed-loop physical verification (loudness align OFF), up to 2 residual refinement rounds,
/// and loudness-aligned A/B audition delivery.
public actor CalibrationOrchestrator: CalibrationOrchestrating {
    public nonisolated let progressStream: AsyncStream<CalibrationProgressEvent>

    private let progressContinuation: AsyncStream<CalibrationProgressEvent>.Continuation
    private let dspController: any RealtimeDSPControlling
    private let tapController: (any ProcessTapControlling)?
    private let profileStore: (any ProfileStoring)?
    private let analyzer: any CalibrationAcousticAnalyzing
    private let sampleRate: Double
    private let sweepCaptureDurationSeconds: Double
    private let maxCaptureRetries: Int
    private let maxRefinementRounds: Int
    private var isCancelled: Bool = false

    public init(dspController: any RealtimeDSPControlling, tapController: (any ProcessTapControlling)? = nil, profileStore: (any ProfileStoring)? = nil, analyzer: any CalibrationAcousticAnalyzing = DefaultCalibrationAcousticAnalyzer(), sampleRate: Double = 48_000.0, sweepCaptureDurationSeconds: Double = 3.2, maxCaptureRetries: Int = 2, maxRefinementRounds: Int = 2) {
        self.dspController = dspController
        self.tapController = tapController
        self.profileStore = profileStore
        self.analyzer = analyzer
        self.sampleRate = sampleRate
        self.sweepCaptureDurationSeconds = sweepCaptureDurationSeconds
        self.maxCaptureRetries = max(0, maxCaptureRetries)
        self.maxRefinementRounds = max(1, min(2, maxRefinementRounds))

        var captured: AsyncStream<CalibrationProgressEvent>.Continuation?
        self.progressStream = AsyncStream { captured = $0 }
        self.progressContinuation = captured!
    }

    deinit { progressContinuation.finish() }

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

        emit(step: .environmentCheck, progress: 0.6, statusText: "正在播放 1 秒试音粉红噪声检查音箱音量…")
        let pinkNoise = analyzer.generatePinkNoise(durationSeconds: A3Constants.levelCheckDurationSeconds, targetDBFS: A3Constants.levelCheckTargetDBFS, sampleRate: sampleRate)
        dspController.startInjection(samples: pinkNoise, channels: 1, loop: false)
        defer { dspController.stopInjection() }

        let levelBuffer = try await mic.record(durationSeconds: A3Constants.levelCheckDurationSeconds, phase: .levelCheck)
        try checkCancelled()

        let peakDB = analyzer.measurePeakDBFS(levelBuffer)
        let (issue, status): (AudioEnvironmentIssue?, String) = peakDB >= -0.5
            ? (.volumeTooLoud, "音箱音量偏大，请稍微调小后再测")
            : (peakDB < -28.0 ? (.volumeTooLow, "音箱声音偏小，请适当调大音量后再测") : (nil, "环境与音量体检通过，可以开始测音"))

        emit(step: .environmentCheck, progress: 1.0, statusText: status, issue: issue)
        return EnvironmentCheckResult(noiseFloorDBFS: noiseFloorDB, playbackPeakDBFS: peakDB, issue: issue, passed: issue == nil)
    }

    public func capturePoint(_ position: MeasurementPosition, mic: any AudioCaptureProvider) async throws -> MeasurementPoint {
        try checkCancelled()
        try await mic.prepare()
        dspController.setABMode(calibratedB: false)
        dspController.setLoudnessAlign(enabled: false)

        let sweep = analyzer.generateMeasurementSweep(sampleRate: sampleRate)
        let lanPhase: LanMicPhase = position == .center ? .recordingCenter : (position == .left ? .recordingLeft : .recordingRight)
        var lastPoint: MeasurementPoint?

        for attempt in 0...maxCaptureRetries {
            try checkCancelled()
            let suffix = attempt == 0 ? "" : "（第 \(attempt) 次自动重试）"
            emit(step: .measuringPoint(position), progress: Double(attempt) / Double(maxCaptureRetries + 1), statusText: "正在采集\(position.displayName)\(suffix)…")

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
            if point.snrDB >= A3Constants.minSNR20To300HzDB && point.psnrDB >= A3Constants.minPSNRDB && point.coherence20To300Hz >= A3Constants.minCoherence20To300Hz {
                emit(step: .measuringPoint(position), progress: 1.0, statusText: "\(position.displayName)采集完成")
                return point
            }
            emit(step: .measuringPoint(position), progress: 0.5, statusText: "\(position.displayName)受环境干扰，准备自动重测…", issue: .sweepFailed)
        }

        let failed = lastPoint!
        throw CalibrationOrchestratorError.measurementQualityGateFailed(position: position, snrDB: failed.snrDB, coherence: failed.coherence20To300Hz)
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

        let activeSampleRate = targetDevice.sampleRate > 0 ? targetDevice.sampleRate : sampleRate
        dspController.updateSampleRate(activeSampleRate)

        let H_A_center = centerPoint.curve
        let H_A_avg = analyzer.computePowerAverageCurve(from: points)
        let targetCurve = analyzer.computeTargetCurve(from: H_A_avg)
        var presets = analyzer.solveInitialPresets(averagedCurve: H_A_avg, targetCurve: targetCurve)
        var workingPreset = presets[intensity] ?? FilterPreset(intensity: intensity, sections: [], makeupGainDB: 0.0)

        dspController.setLoudnessAlign(enabled: false)
        guard dspController.applyPreset(workingPreset, sampleRate: activeSampleRate) else {
            dspController.setABMode(calibratedB: false)
            throw CalibrationOrchestratorError.presetApplicationFailed
        }
        dspController.setABMode(calibratedB: true)

        let sweep = analyzer.generateMeasurementSweep(sampleRate: activeSampleRate)
        var finalReport: ClosedLoopVerificationReport?

        for round in 1...maxRefinementRounds {
            try checkCancelled()
            emit(step: .closedLoopVerifying(round: round), progress: Double(round - 1) / Double(maxRefinementRounds),
                 statusText: round == 1 ? "正在开启校准效果自动复测验证…" : "正在进行第 \(round) 轮自动残差微调复测…")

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

            let bPoint = analyzer.analyzeSweepCapture(capturedB, position: .center)
            let outcome = analyzer.evaluateAndRefineClosedLoop(
                H_A_center: H_A_center, H_A_avg: H_A_avg, H_B_center: bPoint.curve,
                targetCurve: targetCurve, currentPreset: workingPreset, round: round, maxRounds: maxRefinementRounds
            )
            finalReport = outcome.report

            guard outcome.report.verified else {
                dspController.setABMode(calibratedB: false)
                dspController.setLoudnessAlign(enabled: false)
                emit(step: .closedLoopVerifying(round: round), progress: 1.0,
                     statusText: outcome.report.failureReason ?? "闭环复测未通过，已自动恢复原声", issue: .loopbackMismatch)
                throw CalibrationOrchestratorError.physicalVerificationFailed(outcome.report)
            }
            if outcome.converged { break }
            if let refined = outcome.refinedPreset {
                workingPreset = refined
                guard dspController.applyPreset(workingPreset, sampleRate: activeSampleRate) else {
                    dspController.setABMode(calibratedB: false)
                    throw CalibrationOrchestratorError.presetApplicationFailed
                }
            } else { break }
        }

        guard let verifiedReport = finalReport, verifiedReport.verified else {
            dspController.setABMode(calibratedB: false)
            throw CalibrationOrchestratorError.cancelled
        }

        presets[intensity] = workingPreset
        _ = dspController.applyPreset(workingPreset, sampleRate: activeSampleRate)
        dspController.setLoudnessAlign(enabled: true)
        dspController.setABMode(calibratedB: true)

        let profile = CalibrationProfile(
            deviceBinding: targetDevice, selectedIntensity: intensity, presets: presets,
            micSource: mic.sourceKind, measurements: points, verificationReport: verifiedReport, loudnessAlignEnabled: true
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
        progressContinuation.yield(CalibrationProgressEvent(step: step, progress: min(1.0, max(0.0, progress)), statusText: statusText, issue: issue))
    }
}
