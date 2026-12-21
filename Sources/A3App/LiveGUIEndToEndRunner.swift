import ApplicationServices
import AcousticDSP
import AppKit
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

    static func run(window: NSWindow, viewModel: AppViewModel, outputDir: String) {
        Task { @MainActor in
            let report = await executeFlow(window: window, viewModel: viewModel, outputDir: outputDir)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report) {
                let jsonURL = URL(fileURLWithPath: outputDir).appendingPathComponent("live-gui-e2e-report.json")
                try? data.write(to: jsonURL)
                if let text = String(data: data, encoding: .utf8) {
                    print(text)
                    fflush(stdout)
                }
            }
            await viewModel.restoreOriginalSound()
            try? await Task.sleep(for: .milliseconds(300))
            exit(report.overallPassed ? 0 : 1)
        }
    }

    private static func executeFlow(window: NSWindow, viewModel: AppViewModel, outputDir: String) async -> LiveGUIEndToEndReport {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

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

        // Wait for initial SwiftUI layout & device discovery
        let tLaunch = CFAbsoluteTimeGetCurrent()
        try? await Task.sleep(for: .milliseconds(900))
        let outDev = viewModel.currentOutputDevice
        let inDev = viewModel.availableInputDevices.first(where: { $0.isDefault }) ?? viewModel.availableInputDevices.first
        recordStep(
            name: "01_launch_real_window",
            button: nil,
            file: "01_initial_window.png",
            t0: tLaunch,
            passed: window.isVisible && window.frame.width >= 400,
            detail: "Real NSWindow visible (\(Int(window.frame.width))x\(Int(window.frame.height))), state=\(viewModel.appState)"
        )

        // If on onboarding screen, click the real "去授权" buttons (audio capture + microphone) and "下一步" if needed
        if case .onboardingPermissions = viewModel.appState {
            let tOnb = CFAbsoluteTimeGetCurrent()
            var pressedLabels: [String] = []
            for _ in 0..<3 {
                if case .onboardingPermissions = viewModel.appState {
                    if pressButton(in: window, matchingAny: ["去授权"]) {
                        pressedLabels.append("去授权")
                        try? await Task.sleep(for: .milliseconds(900))
                    } else if pressButton(in: window, matchingAny: ["下一步"]) {
                        pressedLabels.append("下一步")
                        try? await Task.sleep(for: .milliseconds(700))
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            let leftOnboarding = await waitUntil(timeout: 5.0) {
                if case .onboardingPermissions = viewModel.appState { return false }
                return true
            }
            try? await Task.sleep(for: .milliseconds(400))
            recordStep(
                name: "01b_onboarding_permissions",
                button: pressedLabels.joined(separator: " -> "),
                file: "01b_after_onboarding.png",
                t0: tOnb,
                passed: !pressedLabels.isEmpty && leftOnboarding,
                detail: "pressed=\(pressedLabels), audioGranted=\(viewModel.audioCaptureGranted), micGranted=\(viewModel.microphoneGranted), newState=\(viewModel.appState)"
            )
        }

        if case .onboardingPermissions = viewModel.appState {
            return LiveGUIEndToEndReport(
                timestamp: iso, overallPassed: false,
                outputDevice: outDev?.name ?? "unknown", outputSampleRateHz: outDev?.sampleRate ?? 0,
                inputDevice: inDev?.name ?? "unknown", inputSampleRateHz: inDev?.sampleRate ?? 0,
                steps: steps, solvedFilterCount: 0, measuredPointCount: 0,
                verificationSummary: dumpAXTree(in: window),
                tapNonZeroBuffers: 0, tapFormatErrorCount: 0, tapOutputPeak: 0,
                failureReason: failureReason
            )
        }

        // Step 2: Enter calibration wizard by clicking "开始一键校准" or "重新校准" 
        let tStartWiz = CFAbsoluteTimeGetCurrent()
        let startBtn = pressButton(in: window, matchingAny: ["开始一键校准", "重新校准"])
        let enteredSelectMic = await waitUntil(timeout: 5.0) {
            if case .wizard(step: .selectMic, _) = viewModel.appState { return true }
            return false
        }
        try? await Task.sleep(for: .milliseconds(400))
        // Click "Mac 麦克风"
        let selectedMacMic = pressButton(in: window, matchingAny: ["Mac 麦克风"])
        try? await Task.sleep(for: .milliseconds(500))
        recordStep(
            name: "02_wizard_select_mac_mic",
            button: "开始一键校准/重新校准 -> Mac 麦克风",
            file: "02_wizard_select_mic.png",
            t0: tStartWiz,
            passed: startBtn && enteredSelectMic && selectedMacMic && viewModel.selectedMicSource == .builtInMac,
            detail: "startBtn=\(startBtn), enteredSelectMic=\(enteredSelectMic), selectedMacMic=\(selectedMacMic), mic=\(viewModel.selectedMicSource)"
        )

        // Step 3: Click "开始安静度与音量体检" (real audible pink noise + real mic capture)
        let tEnv = CFAbsoluteTimeGetCurrent()
        let pressedEnv = pressButton(in: window, matchingAny: ["开始安静度与音量体检", "手机已开启收音，开始体检"])
        let reachedCenter = await waitUntil(timeout: 15.0) {
            if case .wizard(step: .measuringPoint(.center), _) = viewModel.appState { return true }
            return false
        }
        try? await Task.sleep(for: .milliseconds(500))
        recordStep(
            name: "03_environment_check_live_audio",
            button: "开始安静度与音量体检",
            file: "03_wizard_env_check_passed.png",
            t0: tEnv,
            passed: pressedEnv && reachedCenter,
            detail: "pressed=\(pressedEnv), reachedCenter=\(reachedCenter), status=\(viewModel.wizardStatusText)"
        )

        // Step 4: Measure Point 1 (Center) — real 4.45s log sweep playback + air capture
        let tP1 = CFAbsoluteTimeGetCurrent()
        let pressedP1 = pressButton(in: window, matchingAny: ["准备好了，开始第 1 处测音"])
        let reachedLeft = await waitUntil(timeout: 25.0) {
            if case .wizard(step: .measuringPoint(.left), _) = viewModel.appState { return true }
            if case .wizard(step: .measuringPoint(.center), issue: .some(_)) = viewModel.appState { return true }
            return false
        }
        let p1OK: Bool
        if case .wizard(step: .measuringPoint(.left), _) = viewModel.appState { p1OK = true } else { p1OK = false }
        try? await Task.sleep(for: .milliseconds(400))
        recordStep(
            name: "04_measure_point1_center",
            button: "准备好了，开始第 1 处测音",
            file: "04_wizard_after_point1.png",
            t0: tP1,
            passed: pressedP1 && reachedLeft && p1OK,
            detail: "pressed=\(pressedP1), completedPoints=\(viewModel.completedPoints.count), status=\(viewModel.wizardStatusText)"
        )

        // Step 5: Measure Point 2 (Left) — real 4.45s log sweep playback + air capture
        let tP2 = CFAbsoluteTimeGetCurrent()
        let pressedP2 = p1OK ? pressButton(in: window, matchingAny: ["准备好了，开始第 2 处测音"]) : false
        let reachedRight = pressedP2 ? await waitUntil(timeout: 25.0) {
            if case .wizard(step: .measuringPoint(.right), _) = viewModel.appState { return true }
            if case .wizard(step: .measuringPoint(.left), issue: .some(_)) = viewModel.appState { return true }
            return false
        } : false
        let p2OK: Bool
        if case .wizard(step: .measuringPoint(.right), _) = viewModel.appState { p2OK = true } else { p2OK = false }
        try? await Task.sleep(for: .milliseconds(400))
        recordStep(
            name: "05_measure_point2_left",
            button: "准备好了，开始第 2 处测音",
            file: "05_wizard_after_point2.png",
            t0: tP2,
            passed: pressedP2 && reachedRight && p2OK,
            detail: "pressed=\(pressedP2), completedPoints=\(viewModel.completedPoints.count), status=\(viewModel.wizardStatusText)"
        )

        // Step 6: Measure Point 3 (Right) -> Real PEQ Solve -> Real Closed-Loop Verification -> Active A/B Workspace
        let tP3 = CFAbsoluteTimeGetCurrent()
        let pressedP3 = p2OK ? pressButton(in: window, matchingAny: ["准备好了，开始第 3 处测音"]) : false
        let reachedAB = pressedP3 ? await waitUntil(timeout: 45.0) {
            if case .activeABPreview = viewModel.appState { return true }
            if case .wizard(step: .completed, _) = viewModel.appState { return true }
            return false
        } : false
        try? await Task.sleep(for: .milliseconds(700))
        let inAB: Bool
        if case .activeABPreview = viewModel.appState { inAB = true } else { inAB = false }
        recordStep(
            name: "06_measure_point3_solve_and_verify",
            button: "准备好了，开始第 3 处测音",
            file: "06_ab_workspace_calibrated.png",
            t0: tP3,
            passed: pressedP3 && reachedAB && inAB && viewModel.activeProfile != nil,
            detail: "pressed=\(pressedP3), reachedAB=\(inAB), filters=\(viewModel.activeProfile?.presets.count ?? 0), status=\(viewModel.wizardStatusText)"
        )

        // Step 7: In A/B Workspace, click real "试听参考曲" play button (calibrated B state)
        var tapNonZero = 0
        var tapErrors = 0
        var tapPeak: Float = 0
        let tPlayB = CFAbsoluteTimeGetCurrent()
        let pressedPlay = inAB ? pressButton(in: window, matchingAny: ["试听参考曲", "播放", "play.fill"]) : false
        try? await Task.sleep(for: .milliseconds(1600))
        let isPlayingB = viewModel.isPlayingReferenceTrack && viewModel.isCalibratedB
        let snapB = (viewModel.dspController as? RealtimeDSPEngine)?.readRawTelemetry()
        tapNonZero = max(tapNonZero, Int(snapB?.nonZeroBuffers ?? 0))
        tapErrors = max(tapErrors, Int(snapB?.formatErrorCount ?? 0))
        tapPeak = max(tapPeak, snapB?.outputPeak ?? 0)
        recordStep(
            name: "07_ab_play_reference_calibrated_B",
            button: "试听参考曲",
            file: "07_ab_playing_calibrated_B.png",
            t0: tPlayB,
            passed: pressedPlay && isPlayingB,
            detail: "pressedPlay=\(pressedPlay), isPlaying=\(viewModel.isPlayingReferenceTrack), isB=\(viewModel.isCalibratedB), tapPeak=\(String(format: "%.3f", (snapB?.outputPeak ?? 0)))"
        )

        // Step 8: While playing, click real "原声" button (A state), then switch back to "已校准" (B state), then stop
        let tSwitchA = CFAbsoluteTimeGetCurrent()
        let pressedA = inAB ? pressButton(in: window, matchingAny: ["原声"]) : false
        try? await Task.sleep(for: .milliseconds(1400))
        let isPlayingA = viewModel.isPlayingReferenceTrack && !viewModel.isCalibratedB
        let snapA = (viewModel.dspController as? RealtimeDSPEngine)?.readRawTelemetry()
        tapNonZero = max(tapNonZero, Int(snapA?.nonZeroBuffers ?? 0))
        tapErrors = max(tapErrors, Int(snapA?.formatErrorCount ?? 0))
        tapPeak = max(tapPeak, snapA?.outputPeak ?? 0)
        recordStep(
            name: "08_ab_switch_to_original_A",
            button: "原声",
            file: "08_ab_playing_original_A.png",
            t0: tSwitchA,
            passed: pressedA && isPlayingA,
            detail: "pressedA=\(pressedA), isPlaying=\(viewModel.isPlayingReferenceTrack), isB=\(viewModel.isCalibratedB), tapNonZero=\(tapNonZero)"
        )

        // Switch back to B & stop reference track cleanly
        _ = pressButton(in: window, matchingAny: ["已校准"])
        try? await Task.sleep(for: .milliseconds(400))
        if viewModel.isPlayingReferenceTrack {
            _ = pressButton(in: window, matchingAny: ["试听参考曲", "暂停", "pause.fill"])
        }

        let allPassed = steps.allSatisfy(\.passed) && tapErrors == 0 && tapNonZero > 0
        let verSummary: String?
        if let v = viewModel.activeProfile?.verificationReport {
            verSummary = "peakReduction=\(String(format: "%.2f", v.effectivePeakReductionDB))dB, smoothness=\(v.smoothnessImprovementPercent)%, primaryPeakHz=\(String(format: "%.1f", v.primaryPeakFrequencyHz))"
        } else {
            verSummary = nil
        }

        return LiveGUIEndToEndReport(
            timestamp: iso,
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
            failureReason: allPassed ? nil : (failureReason ?? "tapNonZero=\(tapNonZero), tapErrors=\(tapErrors)")
        )
    }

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

    private static func dumpAXTree(in window: NSWindow) -> String {
        let appElem = AXUIElementCreateApplication(getpid())
        var lines: [String] = []
        var stack: [(AXUIElement, Int)] = []
        if let wins = axCopy(appElem, kAXWindowsAttribute) as? [AXUIElement] {
            for w in wins { stack.append((w, 0)) }
        } else {
            return "AXWindows=nil (pid=\(getpid()))"
        }
        while !stack.isEmpty && lines.count < 80 {
            let (el, d) = stack.removeFirst()
            let role = (axCopy(el, kAXRoleAttribute) as? String) ?? "?"
            let title = (axCopy(el, kAXTitleAttribute) as? String) ?? ""
            let desc = (axCopy(el, kAXDescriptionAttribute) as? String) ?? ""
            let val = (axCopy(el, kAXValueAttribute) as? String) ?? ""
            let kids = (axCopy(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            lines.append("\(String(repeating: "  ", count: min(d, 6)))\(role) title=\(title) desc=\(desc) val=\(val) kids=\(kids.count)")
            for k in kids.reversed() { stack.insert((k, d + 1), at: 0) }
        }
        return lines.joined(separator: "\n")
    }

    private static func pressButton(in window: NSWindow, matchingAny targets: [String]) -> Bool {
        window.contentView?.layoutSubtreeIfNeeded()
        let appElem = AXUIElementCreateApplication(getpid())
        guard let wins = axCopy(appElem, kAXWindowsAttribute) as? [AXUIElement] else { return false }
        var queue: [AXUIElement] = wins

        while !queue.isEmpty {
            let el = queue.removeFirst()
            let role = (axCopy(el, kAXRoleAttribute) as? String) ?? ""
            if role == kAXButtonRole || role == kAXRadioButtonRole || role == kAXCheckBoxRole {
                let enabled = (axCopy(el, kAXEnabledAttribute) as? Bool) ?? true
                let text = axCollectText(el)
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
