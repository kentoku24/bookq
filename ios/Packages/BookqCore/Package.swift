// swift-tools-version: 6.0
import PackageDescription

// What the reader app decides, free of UI and I/O: how a volume is laid out
// into faces, what a zoomed reader sees next, where the reader is, and what
// belongs on the shelf. `swift test` runs it on the Mac without a simulator.
let package = Package(
    name: "BookqCore",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "BookqCore", targets: ["BookqCore"]),
    ],
    targets: [
        // -enable-library-evolution keeps the module resilient so app
        // clients never deserialize our serialized SIL — Xcode 27.2's
        // -O pipeline crashes in PerformanceSILLinker doing so (#539).
        .target(
            name: "BookqCore",
            swiftSettings: [
                .unsafeFlags(["-Xfrontend", "-enable-library-evolution"]),
            ]
        ),
        .testTarget(
            name: "BookqCoreTests",
            dependencies: ["BookqCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
