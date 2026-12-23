import AcousticDSP
import SwiftUI

/// Renders S0 (first-run dual-step permissions) and S0b (silent stream recovery card).
public struct OnboardingView: View {
    @ObservedObject var viewModel: AppViewModel
    let isSilentTapRecovery: Bool

    public init(viewModel: AppViewModel, isSilentTapRecovery: Bool) {
        self.viewModel = viewModel
        self.isSilentTapRecovery = isSilentTapRecovery
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            if isSilentTapRecovery {
                silentTapRecoveryContent
            } else {
                permissionsOnboardingContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - S0 Permissions Onboarding

    private var permissionsOnboardingContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(DesignTokens.accentCalibrated)
                    Text(A3Constants.appDisplayName)
                        .font(DesignTokens.fontCardTitle)
                        .foregroundStyle(DesignTokens.textSecondary)
                }

                Text("开启声音优化权限，准备开始校准")
                    .font(DesignTokens.fontPageTitle)
                    .foregroundStyle(DesignTokens.textPrimary)

                Text("不需要安装驱动，也不会修改系统文件，退出软件即刻恢复原声。")
                    .font(DesignTokens.fontBody)
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: DesignTokens.cardSpacing) {
                permissionCard(
                    stepNumber: "必选",
                    icon: "speaker.wave.2.fill",
                    title: "声音优化权限",
                    subtitle: "允许软件接收并优化播放给音箱的声音",
                    isGranted: viewModel.audioCaptureGranted,
                    isChecking: viewModel.isCheckingAudioCapturePermission,
                    isDenied: viewModel.audioCapturePermissionState == .denied,
                    actionLabel: viewModel.audioCapturePermissionState == .denied ? "重新检测" : "去授权",
                    secondarySettingsLabel: viewModel.audioCapturePermissionState == .denied ? "打开系统设置" : nil,
                    secondarySettingsAction: { viewModel.openAudioCaptureSystemSettings() }
                ) {
                    Task { await viewModel.requestAudioCapturePermission() }
                }

                permissionCard(
                    stepNumber: "可选",
                    icon: "mic.fill",
                    title: "麦克风收音权限（可选）",
                    subtitle: "仅在用本机或连续互通麦测音时需要；手机扫码测音可跳过",
                    isGranted: viewModel.microphoneGranted || viewModel.skippedMacMicrophoneForPhone,
                    grantedText: viewModel.skippedMacMicrophoneForPhone ? "将用手机扫码" : "已就绪",
                    isChecking: viewModel.isCheckingMicrophonePermission,
                    isDenied: viewModel.microphonePermissionState == .denied && !viewModel.skippedMacMicrophoneForPhone,
                    actionLabel: viewModel.microphonePermissionState == .denied ? "重新检测" : "去授权",
                    secondarySettingsLabel: viewModel.microphonePermissionState == .denied ? "打开麦克风设置" : nil,
                    secondarySettingsAction: { viewModel.openMicrophoneSystemSettings() }
                ) {
                    if viewModel.microphonePermissionState == .denied {
                        Task { await viewModel.refreshPermissions(autoAdvance: true) }
                    } else {
                        Task { await viewModel.requestMicrophonePermission() }
                    }
                }
            }

            if let errorMsg = viewModel.lastAudioErrorMessage, !errorMsg.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(DesignTokens.statusWarning)
                    Text(errorMsg)
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                        .fill(DesignTokens.statusWarning.opacity(0.10))
                )
            }

            if !viewModel.microphoneGranted && !viewModel.skippedMacMicrophoneForPhone {
                Button {
                    viewModel.skipMacMicrophoneForPhone()
                } label: {
                    Text("我用手机扫码测音，暂不开启 Mac 麦")
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(DesignTokens.accentCalibrated)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }

            Spacer(minLength: 12)

            VStack(spacing: 10) {
                Button {
                    Task { await viewModel.completeOnboardingIfReadyAsync() }
                } label: {
                    Text("下一步")
                        .font(DesignTokens.fontBodySemibold)
                        .frame(maxWidth: .infinity)
                        .frame(height: DesignTokens.primaryButtonHeight)
                        .foregroundStyle(Color.white)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                                .fill(
                                    viewModel.isOnboardingReady
                                        ? DesignTokens.accentCalibrated
                                        : DesignTokens.accentCalibrated.opacity(0.45)
                                )
                        )
                }
                .buttonStyle(.plain)
                .disabled(!viewModel.isOnboardingReady)

                Text("所有声音处理均在本机实时完成，绝不录制或上传任何音频")
                    .font(DesignTokens.fontCaption)
                    .foregroundStyle(DesignTokens.textSecondary)
            }
        }
    }

    private func permissionCard(
        stepNumber: String,
        icon: String,
        title: String,
        subtitle: String,
        isGranted: Bool,
        grantedText: String = "已就绪",
        isChecking: Bool = false,
        isDenied: Bool = false,
        actionLabel: String,
        secondarySettingsLabel: String? = nil,
        secondarySettingsAction: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isGranted
                            ? DesignTokens.accentCalibrated.opacity(0.14)
                            : DesignTokens.surfaceControl
                    )
                    .frame(width: 42, height: 42)
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isGranted ? DesignTokens.accentCalibrated : DesignTokens.textPrimary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(stepNumber)
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(DesignTokens.textSecondary)
                        .monospacedDigit()
                    Text(title)
                        .font(DesignTokens.fontCardTitle)
                        .foregroundStyle(DesignTokens.textPrimary)
                }
                Text(subtitle)
                    .font(DesignTokens.fontCaption)
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if isGranted {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                    Text(grantedText)
                }
                .font(DesignTokens.fontCaptionMedium)
                .foregroundStyle(DesignTokens.accentCalibrated)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(DesignTokens.accentCalibrated.opacity(0.12))
                )
            } else if isChecking {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("检测中…")
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(DesignTokens.textSecondary)
                }
            } else {
                HStack(spacing: 6) {
                    if let secLabel = secondarySettingsLabel, let secAction = secondarySettingsAction {
                        Button(action: secAction) {
                            Text(secLabel)
                                .font(DesignTokens.fontCaptionMedium)
                                .foregroundStyle(DesignTokens.statusWarning)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                                        .fill(DesignTokens.statusWarning.opacity(0.14))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Button(action: action) {
                        Text(actionLabel)
                            .font(DesignTokens.fontBodyMedium)
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                                    .fill(isDenied ? DesignTokens.statusWarning : DesignTokens.accentCalibrated)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(minHeight: 74)
        .a3Card()
    }

    // MARK: - S0b Silent Tap Recovery

    private var silentTapRecoveryContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer(minLength: 10)

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(DesignTokens.statusWarning.opacity(0.16))
                            .frame(width: 40, height: 40)
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(DesignTokens.statusWarning)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            viewModel.activeProfile != nil
                                ? "已保留「\(viewModel.boundDeviceName)」的校准方案"
                                : "系统暂未放行声音权限"
                        )
                            .font(DesignTokens.fontCaptionMedium)
                            .foregroundStyle(DesignTokens.statusWarning)
                        Text(
                            viewModel.activeProfile != nil
                                ? "重新放行系统声音权限即可恢复实时校准"
                                : "还差一步：在系统设置中勾选「\(A3Constants.appDisplayName)」"
                        )
                            .font(DesignTokens.fontCardTitle)
                            .foregroundStyle(DesignTokens.textPrimary)
                    }
                }

                Text(
                    viewModel.activeProfile != nil
                        ? "已保留「\(viewModel.boundDeviceName)」的校准方案，重新放行系统声音权限即可恢复实时校准，无需重新测音或开启麦克风权限。"
                        : ((viewModel.lastAudioErrorMessage?.isEmpty == false)
                            ? viewModel.lastAudioErrorMessage!
                            : "系统目前正在保护音频输出，勾选后就能实时优化你的音箱声音。")
                )
                    .font(DesignTokens.fontBody)
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 12) {
                    recoveryStepRow(index: 1, text: "点击下方按钮打开「隐私与安全性 › 系统录音」。")
                    recoveryStepRow(index: 2, text: "在列表中打开「\(A3Constants.appDisplayName)」右侧开关（若系统提示重新打开应用，点击「退出并重新打开」即可）。")
                    recoveryStepRow(index: 3, text: "回到这里点击「我已勾选，重新检测」。")
                }
                .padding(.vertical, 4)

                VStack(spacing: 10) {
                    Button {
                        viewModel.openAudioCaptureSystemSettings()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "gearshape.fill")
                            Text("打开系统设置")
                        }
                        .font(DesignTokens.fontBodySemibold)
                        .frame(maxWidth: .infinity)
                        .frame(height: DesignTokens.primaryButtonHeight)
                        .foregroundStyle(Color.white)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                                .fill(DesignTokens.statusWarning)
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { await viewModel.recheckSilentTapRecovery() }
                    } label: {
                        Text("我已勾选，重新检测")
                            .font(DesignTokens.fontBodyMedium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .foregroundStyle(DesignTokens.textPrimary)
                            .background(
                                RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                                    .fill(DesignTokens.surfaceControl)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .a3Card(borderColor: DesignTokens.statusWarning.opacity(0.65), borderWidth: 1.2)

            Spacer(minLength: 10)
        }
    }

    private func recoveryStepRow(index: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(DesignTokens.fontCaptionMedium)
                .monospacedDigit()
                .foregroundStyle(DesignTokens.statusWarning)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(DesignTokens.statusWarning.opacity(0.14))
                )
            Text(text)
                .font(DesignTokens.fontBody)
                .foregroundStyle(DesignTokens.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
