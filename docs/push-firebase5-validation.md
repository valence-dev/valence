# Remote push on Firebase 5 and Messaging 17

**Date:** 2026-12-26. **Change:** `valence_push` moves to `firebase_core` ^5.3.0 and `firebase_messaging` ^17.2.0.

Android 17 emulator (API 37, Google Play image), a test push host on path dependencies to this branch,
Flutter 3.50.4. Resolved firebase_core 5.3.0, firebase_messaging 17.2.0 (platform interfaces 8.2.0 / 4.12.1),
Firebase Android BoM 35.3.0. The host changed only its two Firebase version lines; no Gradle, manifest or
Dart edits. FID registration was left off (`firebase_messaging_installation_id_enabled` unset).

| # | Scenario | Result |
|---|---|---|
| 1 | Fresh install and start | Pass. Startup 710 ms, no crash or ANR |
| 2 | Permission grant, then token registration | Pass. No token fetched before the grant; the deprecated `getToken` returned a token, stable across restarts |
| 3 | Foreground data-only `{"valence":"sync"}` hint, then a visible notification | Pass. Pull 100 ms after FCM accepted the hint; exactly one `push.received` each, no tray alert |
| 4 | Background, process alive | Pass. `kind=push` background isolate, pull 0.68 s after the send |
| 5 | Process killed with `am kill` (`stopped=false`) | Pass. FCM restarted the process; `kind=push` isolate, pull 1.8 s after the send |
| 6 | Warm tap | Pass. Exactly one `push.tapped`, nothing replayed on resume |
| 7 | Cold tap after process death | Pass. `push.initial` returned the message, no stray `push.tapped` |
| 8 | Image notification, sign-out unregister | Pass |

Messaging 17 delivers Android foreground messages only while Dart listens to `onMessage`.
`ValencePush.start` subscribes at startup and keeps listening, so its 60-second buffer for messages
with no listener never came into play. Firebase no longer appears in Flutter's Kotlin Gradle plugin
warning. Token rotation was not observed, as before.

## Combined 0.5.1 run

The same host rebuilt on both 0.5.1 changes: Firebase 5 / Messaging 17 and `path_provider_android` 2.3.2
(JNI, `jni` 1.3.0; `libdartjni.so` packaged for arm64-v8a, armeabi-v7a and x86_64), installed over the
previous build with its data.

| Check | Result |
|---|---|
| Install over the existing app | Pass. Still signed in; `valence.db` kept its inode and `state.json` its `installId`; `seed: skipped`; first pull `since 32`, not 0 |
| Background, process alive | Pass. `kind=push` isolate, pull 0.66 s after the send |
| `am kill`, push-woken sync | Pass. The process started for the FCM broadcast and loaded `libdartjni.so`; `kind=push` sync, pull 1.4 s after the send |
| Cold tap | Pass. `push.initial` returned the message |
| JNI errors | None: no `UnsatisfiedLinkError`, `ClassNotFoundException`, `NoClassDefFoundError` or JNI check failures; crash buffer empty |

Tapping a collapsed group of two notifications launched the app with no message, so `push.initial`
was null; that is Android's group-summary behaviour, now noted in the remote-push guide. The startup
`directories` phase takes about 90 ms with JNI (22-42 ms before); total startup stayed about 320 ms.
