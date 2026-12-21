// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

func hasSwiftSources(in relativePath: String) -> Bool {
    let dirURL = packageRoot.appendingPathComponent(relativePath)
    guard let enumerator = FileManager.default.enumerator(
        at: dirURL,
        includingPropertiesForKeys: nil
    ) else {
        return false
    }
    for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
        return true
    }
    return false
}

var targets: [Target] = [
    .target(
        name: "CRealtimeDSP",
        path: "Sources/CRealtimeDSP",
        publicHeadersPath: "include",
        linkerSettings: [
            .linkedFramework("CoreAudio"),
            .linkedFramework("AudioToolbox"),
        ]
    ),
    .target(
        name: "AcousticDSP",
        dependencies: ["CRealtimeDSP"],
        path: "Sources/AcousticDSP",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ],
        linkerSettings: [
            .linkedFramework("Accelerate"),
        ]
    ),
    .target(
        name: "AudioEngine",
        dependencies: ["CRealtimeDSP", "AcousticDSP"],
        path: "Sources/AudioEngine",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ],
        linkerSettings: [
            .linkedFramework("CoreAudio"),
            .linkedFramework("AudioToolbox"),
            .linkedFramework("AVFoundation"),
            .linkedFramework("Network"),
            .linkedFramework("Security"),
            .linkedFramework("CoreImage"),
        ]
    ),
    .executableTarget(
        name: "A3App",
        dependencies: ["AudioEngine", "AcousticDSP", "CRealtimeDSP"],
        path: "Sources/A3App",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ],
        linkerSettings: [
            .linkedFramework("AppKit"),
            .linkedFramework("SwiftUI"),
            .linkedFramework("ServiceManagement"),
            .linkedFramework("CoreGraphics"),
            .linkedFramework("CoreImage"),
        ]
    ),
    .testTarget(
        name: "AcousticDSPTests",
        dependencies: ["AcousticDSP", "CRealtimeDSP", "AudioEngine"],
        path: "Tests/AcousticDSPTests",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
]

if hasSwiftSources(in: "Tests/AudioEngineTests") {
    targets.append(
        .testTarget(
            name: "AudioEngineTests",
            dependencies: ["AudioEngine", "AcousticDSP", "CRealtimeDSP"],
            path: "Tests/AudioEngineTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        )
    )
}

if hasSwiftSources(in: "Tests/A3AppTests") {
    targets.append(
        .testTarget(
            name: "A3AppTests",
            dependencies: ["A3App", "AudioEngine", "AcousticDSP", "CRealtimeDSP"],
            path: "Tests/A3AppTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        )
    )
}

let package = Package(
    name: "A3AcousticCalibrator",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "A3AcousticCalibrator", targets: ["A3App"]),
        .library(name: "AcousticDSP", targets: ["AcousticDSP"]),
        .library(name: "AudioEngine", targets: ["AudioEngine"]),
    ],
    dependencies: [],
    targets: targets
)
