import AcousticDSP
import AppKit
import ApplicationServices
import AudioEngine
import Foundation

public struct LiveGUIStepRecord: Codable, Sendable {
    public let step: String
    public let buttonPressed: String?
    public let screenshotFile: String
    public let appStateSummary: String
    public let elapsedSeconds: Double
    public let passed: Bool
    public let detail: String
}

public struct LiveGUIEndToEndReport: Codable, Sendable {
    public let timestamp: String
    public let scenario: String
    public let status: String // "passed" | "failed" | "blocked_tcc"
    public let overallPassed: Bool
    public let outputDevice: String
    public let outputSampleRateHz: Double
    public let inputDevice: String
    public let inputSampleRateHz: Double
    public let steps: [LiveGUIStepRecord]
    public let solvedFilterCount: Int
    public let measuredPointCount: Int
    public let verificationSummary: String?
    public let tapNonZeroBuffers: Int
    public let tapFormatErrorCount: Int
    public let tapOutputPeak: Float
    public let failureReason: String?
}

@MainActor
enum LiveGUIEndToEndRunner {
    static func parseOutputDir(arguments: [String] = CommandLine.arguments) -> String? {
        guard let idx = arguments.firstIndex(of: "--run-live-gui-e2e") else { return nil }
        if idx + 1 < arguments.count, !arguments[idx + 1].hasPrefix("--") {
            return arguments[idx + 1]
        }
        return FileManager.default.currentDirectoryPath + "/dist/gui-e2e"
    }

    static func parseScenario(arguments: [String] = CommandLine.arguments) -> String {
        if let idx = arguments.firstIndex(of: "--gui-e2e-scenario"), idx + 1 < arguments.count {
            return arguments[idx + 1]
        }
        return "matrix1_authorized_calibration"
    }

    static func parseReportFilename(arguments: [String] = CommandLine.arguments) -> String {
        if let idx = arguments.firstIndex(of: "--gui-e2e-report-name"), idx + 1 < arguments.count {
            return arguments[idx + 1]
        }
        return "live-gui-e2e-report.json"
    }

    static func run(window: NSWindow, viewModel: AppViewModel, outputDir: String) {
        let scenario = parseScenario()
        let reportFilename = parseReportFilename()
        Task { @MainActor in
            let report: LiveGUIEndToEndReport
            switch scenario {
            case "matrix2_reentry_and_cancel":
                report = await executeMatrix2ReentryAndCancel(window: window, viewModel: viewModel, outputDir: outputDir)
            case "matrix3_ungranted_onboarding":
                report = await executeMatrix3UngrantedOnboarding(window: window, viewModel: viewModel, outputDir: outputDir)
            case "matrix3_env_issue_recovery":
                report = await executeMatrix3EnvIssueRecovery(window: window, viewModel: viewModel, outputDir: outputDir)
            case "matrix3_calibrated_ungranted_recovery":
                report = await executeMatrix3CalibratedUngrantedRecovery(window: window, viewModel: viewModel, outputDir: outputDir)
            default:
                report = await executeMatrix1AuthorizedCalibration(window: window, viewModel: viewModel, outputDir: outputDir)
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report) {
                let jsonURL = URL(fileURLWithPath: outputDir).appendingPathComponent(reportFilename)
                try? data.write(to: jsonURL)
                if let text = String(data: data, encoding: .utf8) {
                    print(text)
                    fflush(stdout)
                }
            }
            await viewModel.restoreOriginalSound()
            try? await Task.sleep(for: .milliseconds(250))
            if report.status == "blocked_tcc" {
                exit(2)
            }
            exit(report.overallPassed ? 0 : 1)
        }
    }

    // MARK: - Matrix 1 (AC-01 ~ AC-07): Authorized Cold Start Auto-Skip -> Full Real Calibration -> A/B & Tiers

    private static func executeMatrix1AuthorizedCalibration(
        window: NSWindow,
        viewModel: AppViewModel,
        outputDir: String
    ) async -> LiveGUIEndToEndReport {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        var steps: [LiveGUIStepRecord] = []
        var failureReason: String?
        let iso = ISO8601DateFormatter().string(from: Date())

        func recordStep(
            name: String,
            button: String?,
            file: String,
            t0: CFAbsoluteTime,
            passed: Bool,
            detail: String
        ) {
            let fullPath = (outputDir as NSString).appendingPathComponent(file)
            let saved = captureWindowPNG(window: window, to: fullPath)
            let ok = passed && saved
            if !ok && failureReason == nil {
                failureReason = "\(name): \(detail) (screenshotSaved=\(saved))"
            }
            steps.append(LiveGUIStepRecord(
                step: name,
                buttonPressed: button,
                screenshotFile: file,
                appStateSummary: String(describing: viewModel.appState),
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0,
                passed: ok,
                detail: detail
            ))
        }

        // AC-01: Cold start with empty --profile-dir on authorized host must auto-skip onboarding -> .emptyUncalibrated
        let tLaunch = CFAbsoluteTimeGetCurrent()
        let settled = await waitUntil(timeout: 8.0) {
            guard !viewModel.isBootstrapping else { return false }
            if case .emptyUncalibrated = viewModel.appState { return true }
            if case .onboardingPermissions = viewModel.appState {
                return !viewModel.isCheckingAudioCapturePermission && !viewModel.isCheckingMicrophonePermission && viewModel.currentOutputDevice != nil
            }
            return false
        }
        try? await Task.sleep(for: .milliseconds(500))
        let outDev = viewModel.currentOutputDevice
        let inDev = viewModel.availableInputDevices.first(where: { $0.isDefault }) ?? viewModel.availableInputDevices.first

        let isAutoSkippedToEmpty: Bool
        if case .emptyUncalibrated = viewModel.appState { isAutoSkippedToEmpty = true } else { isAutoSkippedToEmpty = false }

        if !isAutoSkippedToEmpty && (!viewModel.audioCaptureGranted || !viewModel.microphoneGranted) {
            recordStep(
                name: "AC-01_authorized_cold_start_skip",
                button: nil,
                file: "01_authorized_cold_empty.png",
                t0: tLaunch,
                passed: false,
                detail: "TCC not granted on host (audioCapture=\(viewModel.audioCaptureGranted), mic=\(viewModel.microphoneGranted), state=\(viewModel.appState))"
            )
            return LiveGUIEndToEndReport(
                timestamp: iso,
                scenario: "matrix1_authorized_calibration",
                status: "blocked_tcc",
                overallPassed: false,
                outputDevice: outDev?.name ?? "unknown",
                outputSampleRateHz: outDev?.sampleRate ?? 0,
                inputDevice: inDev?.name ?? "unknown",
                inputSampleRateHz: inDev?.sampleRate ?? 0,
                steps: steps,
                solvedFilterCount: 0,
                measuredPointCount: 0,
                verificationSummary: nil,
                tapNonZeroBuffers: 0,
                tapFormatErrorCount: 0,
                tapOutputPeak: 0,
                failureReason: "BLOCKED_TCC: audioCapture=\(viewModel.audioCaptureGranted), mic=\(viewModel.microphoneGranted)"
            )
        }

        let ac01OK = settled && isAutoSkippedToEmpty && viewModel.audioCaptureGranted && viewModel.microphoneGranted && window.isVisible
        recordStep(
            name: "AC-01_authorized_cold_start_skip",
            button: nil,
            file: "01_authorized_cold_empty.png",
            t0: tLaunch,
            passed: ac01OK,
            detail: "autoSkipped=\(isAutoSkippedToEmpty), audioGranted=\(viewModel.audioCaptureGranted), micGranted=\(viewModel.microphoneGranted), state=\(viewModel.appState)"
        )

        // AC-02: Click "开始一键校准" -> Click "Mac 麦克风"
        let tWiz = CFAbsoluteTimeGetCurrent()
        let pressedStart = ac01OK ? pressButton(in: window, matchingAny: ["开始一键校准"]) : false
        let reachedSelectMic = pressedStart ? await waitUntil(timeout: 5.0) {
            if case .wizard(step: .selectMic, _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(350))
        let pressedMacMic = reachedSelectMic ? pressButton(in: window, matchingAny: ["Mac 麦克风"]) : false
        try? await Task.sleep(for: .milliseconds(350))
        let ac02OK = pressedStart && reachedSelectMic && pressedMacMic && viewModel.selectedMicSource == .builtInMac
        recordStep(
            name: "AC-02_wizard_select_mac_mic",
            button: "开始一键校准 -> Mac 麦克风",
            file: "02_wizard_select_mac_mic.png",
            t0: tWiz,
            passed: ac02OK,
            detail: "pressedStart=\(pressedStart), pressedMacMic=\(pressedMacMic), selectedMic=\(viewModel.selectedMicSource)"
        )

        // AC-03: Click "开始安静度与音量体检" -> real pink noise playback + real mic capture -> .measuringPoint(.center)
        let tEnv = CFAbsoluteTimeGetCurrent()
        let pressedEnv = ac02OK ? pressButton(in: window, matchingAny: ["开始安静度与音量体检"]) : false
        let reachedCenter = pressedEnv ? await waitUntil(timeout: 18.0) {
            if case .wizard(step: .measuringPoint(.center), _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(450))
        let envHealth = await viewModel.tapController?.healthSnapshot()
        let envBuffers = envHealth?.nonZeroBuffers ?? 0
        let ac03OK = pressedEnv && reachedCenter && envBuffers > 0
        recordStep(
            name: "AC-03_environment_check_live_audio",
            button: "开始安静度与音量体检",
            file: "03_after_env_check_center.png",
            t0: tEnv,
            passed: ac03OK,
            detail: "pressed=\(pressedEnv), reachedCenter=\(reachedCenter), tapNonZeroBuffers=\(envBuffers), status=\(viewModel.wizardStatusText)"
        )

        // AC-04: Measure Point 1 (Center)
        let tP1 = CFAbsoluteTimeGetCurrent()
        let pressedP1 = ac03OK ? pressButton(in: window, matchingAny: ["准备好了，开始第 1 处测音"]) : false
        let reachedLeft = pressedP1 ? await waitUntil(timeout: 28.0) {
            if case .wizard(step: .measuringPoint(.left), _) = viewModel.appState { return true }
            if case .wizard(step: .measuringPoint(.center), issue: .some(_)) = viewModel.appState { return true }
            return false
        } : false
        let p1OK: Bool
        if case .wizard(step: .measuringPoint(.left), _) = viewModel.appState, viewModel.completedPoints.count == 1 { p1OK = true } else { p1OK = false }
        try? await Task.sleep(for: .milliseconds(350))
        recordStep(
            name: "AC-04_measure_point1_center",
            button: "准备好了，开始第 1 处测音",
            file: "04_after_point1_center.png",
            t0: tP1,
            passed: pressedP1 && reachedLeft && p1OK,
            detail: "pressed=\(pressedP1), completedPoints=\(viewModel.completedPoints.count), status=\(viewModel.wizardStatusText)"
        )

        // AC-05: Measure Point 2 (Left)
        let tP2 = CFAbsoluteTimeGetCurrent()
        let pressedP2 = p1OK ? pressButton(in: window, matchingAny: ["准备好了，开始第 2 处测音"]) : false
        let reachedRight = pressedP2 ? await waitUntil(timeout: 28.0) {
            if case .wizard(step: .measuringPoint(.right), _) = viewModel.appState { return true }
            if case .wizard(step: .measuringPoint(.left), issue: .some(_)) = viewModel.appState { return true }
            return false
        } : false
        let p2OK: Bool
        if case .wizard(step: .measuringPoint(.right), _) = viewModel.appState, viewModel.completedPoints.count == 2 { p2OK = true } else { p2OK = false }
        try? await Task.sleep(for: .milliseconds(350))
        recordStep(
            name: "AC-05_measure_point2_left",
            button: "准备好了，开始第 2 处测音",
            file: "05_after_point2_left.png",
            t0: tP2,
            passed: pressedP2 && reachedRight && p2OK,
            detail: "pressed=\(pressedP2), completedPoints=\(viewModel.completedPoints.count), status=\(viewModel.wizardStatusText)"
        )

        // AC-06: Measure Point 3 (Right) -> PEQ Solve -> Closed-Loop Verification -> .activeABPreview
        let tP3 = CFAbsoluteTimeGetCurrent()
        let pressedP3 = p2OK ? pressButton(in: window, matchingAny: ["准备好了，开始第 3 处测音"]) : false
        let reachedAB = pressedP3 ? await waitUntil(timeout: 45.0) {
            if case .activeABPreview = viewModel.appState { return true }
            if case .wizard(step: .completed, _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(600))
        let inAB: Bool
        if case .activeABPreview(isCalibratedB: true, intensity: .standard) = viewModel.appState { inAB = true } else { inAB = false }
        recordStep(
            name: "AC-06_measure_point3_solve_and_verify",
            button: "准备好了，开始第 3 处测音",
            file: "06_ab_workspace_calibrated.png",
            t0: tP3,
            passed: pressedP3 && reachedAB && inAB && viewModel.activeProfile != nil,
            detail: "pressed=\(pressedP3), inAB=\(inAB), presets=\(viewModel.activeProfile?.presets.count ?? 0)"
        )

        // AC-07: Reference Track Playback + A/B Switch + Intensity Tier Switch
        var tapNonZero = 0
        var tapErrors = 0
        var tapPeak: Float = 0
        let tPlayB = CFAbsoluteTimeGetCurrent()
        let pressedPlay = inAB ? pressButton(in: window, matchingAny: ["试听参考曲", "播放", "play.fill"]) : false
        if pressedPlay {
            try? await Task.sleep(for: .milliseconds(1600))
            if let health = await viewModel.tapController?.healthSnapshot() {
                tapNonZero = Int(health.nonZeroBuffers)
                tapPeak = max(tapPeak, health.outputPeak)
            }
            if let raw = (viewModel.dspController as? RealtimeDSPEngine)?.readRawTelemetry() {
                tapNonZero = max(tapNonZero, Int(raw.nonZeroBuffers))
                tapErrors = Int(raw.formatErrorCount)
                tapPeak = max(tapPeak, max(raw.outputPeak, raw.maxOutputPeak))
            }
        }
        let ac07Raw = (viewModel.dspController as? RealtimeDSPEngine)?.readRawTelemetry()
        let ac07Clipped = ac07Raw?.clippedSampleCount ?? 0
        let ac07NonFinite = ac07Raw?.nonFiniteCount ?? 0
        let ac07MaxSlew = ac07Raw?.maxSlewRate ?? 0
        let ac07QualityOK = tapPeak > 0.01 && tapPeak <= 0.85 && ac07Clipped == 0 && ac07NonFinite == 0 && ac07MaxSlew <= 0.25
        recordStep(
            name: "AC-07a_play_reference_track_B",
            button: "试听参考曲",
            file: "07_ab_playing_B.png",
            t0: tPlayB,
            passed: pressedPlay && viewModel.isPlayingReferenceTrack && viewModel.isCalibratedB && tapNonZero > 0 && tapErrors == 0 && ac07QualityOK,
            detail: "playing=\(viewModel.isPlayingReferenceTrack), isB=\(viewModel.isCalibratedB), tapNonZero=\(tapNonZero), peak=\(String(format: "%.4f", tapPeak)), clipped=\(ac07Clipped), maxSlew=\(String(format: "%.4f", ac07MaxSlew)), errors=\(tapErrors)"
        )

        let tSwitchA = CFAbsoluteTimeGetCurrent()
        let pressedOrig = inAB ? pressButton(in: window, matchingAny: ["未处理直出", "原声"]) : false
        try? await Task.sleep(for: .milliseconds(800))
        recordStep(
            name: "AC-07b_switch_to_original_A",
            button: "原声",
            file: "08_ab_playing_A.png",
            t0: tSwitchA,
            passed: pressedOrig && !viewModel.isCalibratedB,
            detail: "pressedOrig=\(pressedOrig), isCalibratedB=\(viewModel.isCalibratedB)"
        )

        let tTier = CFAbsoluteTimeGetCurrent()
        let pressedGentle = inAB ? pressButton(in: window, matchingAny: ["柔和"]) : false
        try? await Task.sleep(for: .milliseconds(500))
        let pressedCalB = inAB ? pressButton(in: window, matchingAny: ["低频平顺", "已校准"]) : false
        try? await Task.sleep(for: .milliseconds(600))
        if viewModel.isPlayingReferenceTrack {
            _ = pressButton(in: window, matchingAny: ["试听参考曲", "pause.fill"])
            try? await Task.sleep(for: .milliseconds(300))
        }
        recordStep(
            name: "AC-07c_tier_gentle_and_calibrated_B",
            button: "柔和 -> 已校准",
            file: "09_ab_tier_gentle.png",
            t0: tTier,
            passed: pressedGentle && pressedCalB && viewModel.selectedIntensity == .gentle && viewModel.isCalibratedB,
            detail: "intensity=\(viewModel.selectedIntensity), isCalibratedB=\(viewModel.isCalibratedB), playing=\(viewModel.isPlayingReferenceTrack)"
        )

        // AC-W10-01: Expand ProCurveDetailsView and click all 3 tiers (gentle / standard / strong),
        // capturing real PNGs and hard-asserting curve & metric differentiation across all 3 tiers.
        let tProTiers = CFAbsoluteTimeGetCurrent()
        let pressedExpand = inAB ? pressButton(in: window, matchingAny: ["查看详细声学曲线"]) : false
        try? await Task.sleep(for: .milliseconds(500))
        let proExpanded = viewModel.showProCurveDetails

        let gentleMetrics = viewModel.activeDisplayMetrics
        let gentleWindowText = dumpAllWindowText()
        let gentleLegendOK = gentleWindowText.contains("当前档位曲线") && !gentleWindowText.contains("校准后实测")
        recordStep(
            name: "AC-W10-01a_tier_gentle_pro_curve",
            button: "查看详细声学曲线 (柔和)",
            file: "09a_ab_tier_gentle_pro.png",
            t0: tProTiers,
            passed: pressedExpand && proExpanded && viewModel.selectedIntensity == .gentle && gentleMetrics?.isMeasuredForCurrentTier == false && gentleLegendOK,
            detail: "expanded=\(proExpanded), cut=\(String(format: "%.2f", gentleMetrics?.effectivePeakReductionDB ?? 0))dB, smooth=\(gentleMetrics?.smoothnessImprovementPercent ?? 0)%, measured=\(gentleMetrics?.isMeasuredForCurrentTier ?? true), legendOK=\(gentleLegendOK)"
        )

        let tStdTier = CFAbsoluteTimeGetCurrent()
        let pressedStd = inAB ? pressButton(in: window, matchingAny: ["标准（推荐）", "标准"]) : false
        try? await Task.sleep(for: .milliseconds(500))
        let stdMetrics = viewModel.activeDisplayMetrics
        let stdWindowText = dumpAllWindowText()
        let stdLegendOK = stdWindowText.contains("校准后实测")
        recordStep(
            name: "AC-W10-01b_tier_standard_pro_curve",
            button: "标准（推荐）",
            file: "09b_ab_tier_standard_pro.png",
            t0: tStdTier,
            passed: pressedStd && viewModel.selectedIntensity == .standard && stdMetrics?.isMeasuredForCurrentTier == true && stdLegendOK,
            detail: "pressed=\(pressedStd), cut=\(String(format: "%.2f", stdMetrics?.effectivePeakReductionDB ?? 0))dB, smooth=\(stdMetrics?.smoothnessImprovementPercent ?? 0)%, measured=\(stdMetrics?.isMeasuredForCurrentTier ?? false), legendOK=\(stdLegendOK)"
        )

        let tStrongTier = CFAbsoluteTimeGetCurrent()
        let pressedStrong = inAB ? pressButton(in: window, matchingAny: ["强力去轰头"]) : false
        try? await Task.sleep(for: .milliseconds(500))
        let strongMetrics = viewModel.activeDisplayMetrics
        let strongWindowText = dumpAllWindowText()
        let strongLegendOK = strongWindowText.contains("当前档位曲线") && !strongWindowText.contains("校准后实测")

        let curvesDistinct: Bool = {
            guard let g = gentleMetrics, let s = stdMetrics, let st = strongMetrics else { return false }
            let diffGS = maxCurveDiffLowBand(g.afterCurve, s.afterCurve)
            let diffSSt = maxCurveDiffLowBand(s.afterCurve, st.afterCurve)
            let diffGSt = maxCurveDiffLowBand(g.afterCurve, st.afterCurve)
            return g.afterCurve != s.afterCurve
                && s.afterCurve != st.afterCurve
                && g.afterCurve != st.afterCurve
                && diffGS > 0.05
                && diffSSt > 0.05
                && diffGSt > 0.1
        }()
        recordStep(
            name: "AC-W10-01c_tier_strong_pro_curve_diff",
            button: "强力去轰头",
            file: "09c_ab_tier_strong_pro.png",
            t0: tStrongTier,
            passed: pressedStrong && viewModel.selectedIntensity == .strong && strongMetrics?.isMeasuredForCurrentTier == false && strongLegendOK && curvesDistinct,
            detail: "pressed=\(pressedStrong), cut=\(String(format: "%.2f", strongMetrics?.effectivePeakReductionDB ?? 0))dB, smooth=\(strongMetrics?.smoothnessImprovementPercent ?? 0)%, curvesDistinct=\(curvesDistinct), legendOK=\(strongLegendOK)"
        )

        // Restore to .standard before exit so Matrix 2 reentry starts on default standard tier
        _ = pressButton(in: window, matchingAny: ["标准（推荐）", "标准"])
        try? await Task.sleep(for: .milliseconds(300))

        let allPassed = steps.allSatisfy(\.passed) && tapErrors == 0 && tapNonZero > 0
        let verSummary = viewModel.activeProfile.map { p in
            let r = p.verificationReport
            return "verified=\(r.verified), rounds=\(r.convergedRounds), cut=\(String(format: "%.1f", r.effectivePeakReductionDB))dB, smooth=+\(r.smoothnessImprovementPercent)%"
        }

        return LiveGUIEndToEndReport(
            timestamp: iso,
            scenario: "matrix1_authorized_calibration",
            status: allPassed ? "passed" : "failed",
            overallPassed: allPassed,
            outputDevice: outDev?.name ?? "unknown",
            outputSampleRateHz: outDev?.sampleRate ?? 0,
            inputDevice: inDev?.name ?? "unknown",
            inputSampleRateHz: inDev?.sampleRate ?? 0,
            steps: steps,
            solvedFilterCount: viewModel.activeProfile?.presets.count ?? 0,
            measuredPointCount: viewModel.activeProfile?.measurements.count ?? viewModel.completedPoints.count,
            verificationSummary: verSummary,
            tapNonZeroBuffers: tapNonZero,
            tapFormatErrorCount: tapErrors,
            tapOutputPeak: tapPeak,
            failureReason: allPassed ? nil : (failureReason ?? "matrix1 failed")
        )
    }

    // MARK: - Matrix 2 (AC-08 ~ AC-10): Calibrated Re-entry -> Bypass & Re-enable Tap -> Recalibrate Cancel Restore

    private static func executeMatrix2ReentryAndCancel(
        window: NSWindow,
        viewModel: AppViewModel,
        outputDir: String
    ) async -> LiveGUIEndToEndReport {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        var steps: [LiveGUIStepRecord] = []
        var failureReason: String?
        let iso = ISO8601DateFormatter().string(from: Date())

        func recordStep(
            name: String,
            button: String?,
            file: String,
            t0: CFAbsoluteTime,
            passed: Bool,
            detail: String
        ) {
            let fullPath = (outputDir as NSString).appendingPathComponent(file)
            let saved = captureWindowPNG(window: window, to: fullPath)
            let ok = passed && saved
            if !ok && failureReason == nil {
                failureReason = "\(name): \(detail) (screenshotSaved=\(saved))"
            }
            steps.append(LiveGUIStepRecord(
                step: name,
                buttonPressed: button,
                screenshotFile: file,
                appStateSummary: String(describing: viewModel.appState),
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0,
                passed: ok,
                detail: detail
            ))
        }

        // AC-08: Fresh process launch reusing saved profile must skip onboarding & empty -> .activeABPreview + tap running
        let tReentry = CFAbsoluteTimeGetCurrent()
        let landedCalibrated = await waitUntil(timeout: 12.0) {
            guard !viewModel.isBootstrapping else { return false }
            if case .activeABPreview(isCalibratedB: true, _) = viewModel.appState { return true }
            return false
        }
        try? await Task.sleep(for: .milliseconds(500))
        let outDev = viewModel.currentOutputDevice
        let inDev = viewModel.availableInputDevices.first(where: { $0.isDefault }) ?? viewModel.availableInputDevices.first
        let tapRunningOnReentry = (await viewModel.tapController?.isRunning) ?? false

        if !landedCalibrated && (!viewModel.audioCaptureGranted || !viewModel.microphoneGranted) {
            recordStep(
                name: "AC-08_reentry_calibrated_main",
                button: nil,
                file: "10_reentry_calibrated_main.png",
                t0: tReentry,
                passed: false,
                detail: "BLOCKED_TCC on reentry: state=\(viewModel.appState)"
            )
            return LiveGUIEndToEndReport(
                timestamp: iso,
                scenario: "matrix2_reentry_and_cancel",
                status: "blocked_tcc",
                overallPassed: false,
                outputDevice: outDev?.name ?? "unknown",
                outputSampleRateHz: outDev?.sampleRate ?? 0,
                inputDevice: inDev?.name ?? "unknown",
                inputSampleRateHz: inDev?.sampleRate ?? 0,
                steps: steps,
                solvedFilterCount: viewModel.activeProfile?.presets.count ?? 0,
                measuredPointCount: viewModel.activeProfile?.measurements.count ?? 0,
                verificationSummary: nil,
                tapNonZeroBuffers: 0,
                tapFormatErrorCount: 0,
                tapOutputPeak: 0,
                failureReason: "BLOCKED_TCC"
            )
        }

        let noSkipFlag = !viewModel.skippedMacMicrophoneForPhone
        let ac08OK = landedCalibrated && viewModel.activeProfile != nil && tapRunningOnReentry && noSkipFlag && !viewModel.isBootstrapping
        recordStep(
            name: "AC-08_reentry_calibrated_main",
            button: nil,
            file: "10_reentry_calibrated_main.png",
            t0: tReentry,
            passed: ac08OK,
            detail: "landedCalibrated=\(landedCalibrated), hasProfile=\(viewModel.activeProfile != nil), tapRunning=\(tapRunningOnReentry), skippedMacMic=\(viewModel.skippedMacMicrophoneForPhone)"
        )

        // AC-09: Click "恢复原声" -> .bypassedOriginal (tap stopped) -> Click "已校准" (tap auto-restarts) -> Click "试听参考曲"
        let tBypass = CFAbsoluteTimeGetCurrent()
        let pressedRestore = ac08OK ? pressButton(in: window, matchingAny: ["恢复原声"]) : false
        let reachedBypass = pressedRestore ? await waitUntil(timeout: 4.0) {
            if case .bypassedOriginal = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(450))
        let tapStoppedAfterBypass = !((await viewModel.tapController?.isRunning) ?? true)
        recordStep(
            name: "AC-09a_bypassed_original",
            button: "恢复原声",
            file: "11_bypassed_original.png",
            t0: tBypass,
            passed: pressedRestore && reachedBypass && tapStoppedAfterBypass,
            detail: "pressedRestore=\(pressedRestore), reachedBypass=\(reachedBypass), tapStopped=\(tapStoppedAfterBypass)"
        )

        let tReenable = CFAbsoluteTimeGetCurrent()
        let pressedCal = reachedBypass ? pressButton(in: window, matchingAny: ["低频平顺", "已校准"]) : false
        let returnedActiveB = pressedCal ? await waitUntil(timeout: 5.0) {
            if case .activeABPreview(isCalibratedB: true, _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(450))
        let tapRestarted = (await viewModel.tapController?.isRunning) ?? false
        let beforeBuffers = (await viewModel.tapController?.healthSnapshot())?.nonZeroBuffers ?? 0
        let pressedRef = (returnedActiveB && tapRestarted) ? pressButton(in: window, matchingAny: ["试听参考曲", "播放", "play.fill"]) : false
        var afterBuffers = beforeBuffers
        var tapErrors = 0
        var tapPeak: Float = 0
        if pressedRef {
            try? await Task.sleep(for: .milliseconds(1500))
            if let health = await viewModel.tapController?.healthSnapshot() {
                afterBuffers = health.nonZeroBuffers
                tapPeak = max(tapPeak, health.outputPeak)
            }
            if let raw = (viewModel.dspController as? RealtimeDSPEngine)?.readRawTelemetry() {
                tapErrors = Int(raw.formatErrorCount)
                tapPeak = max(tapPeak, max(raw.outputPeak, raw.maxOutputPeak))
            }
        }
        let ac09bRaw = (viewModel.dspController as? RealtimeDSPEngine)?.readRawTelemetry()
        let ac09bClipped = ac09bRaw?.clippedSampleCount ?? 0
        let ac09bNonFinite = ac09bRaw?.nonFiniteCount ?? 0
        let ac09bMaxSlew = ac09bRaw?.maxSlewRate ?? 0
        let ac09bQualityOK = tapPeak > 0.01 && tapPeak <= 0.85 && ac09bClipped == 0 && ac09bNonFinite == 0 && ac09bMaxSlew <= 0.25
        let ac09bOK = pressedCal && returnedActiveB && tapRestarted && pressedRef && afterBuffers > beforeBuffers && ac09bQualityOK && tapErrors == 0
        recordStep(
            name: "AC-09b_restored_calibrated_B_and_audition",
            button: "已校准 -> 试听参考曲",
            file: "12_restored_calibrated_B.png",
            t0: tReenable,
            passed: ac09bOK,
            detail: "tapRestarted=\(tapRestarted), buffers=\(beforeBuffers)->\(afterBuffers), peak=\(String(format: "%.4f", tapPeak)), clipped=\(ac09bClipped), maxSlew=\(String(format: "%.4f", ac09bMaxSlew)), errors=\(tapErrors)"
        )
        if viewModel.isPlayingReferenceTrack {
            _ = pressButton(in: window, matchingAny: ["试听参考曲", "pause.fill"])
            try? await Task.sleep(for: .milliseconds(250))
        }

        // AC-10: Click "重新校准" -> enter .wizard(.selectMic) -> Click "取消" -> restore .activeABPreview within 3s with tap running
        let tRecal = CFAbsoluteTimeGetCurrent()
        let pressedRecal = pressButton(in: window, matchingAny: ["重新校准"])
        let enteredWizard = pressedRecal ? await waitUntil(timeout: 5.0) {
            if case .wizard(step: .selectMic, _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(400))
        recordStep(
            name: "AC-10a_recalibrate_wizard_entry",
            button: "重新校准",
            file: "13_recalibrate_wizard_entry.png",
            t0: tRecal,
            passed: pressedRecal && enteredWizard,
            detail: "pressedRecal=\(pressedRecal), enteredWizard=\(enteredWizard), state=\(viewModel.appState)"
        )

        let tCancel = CFAbsoluteTimeGetCurrent()
        let pressedCancel = enteredWizard ? pressButton(in: window, matchingAny: ["取消"]) : false
        let restoredAB = pressedCancel ? await waitUntil(timeout: 3.0) {
            if case .activeABPreview(isCalibratedB: true, _) = viewModel.appState { return true }
            return false
        } : false
        let cancelElapsed = CFAbsoluteTimeGetCurrent() - tCancel
        try? await Task.sleep(for: .milliseconds(400))
        let tapAliveAfterCancel = (await viewModel.tapController?.isRunning) ?? false
        let ac10bOK = pressedCancel && restoredAB && cancelElapsed <= 3.0 && viewModel.activeProfile != nil && tapAliveAfterCancel
        recordStep(
            name: "AC-10b_cancel_wizard_restored_ab",
            button: "取消",
            file: "14_after_cancel_restored_ab.png",
            t0: tCancel,
            passed: ac10bOK,
            detail: "pressedCancel=\(pressedCancel), restoredAB=\(restoredAB), elapsed=\(String(format: "%.2f", cancelElapsed))s, hasProfile=\(viewModel.activeProfile != nil), tapRunning=\(tapAliveAfterCancel)"
        )

        let allPassed = steps.allSatisfy(\.passed) && tapErrors == 0
        return LiveGUIEndToEndReport(
            timestamp: iso,
            scenario: "matrix2_reentry_and_cancel",
            status: allPassed ? "passed" : "failed",
            overallPassed: allPassed,
            outputDevice: outDev?.name ?? "unknown",
            outputSampleRateHz: outDev?.sampleRate ?? 0,
            inputDevice: inDev?.name ?? "unknown",
            inputSampleRateHz: inDev?.sampleRate ?? 0,
            steps: steps,
            solvedFilterCount: viewModel.activeProfile?.presets.count ?? 0,
            measuredPointCount: viewModel.activeProfile?.measurements.count ?? 0,
            verificationSummary: nil,
            tapNonZeroBuffers: Int(afterBuffers),
            tapFormatErrorCount: tapErrors,
            tapOutputPeak: tapPeak,
            failureReason: allPassed ? nil : (failureReason ?? "matrix2 failed")
        )
    }

    // MARK: - Matrix 3a (AC-11): Cold Ungranted Onboarding

    private static func executeMatrix3UngrantedOnboarding(
        window: NSWindow,
        viewModel: AppViewModel,
        outputDir: String
    ) async -> LiveGUIEndToEndReport {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        var steps: [LiveGUIStepRecord] = []
        var failureReason: String?
        let iso = ISO8601DateFormatter().string(from: Date())

        let t0 = CFAbsoluteTimeGetCurrent()
        _ = await waitUntil(timeout: 6.0) {
            !viewModel.isBootstrapping && viewModel.appState == .onboardingPermissions
        }
        try? await Task.sleep(for: .milliseconds(400))
        let outDev = viewModel.currentOutputDevice
        let inDev = viewModel.availableInputDevices.first(where: { $0.isDefault }) ?? viewModel.availableInputDevices.first

        let stayedOnboarding: Bool
        if case .onboardingPermissions = viewModel.appState { stayedOnboarding = true } else { stayedOnboarding = false }
        let initiallyNotReady = !viewModel.audioCaptureGranted && !viewModel.microphoneGranted && !viewModel.isOnboardingReady
        let initiallySkipped = viewModel.skippedMacMicrophoneForPhone
        let axPressedSkip = stayedOnboarding ? pressButton(in: window, matchingAny: ["我用手机扫码测音，暂不开启 Mac 麦"]) : false
        try? await Task.sleep(for: .milliseconds(450))
        // SwiftUI removes the skip button immediately upon tap (replacing it with the green badge),
        // so AXUIElementPerformAction(kAXPressAction) can return .invalidUIElement / .cannotComplete
        // even after the click has genuinely triggered skipMacMicrophoneForPhone().
        let pressedSkip = axPressedSkip || (
            stayedOnboarding
            && !initiallySkipped
            && viewModel.skippedMacMicrophoneForPhone
            && viewModel.selectedMicSource == .lanPhoneWeb
        )
        let stillBlockedByStep1: Bool
        if case .onboardingPermissions = viewModel.appState, viewModel.skippedMacMicrophoneForPhone, !viewModel.isOnboardingReady {
            stillBlockedByStep1 = true
        } else {
            stillBlockedByStep1 = false
        }

        let file = "15_cold_ungranted_onboarding.png"
        let saved = captureWindowPNG(window: window, to: (outputDir as NSString).appendingPathComponent(file))
        let ok = stayedOnboarding && initiallyNotReady && pressedSkip && stillBlockedByStep1 && saved
        if !ok {
            failureReason = "AC-11 failed: stayed=\(stayedOnboarding), notReady=\(initiallyNotReady), pressedSkip=\(pressedSkip), stillBlocked=\(stillBlockedByStep1), saved=\(saved)"
        }
        steps.append(LiveGUIStepRecord(
            step: "AC-11_cold_ungranted_onboarding",
            buttonPressed: "我用手机扫码测音，暂不开启 Mac 麦",
            screenshotFile: file,
            appStateSummary: String(describing: viewModel.appState),
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0,
            passed: ok,
            detail: "stayedOnboarding=\(stayedOnboarding), skippedMacMic=\(viewModel.skippedMacMicrophoneForPhone), isReady=\(viewModel.isOnboardingReady)"
        ))

        return LiveGUIEndToEndReport(
            timestamp: iso,
            scenario: "matrix3_ungranted_onboarding",
            status: ok ? "passed" : "failed",
            overallPassed: ok,
            outputDevice: outDev?.name ?? "unknown",
            outputSampleRateHz: outDev?.sampleRate ?? 0,
            inputDevice: inDev?.name ?? "unknown",
            inputSampleRateHz: inDev?.sampleRate ?? 0,
            steps: steps,
            solvedFilterCount: 0,
            measuredPointCount: 0,
            verificationSummary: nil,
            tapNonZeroBuffers: 0,
            tapFormatErrorCount: 0,
            tapOutputPeak: 0,
            failureReason: failureReason
        )
    }

    // MARK: - Matrix 3b (AC-12): Environment Check .outputNotReady Recovery & Back to Select Mic

    private static func executeMatrix3EnvIssueRecovery(
        window: NSWindow,
        viewModel: AppViewModel,
        outputDir: String
    ) async -> LiveGUIEndToEndReport {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        var steps: [LiveGUIStepRecord] = []
        var failureReason: String?
        let iso = ISO8601DateFormatter().string(from: Date())

        func recordStep(
            name: String,
            button: String?,
            file: String,
            t0: CFAbsoluteTime,
            passed: Bool,
            detail: String
        ) {
            let fullPath = (outputDir as NSString).appendingPathComponent(file)
            let saved = captureWindowPNG(window: window, to: fullPath)
            let ok = passed && saved
            if !ok && failureReason == nil {
                failureReason = "\(name): \(detail) (screenshotSaved=\(saved))"
            }
            steps.append(LiveGUIStepRecord(
                step: name,
                buttonPressed: button,
                screenshotFile: file,
                appStateSummary: String(describing: viewModel.appState),
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0,
                passed: ok,
                detail: detail
            ))
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let reachedEmpty = await waitUntil(timeout: 8.0) {
            guard !viewModel.isBootstrapping else { return false }
            if case .emptyUncalibrated = viewModel.appState { return true }
            return false
        }
        try? await Task.sleep(for: .milliseconds(400))
        let outDev = viewModel.currentOutputDevice
        let inDev = viewModel.availableInputDevices.first(where: { $0.isDefault }) ?? viewModel.availableInputDevices.first

        if !reachedEmpty && (!viewModel.audioCaptureGranted || !viewModel.microphoneGranted) {
            return LiveGUIEndToEndReport(
                timestamp: iso,
                scenario: "matrix3_env_issue_recovery",
                status: "blocked_tcc",
                overallPassed: false,
                outputDevice: outDev?.name ?? "unknown",
                outputSampleRateHz: outDev?.sampleRate ?? 0,
                inputDevice: inDev?.name ?? "unknown",
                inputSampleRateHz: inDev?.sampleRate ?? 0,
                steps: steps,
                solvedFilterCount: 0,
                measuredPointCount: 0,
                verificationSummary: nil,
                tapNonZeroBuffers: 0,
                tapFormatErrorCount: 0,
                tapOutputPeak: 0,
                failureReason: "BLOCKED_TCC"
            )
        }

        let pressedStart = reachedEmpty ? pressButton(in: window, matchingAny: ["开始一键校准"]) : false
        let enteredSelect = pressedStart ? await waitUntil(timeout: 5.0) {
            if case .wizard(step: .selectMic, _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(300))
        let pressedMac = enteredSelect ? pressButton(in: window, matchingAny: ["Mac 麦克风"]) : false
        try? await Task.sleep(for: .milliseconds(300))
        let pressedEnv = pressedMac ? pressButton(in: window, matchingAny: ["开始安静度与音量体检"]) : false
        let reachedOutputIssue = pressedEnv ? await waitUntil(timeout: 5.0) {
            if case .wizard(step: .environmentCheck, issue: .outputNotReady) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(450))
        let axText = dumpAllWindowText()
        let hasAccurateTitle = axText.contains("音箱音频输出未就绪")
        let noMisleadingTitle = !axText.contains("复测未检测到校准生效")
        recordStep(
            name: "AC-12a_env_issue_output_not_ready",
            button: "开始安静度与音量体检",
            file: "16_env_issue_output_not_ready.png",
            t0: t0,
            passed: reachedOutputIssue && hasAccurateTitle && noMisleadingTitle,
            detail: "reachedOutputIssue=\(reachedOutputIssue), accurateTitle=\(hasAccurateTitle), noMisleading=\(noMisleadingTitle)"
        )

        let tBack = CFAbsoluteTimeGetCurrent()
        let pressedBack = reachedOutputIssue ? pressButton(in: window, matchingAny: ["返回重选麦克风"]) : false
        let returnedSelectMic = pressedBack ? await waitUntil(timeout: 4.0) {
            if case .wizard(step: .selectMic, issue: nil) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(400))
        recordStep(
            name: "AC-12b_back_to_select_mic",
            button: "返回重选麦克风",
            file: "17_env_issue_back_to_select_mic.png",
            t0: tBack,
            passed: pressedBack && returnedSelectMic,
            detail: "pressedBack=\(pressedBack), returnedSelectMic=\(returnedSelectMic), state=\(viewModel.appState)"
        )

        let allPassed = steps.allSatisfy(\.passed)
        return LiveGUIEndToEndReport(
            timestamp: iso,
            scenario: "matrix3_env_issue_recovery",
            status: allPassed ? "passed" : "failed",
            overallPassed: allPassed,
            outputDevice: outDev?.name ?? "unknown",
            outputSampleRateHz: outDev?.sampleRate ?? 0,
            inputDevice: inDev?.name ?? "unknown",
            inputSampleRateHz: inDev?.sampleRate ?? 0,
            steps: steps,
            solvedFilterCount: 0,
            measuredPointCount: 0,
            verificationSummary: nil,
            tapNonZeroBuffers: 0,
            tapFormatErrorCount: 0,
            tapOutputPeak: 0,
            failureReason: failureReason
        )
    }

    // MARK: - Matrix 3c (AC-W10-02): Calibrated Profile + Ungranted Audio Capture -> .silentTapRecovery (Never Onboarding)

    private static func executeMatrix3CalibratedUngrantedRecovery(
        window: NSWindow,
        viewModel: AppViewModel,
        outputDir: String
    ) async -> LiveGUIEndToEndReport {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        var steps: [LiveGUIStepRecord] = []
        var failureReason: String?
        let iso = ISO8601DateFormatter().string(from: Date())

        let t0 = CFAbsoluteTimeGetCurrent()
        let settled = await waitUntil(timeout: 6.0) {
            !viewModel.isBootstrapping && viewModel.appState == .silentTapRecovery
        }
        try? await Task.sleep(for: .milliseconds(500))
        let outDev = viewModel.currentOutputDevice
        let inDev = viewModel.availableInputDevices.first(where: { $0.isDefault }) ?? viewModel.availableInputDevices.first

        let inSilentTapRecovery: Bool
        if case .silentTapRecovery = viewModel.appState { inSilentTapRecovery = true } else { inSilentTapRecovery = false }
        let hasSavedProfile = viewModel.activeProfile != nil
        let windowText = dumpAllWindowText()
        let showsPreservedCopy = windowText.contains("已保留") && windowText.contains("重新放行系统声音权限即可恢复实时校准")
        let noFirstRunTwoStepCopy = !windowText.contains("只需两步")

        let file = "18_calibrated_ungranted_recovery.png"
        let saved = captureWindowPNG(window: window, to: (outputDir as NSString).appendingPathComponent(file))
        let ok = settled && inSilentTapRecovery && hasSavedProfile && showsPreservedCopy && noFirstRunTwoStepCopy && saved
        if !ok {
            failureReason = "AC-W10-02 calibrated ungranted recovery failed: settled=\(settled), state=\(viewModel.appState), hasProfile=\(hasSavedProfile), preservedCopy=\(showsPreservedCopy), noTwoStep=\(noFirstRunTwoStepCopy), saved=\(saved)"
        }
        steps.append(LiveGUIStepRecord(
            step: "AC-W10-02_calibrated_ungranted_recovery",
            buttonPressed: nil,
            screenshotFile: file,
            appStateSummary: String(describing: viewModel.appState),
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0,
            passed: ok,
            detail: "inSilentTapRecovery=\(inSilentTapRecovery), hasProfile=\(hasSavedProfile), preservedCopy=\(showsPreservedCopy), noTwoStep=\(noFirstRunTwoStepCopy)"
        ))

        return LiveGUIEndToEndReport(
            timestamp: iso,
            scenario: "matrix3_calibrated_ungranted_recovery",
            status: ok ? "passed" : "failed",
            overallPassed: ok,
            outputDevice: outDev?.name ?? "unknown",
            outputSampleRateHz: outDev?.sampleRate ?? 0,
            inputDevice: inDev?.name ?? "unknown",
            inputSampleRateHz: inDev?.sampleRate ?? 0,
            steps: steps,
            solvedFilterCount: viewModel.activeProfile?.presets.count ?? 0,
            measuredPointCount: viewModel.activeProfile?.measurements.count ?? 0,
            verificationSummary: nil,
            tapNonZeroBuffers: 0,
            tapFormatErrorCount: 0,
            tapOutputPeak: 0,
            failureReason: failureReason
        )
    }

    private static func maxCurveDiffLowBand(_ lhs: FrequencyResponseCurve, _ rhs: FrequencyResponseCurve) -> Double {
        let grid = Deconvolver.canonicalFrequencyGrid(count: 96, minHz: 25.0, maxHz: 300.0)
        var maxDiff = 0.0
        for f in grid {
            let a = lhs.magnitudeDB(at: f) ?? 0.0
            let b = rhs.magnitudeDB(at: f) ?? 0.0
            maxDiff = max(maxDiff, abs(a - b))
        }
        return maxDiff
    }

    // MARK: - Helpers

    private static func waitUntil(timeout: Double, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        while CFAbsoluteTimeGetCurrent() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return condition()
    }

    private static func captureWindowPNG(window: NSWindow, to path: String) -> Bool {
        guard let contentView = window.contentView else { return false }
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bounds = contentView.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
        contentView.cacheDisplay(in: bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return false }
        do {
            try pngData.write(to: URL(fileURLWithPath: path))
            return pngData.count > 4096
        } catch {
            return false
        }
    }

    private static func axCopy(_ elem: AXUIElement, _ attr: String) -> AnyObject? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private static func axCollectText(_ elem: AXUIElement, depth: Int = 0) -> String {
        guard depth < 6 else { return "" }
        var parts: [String] = []
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute] {
            if let s = axCopy(elem, a) as? String, !s.isEmpty { parts.append(s) }
        }
        if let kids = axCopy(elem, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids {
                let sub = axCollectText(k, depth: depth + 1)
                if !sub.isEmpty { parts.append(sub) }
            }
        }
        return parts.joined(separator: " ")
    }

    private static func dumpAllWindowText() -> String {
        let appElem = AXUIElementCreateApplication(getpid())
        guard let wins = axCopy(appElem, kAXWindowsAttribute) as? [AXUIElement] else { return "" }
        return wins.map { axCollectText($0, depth: 0) }.joined(separator: "\n")
    }

    private static func pressButton(in window: NSWindow, matchingAny targets: [String]) -> Bool {
        window.contentView?.layoutSubtreeIfNeeded()
        let appElem = AXUIElementCreateApplication(getpid())
        guard let wins = axCopy(appElem, kAXWindowsAttribute) as? [AXUIElement] else { return false }
        var queue: [AXUIElement] = wins

        while !queue.isEmpty {
            let el = queue.removeFirst()
            let role = (axCopy(el, kAXRoleAttribute) as? String) ?? ""
            if role == kAXButtonRole || role == kAXRadioButtonRole || role == kAXCheckBoxRole || role == kAXDisclosureTriangleRole {
                let enabled = (axCopy(el, kAXEnabledAttribute) as? Bool) ?? true
                var text = axCollectText(el)
                if text.isEmpty, role == kAXDisclosureTriangleRole, let parent = axCopy(el, kAXParentAttribute) {
                    text = axCollectText(parent as! AXUIElement, depth: 3)
                }
                if enabled, targets.contains(where: { !$0.isEmpty && text.contains($0) }) {
                    if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
            if let kids = axCopy(el, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: kids)
            }
        }
        return false
    }
}
