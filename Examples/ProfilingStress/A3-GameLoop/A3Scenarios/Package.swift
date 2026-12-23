// swift-tools-version: 6.0

import PackageDescription

// A3Scenarios: the game loop, its frame accounting and the scenarios of stress app A3 (a 120 Hz Metal game loop on the
// main thread), as a package so they build and run without the Tuist app around them: `xcodebuild test` on a simulator
// runs every scenario in the test runner's main thread (A3ScenariosTests). The app (../Project.swift) is a thin UIKit
// shell over this library.
//
// Swift 6 language mode (the tools version's default), as A2. iOS only: the loop is UIKit, QuartzCore and Metal.
let package = Package(
    name: "A3Scenarios",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(name: "A3Scenarios", targets: ["A3Scenarios"])
    ],
    dependencies: [
        .package(path: "../../ProfilingHarness")
    ],
    targets: [
        .target(
            name: "A3Scenarios",
            dependencies: [
                .product(name: "ProfilingHarness", package: "ProfilingHarness")
            ],
            // Copied as source and compiled when the loop starts (MTLDevice.makeLibrary(source:)), not at build time:
            // Xcode 26 and later build .metal files only with the separately downloaded Metal Toolchain, which a build
            // machine may not have.
            resources: [.copy("Shaders/Sprites.metal")]
        ),
        .testTarget(
            name: "A3ScenariosTests",
            dependencies: [
                "A3Scenarios",
                .product(name: "ProfilingHarness", package: "ProfilingHarness")
            ]
        )
    ]
)
