// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import PackageDescription

#if TUIST
    import ProjectDescription

    let packageSettings = PackageSettings(
        productTypes: [
            "KSCrash": .framework,
            "OpenTelemetrySdk": .framework,
            "OpenTelemetryApi": .framework
        ]
    )
#endif

let package = Package(
    name: "EmbraceIO",
    platforms: [
        .iOS(.v15), .tvOS(.v15), .macOS(.v13), .watchOS(.v9)
    ],
    products: [
        .library(name: "EmbraceIO", targets: ["EmbraceIO"]),
        .library(name: "EmbraceCore", targets: ["EmbraceCore", "EmbraceConfiguration"]),
        .library(name: "EmbraceSemantics", targets: ["EmbraceSemantics"]),
        .library(name: "EmbraceMacros", targets: ["EmbraceMacros", "EmbraceCore"]),
        .library(name: "EmbraceKSCrashBacktraceSupport", targets: ["EmbraceKSCrashBacktraceSupport"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/kstenerud/KSCrash",
            exact: "2.6.0"
        ),
        .package(
            url: "https://github.com/open-telemetry/opentelemetry-swift-core",
            from: "2.1.1"
        ),
        .package(
            url: "https://github.com/swiftlang/swift-syntax.git",
            "509.0.0"..<"605.0.0"
        )
    ],
    targets: [

        // main target ---------------------------------------------------------------
        .target(
            name: "EmbraceIO",
            dependencies: [
                "EmbraceCaptureService",
                "EmbraceConfiguration",
                "EmbraceCore",
                "EmbraceCommonInternal",
                "EmbraceSemantics",
                "EmbraceCrash",
                "EmbraceCrashlyticsSupport",
                "EmbraceKSCrashBacktraceSupport",
                "EmbraceOTelBridge"
            ]
        ),

        .testTarget(
            name: "EmbraceIOTests",
            dependencies: [
                "EmbraceIO",
                "EmbraceCore",
                "EmbraceCommonInternal",
                "EmbraceOTelBridge",
                "EmbraceKSCrashBacktraceSupport",
                "TestSupport",
                "TestSupportObjc",
                .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core")
            ]
        ),

        // core ----------------------------------------------------------------------
        .target(
            name: "EmbraceCore",
            dependencies: [
                "EmbraceCaptureService",
                "EmbraceCommonInternal",
                "EmbraceConfigInternal",
                "EmbraceConfiguration",
                "EmbraceKSCrashBacktraceSupport",
                "EmbraceStorageInternal",
                "EmbraceUploadInternal",
                "EmbraceObjCUtilsInternal",
                "EmbraceSemantics"
            ],
            resources: [
                .copy("PrivacyInfo.xcprivacy")
            ]
        ),

        .testTarget(
            name: "EmbraceCoreTests",
            dependencies: [
                "EmbraceCore",
                "TestSupport",
                "TestSupportObjc"
            ],
            resources: [
                .copy("Mocks/")
            ]
        ),

        // common --------------------------------------------------------------------
        .target(
            name: "EmbraceCommonInternal",
            dependencies: [
                "EmbraceSemantics",
                "EmbraceAtomicsShim"
            ],
            exclude: ["Atomic/README.md"]
        ),
        .testTarget(
            name: "EmbraceCommonInternalTests",
            dependencies: [
                "EmbraceCommonInternal",
                "TestSupport"
            ]
        ),

        // atomics ------------------------------------------------------------------
        .target(
            name: "EmbraceAtomicsShim",
            publicHeadersPath: "include"
        ),

        // semantics -----------------------------------------------------------------
        .target(
            name: "EmbraceSemantics"
        ),
        .testTarget(
            name: "EmbraceSemanticsTests",
            dependencies: [
                "TestSupport"
            ]
        ),

        // capture service -----------------------------------------------------------
        .target(
            name: "EmbraceCaptureService",
            dependencies: [
                "EmbraceSemantics",
                "EmbraceCommonInternal",
                "EmbraceConfiguration"
            ]
        ),
        .testTarget(
            name: "EmbraceCaptureServiceTests",
            dependencies: [
                "EmbraceCaptureService",
                "TestSupport"
            ]
        ),

        // config --------------------------------------------------------------------
        .target(
            name: "EmbraceConfiguration",
            dependencies: ["EmbraceSemantics"]
        ),

        .testTarget(
            name: "EmbraceConfigurationTests",
            dependencies: [
                "EmbraceConfiguration"
            ]
        ),

        .target(
            name: "EmbraceConfigInternal",
            dependencies: [
                "EmbraceCommonInternal",
                "EmbraceConfiguration"
            ]
        ),

        .testTarget(
            name: "EmbraceConfigInternalTests",
            dependencies: [
                "EmbraceConfigInternal",
                "TestSupport"
            ],
            resources: [
                .copy("Fixtures")
            ]
        ),

        // OTel bridge ---------------------------------------------------------------
        .target(
            name: "EmbraceOTelBridge",
            dependencies: [
                "EmbraceCommonInternal",
                "EmbraceSemantics",
                .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core")
            ]
        ),
        .testTarget(
            name: "EmbraceOTelBridgeTests",
            dependencies: [
                "EmbraceOTelBridge",
                "EmbraceSemantics",
                "EmbraceCommonInternal",
                .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core"),
                "TestSupport"
            ]
        ),

        // storage -------------------------------------------------------------------
        .target(
            name: "EmbraceStorageInternal",
            dependencies: [
                "EmbraceCommonInternal",
                "EmbraceCoreDataInternal",
                "EmbraceSemantics"
            ]
        ),
        .testTarget(
            name: "EmbraceStorageInternalTests",
            dependencies: ["EmbraceStorageInternal", "EmbraceCoreDataInternal", "TestSupport"],
            resources: [
                .copy("Mocks/")
            ]
        ),

        // upload --------------------------------------------------------------------
        .target(
            name: "EmbraceUploadInternal",
            dependencies: [
                "EmbraceCommonInternal",
                "EmbraceCoreDataInternal"
            ]
        ),
        .testTarget(
            name: "EmbraceUploadInternalTests",
            dependencies: [
                "EmbraceUploadInternal",
                "EmbraceCoreDataInternal",
                "TestSupport"
            ]
        ),

        // core data -----------------------------------------------------------------
        .target(
            name: "EmbraceCoreDataInternal",
            dependencies: [
                "EmbraceCommonInternal",
                "EmbraceObjCUtilsInternal"
            ]
        ),
        .testTarget(
            name: "EmbraceCoreDataInternalTests",
            dependencies: [
                "EmbraceCommonInternal",
                "TestSupport"
            ]
        ),

        // macros support -----------------------------------------------------------
        .macro(
            name: "EmbraceMacroPlugin",
            dependencies: [
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax")
            ],
            path: "Sources/EmbraceMacros/Plugins"
        ),
        .target(
            name: "EmbraceMacros",
            dependencies: [
                "EmbraceMacroPlugin",
                "EmbraceCore"
            ],
            path: "Sources/EmbraceMacros/Source"
        ),
        .testTarget(
            name: "EmbraceMacrosTests",
            dependencies: [
                "EmbraceMacroPlugin",
                "EmbraceIO",
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax")
            ]
        ),

        // kscrash support  -------------------------------------------------------
        .target(
            name: "EmbraceCrash",
            dependencies: [
                "EmbraceCommonInternal",
                .product(name: "Recording", package: "KSCrash")
            ],
            path: "Sources/ThirdParty/EmbraceKSCrashSupport"
        ),
        .target(
            name: "EmbraceKSCrashBacktraceSupport",
            dependencies: [
                "EmbraceCommonInternal",
                .product(name: "DemangleFilter", package: "KSCrash"),
                .product(name: "Recording", package: "KSCrash")
            ],
            path: "Sources/ThirdParty/EmbraceKSCrashBacktraceSupport"
        ),
        .testTarget(
            name: "EmbraceCrashTests",
            dependencies: ["EmbraceCore", "EmbraceCrash", "EmbraceCommonInternal", "TestSupport"],
            resources: [
                .copy("Mocks/")
            ]
        ),

        // crashlytics support  -------------------------------------------------------
        .target(
            name: "EmbraceCrashlyticsSupport",
            dependencies: [
                "EmbraceCommonInternal"
            ],
            path: "Sources/ThirdParty/EmbraceCrashlyticsSupport"
        ),
        .testTarget(
            name: "EmbraceCrashlyticsSupportTests",
            dependencies: ["EmbraceCrashlyticsSupport", "EmbraceCommonInternal", "TestSupport"],
            path: "Tests/ThirdParty/EmbraceCrashlyticsSupportTests"
        ),

        // Utilities
        .target(
            name: "EmbraceObjCUtilsInternal"
        ),
        .testTarget(
            name: "EmbraceObjCUtilsInternalTests",
            dependencies: ["EmbraceObjCUtilsInternal", "TestSupport"]
        ),

        // profiling ----------------------------------------------------------------
        .target(
            name: "EmbraceProfilingSampler",
            exclude: ["PROFILING-DISK-FORMAT.md", "PROFILING-THREAD-STATE.md"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "EmbraceProfiling",
            dependencies: [
                "EmbraceProfilingSampler",
                "EmbraceAtomicsShim"
            ],
            exclude: ["ARCHITECTURE.md", "DECISIONS.md", "USAGE.md"]
        ),
        .testTarget(
            name: "EmbraceProfilingTests",
            dependencies: [
                "EmbraceProfiling",
                "EmbraceProfilingSampler",
                "EmbraceProfilingTestSupport",
                "EmbraceProfilingTestSupportNoFP",
                "EmbraceProfilingTestSupportSwift",
                .product(name: "Recording", package: "KSCrash")
            ]
        ),
        .target(
            name: "EmbraceProfilingTestSupport",
            dependencies: ["EmbraceProfilingSampler"],
            path: "Tests/EmbraceProfilingTestSupport"
        ),
        // The engine's Swift test helpers (resetForTesting and friends), shared by the profiling test
        // targets. It reaches the engine's internals through `@testable import`, as TestSupport does.
        .target(
            name: "EmbraceProfilingTestSupportSwift",
            dependencies: ["EmbraceProfiling", "EmbraceProfilingSampler", "EmbraceProfilingTestSupport"],
            path: "Tests/EmbraceProfilingTestSupportSwift"
        ),
        .target(
            name: "EmbraceProfilingTestSupportNoFP",
            path: "Tests/EmbraceProfilingTestSupportNoFP",
            cSettings: [.unsafeFlags(["-fomit-frame-pointer"])]
        ),
        .testTarget(
            name: "EmbraceProfilingSamplerTests",
            dependencies: ["EmbraceProfilingSampler", "EmbraceProfilingTestSupport"]
        ),

        // profiling stress: S1 kill-and-recover fuzz (macOS only: its sources are under `#if os(macOS)`,
        // so on the other platforms, which the EmbraceIO-Package scheme also builds, the helper and S1 build
        // to nothing) and S2 API model fuzz (every platform but watchOS). The stress tests skip unless
        // EMBRACE_RUN_STRESS=1 (see Tests/EmbraceProfilingStressTests/S1Settings.swift and
        // ModelFuzz/S2Settings.swift).
        .target(
            name: "EmbraceProfilingStressMarker",
            path: "Tests/EmbraceProfilingStressMarker",
            cSettings: [.unsafeFlags(["-fno-omit-frame-pointer"])]
        ),
        .executableTarget(
            name: "EmbraceProfilingStressHelper",
            dependencies: ["EmbraceProfiling", "EmbraceProfilingStressMarker"],
            path: "Tests/EmbraceProfilingStressHelper"
        ),
        .testTarget(
            name: "EmbraceProfilingStressTests",
            // The helper is a dependency so that building the tests builds it; the tests run it as a
            // separate process and never call into it.
            dependencies: [
                "EmbraceProfiling",
                "EmbraceProfilingSampler",
                "EmbraceProfilingTestSupport",
                "EmbraceProfilingTestSupportSwift",
                "EmbraceProfilingStressHelper"
            ]
        ),

        // test support --------------------------------------------------------------
        .target(
            name: "TestSupport",
            dependencies: [
                "EmbraceCore",
                "EmbraceCommonInternal",
                "EmbraceUploadInternal",
                .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core")
            ],
            path: "Tests/TestSupport",
            exclude: ["Objc"]
        ),
        .target(
            name: "TestSupportObjc",
            dependencies: ["EmbraceObjCUtilsInternal"],
            path: "Tests/TestSupport/Objc"
        )
    ]
)
