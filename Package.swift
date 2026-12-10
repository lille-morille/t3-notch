// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "T3Notch",
    platforms: [.macOS(.v26), .iOS(.v18)],
    products: [
        // The router, for the Mac app and the phone app: no AppKit, UIKit or SwiftUI.
        .library(name: "NotchRouter", targets: ["NotchRouter"]),
    ],
    targets: [
        .target(name: "NotchRouter", path: "Sources/NotchRouter"),
        .executableTarget(
            name: "T3Notch",
            dependencies: ["NotchRouter"],
            path: "Sources/T3Notch",
            linkerSettings: [.linkedFramework("Carbon")]
        ),
    ]
)
