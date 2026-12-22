import ProjectDescription

// Stress app A3: a 120 Hz game loop (specs: apps/a03-game-loop.md). A thin UIKit shell, in Swift 6 language mode with
// complete concurrency checking, over the A3Scenarios package beside it, which holds the render loop, the frame
// accounting and the scenarios (and runs them without this app: A3Scenarios/Tests). No SwiftUI and no MTKView: the
// scenarios draw into a CAMetalLayer from a CADisplayLink on the main run loop. A3UITests drives the app through the
// contract.
//
// The packages come in through Xcode's own package integration (`packages:`), not Tuist's (Tuist/Package.swift), as in
// A2 and SampleApp: the harness depends on this repository's root package by path, and Tuist's integration of a local
// package pulls in the root's test targets, which fails generation (Examples/AppSizeTester/Tuist/Package.swift explains
// it).
let project = Project(
    name: "A3",
    packages: [
        .package(path: "../ProfilingHarness"),
        .package(path: "A3Scenarios")
    ],
    targets: [
        .target(
            name: "A3",
            destinations: [.iPhone, .iPad],
            product: .app,
            bundleId: "io.embrace.profiling.A3",
            deploymentTargets: .iOS("15.0"),
            infoPlist: .extendingDefault(
                with: [
                    "UILaunchScreen": [
                        "UIColorName": "",
                        "UIImageName": ""
                    ],
                    // Lets a CADisplayLink on an iPhone with ProMotion ask for more than 60 Hz.
                    "CADisableMinimumFrameDurationOnPhone": true,
                    // A UIKit scene lifecycle: SceneDelegate builds the window and the menu.
                    "UIApplicationSceneManifest": [
                        "UIApplicationSupportsMultipleScenes": false,
                        "UISceneConfigurations": [
                            "UIWindowSceneSessionRoleApplication": [
                                [
                                    "UISceneConfigurationName": "Default Configuration",
                                    "UISceneDelegateClassName": "$(PRODUCT_MODULE_NAME).SceneDelegate"
                                ]
                            ]
                        ]
                    ],
                    // The embrace-apple-sdk commit for the report; pass PROF_ENGINE_COMMIT=<sha> to xcodebuild.
                    "ProfEngineCommit": "$(PROF_ENGINE_COMMIT)"
                ]
            ),
            sources: ["A3/Sources/**"],
            dependencies: [
                .package(product: "ProfilingHarness"),
                .package(product: "A3Scenarios")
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
            name: "A3UITests",
            destinations: [.iPhone, .iPad],
            product: .uiTests,
            bundleId: "io.embrace.profiling.A3UITests",
            deploymentTargets: .iOS("15.0"),
            sources: ["A3UITests/Sources/**"],
            dependencies: [
                .target(name: "A3")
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
            name: "A3",
            buildAction: .buildAction(targets: ["A3"]),
            testAction: .targets(["A3UITests"]),
            runAction: .runAction(executable: .executable("A3"))
        )
    ]
)
