import AcousticDSP
import AppKit
import AudioEngine
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Guided 4-stage acoustic calibration wizard (S3) with phone-mic-first priority and closed-loop verification.
public struct WizardView: View {
    @ObservedObject var viewModel: AppViewModel
    let step: WizardStep
    let issue: AudioEnvironmentIssue?

    public init(viewModel: AppViewModel, step: WizardStep, issue: AudioEnvironmentIssue?) {
        self.viewModel = viewModel
        self.step = step
        self.issue = issue
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            wizardTopBar
            stepProgressBar

            Group {
                switch step {
                case .selectMic: selectMicStage
                case .environmentCheck: environmentCheckStage
                case .measuringPoint(let position): measuringPointStage(position: position)
                case .closedLoopVerifying(let round): closedLoopVerifyStage(round: round)
                case .completed: closedLoopVerifyStage(round: 2)
                }
            }

            if let issue { issueRecoveryCard(issue) }
            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(DesignTokens.snappyAnimation, value: step)
        .animation(DesignTokens.snappyAnimation, value: viewModel.selectedMicSource)
    }

    // MARK: - Header & 4-Step Progress

    private var wizardTopBar: some View {
        HStack {
            Text("一键房间声学校准").font(DesignTokens.fontCardTitle).foregroundStyle(DesignTokens.textPrimary)
            Spacer()
            Button { Task { await viewModel.cancelWizard() } } label: {
                Text("取消")
                    .font(DesignTokens.fontBodyMedium)
                    .foregroundStyle(DesignTokens.textSecondary)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.surfaceControl))
            }
            .buttonStyle(.plain)
        }
    }

    private var activeStageIndex: Int {
        switch step {
        case .selectMic, .environmentCheck: return 0
        case .measuringPoint: return 1
        case .closedLoopVerifying: return 2
        case .completed: return 3
        }
    }

    private var stepProgressBar: some View {
        let labels = ["① 准备", "② 测音", "③ 自动验证", "④ 试听"]
        return HStack(spacing: 8) {
            ForEach(Array(labels.enumerated()), id: \.offset) { idx, label in
                let isActive = idx == activeStageIndex
                let isDone = idx < activeStageIndex
                HStack(spacing: 4) {
                    if isDone {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(DesignTokens.accentCalibrated)
                    }
                    Text(label)
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(isActive || isDone ? DesignTokens.accentCalibrated : DesignTokens.textSecondary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                        .fill(isActive ? DesignTokens.accentCalibrated.opacity(0.14) : DesignTokens.surfaceControl.opacity(0.6))
                )
            }
        }
    }

    // MARK: - Stage 0: Mic Selection

    private var selectMicStage: some View {
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            VStack(alignment: .leading, spacing: 4) {
                Text("选择用来听取房间声音的麦克风").font(DesignTokens.fontPageTitle).foregroundStyle(DesignTokens.textPrimary)
                Text("优先使用手机放在平时听歌的位置测音，效果最贴近你的真实听感。").font(DesignTokens.fontBody).foregroundStyle(DesignTokens.textSecondary)
            }

            if viewModel.selectedMicSource == .lanPhoneWeb { lanQRCodeCard } else { directMicCard }

            HStack(spacing: 8) {
                micOptionPill(kind: .continuityCamera, title: "iPhone 连续互通麦", icon: "iphone")
                micOptionPill(kind: .lanPhoneWeb, title: "手机扫码网页麦", icon: "qrcode")
                micOptionPill(kind: .builtInMac, title: "Mac 麦克风", icon: "laptopcomputer")
            }

            let isLanDisconnected = viewModel.selectedMicSource == .lanPhoneWeb
                && !(viewModel.lanSessionInfo?.isClientConnected ?? false)
                && viewModel.launchConfig.state == nil
            let isMacMicUnauthorized = viewModel.selectedMicSource != .lanPhoneWeb
                && !viewModel.microphoneGranted
                && viewModel.launchConfig.state == nil

            if isMacMicUnauthorized {
                HStack(spacing: 8) {
                    Image(systemName: "mic.slash.fill").foregroundStyle(DesignTokens.statusWarning)
                    Text("尚未开启 Mac 麦克风权限，请先授权或改用手机扫码收音。")
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    Button {
                        if viewModel.microphonePermissionState == .denied {
                            viewModel.openMicrophoneSystemSettings()
                        } else {
                            Task { await viewModel.requestMicrophonePermission() }
                        }
                    } label: {
                        Text(viewModel.microphonePermissionState == .denied ? "打开麦克风设置" : "去开启麦克风权限")
                            .font(DesignTokens.fontCaptionMedium)
                            .foregroundStyle(DesignTokens.accentCalibrated)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.statusWarning.opacity(0.10)))
            }

            Button { Task { await viewModel.beginEnvironmentCheck() } } label: {
                Text(
                    isLanDisconnected
                        ? "请先用手机扫码并点击开启收音"
                        : (viewModel.selectedMicSource == .lanPhoneWeb ? "手机已开启收音，开始体检" : "开始安静度与音量体检")
                )
                    .font(DesignTokens.fontBodySemibold)
                    .frame(maxWidth: .infinity).frame(height: DesignTokens.primaryButtonHeight)
                    .foregroundStyle(Color.white)
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                            .fill(isLanDisconnected ? DesignTokens.accentCalibrated.opacity(0.45) : DesignTokens.accentCalibrated)
                    )
            }
            .buttonStyle(.plain)
            .disabled(isLanDisconnected)
        }
    }

    private var lanQRCodeCard: some View {
        HStack(alignment: .center, spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white)
                    .frame(
                        width: DesignTokens.qrCodeSize + DesignTokens.qrQuietZonePadding * 2,
                        height: DesignTokens.qrCodeSize + DesignTokens.qrQuietZonePadding * 2
                    )
                if let urlString = viewModel.lanSessionInfo?.url.absoluteString,
                   let qrImage = makeQRCodeImage(from: urlString) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: DesignTokens.qrCodeSize, height: DesignTokens.qrCodeSize)
                } else {
                    ProgressView()
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignTokens.strokeSubtle, lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "qrcode.viewfinder").foregroundStyle(DesignTokens.accentCalibrated)
                    Text("手机扫码收音（支持 iOS / 安卓）").font(DesignTokens.fontCardTitle).foregroundStyle(DesignTokens.textPrimary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    qrInstructionRow(num: "1", text: "确保手机与这台 Mac 连在同一个 Wi-Fi。")
                    qrInstructionRow(num: "2", text: "用手机自带相机扫码，并用 Safari / Chrome 打开。")
                    qrInstructionRow(num: "3", text: "若页面提示本地证书确认，点「高级 › 继续访问」并开启收音即可。")
                }
                let connected = viewModel.lanSessionInfo?.isClientConnected ?? false
                HStack(spacing: 6) {
                    Circle().fill(connected ? DesignTokens.accentCalibrated : DesignTokens.statusWarning).frame(width: 8, height: 8)
                    Text(connected ? "手机已连接，随时可开始" : "等待手机扫码连接…")
                        .font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textSecondary)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .a3Card()
    }

    private func qrInstructionRow(num: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(num).font(DesignTokens.fontCaptionMedium).monospacedDigit()
                .foregroundStyle(DesignTokens.accentCalibrated)
                .frame(width: 18, height: 18)
                .background(Circle().fill(DesignTokens.accentCalibrated.opacity(0.14)))
            Text(text).font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var directMicCard: some View {
        let isIPhone = viewModel.selectedMicSource == .continuityCamera
        let isUSB = viewModel.selectedMicSource == .usbMeasurement
        let title = isIPhone ? "已发现你的 iPhone 麦克风（推荐）" : (isUSB ? "已发现外接 USB 麦克风" : "使用 Mac 内置麦克风")
        let subtitle = isIPhone
            ? "直接拿起手机放在平时听歌的位置就能测音，准确度最高。"
            : (isUSB ? "请将外接麦克风摆放在平时听歌的耳朵高度。" : "建议把电脑放在你常坐的位置附近，屏幕完全打开。")
        let icon = isIPhone ? "iphone.radiowaves.left.and.right" : (isUSB ? "mic.badge.plus" : "laptopcomputer")

        return HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignTokens.accentCalibrated.opacity(0.14)).frame(width: 48, height: 48)
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(DesignTokens.accentCalibrated)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(DesignTokens.fontCardTitle).foregroundStyle(DesignTokens.textPrimary)
                Text(subtitle).font(DesignTokens.fontBody).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .a3Card(borderColor: DesignTokens.accentCalibrated.opacity(0.45), borderWidth: 1.0)
    }

    private func micOptionPill(kind: MicSourceKind, title: String, icon: String) -> some View {
        let selected = viewModel.selectedMicSource == kind
        return Button { Task { await viewModel.selectMicSource(kind) } } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11.5))
                Text(title).font(DesignTokens.fontCaptionMedium).lineLimit(1)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .foregroundStyle(selected ? DesignTokens.accentCalibrated : DesignTokens.textSecondary)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                    .fill(selected ? DesignTokens.accentCalibrated.opacity(0.14) : DesignTokens.surfaceControl)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Stage 1: Quietness & Volume Check

    private var environmentCheckStage: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("环境安静度与音量体检").font(DesignTokens.fontPageTitle).foregroundStyle(DesignTokens.textPrimary)
                Text("请保持房间短暂安静，软件会自动检测环境底噪并播放 1 秒温和定位音。").font(DesignTokens.fontBody).foregroundStyle(DesignTokens.textSecondary)
            }
            if issue == nil {
                VStack(spacing: 14) {
                    HStack {
                        ProgressView(value: viewModel.wizardProgress).tint(DesignTokens.accentCalibrated)
                        Text("\(Int(viewModel.wizardProgress * 100))%").font(DesignTokens.fontCaptionMedium).monospacedDigit()
                            .foregroundStyle(DesignTokens.textSecondary).frame(width: 38, alignment: .trailing)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "waveform").foregroundStyle(DesignTokens.accentCalibrated)
                        Text(viewModel.wizardStatusText.isEmpty ? "正在听取房间环境声音…" : viewModel.wizardStatusText)
                            .font(DesignTokens.fontBody).foregroundStyle(DesignTokens.textPrimary)
                        Spacer()
                    }
                }
                .a3Card()
            }
        }
    }

    // MARK: - Stage 2: 3-Point Spatial Sweep (30 cm)

    private func measuringPointStage(position: MeasurementPosition) -> some View {
        let indexNum = position == .center ? 1 : (position == .left ? 2 : 3)
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("第 \(indexNum)/3 处测音：\(position.displayName)").font(DesignTokens.fontPageTitle).monospacedDigit().foregroundStyle(DesignTokens.textPrimary)
                Text(position.guidanceText).font(DesignTokens.fontBody).foregroundStyle(DesignTokens.textSecondary)
            }
            threePointDiagram(activePosition: position).frame(maxWidth: .infinity).a3Card()

            Button { Task { await viewModel.measureCurrentPoint() } } label: {
                HStack(spacing: 8) {
                    if viewModel.isWizardBusy {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("正在听取声音… 请保持安静")
                    } else {
                        Image(systemName: "play.circle.fill")
                        Text("准备好了，开始第 \(indexNum) 处测音")
                    }
                }
                .font(DesignTokens.fontBodySemibold)
                .frame(maxWidth: .infinity).frame(height: DesignTokens.primaryButtonHeight)
                .foregroundStyle(Color.white)
                .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous).fill(DesignTokens.accentCalibrated))
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isWizardBusy)
        }
    }

    private func threePointDiagram(activePosition: MeasurementPosition) -> some View {
        let completedSet = Set(viewModel.completedPoints.map(\.position))
        return VStack(spacing: 10) {
            Canvas { context, size in
                let barRect = CGRect(x: (size.width - 150) * 0.5, y: 12, width: 150, height: 16)
                context.fill(Path(roundedRect: barRect, cornerRadius: 8), with: .color(DesignTokens.textPrimary.opacity(0.18)))

                let spotY: CGFloat = 78
                var guide = Path()
                guide.move(to: CGPoint(x: size.width * 0.25, y: spotY))
                guide.addLine(to: CGPoint(x: size.width * 0.75, y: spotY))
                context.stroke(guide, with: .color(DesignTokens.strokeSubtle), style: StrokeStyle(lineWidth: 1.0, dash: [4, 4]))

                for (pos, x) in [(MeasurementPosition.left, size.width * 0.25), (.center, size.width * 0.50), (.right, size.width * 0.75)] {
                    let isCurrent = pos == activePosition
                    let isDone = completedSet.contains(pos)
                    if isCurrent {
                        context.fill(Path(ellipseIn: CGRect(x: x - 18, y: spotY - 18, width: 36, height: 36)), with: .color(DesignTokens.accentCalibrated.opacity(0.18)))
                    }
                    let fill: Color = (isCurrent || isDone) ? DesignTokens.accentCalibrated : DesignTokens.surfaceControl
                    context.fill(Path(ellipseIn: CGRect(x: x - 10, y: spotY - 10, width: 20, height: 20)), with: .color(fill))
                }
            }
            .frame(height: 108)

            HStack {
                Text("左偏 30 厘米").frame(maxWidth: .infinity)
                Text("正中听音位").frame(maxWidth: .infinity)
                Text("右偏 30 厘米").frame(maxWidth: .infinity)
            }
            .font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
        }
    }

    // MARK: - Stage 3: Closed-Loop Live Verification & Refinement

    private func closedLoopVerifyStage(round: Int) -> some View {
        let fallback = A3SampleAcousticFixtures.makeSampleProfile().verificationReport
        let before = viewModel.previewBeforeCurve ?? fallback.H_A_avg
        let after = viewModel.previewAfterCurve ?? fallback.H_B_est

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("正在开启校准并实测验证效果").font(DesignTokens.fontPageTitle).foregroundStyle(DesignTokens.textPrimary)
                Text("软件已临时开启实时校准，正在重新听取音箱真实声音并自动微调。").font(DesignTokens.fontBody).foregroundStyle(DesignTokens.textSecondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                verifyChecklistRow(icon: "checkmark.circle.fill", muted: false, title: "① 分析房间低频轰头区", subtitle: "发现 \(viewModel.detectedPeakCount) 处明显的桌面低频共振")
                verifyChecklistRow(icon: "dot.radiowaves.left.and.right", muted: false, title: "② 开启实时校准，播放验证音实测真实效果", subtitle: viewModel.wizardStatusText.isEmpty ? "请保持手机在正中位置不动（约 4 秒）" : viewModel.wizardStatusText)
                verifyChecklistRow(icon: round > 1 ? "dot.radiowaves.left.and.right" : "circle", muted: round <= 1, title: "③ 根据实测结果自动微调细节", subtitle: round > 1 ? "正在进行第 \(round) 轮细节微调…" : "等待复测完成后自动收敛微调")
                Divider()
                HStack {
                    Text("实时对比预览").font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    legendDot(color: DesignTokens.accentBefore, text: "校准前实测")
                    legendDot(color: DesignTokens.accentCalibrated, text: "校准后实测")
                }
                FrequencyCurveView(beforeCurve: before, afterCurve: after, height: 112, showZoneLabels: true)
            }
            .a3Card()
        }
    }

    private func verifyChecklistRow(icon: String, muted: Bool, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.system(size: 16)).frame(width: 20)
                .foregroundStyle(muted ? DesignTokens.textSecondary.opacity(0.5) : DesignTokens.accentCalibrated)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DesignTokens.fontBodySemibold).foregroundStyle(muted ? DesignTokens.textSecondary : DesignTokens.textPrimary)
                Text(subtitle).font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
            }
            Spacer()
        }
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
        }
    }

    // MARK: - Inline Issue Recovery Card

    private func issueRecoveryCard(_ issue: AudioEnvironmentIssue) -> some View {
        let (title, message, buttonTitle): (String, String, String) = {
            switch issue {
            case .tooNoisy: return ("环境现在有点吵", "空调、风扇或人声会影响准确度，稍微安静 5 秒后再试。", "重新检测安静度")
            case .micSilent: return ("暂时没有听到麦克风声音", "请检查麦克风是否静音，或改用手机扫码收音。", "重新检测")
            case .outputNotReady: return ("音箱音频输出未就绪", "可能是音箱静音、被独占或系统声音权限尚未勾选。", "重试体检")
            case .volumeTooLow: return ("音箱声音太小", "麦克风听不太清，请把音箱音量调到平时看电影或听歌的正常大小。", "调好了，再试一次")
            case .volumeTooLoud: return ("声音稍微有点大", "麦克风听着发闷，请把音箱音量稍微调小一格。", "调好了，再试一次")
            case .phoneDisconnected: return ("手机连接断开了", "可能是息屏或切到了后台，请重新点亮手机页面或重新扫码。", "重新连接")
            case .sweepFailed: return ("刚才测音有突发杂音", "如关门或咳嗽会干扰测音，我们只重测这一处就好，前面的进度已保留。", "重测这一处")
            case .loopbackMismatch: return ("复测未检测到校准生效", "可能是输出设备中途切换或系统声音权限尚未勾选。", "重新验证")
            }
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 18)).foregroundStyle(DesignTokens.statusWarning)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(DesignTokens.fontBodySemibold).foregroundStyle(DesignTokens.textPrimary)
                    Text((viewModel.lastAudioErrorMessage?.isEmpty == false ? viewModel.lastAudioErrorMessage! : message))
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    Task {
                        switch step {
                        case .environmentCheck: await viewModel.beginEnvironmentCheck()
                        case .measuringPoint: await viewModel.measureCurrentPoint()
                        case .closedLoopVerifying: await viewModel.runClosedLoopVerification()
                        default: break
                        }
                    }
                } label: {
                    Text(buttonTitle).font(DesignTokens.fontCaptionMedium).foregroundStyle(Color.white)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.statusWarning))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await viewModel.returnToSelectMic() }
                } label: {
                    Text("返回重选麦克风").font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textPrimary)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.surfaceControl))
                }
                .buttonStyle(.plain)

                if issue == .outputNotReady || issue == .loopbackMismatch {
                    Button {
                        viewModel.openAudioCaptureSystemSettings()
                    } label: {
                        Text("打开系统声音设置").font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textSecondary)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.surfaceControl))
                    }
                    .buttonStyle(.plain)
                } else if issue == .micSilent && viewModel.microphonePermissionState == .denied {
                    Button {
                        viewModel.openMicrophoneSystemSettings()
                    } label: {
                        Text("打开麦克风设置").font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textSecondary)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.surfaceControl))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()
            }
        }
        .a3Card(borderColor: DesignTokens.statusWarning.opacity(0.6), borderWidth: 1.0)
    }

    private func makeQRCodeImage(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "Q"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: DesignTokens.qrCodeSize, height: DesignTokens.qrCodeSize))
    }
}
