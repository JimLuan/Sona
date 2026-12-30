import AcousticDSP
import AudioEngine
import SwiftUI

/// Main workspace view rendering S1 (empty), S2 (disconnected), S4 (active A/B), and S5 (bypassed).
public struct ABWorkspaceView: View {
    @ObservedObject var viewModel: AppViewModel

    public init(viewModel: AppViewModel) { self.viewModel = viewModel }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            topStatusBar
            switch viewModel.appState {
            case .emptyUncalibrated:
                emptyUncalibratedView
            case .deviceDisconnected(let boundName):
                deviceDisconnectedView(boundDeviceName: boundName)
            case .activeABPreview, .bypassedOriginal:
                activeABWorkspaceContent
            default:
                emptyUncalibratedView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(DesignTokens.snappyAnimation, value: viewModel.isCalibratedB)
        .animation(DesignTokens.snappyAnimation, value: viewModel.selectedIntensity)
        .animation(DesignTokens.snappyAnimation, value: viewModel.showProCurveDetails)
    }

    // MARK: - Top Status Bar (Sibling 28x28 Icon Buttons)

    private var topStatusBar: some View {
        HStack(spacing: 10) {
            deviceStatusCapsule
            Spacer(minLength: 8)
            headerIconButton(systemName: "gearshape", help: "音箱绑定与设置") { viewModel.showSettingsSheet = true }
            headerIconButton(systemName: "questionmark.circle", help: "帮助与权限检查") { viewModel.showHelpSheet = true }
        }
        .frame(height: 36)
    }

    private func headerIconButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(DesignTokens.textPrimary)
                .frame(width: DesignTokens.iconButtonSize, height: DesignTokens.iconButtonSize)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                        .fill(DesignTokens.surfaceControl)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var deviceStatusCapsule: some View {
        let (dotColor, labelText): (Color, String) = {
            switch viewModel.appState {
            case .activeABPreview(let isB, _):
                return isB
                    ? (DesignTokens.accentCalibrated, "\(viewModel.boundDeviceName) · 实时校准中")
                    : (DesignTokens.textSecondary, "\(viewModel.boundDeviceName) · 当前为原声")
            case .bypassedOriginal:
                return (DesignTokens.textSecondary, "\(viewModel.boundDeviceName) · 当前为原声")
            case .deviceDisconnected(let boundName):
                return (DesignTokens.statusWarning, "未检测到「\(boundName)」· 当前为系统原声")
            case .emptyUncalibrated:
                return (DesignTokens.textSecondary, "当前输出：\(viewModel.currentOutputDevice?.name ?? viewModel.boundDeviceName) · 未校准")
            default:
                return (DesignTokens.textSecondary, viewModel.boundDeviceName)
            }
        }()

        return HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 8, height: 8)
            Text(labelText).font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textPrimary).lineLimit(1)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Capsule().fill(DesignTokens.surfaceCard))
        .overlay(Capsule().strokeBorder(DesignTokens.strokeSubtle, lineWidth: 0.5))
    }

    // MARK: - S1 Empty Uncalibrated State

    private var emptyUncalibratedView: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 10)
            VStack(spacing: 16) {
                minimalistWaveHero.frame(height: 112)
                VStack(spacing: 8) {
                    Text("让你的音箱告别桌面嗡嗡声")
                        .font(DesignTokens.fontPageTitle)
                        .foregroundStyle(DesignTokens.textPrimary)
                        .multilineTextAlignment(.center)
                    Text("用手机在平时听歌的位置听 1 分钟，自动削平房间低频轰头，保留原本通透人声。")
                        .font(DesignTokens.fontBody)
                        .foregroundStyle(DesignTokens.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)

                Button { Task { await viewModel.startWizard() } } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.badge.magnifyingglass")
                        Text("开始一键校准")
                    }
                    .font(DesignTokens.fontBodySemibold)
                    .frame(maxWidth: .infinity)
                    .frame(height: DesignTokens.primaryButtonHeight)
                    .foregroundStyle(Color.white)
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                            .fill(DesignTokens.accentCalibrated)
                    )
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
                if !viewModel.savedProfiles.isEmpty {
                    Text("已保存 \(viewModel.savedProfiles.count) 台其他设备的校准档案，切回时将自动启用")
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                }
            }
            .a3Card(padding: 24)
            Spacer(minLength: 10)
            Text("零驱动 · 随时一键切回原声 · 仅在连接已校准音箱时生效")
                .font(DesignTokens.fontCaption)
                .foregroundStyle(DesignTokens.textSecondary)
        }
    }

    private var minimalistWaveHero: some View {
        Canvas { context, size in
            let midY = size.height * 0.56
            var beforePath = Path()
            var afterPath = Path()
            for i in 0...80 {
                let t = Double(i) / 80.0
                let x = 16 + CGFloat(t) * (size.width - 32)
                let yA = midY - CGFloat(34.0 * exp(-pow((t - 0.32) / 0.12, 2)) + 20.0 * exp(-pow((t - 0.56) / 0.10, 2)))
                let yB = midY - CGFloat(6.0 * exp(-pow((t - 0.32) / 0.14, 2)) + 4.0 * exp(-pow((t - 0.56) / 0.12, 2)))
                if i == 0 {
                    beforePath.move(to: CGPoint(x: x, y: yA))
                    afterPath.move(to: CGPoint(x: x, y: yB))
                } else {
                    beforePath.addLine(to: CGPoint(x: x, y: yA))
                    afterPath.addLine(to: CGPoint(x: x, y: yB))
                }
            }
            context.stroke(beforePath, with: .color(DesignTokens.accentBefore.opacity(0.75)), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [5, 4]))
            context.stroke(afterPath, with: .color(DesignTokens.accentCalibrated), style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignTokens.surfaceControl.opacity(0.45)))
    }

    // MARK: - S2 Device Disconnected Boundary State

    private func deviceDisconnectedView(boundDeviceName: String) -> some View {
        VStack(spacing: 18) {
            Spacer(minLength: 14)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(DesignTokens.statusWarning.opacity(0.15)).frame(width: 44, height: 44)
                        Image(systemName: "hifispeaker.fill").font(.system(size: 19)).foregroundStyle(DesignTokens.statusWarning)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("未连接到「\(boundDeviceName)」").font(DesignTokens.fontCardTitle).foregroundStyle(DesignTokens.textPrimary)
                        Text("当前输出：\(viewModel.currentOutputDevice?.name ?? "系统默认设备")").font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
                    }
                }
                Text("为避免影响耳机或其他扬声器听感，校准已自动暂停并切回原声。插回或切回「\(boundDeviceName)」后会自动恢复校准。")
                    .font(DesignTokens.fontBody)
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button { viewModel.showSettingsSheet = true } label: {
                        Text("切换绑定音箱")
                            .font(DesignTokens.fontBodySemibold)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .foregroundStyle(Color.white)
                            .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous).fill(DesignTokens.accentCalibrated))
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task {
                            await viewModel.refreshDevices()
                            await viewModel.reconcileActiveDeviceAndProfile()
                        }
                    } label: {
                        Text("重新检测")
                            .font(DesignTokens.fontBodyMedium)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .foregroundStyle(DesignTokens.textPrimary)
                            .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous).fill(DesignTokens.surfaceControl))
                    }
                    .buttonStyle(.plain)
                }
            }
            .a3Card(borderColor: DesignTokens.statusWarning.opacity(0.55), borderWidth: 1.0)
            Spacer(minLength: 14)
        }
    }

    // MARK: - S4 / S5 Active A/B Preview & Curve Card

    private var activeABWorkspaceContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
                        if viewModel.showFirstTimeBanner {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(DesignTokens.accentCalibrated)
                                Text("校准已生效！点击下方「已校准 / 原声」听听低频变化").font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textPrimary)
                                Spacer()
                                Button { viewModel.showFirstTimeBanner = false } label: {
                                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous).fill(DesignTokens.accentCalibrated.opacity(0.12)))
                        }

                        if let errMsg = viewModel.lastAudioErrorMessage, !errMsg.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(DesignTokens.statusWarning)
                                Text(errMsg).font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button { viewModel.lastAudioErrorMessage = nil } label: {
                                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous).fill(DesignTokens.statusWarning.opacity(0.10)))
                        }

                        heroABControlCard
                        measuredResultCurveCard
                    }
                    .padding(.bottom, 2)
                }
                .onChange(of: viewModel.showProCurveDetails) { _, expanded in
                    if expanded {
                        withAnimation(DesignTokens.snappyAnimation) {
                            proxy.scrollTo("proCurveDetails", anchor: .bottom)
                        }
                    }
                }
            }

            bottomActionBar
        }
    }

    private var heroABControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                abSegmentButton(title: "已校准", subtitle: "低频平顺", isSelected: viewModel.isCalibratedB, activeColor: DesignTokens.accentCalibrated) {
                    Task { await viewModel.setABModeAsync(calibratedB: true) }
                }
                abSegmentButton(title: "原声", subtitle: "未处理直出", isSelected: !viewModel.isCalibratedB, activeColor: DesignTokens.textPrimary.opacity(0.16)) {
                    Task { await viewModel.setABModeAsync(calibratedB: false) }
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius + 2, style: .continuous).fill(DesignTokens.surfaceControl))

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ForEach(CalibrationIntensity.allCases, id: \.self) { tier in
                        let isSelected = viewModel.selectedIntensity == tier
                        Button { viewModel.setIntensity(tier) } label: {
                            Text(tier == .standard ? "标准（推荐）" : tier.displayName)
                                .font(DesignTokens.fontCaptionMedium)
                                .frame(maxWidth: .infinity).frame(height: 30)
                                .foregroundStyle(isSelected ? DesignTokens.accentCalibratedForeground : DesignTokens.textPrimary)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                                        .fill(isSelected ? DesignTokens.accentCalibrated : DesignTokens.surfaceControl)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(viewModel.selectedIntensity.descriptionText).font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button { Task { await viewModel.toggleReferenceTrackAsync() } } label: {
                        Image(systemName: viewModel.isPlayingReferenceTrack ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DesignTokens.accentCalibratedForeground)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(DesignTokens.accentCalibrated))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("试听参考曲")

                    VStack(alignment: .leading, spacing: 2) {
                        Text("试听低频鼓点与贝斯参考曲").font(DesignTokens.fontBodyMedium).foregroundStyle(DesignTokens.textPrimary)
                        Text(viewModel.isPlayingReferenceTrack ? "正在实时播放参考低频乐段，可随时切换已校准 / 原声" : "点击试听低频变化，对比有无轰头感")
                            .font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
                    }
                    Spacer(minLength: 6)

                    Toggle(isOn: Binding(get: { viewModel.loudnessAlignEnabled }, set: { viewModel.setLoudnessAlign($0) })) {
                        Text("响度对齐").font(DesignTokens.fontCaptionMedium).foregroundStyle(DesignTokens.textSecondary)
                    }
                    .toggleStyle(.switch)
                    .tint(DesignTokens.accentCalibrated)
                    .controlSize(.mini)
                    .help("自动保持校准前后音量一致，对比更公平")
                }

                Text("也可以直接打开 Apple Music、网易云或 Spotify 播放你常听的歌实时对比")
                    .font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
            }
        }
        .a3Card()
    }

    private func abSegmentButton(
        title: String, subtitle: String, isSelected: Bool, activeColor: Color, action: @escaping () -> Void
    ) -> some View {
        let isCalibratedFill = isSelected && activeColor == DesignTokens.accentCalibrated
        return Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(DesignTokens.fontBodySemibold)
                Text(subtitle).font(DesignTokens.fontCaption).opacity(isSelected ? 0.88 : 0.65)
            }
            .frame(maxWidth: .infinity).frame(height: DesignTokens.primaryButtonHeight - 6)
            .foregroundStyle(isCalibratedFill ? DesignTokens.accentCalibratedForeground : DesignTokens.textPrimary)
            .background(RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius - 2, style: .continuous).fill(isSelected ? activeColor : Color.clear))
        }
        .buttonStyle(.plain)
    }

    private var measuredResultCurveCard: some View {
        let profile = viewModel.activeProfile
            ?? A3SampleAcousticFixtures.makeSampleProfile(intensity: viewModel.selectedIntensity)
        let report = profile.verificationReport
        let activePreset = profile.presets[viewModel.selectedIntensity] ?? profile.activePreset
        let sampleRate = viewModel.currentOutputDevice?.sampleRate ?? profile.deviceBinding.sampleRate
        let displayMetrics = TierCurveDisplayMetrics.evaluate(
            report: report,
            activePreset: activePreset,
            verifiedIntensity: profile.verifiedIntensity,
            sampleRate: sampleRate
        )
        let afterLegendLabel = displayMetrics.isMeasuredForCurrentTier ? "校准后实测" : "当前档位曲线"
        let statusSuffix = displayMetrics.isMeasuredForCurrentTier
            ? "已通过实测验证"
            : "当前档位曲线（\(viewModel.selectedIntensity.displayName)）"

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.flatRoomBypass ? "房间声学本身已很均衡" : "低频轰头明显减弱")
                        .font(DesignTokens.fontCardTitle).foregroundStyle(DesignTokens.textPrimary)
                    if !report.flatRoomBypass {
                        Text("平顺度提升 \(displayMetrics.smoothnessImprovementPercent)% · \(statusSuffix)")
                            .font(DesignTokens.fontCaptionMedium).monospacedDigit().foregroundStyle(DesignTokens.accentCalibrated)
                    }
                }
                Spacer()
                HStack(spacing: 10) {
                    legendItem(color: DesignTokens.accentBefore, label: "校准前实测")
                    legendItem(color: DesignTokens.accentCalibrated, label: afterLegendLabel)
                }
            }

            FrequencyCurveView(
                beforeCurve: report.H_A_avg,
                afterCurve: displayMetrics.afterCurve,
                height: DesignTokens.curveCanvasHeight,
                showZoneLabels: true
            )

            DisclosureGroup(isExpanded: $viewModel.showProCurveDetails) {
                ProCurveDetailsView(
                    report: report,
                    activePreset: activePreset,
                    displayMetrics: displayMetrics
                )
                .id("proCurveDetails")
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line").font(.system(size: 11.5))
                    Text("查看详细声学曲线").font(DesignTokens.fontCaptionMedium)
                }
                .foregroundStyle(DesignTokens.textSecondary)
            }
        }
        .a3Card()
    }

    private func legendItem(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(DesignTokens.fontCaption).foregroundStyle(DesignTokens.textSecondary)
        }
    }

    private var bottomActionBar: some View {
        HStack {
            footerPillButton(icon: "arrow.clockwise", title: "重新校准", tint: DesignTokens.textPrimary) {
                Task { await viewModel.startWizard() }
            }
            Spacer()
            footerPillButton(icon: "speaker.slash", title: "恢复原声", tint: DesignTokens.textSecondary) {
                Task { await viewModel.restoreOriginalSound() }
            }
        }
        .padding(.top, 2)
    }

    private func footerPillButton(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(title)
            }
            .font(DesignTokens.fontBodyMedium)
            .foregroundStyle(tint)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous).fill(DesignTokens.surfaceControl))
        }
        .buttonStyle(.plain)
    }
}
