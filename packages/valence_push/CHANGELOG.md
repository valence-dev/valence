# Changelog

## Unreleased

- Depends on `firebase_core` ^5.3.0 and `firebase_messaging` ^17.2.0 (were ^4.14.0 / ^16.7.0). Bump the same two lines in your host. Firebase 5 needs `minSdk` 24.
- Still uses FCM registration tokens (`getToken`, `onTokenRefresh`), deprecated in Messaging 17 but working while Firebase Installation ID registration stays off, the default. Do not set `firebase_messaging_installation_id_enabled`.

## 0.5.0 (2026-12-25)

- Released with `valence` 0.5.0 and now depends on `valence: ^0.5.0`.
- Adds an example (`example/README.md`) showing Firebase setup, the background callback and `createFirebasePush()`.
- Source formatted with the current Dart formatter. No behaviour change.

## 0.5.0-beta.2 (2026-12-06)

- No code changes in this package. The host (`valence` 0.5.0-beta.2) no longer replays a push tap that started the app after Android restarts it in the background; requires `valence` ^0.5.0-beta.2.

## 0.5.0-beta.1 (2026-11-29)

- No changes in this package. Released to keep its version aligned with the other Valence runtime packages.

## 0.5.0-beta.0 (2026-11-26)

Depends on `valence` 0.5.0-beta.0, so it needs the same Flutter 3.47+ / Dart 3.13+ and Android build floor. No API change. See the [release notes](https://github.com/valence-dev/valence/releases/tag/v0.5.0-beta.0).

## 0.4.0-beta.2 (2026-11-24)

No code changes. Remote push (FCM) was built and run on Android, end to end, with this package. That covers foreground, background, killed-process sync, notification taps and image notifications. Token rotation has not been observed yet. iOS is experimental and untested. The README now lists the three dependencies to add and links the updated [Remote push](https://getvalence.dev/docs/guides/remote-push/) guide. See the [release notes](https://github.com/valence-dev/valence/releases/tag/v0.4.0-beta.2).

## 0.4.0-beta.1 (2026-11-22)

No changes in this package; the version follows the other Valence runtime packages. See the [release notes](https://github.com/valence-dev/valence/releases/tag/v0.4.0-beta.1).

## 0.4.0-beta.0 (2026-11-21)

The first public beta. **Android is supported; iOS is experimental and untested.** See the [release notes](https://github.com/valence-dev/valence/releases/tag/v0.4.0-beta.0)
for a summary and the known limits.

### a push-woken sync says so

No API change. The `sync:` callback a host passes to `ValencePush.handleBackground` should now call
`Valence.backgroundSync(config, kind: ValenceSyncKind.push)`, so a run woken by a data-only message is
distinguishable from the periodic job in the sync lease, in `sync.status` and in the log. The template
does this; a host that omits it reports `background`, which is harmless but less useful.

### First release of this package

Extract Firebase into an opt-in transport package. Schema 12 and push wire shapes stay unchanged. Android delivery needs a Firebase project; iOS is experimental and untested.
