// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "DjiMic",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "DjiMicCore", targets: ["DjiMicCore"]),
        .executable(name: "DjiMic", targets: ["DjiMic"]),
    ],
    targets: [
        .target(
            name: "liblc3",
            path: "Vendor/liblc3",
            exclude: [
                "LICENSE",
            ],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
            ]
        ),
        .target(
            name: "CLibLC3",
            dependencies: ["liblc3"],
            path: "Sources/CLibLC3",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DjiMicCore",
            dependencies: ["CLibLC3"],
            path: "Sources/DjiMicCore"
        ),
        .executableTarget(
            name: "DjiMic",
            dependencies: ["DjiMicCore"],
            path: "Sources/DjiMic",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .testTarget(
            name: "DjiMicCoreTests",
            dependencies: ["DjiMicCore"],
            path: "Tests/DjiMicCoreTests"
        ),
    ]
)
