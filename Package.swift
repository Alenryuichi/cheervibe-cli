// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "cheervibe-cli",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CheerVibeWire",
            targets: ["CheerVibeWire"]
        ),
        .library(
            name: "CCheerVibeDSP",
            targets: ["CCheerVibeDSP"]
        ),
        .library(
            name: "CheerVibeCore",
            targets: ["CheerVibeCore"]
        ),
        .library(
            name: "CheerVibeBLE",
            targets: ["CheerVibeBLE"]
        ),
        .library(
            name: "CheerVibeAudio",
            targets: ["CheerVibeAudio"]
        ),
        .executable(
            name: "cv",
            targets: ["cv"]
        ),
        .executable(
            name: "cvd",
            targets: ["cvd"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
    ],
    targets: [
        .target(
            name: "CheerVibeWire",
            dependencies: []
        ),
        .target(
            name: "CCheerVibeDSP",
            dependencies: [],
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "CheerVibeCore",
            dependencies: [
                "CheerVibeWire",
                .product(name: "Yams", package: "Yams"),
            ]
        ),
        .target(
            name: "CheerVibeBLE",
            dependencies: [
                "CheerVibeCore",
            ]
        ),
        .target(
            name: "CheerVibeAudio",
            dependencies: [
                "CheerVibeWire",
                "CCheerVibeDSP",
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
            ]
        ),
        .executableTarget(
            name: "cv",
            dependencies: [
                "CheerVibeCore",
                "CheerVibeBLE",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Yams", package: "Yams"),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Info.plist",
                ]),
            ]
        ),
        .executableTarget(
            name: "cvd",
            dependencies: [
                "CheerVibeWire",
                "CheerVibeAudio",
                "CCheerVibeDSP",
            ],
            linkerSettings: [
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("IOKit"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Info-cvd.plist",
                    "-Xlinker", "-dead_strip",
                ]),
            ]
        ),
        .testTarget(
            name: "CCheerVibeDSPTests",
            dependencies: [
                "CCheerVibeDSP",
                "CheerVibeWire",
            ]
        ),
        .testTarget(
            name: "CheerVibeCoreTests",
            dependencies: [
                "CheerVibeCore",
            ]
        ),
        .testTarget(
            name: "CheerVibeBLETests",
            dependencies: [
                "CheerVibeCore",
                "CheerVibeBLE",
            ]
        ),
        .testTarget(
            name: "CheerVibeAudioTests",
            dependencies: [
                "CheerVibeWire",
                "CCheerVibeDSP",
                "CheerVibeBLE",
                "CheerVibeAudio",
            ]
        ),
    ],
    cLanguageStandard: .c11
)
