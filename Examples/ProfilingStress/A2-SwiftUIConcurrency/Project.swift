import ProjectDescription

// Stress app A2: SwiftUI and Swift concurrency (specs: apps/a02-swiftui-concurrency.md). A thin SwiftUI shell, in Swift 6
// language mode with complete concurrency checking, over the A2Scenarios package beside it, which holds the scenarios
// and their checks (and runs them without this app: A2Scenarios/Tests). A2UITests drives the app through the contract.
//
// The packages come in through Xcode's own package integration (`packages:`), not Tuist's (Tuist/Package.swift), as in
// SampleApp: the harness depends on this repository's root package by path, and Tuist's integration of a local package
// pulls in the root's test targets, which fails generation (Examples/AppSizeTester/Tuist/Package.swift explains it).
let project = Project(
    name: "A2",
    packages: [
        .package(path: "../ProfilingHarness"),
        .package(path: "A2Scenarios")
    ],
    targets: [
        .target(
            name: "A2",
            destinations: [.iPhone, .iPad],
            product: .app,
            bundleId: "io.embrace.profiling.A2",
            deploymentTargets: .iOS("15.0"),
            infoPlist: .extendingDefault(
                with: [
                    "UILaunchScreen": [
                        "UIColorName": "",
                        "UIImageName": ""
                    ],
                    // The embrace-apple-sdk commit for the report; pass PROF_ENGINE_COMMIT=<sha> to xcodebuild.
                    "ProfEngineCommit": "$(PROF_ENGINE_COMMIT)"
                ]
            ),
            sources: ["A2/Sources/**"],
            dependencies: [
                .package(product: "ProfilingHarness"),
                .package(product: "A2Scenarios")
            ],
            settings: .settings(
                base: [
                    "PROF_ENGINE_COMMIT": "",
                    "SWIFT_VERSION": "6.0",
                    "SWIFT_STRICT_CONCURRENCY": "complete"
                ]
            )
        ),
        .target(
            name: "A2UITests",
            destinations: [.iPhone, .iPad],
            product: .uiTests,
            bundleId: "io.embrace.profiling.A2UITests",
            deploymentTargets: .iOS("15.0"),
            sources: ["A2UITests/Sources/**"],
            dependencies: [
                .target(name: "A2")
            ],
            settings: .settings(
                base: [
                    "SWIFT_VERSION": "6.0",
                    "SWIFT_STRICT_CONCURRENCY": "complete"
                ]
            )
        )
    ],
    schemes: [
        .scheme(
            name: "A2",
            buildAction: .buildAction(targets: ["A2"]),
            testAction: .targets(["A2UITests"]),
            runAction: .runAction(executable: .executable("A2"))
        )
    ]
)
