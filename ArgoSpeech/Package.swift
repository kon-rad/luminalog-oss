// swift-tools-version: 6.0
import PackageDescription
import Foundation

let transcribePackagePath = ProcessInfo.processInfo.environment["ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE"]
let transcribeDependencies: [Package.Dependency] = transcribePackagePath.map { [.package(path: $0)] } ?? []
let engineDependencies: [Target.Dependency] = transcribePackagePath == nil
    ? [] : [.product(name: "TranscribeCpp", package: "swift")]

let package = Package(
    name: "ArgoSpeech",
    platforms: [.iOS(.v17), .macOS(.v15)],
    products: [.library(name: "ArgoSpeech", targets: ["ArgoSpeech"])],
    dependencies: transcribeDependencies,
    targets: [
        .target(name: "ArgoSpeech", dependencies: engineDependencies,
                swiftSettings: transcribePackagePath == nil ? [] : [.define("ARGOSPEECH_HAS_TRANSCRIBE_CPP")],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "ArgoSpeechTests", dependencies: ["ArgoSpeech"], resources: [.copy("Fixtures")]),
    ]
)
