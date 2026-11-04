// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JiGuangVisionMac",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "JiGuangVisionCore", targets: ["JiGuangVisionCore"]),
        .executable(name: "JiGuangVisionMac", targets: ["JiGuangVisionMac"]),
        .executable(name: "jgv-cli", targets: ["jgv-cli"]),
        .executable(name: "jgv-selftest", targets: ["jgv-selftest"]),
    ],
    targets: [
        .target(name: "JiGuangVisionCore"),
        .executableTarget(
            name: "JiGuangVisionMac",
            dependencies: [
                "JiGuangVisionCore",
            ]
        ),
        .executableTarget(
            name: "jgv-cli",
            dependencies: ["JiGuangVisionCore"]
        ),
        .executableTarget(
            name: "jgv-selftest",
            dependencies: ["JiGuangVisionCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
