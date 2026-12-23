# Argo Private AI Journal — macOS

Native SwiftUI + AppKit macOS client for Argo Private AI Journal (`com.konradgnat.luminalog`, Universal Purchase with iOS, targeting macOS 15.0+ on Apple Silicon).

This client shares the core encryption, portable SQLCipher vault, persistence, AI/RAG networking, on-device speech (`ArgoSpeech` + `FluidAudio`), themes, and view models directly with [`ios/`](../ios/) so both platforms stay in strict 1:1 feature and security parity.

## Features (1:1 parity with iOS)

- **Authentication:** Sign in with Apple, Google Sign-In, Email & Password, and Sign-In with Ethereum (SIWE) via `ASWebAuthenticationSession` browser handoff (`myargoquest.com/wallet-handoff`).
- **Zero-knowledge encryption & cross-device unlock:** AES-256-GCM field and chunked media encryption. Uses the macOS Data Protection Keychain (`kSecUseDataProtectionKeychain`) so returning iOS users sharing the same Apple ID unlock automatically via iCloud Keychain, with 256-bit Recovery Code fallback.
- **All five journal entry types:** Text (with live dictation), segmented Voice, Photo (Webcam, Photos library, or disk import with Vision OCR), Video, and multi-page Handwritten (`hand`) entries with Markdown rendering.
- **Live on-device voice calls:** Silero VAD, Parakeet TDT 0.6B v3, and Kokoro TTS run locally on Apple Silicon via `FluidAudio` + `AVAudioEngine` voice processing; only turn text and context go to `/v1/ai/voice-turn`.
- **Desktop ergonomics:** Resizable `NavigationSplitView` sidebar, native macOS menu bar commands (`⌘N` new entry, `⌘1`–`⌘4` navigation, `⌘F` search), `NSSavePanel` / `NSSharingServicePicker` export, and full support for all 10 bundled Argo themes.

## Prerequisites

- macOS 15.0+ (Apple Silicon `arm64`)
- Xcode 16+ / 26+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

## Getting Started

### Demo Mode (no backend or credentials required)

```bash
cd macos
cp ArgoMac/Local.xcconfig.example ArgoMac/Local.xcconfig
xcodegen generate
open ArgoMac.xcodeproj
```

When `GoogleService-Info.plist` is absent, the app boots automatically in **demo mode** with in-memory mock services so you can build, run, and explore every screen with zero credentials.

### Connecting to Real Backends

1. Add your Firebase `GoogleService-Info.plist` to `macos/ArgoMac/Resources/GoogleService-Info.plist` (gitignored).
2. Copy `ArgoMac/Local.xcconfig.example` to `ArgoMac/Local.xcconfig` (gitignored) and populate `GOOGLE_REVERSED_CLIENT_ID`, `REVENUECAT_API_KEY`, `POSTHOG_API_KEY`, and `REOWN_PROJECT_ID`.
3. Re-run `xcodegen generate` and build the `ArgoMac` scheme in Xcode.

## Command-Line Build & Test

```bash
cd macos
xcodegen generate

# Debug build (unsigned, ideal for CI / local verification)
xcodebuild build \
  -project ArgoMac.xcodeproj \
  -scheme ArgoMac \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO

# Unit tests
xcodebuild test \
  -project ArgoMac.xcodeproj \
  -scheme ArgoMac \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:ArgoMacTests \
  CODE_SIGNING_ALLOWED=NO
```

## Release Archive (Mac App Store)

Confirm `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `macos/project.yml`, regenerate the Xcode project, and archive from a clean commit on `main`:

```bash
cd macos
xcodegen generate
xcodebuild archive \
  -project ArgoMac.xcodeproj \
  -scheme ArgoMac \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath /path/to/ArgoMac.xcarchive
```

See [`ARCHITECTURE.md`](./ARCHITECTURE.md) for the platform shim layer, sandbox entitlements, and Keychain design.
