// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Cloudglide",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "CloudglideCore", targets: ["CloudglideCore"]),
        .library(name: "CloudglideProviders", targets: ["CloudglideProviders"]),
        .library(name: "CloudglideMacOS", targets: ["CloudglideMacOS"]),
        .library(name: "CloudglideUI", targets: ["CloudglideUI"]),
        .executable(name: "cloudglide", targets: ["CloudglideApp"]),
        .executable(name: "cloudglide-tests", targets: ["CloudglideTestRunner"]),
        .executable(name: "cloudglide-speculation-bench", targets: ["CloudglideSpeculationBench"])
    ],
    targets: [
        .binaryTarget(name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"),
        .target(
            name: "CloudglideCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CloudglideProviders",
            dependencies: ["CloudglideCore", "CTranscribe"]
        ),
        .target(
            name: "CloudglideMacOS",
            dependencies: ["CloudglideCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .target(
            name: "CloudglideUI",
            dependencies: ["CloudglideCore", "CloudglideProviders", "CloudglideMacOS"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("QuartzCore")
            ]
        ),
        .executableTarget(
            name: "CloudglideApp",
            dependencies: ["CloudglideCore", "CloudglideProviders", "CloudglideMacOS", "CloudglideUI"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(
            name: "CloudglideSpeculationBench",
            dependencies: ["CloudglideCore", "CloudglideProviders", "CloudglideMacOS"]
        ),
        .executableTarget(
            name: "CloudglideTestRunner",
            dependencies: ["CloudglideCore", "CloudglideProviders", "CloudglideMacOS", "CloudglideUI"]
        )
    ]
)
