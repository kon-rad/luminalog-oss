# Argo for Android

The Compose client currently supports local onboarding, email authentication, account switching and read-only navigation fixtures. Firebase identity alone never opens a real journal. A verified portable key, account catalog and consent synchronization are still required. No Firestore fallback, enrollment, mint, charge or journal write is implemented.

## Build

Use JDK 21, Android SDK platform 35, build tools 35.0.0 and platform tools. Set ANDROID_HOME or put sdk.dir in android/local.properties. Run from android/.

```sh
./gradlew clean assembleDebug testDebugUnitTest lint lintRelease compileReleaseKotlin
```

The wrapper pins Gradle 8.11.1 and verifies its distribution SHA-256. The app targets API 35 with minimum API 26 and JVM 17 bytecode.

## Sandbox

The debug application ID is com.konradgnat.argo.sandbox. Start Firebase CLI 14.12.0 in a disposable directory with the Auth emulator configured on 127.0.0.1 port 19099. Use project demo-argo-android. The emulator is ephemeral.

```sh
printf '%s\n' '{"emulators":{"auth":{"host":"127.0.0.1","port":19099},"ui":{"enabled":false}}}' > firebase.json
firebase emulators:start --only auth --project demo-argo-android
```

In another terminal with one running Android emulator, run from android/.

```sh
adb reverse tcp:19099 tcp:19099
./gradlew installDebug
adb shell am start -n com.konradgnat.argo.sandbox/com.konradgnat.argo.MainActivity
```

Create synthetic accounts with the app. Use empty@example.test for an empty journal, returning@example.test for a sample entry, and another test address for the locked screen. The debug build only connects to the local Auth emulator. Never enter personal information. Pre-auth answers live in memory. Confirming the account saves the draft locally under a UID-specific Android Keystore key. The signed-in questionnaire saves at step changes.

## Release configuration

A registered Android client for com.konradgnat.argo supplies app/src/release/google-services.json locally. Keep this file out of Git. Enable the matching Firebase providers and configure the web OAuth client for Google. Without configuration, authentication stays unavailable. The release build has no sandbox identity mapping. Apple and Google flows need device verification before distribution.
