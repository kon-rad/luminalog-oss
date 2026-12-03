# ArgoSpeech

Local speech recognition contracts, portable context profiles, deterministic correction, optional transcript history and authenticated archives. This package is part of the Argo Journal repository. The host owns microphone capture, account state and journal encryption.

`swift test --package-path ArgoSpeech` runs the package checks. `python3 ArgoSpeech/interop/check_profile.py` runs the platform-neutral v1 profile fixture check; the script has no network dependency.

The macOS command-line harness runs `swift run --package-path ArgoSpeech argo-speech apple <audio-file> [profile.json]` on macOS 26. With the native binding enabled, replace `apple` with `cpp`. It prints raw and corrected text locally and keeps no history.

`AppleDictationEngine` is available on iOS and macOS 26 or later and performs local recognition. The iOS host's file transcription pilot is disabled by default; a developer can enable the `argospeech.localFilePilot` user default. It reads terminology only from a directory scoped by the signed-in account's hashed ID. Older systems report that the pilot is unavailable when enabled. Live microphone dictation still uses the existing host path.

On a physical iPhone, the targeted `LuminaLogTests/ArgoSpeechDeviceSmokeTests` tests synthesize a phrase locally and check both the Apple adapter and the opt-in host file path. They do not create journal entries or retain a microphone recording.

The `TranscribeCppEngine` source is compiled only when `ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE` points to the upstream `bindings/swift` package and its `TranscribeCpp.xcframework` has been built. Run `bash ArgoSpeech/scripts/build-transcribe-cpp.sh` to build a pinned native checkout; set the printed environment variable for `swift test` or `swift run`. Set `TRANSCRIBE_XCFRAMEWORK_SLICES=macos` for a Mac-only local check. The engine downloads the pinned Parakeet Unified Q4 model on first use and checks its 477,274,496-byte size and SHA-256. Word timings are returned when the native run exposes them; the buffered stream may return text without word timings. The upstream Swift binding's standalone package is not yet published. Do not add a model or XCFramework to this public repository.

Profile JSON is readable and contains personal terminology. Export it only at the user's request. Full archives require a caller-supplied 32-byte recovery key and use AES-GCM authentication. The host must store or present that key separately. History is disabled when no `SpeechHistoryStore` is supplied; audio is retained only through an explicit `saveAudio` call.

## Swift Package Manager consumers

The repository-root `Package.swift` exposes the same `ArgoSpeech` product for revision-pinned remote dependencies. The standalone `ArgoSpeech/Package.swift` remains the local iOS host integration. Both manifests support iOS 17, macOS 15 and visionOS 2; Apple Dictation requires a compatible operating-system version.

External clients can depend on `https://github.com/kon-rad/luminalog-oss.git` at an immutable revision and select `.product(name: "ArgoSpeech", package: "luminalog-oss")`. No journal app, server, credentials or microphone capture is included in the speech target. Run `swift test` from the repository root to verify the remote-consumer entry point.
