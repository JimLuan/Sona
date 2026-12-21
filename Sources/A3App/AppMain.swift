import AcousticDSP
import AudioEngine
import SwiftUI

@main
struct A3AcousticCalibratorApp: App {
    var body: some Scene {
        WindowGroup(A3Constants.appDisplayName) {
            VStack(spacing: 12) {
                Text(A3Constants.appDisplayName)
                    .font(.system(size: 20, weight: .semibold))
                Text("Stage 0 骨架占位入口")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 480, minHeight: 620)
        }
    }
}
