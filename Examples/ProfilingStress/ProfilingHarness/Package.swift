// swift-tools-version: 5.9

import PackageDescription

// ProfilingHarness: the shared scenarios, watchdog, checks and report for the profiling engine's
// stress-test apps (Examples/ProfilingStress). Not shipped; links the unsupported `_EmbraceProfilingInternal`
// product from the repository root at the same commit.
//
// The platforms match the root package's. On watchOS, where the engine is a no-op, every source compiles
// to nothing and the package has no API.
let package = Package(
    name: "ProfilingHarness",
    platforms: [
        .iOS(.v15), .tvOS(.v15), .macOS(.v13), .watchOS(.v9)
    ],
    products: [
        .library(name: "ProfilingHarness", targets: ["ProfilingHarness", "ProfilingHarnessC"]),
        // The same targets as one dynamic library, with the engine linked in: what `run.sh build-xcframework`
        // archives into ProfilingHarnessKit.xcframework for apps that call the C ABI (Unity, React Native, Flutter,
        // .NET MAUI, Kotlin/Native). Swift apps use the product above.
        .library(name: "ProfilingHarnessKit", type: .dynamic, targets: ["ProfilingHarness", "ProfilingHarnessC"])
    ],
    dependencies: [
        .package(name: "EmbraceIO", path: "../../..")
    ],
    targets: [
        .target(
            name: "ProfilingHarness",
            dependencies: [
                "ProfilingHarnessC",
                .product(name: "_EmbraceProfilingInternal", package: "EmbraceIO")
            ]
        ),
        // C, so the marker functions keep their frame pointers and are never tail-called; the marker
        // check depends on both.
        .target(
            name: "ProfilingHarnessC",
            cSettings: [
                .unsafeFlags(["-fno-omit-frame-pointer", "-mno-omit-leaf-frame-pointer", "-fno-optimize-sibling-calls"])
            ]
        ),
        // `swift run profharness-schema` prints report-schema.json, generated from Report.swift.
        .executableTarget(
            name: "profharness-schema",
            dependencies: ["ProfilingHarness"]
        ),
        // Turns a directory of reports into one table (`run.sh summarize`), decoding them with Report.swift's types.
        .target(
            name: "ProfilingHarnessSummary",
            dependencies: ["ProfilingHarness"]
        ),
        .executableTarget(
            name: "profharness-summarize",
            dependencies: ["ProfilingHarness", "ProfilingHarnessSummary"]
        ),
        .testTarget(
            name: "ProfilingHarnessTests",
            dependencies: ["ProfilingHarness", "ProfilingHarnessC", "ProfilingHarnessSummary"]
        )
    ]
)
