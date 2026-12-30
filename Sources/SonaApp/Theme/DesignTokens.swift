import AppKit
import SwiftUI

/// Adaptive semantic design tokens synchronized with DESIGN.md (Light & Dark modes).
public enum DesignTokens {
    // MARK: - Semantic Colors

    public static let surfaceCanvas = adaptiveColor(
        lightHex: 0xF5F6F8,
        darkHex: 0x18191C
    )

    public static let surfaceCard = adaptiveColor(
        lightHex: 0xFFFFFF,
        darkHex: 0x23252A
    )

    public static let surfaceControl = adaptiveColor(
        lightHex: 0xECEEF2,
        darkHex: 0x2E3138
    )

    public static let strokeSubtle = Color(
        nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.black.withAlphaComponent(0.08)
        }
    )

    public static let textPrimary = Color.primary
    public static let textSecondary = Color.secondary

    public static let accentCalibrated = adaptiveColor(
        lightHex: 0x168A7A,
        darkHex: 0x2EC4B0
    )

    public static let accentCalibratedForeground = adaptiveColor(
        lightHex: 0xFFFFFF,
        darkHex: 0x0B1917
    )

    public static let accentBefore = adaptiveColor(
        lightHex: 0xD96B43,
        darkHex: 0xEC865E
    )

    public static let statusWarning = adaptiveColor(
        lightHex: 0xC77B14,
        darkHex: 0xF0A53A
    )

    public static let statusDanger = adaptiveColor(
        lightHex: 0xD13438,
        darkHex: 0xF25C61
    )

    // MARK: - Typography

    public static let fontPageTitle = Font.system(size: 20, weight: .semibold, design: .default)
    public static let fontCardTitle = Font.system(size: 15, weight: .semibold, design: .default)
    public static let fontBody = Font.system(size: 13, weight: .regular, design: .default)
    public static let fontBodyMedium = Font.system(size: 13, weight: .medium, design: .default)
    public static let fontBodySemibold = Font.system(size: 13, weight: .semibold, design: .default)
    public static let fontCaption = Font.system(size: 11.5, weight: .regular, design: .default)
    public static let fontCaptionMedium = Font.system(size: 11.5, weight: .medium, design: .default)

    // MARK: - Layout Metrics

    public static let windowDefaultWidth: CGFloat = 520
    public static let windowDefaultHeight: CGFloat = 680
    public static let windowMinWidth: CGFloat = 480
    public static let windowMinHeight: CGFloat = 620
    public static let popoverWidth: CGFloat = 300

    public static let windowHorizontalPadding: CGFloat = 20
    public static let windowTopPadding: CGFloat = 12
    public static let windowBottomPadding: CGFloat = 16

    public static let cardSpacing: CGFloat = 12
    public static let cardPadding: CGFloat = 14
    public static let cardCornerRadius: CGFloat = 14
    public static let controlCornerRadius: CGFloat = 10
    public static let smallCornerRadius: CGFloat = 8

    public static let primaryButtonHeight: CGFloat = 44
    public static let iconButtonSize: CGFloat = 28
    public static let curveCanvasHeight: CGFloat = 140
    public static let qrCodeSize: CGFloat = 180
    public static let qrQuietZonePadding: CGFloat = 14

    // MARK: - Motion

    public static let snappyAnimation: Animation = .snappy(duration: 0.24, extraBounce: 0.0)

    // MARK: - Helper

    private static func adaptiveColor(lightHex: UInt32, darkHex: UInt32) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return nsColor(hex: isDark ? darkHex : lightHex)
            }
        )
    }

    private static func nsColor(hex: UInt32) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

/// Single-layer card surface modifier with 0.5pt subtle stroke (no nested glass or heavy shadows).
public struct A3CardModifier: ViewModifier {
    let borderColor: Color
    let borderWidth: CGFloat
    let padding: CGFloat

    public init(
        borderColor: Color = DesignTokens.strokeSubtle,
        borderWidth: CGFloat = 0.5,
        padding: CGFloat = DesignTokens.cardPadding
    ) {
        self.borderColor = borderColor
        self.borderWidth = borderWidth
        self.padding = padding
    }

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                    .fill(DesignTokens.surfaceCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
    }
}

public extension View {
    func a3Card(
        borderColor: Color = DesignTokens.strokeSubtle,
        borderWidth: CGFloat = 0.5,
        padding: CGFloat = DesignTokens.cardPadding
    ) -> some View {
        modifier(A3CardModifier(borderColor: borderColor, borderWidth: borderWidth, padding: padding))
    }
}
