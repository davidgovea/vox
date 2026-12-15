// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Vox",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "Vox", targets: ["Vox"]),
    ],
    targets: [
        .executableTarget(
            name: "Vox",
            path: "Sources/Vox",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Speech"),
            ]
        ),
        .testTarget(
            name: "VoxTests",
            dependencies: ["Vox"],
            path: "Tests/VoxTests"
        ),
    ]
)
