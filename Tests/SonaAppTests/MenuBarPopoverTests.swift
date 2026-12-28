import AcousticDSP
import AppKit
import Foundation
import Testing
@testable import SonaApp

@Suite("MenuBarController Popover Layout & Dynamic Sizing Tests")
struct MenuBarPopoverTests {
    @Test("Popover dynamically fits connected and disconnected states without top gap or bottom clipping")
    @MainActor
    func popoverFitsConnectedAndDisconnectedStates() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let captureDir = ProcessInfo.processInfo.environment["SONA_CAPTURE_POPOVER_DIR"]
        let anchorWindow = NSWindow(
            contentRect: NSRect(x: 400, y: 600, width: 40, height: 24),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        anchorWindow.orderFront(nil)
        defer { anchorWindow.orderOut(nil) }

        func measureAndOptionallyCapture(
            state: SnapshotStateKind,
            appearance: NSAppearance.Name,
            filename: String
        ) -> (contentFrame: NSRect, fittingSize: NSSize, superviewBounds: NSRect) {
            NSApp.appearance = NSAppearance(named: appearance)
            anchorWindow.appearance = NSAppearance(named: appearance)
            let vm = AppViewModel(launchConfig: SnapshotLaunchConfig(state: state, appearance: appearance == .darkAqua ? .dark : .light))
            let controller = MenuBarController(viewModel: vm, onOpenMainWindow: {}, onQuitApp: {})
            if let anchorView = anchorWindow.contentView {
                controller.showPopover(relativeTo: anchorView.bounds, of: anchorView)
            }

            // Allow AppKit + SwiftUI NSHostingController layout pass to settle
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))

            guard let window = controller.popoverWindow,
                  let contentView = window.contentView,
                  let superview = contentView.superview else {
                controller.closePopover()
                Issue.record("Popover window/contentView/superview was nil for state=\(state.rawValue)")
                return (.zero, .zero, .zero)
            }

            contentView.layoutSubtreeIfNeeded()
            superview.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            if let captureDir {
                let dirURL = URL(fileURLWithPath: captureDir, isDirectory: true)
                try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let outURL = dirURL.appendingPathComponent(filename)
                let targetView = superview
                let bounds = targetView.bounds
                if let rep = targetView.bitmapImageRepForCachingDisplay(in: bounds) {
                    targetView.cacheDisplay(in: bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: outURL)
                    }
                }
            }

            let result = (
                contentFrame: contentView.frame,
                fittingSize: contentView.fittingSize,
                superviewBounds: superview.bounds
            )
            controller.closePopover()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            return result
        }

        let connectedLight = measureAndOptionallyCapture(
            state: .menubarPopover,
            appearance: .aqua,
            filename: "popover_connected_light.png"
        )
        let disconnectedLight = measureAndOptionallyCapture(
            state: .disconnected,
            appearance: .aqua,
            filename: "popover_disconnected_light.png"
        )
        let connectedDark = measureAndOptionallyCapture(
            state: .menubarPopover,
            appearance: .darkAqua,
            filename: "popover_connected_dark.png"
        )
        let disconnectedDark = measureAndOptionallyCapture(
            state: .disconnected,
            appearance: .darkAqua,
            filename: "popover_disconnected_dark.png"
        )

        for sample in [connectedLight, disconnectedLight, connectedDark, disconnectedDark] {
            // Width must match DesignTokens.popoverWidth (300pt)
            #expect(abs(sample.contentFrame.width - DesignTokens.popoverWidth) <= 1.0)
            // Height must be >= fittingSize.height (zero bottom clipping!)
            #expect(sample.contentFrame.height >= sample.fittingSize.height - 1.0)
            // Must exceed the old broken hardcoded 274pt height
            #expect(sample.contentFrame.height > 274.0)
            // Top and bottom margins inside NSPopoverFrame must be symmetrical (zero top gray gap!)
            let bottomMargin = sample.contentFrame.minY
            let topMargin = sample.superviewBounds.height - sample.contentFrame.maxY
            #expect(abs(topMargin - bottomMargin) <= 1.5)
        }

        // Disconnected state includes the extra auto-enable hint line, so it must dynamically grow taller
        #expect(disconnectedLight.contentFrame.height > connectedLight.contentFrame.height + 10.0)
    }
}
