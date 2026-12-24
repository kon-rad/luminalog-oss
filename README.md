# Argo

[Download Argo Private AI Journal on the App Store](https://apps.apple.com/us/app/argo-private-ai-journal/id6781137459)

A private journaling app with an AI companion that remembers everything you said and challenges you.
Write, speak, or capture your days; Argo transcribes voice and video on-device, encrypts
every entry under a key unique to you, and uses retrieval-augmented AI to summarize entries,
surface insights, suggest prompts, and let you chat with your own history.

This monorepo holds the full stack: native SwiftUI iOS and macOS apps, a Node/TypeScript proxy API, and the
marketing landing page.

> **Devcon 8 Mumbai 2026 slides:** [Set up your company of agents, the workshop deck](https://myargoquest.com/devcon-2026-slides)

> **Status:** open source, actively developed. Contributions welcome — see
> [Contributing](#contributing).

## Features

- **Four entry types** — text, voice, video, and photo. Voice/video are transcribed on-device.
- **Per-user encryption at rest** — journal text, transcripts, AI output, chat, biography, and
  media bytes are encrypted with a per-user AES-256-GCM data key (envelope encryption).
- **AI summaries, insights & prompts** — generated per entry via the proxy API.
- **Chat with your journal** — retrieval-augmented chat grounded in your own entries (RAG over a
  vector store).
- **Writing stats** show daily progress and total words.
- **Demo mode** — the iOS app runs against in-memory mocks with no backend or credentials.

## Layout

| Path        | What it is |
|-------------|------------|
| `ios/`      | SwiftUI iOS app (XcodeGen project; Firebase Auth, S3 vault, RevenueCat, on-device voice via FluidAudio). |
| `macos/`    | Native SwiftUI macOS app (XcodeGen project, Apple Silicon, macOS 15+, Universal Purchase with iOS; shares core crypto, vault, and views with `ios/`). |
| `server/`   | Node + TypeScript proxy API (AI, RAG/Chroma, S3 media, transcription, per-user key service). |
| `web/`      | Next.js web app. Imports `packages/` by path (see "Building the web app"). |
| `packages/` | Shared TypeScript packages: the vault format codec and reader (`argo-vault`), the vault migrator (`argo-vault-migrate`). |
| `landing/`  | Marketing landing page (static `index.html`). |
| `design/`   | Brand strategy, design specs, and HTML/JSX UI mockups. |
| `docs/`     | Design specs and implementation plans for notable features. |

## Architecture

Use the encrypted S3 portable vault for entries, attachments, conversations, call recordings, reports and memories. PostgreSQL owns the catalog, revisions and migration state. Firebase Authentication identifies the account. A missing account, failed request or locked key must never select Firestore or create a replacement journal.

Treat Firestore journal content as a legacy source. Preserve originals and restrict migration to the authenticated owner after unlock. Require a verified key, matching counts, readable samples, complete media references and a final reconciliation before switching. Keep normal writes disabled until the catalog confirms the vault. Never introduce Firestore or Firebase Storage as a fallback. Existing account and operational dependencies still need retirement.

Markdown is the export format for entries and conversations. Encrypted S3 segments and encrypted per-item files are distinct storage formats. Never infer file mode from vault membership.

The iOS and web clients encrypt records before upload. The API authenticates the owner, issues scoped object URLs and coordinates commits. Hosted AI receives selected context. During migration the authenticated runner temporarily uses the unlocked key to verify and transfer records. Account bootstrap, recovery wraps and some operational features still depend on Firestore.

## Voice calls: speech runs on the phone, no speech provider

Live voice calls do not use a hosted speech-to-text or text-to-speech provider. Since commit
`b65e951` (2026-11-15) the whole speech loop runs on the iPhone through
[FluidAudio](https://github.com/FluidInference/FluidAudio) (pinned in `ios/project.yml`):

| Stage | What runs | Where |
|-------|-----------|-------|
| Voice activity detection | Silero VAD segments the microphone into utterances | On device |
| Speech to text | Parakeet TDT 0.6B v3 (Core ML, Neural Engine) | On device |
| Text to speech | Kokoro, with the system voice (`AVSpeechSynthesizer`) as the fallback if Kokoro fails mid-call | On device |
| Reply text | The server's voice provider (`VOICE_AI_PROVIDER`, resolved by `resolveVoiceProvider()` in `server/src/services/aiClient.ts`; chosen separately from `AI_PROVIDER`) | Server |

What this means:

- **No audio leaves the phone.** The server receives only the text of each turn plus context
  built on the device (profile, today's entries, memory, retrieval over past entries), through
  the stateless route `POST /v1/ai/voice-turn` (`server/src/routes/voiceTurn.ts`). It streams the
  reply back as SSE text and persists nothing. The journal key is not sent for calls.
- **TTS is not a provider setting.** There is no TTS API key, voice id or provider variable on the
  server. Kokoro and the system voice are bundled with or downloaded by the app
  (`ios/LuminaLog/Core/Voice/Local/`).
- **The third-party call service is gone.** Its SDK, its client call service and its server
  routes were removed. App versions that still call those routes get a 404.
- **Deepgram is gone** from the transcription routes. Clip transcription uses Whisper through the
  configured provider, and calls transcribe on device.
- **Failure mode:** if the voice provider is unreachable or rejects the request, the call fails
  closed and the app speaks a short "unreachable" line instead of continuing silently.
  Check the server log line `[voice-turn] upstream FAILED provider=... status=...` first.
- **Latency:** a turn waits on the reply provider only (the speech stages are local), so
  first-token time of the voice model is the number to watch (`[voice-turn] ok ... firstTokenMs=`).

Code map: `LocalVoiceCallService.swift` (call loop, barge-in), `LocalSpeechEngines.swift` (VAD,
STT, TTS engines), `VoiceAudioIO.swift` (audio engine with echo cancellation, 16 kHz capture,
24 kHz playback), `VoiceCapturePipeline.swift` and `VoiceTurnDetector.swift` (turn-taking rules).

## Getting started

### iOS (`ios/`)

```bash
cd ios
brew install xcodegen
xcodegen generate
open LuminaLog.xcodeproj
```

The app runs in **demo mode** out of the box (in-memory mocks, no backend). To run against real
backends, add your own `GoogleService-Info.plist` and copy `LuminaLog/Local.xcconfig.example`
to `LuminaLog/Local.xcconfig` with your values. Both are gitignored.

Run the test suite:
```bash
xcodebuild test -project LuminaLog.xcodeproj -scheme LuminaLog \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  -only-testing LuminaLogTests
```

### macOS (`macos/`)

```bash
cd macos
cp ArgoMac/Local.xcconfig.example ArgoMac/Local.xcconfig
xcodegen generate
open ArgoMac.xcodeproj
```

Like iOS, the macOS app runs in **demo mode** out of the box when `GoogleService-Info.plist` is
absent. See [`macos/README.md`](macos/README.md) and [`macos/ARCHITECTURE.md`](macos/ARCHITECTURE.md)
for backend configuration, browser-handoff SIWE setup, and Mac App Store build steps.

### Server (`server/`)

```bash
cd server
cp .env.example .env        # then fill in your own credentials
npm install
npm run build && npm start
npm test                    # vitest
```

Required secrets (see `.env.example`): Firebase service account, Together AI key, AWS S3
credentials, and the encryption master key. Deployment recipe: `server/DEPLOY.md`.

### Web (`web/`)

```bash
cd web
npm install
npm run build
npm test                    # vitest
```

**Building the web app.** The web app imports the vault codec and the vault migrator from source,
by path: `packages/argo-vault` and `packages/argo-vault-migrate` (see `web/next.config.js` and
`web/tsconfig.json`). They are not installed from a registry. Any build or deployment that copies
only `web/` and `server/` to the build machine must also include `packages/`, at the same place
relative to `web/`, or the build fails on the missing imports.

## Contributing

Contributions are welcome — bug fixes, features, docs, and design feedback.

1. **Open an issue first** for anything non-trivial so we can agree on the approach before you
   build it. For small fixes, a PR is fine directly.
2. **Fork and branch** — create a feature branch off `main` (e.g. `fix/photo-thumbnails`).
3. **Match the existing style.** This codebase favors small, focused files with clear
   responsibilities, descriptive names, and comments that explain *why*. Read the surrounding
   code and follow its patterns.
4. **Add tests.** New logic should come with tests (`LuminaLogTests` for iOS, `vitest` for the
   server). Run the full suite before opening a PR and confirm it's green.
5. **Never commit secrets.** All credential files are gitignored (`.env`,
   `GoogleService-Info.plist`, service-account JSON, `*.p8`, etc.). Run `git status` before
   committing and confirm no secret files are staged. Use placeholders in docs.
6. **Keep PRs focused.** One logical change per PR with a clear description of what and why.

Larger feature designs live in `docs/` and `ios/docs/` as specs + implementation plans; that's a
good place to understand how a feature was reasoned about before it was built.

### Project conventions

- iOS: SwiftUI + a thin dependency-injection container (`AppServices`); protocols for every
  service with mock implementations for previews and tests.
- Server: Express + Zod-validated config; secrets only ever come from the environment.
- The Xcode project is generated by XcodeGen from `ios/project.yml` — edit `project.yml`, then
  run `xcodegen generate` (the `.xcodeproj` is gitignored).

## Security

**No credentials are committed.** All secret files are excluded via the root `.gitignore`.
If you discover a security issue, please open a private report (or an issue without sensitive
details) rather than a public proof-of-concept.

## Credits

Background photos for the daily insights cards are provided by
[Unsplash](https://unsplash.com) and its community of photographers. We're
grateful to Unsplash and the photographers whose work makes these cards
beautiful.

## License

[MIT](LICENSE) © 2026 Konrad Gnat
