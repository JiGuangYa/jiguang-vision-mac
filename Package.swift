// swift-tools-version: 5.9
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
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.9.2/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "b83e37436774556ed055e0244b297ef2c790e0737393bf65bf495fcbba6eed65"
        ),
        .target(name: "JiGuangVisionCore"),
        .executableTarget(
            name: "JiGuangVisionMac",
            dependencies: [
                "JiGuangVisionCore",
                "Sparkle",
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
    swiftLanguageVersions: [.v5]
)
