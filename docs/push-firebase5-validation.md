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
