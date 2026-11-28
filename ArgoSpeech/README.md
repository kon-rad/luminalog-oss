# ArgoSpeech

Local speech recognition contracts, portable context profiles, deterministic correction, optional transcript history and authenticated archives. This package is part of the Argo Journal repository. The host owns microphone capture, account state and journal encryption.

`swift test --package-path ArgoSpeech` runs the package checks. `python3 ArgoSpeech/interop/check_profile.py` runs the platform-neutral v1 profile fixture check; the script has no network dependency.

`AppleDictationEngine` is available on iOS and macOS 26 or later and performs local recognition. The iOS host's file transcription pilot is disabled by default; a developer can enable the `argospeech.localFilePilot` user default. Older systems report that the pilot is unavailable when enabled. Live microphone dictation still uses the existing host path.

The `TranscribeCppEngine` source is compiled only when `ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE` points to the upstream `bindings/swift` package and its `TranscribeCpp.xcframework` has been built. It downloads the pinned Parakeet Unified Q4 model on first use and checks its 477,274,496-byte size and SHA-256. The upstream Swift binding's standalone package is not yet published. Do not add a model or XCFramework to this public repository.

Profile JSON is readable and contains personal terminology. Export it only at the user's request. Full archives require a caller-supplied 32-byte recovery key and use AES-GCM authentication. The host must store or present that key separately. History is disabled when no `SpeechHistoryStore` is supplied; audio is retained only through an explicit `saveAudio` call.
