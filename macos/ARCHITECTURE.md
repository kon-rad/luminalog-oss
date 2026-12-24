# Argo for macOS — Architecture

Argo for macOS (`macos/`) is a native SwiftUI + AppKit desktop client that shares ~90% of its Swift source code with the iOS client (`ios/LuminaLog/`) and the repository-level Swift packages (`ArgoSpeech/`, `LocalModelCore/`).

## 1. Shared-Core Strategy (Preventing iOS ↔ macOS Drift)

Instead of duplicating the iOS codebase, `macos/project.yml` compiles:
1. **`macos/ArgoMac/`**: macOS app entry (`ArgoMacApp`), `NSApplicationDelegate` (`MacAppDelegate`), desktop navigation shell (`MacRootView`), menu bar shortcuts (`MacCommands`), macOS camera/webcam sheets (`MacCameraCapture`), browser-handoff SIWE (`MacWalletConnectService`), and macOS SwiftUI shims (`MacSwiftUIShims`).
2. **`../ios/LuminaLog/`** (excluding the 6 iOS-only entry/UIKit wrapper files): all encryption, SQLCipher/GRDB portable vault, Firestore/API repositories, RAG retrieval, speech/voice pipelines, models, view models, themes, and SwiftUI views.
3. **`../ios/LuminaLog/Shared/Platform/PlatformCompat.swift`**: thin cross-platform abstractions (`PlatformImage`, `PlatformPasteboard`, `PlatformApplication`, `PlatformActivitySheet`, `PlatformBackgroundActivity`) compiled by both targets.

`PRODUCT_MODULE_NAME` is set to `LuminaLog` on both platforms so unit tests and shared helpers resolve identical module symbols.

## 2. Authentication & Zero-Knowledge Key Continuity

- **Sign in with Apple:** Uses `ASAuthorizationController` anchored to the active `NSWindow` with the same SHA-256 nonce and Firebase `OAuthProvider.appleCredential` flow as iOS.
- **Google Sign-In:** Uses `GoogleSignIn` 8.0.0's native macOS presenter (`signIn(withPresenting: NSWindow)`) and handles redirect callbacks via `.onOpenURL`.
- **Email & Password:** Shared `FirebaseAuthService` path (sign-in, create account, password reset, re-authentication for account deletion).
- **Sign-In with Ethereum (SIWE):** `reown-swift` 1.8.0 imports `UIKit` unconditionally, so macOS implements the identical `WalletConnectService` protocol in `MacWalletConnectService` via `ASWebAuthenticationSession` → `https://myargoquest.com/wallet-handoff` → `com.konradgnat.luminalog://wallet-callback` with per-request CSRF `state` verification. This powers SIWE sign-in, wallet linking, deletion proof, and EOA key-wrap unlock through the exact same `WalletSignInFlow` and `/v1/auth/siwe/*` endpoints.
- **Data Protection Keychain & iCloud KEK Sync:** On macOS, `SyncedKeychainStore` and `KeychainStore` set `kSecUseDataProtectionKeychain = true`. Paired with Universal Purchase (`com.konradgnat.luminalog`) and the `keychain-access-groups` entitlement, returning iOS users receive their iCloud Keychain KEK (`com.konradgnat.luminalog.kek`) automatically without re-entering their 256-bit recovery code.

## 3. Audio, Speech & Media Adaptations

- **No `AVAudioSession` on macOS:** Audio recording (`SegmentRecorder`, `AudioRecorderController`), live dictation (`AppleSpeechTranscriber`), playback (`AudioPlayerController`), and live voice calls (`VoiceAudioIO`) guard `AVAudioSession` calls to iOS and run directly on CoreAudio / `AVAudioEngine` (with `inputNode.setVoiceProcessingEnabled(true)` for echo cancellation and `.AVAudioEngineConfigurationChange` for audio device switches).
- **Sleep / Lid-Close Handling:** `RecordingSession` observes `NSWorkspace.willSleepNotification` on macOS to pause active recordings safely; `PlatformApplication.setIdleTimerDisabled(_:)` creates an `IOPMAssertion` during live calls and recordings.
- **Camera & Media Import:** `MacCameraCapture` wraps `AVCaptureSession` (supporting built-in FaceTime cameras and Continuity Camera) alongside `NSOpenPanel` disk import and SwiftUI `PhotosPicker`.
- **Export & Photo Saving:** `PhotoSaver` uses `NSSavePanel` and `PlatformActivitySheet` wraps `NSSharingServicePicker`, `NSPasteboard`, and `NSSavePanel` so the app does not require the Photos Library sandbox entitlement.

## 4. App Sandbox & Mac App Store Entitlements

Declared in `macos/project.yml` (`ArgoMac/Resources/ArgoMac.entitlements`):

| Entitlement | Purpose |
|---|---|
| `com.apple.security.app-sandbox` | Mandatory for Mac App Store distribution. |
| `com.apple.security.network.client` | HTTPS to `api.luminalog.com`, Firebase, S3 encrypted media, RevenueCat, and on-device model downloads. |
| `com.apple.security.device.audio-input` | Voice journal capture, dictation, and live voice calls. |
| `com.apple.security.device.camera` | Photo, handwritten page, and video journal capture. |
| `com.apple.security.files.user-selected.read-write` | User-initiated `NSOpenPanel` media import and `NSSavePanel` export. |
| `com.apple.developer.applesignin` | Sign in with Apple. |
| `keychain-access-groups` | Sandboxed Data Protection Keychain for Firebase Auth and iCloud Keychain KEK sync with iOS. |

## 5. Privacy & Analytics Parity

`macos/` bundles the shared `PrivacyInfo.xcprivacy` (`NSPrivacyTracking = false`, empty `NSPrivacyTrackingDomains`). PostHog analytics route exclusively through `https://api.luminalog.com/v1/ph`.
