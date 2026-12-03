// swift-tools-version: 6.0
// Expose ArgoSpeech to revision-pinned SwiftPM consumers of this repository.
// The standalone package remains available under ArgoSpeech/.
import PackageDescription
import Foundation

let transcribePackagePath = ProcessInfo.processInfo.environment["ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE"]
let transcribeDependencies: [Package.Dependency] = transcribePackagePath.map { [.package(path: $0)] } ?? []
let engineDependencies: [Target.Dependency] = transcribePackagePath == nil
    ? [] : [.product(name: "TranscribeCpp", package: "swift")]

let package = Package(
    name: "ArgoSpeech",
    platforms: [.iOS(.v17), .macOS(.v15), .visionOS(.v2)],
    products: [
        .library(name: "ArgoSpeech", targets: ["ArgoSpeech"]),
        .executable(name: "argo-speech", targets: ["ArgoSpeechHarness"]),
    ],
    dependencies: transcribeDependencies,
    targets: [
        // Reuse the app's Foundation-only model lifecycle and its tests in CI.
        // Native MLX inference remains an iOS device check. The module name
        // matches the app so the same XCTest sources run in both environments.
        .target(name: "LuminaLog", path: "LocalModelCore/Sources"),
        .testTarget(name: "LocalModelCoreTests", dependencies: ["LuminaLog"],
                    path: "LocalModelCore/Tests"),
        .target(name: "ArgoSpeech", dependencies: engineDependencies,
                path: "ArgoSpeech/Sources/ArgoSpeech",
                swiftSettings: transcribePackagePath == nil ? [] : [.define("ARGOSPEECH_HAS_TRANSCRIBE_CPP")],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "ArgoSpeechHarness", dependencies: ["ArgoSpeech"],
                          path: "ArgoSpeech/Sources/ArgoSpeechHarness",
                          swiftSettings: transcribePackagePath == nil ? [] : [.define("ARGOSPEECH_HAS_TRANSCRIBE_CPP")]),
        .testTarget(name: "ArgoSpeechTests", dependencies: ["ArgoSpeech"],
                    path: "ArgoSpeech/Tests/ArgoSpeechTests",
                    resources: [.copy("Fixtures")],
                    swiftSettings: transcribePackagePath == nil ? [] : [.define("ARGOSPEECH_HAS_TRANSCRIBE_CPP")]),
    ]
)
