// swift-tools-version: 5.9
import PackageDescription

#if TUIST
    import ProjectDescription

    let packageSettings = PackageSettings(
        productTypes: [:]
    )
#endif

// Nothing comes in through Tuist's package integration: Project.swift adds the harness with Xcode's own, and says why.
let package = Package(
    name: "SampleApp",
    dependencies: []
)
