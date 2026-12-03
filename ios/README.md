# Argo (iOS)

AI-powered journaling app. Native SwiftUI, iOS 17+.

## What's implemented

- **Auth** — Sign in with Apple + Google Sign-In (Firebase Auth), session
  routing, first-sign-in user document seeding.
- **Home** — time-aware greeting, AI daily-prompt hero card, streak/word
  stat cards, latest 10 entries with live updates.
- **Journal list** — search, type filter chips, date-grouped sections,
  infinite scroll with filter-aware page chaining, load-failure retry state.
- **Journal detail** — Main / Insights / Prompts tabs across the four entry
  types (text, voice, video, image), media viewers, audio playback,
  on-demand AI summary/insights/prompts.
- **Create entry** — rich editor, live dictation (Apple Speech), camera and
  library photo/video capture, audio recording, Vision OCR on images, save
  pipeline with media upload + streak/word stats transaction.
- **Chats** — chat list, streaming text chat with the AI companion
  (journal-aware via the proxy), auto-titling.
- **Voice call** — immersive call screen (breathing orb, live transcript,
  mute/end controls) saving a transcript chat; on-device speech (FluidAudio) behind a protocol.
- **Profile & settings** — editable display name/bio/avatar (downscaled JPEG
  upload), subscription row, sign out, two-step account deletion.
- **Paywall** — RevenueCat-backed offerings, purchase + restore flows driven
  by an entitlement stream (demo mock included).

## Local model conversations

Open **Settings > AI settings > Local** on a compatible physical iPhone. Download a curated model, then select it for new text chats and regular voice calls. Hosted AI is the initial default. Existing conversations keep their model; a synced local conversation needs its pinned model installed before it can continue. Missing assets or inference errors never switch that conversation to hosted generation.

| Model | Download | Estimated minimum physical memory, text / voice |
|---|---:|---|
| Qwen3 0.6B, 4-bit | 328 MB | 4.5 GB / 5 GB |
| Qwen3 1.7B, 4-bit | 980 MB | 7 GB / 9 GB |

The smaller eligible model is recommended for voice. These memory gates are conservative estimates, not measured peak usage or a guarantee of call performance. The simulator cannot run native inference. Downloads require additional staging space and are verified against pinned sizes and SHA-256 digests. Model binaries stay on the device; encrypted journal and conversation records keep normal cloud sync.

Local context covers entries available in the device cache. Life Story Interviews require Hosted AI, and other journal analysis continues to use provider settings. Chats show pending or unconfirmed sync changes; an issue receipt cannot reconstruct text that the server rejected.

## On-device conversation privacy and client versions

On a supported client, local text and voice read cached journal context on the device. Encrypted conversations still sync to Firestore. Continuing a synced local conversation requires a compatible iPhone client and its selected model.

A mixed-version rollout needs special care. An older client can include an excerpt from a local transcript as context for a different hosted conversation, or send an unlabelled search query for embedding. The server cannot identify the source of that plaintext from these legacy requests. Coordinate client updates, the provenance-aware server routes and Firestore rules before enabling local creation for accounts using multiple clients.

## Demo mode

Without a `GoogleService-Info.plist`, every service is a local mock: seeded
journal entries, profile, chats, scripted AI replies/streaming, fake voice
call, simulated subscription purchases, and local media handling. The full UI
is usable offline with nothing leaving the device (see
[Firebase config & demo mode](#firebase-config--demo-mode) and the
`-demo-signed-in` / `-demo-tab-<name>` launch arguments).

## What needs real configuration

| Piece | Where |
|---|---|
| Firebase (Auth + Firestore) | `GoogleService-Info.plist` in `LuminaLog/Resources/` (gitignored), then `xcodegen generate` |
| Google Sign-In redirect | `GOOGLE_REVERSED_CLIENT_ID` build setting in `project.yml` |
| AI/media proxy | `LUMINALOG_API_URL` Info.plist key (set in `project.yml`, defaults to `http://localhost:3200`) — chat, summaries, prompts, media uploads |
| RevenueCat | `REVENUECAT_API_KEY` Info.plist key (add it in `project.yml`); without it the demo subscription mock is used |
| Voice calls | `LocalVoiceCallService` runs speech on device (Silero VAD, Parakeet, Kokoro via FluidAudio) and posts each turn's text to `/v1/ai/voice-turn`. The speech models download on the first call; demo mode uses `MockVoiceCallService` |

## Tests

96 unit tests (`LuminaLogTests`) covering view models, models
(Codable/Firestore round-trips), streak math, and the mock services:

```sh
xcodebuild test -project LuminaLog.xcodeproj -scheme LuminaLog \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  -only-testing LuminaLogTests
```

## Requirements

- Xcode with Swift 6.3 or newer for the pinned MLX Swift LM packages (verified with Xcode 27.2). The app deployment target remains iOS 17; local inference also requires a supported physical device.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Generate the project

The `.xcodeproj` is generated from `project.yml` and is **not** committed.

```sh
cd ios-luminalog
xcodegen generate
open LuminaLog.xcodeproj
```

## Build from the command line

```sh
xcodebuild -project LuminaLog.xcodeproj \
  -scheme LuminaLog \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  build
```

The first build resolves the Firebase/RevenueCat/GoogleSignIn Swift packages and
can take several minutes.

## Firebase config & demo mode

The real `GoogleService-Info.plist` is **never committed** (it is gitignored).

- **With Firebase:** drop your `GoogleService-Info.plist` into
  `LuminaLog/Resources/` and re-run `xcodegen generate`. The app detects it at
  launch and calls `FirebaseApp.configure()`.
- **Without Firebase (demo mode):** the app builds and runs normally, shows a
  "Demo Mode" badge, and all services use local mocks. No network or Firebase
  setup is required to develop UI.

The switch lives in `LuminaLog/App/AppConfig.swift`
(`AppConfig.isFirebaseConfigured`).

### Screenshots/dev: skip sign-in with `-demo-signed-in`

In demo mode the app normally starts on the sign-in screen. For screenshot
automation (or just faster dev loops), launch with the `-demo-signed-in`
argument and the mock auth starts already signed in, landing directly on Home:

```sh
xcrun simctl launch booted com.konradgnat.luminalog -demo-signed-in
```

In Xcode, add `-demo-signed-in` under *Scheme → Run → Arguments Passed On
Launch*. The hook lives in `AppServices.mocks()` and only affects mock wiring —
it does nothing when Firebase is configured.

### Firestore composite index

The journals query (`userId ==` + `order by createdAt desc` on the `journals`
collection) requires a Firestore **composite index**. Without it the snapshot
listener fails (the error is logged under the `firestore` OSLog category) and
the journal list stays empty. Create it in the Firebase console — Firestore
logs a direct creation link on first failure — or add it to
`firestore.indexes.json`:

| Collection | Fields                          |
|------------|---------------------------------|
| `journals` | `userId` ASC, `createdAt` DESC  |

## Authentication

With Firebase configured, the sign-in screen offers **Sign in with Apple** and
**Google Sign-In**. Without it (demo mode) both providers are hidden and an
"Explore in Demo Mode" button signs in with the local mocks.

### Enabling Google Sign-In

Google Sign-In needs the **reversed client id** from your
`GoogleService-Info.plist` registered as a URL scheme so the OAuth redirect
returns to the app. The id is per-project and the plist is not committed, so it
is not hardcoded — wire it up manually:

1. Create your local config from the template:
   `cp LuminaLog/Local.xcconfig.example LuminaLog/Local.xcconfig`.
2. Open your `GoogleService-Info.plist`, copy the `REVERSED_CLIENT_ID` value
   (looks like `com.googleusercontent.apps.1234567890-abc...`), and set it as
   `GOOGLE_REVERSED_CLIENT_ID` in `LuminaLog/Local.xcconfig`.
3. Re-run `xcodegen generate`.

`Local.xcconfig` is gitignored, so your per-project id stays out of this
open-source repo. Leaving it empty (or skipping the copy) leaves the URL scheme
inert — Google Sign-In is simply hidden, and everything else still works.

The `CFBundleURLTypes` entry in `project.yml` references
`$(GOOGLE_REVERSED_CLIENT_ID)` — supplied by `Local.xcconfig` — and
`LuminaLogApp` forwards opened URLs to `GIDSignIn.sharedInstance.handle(_:)`.
The OAuth client id itself is read at runtime from
`FirebaseApp.app()?.options.clientID` — no extra config needed.

### Sign in with Apple

The target carries the `com.apple.developer.applesignin` entitlement
(`LuminaLog/Resources/LuminaLog.entitlements`, generated from `project.yml`).
Building for a **device** requires a paid Apple Developer team with the
"Sign in with Apple" capability enabled for the bundle id. Simulator builds
with `CODE_SIGNING_ALLOWED=NO` are unaffected.

## Project layout

```
LuminaLog/
├── App/        # App entry point, AppConfig, root view
├── Core/       # Auth, Networking, Persistence, Media, Speech, OCR, Subscriptions, Voice
├── Features/   # Home, JournalList, JournalDetail, CreateEntry, Chats, Profile
├── Shared/     # Design system (Theme.swift) and shared components
└── Resources/  # Info.plist, assets
```
