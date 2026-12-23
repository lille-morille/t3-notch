// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "T3Notch",
    platforms: [.macOS(.v26), .iOS(.v18)],
    products: [
        // Shared by the Mac and phone apps. Neither library depends on UI frameworks.
        .library(name: "NotchSelection", targets: ["NotchSelection"]),
        .library(name: "NotchRouter", targets: ["NotchRouter"]),
    ],
    targets: [
        .target(name: "NotchSelection"),
        .testTarget(name: "NotchSelectionTests", dependencies: ["NotchSelection"]),
        .testTarget(name: "NotchRouterTests", dependencies: ["NotchRouter"]),
        .testTarget(name: "ScreenPickerTests", dependencies: ["T3Notch"]),
        .testTarget(name: "T3NotchTests", dependencies: ["T3Notch"]),
        .target(name: "NotchRouter", path: "Sources/NotchRouter"),
        .executableTarget(
            name: "T3Notch",
            dependencies: ["NotchRouter", "NotchSelection"],
            path: "Sources/T3Notch",
            linkerSettings: [.linkedFramework("Carbon")]
        ),
    ]
)
