import AcousticDSP
import AppKit
import Combine
import SwiftUI

/// AppKit NSStatusItem + NSPopover controller hosting SwiftUI MenuBarPopoverView.
/// Supports programmatic popover display for `--snapshot-state menubar-popover`.
@MainActor
public final class MenuBarController: NSObject {
    private let viewModel: AppViewModel
    private let onOpenMainWindow: () -> Void
    private let onQuitApp: () -> Void

    private var statusItem: NSStatusItem
    private var popover: NSPopover
    private var cancellables: Set<AnyCancellable> = []

    public init(
        viewModel: AppViewModel,
        onOpenMainWindow: @escaping () -> Void,
        onQuitApp: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.onOpenMainWindow = onOpenMainWindow
        self.onQuitApp = onQuitApp

        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.popover = NSPopover()

        super.init()

        configureStatusItem()
        configurePopover()
        observeStateChanges()
    }

    private func configureStatusItem() {
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.toolTip = A3Constants.appDisplayName
            updateStatusIcon()
        }
    }

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        let rootView = MenuBarPopoverView(
            viewModel: viewModel,
            onOpenMainWindow: { [weak self] in
                self?.popover.performClose(nil)
                self?.onOpenMainWindow()
            },
            onQuitApp: { [weak self] in
                self?.popover.performClose(nil)
                self?.onQuitApp()
            }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = .preferredContentSize
        popover.contentViewController = hostingController
    }

    private func observeStateChanges() {
        viewModel.$appState
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName = viewModel.menuBarSymbolName
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: A3Constants.appDisplayName)
        image?.isTemplate = true
        button.image = image
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopoverProgrammatically()
        }
    }

    public func showPopoverProgrammatically() {
        guard let button = statusItem.button else { return }
        showPopover(relativeTo: button.bounds, of: button)
    }

    internal func showPopover(relativeTo positioningRect: NSRect, of positioningView: NSView) {
        if !popover.isShown {
            popover.show(relativeTo: positioningRect, of: positioningView, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    public func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    internal var popoverWindow: NSWindow? {
        popover.contentViewController?.view.window
    }

    internal var currentPopoverContentSize: NSSize {
        popover.contentSize
    }
}

/// Compact menu bar popover (width 300pt) for instant A/B toggle, 3-tier intensity, and quick restore.
public struct MenuBarPopoverView: View {
    @ObservedObject var viewModel: AppViewModel
    let onOpenMainWindow: () -> Void
    let onQuitApp: () -> Void

    public init(
        viewModel: AppViewModel,
        onOpenMainWindow: @escaping () -> Void,
        onQuitApp: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.onOpenMainWindow = onOpenMainWindow
        self.onQuitApp = onQuitApp
    }

    private var isDisconnectedOrUnavailable: Bool {
        if viewModel.activeProfile == nil { return true }
        switch viewModel.appState {
        case .deviceDisconnected, .silentTapRecovery, .onboardingPermissions:
            return true
        default:
            return false
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header: speaker name + status badge
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.boundDeviceName)
                        .font(DesignTokens.fontCardTitle)
                        .foregroundStyle(DesignTokens.textPrimary)
                        .lineLimit(1)
                    Text(A3Constants.appDisplayName)
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                }
                Spacer()
                Text(viewModel.menuBarStatusBadgeText)
                    .font(DesignTokens.fontCaptionMedium)
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(badgeColor.opacity(0.14))
                    )
            }

            // A/B Segmented Switcher
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    popoverABButton(title: "已校准", isSelected: viewModel.isCalibratedB && !isDisconnectedOrUnavailable) {
                        Task { await viewModel.setABModeAsync(calibratedB: true) }
                    }
                    popoverABButton(title: "原声", isSelected: !viewModel.isCalibratedB || isDisconnectedOrUnavailable) {
                        Task { await viewModel.setABModeAsync(calibratedB: false) }
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius + 2, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .disabled(isDisconnectedOrUnavailable)
                .opacity(isDisconnectedOrUnavailable ? 0.55 : 1.0)

                if let hint = unavailableHintText {
                    Text(hint)
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                }
            }

            // 3 Equal-Width Intensity Pills (30pt height)
            HStack(spacing: 6) {
                ForEach(CalibrationIntensity.allCases, id: \.self) { tier in
                    let isSelected = viewModel.selectedIntensity == tier && !isDisconnectedOrUnavailable
                    Button {
                        viewModel.setIntensity(tier)
                    } label: {
                        Text(tier.shortName)
                            .font(DesignTokens.fontCaptionMedium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .foregroundStyle(isSelected ? DesignTokens.accentCalibratedForeground : DesignTokens.textPrimary)
                            .background(
                                RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                                    .fill(isSelected ? DesignTokens.accentCalibrated : Color.primary.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isDisconnectedOrUnavailable)
                    .opacity(isDisconnectedOrUnavailable ? 0.55 : 1.0)
                }
            }

            Divider()

            // Quick Action Rows
            VStack(spacing: 2) {
                popoverMenuRow(title: "打开主窗口", shortcut: "⌘O", icon: "macwindow") {
                    onOpenMainWindow()
                }
                popoverMenuRow(title: "一键恢复系统原声", shortcut: nil, icon: "speaker.slash") {
                    Task { await viewModel.restoreOriginalSound() }
                }

                Divider()
                    .padding(.vertical, 4)

                popoverMenuRow(
                    title: "退出\(A3Constants.appDisplayName)",
                    subtitle: "退出即恢复原声",
                    shortcut: "⌘Q",
                    icon: "power"
                ) {
                    onQuitApp()
                }
            }
        }
        .padding(14)
        .frame(width: DesignTokens.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var unavailableHintText: String? {
        guard isDisconnectedOrUnavailable else { return nil }
        switch viewModel.appState {
        case .deviceDisconnected(let boundName):
            return "连接 \(boundName) 后自动启用"
        case .silentTapRecovery, .onboardingPermissions:
            return "请先在主窗口放行系统声音权限"
        default:
            return "当前设备尚未校准，打开主窗口即可一键校准"
        }
    }

    private var badgeColor: Color {
        switch viewModel.appState {
        case .activeABPreview(let isB, _):
            return isB ? DesignTokens.accentCalibrated : DesignTokens.textSecondary
        case .deviceDisconnected, .silentTapRecovery, .onboardingPermissions:
            return DesignTokens.statusWarning
        default:
            return DesignTokens.textSecondary
        }
    }

    private func popoverABButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        let isCalibrated = title == "已校准"
        return Button(action: action) {
            Text(title)
                .font(DesignTokens.fontBodyMedium)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .foregroundStyle(isSelected && isCalibrated ? DesignTokens.accentCalibratedForeground : DesignTokens.textPrimary)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.smallCornerRadius, style: .continuous)
                        .fill(
                            isSelected
                                ? (isCalibrated ? DesignTokens.accentCalibrated : DesignTokens.surfaceCard)
                                : Color.clear
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func popoverMenuRow(
        title: String,
        subtitle: String? = nil,
        shortcut: String?,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12.5))
                    .frame(width: 16)
                    .foregroundStyle(DesignTokens.textSecondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(DesignTokens.fontBody)
                        .foregroundStyle(DesignTokens.textPrimary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(DesignTokens.textSecondary)
                    }
                }
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .font(DesignTokens.fontCaption)
                        .foregroundStyle(DesignTokens.textSecondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
