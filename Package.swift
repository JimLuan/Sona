// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sona",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "Sona", targets: ["SonaApp"]),
        .library(name: "AcousticDSP", targets: ["AcousticDSP"]),
        .library(name: "AudioEngine", targets: ["AudioEngine"]),
    ],
    dependencies: [],
    targets: [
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
            name: "SonaApp",
            dependencies: ["AudioEngine", "AcousticDSP", "CRealtimeDSP"],
            path: "Sources/SonaApp",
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
        .testTarget(
            name: "AudioEngineTests",
            dependencies: ["AudioEngine", "AcousticDSP", "CRealtimeDSP"],
            path: "Tests/AudioEngineTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "SonaAppTests",
            dependencies: ["SonaApp", "AudioEngine", "AcousticDSP", "CRealtimeDSP"],
            path: "Tests/SonaAppTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
