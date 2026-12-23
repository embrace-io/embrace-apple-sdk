// swift-tools-version: 5.9
import PackageDescription

#if TUIST
    import ProjectDescription

    let packageSettings = PackageSettings(
        productTypes: [:]
    )
#endif

// Nothing comes in through Tuist's package integration: Project.swift adds the harness and A3Scenarios with Xcode's own, and says why.
let package = Package(
    name: "A3",
    dependencies: []
)
