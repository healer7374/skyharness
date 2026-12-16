// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SkyHarness",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "SkyCore", targets: ["SkyCore"]),
        .library(name: "SkyVision", targets: ["SkyVision"]),
        .library(name: "SkyControl", targets: ["SkyControl"]),
        .library(name: "SkyOverlay", targets: ["SkyOverlay"]),
        .library(name: "SkyLive", targets: ["SkyLive"]),
        .library(name: "SkyWorker", targets: ["SkyWorker"]),
        .library(name: "SkyTrace", targets: ["SkyTrace"]),
        .executable(name: "SkyApp", targets: ["SkyApp"]),
        .executable(name: "skyharness-eval", targets: ["SkyEvalCLI"]),
    ],
    targets: [
        .target(
            name: "SkyCore",
            dependencies: []
        ),
        .target(
            name: "SkyVision",
            dependencies: ["SkyCore"],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .target(
            name: "SkyControl",
            dependencies: ["SkyCore"],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
            ]
        ),
        .target(
            name: "SkyOverlay",
            dependencies: ["SkyCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .target(
            name: "SkyTrace",
            dependencies: ["SkyCore"]
        ),
        .target(
            name: "SkyLive",
            dependencies: ["SkyCore", "SkyVision", "SkyTrace"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
            ]
        ),
        .target(
            name: "SkyWorker",
            dependencies: ["SkyCore", "SkyVision", "SkyControl", "SkyTrace"]
        ),
        .executableTarget(
            name: "SkyApp",
            dependencies: [
                "SkyCore",
                "SkyVision",
                "SkyControl",
                "SkyOverlay",
                "SkyLive",
                "SkyWorker",
                "SkyTrace",
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .executableTarget(
            name: "SkyEvalCLI",
            dependencies: [
                "SkyCore",
                "SkyLive",
                "SkyWorker",
                "SkyTrace",
            ]
        ),
        .testTarget(
            name: "SkyHarnessTests",
            dependencies: [
                "SkyCore",
                "SkyControl",
                "SkyLive",
                "SkyTrace",
                "SkyVision",
                "SkyWorker",
            ]
        ),
    ]
)
