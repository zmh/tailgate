// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Tailgate",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [
        // What the iPhone and iPad app (iOS/) is built from.
        .library(name: "TailgateCore", targets: ["TailgateCore"]),
        .library(name: "TailgateMedia", targets: ["TailgateMedia"]),
    ],
    targets: [
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("ApplicationServices")]
        ),
        .target(name: "TailgateCore", path: "Sources/TailgateCore"),
        .target(name: "TailgateHost", dependencies: ["TailgateCore", "CVirtualDisplay"], path: "Sources/TailgateHost"),
        .target(name: "TailgateMedia", dependencies: ["TailgateCore"], path: "Sources/TailgateMedia"),
        .target(name: "TailgateViewer", dependencies: ["TailgateCore", "TailgateMedia"], path: "Sources/TailgateViewer"),
        .executableTarget(name: "TailgateTile", path: "Sources/TailgateTile"),
        .executableTarget(
            name: "Tailgate",
            dependencies: ["TailgateCore", "TailgateHost", "TailgateViewer"],
            path: "Sources/Tailgate"
        ),
    ],
    swiftLanguageModes: [.v5]
)
