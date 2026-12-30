// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "smixer",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "smixer",
            path: "Sources/smixer",
            swiftSettings: [
                // Core Audio IOProc callbacks are inherently unstructured; Swift 5 mode
                // keeps the realtime paths free of actor-hop instrumentation.
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "smixerTests",
            dependencies: ["smixer"],
            path: "Tests/smixerTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
