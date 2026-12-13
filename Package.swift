// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "nelko-p21",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "nelko-p21", targets: ["NelkoP21CLI"]),
        .library(name: "NelkoP21Core", targets: ["NelkoP21Core"])
    ],
    targets: [
        .target(name: "NelkoP21Core"),
        .target(name: "NelkoP21Bluetooth", dependencies: ["NelkoP21Core"],
                linkerSettings: [.linkedFramework("IOBluetooth")]),
        .executableTarget(name: "NelkoP21CLI", dependencies: ["NelkoP21Core", "NelkoP21Bluetooth"]),
        .testTarget(name: "NelkoP21CoreTests", dependencies: ["NelkoP21Core"],
                    resources: [.copy("Fixtures")])
    ]
)
