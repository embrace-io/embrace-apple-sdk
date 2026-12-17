import ProjectDescription

// The profiling harness's sample app: a throwaway SwiftUI app that runs the harness's scenarios through the app
// contract (Examples/ProfilingStress/README.md), and the seed of A1.
//
// The harness comes in through Xcode's own package integration (`packages:`), not Tuist's (Tuist/Package.swift). The
// harness depends on this repository's root package by path, and Tuist's integration of a local package pulls in the
// root's test targets, which fails generation (Examples/AppSizeTester/Tuist/Package.swift explains it).
let project = Project(
    name: "SampleApp",
    packages: [
        .package(path: "../ProfilingHarness")
    ],
    targets: [
        .target(
            name: "SampleApp",
            destinations: [.iPhone, .iPad],
            product: .app,
            bundleId: "io.embrace.profiling.SampleApp",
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
            sources: ["SampleApp/Sources/**"],
            dependencies: [
                .package(product: "ProfilingHarness")
            ],
            settings: .settings(
                base: ["PROF_ENGINE_COMMIT": ""]
            )
        )
    ],
    schemes: [
        .scheme(
            name: "SampleApp",
            buildAction: .buildAction(targets: ["SampleApp"]),
            runAction: .runAction(executable: .executable("SampleApp"))
        )
    ]
)
