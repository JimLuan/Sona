import AcousticDSP
import AudioEngine
import SwiftUI

/// Settings modal sheet (440x460pt) for speaker auto-binding, launch at login, restore original sound, and full uninstall.
public struct SettingsSheetView: View {
    @ObservedObject var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("设置与安全还原")
                    .font(DesignTokens.fontCardTitle)
                    .foregroundStyle(DesignTokens.textPrimary)
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.accentCalibrated)
                .controlSize(.small)
            }

            // Section 1: Multi-Device Calibration Profiles
            VStack(alignment: .leading, spacing: 12) {
                Text("多设备校准档案")
                    .font(DesignTokens.fontBodySemibold)
                    .foregroundStyle(DesignTokens.textPrimary)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前输出设备")
                            .font(DesignTokens.fontCaption)
                            .foregroundStyle(DesignTokens.textSecondary)
                        Text(viewModel.currentOutputDevice?.name ?? viewModel.boundDeviceName)
                            .font(DesignTokens.fontBodyMedium)
                            .foregroundStyle(DesignTokens.textPrimary)
                    }
                    Spacer()
                    Text(viewModel.activeProfile != nil ? "已校准" : "未校准")
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(viewModel.activeProfile != nil ? DesignTokens.accentCalibrated : DesignTokens.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill((viewModel.activeProfile != nil ? DesignTokens.accentCalibrated : DesignTokens.textSecondary).opacity(0.14))
                        )
                }

                if !viewModel.savedProfiles.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("已保存的设备（切换输出时自动匹配）")
                            .font(DesignTokens.fontCaption)
                            .foregroundStyle(DesignTokens.textSecondary)
                        ForEach(viewModel.savedProfiles, id: \.deviceBinding.deviceUID) { profile in
                            HStack {
                                Image(systemName: "hifispeaker.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(
                                        profile.deviceBinding.deviceUID == viewModel.currentOutputDevice?.uid
                                            ? DesignTokens.accentCalibrated
                                            : DesignTokens.textSecondary
                                    )
                                Text(profile.deviceBinding.deviceName)
                                    .font(DesignTokens.fontBody)
                                    .foregroundStyle(DesignTokens.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    Task { await viewModel.deleteSavedProfile(forDeviceUID: profile.deviceBinding.deviceUID) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(DesignTokens.textSecondary)
                                }
                                .buttonStyle(.plain)
                                .help("删除此设备的校准档案")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Divider()

                Toggle(isOn: Binding(
                    get: { viewModel.launchAtLogin },
                    set: { viewModel.setLaunchAtLogin($0) }
                )) {
                    Text("登录 macOS 时自动在菜单栏启动")
                        .font(DesignTokens.fontBody)
                }
                .toggleStyle(.switch)
            }
            .a3Card()

            // Section 2: Safe Restore & Complete Uninstall
            VStack(alignment: .leading, spacing: 12) {
                Text("安全还原与彻底卸载")
                    .font(DesignTokens.fontBodySemibold)
                    .foregroundStyle(DesignTokens.textPrimary)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("一键恢复系统原声")
                            .font(DesignTokens.fontBodyMedium)
                            .foregroundStyle(DesignTokens.textPrimary)
                        Text("立即停止校准并释放音频通道，保留你的校准档案")
                            .font(DesignTokens.fontCaption)
                            .foregroundStyle(DesignTokens.textSecondary)
                    }
                    Spacer()
                    Button("恢复原声") {
                        Task { await viewModel.restoreOriginalSound() }
                    }
                    .controlSize(.small)
                }

                Divider()

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("彻底卸载本软件")
                            .font(DesignTokens.fontBodyMedium)
                            .foregroundStyle(DesignTokens.statusDanger)
                        Text("恢复原声、清理所有配置与缓存并将软件移至废纸篓")
                            .font(DesignTokens.fontCaption)
                            .foregroundStyle(DesignTokens.textSecondary)
                    }
                    Spacer()
                    Button("彻底卸载") {
                        viewModel.showUninstallConfirm = true
                    }
                    .foregroundStyle(DesignTokens.statusDanger)
                    .controlSize(.small)
                }

                if let status = viewModel.uninstallStatusMessage {
                    Text(status)
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.accentCalibrated)
                }
            }
            .a3Card()

            Spacer(minLength: 4)
        }
        .padding(20)
        .frame(width: 440, height: 460)
        .background(DesignTokens.surfaceCanvas)
        .sheet(isPresented: $viewModel.showUninstallConfirm) {
            uninstallConfirmSheet
        }
    }

    private var uninstallConfirmSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("确定要彻底卸载「\(A3Constants.appDisplayName)」吗？")
                .font(DesignTokens.fontCardTitle)
                .foregroundStyle(DesignTokens.textPrimary)

            Text("将自动执行以下 4 项清理，不留任何系统残留：")
                .font(DesignTokens.fontBody)
                .foregroundStyle(DesignTokens.textSecondary)

            VStack(alignment: .leading, spacing: 8) {
                Text("1. 立即关闭校准并恢复系统默认原声输出")
                Text("2. 取消开机自动启动项")
                Text("3. 删除本机所有校准档案、偏好设置与缓存文件")
                Text("4. 将 \(A3Constants.appBundleName) 移至废纸篓并退出软件")
            }
            .font(DesignTokens.fontCaption)
            .foregroundStyle(DesignTokens.textPrimary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                    .fill(DesignTokens.surfaceControl)
            )

            HStack {
                Spacer()
                Button("取消") {
                    viewModel.showUninstallConfirm = false
                }
                Button("立即清理并卸载") {
                    viewModel.showUninstallConfirm = false
                    Task { await viewModel.performFullUninstall(recycleAppBundle: true) }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.statusDanger)
            }
        }
        .padding(20)
        .frame(width: 400)
        .background(DesignTokens.surfaceCanvas)
    }
}

/// Lightweight help & permission check sheet triggered by the top-right "?" button.
public struct HelpPermissionsSheetView: View {
    @ObservedObject var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("帮助与权限检查")
                    .font(DesignTokens.fontCardTitle)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.accentCalibrated)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("• 零驱动架构：所有校准都在内存实时完成，不安装任何虚拟声卡驱动。")
                Text("• 退出即恢复：退出软件或拔掉音箱后，系统立刻恢复原声。")
                Text("• 若校准后听不到声音变化，可检查「系统设置 › 隐私与安全性 › 系统录音」是否已勾选本软件。")
            }
            .font(DesignTokens.fontBody)
            .foregroundStyle(DesignTokens.textSecondary)
            .a3Card()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("系统声音优化权限")
                        .font(DesignTokens.fontBodyMedium)
                        .foregroundStyle(DesignTokens.textPrimary)
                    Spacer()
                    Text(viewModel.audioCaptureGranted ? "已就绪" : (viewModel.audioCapturePermissionState == .denied ? "未授权 / 被拦截" : "待开启"))
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(viewModel.audioCaptureGranted ? DesignTokens.accentCalibrated : DesignTokens.statusWarning)
                }
                HStack {
                    Text("麦克风收音权限")
                        .font(DesignTokens.fontBodyMedium)
                        .foregroundStyle(DesignTokens.textPrimary)
                    Spacer()
                    Text(
                        viewModel.microphoneGranted
                            ? "已就绪"
                            : (viewModel.skippedMacMicrophoneForPhone
                                ? "已选手机扫码"
                                : (viewModel.microphonePermissionState == .denied ? "已被系统拒绝" : "待开启"))
                    )
                        .font(DesignTokens.fontCaptionMedium)
                        .foregroundStyle(
                            (viewModel.microphoneGranted || viewModel.skippedMacMicrophoneForPhone)
                                ? DesignTokens.accentCalibrated
                                : DesignTokens.statusWarning
                        )
                }
            }
            .a3Card()

            HStack(spacing: 8) {
                Button("系统声音设置") {
                    viewModel.openAudioCaptureSystemSettings()
                }
                Button("系统麦克风设置") {
                    viewModel.openMicrophoneSystemSettings()
                }
                Spacer()
                Button("重新检测权限") {
                    Task { await viewModel.refreshPermissions(autoAdvance: true) }
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(DesignTokens.surfaceCanvas)
    }
}
