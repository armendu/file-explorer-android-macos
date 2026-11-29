// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AndroidExplorer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AndroidExplorer", targets: ["AndroidExplorer"]),
        .executable(name: "mtp-probe", targets: ["mtp-probe"]),
    ],
    targets: [
        .target(
            name: "MTPKit",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("IOUSBHost")]
        ),
        .executableTarget(name: "AndroidExplorer", dependencies: ["MTPKit"]),
        .executableTarget(name: "mtp-probe", dependencies: ["MTPKit"]),
        .testTarget(name: "MTPKitTests", dependencies: ["MTPKit", "AndroidExplorer"]),
    ],
    swiftLanguageModes: [.v6]
)
