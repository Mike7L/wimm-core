// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Mirror the root manifest so the core package cannot pull Whisper back
// into otherwise light app/CLI builds.
let enableWhisperKit: Bool = {
    let env = ProcessInfo.processInfo.environment
    let enabled = ["1", "true", "yes"].contains(env["WIMM_ENABLE_WHISPERKIT"]?.lowercased() ?? "")
    let light = ["1", "true", "yes"].contains(env["WIMM_FAST_LIGHT_TRANSCRIPTION"]?.lowercased() ?? "")
    return enabled && !light
}()

var packageDependencies: [Package.Dependency] = [
    // On-device Parakeet ASR, including Ultra.
    .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.7"),
]
var infrastructureDependencies: [Target.Dependency] = [
    "WimmDomain",
    "WimmParakeetRuntime",
    "WimmTeraRuntime",
    .product(name: "FluidAudio", package: "FluidAudio"),
]
if enableWhisperKit {
    packageDependencies.append(.package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.14.0"))
    infrastructureDependencies.append(.product(name: "WhisperKit", package: "WhisperKit", condition: .when(platforms: [.macOS])))
}
let whisperSettings: [SwiftSetting] = enableWhisperKit ? [] : [.define("WIMM_DISABLE_WHISPERKIT")]

let package = Package(
    name: "WimmCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "WimmDomain", targets: ["WimmDomain"]),
        .library(name: "WimmParakeetRuntime", targets: ["WimmParakeetRuntime"]),
        .library(name: "WimmTeraRuntime", targets: ["WimmTeraRuntime"]),
        .library(name: "WimmInfrastructure", targets: ["WimmInfrastructure"]),
        .library(name: "WimmSecretary", targets: ["WimmSecretary"]),
    ],
    dependencies: packageDependencies,
    targets: [
        // MARK: - Core Domain (entities, ports, use cases — pure Swift)
        .target(
            name: "WimmDomain",
            dependencies: [],
            path: "Sources/WimmDomain",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // Minimal FluidAudio runtime for the standalone WimmParakeet helper binary.
        // Kept independent of WimmDomain/WimmInfrastructure/WimmStudio so app edits
        // never rebuild or re-sign the helper or invalidate its ANE compiled cache.
        .target(
            name: "WimmParakeetRuntime",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/WimmParakeetRuntime",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // Minimal Core ML + SQLite runtime for the standalone WimmTera helper binary.
        // Zero third-party dependencies so Studio/CLI/FluidAudio edits never rebuild
        // or re-sign WimmTera or invalidate its OS ANE compiled cache.
        .target(
            name: "WimmTeraRuntime",
            dependencies: [],
            path: "Sources/WimmTeraRuntime",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // MARK: - Infrastructure (Adapters)
        .target(
            name: "WimmInfrastructure",
            dependencies: infrastructureDependencies,
            path: "Sources/WimmInfrastructure",
            resources: [
                .process("Resources")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)] + whisperSettings
        ),

        // Secretary edits must not rebuild transcription, sync, or import.
        // Receipts and review paging stay in WimmInfrastructure: MCP get_note writes them.
        .target(
            name: "WimmSecretary",
            dependencies: ["WimmDomain", "WimmInfrastructure"],
            path: "Sources/WimmSecretary",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // MARK: - Tests
        // The root package exposes the same tests as WimmCoreTests to share
        // its build cache. Xcode loads both packages in one graph and requires
        // target names to be unique, even for test-only targets.
        .testTarget(
            name: "WimmCorePackageTests",
            dependencies: ["WimmDomain", "WimmParakeetRuntime", "WimmTeraRuntime", "WimmInfrastructure", "WimmSecretary"],
            path: "Tests/WimmCoreTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
