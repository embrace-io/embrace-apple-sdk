// swift-tools-version: 6.0

import PackageDescription

// A2Scenarios: the scenarios and measurements of stress app A2 (SwiftUI and Swift concurrency), as a package so they
// build and run without the Tuist app around them: `xcodebuild test` on a simulator runs every scenario in the test
// runner's main thread (A2ScenariosTests). The app (../Project.swift) is a thin shell over this library.
//
// Swift 6 language mode (the tools version's default), so the scenarios are written with complete concurrency checking,
// the way new code is. iOS only: the scenarios are SwiftUI and UIKit.
let package = Package(
    name: "A2Scenarios",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(name: "A2Scenarios", targets: ["A2Scenarios"])
    ],
    dependencies: [
        .package(path: "../../ProfilingHarness")
    ],
    targets: [
        .target(
            name: "A2Scenarios",
            dependencies: [
                .product(name: "ProfilingHarness", package: "ProfilingHarness")
            ]
        ),
        .testTarget(
            name: "A2ScenariosTests",
            dependencies: [
                "A2Scenarios",
                .product(name: "ProfilingHarness", package: "ProfilingHarness")
            ]
        )
    ]
)
