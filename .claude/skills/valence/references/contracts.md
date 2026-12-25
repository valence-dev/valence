# Valence contracts (the spec)

This file is the source of truth for every layer. Code must match it. If code and spec disagree, fix the code or change the spec in the same commit. Never let them drift.

**Platform status: Android is tested. iOS is experimental and untested.**

Layers:

```
┌──────────────────────── Flutter host (store-reviewed, rarely changes) ────────────────────────┐
│  WebView ── http://127.0.0.1:<port>/ ──► Loopback server ──► CAS files (verified by manifest)  │
│     ▲  JS channel "Valence" (typed bridge + per-launch nonce, generated from the IDL)        │
│     ▼                                                                                          │
│  Bridge dispatcher ──► Store (SQLite: kv / bucket / outbox / prefs) ◄── Sync (pull + push)     │
│                        ▲ seed.db (bundled)                 Updater (pointer → manifest → CAS)  │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
   OTA host (static: R2 / S3 / any CDN)             Sync API (your backend, or static chunks)
```

What ships in which update:

- **Store update:** the host, its bridge methods, the built-in bundle, and the seed database.
- **OTA bundle (signed):** HTML, CSS, JS, images and fonts. This is the web UI.
- **Sync:** data rows.

**Canonical manifest check order.** Every host and every tool uses this order, and §2.3 is normative:

1. Ed25519 signature over the exact bytes;
2. `appId`;
3. `seq == pointer.seq`;
4. `seq >= state.floor` — **including for the built-in bundle**, which is why §2.2 refuses a floor above the store build's seq;
5. `requires`;
6. every path, hash and size field is well formed;
7. each downloaded file's sha256 and size.

---

## 1. Project layout (target app)

```
<root>/
  <web app>/                  existing web app (any SPA that builds to static files)
  mobile/                     Flutter host
    pubspec.yaml                   depends on `valence` (pub.dev): the whole host runtime of §2, §3, §4.2 and §5
    lib/main.dart                  ~20 lines: Valence.open(valenceConfig) + ValenceApp + the app's handlers
    lib/valence/                   bridge.g.dart  config.g.dart   (generated, never edited)
    lib/valence/handlers.dart      this app's own bridge methods only, extending the generated ValenceBuiltins
    assets/valence/builtin/        built-in bundle: manifest.json, manifest.json.sig, files/<sha256>  (written by `valence bundle --builtin`)
    assets/valence/seed.db         bundled SQLite seed (written by `valence seed`)
  valence/
    valence.config.json            appId, keyId, web/host paths, OTA and sync base URLs, data schemas, writable buckets,
                              and web.declaredRoutes for apps whose routes can't be scanned (§7)
    bridge.schema.json        bridge IDL (§4)
    keyring.json              public keys {keyId: base64 raw Ed25519}; compiled into the host by codegen
    valence.mjs                    zero-dependency CLI copied from the skill: keygen | codegen | bundle | verify | pointer | seed
  <web lib>/                  bridge.g.ts (generated) + shim.ts (browser fallback)
  package.json                depends on `@getvalence/bridge` (npm): the whole web client of §4.3
  .valence/
    baseline.json             committed: {storeSeq, storeRoutes, storeSchema, lastSeq, floor}. Append-only:
                              a missing file reads as "no store build yet", which silently disables the
                              additive-only guard, so restore it from git rather than rebuilding it
    stack-check.md            committed: latest docs-scout report
    dist-ota/                 gitignored: signed output ready to upload
  .gitattributes              one pattern per line (see below)
```

- **The two core runtime packages are `valence` and `@getvalence/bridge`. Four packages are published: `create-valence`, `@getvalence/bridge`, `valence` and optional `valence_push`.** `valence` on pub.dev is the host: the loopback server and its nonce, the canonical check order, the activation state machine and its rollback, signature and manifest verification, the SQLite store and the §5.1 pragmas, the seed import, sync and its lease, strict bridge decoding, and the WebView with its navigation lock, back gesture and console capture. `@getvalence/bridge` on npm is the web client of §4.3. `valence codegen` emits **only** what is app-specific — the typed method and event tables, the payload types, `bridgeDispatch`, `BridgeEvents`, the `ValenceBuiltins` delegations and `valenceConfig` — and imports the rest.
  - **An app never vendors, copies or patches either package.** Before this split, every app carried its own 1,500-line host, and a fix to a security path reached none of them. A bug goes upstream; `flutter pub upgrade valence` and `npm update @getvalence/bridge` are how the fix arrives.
  - The four published packages share the runtime release version; the app schema's `BRIDGE_VERSION` is independent. `pubspec.lock` and the web lockfile are committed, so CI resolves what the machine resolved.
  - What an app still owns, because a package cannot write it: the native project files (Android cleartext config and backup rules, iOS ATS and the backup exclusion), the `pubspec.yaml` asset declarations, the background-sync registration, the §6 native-value items and their setup, and its own bridge methods.
- **`appId` becomes the Android `applicationId`,** and the host's Kotlin package is Flutter's `namespace`, so the two normally differ. That is an ordinary Android arrangement, but a lot of Flutter plugins assume they match and build class names as `<applicationId>.<ClassName>`. **Prefer a fully-qualified class name whenever a plugin asks for one** (§6.2); the failure is a `ClassNotFoundException` inside the plugin's own Kotlin, which no analyzer and no unit test can see.
- **The signing private key** lives **outside the repo**, at `~/.valence/keys/<appId>.<keyId>.pem`, or comes from the `VALENCE_SIGNING_KEY` CI secret.
  - `valence keygen` refuses any key directory inside a git work tree, links included.
  - It refuses to reuse a `keyId` already in `keyring.json`.
  - `valence bundle` refuses a key whose public half doesn't match `keyring.json`.
- **`.gitattributes` is mandatory.** Git for Windows' `core.autocrlf` otherwise rewrites the built-in bundle's bytes, and every signature and hash breaks. Git ignores a line with several patterns, so write one pattern per line:

  ```
  <host dir>/assets/valence/** -text
  *.g.dart text eol=lf
  *.g.ts text eol=lf
  valence/*.json text eol=lf
  ```
- **Exclude generated files from formatters** (`.prettierignore`, Biome ignore). `codegen --check` ignores whitespace and trailing-comma changes (so `dart format` is fine), but it doesn't ignore changed quote styles.

---

## 2. OTA bundle format

### 2.1 Static host layout

```
<OTA_BASE>/<appId>/channels/<channel>.json        pointer       Cache-Control: max-age=60
<OTA_BASE>/<appId>/manifests/<seq>.json           manifest      immutable
<OTA_BASE>/<appId>/manifests/<seq>.json.sig       signature     immutable
<OTA_BASE>/<appId>/files/<sha256-hex>             file bytes    immutable, content-addressed
```

Upload order: **files, then manifests, then the pointer last.**

The pointer is unsigned, so the rollout can change without re-signing:

```json
{ "seq": 43, "rollout": 10 }
```

Hosts decode it strictly: `seq` must be an integer ≥ 1 and `rollout` an integer from 0 to 100. Anything else means "no update".

**What the unsigned pointer can and can't do.** If the CDN is compromised, an attacker can:

- freeze devices on their current bundle, by never advancing the pointer;
- change who is in the rollout cohort;
- **hold a device at a withdrawn `minHost` block** (§2.5), by keeping the pointer on the release that
  carries it. The policy is signed, so the attacker cannot author one — but a device whose highest
  verified seq is below the withdrawal never sees the withdrawal, and the block is durable and offline.
  A stale CDN edge does this by accident. So freezing is a denial of service here, not only staleness.

They **cannot**:

- serve unsigned code;
- change any signed field;
- push a device below its floor;
- serve a manifest under a different seq (check 3).

Don't rely on the floor to stop a freeze; it doesn't.

### 2.2 Manifest (signed)

```json
{
  "format": 1,
  "appId": "com.example.app",
  "seq": 43,
  "version": "2026.10.15+43",
  "floor": 40,
  "requires": { "bridge": 3, "data": { "calendar": 2 } },
  "entry": "index.html",
  "csp": "default-src 'self'; script-src 'self' 'sha256-…'; … frame-src 'none'; object-src 'none'",
  "urgent": false,
  "routes": ["/", "/calendar", "/settings"],
  "files": { "index.html": { "h": "<64 lowercase hex>", "n": 1834 } },
  "createdAt": "2026-10-15T10:00:00Z",
  "keyId": "k1"
}
```

- `seq`: a strictly increasing integer, and the bundle's identity.
  - `valence bundle` sets it to `max(clock seconds, baseline.lastSeq + 1, highest local manifest + 1)`.
  - Commit `baseline.json` after each release.
  - `version` is for display only.
  - **A store build always outranks the OTA release staged before it,** because its `seq` is higher and §2.4 step 1 gives a newer built-in bundle the win. So `bundle --store` leaves the channel pointing at a release no device will ever install again, and an update-path test quietly becomes a test that there is no update. **Cut the OTA release after the store build, never before it**; `bundle --store` warns when a channel points below the seq it just wrote.
- `floor`: the lowest `seq` a device may run after it commits this bundle.
  - Devices keep `state.floor` as a high-water mark that never goes down.
  - `valence bundle` refuses a floor below the previous one.
  - Raise it when a release fixes a security bug.
  - **The floor applies to the built-in bundle too**, and that is the part worth stating rather than leaving to inference. The bundle inside the APK is the one artifact every device is guaranteed to have — what a wiped or offline phone falls back to, and the only code a store review ever saw. A floor above its `seq` retires it *from the client side*, with no store release and no review, and it also retires `previous`: §2.4's ladder is left with `current` and nothing underneath. If the floor-raising bundle itself later fails a check — a host upgrade needing a newer bridge, a corrupt CAS file, a `bad` entry — the device has nowhere to go, and recovery is a store release with a `seq` above the floor: a full review cycle, which is what OTA exists to avoid.
  - **So `valence bundle --floor N` refuses `N > baseline.storeSeq`** for an OTA build, naming the store build's seq and the two ways forward: raise the floor to at most that seq (which strands every OTA below it and keeps the APK runnable — almost always what is wanted), or ship a store build above `N` first and raise the floor once it is live. A `--store` build is its own fallback, so its own `seq` is the ceiling, which the existing `floor > seq` check already enforces. A floor **carried forward** above `storeSeq` warns instead of refusing, because the floor carries forward on its own and refusing would make every later release unbuildable.
  - **The floor is stickier than it looks:** the next `bundle` with no `--floor` at all inherits it.
- `requires.bridge` is the minimum host bridge version. `requires.data` lists the bucket schema versions this UI reads (§5.4).
  - **Check 5 compares it against the generated `hostBridgeVersion` (§4.3), never a second literal.** A host whose updater compares against its own constant can under-report its bridge version, pass the whole §8 suite, build, sign and ship — and then refuse its *own* built-in bundle on first launch, with nothing left to serve, on every install, after a routine schema bump. A generated constant exists to stop exactly that drift, so the comparison has to use it.
  - **Default to the last store baseline for OTA builds.** OTA `requires.bridge` defaults to `baseline.storeSchema.version`, or the local schema version before any store baseline. Built-in/store builds default to the local schema version. `--requires-bridge` overrides either. Guard newer calls with `has()`; the below-schema warning names them — **every method *and* every event above the pin, each with what it does on the older host** (`throws E_UNSUPPORTED` / `never emitted`), because an event needs the newer host exactly as much and fails more quietly, with nothing thrown and nothing logged. The baseline records only the newest store build, so explicitly pin lower if an older one is still supported.
- `csp` is computed by `valence bundle`: the hashes of the entry page's inline scripts, plus `connect-src` from `sync.base` and `web.connect`. The host sends it as the entry page's `Content-Security-Policy` header (§3).
- `routes` lists the top-level routes. They are compared with the store-reviewed baseline (§7).
- Each `files` path is a relative POSIX path with no empty, `.` or `..` segments, no leading `/`, no `\`, and no NUL. `h` must match `^[0-9a-f]{64}$`. **A first segment of `_host` is refused:** that prefix belongs to the host's own routes (§3), and a bundle file there would be shadowed by them. `valence bundle` and `verify` refuse it, and so does check 6, so a manifest signed by an older tool cannot smuggle one in.
- **The `.sig` file is the base64 Ed25519 signature over the exact manifest bytes, with no trailing newline.** Hosts trim whitespace anyway.
- The host embeds a keyring, `{keyId: publicKey}`. It picks the key by `keyId` with an own-property lookup. To rotate keys, ship a host that has both keys, then switch signing.

### 2.3 Host update algorithm

Run it on UI start, on resume, every 30 minutes while in the foreground, and on a connectivity report with any live interface while the UI is foregrounded. A Wi-Fi-to-cellular handover counts too: interface availability is a reason to try, never proof that the server is reachable. Concurrent checks coalesce into one; step 7 still takes the sync lease with its bounded wait. A background connectivity report records `app.online` and triggers sync but leaves the update check to resume. **Never block the first paint on it.** Development mode (§3.1) still suppresses signed update checks.

1. **Fetch the pointer** (5 s timeout) and decode it strictly.
   - If `pointer.seq < state.pending`, drop `pending`. The team pulled that release.
   - If `pointer.seq <= current`, or `pointer.seq` is in `bad`, or `pointer.seq <= state.pending`, or `pointer.seq <= state.trial`, stop.
   - **`trial` belongs in that list.** A trial is above `current` and has not committed yet, so without this guard the 30-minute check re-downloads the bundle that is on screen right now and sets `pending` to it. That stale `pending` then either survives the commit and re-trials a bundle already running, or survives the two-strike `bad` marking and resurrects a bundle this install has already rejected. §2.4 guards the same loop from the other end.
2. **Rollout gate:** `fnv1a32(installId + ":" + seq) % 100 < rollout`. If it fails, stop. `installId` is a random UUID made on first launch; never use a device ID.
3. **Fetch `manifests/<pointer.seq>.json`** (size cap 1 MB) and its `.sig`.
4. **Run checks 1–6** from the canonical order. Any failure means stop and log; never retry the same seq within this run.
   - **Check 5 is the bridge version plus the *shape* of `requires.data`** — every key a known read-only bucket name matching `^[A-Za-z0-9_-]{1,64}$`, no key in `valenceWritableBuckets`, every value a positive integer. Whether those pairs are *present* is step 7's job, not check 5's: a host that rejects here for a pair it does not hold never reaches step 7, and the update parks for ever with nothing logged. The name check is not optional, because step 7 interpolates these keys into a sync URL — a signed manifest must not be able to name the user's own writable bucket or an arbitrary path.
5. **Check the total size.** If the sum of `n` for files not already in CAS is over the app's cap (default 50 MB), stop.
6. **Download each missing file** to `<appSupport>/valence/cas/tmp-*`. Verify its sha256 and size (check 7), then rename it to `cas/<h>`.
7. **Data requirements (§5.4).** The updater **pulls** here. This is not a passive check.
   - **Take the §5.6 sync lease first.** This is a second sync path on the same triggers as the ordinary one — both run on UI start and on resume — so without the lease a host runs two concurrent syncs over the same `(bucket, schema)`: interleaved page transactions, racing `max_usn` writes and racing outbox-skip decisions, which is exactly what "one sync at a time" exists to prevent. Renew the lease after every applied page, as §5.6 requires, and hold it until step 8 durably publishes the manifest, signature and pending state (or this check stops). **If acquisition is busy, wait up to five seconds with 25 ms retries; then stop and log that the next check retries.** That is not a failure and must not count as one — the sync holding the lease was very likely fired by the same trigger.
   - For each `requires.data` `(bucket, schema)` pair the device does not already hold, pull it from **that pair's own `max_usn`**, which is 0 the first time. Never a hard-coded `since = 0`: `synced_at` only becomes non-null once a pull completes (§5.2), so on a flaky link a restart-from-zero re-applies everything it already has, on every UI start, every resume and every 30-minute check, for ever.
   - **Budget it like step 5.** Stop and log once this check has applied more than the app's data cap (default 50 MB across all pairs), and back off before trying again. A manifest can require many pairs and a pair can be large; nothing else bounds this.
   - **A step 7 written as "make sure the pairs are synced" can never pass.** Ordinary sync pulls only the pairs the **active** bundle reads, which during a bump are the *old* schemas, so a newly required pair has no other route onto the device. Nothing else in the system will ever unpark the bundle: `pending` stays null for ever and the app silently stops updating. That is the whole read-only schema-bump feature, disabled, with no user-visible symptom.
   - If a pull fails, or the device is offline, **stop and log which pair it was waiting for.** The bundle is not pending until its data is there, and an offline device refusing a bump it cannot read is the property that makes the bump safe.
   - **Track what is synced as a set of schemas per bucket, not a bucket → schema map.** During a bump a device legitimately holds `plants` v1 *and* v2 at once, because the old UI must keep reading v1 for the trial to be reversible. A `Map<String, int>` lets the v1 entry hide the v2 entry, so the bundle still looks unsatisfied after a successful pull.
8. **Make it pending.** Write the manifest bytes to `<appSupport>/valence/manifests/<signed seq>.json`, plus the `.sig`, and set `state.pending = seq`.
   - **Emit `bundle.updateReady` with the new `seq`, for every pending bundle.** The web app may then call `bundle.applyUpdate`, which reloads the UI, or show its own "an update is ready" line, or ignore it.
   - Release the sync lease and publish the completed `bundle.status` outcome before emitting, so a status read triggered by the event sees `ready`, the offered seq and the completed timestamp together.
   - **Not only an `urgent` one.** `applyUpdate` has never required `urgent` and `bundle.status` tells every page to call it, so gating the one *push* signal on the flag left a page with nothing but polling — and polling on resume races this very line: the check finds the bundle a few hundred milliseconds after the read, so the page learns about it on the resume *after* the one that found it. (Observed: a page subscribed for 55 seconds while the host logged `seq … is pending`, and the line appeared only on the next foreground.) **Emitting is not applying.** The host still waits for the next UI start on its own; the event only means a verified bundle is there.
   - `urgent` therefore says *the release wants this offered mid-session*, and the page decides what to do with the event. It does not control whether the event fires.
   - If no page is loaded, the event buffers and flushes with the other one-shots (§4.6).
   - Otherwise — a page that ignores the event — the bundle applies at the next UI start (the WeChat model).

**Every stop in this algorithm logs its reason.** An update that declines to apply looks exactly like one that failed: the pointer and the manifest are fetched and verified, and then nothing happens while `pending` stays null. Steps 2, 5 and 7 stop on a perfectly healthy system, and step 7 can stay stopped for days, so each stop names its step and what it is waiting for. Without that line the only way to diagnose a phone that will not take an update is to read the host's source.


### 2.4 Activation state machine

The state lives in `<appSupport>/valence/state.json`. Write it atomically: write a temp file, flush, then rename.

```json
{ "installId": "…", "port": 23817, "current": 42, "previous": 41, "pending": 43, "trial": null, "trialFails": 0, "serving": null, "bad": [39], "floor": 40, "builtinRefused": null }
```

`serving` is the trial seq while a trial is on screen and still unconfirmed. Otherwise it is null.

**When transitions run.** They run when the host widget is about to load a bundle (UI start), **never in `main()` or in a background isolate.** iOS background launches and workmanager runs must not consume a trial.

**What that costs, and what may be deferred.** Step 1 below decodes a manifest, verifies an Ed25519 signature and hashes every file it installs, which is real work in front of the first frame — but it is **gated on the built-in seq being above `current`** and it sets `current = builtin`, so it runs once per store release and is a no-op on every launch after that. The budget for an ordinary launch is the state read, the promotion decision and the bind: tens of milliseconds, not hundreds. If a host is slower than that, time `installBuiltin`, the UI-start transition and `Store.open` separately before blaming any of them. What may move off the first-paint path: the update check (§2.3 says never block the first paint on it) and sync. What may not: the promotion decision, because the page that loads has to be the one the state machine chose; and the seed import, because §5.2's first launch has to paint *with data* — an empty first screen is what guideline 4.2.3(ii) is about.

**CAS integrity is re-checked lazily, not at startup.** Nothing re-hashes the store on launch: step 1 skips files already in CAS, and after the first launch of a store build step 1 does not run at all. A file verified at download time (check 7) can still rot on disk afterwards, so the check has to live somewhere — and the only honest place is where the bytes are used. **The server verifies a CAS file's size and sha256 the first time it serves that file for the active manifest, and caches the result for that manifest's lifetime.** **On a mismatch it deletes the file, answers 500, and records the hash so it can be re-fetched.** For a *pending* bundle that happens at §2.3 step 6 on the next check. For the bundle already being **served** there is no step 6 to reach — step 1 stops on `pointer.seq <= current`, and nothing else in the algorithm looks at the active manifest's files — so the update check needs a **repair pass before step 1** that re-fetches the active manifest's deleted files from `files/<hash>`, through check 7 like any other download. Without it a rotted entry page is a permanent blank screen until some unrelated, newer release happens to ship. That is the mechanism behind §8's "a corrupt CAS file is re-downloaded" row. A size comparison is not a substitute: a corruption that preserves length is precisely what a hash is for.

At UI start:

1. **A newer built-in bundle wins.** If the built-in bundle's seq is above `current` (a store update shipped it):
   - first install it into CAS through the same checks as an OTA bundle, skipping check 3 because a built-in bundle has no pointer;
   - set `previous = current` and `current = builtin`;
   - drop `pending` and `trial` if they are at or below it, and clear `serving` if its trial was dropped;
   - **schedule garbage collection** (see below). A store release changes the built-in bundle's `requires.data`, which is the thing pinning the oldest read-only pairs on the device — so it is the single event most likely to make a pair collectable, and a GC that runs only after a commit never sees it.
   - **If the built-in bundle fails its checks, nothing is promoted.** Log which check failed, then serve `current` at step 4 if there is one. A built-in bundle is never added to `bad`: it is not a release this install can decline, and the next store update replaces it. Nothing else in the state changes — including the `bad` list, so the bullet below about releasing a built-in seq from `bad` applies only once the checks have passed.
     - **Record the refusal** (`state.builtinRefused`) and skip the work until it no longer applies. `current` stays where it was, so the step-1 gate is true again on the very next launch and for ever: without this, every launch re-decodes the manifest and re-verifies the signature in front of the first frame on an install that is already broken. Log it once per process, not once per launch.
       - **Key the record on the manifest bytes *and* the host's own bridge version, not on the seq.** The usual cause below is `requires.bridge` above what the host reports at check 5, and the fix for that is a *host* change — a new APK shipping the **same** `assets/valence/builtin/`, and therefore the same seq. Keyed on the seq alone, step 1 skips on the very host built to fix it, and the install stays wedged for ever with no way out but a second store release. The same applies to a re-checkout that repairs a CRLF-mangled asset without moving the seq. A short fingerprint — `<seq>.<bridgeVersion>.<first bytes of sha256(manifest.json)>` — is enough, and reading those bytes is already how step 1 learns the seq.
       - **Gate on the seq before loading, not after.** The decision to run step 1 at all needs only the `seq` field out of the manifest. Verifying first and comparing afterwards puts an asset read, a manifest decode, an Ed25519 verify and a `stat` per bundle file in front of **every** first frame, for a step that is a no-op after the first launch of a store build.
     - **With no `current`, that install is unrecoverable and must say so** rather than painting a blank WebView. This is a fresh install of a broken store build — the most expensive mistake a release pipeline can make — and the host's only honest move is a native error screen naming the failed check, because there is no bundle to render one in. Guideline 4.2.3(ii) is about an empty first screen, so a blank WebView is also the worst possible shape for review.
     - The usual cause is not corruption but a **bridge-version mismatch**: `requires.bridge` on the built-in bundle above the version the host reports at check 5 (§2.2). `codegen --check` catches a stale generated constant and `bundle --builtin` now compares the two numbers itself, so what is left to go wrong is a host that reports its bridge version from **anywhere but the generated constant** — a second, hand-written field. Nothing can see that from outside the host source, and `verify` cannot: "verifies" only ever meant signatures and hashes, never "will run". /valence doctor compares the built-in manifest with the generated constant and fails on a mismatch; a host with its own field needs the check 5 test from §8 as well.
     - **An install frozen this way cannot be fixed over the air by default.** An OTA bundle cut from the same schema inherits the same `requires.bridge` and is refused at §2.3 check 5 for the same reason, and the CLI will not warn because the baseline now records the new number. The hotfix has to be built with `--requires-bridge <the version the host actually reports>`. Otherwise it is a new store release.
2. **A crashed trial.** If **`trial != null`** and `serving == trial`, the last UI start showed the trial and the process died before the trial was confirmed or timed out. Count it as a failure (see below).
   - **The `trial != null` half is load-bearing.** In the ordinary no-trial state both fields are null, so a condition written as just `serving == trial` is satisfied on every launch: the host counts a failure each time, reaches two strikes, and marks whatever it is serving bad. Every comparison of `serving` and `trial` in this section carries that guard.
3. **A pending bundle, with no trial.** Promote `pending` only if it is **above `current`, at or above `state.floor`, and not in `bad`**. Then set `trial = pending`, clear `pending` and reset `trialFails` to 0. A `pending` that fails any of the three is dropped and nothing is promoted.
   - `current` and the floor are tested here, not only at download time, because a pointer can move backwards — the team pulling a release is a documented action — which can leave a `pending` behind a `current` that a later commit raised, or behind a floor that same commit raised. §2.3 check 4 looks at the floor only when the bundle is fetched.
4. **Serve.** If there's a trial, serve it and set `serving = trial`. Otherwise serve `current`, or the built-in bundle if there's no `current`. If that built-in bundle failed step 1's checks, there is nothing left to serve: surface it natively (step 1) rather than binding the server to a manifest the host has already refused.

**Counting a failure** happens in exactly one place, and only when there is a trial to count against. It runs from step 2 or on a ready timeout:

- **if `trial` is null, there is nothing to count.** Do nothing and add nothing to `bad`. A ready timeout on a `current` page means the app is slow, not that a release is bad;
- increment `trialFails` and set `serving = null`;
- if `trialFails` reaches **2**, add the trial to `bad`, clear `trial` and `trialFails`, and **drop `pending` if it is at or below the trial's seq**;
- otherwise keep the trial: the next UI start tries it once more, since one failure can be a user who opened and closed the app at once.

**`bad` is the list of seqs this install refuses.** The invariant is one line: *no path promotes, re-downloads or serves a seq in `bad`.* Four places where that would otherwise be ambiguous:

- **`applyUpdate` promotes only through step 3,** so it inherits all three of step 3's tests (see below);
- **`current` is never added to `bad`.** Only a trial is, and only by the two-strike rule above. A host that can put `current` in `bad` has nothing left to serve;
- **a built-in bundle whose seq is in `bad` is removed from `bad` as step 1 installs it.** A store install is user-initiated and is itself the replacement, so it overrides an earlier OTA judgement rather than being blocked by it;
- **entries below `state.floor` may be pruned at commit.** §2.3 check 4 already refuses them, so the list only has to remember seqs at or above the floor. Otherwise `bad` grows for the life of the install.

**The ready timer.**

- It is armed **only while serving a trial** (`trial != null && serving == trial`). A `current` page is not on probation, so a slow start costs it nothing.
- It counts **15 s of foreground time**, starting at the entry page's `onPageStarted` and paused while the app is in the background. The clock is started by `onPageStarted` and stopped by the *pause* transition, so a page that starts while the app is **already** backgrounded must not start it: a renderer recovery (§3, "Renderer loss") does exactly that, and nothing is left to stop a clock armed after the pause. Such a page arms the ticker with the clock stopped, and the resume starts it — otherwise background seconds exhaust the window and spend a strike on a release that was never on screen.
- **It commits only if `app.ready()` comes from a document belonging to the bundle the state names.** That is two tests, not one. The state test is `trial != null && serving == trial`. The *document* test is separate and is not implied by it: those fields are set by seq, and `bundle.applyUpdate` sets them and then **awaits the load**, so across that await the state says "trial X is serving" while the document on screen still belongs to the bundle being replaced — and it is alive and dispatching the whole time. A `ready()` from it passes every seq check and commits a bundle that has never rendered: no trial left, no strike to spend, and no rollback if it white-screens. An SPA re-mounting its root starts no page, which is one ordinary way to send that second `ready()`. The ready timer cannot answer this, because it is still armed for the trial being replaced; what answers it is the same swap counter §5.5.1 uses to tell a rollback's own document from any other page start. **Count bundle swaps, record the count when each document starts, and commit only while the two agree.** A `ready()` from a `current` page never commits anything, and neither does a late `ready()` from a page whose trial has already been given up on. Both halves of that guard do work: `trial` is null once a second strike marks the bundle bad, and `serving` is what catches the single-strike case, where `trial` deliberately stays set for the next UI start — without the `trial != null` half, `null == null` would commit `current = null`. On commit:
  - `previous = current`, `current = trial`, `trial = null`, `trialFails = 0`, `serving = null`;
  - drop `pending` if it is **at or below** the seq just committed, so the next UI start neither re-trials the live bundle nor promotes something the commit has overtaken;
  - `state.floor = max(state.floor, manifest.floor)`;
  - then run garbage collection.
- **The page's side of the contract is "exactly one `ready()` per page load, on every path that paints — including the paths that show no data."** Stating it as "after the first meaningful paint" is what everyone writes and what everyone implements as *the end of the data load*, because that is where the first meaningful paint usually is. A first-run gate that asks the user something, an empty state, a permission prompt, an error screen and an offline screen all paint without that load ever finishing, and on a fresh install one of them **is** the whole first launch. The bundle then never reports ready, the host counts a failed trial, and two launches later perfectly good code is in `bad` and rolled back. The symptom arrives as "the OTA is broken", which points at the update system rather than at the one screen that forgot to speak. Put the call in a mount effect that every rendered path reaches, keep it to one call per page load, and treat a conditional that can return before `ready()` as a bug.
- **The trial proves the bundle only because the server revalidates.** All this machinery asks is "did a page call `ready()`", and before 0.4 the serving rules let a stale WebView cache answer that question with the *previous* release's JavaScript (§3, "Serving"): healthy-looking `committed` lines over code that never changed. A host that keeps `immutable` on bundle files has no working rollback, whatever this section says.
- **A mid-session reload runs step 4 only, never steps 1 to 3.** Both reload paths — `applyUpdate` and a ready timeout — are mid-session, and re-entering the UI-start transitions breaks each of them in a different way. After `applyUpdate`, `trial` and `serving` are already set, so step 2's `serving == trial` is true **by construction** and the host spends a strike on the bundle it is about to show; two of those and a healthy release is in `bad`. After a timeout, step 4's first branch serves the **trial** again rather than `current`, so the user sees the broken bundle twice 15 s apart and the retry this section grants to the *next UI start* is consumed in the same session. So: after `applyUpdate`, serve the trial; after a timeout, serve `current` explicitly and leave `trial` set for the next launch.
- **Giving up records the whole decision before the host awaits anything, and persists it.** The guard above is the only thing standing between a late `app.ready()` and a commit, and the page that missed its window is alive and dispatching for the whole of the rollback — so the state has to record the decision in the same synchronous step that makes it. Every step after it yields, including the `data.cache` refusal below, which returns to the event loop even when it has no admitted write to drain. Clear `serving` anywhere later and a `ready()` landing in that gap passes the guard, commits the expired trial, raises the floor and counts no failure: the timer has already been stopped, so the resumed timeout finds no trial and reports nothing. **Count the strike and save in that same step too.** Other triggers call `save()` on their own schedule — step 8 of a 30-minute check, a port reclaim — so a decision held only in memory can be persisted as a cleared `serving` with `trialFails` still 0, which the next launch reads at step 2 as a trial that owes no strike. A bundle that white-screens can then be retried for ever without reaching two. And because the drop of the trial's overlays happens two awaits later, **it is given the seq it is dropping for**: the still-dispatching page can promote a different trial through `applyUpdate` in between, and that trial must not take the strike this one earned. That is a bundle the host *gave up on* becoming permanent and unreachable from below — the exact inverse of §2.4 — and it is reached by the ordinary page shape of "cache the response, then call `ready()`", which is precisely the kind of slow start that trips the window. Nothing is persisted at that point on purpose: a process death during the rollback should still be read by step 2 as dying while serving a trial, because it was.
- **On timeout,** count a failure, then reload `current` right away — **and only then let the scheduled GC run.** The WebView is still showing the trial page until the reload lands, and its lazily loaded chunks, fonts and images are CAS files that the two-strike marking has just made collectable. Deleting them under a live page produces a filesystem error where §2.4's delete-and-500 path should be, and that path cannot recover a seq which is now in `bad`. The same ordering applies to `applyUpdate` dropping a bad `pending` mid-session.

**Garbage collection** is **scheduled** by any transition that changed the kept set — a commit, a built-in supersede (step 1), a dropped `pending` or `trial` (steps 1 and 3), the two-strike `bad` marking, and `applyUpdate`'s drop of a bad `pending`. It **runs on the first post-frame callback after that**, never inside the transition and never from a background isolate: step 1 already pays for a manifest decode, a signature verify and a hash of every file it installs in front of the first frame, and a directory walk, a `stat` per file and a SQLite transaction on top of that is exactly the launch that must not get slower.

- **A commit is not the only thing that frees disk, and it is not the most important one.** The built-in bundle's `requires.data` is what pins the oldest read-only pairs, and a store release is the only thing that ever changes it — so the one event most likely to make a pair collectable is precisely the one a commit-only GC misses. An app that ships mostly by store release, or a user who never leaves the app open long enough for the 30-minute check to find an OTA, then never collects anything: on an offline-first app those stale pairs are the largest thing on disk.
- **A supersede collects one release behind.** Step 1 sets `previous = current`, so the store build it replaces is still kept — what a supersede actually frees is whatever fell out of `previous`, which is the store build *before* it, or an OTA bundle. Two store releases in a row therefore collect the first one's pairs on the second. That is the lag, and it is fine; what was broken was collecting nothing, ever.
- **Take the §5.6 sync lease before deleting pairs, and skip the pair step if it cannot be taken.** §2.3 step 7 pulls a required pair while holding that lease, and its manifest is not on disk until step 8 — so a GC that walks the kept set in the middle of step 7 sees a freshly pulled pair that no *kept* manifest requires yet, deletes it, and leaves a `pending` whose data is gone. Nothing re-pulls it either: step 1 of §2.3 stops once `pointer.seq <= pending`.
- **CAS files carry the same hazard, and need the same protection.** Step 6 renames files into CAS **before** step 8 writes the manifest, and step 7 sits between them. A collection in that window computes its kept set from the live state, cannot see the seq being downloaded, and deletes exactly what step 6 has just fetched — after which step 1 stops on `pointer.seq <= pending` for ever, the trial 404s its entry page, and two strikes put a **healthy** release into `bad`. **Hold the hashes of a manifest being fetched in an in-flight set from step 5 until step 8 completes or the run gives up, and treat that set as kept.** Skip `tmp-*` names too: a download mid-rename is not a hash, so it is never in the kept set, and deleting it leaves step 6 renaming a file that is gone. Only *manifests* are genuinely safe to sweep without this, because no manifest for an in-flight bundle exists on disk.
- **Keep** the manifests for `current`, `previous`, `pending`, `trial` and the built-in bundle, plus every CAS file they reference.
- **Delete** every other manifest and CAS file.
- **Delete** each **read-only** `(bucket, schema)` pair that no kept manifest requires (§5.4).
- **Never delete a writable bucket this way.** No manifest ever lists one in `requires.data` — that field is only about read-only schema co-versioning — so a rule phrased as "delete every pair no manifest requires" destroys all of the user's own data on the first commit after an OTA. Skip `valenceWritableBuckets` before the kept-pairs test, and refuse them again in the store's drop path.

**`bundle.applyUpdate`** is the only transition that runs mid-session, and it is a **full trial promotion**, not a shortcut:

- if there is no `pending`, or `pending` is in `bad`, it is a no-op (drop a bad `pending` as in step 3) and returns normally;
- otherwise run step 3 and step 4 exactly as at UI start: `trial = pending`, clear `pending`, `trialFails = 0`, serve the trial, `serving = trial`, reload the WebView and start the ready timer;
- the ready timer and failure counting then apply unchanged, so a white-screening urgent bundle costs two strikes and reverts like any other.

An urgent release must not be a rollback blind spot. The method is reachable only from the page the host is already serving, so it can't be used to skip a check.

**`applyUpdate` does not require `urgent`,** and never has: any `pending` promotes. `urgent` is the release's request that the page offer it mid-session; `bundle.updateReady` fires for every pending bundle either way (§2.3 step 8), so a page can show "an update is ready" whenever one is.

**Rollback means rolling forward.**

- Re-release the last good web commit with `valence bundle`. That gives it a new, higher seq.
- Pointing the channel at an older seq only cancels pending downloads (step 1 of §2.3). Devices that already committed the bad bundle stay on it until something newer arrives.
- Devices still trying a bad bundle revert on their own.
- The re-release is only free on the wire if the web build is reproducible, because files are fetched by hash. Next.js stamps a random build id and SvelteKit a build timestamp into their output unless `generateBuildId` / `kit.version.name` is pinned (to the git commit, for example). The wizard warns when the detected framework's setting is missing.

**Backups.** Exclude all of `<appSupport>/valence/` from device backups:

- iOS: `NSURLIsExcludedFromBackupKey`;
- Android: `dataExtractionRules` and `fullBackupContent`.

A restore then starts clean from the built-in bundle, with a new `installId` (no cloned rollout cohort and no stale trial). The SQLite database lives outside `valence/` and is backed up, because it holds user data.

---

### 2.5 Store-host update policy (built-ins revision 17)

`minHost` is an optional positive safe integer in the **signed manifest**, measured
in the app's generated host bridge version, not a package semver or OS build number.
It does not belong in the unsigned pointer. Omission means no mandatory host policy.
`bundle --min-host N` signs it; a built-in cannot demand a host above its own
bridge version. `requires.bridge` keeps its existing compatibility meaning.

**`minHost` does not carry forward, and `--floor` does.** That asymmetry is deliberate — a manifest
omitting `minHost` is how a mistaken requirement is withdrawn, so it cannot also be the thing that
preserves one — but it means the next ordinary `bundle` with no flags unblocks every device the previous
release was holding at the store, which for a security-motivated requirement is the release silently
lapsing. So `baseline.json` records the last signed `minHost`, and the release that drops it **warns**,
naming the number and the flag that keeps it.

Canonical checks retain their order. An authenticated check-5 host incompatibility
is reported as `needsStoreUpdate`, with nullable `BundleStatus.requiredBridge` equal
to max(requires.bridge, minHost). Other check failures remain `rejected`. Older
schema declarations without requiredBridge keep receiving `rejected`. Revision-17
schemas add nullable `requiredBridge` and `minHost` to BundleStatus and declare
`app.openStore` at since 17. `minHost` reports the active mandatory policy, even
when the last network attempt failed. `app.info().builtins >= 17` gates the fields.

Only a manifest passing signature, appId, pointer seq, floor, requires shapes and
path/hash/size checks can establish policy; no offered file is executed or made
pending on an incompatible host. The signed policy envelope (exact bytes and
signature) is atomically persisted separately from activation state, and verified
again before UI startup, including offline. **The envelope is kept only while there is a policy to
enforce:** a verified higher manifest that omits `minHost` replaces it with the seq alone, which keeps
the downgrade defence (a replayed older policy is still below that seq) while keeping a pure-Dart
Ed25519 verify out of the §2.4 launch budget for an install that is not blocked — which is almost every
install. That bare seq is unsigned local bookkeeping, exactly like `floor` in `state.json`; it can only
suppress an older policy, never impose one, because imposing still needs signed bytes. No floor, bad list, trial count, data
or outbox is changed by a refusal. A newer authenticated manifest supersedes the
policy, including one omitting minHost; an older/replayed manifest cannot clear it.
Rollout still gates discovery. An unsigned pointer, fetch error or malformed
manifest cannot set, raise or clear policy. Older runtimes ignore the additive
field: first ship a store host supporting revision 17, then publish the policy.
This cannot force an offline device that never received it or an older runtime.

**The policy has no freshness bound, so a held pointer can impose a withdrawn one.** That sentence is
true of the *bytes*: an unsigned pointer cannot author or edit a policy. It still *selects* which signed
manifest a device evaluates, so a cached CDN edge — or a compromised OTA host that simply keeps pointing
at the withdrawn release — can hold a device whose highest verified seq is lower at a block the publisher
has already withdrawn, durably and offline. This extends §2.1's list of what a compromised CDN can do:
freezing devices on their current bundle has become a denial of service, not only staleness. Mitigating
it properly needs a signed freshness field (a policy `notAfter`, or a signed pointer), which is **not shipped**.
Until then: do not sign a `minHost` you have not verified, and withdraw at a higher seq promptly,
knowing a device that never receives that seq stays blocked.

When verified minHost exceeds the compiled bridge version, ValenceApp shows a
native blocking Update required screen instead of the web UI. That screen, the
loading screen and the error screen use plain Flutter widgets and no design system:
the app's root may be a legacy MaterialApp, a material_ui app or a Cupertino app,
and Material and material_ui keep separate Theme and ScaffoldMessenger types. They
follow the effective appearance (dark mode); a store-open failure is shown inline. Startup transitions
and ready timers are suspended while blocked; no trial is consumed. Queued page
messages cannot invoke the bridge. A policy discovered during a trial pauses its
ready timer and clears only the volatile serving marker so the next startup does
not treat the imposed block as a crash. Updates may still be checked to discover
a newer signed withdrawal. Store-upgrade to a sufficient host unblocks the app.

`app.openStore() -> void` has no page-controlled destination. Android opens
https://play.google.com/store/apps/details?id=<compiled appId>. iOS uses the
optional store-compiled `store.iosAppId` numeric Apple ID; absent configuration
returns E_UNSUPPORTED. Launch failure returns E_INTERNAL. No market: scheme is
added to open.external. iOS is experimental and untested.

Two things about that destination. The platform is matched **case-insensitively**, because the value the
runtime has is `defaultTargetPlatform.name` and Flutter spells that member `iOS` — comparing it to a
lowercase literal made the whole iOS branch unreachable on every iOS device, leaving a blocked user a
wall with no button. And the Android id is the Valence **`appId`**, while the Play listing is keyed on
the Android **`applicationId`**: they are independently editable, so `doctor`'s **`store listing`** row
compares them and warns, because a mismatch sends a forced-update screen's only control to a listing
that does not exist.

Mandatory-update regression matrix: unauthenticated/wrong-app/wrong-seq/below-floor and
malformed policies never block; incompatibility reports the needed version;
mandatory blocking survives offline restart, preserves activation/data and is
withdrawn only by a higher signed seq; legacy schemas retain rejected; store URLs
are native constants, **built from the platform value the runtime actually passes rather than a
lowercase literal, and `doctor` warns when `appId` and the Android `applicationId` disagree**; a
withdrawal persists as a bare seq, so an install with no policy verifies no signature at launch and a
replayed older policy is still refused; **a policy discovered mid-session takes the page down — no
controller and no bound loopback server — rather than hiding it behind the blocking screen**, and the
server is **forgotten as well as closed**, because §3's resume rebinds a server whose liveness probe
fails and would otherwise put the bundle back on `127.0.0.1` behind the block; **the update check is
coalesced across its five triggers**, so two overlapping withdrawal checks start the page once rather
than spending a §2.4 trial attempt on the first start's own `serving`; the
release that drops a signed `minHost` warns; generated revision-17 Dart/TS and older shapes compile.

---

## 3. Loopback server (dart:io `HttpServer`)

### Port

- The default port is `fnv1a32(appId + ":" + installId) % 20000 + 10000`, persisted in `state.port`.
- That range avoids the OS ephemeral ranges (Android 32768+, iOS 49152+).
- `installId` keeps the port from being precomputed from the `appId`, and gives cloned profiles (work profile, dual apps) different ports.
- **The port is not a secret.** A loopback scan finds it in about a second. The nonce is what actually protects the bridge.
- **If the persisted port can't be bound, never load or keep a page from it.** Pick a random free port **in the same 10000 to 30000 range** — retry `rng.nextInt(20000) + 10000` until a bind succeeds, never `bind(port: 0)`, which returns an OS ephemeral port and lands exactly in the range this scheme exists to avoid — then persist it and load from that. Web storage for that origin is lost, which is acceptable: durable data lives in SQLite (§5).
- **Swapping the active bundle restarts the server.** Applying an update and reverting a failed trial both change the manifest the server maps paths through, so **close the old server before binding again**. Otherwise the host collides with its own listening socket, moves to a new port and rotates the nonce in the middle of a fallback.

### Nonce

- A 128-bit random nonce is generated whenever the server binds a **new** port, including the first bind of a launch.
- **Rebinding the same port on resume keeps the nonce,** because the loaded page still holds it. The nonce rotates only together with a port change, and every port change reloads the page.
- When serving the entry page, the server inserts `<meta name="valence-nonce" content="<nonce>">` right after `<head>`.
- `bridgeDispatch(…, nonce:)` rejects any message without it (`E_DENIED`).
- So a page served by anything other than our own server, such as another app that grabbed the port, gets no bridge access.

### Serving

Handle GET and HEAD only; any other method is 405. **Normalise the path once before choosing a branch:** percent-decode it (`requestedUri.path` already does this in `dart:io`) and then **400 any path with an empty, `.` or `..` segment.** Without that step the reserved prefix below is bypassable — `//_host/media/<id>` does not start with `/_host/`, cannot be a manifest path, and has no file extension, so it falls through to branch 3 and returns the entry page with HTTP 200. A page's own URL join produces it by accident.

Then three branches, **in this order**:

1. **Host routes, under the reserved `/_host/` prefix.** Anything the host itself serves to the page — a captured photo, a generated PDF, a downloaded attachment — lives here and is matched *before* the manifest. A bundle may not ship a file under `_host/`: `valence bundle` refuses it, check 6 refuses it on the device (§2.2), so the prefix cannot collide with the web build.
2. **A bundle file.** Map the path to a hash through the active manifest, then serve `cas/<h>`.
3. **The SPA fallback.** A path with no file extension gets the `entry` file. Anything else is 404.

**The order is the contract, because the fallback is broad.** It answers any extensionless path, so a host route placed *after* the manifest lookup is swallowed by it: a missing photo at `/media/<unknown-id>` returns **HTTP 200 with the entry page's HTML**. That is the hardest failure in the system to notice — an `<img>` renders a blank square, a `fetch` parses HTML as JSON, and neither side logs anything. Reserving `/_host/` and matching it first is what makes an unknown host route a 404 the caller can act on.

**Returning a file to the page** (the `/_host/` branch). The bridge carries JSON only (§4.2), so this is the only path from native bytes to the WebView, and every decision in it has a wrong answer that fails silently or dangerously. The app-facing API is `Future<String> Valence.publishHostFile(List<int> bytes, {required String contentType})`, returning the relative URL described below. It takes raw bytes — never a `File`, `XFile` or path; read the source yourself first — and throws `ArgumentError` for a `contentType` outside the allow-list, not the native plugin's own MIME guess:

- **the host generates the id, never the page.** 24 hex characters or similar, validated on the way back in against the same pattern that produced it. A web-supplied path is never joined to a directory — `/_host/media/..%2Fsecret`, a short id and an upper-case id are all 404;
- **the URL handed to the page is relative** (`/_host/media/<id>`). The port moves when a bind fails, and when a resume cannot reclaim the socket (below) — and these ids get stored in durable SQLite rows, so an absolute `http://127.0.0.1:<port>/…` is dead after the next rebind and stays dead;
- **these bytes are not ours, so they must never be a document.** This branch serves whatever a camera, a download or a remote server produced, on the same origin as the bundle. A `/_host/` response therefore carries `X-Content-Type-Options: nosniff`, `Content-Security-Policy: default-src 'none'; sandbox`, and a `Content-Type` from an **allow-list of non-scriptable types** — never `text/html`, `application/xhtml+xml`, `image/svg+xml` or anything else a WebView will execute. Without all three, `location.href = '/_host/dl/<id>'` loads attacker-supplied markup same-origin with **no CSP at all**; a `JavaScriptChannel` is per-WebView, not per-document, so that document can `fetch('/')`, read the nonce out of the entry page's `<meta>`, and use the whole bridge. §7's "the bridge is reachable only from our own pages" depends on this branch never serving a page;
- **the navigation lock is the entry path, not the origin.** `onNavigationRequest` permits `http://127.0.0.1:<port>/` and the bundle's own routes; it does not permit `/_host/…` as a main-frame navigation. Those URLs are for subresources;
- serve it `Cache-Control: private, max-age=31536000, immutable` — the bytes and MIME type at a published id never change.
- **the `Content-Type` is the *caller's* to get right, and `publishHostFile` does not sniff for it**. This bullet is the one obligation in this list that is **not** the server's: the method takes the type from the host app and only gates it against the allow-list above, because an id is immutable once published and deriving the type instead would make new URLs disagree with every one already in a durable row. So the rule is on the host: **pass the type the bytes actually are, derived from the leading bytes, not from the source's name.** A picker's `imageQuality` is a re-encode *request*, not a guarantee — a gallery pick can come back as PNG bytes in a `.jpg` path, and a host that reads the extension then publishes `image/jpeg` over `89 50 4E 47`. `nosniff` is doing its job there, which is why this is a correctness bug rather than a security one: the browser believes the header, so the image decodes by luck while everything that reads the stated type is wrong. A correction is a new id, and the old URL keeps serving the same bytes under the type it was born with. The host's own §8 row is where this is caught; no package test can see it.

**Publication lifetime and revocation.** Each successful `publishHostFile` call writes a separate durable
copy and MIME sidecar under `host/`, with a fresh random id even for identical bytes. It is not
deduplicated or tied to the source file or a SQLite row. Reuse the returned relative URL for that
publication; publishing again on every read accumulates copies. Nothing collects them on its own:
restart, rebind, OTA commit/rollback, bundle GC and sign-out all leave them, and there is no age,
row-count or byte ceiling, no expiry and no automatic eviction. **The absence of automatic collection
is a decision, not a gap.** A published URL lives in durable rows the host cannot read, so a host-side
sweep by age or size would blank images the app still references, with nothing in either log. What the
host owns instead is the explicit half: the app revokes a publication when it deletes the thing that
owned it.

- **`revokeHostFile(url)`** takes the relative URL `publishHostFile` returned and deletes that
  publication's bytes and sidecar. It answers whether a copy was there to delete, so revoking twice is
  not an error and a delete path can be re-run after a crash. The URL is validated against the same id
  pattern that produced it and the file path is rebuilt from the validated id — a caller's string is
  never joined to a directory, exactly as on the way in — and anything else is an `ArgumentError`.
  **The bytes go before the sidecar,** because a serve needs both (above): a failure or a kill between
  the two deletes leaves a URL that already 404s, not one that still serves.
- **`listHostFiles()`** returns every publication still on disk, each with its relative URL, size in
  bytes and last-modified time. That is the reconcile path for a copy whose owning row never got
  written — a crash between the publish and the insert: compare the list with the app's own rows and
  revoke what nothing references. It reads the directory and the entries' sizes, not the sidecars, so
  it reports no content types, and it skips anything that is not a valid id.
- **Both are native-only, and that is also a decision.** There is no bridge method for either:
  publishing is native-only, so the page never holds the authority to delete bytes out of app-private
  storage or to enumerate what is there. It asks one of the app's own methods, which decides.
- **A revoked URL 404s, but the WebView's cache is not the disk.** `/_host/` responses stay `immutable`
  for a year, so a document that already loaded one may keep rendering it from the browser's cache
  after the file is gone — and bytes the page copied into a canvas, an object URL or its own storage
  were never the host's to recall. Revocation reclaims disk and ends new reads; it is not secure
  erasure of what the page already has. A page that must stop showing an image drops the URL from its
  row and re-renders.
- So: revoke the publication in the **same operation** that deletes the row or file that owned it, and
  then "removing the photo removed its copy" is a true thing to tell the user. Do not use publication
  as an account-scoped access-control or secure-erasure mechanism; avoid publishing material that
  needs guarantees the paragraph above withholds. **Do not sweep `host/` by age and do not reset app
  data to reclaim it:** durable rows may still reference those URLs, and an app-data reset also loses
  the user's database and unsent writes.

**`/_host/` is same-origin, so the computed CSP's `'self'` already covers it** for `img-src` and `media-src` in the *bundle's* pages. Don't rely on a laxer directive happening to be there.

**The fallback serves the entry page at any depth, so the entry page's own asset URLs must be absolute.** A build with a relative base (`base: './'` in Vite) emits `<script src="./assets/index-xxxx.js">`; served as the fallback for `/profiles/p-1`, the WebView resolves that to `/profiles/assets/index-xxxx.js`, which has a file extension and is therefore a genuine 404. The page never runs, so nothing in it can report the blank screen. It survives a cold start — that always loads `origin/` — and appears only on a reload, a WebView process restart, a back gesture onto a nested route or an iOS resume after the socket was reclaimed. `valence bundle` warns about it. **One entry page is the whole web app.** Only the entry gets the nonce and the CSP, and an extensionless URL always gets the entry, so a multi-page build (Astro's default, a Next.js export without client navigation) never shows its other pages: `/events/a/` serves the entry, not `events/a/index.html`. Route on the client from the entry; `valence bundle` warns when the build has other HTML pages, and the wizard warns on Astro. Whichever knob your framework uses, the output must reference assets from the origin root: `base: '/'` in Vite; in SvelteKit it is the setting that controls *relative* asset paths rather than the deployment subpath, so check your version's docs.

- Headers:
  - the entry file: `Cache-Control: no-store` and `Content-Security-Policy: <manifest.csp>`;
  - other files: `Cache-Control: no-cache` and `ETag: "<the file's sha256 from the manifest>"`, and a `If-None-Match` naming that tag is answered `304` with no body;
  - `Content-Type` from a small extension map;
  - `X-Content-Type-Options: nosniff`.

**A bundle file's URL is stable across releases, so the hash — not the URL — has to be the cache key.** The path comes from the web build and the port survives a resume, so `/assets/index-Ba1jK_XS.js` means a different file in every release that happens to emit that name. Serving it `max-age=31536000, immutable`, which is what a CDN would do and what Valence did before 0.4, tells the WebView it may use its stored copy for a year without asking: the new bundle downloads, verifies, activates, and the page that renders is the **old** one. Nothing reports it. The update log says `committed`, because the trial only asks that *some* page call `ready()` (§2.4) and the old page does — so the safety net is satisfied by the very code the release was meant to replace, and the next broken release is never rolled back either.

It is easy to believe this cannot happen, because a build tool usually puts a content hash in the file name. Two things escape that: anything copied verbatim out of `public/` (icons, fonts, `manifest.webmanifest`, a service worker), and any release where only such a file changed. There is no safe subset, so there is no exception: `no-cache` plus the hash as a strong `ETag` is **always** correct, and it is not `no-store` — the WebView keeps its copy and a revalidation that matches is one loopback round trip with an empty body. Conditional requests to `127.0.0.1` cost microseconds; being wrong costs a release nobody can tell failed.

`/_host/` files are the one exception, and they keep `immutable`: each publication gets a fresh id, so that URL can never mean different bytes.

**A service worker puts the whole hole back, and the server cannot stop it.** A precaching worker answers from Cache Storage without asking the server at all, so `no-cache` and the `ETag` never run and the page that renders is the previous release's — identical to the `immutable` failure above, including the trial committing on the old page's `ready()`. A bundle does not need one: its files are already on the device and served from loopback, which is what a service worker exists to approximate. Register it only when `inHost()` is false, or leave it out of the build the bundle is cut from. `valence bundle` warns when it sees a registration in the output.

### The system back gesture

Android users expect back to go back, and a `Scaffold` holding a `WebViewWidget` pops its only route instead — so the first swipe from any sub-screen **closes the app.** It is the most common complaint about WebView apps on Android and the first thing a Play reviewer does. Wrap the scaffold:

```dart
PopScope(
  canPop: false,
  onPopInvokedWithResult: (didPop, _) async {
    if (await controller.canGoBack()) {
      await controller.goBack();
    } else {
      await SystemNavigator.pop();
    }
  },
  child: Scaffold(body: WebViewWidget(controller: controller)),
)
```

Two things make it work, and neither is obvious from the rest of §3:

- **`onNavigationRequest` never fires for `history.pushState`,** so a host author who has only read the navigation lock has no reason to think the page has navigable history at all. The web app needs real History API routes for there to be anything to go back to.
  - **A view the page opens without a history entry makes this close the app**, and nothing in the host can warn about it for the reason just given. `canGoBack()` sees History API entries and nothing else, so a detail screen switched on by component state leaves the back stack empty, the else branch runs, and `SystemNavigator.pop()` finishes the activity — the user watches the app disappear from a screen that had a list behind it. Every reachable view pushes on the way in and handles `popstate` on the way out, including the ones the app's own UI can leave by a button. Reported twice from one app as a host defect, both times resolved by an activity dump.
- **History is safe against a reverted trial.** Every entry is a same-origin loopback path, answered from the *currently served* manifest, so going back cannot reach a bundle the host has given up on. The URL is the same; the bytes behind it are whatever is live.

If the web app has modal state of its own it wants the gesture for, the host can emit an event and let the page consume it, but it must still close the app when nothing handles it. Swallowing back is worse than popping too eagerly.

### Logs

**The host forwards the WebView's own output, or a broken bundle is undiagnosable.** Wire `setOnConsoleMessage`, plus `onPageStarted`, `onPageFinished` and `onHttpError`, in `host.dart`. Without them a JavaScript error during the bundle's bootstrap produces nothing at all — no log, no `onWebResourceError`, just a dark rectangle — while the host is working correctly. It is three lines, and it is the first thing to check when a bundle never reaches `ready()`.

**The host also logs every bridge error it returns**, at least in debug builds. `bridgeDispatch` never throws (§4.3): it turns a handler's exception into an error reply, the page's `await call(...)` rejects inside an effect nobody awaited, and the whole failure reaches neither a log nor a screen. A handler that throws on every call is then indistinguishable from one that works — the UI says the reminder is set, and no alarm exists. One line at the dispatch site is the difference between a one-line diagnosis and an afternoon.

### Resume

- **The resume callback can arrive before start-up has finished. Ignore it until the first activation has completed.** On Android the lifecycle observer fires during the first launch, *while* §1's start-up sequence is still running — so a resume handler that touches the server, the store or the active bundle can run before any of them exists (`LateInitializationError`, or whatever your language calls it). §2.3's "the update check runs on UI start, on resume" and the rebind below both describe steady state; neither says when steady state begins. Guard the resume path on "has the host finished starting", or register the observer only after the first `activateForUiStart`. This is the same class of rule as "no transition runs from a background isolate" (§8).
- **The same observer feeds `app.lifecycle` and `app.online` (§4.6).** The host maps Flutter's five lifecycle states onto four of its own, emits only changes, and keeps the current pair for `app.state()`. The start-up guard above applies to the resume *work*, not to the recording: a transition during start-up still updates what `app.state()` returns, even though no page exists to receive the event and the event is therefore dropped rather than queued. The page that loads next reads the current pair and has missed nothing.
- iOS can reclaim listening sockets while the app is suspended. On `AppLifecycleState.resumed`, probe the server and rebind the same port.
- If rebinding succeeds, keep the nonce, so the page keeps working — **unless no page is loaded**, in
  which case reload it on the kept nonce. A suspend can reclaim the socket and kill the WebView's
  content process together, and the page that is not there cannot be kept (§3, "Renderer loss").
- If rebinding fails, rotate the port and the nonce and reload the page. The old page must not keep running against a port we no longer own.
- *Residual risk:* between a reclaim and the rebind, a lazy chunk request could be answered by another process. The upgrade path is request interception (`WKURLSchemeHandler` on iOS, `WebViewAssetLoader` on Android) once webview_flutter exposes it, or a small platform plugin. Until then, keep the startup route's chunks preloaded.

### Renderer loss

The WebView does not run in our process. Its content process is a separate, lower-priority process, and
under memory pressure the OS kills that one first — while the host is still alive with its server, its
store and its state machine intact. **The page is gone and the bundle did nothing wrong.**

**What the host does, wherever the platform reports it.** Treat it as the device's doing, not the
release's: stop the ready timer, reload the *same* manifest at the route the page was on (`origin` plus
the current restoration route, §4.8), and emit nothing — the page is being re-run from the start, so
there is nothing for it to handle. Three rules make that safe:

- **It counts no §2.4 trial strike, and the cap clears `serving` so the next launch does not either.**
  The ready timer belongs to a page that no longer exists; left running it times out and spends a strike
  on a bundle whose renderer the OS killed, and two of those roll back a good release. `onPageStarted`
  arms a fresh timer for the reloaded page, so the trial still gets its whole window. When the cap is
  reached the host also sets `serving = null` and saves, for the same reason the mid-session store block
  does: otherwise step 2 of §2.4 reads `serving == trial` on the next UI start as "the process died while
  serving a trial" and spends the strike there instead. `trial` stays set, so that launch retries it.
  The fresh timer also obeys §2.4's foreground rule: a recovery that happens while the app is in the
  background arms the ticker with its clock **stopped**, because the pause that would have stopped it
  has already been delivered, and the resume starts it instead.
- **It keeps serving whatever was on screen, trial included.** A ready timeout reverts to `current`
  deliberately; this does not, because there is nothing to revert *from* — no release failed. Reverting
  here would also show the trial again on the next UI start and spend the one retry §2.4 grants.
- **It is capped** — three recoveries per launch. The pressure that killed the renderer is usually still
  there, so an uncapped reload is a loop that drains the battery and still shows nothing. After the cap
  the host drops the controller and shows its error view. Dropping the controller is the point:
  **leaving the widget tree is not teardown**, because the controller owns the native WebView, so a
  hidden-but-held WebView gives none of the memory back — the same rule §2.5's mid-session block follows.

**Android cannot reach any of that, and this is the honest statement of why.** The hook is
`WebViewClient.onRenderProcessGone`: return `true` and the app survives, and Android's own documentation
says that if nothing handles it *the framework kills the application process*. `webview_flutter_android`
4.14.1 (the newest release, checked 2026-11-01) exposes no such callback — not in its Dart API, not in
the `WebViewClient` subclass its plugin installs — so the default "unhandled" path always runs:

```text
lowmemorykiller: Kill '…SandboxedProcessService0:0' (19933) … min watermark is breached
chromium: [ERROR:…/aw_browser_terminator.cc:176] Renderer process (19933) crash detected (code -1).
chromium: [ERROR:…/aw_browser_terminator.cc:124] Render process (19933) kill (OOM or update) wasn't
          handed by all associated webviews, killing application.
ActivityManager: Process <app> (pid 19805) has died
```

The host process is killed **by the WebView**, 70 ms after the renderer went, with no Dart frame in
between. For an ordinary Flutter app that would cost one screen; here the WebView is the whole UI, so
the app dies and the user is back on the launcher. Closing it needs native code — an Android
`WebViewClient` that overrides the callback, installed over the plugin's own — which means `valence`
becoming a Flutter *plugin* rather than a pure-Dart package. No native shim is shipped; the
test matrix carries a tripwire that fails as soon as the dependency exposes the callback.

**And on Android it costs a trial strike, which nothing here can prevent.** No Dart code runs, so
`serving` stays equal to `trial` in `state.json`, and the next UI start cannot tell this apart from the
app crashing on the trial's own page — §2.4 step 2 is that check, and it is right to be blunt. So an
eviction during a trial spends a strike, and two of them put a healthy release in `bad` for that
install. Surviving the kill is the only fix, which is the shim. Weakening step 2 is not: it is what
catches a bundle that crashes the host, and a release that cannot be rolled back is the worse failure.

iOS is experimental and untested. The host handles a reported
`webContentProcessTerminated` resource error through the renderer recovery path above.

**One iOS suspend can do both at once**, which is why the reload is not the whole recovery: the OS can
reclaim the listening socket (above) and kill the content process in the same suspend, so a reload fired
from the resume runs against a port the host does not own yet and lands on the WebView's own "cannot
open page". The liveness probe then succeeds from there on, so nothing would ever reload again. Hence
the rule in "Resume": **a reclaimed port keeps the page only if there still is one** — when the rebind
takes the same port and no page is loaded, reload it on the kept nonce.

*Distinguishing it afterwards* (§5.1.1 and the startup-diagnostics guide): `dumpsys activity exit-info`
shows the renderer exiting `reason=3 (LOW_MEMORY)` and the host exiting `reason=2 (SIGNALED) status=9`
within the same second, at `importance=400`, in the observed unhandled-loss case. Those exit reasons
alone do not establish causation: correlate timestamps and PIDs with full logcat. The Chromium
termination line establishes this path for that process; a direct lmkd host kill instead names the
host package in the kill line, and handling renderer loss cannot prevent that separate kill. An ANR
names the affected package.

**The direct host kill is its own case, and the two are read apart by one line each.** Observed: a
return from native Settings where lmkd named the *app's* package, the host's own exit-info reason was
`reason=3 (LOW_MEMORY)` at 533 MB RSS, and **no Chromium termination line was present** — so the
renderer-loss path above is not what happened, and nothing a shim could do would have changed it. An excursion to another app is when it is likeliest: the host is then backgrounded and cached,
which is what lmkd picks. Durable state survives — SQLite, the secure store, `state.json` and the
outbox are all on disk — and the task snapshot behind §4.8 `state.restore` is best effort, so a kept
task resumes the route and a dropped one starts at `/` with null. There is no host-side remedy and
Valence claims none; what the spec owes this failure is that it not be mistaken for the renderer path,
because the two lead to different conclusions: one is a plugin gap native code could close, the other
is the OS reclaiming a large backgrounded process. Capture logcat and exit-info **before** an ordinary
relaunch, which overwrites them. These records do not establish a Valence memory leak or rule out memory
use by app code. Preserve evidence before recovery; a successful restart does not close a prior
intermittent failure.

### Platform setup

- **Android:** `res/xml/network_security_config.xml` permits cleartext for `127.0.0.1` only. This bounds
  the WebView and the platform HTTP stacks; it is **not** a transport boundary for native Dart HTTP, so
  an `http.origins` grant reaches an off-device cleartext host regardless (§4.5).
- **iOS:** use the App Transport Security (ATS) loopback setting the docs-scout confirms. Never `NSAllowsArbitraryLoads`.

### Why not the alternatives

- **`file://`:** SvelteKit 3 and Vite builds emit ES modules plus `modulepreload`, and Android WebView blocks module scripts from `file://` because the origin is null.
- **Service workers:** in WKWebView they need App-Bound Domains, which restrict script injection and message handlers.

---


### 3.1 Debug development server

A debug build also enables Android WebView inspection for `chrome://inspect`. Profile and release never do: the call sits behind `kDebugMode`, so the page, its bridge and its data are not exposed to a USB-attached browser in anything a user can install.

Only `kDebugMode && String.fromEnvironment('VALENCE_DEV_URL') != ''` enables development.
Profile and release ignore the define; the proxy branch and upstream URL are tree-shaken.
The URL is an explicit developer trust grant, never config or manifest data: an HTTP(S) origin
without credentials, query, fragment or a path. Use `http://10.0.2.2:5173` on Android emulators,
or an explicitly trusted LAN origin. Dev-origin code receives the full native bridge,
including secure storage, authentication changes and SQLite. Cleartext LAN traffic has
no integrity: a network peer able to replace it can run code with those privileges.
Use an isolated network, a separate development app id, test accounts and test data.

The WebView still loads the owned loopback origin. A debug-only GET/HEAD proxy fetches the
chosen server, injects the launch nonce before scripts, disables caching and proxies HMR
WebSockets. Reserved `/_host/` paths remain native. Redirects are refused. Neither request
credentials nor native bearer tokens are forwarded. The proxy allocates its HTTP client only
after origin validation and closes the upstream WebSocket if the downstream upgrade fails.
A frame-src/frame-ancestors CSP forbids
subframes and workers, preventing dev service workers from persisting into a store build. Main-frame navigation retains the ordinary origin lock and strict bridge decoding.
Hot updates retain the page and nonce; document reloads re-inject the same launch nonce.
Dev pages cannot consume, commit or fail OTA trials; automatic OTA checks and applyUpdate
are disabled. A verified current or built-in bundle above the floor supplies the schema context.
Sync remains available. Use a separate development app id to isolate local data and accounts.

Development startup logs the upstream origin and explicitly says OTA checks, trials, ready commits
and `bundle.applyUpdate` are disabled. It must not label the development page as a served signed
bundle; the verified bundle supplies schema context only. Each bypassed `handleReady`, `reloadPage`,
update check and `applyUpdate` logs a `dev:` line naming the skipped operation. A resolved bridge
call in this mode is not evidence of trial commit or promotion. Restart without the define to test
signed offline starts and rollback. Diagnostics contain the origin only, never the nonce or tokens.

`valence dev --web-dir web --port 5173` runs the local package's `dev` script with
`--host 127.0.0.1 --port 5173 --strictPort` and prints the debug Flutter command with
`http://10.0.2.2:5173`. Only exact `10.0.2.2`, `127.0.0.1` and case-insensitive
`localhost` targets avoid the LAN grant. Other hostnames and IPv4 addresses require
`--allow-lan` before the script starts. With that flag the runner binds `0.0.0.0`
and warns that LAN mode grants cleartext server code the full native bridge. It
names the selected origin, secure storage, SQLite and authentication risks. Hostnames
are not trusted based on DNS resolution. `--device-host` changes the printed address;
`--allow-lan` applies only to `dev`. Manual Flutter defines bypass this CLI guard and
remain explicit developer trust grants; the runtime has no separate LAN permission.
Package scripts are trusted local code. Stop the command to stop its child. Signing keys, baseline and codegen do not change.
The initial CLI supports Vite-compatible dev arguments (including Vite-based frameworks);
other frameworks can start their own server and use the printed Flutter define directly.

Regression rows: nonce before scripts; no-cache; HMR WebSocket round-trip; reserved host routes;
denied methods, redirects and credential forwarding; dev does not commit or fail trials;
release AOT built with a dev define excludes the upstream URL and proxy implementation.
Dev server binding regressions: default loopback binding and emulator command; off-device address/hostname
refusal before child launch; explicit LAN opt-in through the wizard, all-interface binding
and full-privilege warning; lookalike/malformed hosts rejected without an implicit DNS grant.


## 4. Typed bridge

### Schema 15 returned-field additions

Schema 15 adds only nullable returned fields: `AppInfo.builtins: int?`,
`SyncStatus.reason: string?`, and `BundleStatus.urgent: bool?`. Existing fields
and method shapes retain their meanings. Older schemas omit these fields from
generated delegations; newer pages on older hosts receive null/missing values.
The store baseline remains unchanged until a store release records the new host.

### Schema 16: `notify.pendingIds`

Schema 16 adds one method, `notify.pendingIds() -> int[]`, and changes nothing that shipped.
`notify.pending`'s fields keep the meanings they have always had.

The reason is arithmetic. §6.5 caps the queue at 64 requests and the title, body and payload at
256, 4096 and 4096 UTF-8 bytes, so a full queue of maximum-size requests is roughly 540 KB —
over the 262,144-byte reply cap, which makes `replyOk` answer `E_TOO_LARGE` (§4.2). `notify.pending`
is the only way §6.5 gives a page to discover pending IDs for the cancel-and-re-arm-by-difference
workflow, so that workflow broke exactly on the apps that schedule the most. Trimming
`notify.pending`'s fields instead was rejected: an absent body and an empty one would become the
same answer, silently, on the method whose whole purpose is reconciliation. The cap is not a
blocker on its own — a page whose payloads stay small never reaches it — but the failure is a
capability disappearing under load, with nothing the page can page through.

IDs are bare integers, so 64 of them are about 400 bytes and no field growth can push the reply
over the cap. Both methods read the same native snapshot; neither keeps an app-maintained shadow
list. A host without the notification service returns an empty list from both (§6.5).

`builtins` reports the Valence built-in capability revision, currently 20,
independently of the application's `bridge` schema number. Missing means unknown,
so `(info.builtins ?? 0) >= 5` gates the `data.list.after` addition correctly even
when an app's own schema number is larger. Existing method/event `has()` gates
remain valid. A revision certifies built-in implementation support, not that an
optional method is declared or enabled by this store build.
Declaring `AppInfo.builtins` opts into current built-in parameter shapes:
codegen refuses it if any declared built-in omits a supported optional parameter
(currently `data.list.after` and `auth.setToken.account/discardPending`). This
prevents reporting a revision whose grown params the strict dispatcher rejects.
Methods may still be omitted; gate their presence with `has()` as before.

An app's schema `version` is its own history and it chooses it; a built-in's `since` is not. The floors
the runtime reserves are `link.initial` at 9, `notify.*` and `badge.*` at 11, `push.*` at 12 and `share.image` at 14 — the
names that were in use as app-owned methods before the built-ins existed. Every other built-in delegates
at any `since`. `assertReservedSince` refuses a declaration below a floor **at the built-in's own signature** and names
the reserved number: that is what copying the template and renumbering it produces. A declaration with a
different signature is a method of the app's own that predates the built-in, which §6.5 promises to
preserve, so the signature is the discriminator and no store baseline is needed to read it. A name the
recorded store schema already carries is let through whatever its shape. The floor and the delegation read
the same number, so neither can drift from the other.

`reason` is the last completed ordinary sync attempt's outcome, persisted beside
the offline observation. Scoped attempts count too; it does not certify that all
buckets succeeded. Busy/skipped runs and exceptions preserve the previous outcome,
and so does a scoped run whose buckets match nothing: it attempted no operation,
so it writes no observation and reports `failed`.
A migrated or never-attempted database returns null; no-server runs preserve it.
Account switch/sign-out clears this observation with the other account-owned sync
observations. It is an open string set; unknown reasons are not success. An anonymous 401 is persisted as `failed` (§5.6), without emitting `auth.expired`;
the stored reason and the returned result use the same lease-held classification.
An app needing an acknowledgement tied to
one authenticated bucket must still track its explicit scoped check.

### Revision 20 returned-field additions

`SyncStatus.leaseKind: string?` and `SyncStatus.leaseAgeMs: int?` say which run holds the §5.6 sync lease
and for how long, so a `busy` reply can be acted on rather than only observed. Both are nullable grown
returned fields, gated by `(info.builtins ?? 0) >= 20`, and both are null exactly when a run starting now
would not be refused — including for a lease the host would take over. `leaseKind` is an open string set
(`foreground`, `background`, `push`, or `unknown` for a host older than this revision); treat a value you
do not recognise as "something holds it". Reading them takes no lease and starts nothing. They are a
diagnostic, never a schedule: a page must not spin on `leaseAgeMs` to decide the holder has leaked, since
the TTL and the takeover rules in §5.6 are what resolve that. `leaseAgeMs` counts from when the holder
**took** the lease, not from its last renewal, so it only ever increases while one run holds it;
a page that samples it twice can trust the difference.

`urgent` describes the currently pending bundle's signed manifest, never the
pointer's offered bundle or the currently serving bundle. No pending bundle,
failed re-verification or a concurrent pending change returns null. Both false
and true are meaningful. Reading it verifies local manifest bytes and never
downloads or activates anything. The synchronous Dart `bundleStatus()` API remains;
generated schemas declaring urgency use additive `bundleStatusWithUrgency()`.
Urgency is a UI hint, never permission to bypass trial, ready, rollback or user
confirmation policy. Every pending update still emits `bundle.updateReady`.

### 4.1 IDL: `valence/bridge.schema.json`

```json
{
  "version": 6,
  "methods": {
    "app.ready":          { "since": 1, "params": {}, "returns": "void" },
    "app.info":           { "since": 1, "params": {}, "returns": "AppInfo" },
    "app.state":          { "since": 6, "params": {}, "returns": "AppState" },
    "data.get":           { "since": 1, "params": { "bucket": "string", "key": "string" }, "returns": "json?" },
    "data.list":          { "since": 1, "params": { "bucket": "string", "prefix": "string?", "limit": "int?", "after": "string?" }, "returns": "Row[]" },
    "data.count":         { "since": 5, "params": { "bucket": "string", "prefix": "string?" }, "returns": "int" },
    "data.getMany":       { "since": 3, "params": { "bucket": "string", "keys": "string[]" }, "returns": "Row[]" },
    "data.put":           { "since": 1, "params": { "bucket": "string", "key": "string", "value": "json?" }, "returns": "void" },
    "sync.now":           { "since": 1, "params": { "buckets": "string[]?" }, "returns": "SyncResult" },
    "sync.status":        { "since": 3, "params": {}, "returns": "SyncStatus" },
    "prefs.get":          { "since": 1, "params": { "key": "string" }, "returns": "string?" },
    "prefs.set":          { "since": 1, "params": { "key": "string", "value": "string?" }, "returns": "void" },
    "open.external":      { "since": 1, "params": { "url": "string" }, "returns": "void" },
    "bundle.applyUpdate": { "since": 1, "params": {}, "returns": "void" },
    "bundle.status":      { "since": 6, "params": {}, "returns": "BundleStatus" },
    "secure.get":         { "since": 2, "params": { "key": "string" }, "returns": "string?" },
    "secure.set":         { "since": 2, "params": { "key": "string", "value": "string" }, "returns": "void" },
    "secure.delete":      { "since": 2, "params": { "key": "string" }, "returns": "void" },
    "auth.setToken":      { "since": 2, "params": { "token": "string?", "account": "string?", "discardPending": "bool?" }, "returns": "void" },
    "auth.hasToken":      { "since": 2, "params": {}, "returns": "bool" },
    "auth.account":       { "since": 13, "params": {}, "returns": "string?" },
    "http.request":       { "since": 4, "params": { "url": "string", "method": "string?", "headers": "json?", "body": "string?" }, "returns": "HttpResponse" }
  },
  "events": {
    "sync.changed":       { "since": 1, "payload": { "buckets": "string[]" } },
    "sync.done":          { "since": 6, "payload": { "result": "SyncResult" } },
    "bundle.updateReady": { "since": 1, "payload": { "seq": "int" } },
    "app.resumed":        { "since": 1, "payload": {} },
    "app.lifecycle":      { "since": 6, "payload": { "state": "string" } },
    "app.online":         { "since": 6, "payload": { "online": "bool" } },
    "auth.expired":       { "since": 2, "payload": {} }
  },
  "types": {
    "AppInfo":      { "platform": "string", "host": "int", "bridge": "int", "bundle": "int", "locale": "string" },
    "AppState":     { "lifecycle": "string", "online": "bool" },
    "Row":          { "key": "string", "value": "json", "usn": "int" },
    "SyncResult":   { "buckets": "string[]", "changed": "int", "offline": "bool", "reason": "string?", "pending": "int?" },
    "SyncStatus":   { "pending": "int", "lastSyncedAt": "int?", "offline": "bool" },
    "BundleStatus": { "serving": "int", "pending": "int?", "trial": "int?", "reason": "string", "offered": "int?", "checkedAt": "int?" },
    "HttpResponse": { "status": "int", "headers": "json", "body": "string" }
  }
}
```

**`AppInfo.bridge` is the app's own schema `version`, not Valence's built-in version.** It is the same integer as `requires.bridge`'s default and as the `hostBridgeVersion` codegen emits, and the app numbers it: an app that adds six methods of its own is at 6 regardless of which built-ins it carries. It answers exactly one question — *does this host run my schema or an older one of mine* — and `has()` answers it per name. It is **not** a Valence capability number, so it must never be compared against a built-in's version (§4.2, the `after` gate). The two coincide only for an app that has never added a method.

The type language is `string | int | num | bool | json | void | <TypeName>`. A `[]` suffix means a list and a `?` suffix means nullable; for example `json[]?` is a nullable list. `json` allows any JSON value, including null.

**A `json` param generates the TypeScript type `Json`, which is an index signature,** and a TS `interface` has no implicit index signature — so the obvious `export interface Snapshot { … }` will not pass to a `json` field, with the opaque "Index signature for type 'string' is missing". Declare the shape as a `type` alias instead. Prefer a named schema type to `json` wherever the shape is actually known: it generates a strict decoder on both sides.

**`codegen` rejects:**

- names that would break the generated code: Dart reserved words and built-in identifiers, `Object` members, and `toJson`/`fromJson`;
- reserved type names (`Json`, `String`, `Methods` and so on);
- two names that become the same identifier (`dataX.get` and `data.xGet`).

**Evolution rules (enforced):**

- **The schema is additive only.** `valence bundle --store` (the built-in bundle of a build you submit to the stores) records the shipped schema in `baseline.storeSchema`. A plain `--builtin` build for local testing doesn't. From then on, `codegen`:
  - refuses to change or remove any method, event or type that a store build shipped;
  - refuses to lower `version`;
  - requires every new method and event to have `since` above the shipped `version`, so `has()` stays truthful on old hosts.
- To change something, add a new method (`name.v2`) with `since = version + 1`, and bump `version`.
- `data.put` is allowed only on buckets listed in `writable`.
- **`--store` checks the schema against the recorded baseline before replacing it,** with the same three rules, and refuses the build otherwise. `--rebaseline` overrides that, and warns. Without this, the guard above is one command away from being gone: `--store` is the only writer of `storeSchema`, so re-running it rewrites the record that the check is made against — and a change `codegen` had just refused then passes with nothing left to show it was ever refused. `baseline.json` is the only evidence of what the stores reviewed and nobody can reconstruct it afterwards, so `--store` also prints what it recorded (`bridge`, `routes`, and every name new since the last one). Treat the file as append-only in review.
- **Additive-only is a *wire and store* guarantee, not source compatibility.** Old bundles keep working, `has()` degrades gracefully and the stores see a superset — but a new method lands in the generated `BridgeHandlers` interface, so the host and every test double stop compiling until it is implemented. That is intentional: the one thing worse than a compile error here is a shipped schema with no handler behind it. Bump the schema and write the handler in the same commit.

**Retiring a method (`"retired": true`).** Additive-only means a method an app invented and later
replaced can never be *removed* — an old bundle on an old phone is entitled to the method it was built
against — and until 0.4 that was the whole story, so the consequences were permanent: a declaration in
every future baseline, an abstract member of `BridgeHandlers` backed by Dart that can never run, and a
stale-tooling warning (§4.3) for ever about a method that is deliberately the app's own. A permanent
warning is how a build output stops being read. `"retired": true` on a method says *this name is mine, it
is finished, and nothing calls it*:

```json
"notify.daily": { "since": 1, "retired": true, "params": { "hour": "int" }, "returns": "void" }
```

- **The wire contract does not move.** The name, its `since`, its params and its return type stay in the
  schema, in `baseline.storeSchema`, in `METHOD_SINCE` and therefore in `has()`, which still answers
  `true`. Nothing an old bundle can observe changes except the reply.
- **`codegen` generates the answer instead of demanding one.** The method keeps its place in the
  `BridgeHandlers` interface, and `ValenceBuiltins` gains a concrete implementation that throws
  `E_UNSUPPORTED` — so the app's own handler, and the native code behind it, can be deleted. That is the
  point of the marker: before it, the only way to stop maintaining dead native code was to leave it there.
- **The generated TypeScript keeps the method and marks it `@deprecated`** on its entry in the `Methods`
  map, which shows in a hover or an explicit `Methods['name']` reference. It is **not** a diagnostic at a
  `call('name', …)` site: the method name reaches `call` as a string argument, which TypeScript does not
  treat as a reference to the property, and `tsc` never reports deprecations at all. So the marker is a
  label, not a gate — deleting the page-side calls is a step you take, not one the compiler makes you
  take. Making it a gate would mean excluding retired names from the callable key union, which is a
  `@getvalence/bridge` change, because `METHOD_SINCE` is typed over `keyof Methods`.
- **The stale-tooling warning is suppressed for it**, because a retirement *is* the deliberate statement
  that warning asks for.
- **`retired` is not part of the shape the additive guard compares**, so marking a shipped method retired
  — and unmarking it — is never a breaking change. Unmarking restores the abstract handler, and the host
  stops compiling until the method is implemented again, which is the right failure.
- **A built-in, a core method and a plugin method cannot be retired.** None of the three is the app's to
  retire: a built-in and a plugin method already have a generated implementation, so the marker would
  replace working behaviour with `E_UNSUPPORTED`, and the core methods of §4.1 are required to exist.
  `codegen` refuses all three by name.

**Retirement is a claim about bundles, and only the developer can make it.** `has()` still answers `true`,
so a bundle that *does* call the method stops working the moment the retiring host ships — the reply turns
from a result into `E_UNSUPPORTED`. The number that decides it is the lowest `requires.bridge` among the
bundles a device can still be served: **every** local release plus the built-in bundle. The published
floor is deliberately not subtracted — it is a per-install high-water mark raised only when a device
*commits* a bundle carrying it (§2.2), and §2.4 serves `current` without enforcing check 4, so a device
whose last commit predates the raise keeps serving that older bundle. Subtracting the floor would report
a safer number than the field, which is the one direction this row must never be wrong in. `valence doctor`'s **`oldest servable bundle`** row reports it,
because computing it by hand across `baseline.json` and `dist-ota/manifests/` is exactly the arithmetic
nobody does twice. The row sees only the releases on this machine, so it says so.

**The row also answers whether a servable bundle still *calls* a retired method,** because the floor
alone does not decide a retirement: a bundle at or above the line that calls it breaks. The CLI owns every
manifest and every content-addressed file, so it searches them, and two things keep the answer honest.
`codegen` emits `METHOD_SINCE` — `"notify.daily": 1` — into **every** bundle it has ever built, call site
or not, so a declaration table must not count as a call; the row strips `"<name>": <n>` in either quote
style first, which is the step a hand-scan gets wrong in the unsafe direction. And a text search cannot
prove absence: a name a bundle assembles at runtime, or a file that will not decode, is unknown, and the
row says so rather than granting permission it cannot grant. A method no servable bundle references
reports safe; one that is still referenced is measured **against the published floor**, which is the only
lever that ends the hazard:

- **No floor published:** **WARN.** Every install can be on any of those bundles, and the row names the
  seq to publish a floor above.
- **One or more referencing bundles at or above the floor:** **WARN**, with how many. A device on one of
  those gets `E_UNSUPPORTED` whatever it has committed, so this is a hazard the operator can act on, and
  the row names the seq that brings the count to zero.
- **Every referencing bundle below the floor:** **PASS**, with the residue stated in a sentence: the only
  install still affected is one that has never committed that floor, which keeps serving an older bundle
  and which no checkout can see.

The floor is still never *subtracted* from the `requires.bridge` line above — that would report a safer
number than the field. What it does here is split a count. Without the split the WARN was **unclearable
by any supported action**: publishing a floor above every referencing bundle and seeing a device
commit it moved nothing, and the only thing that silenced the row was deleting release manifests from
`dist-ota/`, trading a warning for the local record of what was signed. A standing warning about a state
the operator cannot change is how a build output stops being read, which is the failure §4.1's retirement
marker exists to end.

### 4.2 Wire protocol

| Direction | Mechanism | Payload |
|---|---|---|
| JS → host | `window.Valence.postMessage(str)` (webview_flutter `JavaScriptChannel` named `Valence`) | `{"id": n, "n": "<nonce>", "m": "data.get", "p": {…}}` |
| host → JS (reply) | `runJavaScript(bridgeReplyScript(reply))`, which produces `window.__valence&&window.__valence.r(<json>)` | `{"id": n, "ok": true, "v": …}` or `{"id": n, "ok": false, "e": {"code", "message"}}` |
| host → JS (event) | `runJavaScript(BridgeEvents.<name>(…))`, which produces `window.__valence&&window.__valence.e("<name>",<json>)` | the event payload |

Error codes. **The set is closed:** add to it here rather than inventing one per app, or four native capabilities produce four conventions and a typed bridge stops being uniform.

- `E_UNKNOWN`: the method isn't in the generated table.
- `E_PARAMS`: the params failed decoding.
- `E_UNSUPPORTED`: the host bridge is older than the method's `since`.
- `E_DENIED`: a bad nonce, a write to a non-writable bucket, or a disallowed URL scheme.
- `E_CANCELLED`: the user backed out of native UI. Cancellation is not an error, not a denial and not a fault, and it is the *most common* outcome of every picker, camera, share sheet and biometric prompt — the spec's own built-ins only dodge the question because none of them opens modal UI. **Throw it only when the success type cannot express absence:** prefer a nullable return (`Media?`) where the type can say "nothing", and reserve the code for a non-nullable one.
- `E_TOO_LARGE`: the message is over the cap below.
- `E_PENDING`: the call would have discarded local writes that have not reached the server. The only
  thrower is `auth.setToken` on an account switch (§4.4); it names the number of queued writes, and the
  caller either syncs them or passes `{discardPending: true}`. A refusal, not a fault: nothing changed.
- `E_OFFLINE`: the OS reports no network interface, so the call was never going to reach anything. Today
  only `http.request` throws it (§4.5). It is the one failure where the honest UI is silence rather than
  an apology, and it discloses nothing — "this device has no network" is not the remote's secret. **It is
  not reachability:** a captive portal, a firewall or a server that is down is `E_INTERNAL`, because the
  host's connectivity source reports interfaces (§4.6) and cannot tell those apart.
- `E_TIMEOUT`: a host-side deadline passed — today only `http.request`'s 20 seconds (§4.5). Also
  host-side, so it names no remote.
- `E_INTERNAL`.

**Messages are JSON strings, capped at 256 KB of UTF-8 in each direction (`MAX_MESSAGE_BYTES`).**

- On Android a message travels through Binder, whose transaction buffer is around 1 MB and is shared across the process. Overrunning it kills the WebView, with no reply and no error either side can catch.
- **Inbound (JS → host), `@getvalence/bridge` refuses before `postMessage`,** because that is the only point where a promise still exists to reject with `E_TOO_LARGE`. It measures `TextEncoder().encode(msg).length`, not `msg.length`: a 100,000-character Japanese note is ~300 KB of UTF-8 and only ~100,000 UTF-16 code units, so a length check passes it and the host then rejects a message it cannot reply to. **This check is cooperative, not a control** — any page can call `window.Valence.postMessage` directly — so it is a usability guard. A host that also caps inbound size must extract the `id` *before* rejecting, so the reply can be delivered; a host that only logs and drops leaves the page's promise pending for ever, since the client has no per-call timeout.
- **Outbound (host → JS) is the half that bites,** and the generated dispatcher caps it: it has the `id`, so an over-cap reply is replaced by `E_TOO_LARGE` rather than sent. Without that cap a single large reply can kill the WebView mid-trial — and if the WebView dies while `serving == trial`, the ready timer times out, the next launch counts the second strike, and §2.4 puts a **healthy** bundle in `bad`, which is final. A release rolled back for ever with no crash log is the worst outcome in the system, and an uncapped reply is a way to reach it.
  - **`data.list`'s `limit` therefore has a default of 100 and a hard maximum of 500,** clamped by the host rather than trusted from the page. Without them `data.list({bucket})` over a few thousand rows is that failure.
  - **`after` is what makes the clamp survivable, and it is not optional for correctness.** Pass the last key of the previous page and the scan resumes strictly after it. Without it a bucket past 500 rows has **no complete read at all**, and the damage is not a short list — a truncated list is indistinguishable from a short one, so a stored key that happens to fall outside the first page reads as a key the device has never heard of. (Observed: a configured device shown a first-run chooser because its saved row was row 600 of 912.) A prefix is not a general answer; real key spaces are not evenly distributed, and one prefix can cover almost every key. Implementation: `key` is the leading column of `kv`'s primary key, so this is an index range scan, and paging by key rather than by offset means a concurrent sync cannot shift rows across a page boundary. A cursor key that no longer exists still resumes in the right place. **An absent cursor is `null`, never the empty string:** `''` is a valid key — only `.` and `..` are refused — so a host that reads `after: ''` as "no cursor" hands back the same first row on every page, and a bucket whose first key is empty can never be enumerated at all.
  - **`data.count` answers the size and presence questions without reading rows.** "How much does this device hold?" and "is this key space empty?" otherwise cost every row's JSON through the cap that started this paragraph. Live rows only: a tombstone is not a row the page can read.
  - **`after` is a param on a `since: 1` method, so `has('data.list')` cannot gate it.** Gate on `has('data.count')` — the two ship together at version 5. A host older than that rejects the unknown field with `E_PARAMS`, because the generated decoders are strict (§4.3).
    - **Never `app.info().bridge >= 5`.** `AppInfo.bridge` is the **app's own schema `version`**, which the app numbers itself, and it coincides with Valence's built-in version only for an app that has never added a method. An app with six methods of its own is at version 6 *before* `after` exists, so `app.info().bridge >= 5` is true on every host it has ever shipped — including the one that answers `E_PARAMS`. The gate reads as the more robust of the two and is the one that breaks, and it breaks on exactly the apps big enough to need paging. (Observed: an app at schema 6 took this gate and shipped a bundle that threw `E_PARAMS` on every installed host.)
    - **A grown param's only gate is a sibling name, and `codegen` requires it.** A param has no `since` of its own, so the one thing a page can read is another *method or event* that arrived in the same version — `has('data.count')` for `after`. So a built-in that grows a param ships alongside a name at that version, **and the runtime records which name that is**: an app that declares `after` without declaring `data.count` is refused, because otherwise the one gate this section permits answers `false` on every host that app will ever ship, including the ones that accept the cursor, and a page following this advice never pages at all. The check is in `assertBuiltinShapes`, not `assertAdditive`, because the trap needs no store baseline — a schema can be born with the param and without the sibling.
    - **Which is also why a grown param requires the schema `version` to rise with it.** `assertAdditive` refuses a built-in that gains a param while `version` stays at the shipped number: the sibling needs a version to arrive at, and the recorded store baseline needs to see the change.
  - **A key `.` or `..` is refused by `data.put` with `E_PARAMS`.** They are the two values `encodeURIComponent` leaves untouched, so a server that maps a key into a URL path sees them resolve away as dot segments and the write lands on the collection or the root. A server that rejects the batch for it then rejects the **same** queued write on every later run, because push replays the outbox (§5.5): one bad key and nothing in that bucket syncs again, with no method the page could use to clear it. Refusing at the trust boundary is what keeps that out of the outbox; a server-side check is defence in depth, not the fix.
- **Large byte payloads stay outside the bridge.** The bounded exception is `share.image` (section 4.11): at most 128 KiB of inline PNG/JPEG bytes or an active signed bundle image key. There is no blob, no file handle and no shared scratch directory, and base64 adds a third again on top. Native bytes reach the page over the loopback server's reserved `/_host/` prefix (§3). Outside that bounded exception, bytes going the other way — an image to share, a file to upload — are **regenerated host-side from parameters**: the page sends what to draw, or a key the host already holds, and the host produces the bytes. There is deliberately no inbound HTTP path. The server is GET and HEAD only (§3), the nonce is checked by `bridgeDispatch` and never on HTTP, and the port is not a secret — so a `PUT /_host/…` would let any app on the device write into app-private storage unauthenticated.
- **A method that does take bytes validates in this order,** because the page is untrusted and "a share method" is otherwise a way to write attacker-chosen bytes to disk under an attacker-chosen name: cap the *encoded* length before decoding; decode; check the magic bytes against the type the method claims; require the file name to be a plain leaf matching an explicit pattern; write into a scratch directory the host wipes before each use.

**The host is a trust boundary.**

- Every message goes through the generated `bridgeDispatch` with the current nonce and strict decoders: unknown fields, wrong types and non-JSON input are all rejected.
- Scripts are built only by the generated helpers, which use `jsonEncode`. Raw strings are never concatenated into a script.
- `open.external` accepts only `https:`, `mailto:` and `tel:` URLs.
- **The `valence.` prefix is reserved for the host.** `prefs.get` and `prefs.set` reject `valence.*` keys with `E_DENIED`, so the web can't tamper with internal state such as the sync lease.

**Emitting an event.** The host runs the generated builder in the WebView: `controller.runJavaScript(BridgeEvents.syncChanged(buckets: [...]))`. The builder renders the whole call through `jsonEncode`.

- **`window.__valence` does not exist until the entry page has loaded,** so an event emitted before that is silently dropped — and the interesting ones arrive exactly then (a notification tap that cold-starts the app, connectivity returning during startup). **The host buffers event scripts and flushes them on `onPageFinished`,** and flushes again after every reload, because an update or a reverted trial reloads the page.
  - **The buffer is bounded**, because `onPageFinished` is not guaranteed: a host whose entry page never finishes, on a device it keeps syncing for, would otherwise grow the list for the life of the process. The oldest go first and the host logs the drop — for every event in it, the newest is the one worth delivering.
  - **§4.6's two state events are the exception and are not buffered at all.** They are state, and the rule below is to re-derive state rather than replay it, so the host drops them when no page is loaded and the page that loads next calls `app.state()`.
- For state rather than one-shot notifications, prefer re-deriving to replaying. `sync.changed` works this way: on resume the host compares each pair's `max_usn` with the last value the page was told (§5.6).

### 4.3 Codegen (`node valence/valence.mjs codegen`)

It emits three files:

- **`mobile/lib/valence/config.g.dart`**, from `valence.config.json` and `keyring.json`: `valenceAppId`, `valenceOtaBase`, `valenceSyncBase`, `valenceKeyring` and `valenceWritableBuckets`.
- **`mobile/lib/valence/bridge.g.dart`**:
  - `const hostBridgeVersion`, which is the value check 5 compares `requires.bridge` against;
  - one strict `fromJson` per type and per params class;
  - the abstract `BridgeHandlers` interface;
  - `bridgeDispatch(h, raw, nonce:)`, which never throws, and which replaces an over-cap reply with `E_TOO_LARGE` (§4.2);
  - the `BridgeEvents` script builders and `bridgeReplyScript`.
- **`<web>/src/lib/valence/bridge.g.ts`**:
  - `Methods` and `Events` type maps;
  - `METHOD_SINCE` and `EVENT_SINCE`;
  - `BRIDGE_VERSION`.

- **`<web>/src/lib/valence/bridge.g.ts`** also binds that table to the runtime with one `createBridge` call and re-exports the surface typed for this app: `call`, `has`, `on`, `ready`, `connect`, `installShim`, plus `BridgeError`, `MAX_MESSAGE_BYTES`, `inHost` (`traceBridge` is the one export a debug tool imports from the package directly, since it needs no schema), `Json` and `AppShim`. **App code imports from `bridge.g.ts`, never from `@getvalence/bridge` directly** — the generated file is what makes `call('data.get', {bucket, key})` checked against this schema.

`@getvalence/bridge` provides, for every app:

- `call(m, params)`, where params are required whenever any field is required, and which refuses a message over `MAX_MESSAGE_BYTES` of UTF-8;
- `has(name)` and `connect()`;
- `on(event, fn)`, whose unsubscribe returns `void` so it is a valid React effect cleanup;
- `ready()`;
- `installShim()`;
- `inHost()` and `BridgeError`;
- `traceBridge(fn)`, which reports each finished generated `call()` to a debug panel: method, milliseconds, the `BridgeError` code, and for `http.request` the origin and path without the query plus the HTTP status. **It never carries params other than that URL, bodies, headers, credentials, query strings or fragments, and a non-http(s) URL is dropped.** A path can still hold an identifier, so a trace is debug data. A throwing or rejecting listener changes nothing, and with no listener a call returns the transport's own promise. It is imported from `@getvalence/bridge` directly, because it is not a native feature and needs no schema.

**A bridge call that appears not to come back has three places to be stuck, and they are told apart by different instruments**. The three are: the message never dispatched; the host ran the method and the reply never reached the page; or the reply reached the page and whatever was *watching* the page never saw it. Work from the outside in, because the cheapest signal rules out the most:

- **`traceBridge` observes settlement of generated `call()` promises.** A correlated trace without an error code in host mode establishes a successful round trip for that call. An error trace can also be a client-side refusal before dispatch; a shim trace makes no native round trip. A missing trace is inconclusive unless the listener was installed before the call and its output was captured reliably. The trace carries a method name, not a request id: overlapping calls to the same method need app-owned correlation. `connect()`, `ready()` and the `link.initial` call `onLink()` makes internally use the raw transport and are not traced.
- **The host logs error replies before attempting delivery** (§3 Logs). A `bridge error` line establishes that dispatch produced an error reply, including refusals during nonce validation or strict decoding. It does not establish successful delivery to the page. The host emits no corresponding line for a successful reply.
- **Rule out the one state that drops a message outright.** A host under a §2.5 mandatory store update discards every bridge message without a reply, so there is nothing for either instrument above to carry — that is "never dispatched" in its one permanent form. It **logs one line** when it starts doing so (`bridge: dropping messages, a store update is required`), once per state rather than once per message, so a page retrying in a loop does not bury it.
- **Probe with a known non-mutating read, not an automatic replay.** `app.state`, `app.info`, `sync.status` and `data.get` take no sync lease and start no sync. A successful probe establishes that its own request/reply path worked at that later time; it cannot rule out a lost or stalled earlier request. Check app/plugin method semantics before repeating any other call, and do not replay writes, native actions or network requests merely because an observer timed out: the first call may already have taken effect. Record the wrapper and inner-tool deadlines and the last completed phase. A shorter outer deadline can suppress the inner diagnostic. A painted page, live process and absent ANR do not locate the failed dispatch/reply/observer boundary.
- **Record the failure and the recovery as separate observations.** A retry that succeeds does not retract the one that did not, and collapsing them loses the only evidence that something intermittent happened.

**`has()` takes a method name *or* an event name,** because it answers one question — can this host do this — and a caller should not have to know which kind a name is to ask it. `createBridge` therefore receives both generated tables, `METHOD_SINCE` and `EVENT_SINCE`.

- **Gate the feature behind an event, not the subscription.** `on()` for an event a host has never heard of subscribes happily and then never fires. That is harmless for the listener and not harmless for the feature: a page that writes a home-screen widget on `app.lifecycle` simply stops writing it on an older host, with nothing to tell it to keep doing something else instead. The silent no-op is the shape this system keeps producing bugs in, so the gate has to be askable.
- An unknown name is `false`, never a throw: `has()` exists to be asked about names this host may not have.
- On the web `has()` is true for a method the shim implements and **false for every event** — there is no host, so no host event will ever fire.
- **`eventSince` is a required argument, not an optional one.** Defaulted, an app that upgraded `@getvalence/bridge` without regenerating would get `has(<any event>)` answering `false` on every host, silently and for ever — while the widened signature is exactly what lets that call compile. Required, a stale `bridge.g.ts` fails to build and names what to regenerate.
- **Therefore one name is a method or an event, never both.** `has()` resolves a name against one merged table, so a name declared as both would answer for whichever won — `false` for an event the host really does emit. `parseSchema` refuses the collision, in the same pass that refuses two names becoming one identifier.

When `window.Valence` is absent (a normal browser), `call` routes to `shim.ts`, which implements methods with `fetch` and storage or throws `E_UNSUPPORTED`. That is what lets **one web codebase serve both the website and the app**.

The Dart side is symmetrical: `bridge.g.dart` imports its decoders, its reply builders and the reply cap from `package:valence/codegen.dart`, and `BridgeError` and `ValenceConfig` from `package:valence/valence.dart`. Nothing it needs is emitted inline, so a fix to any of them ships with a package upgrade.

**A built-in method may be omitted from the schema; it may not be redefined.** `app.*`, `data.*`, `prefs.*`, `sync.*`, `secure.*`, `auth.*`, `open.external` and `bundle.applyUpdate` are implemented by the `valence` package, and the generated `ValenceBuiltins` delegates to it. An app that never syncs can drop `sync.now` entirely. An app that keeps the name and changes the params or the return shape would compile, pass the wrong arguments to the runtime, and be caught only on a device — so `codegen` refuses it and names the shape it must keep. The *name* of a returned type is the app's; its fields are not.

**A built-in can still *grow*, because the rule above is about redefining, not about extending.** When a runtime release adds a field to a built-in's return type — `SyncResult.reason` in 0.4 is the first — that field is **optional in the schema**: an app that declares it gets it, an app that has not regenerated keeps its old shape and keeps generating code that compiles, and nothing else about the method moves. Both guards know about it: `assertBuiltinShapes` accepts the type with or without the field, and §4.1's additive-only check treats adding it to an already-shipped type as additive — otherwise the one upgrade this paragraph describes would be refused for every app that has ever run `bundle --store`, and the only way through would be `--rebaseline`, which overwrites the schema the stores reviewed. `codegen` still refuses the field at a type other than the one the runtime declares, and still refuses any change to the fields that were always there.

**A grown field is always nullable, because nothing else gates it.** A method carries `since` and is gated by `requires.bridge`; a *field* on a type carries neither. The host's `bridge.g.dart` ships in the APK and the page's `bridge.g.ts` ships in a bundle, so an OTA release generated after the field was added lands on hosts built before it, and those hosts simply do not put it in the reply. Typed `string` that would be a lie the type checker endorses; typed `string?` it is the same "ask whether this host has it" that `has()` gives a method. A page that wants the field without the null check waits for its own store release — the same rule as any other newer capability.

`codegen --check` exits non-zero if the generated files are stale. CI runs it.

### 4.4 Secure storage and the bearer token

Every app with private synced data needs two things the bridge did not have: somewhere to keep a
credential that is not the SQLite file, and a way to make the host's own requests authenticated. Before
this, four apps invented their own, and none of them got past it cleanly — a token in `prefs` is in a
plain-text table inside a backed-up database, and a token the page holds cannot reach the sync driver,
which is the one component that makes the requests.

Valence takes no position on *how* you log a user in. The page does that against your API, by whatever
means, and hands the host the resulting token. That is the whole model: **bring your own token.**

```json
"secure.get":     { "since": 2, "params": { "key": "string" }, "returns": "string?" },
"secure.set":     { "since": 2, "params": { "key": "string", "value": "string" }, "returns": "void" },
"secure.delete":  { "since": 2, "params": { "key": "string" }, "returns": "void" },
"auth.setToken":  { "since": 2, "params": { "token": "string?", "account": "string?", "discardPending": "bool?" }, "returns": "void" },
"auth.hasToken":  { "since": 2, "params": {}, "returns": "bool" },
"auth.account":   { "since": 13, "params": {}, "returns": "string?" }
```

```json
"auth.expired":   { "since": 2, "payload": {} }
```

**Where the bytes go.** Android: the Keystore, through `flutter_secure_storage` — an AES-GCM record in a
preferences file whose key is wrapped by a hardware-backed RSA key, which is what that plugin now does
instead of the deprecated `EncryptedSharedPreferences`. It needs `minSdk 23`. iOS: the Keychain, with
`first_unlock_this_device` accessibility, so a background sync after a reboot-and-no-unlock has no token
and reports itself offline rather than crashing. iOS is experimental and untested.

- **`secure.set` takes a non-null value and `secure.delete` is the only delete.** `prefs.set(key, null)`
  and `data.put(bucket, key, null)` both delete, so this is deliberately the odd one out: there is one way
  to remove a credential and it says so at the call site. A reviewer reading `secure.set(k, maybeNull)`
  cannot tell whether clearing was intended.
- **The `valence.` prefix is reserved,** exactly as it is for `prefs` (§4.2), and refused with `E_DENIED`.
- **Secure storage is not a cache.** `resetOnError` is on, so a record the platform can no longer decrypt
  — a restored backup, a changed lock screen on some devices, a Keystore the OS has invalidated — is
  dropped rather than thrown. Treat every read as "may be absent": a token that vanishes means the user
  logs in again, which is correct, and anything the app cannot regenerate does not belong here.
- **A failure to reach the platform at all is a null, not an exception.** A host running in a unit test, a
  background isolate without `DartPluginRegistrant.ensureInitialized()`, or a device whose Keystore is
  broken all read as "no value" with a log line. The alternative is an unhandled `MissingPluginException`
  inside a sync, which fails the whole run for a bucket that may not even be authenticated.

**The token.** `auth.setToken(token)` writes it at the reserved key `valence.auth.token`; `auth.setToken(null)`
deletes it. Because the key is reserved, **`secure.get` can never read it back** — the page can set it,
replace it and clear it, and can ask `auth.hasToken()` whether one is there, which is all a login screen
needs after a cold start. The host then attaches it itself:

- `Authorization: Bearer <token>` on every pull and push of a **writable** bucket (§5.3, §5.5);
- and on every `http.request` the host performs for the page (§4.5).

The other reserved key a page can never read is `valence.http.cookies`, the persisted half of the
optional §4.5.1 cookie jar. It is written only by the host, cleared by every path that clears the token,
and holds session cookies only when the compiled §4.5.1 `sessionCookieDays` opt-in allows it.

**Public read-only buckets stay unauthenticated,** so a CDN can serve them and a cache can keep them. If a
read-only bucket needs a user's identity it is the wrong shape for this: make it writable, or put the
identity in the path your publisher writes.

**`ValenceConfig.authToken` still wins when set.** An app with its own refresh loop in Dart keeps that
callback, and the stored token is only the fallback — so this is additive for a 0.3 host too.

**A 401 means the token is gone, not that the network is.** The host:

- emits `auth.expired` once per sync run, so the page can show a login screen, refresh and call
  `auth.setToken` again;
- **keeps** the stored token, because a refresh flow usually needs to present the expired one;
- reports `SyncResult.reason == "unauthorized"` for that run.

**`reason` is an open set, and an unknown value means "not ok".** `"failed"` reports an incomplete
run caused by a server response or protocol failure (including an anonymous 401), without expiring
the login. `"unauthorized"` is the first value added
after `ok`/`busy`/`offline`, and a page that compares `reason === 'ok'` keeps working, while one that
compares `reason === 'offline'` to decide "stale" does not. Values may be added; a page must treat
anything it does not recognise as a run that did not fully succeed. (A new *value* is not a new field, so
nothing in §4.3's growth rule gates it — which is exactly why it has to be stated here.)

**Switching accounts (`account`, since 13).** A phone is shared and a token is replaced far more often
than an app changes user, so the host cannot tell a refresh from a different person by the token alone.
`auth.setToken(token, {account})` takes an **opaque account id** — whatever the app's own identity for
that user is, a subject claim or a hash of it, never a password — and the host keeps it beside the token
at the reserved key `valence.auth.account`. It is written only by this method and read back only by
`auth.account()`.

- **The recorded id changing is the switch.** A call naming the same id is a refresh and does nothing but
  replace the token. The first call that names an id when none is recorded **adopts** it and clears
  nothing: that is an app upgrading to the account-aware shape with its current user signed in, and
  wiping there would destroy the data of the very user who is holding the phone.
- **A switch refuses to run over queued writes.** If the outbox is not empty the call throws
  `E_PENDING` and nothing changes — not the token, not a row. Those writes were made by the account
  that is being replaced, and the host attaches whatever token is stored *at the moment the request is
  made*, so letting the switch through sends user A's rows to the server under user B's credentials.
  `{discardPending: true}` is the only way past it, and it means what it says: the queued writes are
  deleted unsent.
  - **The guard does not depend on there being a writable bucket left.** A host whose `writable` set is
    empty — an update that removed the last one — still checks the outbox, still throws `E_PENDING`,
    and still clears the outbox and the sync observations when let through. Rows queued under the
    config that admitted them outlive it, and skipping the check because there is nothing to delete is
    how they would be pushed under the next account's token the day a writable bucket came back.
- **A switch clears every writable bucket:** its `kv` rows, its `bucket` row — the `max_usn` cursor
  and `synced_at` with it — the whole outbox, and the host's own sync observations
  (`valence.sync.lastSyncedAt`, `valence.sync.offline`), in one transaction, **before** the new token is
  stored. B must not see A's rows on a shared phone, B's first pull must start at zero because B's
  server-side `usn` numbering has nothing to do with A's, and `sync.status()` must not answer "synced a
  minute ago" over B's empty buckets.
  - Synced/seeded read-only rows and their cursors are **not** touched. They are
    public and remain available while signed out. Disposable REST cache overlays
    are cleared under §5.5.1, because their payloads may be account-specific.
  - **The §4.5.1 cookie jar goes with the token,** in the same step and under the same lease: a session
    or CSRF cookie is a credential of the account that just left, and a request made after the switch
    must not carry it. A sign-out clears it even for an app that never recorded an id and therefore
    clears no rows — the cookies are still that user's.
  - **The clear and the store are both under the §5.6 sync lease**, which the host waits up to five
    seconds for and throws `E_INTERNAL` rather than clearing without. Two different syncs are the
    hazard, and only one of them is obvious: a push already in flight has read the old token and would
    apply its acknowledgements after the wipe — and a sync *starting* in the gap between the clear and
    the token write would pull A's rows straight back, under A's token, because the header is built per
    request. Releasing the lease before the token is written reopens the whole hole on a resume.
  - **Clearing first and storing second**, in that order, because the failure between them has to be
    the recoverable one. After clearing rows, delete the old token, record the new id, rebind task
    restoration (§4.8), then write the new token. Interrupted writes leave the original credentials
    or no bearer, never a new bearer under the old id. Retry sign-in to recover. Storing first and
    clearing second leaves B's token over A's rows, and nothing later notices.
  - **The identity is recorded before the token on every path**, not only on a switch. Secure storage
    writes one key at a time, so the order decides what a half-finished call leaves behind. On an
    adoption the unsafe order loses the id and keeps the token, and a later sign-in as somebody else
    *still* finds no recorded id — so it is a second adoption rather than a switch, and the first
    account's rows and queued writes survive under the second account's token. Recording first means
    an interrupted call leaves the id with the token it already had, and the next different account is
    a real switch.
  - **A local write that arrives during the transition is refused**, with `E_INTERNAL` and a message
    saying nothing was written. The lease orders a switch against *sync*; `data.put` takes no lease
    and bridge messages dispatch concurrently, so without this a write from the outgoing account's
    page could commit after the clear and be pushed under the incoming account's token — the same
    cross-account write `E_PENDING` exists to prevent, by a route `E_PENDING` never sees. The refusal
    covers the whole transition, including the wait for the lease, and a write that was already
    running is allowed to finish *before* the clear rather than after it. Refused and not delayed: held
    and applied afterwards it would simply land in the new account's outbox.
  - `sync.changed` is emitted for the cleared buckets, because a page showing A's list is now showing
    rows that are gone.
  - A bucket the app has **dropped** from `writable` since those rows were written is not in the set the
    host is told to clear, so its rows survive the switch. The host logs them; there is nothing else it
    can do, because it cannot distinguish them from a read-only bucket it no longer syncs.
- **Signing out is the same switch.** `auth.setToken(null)` clears the token, the recorded account and
  the same data, under the same `E_PENDING` guard — but **only for an app that has recorded an
  account**. An app that has never passed one keeps the 0.3 behaviour below exactly, so no app gets a
  data wipe it did not ask for by upgrading its host.
  - **`null` is the sign-out and an empty string is not.** `auth.setToken('')` clears the token exactly
    as it did before, and clears nothing else. A refresh loop that yields `''` on failure, or an app's
    uninitialised state field, is not evidence that a different person is holding the phone, and the
    cost of reading it that way is the user's unsynced data.
  - **A 401 handler that calls `auth.setToken(null)` is a wipe** once the app records an account, which
    is not what "the token expired" means. §4.4's 401 rule is to *keep* the token and let the page
    refresh it; an app that signs the user out there should know it is also deleting their local data.
- **An account id the host cannot read is an error, not an absence.** Every other secure read fails
  open, because the alternative is failing a sync over a bucket that was never authenticated. This one
  cannot: "absent" is the answer that means *no account has ever been recorded*, and that answer turns
  the next sign-in into an adoption — B's token stored over A's rows, silently, on exactly the devices
  whose Keystore is in a bad state. The call throws `E_INTERNAL` and changes nothing.
- **`has('auth.account')` is the gate**, not `app.info().bridge` (§4.2): `account` and
  `discardPending` are params and have no `since` of their own, and an older host **ignores unknown
  params silently only if its decoders let it** — Valence's are strict, so it answers `E_PARAMS`. A page
  that must work on both calls `auth.setToken({token})` without the account when the gate is false, and
  then does its own cleanup, knowing the host will not.

**What logout does not do for an app with no `account`.** Clearing the token leaves the local SQLite rows
exactly where they are. The host has no "wipe user data" operation that it applies on its own, because
only the app knows which buckets are the user's and whether the device is shared. An app that must forget
a user either adopts `account` above, or deletes those rows itself with `data.put(bucket, key, null)` —
and should know that the tombstones then push to the server, which the account switch deliberately does
not do: a wipe is local, and user A's rows stay on A's server.

---

### 4.5 Native HTTP and existing backends

`http.request` is additive at `since: 4` (version 3 includes data.getMany and sync.status). Its params are
`{url: string, method: string?, headers: json?, body: string?}` and its result is
`HttpResponse {status: int, headers: json, body: string}`. The default method is GET;
GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS are supported. GET/HEAD cannot carry a body.
Bodies are UTF-8 text, including JSON explicitly encoded by the caller. Binary downloads and
multipart uploads are outside this method's scope. HTTP errors return their status and body.

**Three failures, three codes, no remote text in any of them.** The deadline is `E_TIMEOUT`. A transport
or UTF-8 failure on a device the OS reports as having **no network interface** is `E_OFFLINE`, read from
the same value `app.online` carries (§4.6) at the moment the request failed — so a page does not have to
sample a second source at a different instant to guess. Everything else, including a captive portal, a
firewall and a server that is down, stays `E_INTERNAL`: those are indistinguishable from here, and
claiming "offline" for them would be a lie an offline-first UI acts on. None of the three reflects remote
or credential text.

The host enforces the **compiled** `http.origins` origin list, emitted as
`ValenceConfig.httpOrigins`. An OTA CSP or page cannot broaden it. Entries are exact HTTP(S)
origins (scheme, hostname, effective port), without credentials, paths, query, fragments or
wildcards. The default is empty: deny all. `sync.base` does not implicitly authorize HTTP calls.
Request URLs must be absolute HTTP(S), without credentials or fragments. All redirects are
returned as 3xx and never followed, including same-origin redirects. Thus a redirect cannot
send the bearer token to another origin. Use HTTPS in production; an explicitly configured HTTP
origin sends credentials in cleartext and is intended for local testing only.
This grant is active in release builds too. Android's network security XML is
not a transport boundary for native Dart HTTP: a release-device probe reached an
explicitly allowed emulator host over cleartext despite the loopback-only XML.
Use HTTPS for remote APIs. For local tests use `http://127.0.0.1:<port>` with
`adb reverse`; do not grant a LAN or emulator-host HTTP origin in a production
config. This is separate from the debug-only dev proxy and does not grant a page
the bridge nonce. The reference example grants cleartext native HTTP only to loopback.

Headers must be an object of string values with valid HTTP names and printable ASCII values.
The page cannot supply Authorization, Proxy-*, Sec-*, Cookie, Cookie2, Host, Origin, Referer,
Connection, Content-Length, Transfer-Encoding, Upgrade, TE, Trailer, Expect, Accept-Encoding or
Keep-Alive (case insensitive). The host obtains the stored auth token per request, with
`ValenceConfig.authToken` taking precedence over secure storage, and sets Authorization itself.
A 401 on a request carrying that token emits `auth.expired` once for that request, retains the
token, and still returns the HTTP response. Set-Cookie and Set-Cookie2 are always omitted from returned
headers, and **by default no cookie jar is used at all** — so a cookie-paired CSRF token cannot be
completed and a session-cookie API is out of reach, which is the default shape of a Django `POST`
(`csrftoken` + `X-CSRFToken`). §4.5.1 is the opt-in that closes that, for **one** compiled origin, with
the page still unable to see or set a cookie. Without it, a bearer-token or header-key API, or a
`csrf_exempt` endpoint, is reachable and a session-cookie API is not — **check which one you have while
choosing the API, not after shipping against it:** no amount of app code works around it, and `doctor`
reports only whether a jar is configured, never what the API requires. Origins in this list are trusted
with the user's token: an API that echoes credentials can disclose them in its response, so never allow
third-party origins. This is a CORS bypass for the app's API, not a credential firewall against that API.

Each call has a 20-second total deadline, including token lookup and reading the response;
timeout closes its dedicated client. Request bodies are capped at 64 KiB. Response bodies default
to 64 KiB; optional compiled `http.maxBodyBytes` accepts an integer from 1 through 262144
(256 KiB), emitted as `ValenceConfig.httpMaxBodyBytes`. It counts decompressed UTF-8 bytes,
including when Content-Length describes compressed bytes. Neither a page nor an OTA can change
the grant; regenerate and ship a store build. The final JSON reply, including escaping and headers,
must still fit the unchanged 262144-byte bridge envelope or returns `E_TOO_LARGE` (§4.2).
Doctor reports the effective response limit and this separate envelope limit. No schema bump.
Request and response headers are capped at 16 KiB each, measured as UTF-8 bytes. Responses are read with a running byte cap,
not buffered without limit. Over-limit input or response returns `E_TOO_LARGE`; forbidden
origins and headers return `E_DENIED`; malformed arguments return `E_PARAMS`. The ordinary
262144-byte bridge envelope cap still applies after JSON encoding (§4.2).

**Every size refusal names the observed size and the limit,** because "paginate or give up?" is the
question a cap raises and a bare refusal cannot answer it. A declared over-size response reports its
`Content-Length`; a streamed one reports the bytes read before reading stopped and says that is a floor,
since the real size is unknown by then. Sizes of the app's own payload and of its own API's response
disclose nothing the page did not already have access to. **To ask for less, send `Range`:** it is not on
the deny-list above, a `206` comes back as an ordinary response, and that — not a host-side parameter —
is how a page reads a representation it cannot take whole. There is no streaming form, so an API that
offers only one representation larger than the compiled grant or escaped bridge envelope and no
`Range` needs server pagination or a native plugin.

The CSP-only `web.connect` list never grants native access or token trust; it may contain third-party URLs and paths. Native access requires the separate `http.origins` list compiled into the store host.

A POST can succeed on the server while the page receives `E_TOO_LARGE` (response or JSON envelope size), `E_TIMEOUT` or `E_INTERNAL`/`E_OFFLINE` (transport or UTF-8 failure). Use server-enforced idempotency keys when retrying writes. JSON escaping can expand a 64 KiB text body beyond the 256 KiB bridge cap, so the body limit alone does not guarantee a deliverable reply. HEAD, 204 and 304 skip the Content-Length pre-check because that header can describe a representation rather than an actual response body; streamed bytes remain capped.

**Existing REST APIs need an adapter for offline sync.** `http.request` is an online RPC:
it does not itself populate SQLite, retry, queue a write, or work offline.
For selected disposable responses, revision-18 `data.cache` (§5.5.1) is a local
SQLite overlay; a sync adapter is still needed for server-managed datasets and
queued user edits. The reference Node adapter
in `examples/rest-sync-adapter/` maps a REST snapshot onto §5.3/§5.5, assigns durable monotonic
USNs, retains tombstones, and acknowledges push ids idempotently. Its pull `max` is the last
row included when `more` is true, never a later server head that would skip unseen rows.
The example is one loopback-only user's database; multi-user deployments must isolate state
by authenticated identity, enforce authorization and put TLS in front of it.

#### 4.5.1 The host-managed cookie jar, for one compiled origin

`Cookie` stays on the deny-list above for a reason that does not go away: a page that can set a cookie
for the origin the host trusts with the bearer token can forge one. The gap that reason left is that a
double-submit CSRF token — `csrftoken` plus `X-CSRFToken`, the default of a Django `POST`, and the Rails
`session` equivalent — was then **structurally unreachable**, not merely awkward, and that is the shape of
two of the most widely deployed server frameworks. So the host completes the pair itself, and the page
still never sees a cookie.

**It is off unless the store build asks for it.** `http.cookieJar` in `valence.config.json` is compiled
into `ValenceConfig.cookieJar`, the way `http.origins` is:

```json
"http": {
  "origins": ["https://api.example.com"],
  "cookieJar": { "origin": "https://api.example.com", "csrf": { "cookie": "csrftoken", "header": "X-CSRFToken" } }
}
```

- **One origin, and it must already be in `http.origins`.** Not a list: a jar is a credential store, and
  one is the number this exists to serve. `codegen` and `doctor` refuse an origin that is not also
  granted native access, because a jar for an origin `http.request` cannot reach is dead configuration
  that reads as working.
- **HTTPS, with the usual loopback carve-out.** A cookie is a credential, so a cleartext jar would put
  one on the wire in the clear on every request. `codegen` refuses any `http://` origin except
  `127.0.0.1`, `[::1]` and `localhost`, which is what the reference example and `adb reverse` use for
  local testing. This is **narrower** than `http.origins`, which still permits a configured cleartext
  host (§4.5): the bearer token there is at least the app's own deliberate grant per request, while a jar
  replays whatever the server set, forever, unprompted.
- **`csrf` is optional and is the whole point when present.** Before each request the host reads the
  named cookie out of the jar and sets the named header to its value. `cookie` must be a cookie-name
  token; `header` must be a valid header name and must not be one of the host-controlled names above.
  **The page cannot supply the mirrored header either:** it joins the deny-list for this build and a page
  that sends it gets `E_DENIED`, because a page-chosen value would silently break the pair the server is
  about to compare — and because "the host owns this header" is the only rule here that is simple enough
  to be right. When the cookie is absent, **or its `Path` does not match the request**, the header is
  simply not sent: sending the token to a path the cookie itself would not reach is a half-pair the
  server must reject, on a path the page chose. The server's own 403 is then the honest answer, and it
  is what a browser would do too.
  **A header the host already sets cannot be the mirror.** `codegen` refuses one, and so does the
  runtime — `ValenceHttp.hostControlled` is checked against the configured name and a match is
  `E_INTERNAL` at the request. Both, because the CLI's list and the package's are on independent release
  trains, and a mirror aimed at `Authorization` would otherwise replace the bearer token in silence.
  **The jar's origin is validated twice for the same reason:** `codegen` refuses one that is cleartext
  and not loopback, not exactly normalised, or absent from `http.origins`, and a runtime that is handed
  one anyway seals the jar and logs rather than replaying a credential in the clear.

**What the jar does, per request to that exact origin.** It sends one `Cookie` header built from its
unexpired cookies whose path matches (RFC 6265 §5.1.4 prefix matching), and absorbs `Set-Cookie` from the
response. Nothing else changes: `Set-Cookie` is still stripped from the headers the page receives, there
is still no page-visible cookie API, and redirects are still never followed — so a cookie cannot leave
the origin by a 302 either.

**What it refuses.**

- **Any other origin, including another entry in `http.origins`.** Exact origin match, scheme, host and
  effective port. One jar, one origin, no sharing.
- **Widening by `Domain`.** A `Domain` attribute that is not exactly the jar's host, leading dot
  stripped, case-insensitive, drops the cookie. The jar is host-only, so a cookie can never reach a
  sibling subdomain the app did not configure.
- **Unbounded growth.** At most 16 cookies, at most 4096 bytes per `name=value`, at most 8 KiB total.
  A cookie that would exceed a cap is dropped and logged, and the request still succeeds: a server's
  `Set-Cookie` is not the page's input, so it is not the page's error. The same caps are applied when the
  jar is read back from storage, because only the host writes that key and an over-cap envelope therefore
  means a restored backup or a future shape, neither of which gets to be unbounded. The jar holds **one
  cookie per name**, not one per name and path as a browser does — a second `Set-Cookie` for the same
  name replaces the first whatever its `Path`.
- **A `Secure` cookie over a cleartext origin.** The loopback carve-out above means the jar's origin may
  be `http://127.0.0.1`, and `Secure` is a server asking for the opposite of that. Dropped, not
  downgraded.
- **A malformed `Set-Cookie`.** Skipped and logged, never partially applied.

**Lifetime, which is the part a credential store gets wrong.**

- `Max-Age` wins over `Expires`, as in RFC 6265. `Max-Age` of zero or less deletes the cookie now.
- **A cookie with no expiry lives in memory only by default.** A process restart normally ends that
  session. A store build may deliberately extend it with `http.cookieJar.sessionCookieDays`, an integer
  from 1 through 30; omitted means off, and null, zero, fractions and other values are refused.
  This extends the lifetime the server requested: enable it only for an API whose session policy allows
  it. It is compiled native policy, never a page argument or an OTA grant. There is no schema bump.
  The host records a session cookie's receipt time and fixed deadline, persists it beside the token at
  `valence.http.cookies`, and never extends that deadline on reload. A fresh Set-Cookie replaces it.
  A lower configured lifetime shortens the deadline from the original receipt; increasing it never
  extends an already stored deadline. Removing the opt-in drops persisted session cookies before the
  first request and removes them from storage, preserving ordinary expiring cookies. Moving or removing
  the jar still revokes it. The same origin, path, size and count limits, secure-storage restrictions,
  sign-out and account-switch clearing apply. Explicit server expiry and Max-Age deletion keep their
  existing meaning and are never extended by this option.
  A reduced session grant that cannot be written to secure storage seals the jar for that launch;
  startup still succeeds. Storage failure is not successful durable revocation.
  A cookie with an explicit expiry is persisted as before, regardless of this opt-in.
- **The jar is cleared when the user is signed out.** `auth.setToken(null)` — whether or not it counts
  as an account switch — and the §5.3 account switch both clear it, the switch inside the same sync
  lease. A token *refresh* for the same account clears nothing, exactly as it moves no row, and neither
  does `auth.setToken('')`: §4.4 is explicit that an empty string is not a sign-out, and a refresh loop
  yielding it must not destroy a session any more than it destroys a row.
  - **The clear runs before the token writes,** for the reason §5.3 gives for clearing rows first: the
    failure between the two has to be the recoverable one. A Keystore that cannot delete the jar throws
    there, so nothing is signed out and the user still holds their own cookies. The other order leaves
    the token gone and the cookies on disk, where the next sign-in — an adoption, because the recorded
    id went with the token — would carry the previous user's session under the new user's bearer.
  - **A response already in flight cannot put the jar back.** `http.request` takes no sync lease, so the
    switch has nothing to order it against: a request begun as A can deliver its `Set-Cookie` after A has
    signed out, and absorbing it would repopulate the emptied jar — in memory and, with
    `sessionCookieDays`, in the Keystore — for B's next request to send alongside B's bearer token. The
    jar therefore carries a **generation**, read when the request begins and bumped by every clear, and
    it is checked **in both directions**. On the way out: the bearer token is read first and the jar
    second, so a change landing between the two would pair one account's token with the next one's
    session — and on a cookie-authenticated API, which is what the jar is for, the server may then answer
    with the wrong user's data. A request that began before the change therefore sends no `Cookie` and no
    mirror at all; the server's own 401 or 403 is the honest answer, and it is the same answer a page gets
    before the pair has been obtained. On the way back in: a response whose generation no longer matches
    has its `Set-Cookie` dropped and logged. The page still gets its answer either way — the response is
    not failed, only its credentials are refused. There is nothing to drain
    here and draining would be the wrong fix — a cookie held and applied after the switch is the same
    cross-account credential by a slower route, which is §4.4's argument for refusing a late `data.put`.
- **It is revoked at `Valence.open` when the build no longer grants it,** before any request can be
  made — the same shape as `data.cache`'s bucket grants (§5.5.1). A store build that drops
  `http.cookieJar`, or points it at a different origin, finds no cookies of the old one.
  - That revocation runs on every launch of every app, so it **reads first and writes only when there
    is something to delete**, and it **never fails `Valence.open`**: a Keystore the OS has invalidated
    would otherwise stop the app starting at all. If a stored jar is visible and cannot be deleted, the
    jar is **sealed for that launch** — it sends no cookie and absorbs none — because carrying
    credentials a revocation could not remove is the one outcome worse than not having a jar.
    An unreadable Keystore reads as "no stored jar" like every other §4.4 read, so the jar simply runs
    in memory for that launch and nothing is persisted.
- **It survives an OTA update,** and that is deliberate: the jar origin is compiled native
  configuration, which no manifest can change, and the bearer token survives an update too. An update is
  a new UI for the same app and the same user; signing them out of their session for it would cost
  something and protect nothing.

**It grants the page no authority it did not have.** The page could already make the host send the user's
bearer token to this origin; it can now make the host send the user's cookies to the same origin. What it
still cannot do is read either, set either, or aim either anywhere else. One disclosure the caps could have
made and do not: the 16-KiB header limit is checked a second time once the host has added the bearer
token, the `Cookie` header and the mirror, and **that refusal names no size** — a page that could
binary-search it would be reading the byte length of credentials it cannot read. The page's own headers
are measured, and named, before any of that is added.

`doctor` has a `cookie jar` row reporting the configured origin and the CSRF pair, so a jar that is
quietly inactive is visible rather than silent. It is a report, not the gate: every rule above is
enforced when the config is loaded, so a jar that breaks one fails `codegen`, `doctor` and every other
command that reads the config, rather than being reported as one failing row.

### 4.6 Lifecycle, connectivity and update status

A page in a browser tab can answer "am I visible?" and "am I online?" from the platform, and it is
never asked "is a new version of me waiting?". Inside the host all three are the host's to answer, and
all three were previously answered only by inference: `app.resumed` fired on the way back in with no
corresponding event on the way out, `SyncResult.offline` described one past attempt rather than the
link, and an update that declined was visible only in the native log.

**`app.lifecycle`** carries `{"state": "foreground" | "background" | "inactive" | "detached"}`. The four
values are the host's, not the platform's, and the mapping is fixed so a page reads the same four on
either OS:

| Flutter `AppLifecycleState` | event `state` |
|---|---|
| `resumed` | `foreground` |
| `inactive` | `inactive` |
| `hidden`, `paused` | `background` |
| `detached` | `detached` |

- **Only a change is emitted.** Android delivers `hidden` and then `paused` for one backgrounding, which
  is one transition to `background`; a page that counted events would count two.
- `inactive` is the transient state behind a notification shade, a permission dialog or an incoming
  call. It is **not** backgrounded, and a page that pauses a video on it flickers. Treat it as
  foreground unless you specifically mean "not interactive".
- `detached` is emitted for completeness and will usually not arrive: the engine is tearing down, so
  there may be no WebView left to run the script. **Never persist from `detached`.** Persist on
  `background`, which is the last state with a live page.
- `app.resumed` still fires, unchanged, on the way back in. It is `app.lifecycle` with
  `state: "foreground"` plus the host's resume work (port reclaim, update check, sync) having been
  started. New code should listen to one or the other, not both.
- **Observed on Android** (emulator, API 36, 2026-10-22): leaving the app delivers `inactive` and then
  `background` **about three seconds later**; returning delivers `inactive` and then `foreground` within
  the same second. `hidden` arrives and `paused` does not arrive separately, so the dedupe is load-bearing
  rather than theoretical. The event script does run while the WebView is off screen — the page receives
  `background` with a timestamp from while it was backgrounded — but **`background` is not a pre-kill
  hook**: three seconds is long enough for the OS to have moved on, so anything that must survive process
  death belongs in the host's route save and `state.save`, not in a `background` handler.

**`app.online`** carries `{"online": bool}` and reports what the OS says about network *interfaces* —
`connectivity_plus`, the same source the "connectivity came back" sync trigger uses. **It is not
reachability.** A device on captive-portal Wi-Fi, or behind a firewall, or with a server that is down,
is `online: true` and every request still fails. The honest pair is: `app.online` to decide whether to
*try*, and `SyncResult.reason`/`sync.status().offline` to say whether the last attempt *worked*. A
freshness indicator built on `app.online` alone lies. Only a change is emitted, and the first value
arrives as soon as the host has one, so a page can also just call `app.state()`.

**`app.state()`** returns `{lifecycle, online}`, the current values of the two events. It exists because
both are state, not notifications: a page that loads after the transition — a cold start from a
notification tap, or the reload an OTA does — would otherwise have to wait for the next change to learn
anything. Prefer re-deriving from `app.state()` on mount to replaying buffered events (§4.2).

**So the two state events are *not* buffered**, unlike every other event in §4.2. If no page is loaded
the host drops them, and the page that loads next calls `app.state()`. Buffering them would be an
unbounded queue — a host whose entry page never loads, on a device moving between networks, has no bound
on how many it collects — holding transitions that are stale by the time anything reads them. The state
is recorded either way, so nothing is lost.

The one-shot events (`sync.changed`, `sync.done`, `bundle.updateReady`, `auth.expired`) still buffer and
flush on `onPageFinished`. Not because nothing could re-derive them — `sync.status()` carries most of
what `sync.done` does — but because **`sync.changed` and the `sync.done` for the same run have to stay
ordered**, and dropping either half breaks a pairing the page is told it can rely on. The buffer is
bounded for the same reason the state events are not in it: `onPageFinished` is not guaranteed, so the
host keeps the newest and logs what it drops.

**`sync.done`** carries `{"result": SyncResult}` — the same record `sync.now` returns, after every run
that completes **in the UI isolate**: UI start, resume, connectivity returning, the push a `data.put`
fires, and the page's own `sync.now`. `sync.changed` says which buckets moved and nothing else; a run
that moved nothing, or was blocked, or hit a 401 emitted no event at all, so a "last synced" line could
only ever be updated by a sync the page itself asked for. **It fires on every such completed run,
including `changed: 0`, `busy` and `unauthorized`**, and the two are ordered: `sync.changed` first (so
the page's data is refetched) then `sync.done`. A schema that declares `sync.done` must also declare the
`SyncResult` type.

**The emission therefore belongs to the runtime's `syncNow`, not to the host widget's triggers.** A
`data.put` pushes by calling `syncNow` directly and never passes through a widget trigger, so a host
that reported only its own triggers would leave the freshness line untouched by the writes the page
itself made — which is most of what moves an outbox.

**The periodic background run is the one that cannot report itself**, and no host can change that: it
runs in a background isolate with no WebView to reach (§5.6). Its work is still visible — it moves
`max_usn`, so the next foreground run's `sync.changed` reports the buckets, and `sync.status()` has the
new `lastSyncedAt` — but there is no `sync.done` for it. A page must not treat "no `sync.done` since I
loaded" as "nothing has synced"; that is what `sync.status()` is for.

**`bundle.status()`** answers "is there an update, and if not, why not?" It returns:

| Field | Meaning |
|---|---|
| `serving` | the seq of the bundle on screen; `0` before one is served |
| `pending` | a verified bundle waiting for `bundle.applyUpdate`, or null |
| `trial` | the seq on probation, or null — equal to `serving` while a trial is on screen |
| `reason` | why the last completed check ended as it did, from the closed set below |
| `offered` | the seq the pointer offered on that check, when it got that far |
| `checkedAt` | when that check finished, epoch milliseconds, or null before the first one |
| `requiredBridge` | nullable revision-17 needed host version from the last authenticated incompatible offer |
| `minHost` | nullable revision-17 active signed mandatory host policy, independent of last network result |

`reason` is a closed set, and every value maps to a sentence a page can show:

- `idle` — no check has finished yet.
- `unconfigured` — the app has no `ota.base`, so it never checks. Not a fault.
- `uptodate` — the pointer offers nothing above `current`, `pending` or `trial`.
- `rollout` — a newer release exists and this install is outside its rollout percentage (§2.3 step 2).
- `bad` — the offered seq is on this install's `bad` list, so it will never be offered again (§2.4).
- `offline` — the pointer, the manifest, the signature or a file could not be fetched. This describes the check at `checkedAt`, not current reachability. It stays the last result until another check completes: foreground connectivity reports retry automatically, as do UI start, resume and the foreground interval (§2.3). `app.online` does not clear it or promise success, and `bundle.status()` does not start a request. Show "could not check on the last attempt" rather than asserting that the device is still offline; re-read status after reconnect and listen for `bundle.updateReady` when a bundle becomes pending.
- `rejected` — the manifest or a file failed its checks (§2.3 checks 1–7). **This is the one that
  deserves an alert in your own telemetry:** it means a published release is unservable, or the bytes
  were tampered with. Older status declarations also use it for an incompatible host.
- `needsStoreUpdate` - authenticated offer requires a newer store host; opt-in status shapes include `requiredBridge` (revision 17, section 2.5). Legacy declarations without that field keep `rejected`.
- `toobig` — over `bundleSizeCap`, or the data pull hit `dataSizeCap`.
- `waitingForData` — step 7 has not finished pulling the `requires.data` pairs, so the bundle exists but
  is not usable yet. On a device that is offline or whose server has not published the pair, this is
  where an update sits indefinitely, and it is the state four hosts mistook for "no update" (§2.3).
- `busy` — step 7 could not take the sync lease within its bounded wait. The next check retries.
- `ready` — the check produced a `pending`. Call `bundle.applyUpdate` when a reload will not lose work.

The set is closed in the same way §4.2's error codes are: add a value here rather than inventing one.
A page must treat a value it does not recognise as "no update right now", never as an error, because a
newer host can return one the bundle was generated before.

All five are `since: 6`, and `bundle.status` reads state the host already keeps — it never starts a
network request, so a page may poll it. One exception to "already keeps": a schema declaring
`BundleStatus.urgent` makes the read verify the pending manifest's local bytes, which is file IO
and an Ed25519 verification on the UI isolate per call while a pending bundle exists. Prefer the
`bundle.updateReady` event to a tight poll when the app declares `urgent`.


#### Explicit checks and completion (revision 19)

`bundle.check() -> void` (since 19, no params) starts an update check through
ValenceApp's existing coalesced UI update path. It joins any in-flight host check,
waits for discovery and native store-policy transitions, and never applies a
pending bundle. It does not bypass rollout, signatures, check order, data
readiness or signed store blocks. An unattached custom host must provide the
same transition callback or the call returns E_UNSUPPORTED. In debug dev mode it
is a no-op, like the host's other discovery triggers. A completed RPC does not
promise a successful offer: read bundle.status afterwards. Unexpected failures
remain logged by the host and leave the previous completed status unchanged.

`bundle.checked` (since 19) carries exactly `{reason: string, requiredBridge: int?}`
after every completed update check, including needsStoreUpdate, offline,
uptodate and ready. The status snapshot is published and its sync lease released
before emission. Concurrent callers joined to one check produce one event.
Unexpectedly thrown checks publish neither a completion event nor a new status.
The nullable requiredBridge comes only from the authenticated incompatible offer;
unsigned or invalid offers must not supply it. This event is emitted only for a
compatible schema declaration compiled into the store host. Older, absent or
app-owned pre-19 declarations receive no automatic event. Regenerate and rebuild
the host to adopt it. Its payload is a notification to re-read bundle.status,
not a command to apply an update. It uses the unbuffered state-event path; mount
reads recover the latest completed state without replaying stale checks.

The legacy bundle.status projection is unchanged: without nullable requiredBridge
in its declared return type it still reports rejected. A page using the status
re-read recipe must declare that field; the completion event independently
reports the authenticated incompatible-offer reason and requirement.

bundle.updateReady keeps its existing meaning: a verified bundle became pending.
It never fires for an offer refused at check 5. Subscribe to bundle.checked before
the mount read; re-read bundle.status on each completion. For a user-triggered
retry, await bundle.check and then re-read status. Older hosts can continue using
bundle.updateReady and mount/resume reads, but those do not reliably notify a
refused offer that finishes after the read.

### 4.7 Adaptive layout and accessibility

`ValenceApp` uses edge-to-edge layout. It publishes `--valence-inset-top`,
`--valence-inset-right`, `--valence-inset-bottom` and `--valence-inset-left` on the
document root in logical CSS pixels, from the owning Flutter view's `viewPadding`
divided by its device pixel ratio. These describe system bars and cutouts, not the
keyboard. The WebView resizes for the keyboard. Values refresh after document load,
rotation, multi-window resize and resume; do not add a native SafeArea around it.
Pages must use a `width=device-width, initial-scale=1` viewport and apply the
variables to their content and fixed controls, with `0px` fallbacks for browsers.
The page may paint backgrounds underneath system bars. The host supplies values,
not automatic content padding. Layout publication must neither navigate nor reload.

`AppInfo` may add `fontScale: "num?"` without changing `app.info`'s original
signature or fields. Old generated schemas remain supported. New hosts return
the system text scale (Flutter's text scaler evaluated at 16 logical pixels,
divided by 16); old hosts omit it, so pages use `info.fontScale ?? 1`.
Android applies the rounded percentage through WebView `setTextZoom`, including
on resume and accessibility/settings changes. Do not multiply CSS text by this
scale again on Android. The experimental iOS path scales the document's original
computed root font size, disables WebKit's additional text autosizing and requires
relative (`rem`/`em`) typography. It does not scale hard-coded pixel fonts. Pinch
zoom remains available. Android's single text-zoom percentage approximates
nonlinear system scaling; it is not a per-size nonlinear mapping.

At schema **7**, `app.appearance` has payload `{darkMode: bool, highContrast: bool,
reducedMotion: bool}`. The host emits an initial snapshot after each page load and
emits again when these values change, including on resume. Subscribe during page
bootstrap, before `ready()`. Values come from the owning view's system brightness
and accessibility features, not the app's chosen Flutter theme. The page can also
read root attributes `data-valence-dark-mode`, `data-valence-high-contrast` and
`data-valence-reduced-motion` (literal `true`/`false`) for CSS styling. Publication
uses JSON-encoded host values, preserves the navigation lock, nonce and CSP, and
does not expose a page-callable system-settings setter. These signals describe OS
preferences; they do not certify the page as accessible. Semantic HTML, TalkBack
testing, contrast, focus order and usable tap targets remain the app's job.

### 4.8 Task state restoration

Snapshots are bound to the native recorded account (§4.4) as well as the signed bundle seq.
Before loading a restored route, compare its account fingerprint with secure storage; a mismatch
clears both route and blob. A failed account read discards the snapshot and loads the verified root page; it is never treated as proof of an anonymous account. A successful switch
or account-aware sign-out clears and rebinds the live snapshot before releasing the sync lease.
Same-account refresh and first-account adoption retain the current draft; adoption stamps the new
fingerprint. An older OS snapshot without that fingerprint cannot restore into a named account.
The envelope stores only a SHA-256 fingerprint of the opaque id, never the id or bearer token.
This does not clear the page's live DOM: the app must redraw account-owned UI after the switch.

An account switch writes secure state in this order, inside the same sync lease: delete the old
token, store the new account id (or delete it for sign-out), clear/rebind restoration, then store
the new token. A failed write or process death can leave a recorded account without a token;
retrying the sign-in repairs that state. It must never leave the new token under the old identity.
Account-changing calls are serialized in the host, and a refusal does not block later attempts. An app refresh loop must cancel an outstanding refresh when the user changes, or pass the correct explicit account id; a refresh without an id cannot tell the host whose token it is. Interrupted secure writes can leave the new account recorded without a token; retry sign-in to repair it.


`state.save({json: json?}) -> void` and `state.restore() -> json?` are additive at
`since: 8`. Saving null clears the blob. The compact JSON UTF-8 encoding is at most
65,536 bytes; excess is E_PARAMS without replacing the previous value. This is
ephemeral UI state, never credentials or durable user data.

ValenceApp enables Flutter OS state restoration itself. It records the same-origin
route (path, query and hash) as navigation changes and captures it again on background.
Only absolute relative paths up to 4,096 UTF-8 bytes are accepted: no authority,
scheme, backslash, control characters, dot segments or reserved /_host/ paths,
including encoded forms. No persisted origin or port is ever used to navigate.
After OS process reclamation, the restored route is resolved against the newly
bound loopback origin. The blob and route are tied to the served signed bundle seq;
an update or rollback drops both before serving the new bundle. Normal signature,
nonce, navigation and trial-ready checks still run; restoration never commits a trial.

The OS may hand a *replacement* envelope to a scope that is already running. That
path does not re-run the startup account and bundle checks, so the host compares the
replacement's account fingerprint and seq with the ones startup already checked and
drops the whole envelope on any mismatch, keeping the live state; the refused
envelope is then overwritten in the OS bucket. Without that comparison, restoring
account A's saved envelope after a switch to B would serve A's route and draft
through state.restore, and an older bundle's blob would bypass the seq check.

**A launch that carries its own destination pre-empts the restored route.** The saved route is a guess
about where the user wants to be — the screen they were last on — and a tap on a reminder, a deep link
or a push notification is not a guess. Both arrive together: the OS restores the task *and* delivers the
intent, so without a rule the host loads the stale screen first and the page then corrects it, which is
a visible flash at best and, for a page whose router reads the initial URL, the wrong screen for good.
So before the first page load the host checks the three launch mailboxes — `link.initial`,
`notify.initial` and `push.initial`, all filled inside `Valence.open`, all **read and not consumed** —
and if any holds a destination it loads `/` and logs
`restoration: a <link|notification|push> launch destination pre-empts the restored route <route>`.
**The blob is kept:** a half-written draft is the user's own work and nothing about tapping a reminder
says to discard it, so only the route goes, and `state.restore()` still returns what was saved. The
check runs *after* the account and seq rules above, which still drop both halves on their own terms.
This is not the host choosing a destination — which destination to apply across sources stays the
page's decision under §6.3 — it is the host declining to supply a third one the page cannot see.

**A launch the task already delivered is not delivered again.** Android hands an Activity it recreates
for a retained task the intent that first started that task, so after Home, a background process death
and a launcher reopen, the launch read can return the deep link or reminder tap the previous process
already gave its page. So when the page drains a launch link through `link.initial()`, a launch tap
through `notify.initial()` or a launch push tap through `push.initial()`, the host records a SHA-256 of it in the restoration envelope (field
`delivered`: at most 8 lowercase-hex fingerprints, never the URL or payload, because a link can carry an
auth code; a malformed or `null` list refuses the whole envelope). One stream echo of the launch link
that arrives after startup but before the page subscribes is the same launch intent, not a stream link. Before the pre-emption check above,
`prepareRestoration` drops a launch link or launch tap whose fingerprint is in that list and logs
`restoration: this task already delivered its launch <link|notification|push tap>; not replaying it`; the saved
route then restores normally. Anything else is delivered: a different URL or tap (including one the
plugin reports as initial because it arrived as a new intent), a link that arrived on the stream, and
any launch in a task whose envelope has no record — an older host, or a process that died before its
page drained the mailbox. The fingerprints survive a seq change and an account change, because neither
makes an old intent new. The one trade: re-tapping the *identical* URL or notification while the task
is being restored is treated as the old one. For push, only the message the transport's `initial()` returned counts as a launch: a tap that resumed
the process before the page subscribed shares the `push.initial` slot but is new by definition, so it is
never fingerprinted or dropped. The push fingerprint covers the whole wire record (id, data, title, body,
image), so a provider that reuses an id for different content still delivers.

**This is the one case where the blob outlives its route, and a route-scoped blob must say so itself.**
Everywhere else in this section the two travel together or are dropped together, so a page could read
`state.restore()` knowing it belonged to the route it was loaded at. After a pre-emption it does not:
a draft saved at `/day/X` is still returned on a page the tap sent to `/day/Y`, and a page that
pre-fills an editor from it writes one day's text into another. **A blob that only makes sense at one
route must record that route inside itself and compare it with `location` before applying it** — the
host cannot do that, because the blob is opaque app data it never parses.

**"A launch destination" means a launch mailbox that still holds something, which for the notification
and push mailboxes is as close as the host can get.** A link carries a path the host can read; a
notification or push payload is opaque app data, so a tap on a notification that names no destination
at all — "backup complete" — pre-empts the route exactly like one that does, and the page lands on `/`
with nothing to route to. That is the deliberate trade: the host cannot inspect the payload without
parsing app data, and the alternative, treating every notification tap as destination-free, restores
the stale screen in the case this rule exists for. An app whose notifications do not name destinations
should expect `/` on such a cold start. Note also that a mailbox is held until **a page** drains it, so
the trigger is an undrained launch tap rather than a tap that has just happened: a page that never
calls `notify.initial()` leaves it pending for the life of the process, and any later
`prepareRestoration` — the store-update withdrawal path, or a remounted host — pre-empts again.

The state lives only in the OS task restoration snapshot, not prefs or state.json.
A fresh task (including Android force-stop or removal from Recents) starts at /
with null. Backgrounding alone retains the current page. state.restore returns the
latest saved/restored blob repeatedly, including in the current process. OS snapshots
are best effort; applications save small UI changes promptly, not only at shutdown.
Android process reclamation is tested with Home then `adb shell am kill <appId>` and
reopening the retained task. iOS uses Flutter restoration too but is experimental
and untested; its app must opt into native state restoration as Flutter documents.

### 4.9 Permissions (schema 10)

The starter schema introduces the methods and event at 10. When adding them to
an existing app, choose `since >= max(10, shipped store schema version + 1)` for
each new name and an app schema `version` at least that high (§4.1). A shipped
schema-10 app therefore introduces new permission names at 11 or higher. Preserve
already-shipped declarations unchanged and use `has()` for older hosts. This is
adoption guidance, not a new runtime delegation floor: permissions built-ins still
delegate at any valid `since` (§4.3).

`permissions.check({kind}) -> string`, `permissions.request({kind}) -> string`, and
`permissions.openSettings() -> bool` are built-ins at `since: 10`. Kinds are `camera`,
`location` (foreground only), `notifications`, `contacts`, `bluetooth`
(scan and connect, not advertise), `microphone`, and `photos` (the OS library permission group).
Unknown kinds return `E_PARAMS`; known kinds outside the store-compiled
`permissions.kinds` allowlist return `E_DENIED` before any platform call. The default
allowlist is empty. Changing it requires codegen, native declarations and a store
release; a signed OTA cannot grant itself another permission. No background request
or startup prompt is allowed. Requests and opening settings require an attached,
foreground host; otherwise `E_DENIED`. Calls are serialized to prevent overlapping
OS dialogs, and a queued request rechecks foreground state before dispatching one to the platform.

Statuses are `granted`, `denied`, `permanentlyDenied`, `restricted`, `limited`.
Preserve the OS answer: Android checks can report `denied` after a permanent denial;
only a request can disambiguate it. iOS provisional notifications map to `limited`.
Location checks the declared OS permission group. Recommend coarse-only on Android
12+ so approximate foreground access counts as granted; fine location for legacy
Bluetooth is declared only through API 30. If another feature declares fine location
on Android 12+, an approximate-only grant can report denied because the plugin
requires the whole declared group. This is not a precision or service-enabled API. Android photos use storage through API 32 and images from 33;
selected-image access from 34 is limited. iOS library permission includes images and videos; legacy Android storage is also broader than images. Contacts requests the platform group, including write/account permissions if the Android host declared them. Declarations should be minimal; the bridge does not narrow an OS grant. Android Bluetooth before 31 requires
foreground location for scanning; from 31 both scan and connect must be granted.
For combined permissions, return the most restrictive status (restricted,
permanentlyDenied, denied, limited, granted). Unsupported platforms return
`E_UNSUPPORTED`. Native errors remain errors, never fabricated grants.

`permissions.changed({permissions: PermissionState[]})` (since 10), where
`PermissionState = {kind: string, status: string}`, reports only changed configured
kinds on resume. Startup establishes a baseline without prompting or emitting a
change. Successful checks and requests update it. Each kind is checked independently;
one native failure is logged and does not hide changes to the others. Resume checks
share the request queue. The native adapter rechecks foreground after SDK preparation, immediately before dispatching a request. Events use the existing JSON escaping and page buffering;
apps check on startup because these are changes, not a durable event log.

Use `permission_handler` with native Android declarations and iOS usage strings and
compile macros for the configured kinds only. Never enable every permission for a
production app. iOS is experimental and untested. The setup table and runnable
example are in `docs/permissions.md`.

---

### 4.10 Native plugins

A plugin is store-compiled native code, never downloaded code. A Dart package supplies a
`ValencePlugin` implementation, `valence.plugin.json`, and native setup notes; a matching npm
package supplies its web types. The app explicitly installs both packages and registers the
Dart instance in `ValenceBuiltins(valence, plugins: [...])`. Registration alone exposes nothing:
only methods in the merged schema have generated dispatch cases, after the existing nonce and
strict parameter checks. Plugin results are decoded against their declared return type before
replying. Message limits, navigation locks, signatures and reserved secrets remain mandatory.
Plugins are trusted native code, with the same privileges as the host, not a sandbox.
Invalid native return values are `E_INTERNAL`, not `E_PARAMS`: parameter decoding
still fails before invocation, and a plugin's own `BridgeError` is preserved.
Only the generated `bridge.g.ts` is checked against the merged schema. A plugin's
separately published npm types are hand-maintained; codegen does not verify them.
The CLI exports `PLUGIN_RESERVED`; generated-Dart tests compare it with
`ValencePluginRegistry.reservedNamespaces` to catch drift between the packages.
Refresh vendored tooling and regenerate when upgrading the runtime.

The writable-bucket and dot-key checks live in `Valence.dataPut`, at the page
boundary. Native code using `Valence.store.put` bypasses those checks and owns
the resulting sync correctness. Ordinary `store.prefGet`/`prefSet` and
`secure.get`/`set`/`delete` still reject the `valence.` prefix for native callers,
and `openExternal` still enforces its scheme allowlist. Explicit host-pref/token
APIs and the public database handle are privileged escape hatches, not a sandbox:
a trusted plugin can bypass storage rules and must never expose them to the page.

`valence.config.json.plugins` is an optional array of entries, each either a
project-root-relative fragment path or `{path, since}`, where `since` maps every method and
event name in that fragment to an app bridge version. The two forms are exclusive per entry:
the object form requires `since`, and then the fragment must declare none and must be covered
completely; the bare string is the only form in which a fragment declares its own. A `since` key the fragment does not declare is an
error, so a renamed or dropped method cannot keep a stale stamp. This is what lets a
**published** fragment be installed unedited: `since` is an app bridge version, and no package
can know the recorded baseline of every app that installs it (§4.3). The merged schema, and
therefore the recorded store baseline, holds the resolved number, so changing a stamp after a
store build is a change like any other and the additive-only guard refuses it.
Each fragment is `{namespace, dartPackage, npmPackage, setup, types, methods, events}`. Metadata
strings name the packages and the setup document; they are not imports or commands to execute.
The namespace is one lower-camel identifier. All method/event names start with `namespace.`;
all type names start with its PascalCase spelling. Type references are local to that fragment.
Two fragments cannot share a namespace, and no fragment can collide with an app method, event
or type, even with an identical definition. Core namespaces (`share`, `app`, `data`, `prefs`, `sync`,
`open`, `bundle`, `secure`, `auth`, `permissions`, `notify`, `badge`, `push`, `link`, `state`,
`http`) are reserved. Fragments cannot declare a schema version: the app owns the combined
version and each method/event's explicit `since`, in the fragment or in its `plugins` entry.
After a store baseline exists, additions require a higher version; changes/removals are
rejected by the same additive-only guard.
Codegen, bundle and doctor read the effective merged schema when checking the recorded store
baseline, so changing/removing a fragment cannot bypass compatibility checks.

`ValencePlugin` declares a namespace, its exact method set, and
`invoke(Valence, method, Map<String, Object?> params) -> Future<Object?>`. The registry snapshots
these declarations, rejects reserved/duplicate namespaces and invalid methods at construction,
and fails missing handlers with `E_UNSUPPORTED` when used directly. Generated `bridge.g.dart`
emits `hostPluginNamespaces` (including event-only fragments) and `hostPluginMethods`.
`ValenceBuiltins` constructs `ValencePluginRegistry.checked` with both sets: missing namespaces
or exact method registrations throw `StateError` with a registration fix before the handlers
can serve a page, in debug, profile and release builds. This is not an assertion removed by
compilation. Extra registered methods remain unreachable through generated dispatch. Existing
generated handlers and direct registry callers retain their old API until regeneration.
Doctor's `native plugin registration` row names requirements as a warning, not proof that
native instances were constructed; an app test must construct its real handlers before a store
release. The check verifies declarations, not platform setup or successful plugin behavior.
Plugins return JSON values and can use generated
`BridgeEvents` scripts through the app's view wiring. They own native initialization, permissions
and cleanup; the registry does not run background tasks or register callbacks. Native setup and
any new capabilities require a store release. Use `has()` for older installed hosts.

The built-in `open.external` delegates through this same registry to `ValenceOpenPlugin`,
which calls the existing scheme-restricted runtime method. Applications cannot replace it.
Its wire shape and `since` do not change. Android is tested; iOS is experimental and untested.

Distribution is ordinary publishing: the Dart half goes to pub.dev, the web types to npm, and
an app installs both the way it installs any other dependency. There is no registry, resolver
or marketplace, and nothing is ever fetched on a plugin's behalf: `plugins[].path` always names
a file already on disk, whether that is a vendored directory or one inside `node_modules`.
The published listing on the website is a hand-maintained docs page. Appearing on it says a
package exists and declares a fragment; it is not a review, an endorsement or a compatibility
guarantee, and a plugin is trusted native code with host privileges (above), so an app audits
one the way it audits any native dependency. A package may also extend the host **without**
being a plugin: `valence_push` (§6.4) supplies a `ValencePushTransport` for `push.*`, a
namespace the core already owns, so it has no fragment, no namespace of its own and no
`plugins` entry — it is a pub dependency and a constructor argument. Which of the two shapes a
package uses is the first thing its listing has to say, because it decides how it is installed.

### 4.11 Sharing an image (schema 14)

`share.image` is `since: 14`, with optional string params `bytes`, `path`, `fileName`,
`caption`, returning a string. Exactly one of `bytes` (canonical standard padded base64,
no data URL) or `path` (relative POSIX key in the **active verified manifest**) is required.
Inline bytes are capped at 128 KiB decoded; encoded length is checked before decoding.
The entire JSON envelope still obeys §4.2's 256 KiB cap. A bundle image is capped at 5 MiB,
including the actual bounded CAS read, and its size and SHA-256 are checked again before use.
The page's path is never joined to a directory: the host looks up the manifest entry and
uses only its lowercase 64-character hash. Missing, unsafe, reserved and off-bundle paths
are `E_DENIED`; missing or corrupt CAS data is `E_INTERNAL` without exposing paths.

PNG signature or JPEG SOI magic is required; SVG and other formats are refused with
`E_PARAMS`. This identifies the format, not image validity: the native recipient decodes it.
`fileName`, if present, must match `^[A-Za-z0-9][A-Za-z0-9_-]{0,79}\.(png|jpg|jpeg)$`
and its extension must match the detected format. Otherwise the host supplies `image.png`
or `image.jpg`. Caption is at most 4096 UTF-8 bytes; no caller-controlled MIME or native path.
Bad argument combinations, base64 and names return `E_PARAMS`; size violations return
`E_TOO_LARGE`. Concurrent sharing is refused with `E_DENIED`, and the guard resets on errors.

The package uses `share_plus` to open the Android share sheet (`ACTION_SEND`, temporary
content URI permission), sharing a **copy** rather than the CAS file. The host wipes its
fixed `valence-share` scratch child before each valid use, without touching the cache root
or following a scratch-directory symlink. The plugin may retain its own temporary
copy in the app cache until the OS or plugin evicts it; it must not contain credentials. Empty captions
are omitted. The receiving app may ignore the caption. The string result is `selected`
(target chosen, **not proof of delivery**), `dismissed`, or `unavailable` (no reliable outcome).
Do not retry `unavailable` automatically. Native failures return a generic `E_INTERNAL`.
The iOS activity-controller path uses a host-owned popover anchor and remains experimental
and untested. No storage permission is needed and no native code arrives in an OTA.

Earlier apps used `share.image` as a custom method. A declaration with `since < 14` keeps
its custom signature and handler, even after a schema version bump. Never rewrite a shipped
method to adopt the new signature: keep it or use a separate app-specific method name.
Only `since >= 14` selects and enforces the new package built-in.

The regression matrix for this capability is: runtime tests for both byte caps,
canonical base64, format/name/caption checks, exactly one source, busy/reset,
active-manifest-only lookup, traversal/reserved/URL denial, bounded CAS reads,
missing files and changed size/hash; generated-dispatch tests for strict params,
nonce denial and actual native-plugin marshalling; codegen tests for frozen schema-14
shape and preserved custom pre-14 handlers; Android example checks for inline and
bundle sharing with a caption, without claiming delivery. iOS is experimental and untested.

## 5. Data layer

### 5.1 SQLite schema (host, sqflite)

```sql
CREATE TABLE kv (bucket TEXT NOT NULL, schema INTEGER NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, usn INTEGER NOT NULL,
                 deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (bucket, schema, key)) WITHOUT ROWID;
CREATE INDEX kv_bucket_usn ON kv (bucket, schema, usn);
CREATE TABLE bucket (name TEXT NOT NULL, schema INTEGER NOT NULL, max_usn INTEGER NOT NULL, synced_at INTEGER,
                     PRIMARY KEY (name, schema));
CREATE TABLE outbox (ordinal INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, bucket TEXT NOT NULL, key TEXT NOT NULL, value TEXT,
                     deleted INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL);
CREATE TABLE prefs (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE cache (bucket TEXT NOT NULL, schema INTEGER NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL,
                    PRIMARY KEY (bucket, schema, key)) WITHOUT ROWID;
PRAGMA user_version = 3;
```

- **The database lives at `<applicationSupportDirectory>/<databaseName>`,** outside `valence/`, because it holds user data and should be backed up while the CAS should not. `host.database` in `valence.config.json` names the **file**; the directory is fixed and not configurable.
  - 0.3 named no directory here — it said only "outside `valence/`" — so a conforming 0.3 host could have used `getApplicationDocumentsDirectory()` instead, which on Android is a different place (`app_flutter`, against appSupport's `files`). A 0.4 host would then open an empty database beside a full one and present a **fresh install to a user whose rows are still on disk**: silent, total, and with no error. `host.database` cannot fix it, because the problem is the directory.
  - **So the host adopts a 0.3 database on open.** When `<appSupport>/<databaseName>` does not exist and `<documents>/<databaseName>` does, move it there before opening. The host does this rather than the app because it is the only component that knows nothing else holds the file open yet.
  - **Move the `-wal` and `-shm` sidecars with it, and move the `.db` last.** The `.db` alone discards every commit still in the write-ahead log, which for a syncing app is the last sync. Until the `.db` lands the destination is still "no database", so a crash midway leaves the 0.3 copy readable and the next launch retries the whole move.
  - **Never overwrite an existing destination.** Two databases means the app has already run on 0.4, and replacing the live one with a stale copy is the same data loss in the other direction.
  - **Log the move.** It is the one line that tells an operator why a device's row counts changed on an upgrade.
  - Both isolates can reach this on the launch that migrates (§5.6). Whoever renames first wins; the loser's **source** is what has gone, which is what to test — the winner moves the `.db` last, so the destination may legitimately not be there yet.
  - **A move that cannot finish fails the launch. It must never fall through to opening.** This is the sharp edge: opening would *create* an empty database at the destination, and the next launch would find it there, skip the adoption, and never see the user's rows again — silently, for ever. That is the exact data loss the adoption exists to prevent, reached by the code meant to prevent it. Failing is recoverable: the 0.3 copy is intact, a sidecar already moved is waiting at the destination, and the next launch resumes the move from wherever it stopped. "A crash midway is safe" is true of a process kill and **not** of a caught exception, because only the kill skips the open.
- `value` is JSON text. HTTP gzip handles compression on the wire.
- Migrations use `user_version` and are append-only. Version 2 rebuilds outbox with a durable insertion ordinal, copying existing entries in legacy rowid order, preserving ids and payloads. New operations sort by ordinal, independent of timestamps, random ids, clock changes and VACUUM. Existing bucket cursors and user rows remain intact.
- Open the database with WAL mode and a 5-second busy timeout, **through `rawQuery`, not `execute`**, in sqflite's `onConfigure`:

  ```dart
  onConfigure: (db) async {
    await db.rawQuery('PRAGMA journal_mode = WAL');
    await db.rawQuery('PRAGMA busy_timeout = 5000');
  },
  ```

  Both pragmas return a row, and Android's `SQLiteDatabase` refuses a row-returning statement through `execSQL`, so `execute` throws `Queries can be performed using SQLiteDatabase query or rawQuery methods only` and the app dies on its first launch, before any UI. `sqflite_common_ffi` — the factory every `flutter test` uses — accepts `execute` for pragmas, so **no unit test catches this**. Only a run on a device or emulator does.
- **Never close the database.** sqflite keys open databases **by path inside the platform plugin**, not per isolate, so a `close()` in a `workmanager` isolate or in a widget's `dispose()` invalidates the handle the UI isolate is holding and the next bridge call fails with `database_closed`.
  - A Dart object can't cross an isolate boundary, so "share the store instance" is not the rule. The rule is: **each isolate calls `openDatabase` on the same path** and gets the same plugin-side connection back, and **no isolate ever calls `close()`.** Keep one store object per isolate, lazily opened.
  - A background isolate must call `DartPluginRegistrant.ensureInitialized()` before its first store call, or the plugin isn't registered in that isolate at all. That is the other first-run-on-device failure in this code path.
- **Check that WAL took.** `rawQuery('PRAGMA journal_mode = WAL')` returns the mode that is now in effect; a filesystem that can't do WAL answers `delete` and you lose the concurrency the rest of §5 assumes. Log or assert the returned value rather than discarding it.

### 5.1.1 Startup and database wait diagnostics

`Valence.open` reports each phase's entry and completion through its existing logger:
binding, links, directories, store, state, services, notifications (when enabled), seed,
and push (when configured). Lines carry elapsed milliseconds from entry to `open`;
completion also carries phase milliseconds. Failure names the active phase without
printing the exception or its arguments, then rethrows the original error. A final
`startup: complete` means only that `open` returned, not that a WebView painted or
`ready()` committed a trial. A phase entry without completion identifies the last
observed phase; it does not establish the cause of a stall.

**Name what each phase does, because a duration with nothing to compare it against is
not yet a judgement**. `binding` is in-process. `state` reads `state.json`.
`store` opens SQLite and may run a migration. **The remaining five each cross a platform
channel**, which is where a cold start's time actually goes: `links` and `push`
initialize their transports, `directories` resolves the application support directory,
`services` constructs the platform secure store alongside the sync and update services,
and `notifications` initializes the local notification plugin when one is configured.

**`seed` does not cost nothing after the first launch.** For any app declaring a `data`
bucket, the phase loads the whole seed asset *before* it can test the completion stamp,
because the stamp is the host build and the asset's byte length together — so its floor
is proportional to the seed's size on every launch, plus one pref read. What is
first-launch-and-after-a-host-upgrade is the **import**, not the phase. The import also
re-runs when `seed.db` is missing or when the asset's length changed at the same host
build, which is the OTA-era rebuild §5.2 exists to catch.

**`links` is skipped entirely when the app declares no link origins,** and it is first
precisely so it can take the OS intent before anything else. For those apps the one-off
registration cost below lands on whichever phase crosses a channel first, which is
`directories`.

**The plugin phases carry a one-off registration cost on the first launch after an
install that is not proportional to what the app declared.** On one device, one app
with a single custom-scheme origin and no App Links measured `links` at 2292 ms of a
3268 ms first `open`, against `directories` 25 ms, `store` 105 ms, `state` 0 ms and
`services` 610 ms — and `links` at 732 ms on a warm restart, still the largest phase by
roughly an order of magnitude. That is one device and one app, so it is a shape and not
a budget: it says which phases are expected to dominate, which is what stops a reader
attributing a platform-channel cost to their own code.

App-owned initialization after `open` is outside these phases. Instrument existing
awaits separately with fixed labels, a monotonic `Stopwatch`, and begin/complete/
failed markers; rethrow the original error and keep diagnostic logger failures
from changing startup. Never log arguments, exception bodies, paths or account
data. Register a Flutter first-frame marker before `runApp` when locating that
boundary. A Flutter frame can contain only a loading screen: it does not establish
meaningful web paint or replace the web app's existing `ready()` call. Timing must
not move awaits, add retries or change trial deadlines.

Runtime-owned database operations (including open/configuration, seed import, prefs,
sync observations and lease acquisition) report `store: waiting operation=<label>`
after ten seconds pending and every ten seconds thereafter. Each line carries an
operation id, isolate id and elapsed milliseconds; a waited operation reports whether
it completed or failed. Confirmed lock errors are labelled separately. Labels are
fixed source names, never SQL, file paths, bucket/key names, values, tokens or account
ids. Callers opening `ValenceStore` directly can pass its optional `log` callback;
the first opener owns the cached store's logger in that isolate. Direct app/plugin
queries through the public `store.db` are outside this instrumentation.

These diagnostics do not cancel work, add retries, change lock/lease deadlines or
alter transactions. A pending query may be waiting on sqflite scheduling, a lock or
execution; a wait line does not identify the holder or prove a deadlock. Capture
app-scoped logs and Android exit-info before restarting; preserve the database and
account. Event-loop stalls can delay or prevent timer output. Android device
acceptance remains separate; iOS is experimental and untested.

**One death leaves no line at all, and that is itself the signature.** When the OS kills the WebView's
content process on Android, the WebView kills the host process with no Dart frame in between, so the
last host line is whatever was happening before — no `startup: phase=… status=failed`, no exception, no
ANR. Read it out of `dumpsys activity exit-info` instead: a renderer `reason=3 (LOW_MEMORY)` followed
within the same second by the host at `reason=2 (SIGNALED) status=9`, `importance=400`. See §3,
"Renderer loss", for what the host can and cannot do about it.

### 5.2 Seed

`assets/valence/seed.db` has the same schema and is built by `valence seed`:

- The build is atomic, so a failure keeps the previous seed.
- Every pair must match the current `data` schema or an explicit additional `seedSchemas` declaration (§7.1). Multiple schemas can coexist via `<bucket>.v<N>.json`.
- Every row is `{k: string, v, u: integer ≥ 1, d}`.

On first launch, and after a host upgrade, the host attaches the seed and, for each `(bucket, schema)` pair, copies the seed rows whose `usn` is above the local `max_usn` for that pair. It then updates the `bucket` row. Count the copied rows with `SELECT changes()`: sqflite's `rawInsert` returns a last-insert-rowid, which is meaningless on a `WITHOUT ROWID` table, so a log line built from it reports 1 for a seed of thousands and reads as a failure.

The app must be fully usable offline from the seed plus the built-in bundle. That is required by Apple guideline 4.2.3(ii).

After every declared pair imports successfully, the host records a reserved completion marker
containing the host build and asset length. A matching marker plus the extracted seed file skips
the import on subsequent launches. A marker write refused with `SQLITE_BUSY` or `SQLITE_LOCKED`
is attempted at most five times, one second apart, using the database-open backoff (§5.6).
Other errors are not retried. Retrying the marker never reimports rows. If recording still fails,
startup continues with the imported rows and the old marker; the next launch retries the import
against each pair's then-current cursor. Logs distinguish an incomplete row import (which may
have committed earlier pairs) from a completed import whose marker could not be recorded, and
report when a marker retry succeeds.

**A seeded pair does not satisfy §2.3 step 7.** That gate is about the server having rows at that schema, so it needs a pull: `synced_at` stays null after a seed import. It costs an offline-first app nothing in practice, because its first bundle is the built-in one and it ships with the matching seed.

### 5.3 Pull (incremental, by update sequence number)

```
GET {SYNC_BASE}/{bucket}?since={max_usn}&schema={n}&limit=500     Authorization: Bearer <token> (user buckets only, §4.4)
200 {"bucket":"calendar","schema":2,"rows":[{"k":"2026-01","v":{…},"u":1235,"d":0}],"max":1240,"more":true}
```

- Rows come in strictly ascending `usn` order, above the requested cursor. `max` may name the server head and never advances the cursor past returned rows. Empty final pages leave the cursor unchanged.
- **A row whose `u` is negative is refused by the row shape**, which makes the page undecodable and the run incomplete. A server USN counts from 1, so this is malformed either way — but the reason it is a *shape* rule rather than a consequence of the ascending-order rule is §5.5.1: the read union reports `usn: -2` for a cache overlay and `-1` for a pending write, and those two numbers are the only way a page can tell a local-only row from one the server vouched for. A pulled row at `-2` would be a `kv` row indistinguishable from the page's own cache, so a retention rule written against §5.5.1 would delete rows it does not own, and native code reading provenance from `kv` could not separate them either. The ascending-order check happens to refuse it on the incremental path (`-2` is not above a cursor of 0); the **static** variant takes `max_usn` from the index rather than from the rows and has no such check, which is why the bound lives in the decoder.
- Apply each page in **one transaction**, set `max_usn` for that `(bucket, schema)` to the last row's `u`, and loop while `more` is true.
- A row with `d: 1` is a tombstone, so set `deleted = 1`. `max_usn` only moves forward.
- **Rows whose `(bucket, key)` has pending outbox entries are skipped**: the local write wins until the server acknowledges it.
- Page progress and completion are separate: only a valid final page (`more:false`), or completion of every selected static chunk, sets `synced_at`. Network/HTTP/decoder errors, non-progressing pages and budget stops leave fresh pairs incomplete. Persist page progress for resumable retries. A previously completed pair retains that history during an incremental refresh.
- Push acknowledgements update individual rows and clear only acknowledged ops; they never advance a pull cursor or mark a pair synced.
- Remote "fixes" (corrections to bundled data) are just rows with a higher `usn`. There's no separate patch mechanism.

**Static variant** (CDN-only, no backend), for public read-only buckets: publish `{SYNC_BASE}/{bucket}/v{schema}/index.json`, listing `[{"from": usn, "to": usn, "file": "c-0007.json.gz"}]`. Each chunk has the same `rows` shape. The client fetches the chunks whose `to` is above `max_usn`.

The updater waits up to five seconds for a competing sync lease (retrying acquisition every 25 ms), then logs a deferral without spending a trial strike. Required-pair completion is checked under the lease, which is held through durable manifest/signature/pending publication. GC includes in-flight publication manifests, restarts a kept-set snapshot if publication changes while verification awaits, and validates its snapshot after taking the data lease. GC never deletes files, manifests or data needed by a newly pending bundle.

### 5.4 Schema co-versioning (data and UI)

**Read-only buckets are stored per `(bucket, schema)`.** A schema change never swaps or rewrites rows in place.

- **The updater pulls the missing pairs itself**, as a numbered sub-step of §2.3 step 7. That step is the normative text; this section is the reasoning behind it. A device may hold several schemas of one bucket at once, and a requirement for either one is satisfied by holding it.
- **The bridge resolves `data.get(bucket, …)`** against the schema that the active bundle's manifest requires. The old UI keeps reading its own schema, so a failed trial reverts with its data intact.
- **Old pairs are deleted** by garbage collection only once no kept manifest requires them (§2.4).
- **The server** must serve every schema version that a live bundle still requires.

**Writable buckets never change schema.**

- They are not listed in `data`; `valence` enforces this.
- They always use `schema = 1`, both in the `kv` and `bucket` keys and in pull requests.
- Their JSON may only gain optional fields, and the server migrates on read.

### 5.5 Push (local-first user data)

```
POST {SYNC_BASE}/{bucket}/push   {"ops":[{"id":"<uuid>","k":"…","v":{…},"d":0}]}
200 {"acked":["<uuid>"],"rows":[{"k":"…","v":{…},"u":1301,"d":0}]}
```

- `data.put` writes the `kv` row immediately with `usn = -1` and adds an `outbox` row. Do both in one transaction.
- **`data.put` with a null `value` is the delete:** write a tombstone and an outbox op with `d: 1`. There is no other delete method, and no way to store a literal JSON `null` as a value.
- **`usn = -1` is part of the contract, not an implementation detail.** `data.list` returns it, so the web app can read "written locally, not yet acknowledged" off a row. A pending *delete* leaves no row, so it can't be counted that way.
- Push is idempotent by op `id`. The server assigns the `usn` and echoes the rows back.
- **A retried op `id` is acknowledged again, allocates no new `usn`, and echoes the key's current winning row,** not the row as it stood when the op first landed. A lost reply is the ordinary case: the client retries, but meanwhile its own pull skipped that key (it still had an outbox entry) and moved the cursor past a newer write from another device. A server that replays the historical row leaves the client holding the old value with a cursor that will never fetch the new one again. Keep the op-id record durable, so a restart doesn't turn a retry into a second write.
- Delete the acknowledged outbox rows, then apply the echoed rows, **except for keys that still have outbox entries**. A newer local edit waits for its own ack.
- **A writable bucket is pulled as well as pushed, at schema 1.** It can never appear in a manifest's `requires.data` — check 5 and the CLI both refuse one there — so a host that pulls only the pairs `requires.data` names leaves user data **push-only**: device B never sees device A's row, a reinstall comes back empty, and the last-writer-wins rule below cannot happen at all. Pull it before the push in the same run, so the outbox skip is what protects a write that has not been acknowledged yet.
- Conflict rule: the server applies last-writer-wins per key, in arrival order. Push is only for user-scoped buckets. **There are no CRDTs.** If an app needs collaborative editing, that's a different product.
- **An account switch clears the whole outbox** along with the writable rows it belongs to (§4.4). It is
  the one place queued ops are dropped without being sent, it refuses to run at all unless the app asks
  for it with `{discardPending: true}`, and it never pushes a tombstone: the rows leave the device and
  stay on the server, which is where the account that wrote them can still read them.
- **The loser is never told.** A pull applies the winning row straight over the local one, and the outbox protects a local write only until it is acknowledged, so "A writes 4, A syncs, B writes 7, A syncs" leaves A holding 7 with no record it ever said 4. An app that must show the disagreement **puts the writer in the key** (`<session>:<sku>:<device>` rather than `<session>:<sku>`), so two writers never collide and a review screen can show both. The cost is one row per writer per record, so use a key the app can enumerate.

### 5.5.1 Local REST cache (revision 18)

`data.cache({bucket, key, value: json?}) -> void`, reserved at revision 18, stores a fetched JSON
value for offline reads in a **declared read-only bucket** granted by the compiled
`cache: ["bucket"]` config (`ValenceConfig.cacheBuckets`). The default empty grant
denies every cache write, so old read-only buckets keep their integrity boundary.
OTA manifests cannot grant it. Before exposing reads, `Valence.open` deletes
retained overlays for buckets whose grant was removed or which became writable;
server rows, cursors and outbox entries are preserved. Unknown buckets fail `E_PARAMS`; writable or
ungranted buckets fail `E_DENIED`. Config rejects duplicate, writable or unknown
cache names. Keys `.` and `..` fail `E_PARAMS`.
For a new app declaration use `since >= max(18, shipped store schema version + 1)`
and app `version >= since`; a store-19 app adds it at 20. The starter template's
18 assumes no previous store baseline. Preserve an already-shipped declaration's
`since` and shape. A refusal must advise restoring the recorded built-in definition,
including its `since`, rather than renaming the method: an alias does not delegate
to the package. Existing app-owned methods retain the advice to add a new name.

The host resolves the schema from the active manifest, just like `data.get`.
A cache grant does not exempt a bucket from sync. With `sync.base` configured,
unscoped sync pulls the active manifest's read-only pairs, including cache-enabled
ones; scoped sync may select fewer pairs. Publish a valid empty dynamic page
(HTTP 200, matching bucket/schema, `rows: []`, `max: 0`, `more: false` for a new
empty bucket) or static index for an overlay-only bucket. Preserve any existing
server history/cursor. HTTP 404 makes the run incomplete (`failed`), retaining
successful work in other buckets and queued writes (section 5.6). No `sync.base` means
no pull; Valence has no per-bucket cache-only exemption.
The reference adapter in `examples/rest-sync-adapter` serves only `items` and
returns 404 for other names; add empty overlay buckets there explicitly too.
Null removes only the cached value, revealing any underlying synced value.
JSON values are limited to 65,536 UTF-8 bytes (`E_TOO_LARGE`); the page chooses
what to retain and removes stale keys explicitly. This is a disposable cache,
not a way to save user edits or authenticate server data.

**That value cap is the only one, and nothing underneath it stops a page that never prunes.**
There is no cap on the number of cached rows, no cap on total cached bytes and no eviction of any kind, so
a page with a compiled grant can fill the device one 64 KiB value at a time — and the user's only remedy
is clearing app data, which also destroys their synced rows and their queued writes. **It is not the only
unbounded store — `prefs.set` has no cap either — but it is the one where the absence matters**, and that
is what makes it easy to read past: `prefs` holds a handful of settings, while the cache exists to
accumulate a row per fetched resource, so unbounded growth is its normal operating mode rather than a
misuse of it. Every store here whose growth *is* bounded is bounded visibly: a read-only bucket cannot
grow on the device without a server row at all, `notify.schedule` caps pending requests at 64 and says so
when it refuses, `state.save` refuses a blob over 65,536 UTF-8 bytes, and `http.request` caps the request
body, the response body and the headers separately. The
delegation itself is right — only the page knows which keys are worth keeping, and no host-side rule
could have written an app's "keep what the date strip can reach" — but it is a delegation, not an
absence of a problem, and it is stated in half a sentence. So:

- **Write the retention rule with the first `data.cache` call, not after a report.** The shape that works
  is a prune run at the end of whatever load filled the cache: `data.list` the bucket, keep the keys the
  UI can still reach, and `data.cache(bucket, key, null)` every other one.
- **A page can measure its own overlay without a new method.** `data.list` returns `usn: -2` for every
  cache row and for nothing else — a pulled row carries the server's own non-negative USN, and §5.3
  refuses a page whose `u` is negative for exactly this reason — so counting them is a filter on a list
  the page can already page through. `data.count` cannot: it counts the union, which is the point of the
  union.
- **`valence doctor` reports the grant and the missing ceiling** in its `REST cache` row, naming the
  granted buckets, so the decision is visible at release time rather than only in this paragraph. It
  passes rather than warns: `doctor` cannot see whether the page prunes, and a warning no correct app can
  clear is a warning nobody reads.
- **A compiled ceiling is the fix and it is not shipped.** A per-bucket `maxRows` or a total `cacheMaxBytes`
  with the oldest write evicted first would let an app that never prunes degrade into a smaller cache
  instead of a full disk. The `cache` table is `WITHOUT ROWID` and keyed by `(bucket, schema, key)` with
  no written-at column, so "oldest" does not exist yet: it needs a database migration, which is why the
  ceiling waits for a release that can carry one rather than being bolted on here.

- Cache rows live in a separate table with **no USN**, bucket cursor or outbox.
  Database migration 3 creates it without changing existing rows or queued writes.
- `data.get`, `getMany`, `list` and `count` read the union, with the cache value
  taking precedence on a duplicate key. Each key appears once. `list` and
  `getMany` identify cached rows with the new sentinel `usn: -2`, which means
  local-only, **never pending**; `-1` still means an unacknowledged writable row.
  Existing method and Row shapes are unchanged. Key cursors and prefix filters
  apply to both sources together, so pagination neither duplicates nor skips a
  row when its source changes. Like sync, concurrent cache writes are not a
  snapshot across pages; refetch to see keys inserted behind the cursor.
- A pull row, including a tombstone, deletes that key's cache overlay in the
  **same transaction** as applying the server row. A subsequent cache call can
  replace the visible value again. An empty pull does not evict unrelated keys.
  Seeded keys also take precedence over an older cached value when imported.
- Cache writes never run sync or emit `sync.changed`/`sync.done`, never advance
  `lastSyncedAt`, and never satisfy the updater's synced-pair readiness check.
  `sync.status` continues to describe server sync and pending user writes only.
  Await `data.cache` and refetch the row to update the page.
- A data-schema bump sees an empty cache for the new schema; no cache is copied
  between schemas. The old schema's cache remains available for rollback until
  the ordinary post-commit pair garbage collector drops it. Cache-only pairs
  participate in that collection without becoming synced pairs.
- **A trial that is given up on takes every overlay with it.** `countFailure` —
  both strikes, not only the one that marks a bundle `bad`, because one strike
  already puts `current` back on screen — deletes the whole cache table. A cache
  key is versioned by nothing a rollback moves: `requires.data` describes the
  *bucket* schema, and a release that changes the shape of a REST payload it
  caches usually leaves that alone, so the same bucket, schema and key held the
  trial's shape and the union prefers the overlay over the server row. §2.4
  promises the previous bundle comes back **with its data intact**, and its data
  is the server rows, the cursors and the outbox — all untouched here. The
  overlay is disposable by construction, so dropping it costs a refetch and
  keeps the promise. The schema-bump rule above is the *other* case: there the
  old schema's cache is still the right shape for the bundle being reverted to.
  **The given-up page cannot refill it on the way out.** Deleting the table is one
  step of a rollback whose other steps are awaits — the state save and the bundle
  swap — and the trial's document is on screen and dispatching through all of
  them, so a REST response arriving there would write the trial's shapes straight
  back for `current` to read. From before the delete until the replacement
  document starts, `data.cache` fails `E_DENIED` and names the rollback; writes
  already admitted settle first, as they do for an account switch. The host
  releases the refusal when the document **that rollback's own swap asked for**
  starts — not on the next `onPageStarted`, because the given-up page can
  navigate itself, and a `location.replace('/login')` is one plausible reason a
  page never called `app.ready()`. A swap that throws loads no page and releases
  nothing, so such a launch leaves the cache **closed** rather than open — and
  the host logs that it could not serve the replacement, naming the trial and the
  error, because a rollback that stops half way is otherwise invisible from the
  page and from the log alike.
- An account switch/sign-out of a **recorded account** clears all cached rows
  atomically with the writable rows, even for public buckets: a REST response
  may contain account data. In-flight cache writes settle before the clear;
  writes during the transition fail `E_INTERNAL`. Refused `E_PENDING` switches
  leave the cache intact. Token refresh and first account adoption preserve it,
  following §4.4; apps using account data must record `account`.
  The account-switch `sync.changed` event includes cache-enabled buckets so the
  page invalidates its visible values. The page must also discard in-flight REST
  results when its account changes; `data.cache` cannot infer who fetched a value.

Decision: keep the server's history intact beneath a disposable overlay. Pulls
remain authoritative, rollback remains reversible, and a local REST read cannot
forge a server cursor, a pending write or an OTA data-readiness receipt.

`data` still means server-managed schema/history; it no longer means every visible
value has server provenance in a cache-enabled bucket. Native code that needs
authenticated records must read `kv` directly or use a bucket with no cache grant.

### 5.6 When sync runs, and concurrency

- **Triggers:**
  - on UI start, on resume and when connectivity comes back (connectivity_plus);
  - when the web app calls `sync.now`;
  - periodically in the background through a host-owned scheduler: Android WorkManager has a **minimum repeat interval of 15 minutes**, not a guaranteed cadence. Constraints and system optimizations can delay or skip a run; keep the foreground and reconnect triggers above. On iOS, BGTaskScheduler is best effort; iOS is experimental and untested. See [Android's periodic-work contract](https://developer.android.com/develop/background-work/background-tasks/persistent/getting-started/define-work#schedule_periodic_work) (checked 2026-11-10). One observed callback proves neither the next run's timing nor a recurring cadence.
- **The background isolate shares the UI's database connection.** sqflite registers open databases by path in the platform plugin, so each isolate opens the same path, gets the same connection, and neither may close it; a background isolate also needs `DartPluginRegistrant.ensureInitialized()` first (§5.1). The lease below serialises *syncs*; it says nothing about database lifetimes. Because the connection is shared, keep pull pages small (§5.3 caps them at 500) so a long background transaction doesn't queue the UI's reads behind it.
- **The *open* is not covered by the lease, and the schema upgrade is where the two isolates collide.** A `user_version` migration runs in `BEGIN EXCLUSIVE`, and the launch that runs it is the launch WorkManager fires the already-registered periodic job on — an app update, for every app. The loser gets `SQLITE_BUSY` (`database is locked ... during open, closing...`) and `busy_timeout` does not help, because the lock is refused before the connection that would wait on it exists. The lease cannot help either: **the lease lives inside the database being opened.** So:
  - **Retry a locked open** for about as long as a lease wait — the reference runtime tries five times, one second apart — and then let the caller decide.
  - **A background sync whose open stays locked reports `reason: "busy"`,** not an error. Nothing was attempted, the UI isolate holding the file is itself about to sync, and a thrown error is a WorkManager `FAILURE` with backoff for a condition that has already resolved.
  - **A UI open that stays locked rethrows,** because an app with no store cannot start. This is the symmetric case and it is the worse one; the retry is what makes it rare.
  - **Never cache a failed open.** An implementation that memoises the open future by path (the §5.1 "same path, same connection" rule invites it) must not memoise the *rejection*, or every later call in that isolate fails against a database that is now perfectly healthy.
- **One sync at a time,** across the UI and background isolates — **including the updater's step 7 pull (§2.3), which is a sync and takes the same lease.**
  - Take a lease row in `prefs` (`valence.sync.lease` = `<epoch ms>:<pid>:<kind>:<taken at>`, written in `BEGIN IMMEDIATE`). `kind` is `foreground`, `background` or `push` — see the diagnostics below. **The first field is the last renewal and the last is acquisition, and they answer different questions:** the TTL below is judged against the renewal, the reported age is measured from acquisition. Fields are appended, never redefined, so a row written before the take-time is `<epoch ms>:<pid>:<kind>`, one written before revision 20 is `<epoch ms>:<pid>` and a 0.3 row is `<epoch ms>`; all of them read back with the trailing fields absent. **A host older than revision 20 reads a three-field row as live with no owner** — its parser took everything after the first colon as the pid — so it takes the row over, which is right, because a downgrade means the writer is gone; it loses the pid and its log line calls a newer row an older one. Mutual exclusion is unaffected: two hosts of different versions can never run at once.
  - The lease is held only if `now - 2 min < lease <= now`. A lease time in the future, from clock skew or tampering, counts as expired — **except a row this process wrote, which is held on either side of `now` unless it is at least the TTL ahead**.
  - **`now` is sampled inside the transaction after the lease query returns, not before the database wait**. `BEGIN IMMEDIATE` waits for the sibling isolate's writes, so on a contended device the transaction can start *seconds* after `acquireLease` was called — the store's §5.1.1 `waiting` line for `sync.acquireLease` is how long, and it is the only instrument for **that** wait. The `took the lease` line's own `(dated <n>ms ago)` is **not** it: the sample happens after this wait, so the trail measures what follows the sample, not what preceded it. A `now` read before that wait is older than the renewal the transaction then reads, so a live lease looks future-dated, the clock-skew rule above takes it over, and two syncs write one database: the exact concurrent-write pair this section refuses to allow a pre-emption for. It also writes that stale `now` back as its own take-time, so the next reader is told an age seconds too old. On a device this appeared twice in the first two launches after a clean install, as `taking over a lease (kind=background, written -11080ms ago): dated in the future, so the clock moved`, on a clock sampled every four seconds for 48 seconds that never moved — followed by both holders logging `released the lease` three milliseconds apart.
    - Use the same post-read time for the liveness decision and both timestamps of a newly acquired lease; queue wait is not lease age.
    - **A pid that is mine means a sibling that is running, and the TTL is not the instrument for that.** It is the mirror of the foreign-pid rule below and the belt to the braces above: with `now` sampled inside the transaction a row of ours can only be ahead of us if the clock really moved, and the cost of being wrong is two writers, so a row ahead by less than the TTL is held rather than expired. At or beyond the TTL it is freed, which keeps this self-healing — a clock that moved back by an hour must not park sync for an hour.
      - **The worst case is the TTL *plus* the skew, capped at twice the TTL, and it is worth stating exactly rather than implying the TTL alone.** One state produces it: WorkManager cancels the background isolate mid-pull, so a row carrying *this process's* pid is left behind with no `released`, and the clock is then corrected backwards by less than the TTL. While the clock is catching up the row is ahead of us and held by the pid rule; from the moment it does, the ordinary TTL starts running. So a 110-second correction refuses sync for 230 seconds rather than 120, each refusal logging `busy` with a holder that is not there — and a correction of two minutes or more frees the row immediately. Two extra minutes on a rare pair of events is the price of not starting a second writer on a common one.
    - **A negative age is never reported anywhere.** `written -11080ms ago` sent a day of device work after a clock that was fine. A displaced row ahead of `now` logs `dated <n>ms in the future` and names the TTL it exceeded; `leaseAgeMs` floors at zero.
  - **A lease recorded by another process is expired too, whatever its timestamp says.** The lease exists to keep the UI isolate and the background isolate apart, and those share one process, so a foreign pid can only be a launch that is gone: a crash, a force-stop, or Android reclaiming the app. Without this the next launch waits out the full two minutes — several launches and resumes on a cold app, each one logging "a sync already holds the lease" and returning an empty result, which a page cannot tell from "up to date". That is worst immediately after a crash, which is exactly when a user is least forgiving. A value with no pid at all, written by an older host, is treated the same way. (Single-process assumption: a host that puts a component in its own `android:process` needs an owner token both processes agree on.)
  - Renew the lease after every applied page, so a long `since = 0` pull doesn't let a second sync start. The renewal rewrites `kind` too, so a refused run is told who holds it now rather than who took it — **but it carries the take-time through unchanged**, because that is the one field a renewal must not move. It is what the reported age is measured from, and rewriting it is what made the age fall back towards zero on every page.
  - Release it when the sync finishes.
  - **A launch does not pre-empt a holder, not even its own process's background run**. WorkManager's `ForceStopRunnable` reschedules an unfinished periodic job *immediately* on the next launch, so the one moment a background sync is most likely to be running is the one moment the UI needs the database most. What that launch sees is the worst-looking version of working as designed: the page's first reads queue behind the background write (the store's §5.1.1 `waiting` lines date them), the foreground sync is refused by a sibling in its own process, and **step 7 gives up, so an OTA that is already published does not install on that launch.** The next launch installs it in under a second, because the previous process is gone and its lease is taken over by the foreign-pid rule above.
    - **Taking the lease away from a run that is still going is the one fix that is not available.** The holder is mid-transaction and has no idea it was displaced; a second sync starting underneath it is exactly the concurrent-write pair the lease exists to prevent, over a store whose rows are the user's own data. Yielding on request is a different design — it needs a cross-isolate signal the lease row cannot carry, because the background isolate is not reading it between pages — and it is not a change to make on the §5.6 path for a collision that resolves itself on the next launch.
    - **So the obligation is diagnostic, and it is met at all three places this is visible.** Step 7's refusal names the holder and its age, like every other refusal above. The store labels a read that waited. And a lock that surfaces *after* a background run has started is reported rather than thrown — see the next bullet — because a `FAILURE` here buys an exponential backoff for a condition that clears in seconds.
  - **A `SQLITE_BUSY` that arrives after the open does not fail the job either, and where it lands decides the reason.** §5.1's locked-*open* rule already says `backgroundSync` reports rather than throws; the same argument covers every later lock, because the UI isolate holds the file, the condition is seconds long, and a WorkManager `FAILURE` is a worse answer than a run that says what it did. But `busy` and `failed` are not interchangeable, so the run itself classifies rather than its caller — only the run knows whether it holds the lease:
    - **a lock taking the lease is `busy`.** The lease is the first write any run makes, so no lease means no pull, no push and nothing observed, which is exactly what `busy` promises;
    - **a lock once the run is going is `failed`,** carrying the buckets and `changed` count it had already earned rather than zeros, including each page committed before a later page or lease renewal fails. Authentication and transport failures observed earlier retain their normal precedence. Past the lease, "nothing was attempted" is false, and a page's freshness line still has to learn what moved before the lock stopped it;
    - **anything that is not a lock still throws,** so a real bug reaches the job.
  - **A release that cannot write does not discard the run's result.** `releaseLease` is in the run's `finally`, and a lock there would otherwise replace a classified outcome with a throw. The row then stands until the TTL expires it, which is what the TTL is for, and the log says so — because "took" with no "released" otherwise reads as a torn-down isolate, and this is the other way to produce that pair. A cleanup lock cannot mask a primary non-lock failure: that failure is rethrown with its original stack. Conversely, a non-lock cleanup failure is not recovered merely because the primary failure was a lock. A release-only lock retains the completed outcome and logs safely; no lease acquisition, renewal, expiry or takeover rule changes. **The outbox count is the last read a classified run still needs, and a lock on it reports `0 pending` rather than discarding the result** — losing the buckets and `changed` count to *that* read would undo this rule on exactly the contended device it is written for. A page gets the same treatment as the background isolate, whose own backstop sits a frame too far out to still hold them. Non-locks still throw, so a real bug reaches the caller. **An `ok` degrades to `failed` when that count is the thing that could not be read**, because `ok` with `pending: 0` is rendered as "everything is saved" over an outbox nobody looked at: `busy` and a locked open answer zero too, but neither claims anything about the data, and `int` has no way to say "unknown". The *persisted* outcome is left as it was — the data sync did complete, and poisoning `sync.status` for every later read because one count was briefly unreadable is the opposite of this rule.
- **Who holds the lease is reportable, not just whether one is held** (revision 20). `busy` on its own cannot tell "a foreground run is legitimately still working" from "a background isolate was cancelled and never released" — by the page, by the log, or by four iterations of device evidence — so:
  - `SyncStatus` gains `leaseKind: string?` and `leaseAgeMs: int?`, nullable grown returned fields (§4.3), gated by `(info.builtins ?? 0) >= 20`. They are non-null on **exactly** the condition `acquireLease` refuses on: the lease is within the two-minute TTL on either side of `now` *and* owned by this process. A lease the host would simply take over — expired, at least the TTL ahead, or left by a launch that is gone — reports free, because it is not what a `busy` answer is about; **the log names every row it displaces**, with which of those three it was, because `status` reporting it free leaves the log as the only place that can say a row was there. The two must read one predicate, or a status that named a holder the next run displaces sends a developer hunting a leak that does not exist.
  - **`leaseAgeMs` is the holder's age, measured from acquisition and not from the last renewal**. Those are different numbers, because the lease row is rewritten after every applied page, and the renewal is what the TTL is judged against — so an age read off the row falls back towards zero each page, and two reads during one continuous hold can *decrease*. On a device one hold reported 628, 69, 81, 785 and 1060 ms while its real age ran 301 to 2054 ms, and two refusals against a lease ~100 seconds old reported 28 ms and 58 ms, while the `released` line — which has always measured from acquisition — correctly reported 106506 ms. **A number that goes backwards is not an age**, and this is the one instrument the bullet above offers in place of the pre-emption it declines, so a wrong one points away from the cause rather than at it. The reported age and the release line's `heldForMs` are therefore the same measurement, and `released` is what a test can hold them against. A row with no take-time — written by an older host — reports the row's age, which is the old behaviour and the best available from those bytes; a take-time the clock has moved *past* does the same, because a negative age answers a different question.
  - `leaseKind` is an open string set, read like `reason`. A held row that records no kind — written before this revision, by a launch whose pid this process happens to have — reports `"unknown"`, **never null**: null means "a run starting now would not be refused", and conflating that with "held by a host I cannot name" is the bug this field exists to close.
  - **A refused run logs the holder and its age**, naming both it and its own kind — one line per refusal, not per retry, so the account-switch wait (§4.4) and step 7's five-second wait do not fill the log.
  - **Taking the lease and releasing it are each one log line, with the kind and how long it was held** — logged by the lease primitives, so the paths that take it without going through a full run (step 7's pull, the GC's pair step, the account switch) are bracketed too — and a background isolate logs entering and leaving around its whole run.
    - **The `took` line dates the take-time it records: `took the lease kind=… pid=… (dated <n>ms ago)`**. The line is written *after* the sample — the insert, the commit and the await hops back out all sit between them — so a reader who brackets the `took` and `released` timestamps in logcat gets a shorter hold than the host reports, and nothing in the log accounted for the gap: on a device, 91 ms bracketing a correct `heldForMs=3039`, a factor of 33. **The trail is the latency that follows the sample, not the `BEGIN IMMEDIATE` wait that precedes it** — the wait is what the sample position above exists to exclude, and §5.1.1's `waiting` line is still the instrument for that. What the trail buys is the one thing a reader needs from this line: subtract it from the line's own timestamp and you have the take-time every `heldForMs` is measured from, so the pair of lines brackets the number. It floors at zero, like every other age here, and it is **observational**: a clock that throws while being read for it leaves the lease taken and logs a zero rather than failing an acquisition that has already committed. Three iterations in a row spent device time deciding whether a lease age was broken; the number was right every time, and the line a reader starts from now dates itself instead of needing arithmetic across three others. A `heldForMs` above the TTL says the lease had already expired and may have been taken over mid-run, which the unconditional release then clears from under its new holder. A WorkManager cancellation kills the isolate with no `finally` to run, so a lease it failed to release is a *missing* line — "took" with no "released", "entered" with no "left" — rather than something inferred from a later `busy` reply.
  - **`kind` separates the three trigger classes, not individual runs inside one.** The UI isolate builds exactly one driver, so two overlapping foreground triggers — the UI-start sync and the connectivity sync, which fire milliseconds apart on a reconnect — report `holder=foreground refused=foreground`, and the kind alone does not say which. **That is still the question that matters:** the obvious suspect is a cancelled *background* isolate, and `foreground`/`foreground` rules that out. What resolves the rest is the log: the trigger lines sit immediately above, and the refused run's `heldForMs` dates the holder's row against the `took the lease` line. Observed on a device; see the §8 row.
  - **This changes nothing about acquisition or expiry.** Altering lease lifetime on a verification-adjacent path to address a cause nobody has established is the wrong trade; these diagnostics are what let the next reproduction be diagnosed instead of described.
- **`SyncResult.reason` says whether the run completed:** `"busy"` when the lease blocked it, `"offline"` when it ran and at least one request had a transport failure, `"unauthorized"` when the server rejected a bearer token (§4.4), `"failed"` when a server response or protocol failure left a pull or push incomplete — or when a local one did, which is what a mid-run database lock reports — and `"ok"` only when every attempted operation completed — including an app with no `syncBase`, which has no server for its data to be stale against. A **scoped** run that matched no read pair, no writable bucket and no outbox bucket attempted nothing, which is not an empty success: it reports `failed`, logs the names it was given, and writes no observation at all, so it cannot overwrite a stored `unauthorized` or `failed` with a success. `buckets` is page-supplied, so without that a page could ask for a bucket this bundle no longer has and turn a refused account into a reported healthy sync. An anonymous 401 is `failed`, never an expired login. Precedence is `unauthorized`, then `offline`, then `failed`, then `ok`. Successfully applied pages and remaining outbox counts are still reported; a positive `changed` count does not prove the whole run succeeded. No incomplete run advances `lastSyncedAt`, and a successful scoped retry does not advance the unscoped timestamp. `offline` keeps its old meaning and value; `reason` is an open string set (§4.3, §4.4), so this adds a value without a schema bump.
- **On resume,** compare each bucket's `max_usn` with the last value sent to the UI, and emit `sync.changed` for the ones that moved. Background runs can't reach the WebView.
- **iOS home widget:** write a small JSON snapshot into the App Group container. **Never put the SQLite file in a shared container**: iOS kills an app that suspends while holding a lock on a shared file (0xdead10cc).

---

## 6. Native value (Apple guideline 4.2, "repackaged website")

Ship at least **two** of these in the host before the first store submission:

| Item | Package (pin) | Native setup Valence does not generate |
|---|---|---|
| offline-first cold start | — | none; the built-in bundle and the seed are it |
| local notifications driven by synced data — **as fresh as the last UI start**, see below | `flutter_local_notifications` + `connectivity_plus`, resolved **together** (see §6.1 and the SKILL.md baseline) | requesting `POST_NOTIFICATIONS` at runtime, `RECEIVE_BOOT_COMPLETED` and the plugin's three receivers (codegen writes core library desugaring, see §6.1), a notification channel created at init, and the timezone setup in §6.1 |
| a home-screen widget fed by a snapshot (§5.6) — **as fresh as the last UI start**, see below | `home_widget` **0.10.0** — `^0.8.x` fails the Android build inside the plugin's own Kotlin (`Cannot inline bytecode built with JVM target 11 into bytecode that is being built with JVM target 1.8`) | an `AppWidgetProvider`, a layout, an `appwidget-provider` XML and a manifest receiver on Android; a widget extension and an App Group on iOS (see §6.2) |
| native share and haptics | `share_plus` inside `valence`, plus Flutter's own `HapticFeedback` | schema-14 `share.image` accepts bounded inline PNG/JPEG bytes or an active signed bundle image, with a caption; no storage permission. See section 4.11 |
| deep links (`links.origins`) | inside `valence` | an `<intent-filter>` per origin on the Flutter activity (doctor checks it), `assetlinks.json` on the domain for verified https links, and associated domains on iOS (experimental, untested) |
| biometric lock | `local_auth` | `MainActivity` must extend **`FlutterFragmentActivity`**, not `FlutterActivity`, or every `authenticate()` throws `PlatformException(no_fragment_activity)` |

**Versions live in SKILL.md §Stack baseline, with their dates and their sources** — that is the only table a docs-scout maintains, and the only one that can say how stale it is. The one pin named here is `home_widget`, because §6 is where a reader meets the package and `^0.8.x` costs two Gradle runs to diagnose.

**Resolve these packages together, not one at a time.** The conflict observed on 2026-10-17 involved the older 19.x notification plugin: its Linux implementation required `dbus ^0.7.8`, while `connectivity_plus` required `dbus ^0.8.0` through `nm`. The current built-in reminder stack (`flutter_local_notifications` 23.0.4+ with `connectivity_plus` 7.3.2) resolves without that override. If an app still pins 19.x directly, review its app-owned notification calls before upgrading. Remove an override added solely for the old conflict and run `flutter pub get` to verify the complete graph; preserve unrelated constraints the app still needs.

Capabilities with app-owned native setup need Android checks after configuration; a clean build, passing tests and a green `doctor` result do not verify that setup. `flutter create` also rewrites `MainActivity`, so leave a comment on the `FlutterFragmentActivity` line saying why it is there.

**A capability whose success is asynchronous must report what the host actually knows, not `ok`.** `notify.schedule` is the worst case: on Android 13+ without `SCHEDULE_EXACT_ALARM` or `USE_EXACT_ALARM` the alarm is silently downgraded or refused, so the bridge call succeeds in a few hundred milliseconds, `notify.pending` lists the reminder, the receiver even registers — and it arrives late or not at all. For an app whose purpose is reminding someone, that is the worst failure shape there is. Return `exact` / `inexact` / `blocked` from `AlarmManager.canScheduleExactAlarms()` and surface it on the permission type, so the web app can say so. Google Play restricts `USE_EXACT_ALARM` to apps whose core function is alarms or calendars, so a reminder app either justifies it in review or accepts inexact delivery: that is a §7 question as much as a §5.6 one.

**The §6 capabilities are as fresh as the last UI start, and nothing can make them fresher.** Two rules here are individually right and jointly limiting. §5.6 says a background run cannot reach the WebView; the architecture gives the page sole ownership of the data model and the wording, because the page is the only part that knows the product. So a background sync can pull a fresh week into SQLite and then do nothing with it: it cannot extend the reminder queue past what the last UI start scheduled, and it cannot refresh the widget's snapshot. **A reminder set once and left alone runs dry; a widget shows a stale day** — on exactly the phone whose owner has not opened the app, which is the phone these features exist for. Design for it: re-arm on every UI start and on every `sync.changed`, schedule as far ahead as the data allows rather than as far as the UI is showing, and say in the product what "last updated" means. The alternative — a second copy of the wording in Dart — is a copy that cannot ship over the air, which is the thing Valence exists to avoid. A host-side template a background run could fill is the obvious fix and is **not** shipped.

**Native state outlives your bundle, and an OTA release cannot reach it.** An over-the-air bundle can change every line of the product *except* the state a native plugin has already persisted: scheduled notifications and their ids in the plugin's own `shared_prefs`, widget key-value storage, granted permissions, and anything else a §6 item wrote. The sharp edge is identifiers. Change how a notification id is derived between two releases and the old cohort is unreachable — the new code cancels only the ids its own scheme can compute, while a boot or an app-update re-arm faithfully restores *both*, so the user gets every reminder twice a day at a time they never chose, for ever. **Cancel by difference, not by a migration flag:** ask the plugin for its pending requests and cancel every id that is neither in the set about to be scheduled nor already on screen. That clears any past scheme and leaves a notification the user is reading alone (§6.1). The general rule: a store release is the only thing that can migrate native state, so treat an id scheme like a database schema, not like a constant.

**Every bridge method that sets durable native state needs a matching read.** The page is the only owner of "a reminder is set at 06:00" or "the widget says 6 of 7", it owns it in a pref it writes non-atomically, and without a read-back it cannot check what it actually armed — so a divergence between the UI and the device is invisible to the app and to its tests. One test app sat with a card reading 12:00 PM and six alarms at 06:00 and could not tell.

**A bridge method that throws is invisible to everybody.** `bridgeDispatch` turns it into an error reply, the page's `await call(...)` rejects inside an effect nobody awaited, and nothing reaches a log or a screen. The host **logs every bridge error it returns**, at least in debug builds (§3 Logs). Without that line, a 90-minute hunt replaces one log line — which is what it cost to find §6.1's timezone trap.

The reviewer agent checks this.

### 6.1 Local notifications on Android

Everything here is silent when it is wrong: the call succeeds, the UI says "Set", and nothing is ever delivered.

- **Build setup.** `flutter_local_notifications` fails the build with "requires core library desugaring to be enabled" until the host's `android/app/build.gradle.kts` sets `isCoreLibraryDesugaringEnabled = true` and adds `coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")` — a 1.x desugar library fails the same build. `valence codegen` writes both lines into a `flutter create`-shaped `build.gradle.kts` (or `build.gradle`) and leaves a layout it cannot place alone with a warning; doctor's `Android desugaring` row fails until both are present. Every host needs them, including one with `notifications.enabled` false, because the plugin ships with the runtime.
- **Android build floor.** `flutter_local_notifications` 23 declares `minSdk` 24 (the Flutter default) and compiles against `compileSdk` 37 and is built with Android Gradle plugin (AGP) 9.1.1, which runs on Gradle 9.3.1 or later. Below `compileSdk` 37 the build fails at `checkDebugAarMetadata`, notifications enabled or not; the plugin asks for AGP 9.1.1 at least, and Flutter 3.50 itself refuses AGP below 9.1.1 and Gradle below 9.3.1 (observed 2026-11-25). `flutter create` still writes `compileSdk = flutter.compileSdkVersion`, which is 36, so `valence codegen` rewrites that template default to `37` and leaves every other value alone, warning about a readable one below 37. It never edits AGP or the Gradle wrapper: those are toolchain choices, so codegen warns and doctor's `Android build` row fails while either is below the floor, and warns when it cannot read one.
- **The main manifest declares `INTERNET`.** The host serves the bundle from a loopback socket, and Android refuses every socket to an app without it, as `EPERM`. `flutter create` declares it only in the debug and profile manifests, so a debug build works and a release build cannot start. `valence codegen` adds `<uses-permission android:name="android.permission.INTERNET"/>` to `android/app/src/main/AndroidManifest.xml` when it is missing; doctor's `Android internet` row fails without it; and the host stops on `EPERM`/`EACCES` with a message naming the permission rather than trying other ports.
- **Taps open the app from the system, not from the plugin.** Since 23, the plugin marks the tap and action intents it creates as denied background activity launch on Android 14+. A user's tap still opens the activity, which is how cold taps and `notify.initial` work; check cold and warm taps and every action on a device after upgrading the plugin.
- **Declare `RECEIVE_BOOT_COMPLETED` and the plugin's three receivers** (`ScheduledNotificationReceiver`, `ScheduledNotificationBootReceiver` with the boot intent filter, and `ActionBroadcastReceiver`) in the host's own manifest. **Android cancels every alarm at shutdown**, and the only re-arm triggers this architecture gives you are a UI start and a `sync.changed` — and the user opens the app *because* the reminder arrived. So without these, an overnight reboot (an OS update is the common case) silently ends the whole schedule and nothing ever rebuilds it.
- **Permission.** Android 13+ needs `POST_NOTIFICATIONS`. The plugin *declares* it for you, so the host's job is to **request it when the user asks for reminders and report the result** (`requestNotificationsPermission()`, through `notify.permission({request: true})`; initialization never prompts, §6.5): a denied permission is otherwise indistinguishable from a working one, and the host schedules into a void on every modern device with no error anywhere.
- **Create the channel at init, not on first post.** Android drops a notification whose channel does not exist, silently, and the plugin only creates the channel when a notification is *shown* — so if posting is what is broken, the channel never exists and never will.
- **Delivery is best effort.** `SCHEDULE_EXACT_ALARM` is **not pre-granted to a fresh install** of an app targeting API 33 or later, even when the manifest declares it — and a backup-and-restore onto Android 14 withdraws it from an app that had it, which is worth reading next to §2.4's backup rules (`logcat`: "lost permission to set exact alarms"); the plugin then records `inexactAllowWhileIdle` and the alarm can sit minutes past its due time, still pending. `USE_EXACT_ALARM` is the one granted automatically and Google Play restricts it to alarm-clock and calendar apps. A morning reminder does not need to be exact: prefer `inexactAllowWhileIdle`, and report the mode you got so the UI can say "Android may deliver this late" instead of lying.
- **Older app-owned wall-clock scheduling (observed plugin 19.x): set `tz.local` from the device's real zone.** The schema-11 built-in uses plugin 23.0.4+ with explicit absolute UTC one-shot deadlines (§6.5); this historical observation is about the custom daily-reminder implementation. The plugin re-derives every stored notification against `tz.local` whenever the clock, the timezone or the device changes. Scheduling an absolute instant (`tz.TZDateTime.from(utc, tz.UTC)`) passes every unit test and then **deletes every scheduled alarm** on the first `TIME_SET` — six before a clock change, zero after, nothing in the log. Building the same times in the device's zone leaves all six intact.
  - Initialize from `latest_all.dart`, not `latest.dart`. `FlutterTimezone.getLocalTimezone()` can return a legacy alias (`Asia/Katmandu`, one `h`) that the trimmed database does not contain, and `tz.getLocation` throws. Turn an unresolvable zone into a `BridgeError` the page can display.
- **Re-arm from tomorrow, never `cancelAll`, and key ids by date.** Because a background run cannot reach the WebView (§5.6), the only way to keep a rolling window of reminders alive is to re-arm it on every UI start and after every `sync.changed` — and the obvious `cancelAll()` then reschedule **dismisses the notification the user is reading**: they opened the app *because* the reminder arrived, and the re-arm wipes it out from under them 600 ms later. A sync landing while it is on screen does the same. Clear from tomorrow forward, so the id of a reminder already on screen is one the re-arm never touches; turning reminders off still clears from today. Ids derived from a list position shift when a past day drops out, so a re-arm can also overwrite the wrong day.
- **Serialise the re-arm against the user's own edits.** Persist the new hour *before* arming, and put arms behind one promise chain. Otherwise changing the hour arms first and persists second, the sync-driven re-arm reads the old value in the gap, and it schedules the old hour over the top — the user's chosen reminder silently does not happen.
- **The page computes the text, the host schedules it.** The data lives in the host's SQLite while the formatting, the i18n and the product judgement live in the web bundle, which a background run cannot reach (§5.6). So one method takes a *window* of already-formatted, dated lines (an empty list means "off", which makes arm, re-arm and cancel one call), and scheduling stays on the UI isolate.

### 6.2 The home-screen widget

**A widget is native UI, and it is the one part of a Valence app that can only change in a store release.** Its layout, its sizing, the keys it reads and its receiver registration are compiled into the APK, so rewording a label on the home screen is a store submission while rewording the same label one tap away inside the app is an OTA bundle. Say it out loud before anyone plans around it: Valence's pitch does not cover this screen. **Keep the native layout dumb and generic** — slots for a number and two lines of text — so the page still owns the wording through the snapshot.

- **Android needs four pieces Valence does not generate:** an `AppWidgetProvider` subclass, a `RemoteViews` layout, an `appwidget-provider` XML and a receiver in the manifest. Roughly 90 to 150 lines, none of it app-specific. §5.6's only widget paragraph is about iOS App Groups, and it is not the platform most adopters build first.
- **Pass fully-qualified class names.** A Valence host's `applicationId` is the `appId` from `valence.config.json` while its Kotlin package is Flutter's `namespace`, and the two normally differ. Plugins that build class names as `<applicationId>.<ClassName>` — `home_widget` does — then throw `ClassNotFoundException` inside their own Kotlin: invisible to `dart analyze`, invisible to every unit test, and reachable only with a widget actually placed on a home screen. Use `qualifiedAndroidName` (and see §1 on `appId`).
- **A flat map of typed string keys beats a JSON blob.** `RemoteViews` can only set text on a view, so a JSON snapshot has to be parsed in Kotlin for no benefit. Bound the map and keep it to strings.
- **"Pushed" does not mean "shown".** `updateWidget` reports success whether or not the user has ever placed the widget, so return the installed count from `getInstalledWidgets()` and let the page say "widget not added" rather than claiming an update it cannot see.
- **Who refreshes it is a real fork, and §2.4 does not decide it for you.** "Never in a background isolate" is about *bundle activation transitions only*; §5.6 positively requires background work. So a background isolate may refresh the widget — what it may not do is run the web app, because the page is what owns the wording.
  - **Recommended: the page builds the snapshot** on every UI start and after every `sync.changed`, exactly as §6.1's reminder window works. The widget is then only as fresh as the last time the app was open, so **put only values that stay true for that long in it.** A "current" marker is the obvious thing to put there and is wrong within the hour.
  - The alternative — a background isolate building the snapshot from SQLite — keeps the widget fresh and moves user-visible copy and formatting into the host, which is the one thing the one-web-codebase model exists to prevent. An app that takes it ends up maintaining two copies of its copywriting.

---

### 6.3 Deep links and local routing

Schema 9 adds `link.initial() -> Link?` and `link.opened {url:string, path:string}`;
`Link` has `url:string` and `path:string`. `links.origins` in the store configuration
is an exact allowlist such as `["https://links.example.com", "myapp://app"]`.
It defaults to empty. HTTPS and custom schemes with a host are supported; HTTP,
credentials, ports on custom schemes, wildcards and executable/file schemes are denied.
An OTA cannot expand this list. OS intent filters alone do not grant trust.

Both halves are mandatory and they live in different files: `links.origins` is store-compiled
into `config.g.dart`, while the OS intent filter is hand-edited into the Android manifest, which
codegen never reads. Each half failing alone is silent in its own direction — with no filter the
OS never routes the intent at all, and with no origin the app launches on the link and the host
then rejects the URL as untrusted, which looks like a working link. `doctor`'s `deep links` row
pairs them: it reads `android/app/src/main/AndroidManifest.xml`, fails for a declared origin that
no `VIEW` intent filter serves, and warns for a filter the allowlist does not declare. It compares
scheme and host only, treats a scheme declared with no host as matching every host (as Android
does), and skips a value holding a Gradle placeholder. Neither half can be proven by a unit test:
exercise it with `adb shell am start -a android.intent.action.VIEW -d '<url>'` against a real build.

Pre-9 declarations of `link.initial` remain app-owned: for example, a shipped
`since: 2` method returning `string?` keeps its abstract handler, and its custom
`link.opened` payload stays unchanged. Keep those handlers and event delivery when
migrating; do not renumber them, rewrite their signatures or rebaseline. The
package delegates `link.initial` only at `since >= 9`, with the nullable `Link`
shape above. `onLink` expects that modern shape; legacy clients keep their own
routing adapter. The package's link mailbox and event delivery apply to configured
`links.origins`; leave that allowlist empty when retaining app-owned listeners.
Moving a shipped legacy API to the modern one needs new names or a separate app
adapter, not a changed meaning for the existing names. Below 9, an unshipped copy
of the modern built-in shape is refused with the reserved number, as in §4.

The runtime instantiates app_links early on UI startup. It holds the latest accepted
link until `link.initial()` is called, then consumes that pending link once. Subsequent
links emit `link.opened`; a repeat tap on the same URL is a new event. Initial and
stream delivery of the same launch intent are deduplicated only during startup.
Links arriving before the page subscribes replace the pending link (latest wins).
Each WebView page start re-arms the mailbox until that page calls `link.initial()`, retaining a pending link without replaying already consumed links.
A new process does not replay a consumed launch link either: §4.8 records what the task delivered and
drops the same launch intent when the OS restores the task.
Background isolates do not start link listeners. Dispose cancels the subscription.

**`link.initial` and `notify.initial` are separate mailboxes, and a cold start can hold both.** Each
answers only "did the OS start me with one of these?", so a boot that asks both gets two answers in the
order its two awaits happen to resolve — which is not the order the events arrived in, and is not
something either mailbox can know. A page that applies them in a fixed order routes to the older
destination whenever the user's actual tap was the other one. **The rule is latest event wins, and it is
the page's to enforce across sources:** record which destination arrived most recently, apply that one,
have each handler clear the other's pending target, and drop a pending initial reply that a live event has
already superseded. `onLink()` does exactly this within its own source — it subscribes before it asks and
discards a late initial reply — and it has no way to see the other mailbox.

**A handler is told which arrival it is looking at**, because a rule the page has to enforce across
sources cannot be written through a wrapper that collapses the distinction. The notification
half already had two names, `notify.initial` and `notify.tapped`; the link half had one callback for
both, while knowing internally which was which. So the handler receives `{url, path, initial}`:
`initial` is true for the launch mailbox's reply and false for a live `link.opened`. That is enough for
the arbiter this section describes — a live event always applies, the first launch reply applies, later
ones are dropped — without the page hand-rolling the subscription to recover a label the client already
had. `initial` is **not a wire field**: the host still sends `{url, path}`, so no schema moves and no
host-version gate applies.

**What is still not knowable, and is the page's to live with.** Neither mailbox carries an arrival time,
so "most recently" is only ever the order a page *observed*, never the order the user tapped. On a cold
start holding both a tapped reminder and a deep link, whichever mailbox resolves first wins, and it may
be the older tap. Closing that needs an arrival timestamp on both initial replies — `link.initial() ->
{url, path, at}` and `notify.initial() -> {payload, at}` — which is a schema bump on two returns and so
is not shipped. Until then the rule is followed to the limit of what a page can observe, and this
paragraph is the limit.

**What was closed is the third claim the page could not see at all.** The restored route (§4.8) is also
a destination, it is also delivered by a cold start, and the host used to apply it by loading it before
the page existed — so a page arbitrating two sources correctly could still be looking at a screen
chosen by neither. A launch destination in any of the three mailboxes now pre-empts that route; §4.8
states the rule and owns its log line. Two claims a page can order beats three it cannot.

The path is the URL's path (empty becomes `/`), query and fragment; the authority of
a custom link is an allowlisted host, not a route segment. At most 8 KiB UTF-8 per URL.
Reject malformed escapes, control characters, backslashes, encoded path separators,
dot segments, network-path references and `/_host` paths. Links are untrusted input:
they never invoke bridge methods, import tokens or grant authorization. The WebView
navigation lock and bridge nonce remain unchanged.

`onLink(handler?)` on the generated web client is installed after `connect()`. It
subscribes before calling `link.initial`, skips unsupported hosts, and returns an
unsubscribe function. A live event supersedes a pending initial reply. With no
handler it validates the local path again, calls `history.pushState` within the
current origin and dispatches `popstate`; a custom handler receives `{url,path,initial}`.
It never loads an external URL. Each page installs one subscription; SPA routers
can supply their own handler. Call `ready()` on every painted destination.

Android uses app_links with Flutter's deep-link handler disabled, a `singleTop`
activity, BROWSABLE/DEFAULT VIEW filters for custom schemes and `autoVerify=true`
HTTPS filters for App Links. `valence assetlinks --package <id> --fingerprints
<SHA256,...> --out <directory>` writes `.well-known/assetlinks.json`, using the
Android app-signing certificate (Play signing certificate for Play installs).
`valence aasa --app-id <TEAMID.bundle.id> --out <directory>` writes
`.well-known/apple-app-site-association` with `applinks` paths `*`. These generators
do not upload files or alter native registrations. Serve them over HTTPS without
redirects and with JSON content type. iOS additionally needs URL Types, associated
domains entitlements, and `FlutterDeepLinkingEnabled=false`; it is experimental
and untested. Custom schemes are interceptable by other apps; use verified HTTPS
links for sensitive flows and authenticate any action separately.

Deep-link regression rows: cold/warm links, startup deduplication and repeated taps; unlisted and
malformed links denied; query/hash retained; pending initial reply cannot overwrite
a live event or navigate after unsubscribe; generated delegations; association-file
validation; Android cold/warm intents and `pm verify-app-links`/`pm set-app-links`.

### 6.4 Remote push (schema 12, opt-in)

`ValencePush` owns the provider-neutral lifecycle and wire records in `valence`.
Its explicit `ValencePushTransport` exchanges `ValencePushMessage`, never Firebase
objects. `hasNotification` records the presence of a native notification envelope
(even when title/body are empty); it is used only for the data-only hint check and
is not a new bridge field. Wire signatures and reserved schema 12 stay unchanged.

`hasNotification` is a **required** argument of `ValencePushMessage`, with no default. `false` is the
permissive answer — it is the half of `isSyncHint` that lets a payload run a sync — and core no longer
derives it, because the transport is now the host's to supply. A default would mean a transport that
never considered the field turned every notification carrying `{"valence":"sync"}` into a background
sync. A transport states the fact; omitting it is a compile error rather than a silent fail-open.

Firebase dependencies live exclusively in the opt-in `valence_push` package:
FCM on Android, APNs through FCM on iOS (experimental and untested). A push host
adds that package, initializes Firebase and passes `createFirebasePush()` to
`Valence.open(push: ...)`. Existing unreleased push hosts replace `ValencePush()`
with that factory and import `package:valence_push/valence_push.dart`. Custom
transports implement the provider-neutral interface. Core-only hosts need no
Firebase dependency, config, initialization or native provider/service; omitting
an adapter keeps all `push.*` methods at `E_UNSUPPORTED`. Declaring bridge methods
or toggling a Dart flag cannot install a native SDK. The core example deliberately
omits the adapter package. Other host dependencies can still bring Firebase in;
audit the resolved graph and final binary, not just the schema.

Local notifications and badges remain core dependencies. Installing `valence_push`
adds Firebase even if no Dart code calls it: native auto-init is governed by the
host's project configuration and consent controls, separately from bridge opt-in.
Firebase's iOS 15.0 minimum applies to push hosts; iOS is experimental and untested.

| Method | Params | Returns |
|---|---|---|
| `push.token` | `{}` | `string?` (FCM registration token, also on iOS; null before APNs registration or when permission is not granted/provisional) |
| `push.permission` | `{request: bool?}` | `string`: `notDetermined`, `denied`, `authorized`, `provisional`; omitted/false only checks, true requests alert/badge/sound permission |
| `push.initial` | `{}` | `PushMessage?`, consumes the latest notification tap buffered before the page subscribes |

All methods/events have `since: 12`. App-owned `push.*` declarations through schema 11 retain their custom shapes and handlers; only declarations at `since: 12` or later opt into the runtime delegations. `PushMessage` is
`{id: string?, data: json, title: string?, body: string?, image: string?}`.
`push.received` and `push.tapped` carry `{message: PushMessage}`;
`push.tokenChanged` carries `{token: string}`. Subscribe before `push.initial`.
The first initial call switches taps to live delivery; later calls return null.
Received events are foreground-only and best effort. Token rotation is live;
call `push.token` again after resume/reconnect and update your authenticated backend.
Tokens identify installations, not users or authentication. Never log them.

Incoming payloads are untrusted display/data values, never scripts, URLs to load,
credentials, schemas, or bundle pointers. The bridge encodes them as JSON with the
existing U+2028/U+2029 escaping and rejects oversized event envelopes (256 KiB).
Success and error replies measure their JSON cap after separator escaping too.
An oversized error returns a bounded `E_TOO_LARGE` envelope, retaining only a
finite numeric correlation id (otherwise null), never echoing an oversized id.
Images are HTTPS metadata only; the Dart bridge never fetches them. Android's FCM
SDK displays a background notification image supplied in `android.notification.image`;
foreground messages reach the page for an in-app presentation. iOS rich images
require a Notification Service Extension using Firebase's extension helper and
`mutable-content: 1`; that setup and all iOS delivery remain untested.

A **data-only** message whose data is exactly `{"valence":"sync"}` requests the
normal lease-protected sync, using store-compiled config and the native token.
Foreground receipt calls the runtime's ordinary sync. The app's top-level,
`@pragma('vm:entry-point')` Firebase background callback calls
`ValencePush.handleBackground(data, hasNotification: ..., sync: ...)` with
`Valence.backgroundSync(valenceConfig)`. It initializes the binding/plugin
registrant, never opens the UI runtime, never closes SQLite, never activates a
bundle, and never acknowledges a trial. Extra fields, notification messages and
all other commands do nothing. Delivery is an OS best effort, subject to quotas,
force-stop and battery restrictions; a push is a hint, never a correctness gate.
Use Android high priority for a timely hint and APNs `content-available: 1`,
`apns-push-type: background`, `apns-priority: 5` on iOS. A busy lease is not success.

Native setup is a store release: Firebase project config, Android notification
permission, Google Play services; iOS APNs key, Push Notifications and Remote
notifications background capability with method swizzling enabled. No service
account key belongs in an app or bundle.

A notification message never runs a sync, so a server that wants a visible alert
and a sync sends two messages: the data-only hint above and a separate
notification. Pages register the token with their backend through `http.request`,
which attaches the bearer, and unlink it **before** `auth.setToken({token: null})`;
if that sign-out is refused with `E_PENDING`, they link it again. `has()` follows
the schema, not the installed adapter, so pages catch `E_UNSUPPORTED` on `push.*`.

Remote push (FCM) was built and run on Android, end to end. That covers
foreground, background, killed-process sync, notification taps and image
notifications. Token rotation has not been observed yet. iOS is experimental and untested.

## 7. Store-policy rules (enforced by `valence bundle` and the reviewer)

**The policy text** (retrieved 2026-10-14):

- **Apple Developer Program License Agreement, §3.3.1(B):**

  > "Interpreted code may be downloaded to an Application but only so long as such code: (a) does not change the primary purpose of the Application by providing features or functionality that are inconsistent with the intended and advertised purpose of the Application (b) does not bypass signing, sandbox, or other security features of the OS; and (c) for Applications distributed on the App Store, does not create a store or storefront for other Applications."

- **Google Play, Device and Network Abuse policy:**

  > "an app may not download executable code (such as dex, JAR, .so files) from a source other than Google Play. This restriction does not apply to code that runs in a virtual machine or an interpreter where either provides indirect access to Android APIs (such as JavaScript in a webview or browser)."

  The same policy also flags "a webview with added JavaScript Interface that loads untrusted web content".

**Rules:**

- **The bundle contains no native code.** `valence bundle` rejects these extensions in any path segment: `.so .dex .jar .apk .aab .ipa .dylib .framework .a .o .class .exe .dll`. `.wasm` is allowed because the webview's JS engine runs it, but the reviewer flags it.
- **OTA must not change the app's purpose.**
  - `baseline.storeRoutes` records the routes of the bundle last submitted with a store build.
  - `valence bundle` warns when a release adds a new top-level route. It recurses through SvelteKit `(group)` and `[[optional]]` directories and counts Astro and Next.js page files.
  - **A client-side-routed SPA has no routes directory,** so scanning finds only `/` and the check has nothing to compare. Declare the routes instead: `web.declaredRoutes: ["/", "/shelf"]` in `valence.config.json`. They go into the manifest and the baseline exactly like scanned ones.
    - Each entry is a **single-segment** top-level path starting with `/`; a trailing slash is stripped, so `/shelf/` and `/shelf` are one route. An **empty** array is refused: it claims nothing, and accepting it would silence the warning below by doing exactly the thing the warning is about. `["/"]` is how you claim a genuinely single-route app.
    - **Declared routes are unioned with a scan, never a replacement for it.** Adding them to a project whose routes directory does scan must not quietly switch the scan off, or the next directory someone adds goes unnoticed.
  - **`valence bundle` says so when the check can't work.** If nothing is declared and there is no routes directory to scan, the build warns that the check is **inactive**: an inactive guard that looks active is worse than no guard. If scanning *does* work and finds exactly one route, that is legitimate for a single-screen app, so the build asks for confirmation in different words rather than crying inactive.
  - **A declared list is a self-report.** Silence then means "the declared list has not changed", not "the app's routes have not changed". Scanning is the stronger signal; prefer it where the framework allows it.
  - New feature areas should go out with a store update.
- **The bridge is reachable only from our own pages.**
  - The main frame is locked to `http://127.0.0.1:<port>/` through `NavigationDelegate`; other URLs open externally through `url_launcher`.
  - **No off-origin subframes, ever.** A `JavaScriptChannel` can't tell which frame a message came from, so embeds (video, payments) open externally or in a separate WebView without the channel.
  - The nonce check (§3) applies to every message.
  - The CSP header comes from the signed manifest.
- **No third-party mini apps.** If the app ever hosts other developers' bundles, Apple guidelines 4.7.1 to 4.7.5 apply: Apple's permission for native APIs, a content index and age gating. That is out of scope.
- **First launch never blocks on a download.** Guideline 4.2.3(ii) is satisfied by the built-in bundle plus the seed.
- **Audit the SDKs in the actual binary.** Firebase is an opt-in native dependency through `valence_push` (section 6.4); `valence` alone does not depend on it. Local notifications and badges still ship with core. A host adding the push package must review Firebase's native auto-init/consent settings and disclose its SDKs and actual collection as required by the stores. Omitting `push.*`, passing no adapter or setting a Dart flag to false does not remove installed native SDKs. Other app dependencies may also include Firebase; verify the resolved graph and merged binary.

---

### 7.1 Mechanical diagnostics

- `data.getMany({bucket, keys: string[]}) -> Row[]` is a built-in at `since: 3`. It reads the active bundle's schema, returns live rows in first-requested-key order, omits missing keys and tombstones, and deduplicates keys. Empty input returns an empty list. More than 500 input keys fails with `E_PARAMS`; keys are bound SQL parameters, never SQL text. One batch crosses the bridge once, rather than paying a separate WebView round trip per key (about 15 ms in the test-app emulator measurement; not a performance guarantee).
- `sync.status() -> {pending: int, lastSyncedAt: int?, offline: bool}` is a built-in at `since: 3`, with no network side effect. `pending` counts outbox operations, including deletes and repeated edits. `lastSyncedAt` is the epoch-millisecond time of the last successful **unscoped** sync, persisted in reserved host prefs, or null before one. `offline` describes the last attempted run's transport failure, not current connectivity; it is false before an attempt. Busy runs do not overwrite these observations. A scoped run cannot advance the global timestamp. `SyncResult.pending` is an optional nullable `int?` (§4.3), reporting remaining operations at return time, including busy/offline/no-server results.
  - Schema 15 adds nullable SyncStatus.reason for the last completed ordinary attempt, scoped runs included. Older schemas omit it; apps needing an explicit authenticated-bucket receipt still persist their own outcome. See "Schema 15 returned-field additions" in §4.
- `ota.channel` defaults to `production` and must match `[A-Za-z0-9_-]+`. Codegen emits `valenceOtaChannel` and wires it into `valenceConfig.channel`; the updater follows that channel. Bundles remain channel-neutral. Changing a compiled host's channel needs a host build.
- OTA `requires.bridge` defaults to `baseline.storeSchema.version`, falling back to the local schema version before any store baseline. Built-in and store builds default to the local schema version. An explicit `--requires-bridge` still wins. Building below the local version names the methods and events needing `has()` guards, and what each does on the older host; it does not make unguarded calls safe.
- `seedSchemas: {bucket: int[]}` optionally declares additional read-only schemas the project may seed. Current `data` schemas are implicitly declared. `seed --from` accepts legacy `<bucket>.json` and `<bucket>.v<N>.json` files with `{schema, rows}`. A versioned filename must match its payload; every pair must be declared, duplicates fail atomically, and multiple schemas coexist. Missing **current pairs** warn even if an older pair was seeded. Writable buckets remain schema 1 and cannot be declared in `seedSchemas`.
- Codegen emits an opt-in `BridgeHandlersDefaults` mixin implementing every handler with `E_UNSUPPORTED`. Use it for test doubles or partial hosts; production hosts should extend `ValenceBuiltins` and explicitly implement their own methods. A defaults mixin must not mask the built-in implementations.
- `node valence/valence.mjs doctor [--tests]` runs mechanical diagnostics without an AI session. It checks config, codegen freshness, built-in signature/files/host bridge/data compatibility, current seed coverage, baseline and stack report presence, declared `nativeValue` (at least two distinct §6 capabilities from `offline`, `notifications`, `widget`, `share`, `haptics`, `biometric`, `links`), Android core library desugaring in the host's app-module Gradle file, the Android build floor (`compileSdk` 37, AGP 9.1.1, Gradle 9.3.1; §6.1), `INTERNET` in the main Android manifest (§6.1), the bundle assets declared in the host's `pubspec.yaml` (`builtin/`, `builtin/files/` and, with a seed, `seed.db`; a `FAIL` once a built-in bundle exists), `applicationId` equal to `appId` (a mismatch is a `FAIL`: the §2.5 update screen and `app.openStore` open a Play listing keyed on `appId`), resolved Flutter dependencies, and app test-matrix evidence. Rows are `PASS`, `WARN` (missing or unexecuted evidence), or `FAIL` (a check ran and failed); any failure exits nonzero. Missing evidence never passes. `nativeValue` is a declaration, not proof of device behavior. `.valence/test-matrix.json` maps stable layer IDs `bridge`, `loopback`, `updater`, `store-sync`, `integration` to app-relative Flutter `test/` or `integration_test/` files; doctor lists every ID. An empty array declares that the app owns no wiring at that layer and the package suite covers it; it stays `WARN`, never `PASS`. `--tests` executes mapped unit tests; integration rows stay WARN and need a separate device run. File mappings are evidence pointers, not proof that assertions cover the contract. Doctor does not certify store approval or emulator behavior.
- On Windows, doctor first probes `where.exe flutter.bat`. If that completes without finding a launcher, or fails without a timeout or signal, a separate Node child scans PATH entries for `flutter.bat` and `flutter.exe`, normalising slashes and surrounding quotes. Both discovery children use the configured timeout. A resolved launcher is invoked by its full path; a failed or timed-out scan stays FAIL, and absence is reported only after a completed no-match. Discovery does not depend on PATHEXT.
- The wizard recognises SvelteKit `version.name` in `sveltekit({...})` in `vite.config.ts/js` as well as `kit.version.name` in older `svelte.config.js`; its missing-label warning names both locations. Build assets must resolve from the origin root: SvelteKit uses `paths: { base: '', relative: false }` in the same options object, with `paths.assets` unset. Its SPA fallback already emits absolute paths regardless of `relative`.
- **Doctor narrates itself, and a killed command is not a failing check.** Every check streams a `running <name>` line before it starts and a `<status> <name> (<ms> ms) <detail>` line when it finishes, on **stderr**, so stdout stays exactly one JSON document for a wrapper to parse; each returned row carries its elapsed milliseconds as a fourth element after `[status, name, detail]`. The point is attribution under a kill: a wrapper that stops doctor on its own timeout keeps every completed row **and** the name of the check that was still running, which is the single line the stream exists to leave behind (a 25,962-file checkout timed out at 300 s with empty stdout and no phase attributable at all). Every child command doctor spawns — `flutter test` per mapped layer, `flutter pub deps --json`, and the Git private-key scan — is bounded at **180 s by default, and `doctor --timeout <seconds>` moves that bound**, and a command killed by it is reported as a timeout naming the bound that was in effect, stating that **no assertion ran**, and carrying its own fix: rerun the command yourself, or raise the budget. The flag takes an integer in **[1, 3600]**: `0` is rejected because it is `spawnSync`'s "no timeout", which is the unattributable hang this paragraph exists to prevent, and the hour ceiling rejects a budget handed over in milliseconds, which would leave a CI job hanging for weeks. The budget is per child command, not for the run; the stream's first line is `child budget <n>s`, so a saved capture can explain its own timeout rows; and **both entry points reject an out-of-range value before the first check runs or streams** — a run that is going to refuse its own flag must not first spend three minutes establishing something it then discards (on a long-lived checkout, a 180 s private-key scan produced `FAIL` rows that ran no assertion and so said nothing about the app). A timeout row must never read as a failed test, and a private-key scan that did not finish must never read as "no key found". Those rows are still `FAIL` and still exit nonzero — doctor could not establish what it claims to establish — but the detail says which of the two happened. Doctor runs one child command at a time; a second concurrent Flutter command in the same checkout is the usual cause of the bound being reached.
  - **A row that reports a child command failing says what the child said**. "`flutter test` failed for bridge" on its own names a failure and withholds the only thing that explains it: a developer who reads it, runs `flutter test` by hand and gets twelve passes has nothing left to reconcile the two with. The row now carries the **exit status** — `none` when a signal killed it instead — and the **last 8 non-empty lines** of the child's combined output, each clipped at 200 characters, joined with ` | `. One line, because a doctor row *is* one line: the formatter keeps the message's first line and appends the fix, so a tail joined with newlines arrives as the word "said:" and nothing after it. Nothing is written to disk; the remedy for the whole output is still to run the command. `flutter pub deps --json` is treated the same way. This is the child's own output and doctor adds no secret of its own to it: key material is never read on this path, and the private-key scan reports counts and paths rather than contents.

### 6.5 Built-in local notifications (schema 11)

Pre-schema-11 custom notify.* and badge.* declarations remain app-owned; codegen preserves their shipped signatures and abstract handlers. Only declarations with since >= 11 use the built-ins below. A built-in name declared *below* its reserved `since` **at the built-in's own signature** is refused by codegen, naming the number to use (§4.2): below the floor the delegation is not generated, so the host stops compiling and an app that writes the handler itself has silently reimplemented a built-in. **The reserved number is a floor, never the number to write**: a name new since the store build also needs `since` above that baseline (§4.1), so for an app already past the reserved number the two differ and **both refusals name the number to declare — `max(reserved, baseline + 1)` — beside the reserved minimum.** Documentation that prints a reserved number as a literal causes exactly this: taken at face value by an app past it, the refusal that follows reads like "the package has not shipped this yet", which is the one reading that leads to writing a native implementation of something the package already has. A declaration with a different signature is the app's own method and is preserved, which is what this paragraph has always promised. The signature comparison covers the **return** as well as the params, so a built-in that takes none — `notify.pending` — is still told apart from an app's own method by what it returns.

**A name codegen does not recognise in one of the package's own areas warns.** The same abstract handler
appears for two different causes: a method the app genuinely owns, and a built-in shipped *after* the
vendored generator — and codegen cannot distinguish them, because to a stale copy a real built-in is
simply an unknown name that happens to start with `notify.`. It can say so, because it holds the table
that decides app-owned versus delegated: a method whose area appears in that table but whose name does
not gets a warning on `codegen` and a `WARN` on the `generated code` row of `doctor`, naming
`create-valence update`. A warning rather than a refusal, because §6.5's promise to preserve an app-owned
`notify.daily` is the one it would break. For the same reason, a built-in's structured return that the
app declares with a field this generator has no entry for names that field and the same command: a
documented optional addition (rule 5) read from docs newer than the generator produces exactly that.

**And the version number alone cannot answer "is my copy current?".** `VALENCE_VERSION` names a
*release*, so two copies of the CLI that generate different code can report the same string: a vendored
`valence/valence.mjs` against a newer published one, or two pre-release snapshots. So `valence version
--build` appends a digest of the CLI file (`0.5.0-beta.0+build.<12 hex>`) and `doctor` opens with a
`CLI build` row carrying the same pair and the path it read. Plain `valence version` stays exactly one
machine-readable line, because scripts compare it. The digest is a *flag*, never a gate: nothing signs,
verifies or refuses on it, and the remedy it points at is `create-valence update`.

**The digest identifies the CLI and nothing else, so it is not snapshot identity**. It is a
`sha256` of `valence.mjs`, and a snapshot is six files: `contracts.md` and `SKILL.md` can be rewritten
while the generator is byte-identical, which is exactly what happened on the day §4.8 changed what the
host does on every cold start — an unchanged `c0134aa39396` beside 86 changed lines of this file, on a
repo whose handoff had made `version --build` the first command of the day. **What answers "did the spec
move?" is `update`, which now names every file it refreshed** and marks `contracts.md` and `SKILL.md` as
the normative ones; `.installed.json` holds the per-file hashes it compared. A digest over all six was
the other candidate and is not what shipped: `version` resolves no project, so it would have had to
become root-dependent to find the installed snapshot at all, and the number would then stop answering
the question it exists for — which generator produced this code.

**`update` is only half a snapshot, and it says which half it could not install**. It refreshes
the vendored generator and regenerates against it, but it cannot install `@getvalence/bridge` — the
dependency is declared, not installed, because running a package manager from inside an `npx` wizard is
slow, needs the network and fights whatever install the developer is about to run. So a clean `update`
could hand back a `bridge.g.ts` importing a name the installed build has never exported, and the first
`tsc` names the *generated* file, which is the innocent party. **The check compares exported names, not
versions:** the two artifacts are version-locked in principle, so the mismatch that actually happens is
a rebuilt package at an unchanged version, which no range can see — a pinned snapshot in a test setup, a
stale lockfile against a caret range in a real one. Every name the generated TS takes from the package
is looked up in the installed build's published declarations; anything missing is a `web bridge` warning
naming those names and the install command. Silent when the package is not installed at all, because
codegen does not depend on the install having happened and `update` already prints that command. Names
only, so a changed *shape* at an unchanged name still reaches `tsc`; a resolver here would mean parsing
TypeScript inside a zero-dependency wizard.

Native hosts opt in with compiled `notifications.enabled: true` and a bundled Android drawable
`notifications.icon` (default `ic_stat_valence`). Disabled hosts return `E_UNSUPPORTED` for this group.
Initialization never requests permission and never changes bundle activation, trials or sync.

A host that cannot post a notification is still an app. If the native service refuses to start,
`Valence.open` logs the native code and the reason and keeps going with notifications unavailable:
`notify.permission` is false, `notify.schedule` reports `blocked`, `notify.pending` and
`notify.pendingIds` are empty,
`notify.cancel` and `notify.channel` are no-ops, `badge.set` is false, and parameter validation still
runs so a page cannot tell the service is absent from an accepted call. The service is never
initialized twice, and nothing else in the host is affected. The common cause is Android's release
resource shrinker: the icon is named only as a string in `valence.config.json`, so nothing references
the drawable and `res/raw/keep.xml` must name it (`tools:keep="@drawable/<icon>"`). `doctor` fails
when the drawable is absent or unkept, because every check that runs on a debug build passes without
it and the first thing to fail would be the store build, on a device.

- `notify.permission({request?: bool}) -> bool` passively checks authorization unless explicitly asked
  to request it. Android exact-alarm access is a separate OS setting; this call does not request it.
- `notify.schedule({id: int, title: string, body?: string, at: int, channel?: string, exact?: bool,
  payload?: string, image?: string, actions?: string[], group?: string}) -> {id: int, timing: string}`.
  `at` is a future Unix epoch millisecond instant, at most 366 days ahead; these are one-shot absolute
  reminders, unaffected by device timezone changes. Daily local-time windows must be recalculated by
  the app when its time zone or user settings change. No implicit recurrence or timezone lookup.
  `timing` is `exact`, `inexact`, `system` (iOS controls delivery), or `blocked` (permission denied;
  nothing enqueued). Android defaults to inexact; an exact request falls back honestly when access is
  absent or is revoked during scheduling. Acceptance is not proof of delivery; Doze, channel settings
  and manufacturer restrictions can still delay or suppress it. **`timing` describes that one request**,
  and exact access can be granted or revoked between two of them with no page reload in between — so a
  "may be late" warning derived from one result and held in page-level state outlives the condition it
  describes, and the user who then grants access is still told their reminders are inexact. Scope it to
  the scheduling call that produced it.
- IDs are app-wide integers 0..2147483647; scheduling the same ID replaces it. At most 64 pending
  requests; replacement at the cap is allowed. Coordinate ID ranges with app-owned plugin use.
  Title/body/payload UTF-8 limits are 256/4096/4096 bytes. `image` is base64 PNG or JPEG only, at most
  96 KiB decoded and 1024 pixels per side, checked before a bounded pixel decode; corrupt pixel data
  is refused before scheduling, rather than silently omitting the image. No URL or page-supplied file
  path is accepted. iOS attachments are written only to a host-owned private directory. Images are
  optional, not downloaded. Actions are up to three unique compiled IDs `open`, `done`, `snooze` with
  those English labels. Each opens the UI, including on iOS; reply inputs are not supported yet.
- `notify.cancel({id}) -> void` cancels that pending/displayed notification only, never all others.
  `notify.pending() -> {id, title?, body?, payload?}[]` asks the native scheduler, not an app-maintained
  shadow list. Re-arm by ID difference; do not cancel a displayed notification simply to refill a window.
  `notify.pendingIds() -> int[]` (**schema 16**) is the same snapshot with the IDs and nothing else, and
  is what the re-arm needs: a full queue at the field limits above is over the §4.2 reply cap, so
  `notify.pending` answers `E_TOO_LARGE` on precisely the apps that schedule the most. Gate it with
  `has('notify.pendingIds')`, and read `notify.pending` only when the titles or payloads are wanted and
  the queue is known to be small. The new built-in delegates only at `since >= 16`, its reserved
  capability revision. For a new declaration, §4.1 also requires `since` above the shipped store
  schema: use at least `max(16, baseline + 1)` and raise the app schema `version` to at least that
  value. A store schema already at 16 without this method therefore needs 17 or higher; preserve
  an already-shipped declaration unchanged. Each call reads one native queue snapshot; two calls
  may observe different snapshots. It never mutates the queue, and returns an empty list on an unavailable service; a
  disabled host returns `E_UNSUPPORTED`.
- `notify.channels.set({id, name, importance?: string, sound?: string, group?: string,
  groupName?: string}) -> void` creates Android channels and optional channel groups. Importance is
  `min`, `low`, `default`, `high` or `max`; sound omitted means default, empty means silent, otherwise
  a bundled raw resource name. IDs/resource names are bounded ASCII identifiers, never paths. Existing
  channel sound/importance remains controlled by Android and the user: use a new ID for a new policy.
  The default channel is `valence_reminders`. Notification `group` groups tray entries separately.
- `notify.tapped` and `notify.action` carry `{id: int, payload?: string, action?: string}`. Payloads
  are untrusted data, never evaluated or navigated to. `notify.initial() -> json?` consumes the cold-start
  response once. Cold responses are available only there; warm callbacks emit the respective event.
  On Android the launch intent can also reach the plugin's live callback, so the host drops the first
  live response equal to the launch response (same `id`, `payload` and `action`), once: a cold tap reaches
  the page through `notify.initial` only.
  Action categories are compiled into the host. Call `notify.initial` after subscribing to warm events.
  Codegen records only the notification events the runtime may emit in `hostNotificationEventFields`,
  wired through `valenceConfig`, with only the fields a validated response carries (`id`, `payload`,
  `action`). The scheduler automatically emits only those events and fields. An event qualifies at
  `since >= 11` with `id` declared `int` **and every response field it declares typed to hold what the
  response fills**: `id` is `int`, `payload` is `string` or `string?`, and `action` is `string?` on
  `notify.tapped` — which is the event chosen precisely *because* the action is null — or either width on
  `notify.action`. Anything else stays app-owned, even when its methods delegate scheduling to the native
  service, so no integer ID is sent over a frozen string-ID event and no String goes out over a field the
  app declared as a number.
  Disqualification is a **codegen warning, never a refusal**: events are not shape-checked by
  `assertBuiltinShapes`, so a since-11 declaration carrying an extra field or a required `payload` has
  always generated, and §4.1 refuses changing a shipped event — a refusal would leave such an app
  nothing but `--rebaseline`, and would be the §6.5 stale-tooling trap again for a field a later runtime
  adds. A declared field the response does not carry is omitted from the emitted event, not sent as null,
  and warned about. The runtime also logs once per event name when a tap arrives for an app-owned event
  with no adapter, because `has()` answers from the app's schema and stays true either way, so a page
  would subscribe and silently receive nothing.
  A host may pass `notificationEventAdapter` to `Valence.open`: it receives the validated response
  map (`id`, application `payload`, nullable `action`) and returns a generated `BridgeEvents` script,
  or null to drop it. It replaces automatic warm emission and uses the same bounded startup queue.
  Cold responses remain consume-once through `valence.notifications.initial()` and never emit
  automatically; the app applies the same conversion explicitly in its cold replay/accessor.
  Preserve application IDs inside the application's payload; a hashed scheduler ID is not reversible.
  Never reinitialize the shared notification plugin to adapt a callback. The adapter sees only
  responses that pass the existing envelope, size, ID and compiled-action checks. It must validate
  its own domain payload; exceptions are logged by type only — never the message, which can quote the
  payload — and the event is dropped. **Its result is checked structurally before it reaches the page:**
  the script must be something `eventScript` could have produced (the `window.__valence` prefix, and
  arguments that decode as `[string, payload]`), or it is dropped with a log naming `BridgeEvents`.
  Every generated builder passes; a hand-concatenated payload carrying a quote or a brace does not.
  Guidance alone is not enough here, because unlike `Valence.emit` this callback runs on every tap, on
  data a bundle wrote and a later bundle reads.
- `badge.set({n: int}) -> bool`, `badge.clear() -> bool` report whether a supported platform accepted
  the request, not whether the launcher visibly changed. `n` is 0..9999. Android badges are best effort
  and may require vendor permissions and an active notification; iOS requires badge authorization.

Android hosts must enable core library desugaring, compile against SDK 37 with AGP 9.1.1+ and Gradle 9.3.1+
(§6.1), keep notification drawable/raw resources in release
builds with `res/raw/keep.xml` (a requirement, not a tip: `doctor` fails without it), and declare
POST_NOTIFICATIONS, RECEIVE_BOOT_COMPLETED, ScheduledNotificationReceiver,
ScheduledNotificationBootReceiver (BOOT_COMPLETED, MY_PACKAGE_REPLACED and vendor quick boot actions)
and ActionBroadcastReceiver. Exact scheduling optionally uses SCHEDULE_EXACT_ALARM, never
USE_EXACT_ALARM by default. iOS installs the UNUserNotificationCenter delegate. No background
notification callback runs UI activation. iOS code paths are experimental and untested.

## 8. Test matrix (minimum; all must pass before "done")

Lease diagnostics (§5.6): `sync.status` names the holder's kind and its age in milliseconds while a
lease is held and reports both null when it is free; the kind comes off the **row**, so a driver of one
kind reads another's correctly; a lease this host would take over — expired, at least the TTL ahead,
or left by a foreign pid — reports free rather than naming a holder the next run displaces, while a row
**this process wrote that reads as future-dated is refused rather than taken over, reports an age of
zero rather than a negative one, and is still freed once it is ahead by more than the TTL, with the
displaced row's log line naming the magnitude and its direction**; a held row recording no
kind reports `"unknown"`, not free; a refused run logs `holder=`, `heldForMs=` and its own `refused=`
kind; **the reported age is the holder's, so a renewal advances the TTL without resetting it and two
reads during one hold never decrease** — with a row whose take-time the clock has moved past
reporting the row's age rather than a negative one, and a renewal by a driver that never acquired dating
the age from itself; taking and releasing the lease are logged by the primitives, with a real
`heldForMs` that matches what a refusal reported, so the three
paths that acquire outside a full run are bracketed too, and a release by a driver that never took it
says nothing; **every** displaced row is named with which takeover case it was, and an empty row is not;
a throwing log sink cannot leak the lease it is tracing; and a background run brackets itself with
`entered`/`left` and records its kind, `push` included. Codegen side: both fields are optional returned
fields, emitted only when declared, independently of each other, and refused if declared non-nullable.
Covered in `sync_test.dart`, `runtime_test.dart` and `valence.test.mjs`.

§5.3 row shape: **a pulled row with a negative `u` writes nothing and makes the run incomplete, tested on
the *static* path** — the incremental path refuses it through the ascending-order check instead, so a test
there would pass with the decoder's bound removed and would be a test that cannot fail. Both `-1` and
`-2` are covered, because those are the two numbers §5.5.1 gives a page to recognise its own rows by.
**On a device:** one launch of the example app prints the take / refuse / release triple with real
durations, and the two runs colliding on a reconnect are **both** `foreground` — which is the evidence
for the trigger-class limit above. **No device row for a leak.** The diagnostics exist so that the *next*
reproduction on a real phone can be read; nothing in `flutter test` or on the emulator
reproduces a WorkManager cancellation, and this change deliberately alters no lease timing, so there is
nothing about a leak for a test to assert.

Cache grants (§5.5.1): compiled cache grants default-deny, unknown/writable/dot-key denials,
store-upgrade grant revocation preserving server rows and outbox,
strict nonce and parameter dispatch, UTF-8 size cap and previous-value retention;
mixed-source reads/count/key pagination and deduplication; pull/tombstone/seed
precedence; no outbox/cursor/freshness/activation readiness; durable offline read;
schema isolation and cache-only GC; account adoption/refresh/refused switch,
switch/sign-out clearing and in-flight/transition write barriers, **with the switch's
`sync.changed` buckets read from the emitted script and a synced read-only row surviving
beneath the overlay that goes**; **a given-up trial dropping every overlay on each of the
two strikes while its server rows, cursor and outbox survive**; v1/v2 database
migration preserves rows and pending writes; **`doctor`'s `REST cache` row naming the
granted buckets and the ceiling Valence does not have, passing with a grant and without one and
and failing for a library caller handed an invalid grant, which the CLI itself refuses at
config load before any row exists — there is no test for a row-count or total-bytes limit because there
is none to test**. Covered in `cache_test.dart`,
`updater_test.dart`, `runtime_test.dart`, CLI generated-Dart tests and the example wiring test.

Renderer loss (§3): a `webContentProcessTerminated` resource error reloads the **same** manifest at
the route the page was on, counts no trial failure, and leaves the §2.4 trial serving — including the
case where the ready timer for the dead page would otherwise have timed out and spent a strike. A
content process that keeps dying stops being reloaded after three recoveries, says so in the log,
replaces the WebView with the error view and **clears `serving` on disk** while keeping `trial`, so the
next UI start retries the release instead of spending step 2's strike on a device that ran out of
memory. A resume whose rebind reclaims the same port reloads the page when none is loaded, because a
suspend can take the socket and the content process together. Android's inability to reach any of this
is a **tripwire, not a behaviour test**:
the suite fails if `webview_flutter_android` ever exposes a renderer-gone callback, because that is the
day the Android handler must be written and §3's limitation dropped. No device row: the kill happens in
the WebView's own process with no Dart frame in between, so nothing in `flutter test` or on the emulator
can observe the host's side of it.

Method retirement (§4.1): a `"retired": true` method keeps its name, `since`, params and return type in
the schema, in `METHOD_SINCE` and in the `BridgeHandlers` interface, is answered concretely by the
generated `ValenceBuiltins` with `E_UNSUPPORTED` behind unchanged strict decoding, is marked
`@deprecated` on its `Methods` entry — a label, not a call-site diagnostic — and stops producing the
stale-tooling warning. Retiring and un-retiring a method a store build shipped both pass the additive
guard while a real change to it stays refused; a core method, a built-in and a plugin method are each refused by name, and a non-`true` value is
refused as a typo, as is `retired` on an event, which has no handler to retire. Doctor's `oldest servable bundle` row **passes with** the lowest `requires.bridge`
across the built-in bundle and every local release — the published floor is not subtracted, because it
binds only a device that has committed a bundle carrying it — and says that
only releases on this machine are visible. For each retired method it searches every servable bundle's
files, discounting the `METHOD_SINCE` declaration table `codegen` puts in all of them in either quote
style, and either reports no reference and names the limits of a text search or measures the references
against the published floor: **WARN** with no floor at all and **WARN** with a count when any referencing
bundle is at or above it, both naming the seq to publish a floor above, and **PASS** with the
never-committed-the-floor residue stated when every referencing bundle is below it; a file it cannot read leaves absence unestablished and is
reported too. **A mapped test that no longer exists** is named as a missing mapping with the prune to
make, not as a filesystem errno — the commonest way to get there is the retirement that made the test
deletable, and nothing prunes `.valence/test-matrix.json` for you. A release recorded in `baseline.lastSeq` whose manifest is not
on disk (dist-ota is gitignored) makes the row WARN naming that seq instead of answering from the
built-in bundle alone. A `--store` build prints a retirement or un-retirement in what it recorded, since
the additive guard is deliberately blind to the key. The retired handler is compiled and dispatched in the
generated-Dart suite.

Notification event compatibility (§6.5): a frozen pre-11 string-ID event survives codegen/check with
its baseline unchanged and no automatic built-in emission. An event qualifies for automatic emission only
at since 11+ with an `int` id **and no response field typed to something the response cannot fill** — a
`payload: int`, an `action: bool`, or a non-nullable `action` on `notify.tapped` each disqualify, while
the same `action: string` on `notify.action` qualifies. A string id, a wrongly typed known field, an extra
declared field and a required `payload` each **generate with a warning rather than being refused**, the
warning names the declared type beside the one the response fills, the extra field is omitted from the
emitted event, and the disqualified event is absent from `hostNotificationEventFields`. A pre-11 declaration warns
naming `notificationEventAdapter`. Compile the documented legacy adapter against real generated code.
Exercise warm/cold conversion, consume-once cold access without double emission, the newest-16 startup
queue, invalid responses rejected before adaptation, adapter failure dropping the event while logging
the exception type and no payload contents, **an adapter result that is not a generated event script
dropped with a log while the builder's own output passes**, and a tap for an app-owned event with no
adapter logged once per event name rather than once per tap. The Dart default event table is one
constant, so `ValenceConfig`'s default cannot drift from it. Existing scheduler security checks hold.

Startup diagnostics (§5.1.1): startup reports ordered phases and monotonic elapsed times,
failure names the active phase and preserves the original error; completion does not
bind a server or imply page readiness. Held database futures produce named waits
without timeout, concurrent operations have distinct ids, completion/error cancels
timers, exception identity/trace survives, diagnostic sink failure cannot change the
operation result, and logs omit private arguments. Exercise store reads, prefs,
transactions, sync status/lease and a held database open through their real wrappers.

Plugin requirements: generated requirements include event-only fragment namespaces and every plugin
method; constructing real generated handlers without their plugin throws before
dispatch; an installed namespace missing a declared method is rejected; extra native
methods remain unreachable, nonce/strict decoding still precede invocation, and
legacy direct registry users retain their API. Doctor reports configured requirements
as WARN rather than claiming native registration ran. Validate matching plugin
construction and invocation in the example host.

Task state restoration (§4.8): bounded multibyte JSON, null clearing, strict nonce/params delegation, task
snapshot restore and fresh-task reset, same-bundle and native-account isolation (including stale OS snapshots and in-flight route captures), refresh/adoption retention, hostile restored
routes (including encoded /_host/), rotated loopback port, unchanged trial checks;
**a replacement envelope handed to a running scope is refused unless its account fingerprint and seq
match the ones startup checked — after an account switch, after an update, and with no account bound —
while a matching one still restores**;
**a launch destination pre-empts the restored route and keeps the draft** — a pending link in the
mailbox and a tapped notification captured by `Valence.open` each take the host to `/` with
`state.restore()` still answering, with the log line naming the source and the mailbox left unconsumed,
a reload after the pre-emption going to `/` and not to the route that was dropped, and a start carrying
no launch tap restoring its route unchanged; **a restored task does not replay a launch it already delivered** —
the drained launch link, notification tap and push tap are fingerprinted into the envelope (hashes only, capped at 8, kept
across a seq or account change, a malformed list refusing the envelope), the same launch in the next
process is dropped with its log line while the route and draft restore with no pre-emption, a
different link or tap in that process is still delivered and still pre-empts, a stream link and a push tap
that resumed the process are never discarded, and an envelope with no record keeps the old behaviour. The decision is asserted at the host's own
`prepareRestoration` call, not through a widget-tree restart, because a restart in one process is not
the launch under test: `ValenceApp.dispose` closes the link mailbox that a cold start refills before its
first frame. The cold start itself is the device row below;
Android Home → am kill → retained-task reopen restores path/query/hash and blob,
force-stop and explicit task removal start fresh, **and returning from that kill by a launch intent
instead — a deep link, or a tapped reminder in an app that schedules one — opens `/` with the draft
intact and the pre-emption line in the log, while the same kill without an intent restores its route**;
**after a cold start from a deep link, Home → am kill → launcher reopen returns `null` from
`link.initial`** (the Android 12 run of 2026-11-28 found it replayed on 0.5.0-beta.0; on 2026-11-29 the fix passed on Android 12: the delivered link dropped with its log line twice, a new link into the restored task delivered once, the saved route and draft restored with no pre-emption, and a fresh start empty). The push half passed on 2026-12-06 on an API 37 emulator with real FCM sends: a tap that started a new task reached the page once, and after Home, a background kill and a launcher reopen `getInitialMessage()` returned the same message again and the host dropped it with its log line.
The link half is exercised on the device by `packages/valence/example`; an app with a scheduled reminder
owns the notification half.

Permissions (§4.9): unknown/unconfigured kinds and background/queued requests are
denied before platform access; all five statuses and provisional normalization;
legacy/modern Android photos and Bluetooth mappings; serialized dialogs recover
after errors; resume emits changed kinds only, tolerates an individual failure and
does not prompt; generated dispatch retains nonce and strict parameter checks.

Notifications: disabled group denial; no implicit permission prompt; passive/requested permissions; exact denial
and revocation downgrade; permission refusal schedules nothing; native pending/replacement/cap/cancel;
bounded text/actions/images including dimension, magic, malformed base64 and path attacks; channel
policy validation; callback escaping, malformed/foreign response rejection and consuming cold initial;
badge support/failure; generated strict dispatch/nonce/older-host guards. Android integration: reminder
actually posts with reported timing, warm tap/action and cold tap, image, cancellation, channel creation,
clock-change and reboot persistence. No iOS verification is implied by unit or Android tests.

**Mechanical doctor.** Both CLI entry points use the same diagnostics. Every FAIL includes a `Fix:` line and exits nonzero, without rewriting files. Compare schema and generated host bridge versions; validate the recorded store schema; verify local OTA manifests and their files before comparing `requires.bridge` with the recorded store version. An OTA above that version is FAIL: rebuild with the store bridge floor and guard newer calls, or ship the new host first. Missing store evidence is WARN; historical OTA artifacts are checked too, so archive obsolete local releases outside `dist-ota` before rerunning. `host.database` is a plain file name (default `valence.db`), never a path: fail on separators, traversal or an invalid filename, and report `<appSupport>/<name>` with a WARN that actual installed location and legacy adoption need a device check. Never open or move a user's database from doctor. Inspect Git's tracked and untracked, non-ignored files for PEM private-key headers; fail without printing key material, including when the configured signing-key directory resolves inside Git through a link. Git unavailable is WARN, not PASS. Ignored files are outside this scan; this is a working-tree check, not a Git-history secret audit. Validate `web.connect` as HTTP(S) URLs without credentials, whitespace or CSP source syntax; paths remain supported and normalize to origins. Validate `http.origins` separately as exact HTTP(S) origins; browser CSP permission never grants native token access. The doctor checks do not add bridge methods or change package versions.

Batch read and sync status regression rows: batch reads preserve requested order, deduplicate, isolate bucket/schema, omit tombstones, bind hostile keys, and reject over-limit input; sync status counts deletes and survives reopen, preserves observations on busy and errors, timestamps only successful unscoped runs; generated defaults dispatch as `E_UNSUPPORTED`; old schemas still generate without grown fields; channel validation and beta pointer URL; store-baseline OTA default with explicit and built-in overrides; multi-schema seed declaration/duplicate/atomicity/current-coverage checks; doctor reports missing evidence as WARN and real failures as FAIL. Doctor regressions cover bridge drift, malformed baselines, signed but incompatible OTA, bad signatures, database paths, Git key discovery (including untracked files and linked directories), unavailable Git, and invalid browser/native origins.

| Layer | Tests |
|---|---|
| Deep-link registration (`valence.test.mjs`) | `doctor`'s `deep links` row passes with neither origins nor manifest; warns when origins are declared and the manifest is absent; **fails for a declared origin no `VIEW` intent filter serves, including a filter registering the same scheme on another host**; passes once a filter serves it; treats every scheme in a filter as combining with every host in that filter, and a scheme with no host as matching every host; **warns for a registered scheme/host the allowlist does not declare**; passes over a Gradle placeholder; and passes for a canonical HTTPS origin whose filter names the default port |
| Legacy link migration (`valence.test.mjs`) | A recorded schema-3 app's since-2 `link.initial(): string?` and custom `link.opened` survive codegen/check and a repeated store bundle without rewriting the baseline; removal, return/since changes and event payload changes remain refused. Schema-9 `Link?` delegates; a modern shape below 9 without a baseline and a redefined shape at 9 are refused. |
| reference HTTP config (§4.5) | example source and generated config grant cleartext only to loopback; off-device hosts and wrong loopback ports denied before token lookup; release-device probe with a synthetic bearer distinguishes transport policy from origin permission |
| seed completion (runtime, §5.2) | marker-only lock retries do not repeat imports; exhaustion retains rows and retries next launch without replacing newer synced rows; non-lock errors are not retried; row-import failure never stamps completion; failed upgrade retains the old marker; matching completion skips import; build, asset-length and missing-file changes trigger import |
| `doctor` progress and timeouts (`valence.test.mjs`) | a failing child command's row carries its exit status and the tail of what the child said, bounded to 8 lines and 200 characters each, on one line, and says "with no output" when there was none; every row carries its elapsed milliseconds as a fourth element; the stream emits `running <name>` before each check and `<status> <name> (<ms> ms)` after it, in the same order as the returned rows, so a kill leaves the running check named; a `flutter test` whose assertion failed still says `flutter test failed for <id>` and mentions no timeout, while the same command killed at its 180-second bound says it was killed, says no assertion ran, and carries "run flutter test … yourself" instead of "correct the failing test"; `--timeout <seconds>` moves that bound, the row names the bound that was in effect rather than 180, the stream's first line names the budget in effect, which is also what proves an entry point forwarded the flag rather than silently falling back to 180; the Windows `where.exe flutter.bat` probe and fallback Node PATH scan take the same bound; quoted and forward-slash PATH entries find batch launchers even when `where.exe` misses them; executable launchers are invoked directly; a timed-out, signalled or failed discovery remains FAIL in both dependency and mapped-test rows, with the configured timeout named when applicable; only a completed no-match (exit 1 without a signal or execution error) followed by a completed no-match PATH scan reports the SDK absent, and failed discovery never launches Flutter (tested with the shipped wrapper and a simulated Windows process); **a failed discovery's row names `where.exe flutter.bat` and sends the reader to PATH, and names neither the Flutter command that was never launched nor its fix** — reusing them put `where.exe`'s own output under "flutter pub deps --json failed; run flutter pub get", which is this row's own complaint one spawn earlier; a private-key scan killed by a **signal** rather than by `spawnSync`'s own timeout still fails rather than reading as `git grep`'s "no match"; and `0`, a negative, a non-integer and anything above 3600 are refused by **both entry points** before any check runs or streams; `flutter pub deps --json` and the whole-checkout Git private-key scan are classified the same way, and a scan that did not finish says so rather than passing. In `bin/valence.test.mjs`: **both** entry points stream to stderr with the same prefix and durations while stdout keeps the document or table it already had |
| `update` against a stale bridge (`bin/valence.test.mjs`) | a `bridge.g.ts` importing names the installed `@getvalence/bridge` declarations do not export produces a `web bridge` warning naming exactly those names; a build that exports them all is silent, including names published through an `export { }` list rather than a declaration; no installed package at all is silent; a hoisted install at the repo root is found as well as one beside the web `package.json`; **every refreshed file is named, not only counted, and `contracts.md` and `SKILL.md` are marked as the spec** |
| native HTTP response grant | compiled http.maxBodyBytes defaults to 65536 and accepts only integer 1..262144; codegen and doctor refuse invalid grants; 133712 decompressed bytes succeed with a larger grant, fail under the default; gzip and chunked overflow close the client; requests stay 65536; control characters, script separators and envelope overhead still return bounded E_TOO_LARGE; page params cannot change the grant |
| native HTTP (§4.5) | deny unlisted schemes, hosts and ports before token lookup; generated strict decoding and nonce denial reach the runtime; host token callback takes precedence and token is read per request; page credential and transport headers rejected; real cross-origin redirects returned without contacting the target; authenticated 401 emits once; UTF-8 body and header limits, streamed response cap and total deadline (including late token lookup) enforced; malformed UTF-8 and transport errors disclose no remote text; **the deadline is `E_TIMEOUT`, a transport failure while the OS reports no interface is `E_OFFLINE` and the same failure online — or with no connectivity source — stays `E_INTERNAL`, while an HTTP status is never reinterpreted by connectivity and neither code carries remote text; every size refusal names the observed size and the limit, the streamed one as a floor** |
| cookie jar (§4.5.1) | absent by default: no `Cookie` is sent and the jar is not consulted; configured, a `Set-Cookie` from the jar origin is replayed on the next request to that exact origin and on no other granted origin; the configured CSRF cookie is mirrored into the configured header, the header is refused as `E_DENIED` when the page supplies it, and an absent cookie sends no header; a `Domain` widening to a parent or sibling host, a `Path` that does not match (for the mirrored header as well as for `Cookie`), a `Secure` cookie over the cleartext loopback carve-out, an expired cookie, a `Max-Age` of zero and a malformed `Set-Cookie` are all dropped without failing the request; `Max-Age` wins over `Expires`; a natural expiry is written through rather than left at rest; by default a cookie with no expiry never reaches secure storage and is gone after a restart while an expiring one is reloaded; compiled sessionCookieDays accepts only integer 1..30 and persists session cookies with a fixed receipt deadline; reload or a larger grant never renews it, a smaller grant shortens it and removal drops only the persisted sessions before a request; explicit expiry/deletion, origin isolation, caps, sign-out and account clearing still apply; the 16-cookie, 4096-byte and 8-KiB caps drop the offending cookie and keep the response, on a replacement and on the reload from storage as well as on a new cookie, and the second header-limit refusal names no size; `Set-Cookie` stays absent from the headers the page receives; the jar clears on `auth.setToken(null)` with no recorded account, on a §5.3 switch under the lease, and is revoked at `Valence.open` when the build drops the grant or names another origin, while a same-account refresh clears nothing; **a revocation that cannot reach secure storage seals the jar for the launch rather than failing `Valence.open`, and an unreadable Keystore runs it in memory instead**; a mirrored header the host already controls is `E_INTERNAL` at the request rather than a silent overwrite of the bearer token; loading the config refuses an origin outside `http.origins`, a cleartext non-loopback origin, a host-controlled mirrored header and a malformed cookie name, and a runtime handed one of those anyway seals the jar instead of using it; **a response delivered after a sign-out or an account switch has its `Set-Cookie` dropped — the jar's generation no longer matches the one the request began with — so neither the Keystore nor the in-memory jar is refilled, while the page still receives its response** |
| reference REST adapter | real 600-row pull over two pages without skipped rows; durable USNs, tombstones and idempotent push across restart; reused operation id with different payload rejected; lost-reply retry returns current winning row; 601 queued operations accepted within the byte limit and replayed without repeating REST writes; **an item key of `.` or `..` is refused for both a write and a delete, before any upstream request, and refuses the whole batch** (those two survive `encodeURIComponent`, so URL resolution strips them as dot segments and the write lands on the upstream's collection or root endpoint instead) |
| `valence.mjs` (the skill's `valence.test.mjs`) | key directory inside git, including through a link; keyring entry never overwritten; signing key must match the keyring; sign/verify round trip; tampering, bad signature, unknown key, other `appId` and unsafe paths rejected; native extensions rejected; **a bundle file under the reserved `_host/` prefix is refused by both `bundle` and `verify`, and a relative asset URL in the entry page warns**; **a build with HTML pages besides the entry warns, `404.html` and `500.html` excepted**; **a service-worker registration in the output warns**; `seq` monotonic with the same clock and a slow clock; floor only rises; **a floor above the store build's seq is refused for an OTA, allowed up to that seq, allowed for a `--store` or `--builtin` build, warned about when carried forward, and warned rather than refused when a pipeline restates a carried floor it is not actually raising** (refusing that deadlocked against "the floor only goes up", leaving no buildable number); CSP hashes (CRLF-safe, `wasm-unsafe-eval` only with `.wasm`); additive-only against `storeSchema`, recorded only by `--store`; **a second `--store` build cannot rewrite the recorded schema with a non-additive one, `--rebaseline` lets it through with a warning, and `--store` reports what it recorded**; **`--store` warns when a channel points below the seq it just wrote**; **`requires.bridge` rising above the shipped store build warns, and `--requires-bridge` silences it**; **pinning below the schema version names the events above the pin as well as the methods — one of each, an event on its own, each with what it does on the older host, and the singular counted as one**; new names need `since` above the shipped version; reserved and colliding names, **including one name declared as both a method and an event**; **a built-in that grows a param is refused without the sibling name that gates it — with and without a store baseline, the sibling the runtime names rather than any name, and the version bump still required on top**; SvelteKit co-located files aren't routes; `web.declaredRoutes` is validated, feeds the manifest and the baseline, and silences the inactive-check warning a project with no scannable routes gets; atomic and validated seed, with a warning for unseeded buckets; the CLI runs through a link; **`version` stays one line while `version --build` appends a 12-hex digest that moves when the file does, with the release unchanged**; **a schema that declares `AppLink` or `ReceivedLink` keeps its own declaration and loses only that convenience re-export, emitting the name exactly once, with the other name still re-exported** (CR-20261107-2); **a wrong `verify --files` level says the directory is wrong rather than naming the first file as missing**; **a built-in declared below its reserved `since` at the built-in's own signature is refused, naming that number, for `notify.*`/`badge.*` at 11, `push.*` at 12, `share.image` at 14 and `notify.pendingIds` at 16, while the same name at a different signature is preserved as app-owned — **including one that differs only in its return, which a params-only comparison missed** — a floorless built-in delegates at any `since`, an app-owned name that merely shares the namespace is untouched, and a name the recorded store schema already shipped is let through**; **both refusals name `max(reserved, baseline + 1)` as the number to declare — the reserved minimum alone on a baseline below it, and the higher number plus the reserved one above it — while an app-owned name gets no reserved number at all**; **an unrecognised name in an area the package ships built-ins in warns and raises a `doctor` WARN naming `create-valence update`, while the template itself and a method outside every such area warn about nothing**; **a built-in's structured return declared with a field this generator has no entry for names that field and the same command, where a known field at the wrong type does not**; a built-in may be omitted but not redefined with a different shape, including `secure.*` and `auth.*`; **a built-in's optional field is passed through when the app's type declares it, omitted from the delegation when it does not, still refused at the wrong type, and additive against a type a `--store` build already recorded — while an app's own shipped type may not grow at all**; generated Dart passes `analyze --fatal-infos` against `package:valence` and satisfies the dispatch cases; the generated `bridge.g.ts` binds the package, including `METHOD_SINCE` refusing a method newer than the host and `EVENT_SINCE` gating an event through `has()`; **codegen adds `INTERNET` to the main Android manifest, a commented-out one does not count, and doctor fails without it** |
| updater (dart test) | each check 1–7 rejects; `pointer.seq` below `pending` drops `pending`; the rollout gate is deterministic; size cap; **a bundle requiring exactly `hostBridgeVersion` is accepted**; **check 5 refuses a `requires.data` key that is malformed or writable** (the mirror of "a newer bridge is refused": without it a host can under-report its version and brick itself on first launch after a schema bump); **check 5 compares against the generated constant, not a second literal**; an update isn't pending until its data pairs are synced; **a bundle requiring a pair the device lacks becomes pending only after step 7 pulls that pair, and never on an offline device**; **a device holding v1 and v2 of one bucket satisfies a requirement for either** |
| host widget (`flutter test`, stub WebView platform) | Pump the real `ValenceApp` with signed bundles, SQLite and a loopback socket; replace only native WebView/platform calls. Hold startup open and resume (I-61): no update, sync or resumed event before startup finishes, while lifecycle state still changes. Exercise same-origin navigation, reserved host paths and off-origin subframes; bridge dispatch receives the live nonce. A trial ready commits, a foreground timeout counts one strike and reloads current, background time counts nothing, and current/late ready never commits. A renderer recovery that loads its page while the app is already backgrounded arms the window without running it and spends no strike until the resume starts it. A ready timeout refuses the given-up page's own `data.cache` with `E_DENIED` from the drop until the replacement document starts, and accepts it again after, with the trial's overlays gone. A swap with nothing left to serve throws, loads no page and says so in the log, and both the refusal and the given-up page's own self-navigation leave the cache closed — so the release waits for *that swap's* document rather than any page start. **A `ready()` for a trial whose own document has not started commits nothing, counts no strike and says so** — exercised through the `bundle.applyUpdate` swap, where every seq check passes and only the swap counter refuses, and then committing normally once that document does start. **One property of giving up is argued from code rather than tested: that the strike and the cleared `serving` are both recorded, and persisted, with no `await` between them and the guard that read them,** so a `ready()` arriving while the rollback drains an admitted `data.cache` write cannot commit the expired trial. The committed and late-ready cases around it are tested and the drain is an unconditional yield either way; what has no test is the *interleaving*. It is reachable in principle — the drain waits on the future of `store.cache`, so a `Database` whose write completes from a `Completer` would hold it open for exactly as long as a test wanted — but that stub has to stand in for a live store for the rest of the widget's startup, and `sqflite`'s `Database` has no delegating base class to build it from, so it means hand-writing every member the host touches. That is the reason it was skipped, and it is a cost rather than an impossibility: worth paying the next time this path changes. Buffered events flush once per page, state events re-derive instead, and disposal cancels timers/subscriptions and closes the server without closing user data. These tests do not prove OS WebView behavior or iOS support. |
| state machine | **a paused GC snapshot cannot delete a newly published pending manifest/CAS; the data lease remains held through pending publication; a competing ordinary sync releasing within the bounded wait allows the same update check to continue; concurrent checks coalesce**; **a mid-session reload runs step 4 only**: `applyUpdate` serves the promoted trial without counting a failure against it, and a ready timeout serves `current` while leaving `trial` set so the next UI start retries it once; **a refused built-in bundle is remembered by manifest bytes and host bridge version, so a host upgrade that fixes check 5 installs it rather than skipping it**, and step 1 reads only the `seq` on an ordinary launch; **a collection that runs between §2.3 steps 6 and 8 keeps the in-flight bundle's CAS files and any `tmp-*`**; **a corrupt file of the *active* bundle is re-fetched by the repair pass before step 1**; trial then ready → committed and floor raised; `ready()` from a `current` page after a timeout never commits the trial; a timeout counts exactly one failure; trial fails once → retried at the next UI start → fails again → marked bad; **a UI start with no trial counts no failure and adds nothing to `bad`** (both `serving` and `trial` are null); **a ready timeout on a `current` page counts no failure**; **a late `ready()` after a trial was given up commits nothing**; **a `pending` below `current` or below `state.floor` is dropped rather than promoted**; **the UI start after two strikes serves `current`, not the bad bundle** (a `pending` in `bad` is dropped, never promoted); **an update check while a seq is on trial does not re-pend it**; **a commit clears a `pending` holding the committed seq**; a crash while `serving == trial` counts one failure; a newer built-in bundle wins and drops older pending and trial; **a built-in bundle that fails its checks promotes nothing, leaves the state untouched, is not added to `bad`, and with no `current` is surfaced rather than served**; GC keeps current, previous, pending, trial and built-in; **GC after a commit leaves writable buckets untouched**; **a supersede collects the pairs that fell out of `previous`, and GC skips the pair step when the sync lease is held**; no transition runs from a background isolate; the ready timer pauses in the background |
| server | the same port across launches; a bind failure means a new port, a new nonce, a reload and never serving from the old port; rebinding the same port on resume keeps the nonce and the page keeps working; the nonce is in the entry page only; **the back gesture goes back through webview history and closes the app only when there is none left**; CSP header on the entry page; GET and HEAD only, any other method 405; a path with an empty, `.` or `..` segment is 400, so `//_host/<id>` never reaches the fallback; the SPA fallback answers an extensionless path; **a `/_host/` route is matched before the manifest lookup, an unknown id under it is 404 rather than the entry page, and neither a web-supplied path nor a malformed id escapes the host's directory; **a revoke deletes the publication's bytes and sidecar and the URL then 404s, revoking twice is a `false` rather than an error, revoking one publication leaves another with identical bytes, every malformed or non-publication URL — dot segments, percent-encoded ones, an upper-case, short or long id, a query, a bare id, the empty string — is an `ArgumentError` with the neighbouring secret still on disk while a well-formed id that was never published is a plain miss, an interrupted revoke that left only the sidecar already 404s and is still collectable, `listHostFiles` reports each publication once with its size and skips the sidecars and any non-id name, and a listing's URLs are exactly what revoke takes, so an orphan can be reconciled away while a referenced copy survives; revoking and listing before the server is bound are `E_INTERNAL`, not a silent `false` or an empty list;** **a `/_host/` response carries `nosniff` and `default-src 'none'; sandbox`, refuses a scriptable `Content-Type`, and is refused as a main-frame navigation**; **a bundle file is served `no-cache` with its sha256 as a strong `ETag`, a matching `If-None-Match` (weak and `*` included) is 304 with no body, and the same path in the next bundle gets a different `ETag`, so a cached copy can never answer for new code**; the entry page stays `no-store` and carries no `ETag`; **every read of `VALENCE_DEV_URL` in the package is guarded by `kDebugMode` in the same expression, so the §3.1 dev path stays compile-time absent from a release build and cannot lose its guard to a refactor without a test failing** |
| the database's own location (§5.1, §5.6) | **a 0.3 database in the documents directory is adopted with its `-wal` and `-shm` sidecars, under the configured file name, with rows, outbox and cursors intact and the move logged; an existing appSupport database wins and the legacy file is left untouched; the second launch is a no-op; a fresh install with nothing to adopt starts empty; one directory serving as both moves nothing**; **a move that cannot finish throws rather than opening an empty database, leaves the 0.3 copy readable, and is resumed by the next launch**; **a locked open is retried rather than thrown, `backgroundSync` reports `reason: busy` instead of failing the WorkManager job once the budget is spent, a UI open rethrows, and a failed open is not cached**; **a lock taking the sync lease reports `reason: busy` because nothing was attempted, a lock once the run is going reports `failed` with the buckets and count it had already earned, and a failure that is not a lock still reaches the job — the background bracket closing in each case**; **step 7's refused lease names the holder's kind and age, so a launch whose OTA did not install says what held the store** — pre-empting the holder is deliberately absent and there is nothing to test for it, because displacing a holder mid-transaction is the concurrent write the lease exists to prevent; no device row either, since reproducing it needs WorkManager to replay an unfinished job; **`isDatabaseLocked`'s message fallback is anchored, so the lock wording appearing in a page-supplied SQL argument is not read as a lock** |
| store and sync | **push echoes never advance pull cursors; a 600-row pull with a later server-head max receives all pages; partial HTTP/static pulls cannot satisfy activation; outbox insertion order survives equal/backwards timestamps, VACUUM and v1 migration**; **a writable bucket is pulled as well as pushed, at schema 1, and a pull never clobbers a local write that has not been acknowledged yet**; paged pull is atomic per page; tombstones; outbox rows aren't clobbered by a pull **or by a push echo**; push ack clears only acknowledged ids; seed import per `(bucket, schema)` only moves forward; writable buckets use schema 1; the sync lease blocks concurrent syncs, is renewed per page, holds a same-process future timestamp less than the TTL ahead, and recovers one at least the TTL ahead; **an acquisition queued behind a sibling renewal samples its clock after reading the row, refuses without rewriting it, and a queued new acquisition starts its TTL/age after the wait**; **the `took the lease` line dates the take-time it recorded as `(dated <n>ms ago)`, asserted on one driver and one timeline against the `heldForMs` the release reports, with a non-zero gap between them, so the pair of lines is proved to bracket that number; a clock corrected backwards between the sample and the line reads as zero rather than negative; and a clock that *throws* when read for the trail logs a zero and keeps the lease it had already taken, rather than failing a committed acquisition**; **a lease recorded by another pid, or by an older host with no pid, is taken over rather than waited out, while our own live lease is still respected**; **a blocked run reports `reason: busy` rather than an empty success, a fully completed run reports `ok`, server/protocol failures report `failed` without advancing freshness or losing queued writes, and an unreachable server reports `offline` with the old `offline` flag unchanged**; **step 7's pull takes the same lease, stops and logs rather than failing when it cannot, and resumes from the pair's own `max_usn` rather than from 0**; **a stored token is attached as `Authorization: Bearer` to a writable bucket's pull and push and to neither for a public read-only bucket, `ValenceConfig.authToken` wins over the stored one, a secure-storage platform that is absent reads as no token rather than throwing, and a 401 emits `auth.expired` once per run and reports `reason: unauthorized` while keeping the token**; **an account switch (§4.4) clears every writable bucket's rows, cursor and outbox and preserves synced/seeded read-only rows and cursors while clearing all REST overlays, a refresh of the recorded id and a first id with none recorded clear nothing, a switch or a sign-out over a non-empty outbox throws `E_PENDING` without changing the token, the id or a row, `discardPending` lets both through, sign-out clears nothing for an app that never recorded an id, a held sync lease fails the switch instead of clearing underneath it, the cleared buckets are reported to the page with `sync.changed`, the sync observations behind `sync.status()` go with them, an empty-string token clears the token and no data, an account id the host cannot read throws rather than reading as "none recorded", and the new token is written while the lease is still held**; **a scoped run that matches no bucket at all reports `failed`, writes no observation and leaves a stored `unauthorized` intact, while a scope that does match still reports what happened**; **a host with no writable buckets left still throws `E_PENDING` over a queued write, a `data.put` dispatched during a transition is refused with `E_INTERNAL` and reaches neither outbox, and the account id is written before the token on an adoption as well as a switch** |
| bridge | **`onLink`'s handler is told which arrival each link was** — the launch mailbox's reply as `initial: true` and a live `link.opened` as `false`, in both orders, including the case where a live event first means the launch reply is never delivered at all. No test for ordering *across* `link.initial` and `notify.initial`, because neither mailbox carries an arrival time and §6.3 says so: what a page can order is its own observations, which is what this covers |
| bridge | **`traceBridge` carries no params, bodies, credentials, query or fragment and drops non-http(s) URLs;** a throwing or rejecting listener leaves the call's result unchanged; no listener means the transport's own promise |
| bridge | **a host under a §2.5 mandatory store update drops every bridge message *and says so*, one line per state rather than one per message**. The drop itself was already covered; what was missing is that it is the only state producing a call that never settles with nothing in any log to explain it, which is the first candidate in §4.3's triage |
| host | **WebView inspection is behind `kDebugMode`** — exactly one `enableDebugging` call in `lib/`, with the guard directly on it |
| bridge | **`has()` answers for an event as well as a method** — true below *and at exactly* the host's version, false above it, false for an unknown name rather than throwing, false for every event on the web and true there for a method the shim implements; missing or wrong nonce → `E_DENIED`; unknown method → `E_UNKNOWN`; bad params → `E_PARAMS`; a write to a read-only bucket → `E_DENIED`; **a `data.put` key of `.` or `..` → `E_PARAMS` and nothing queued, while `...`, `a.b` and `.hidden` are accepted**; `prefs.*` and `secure.*` on a `valence.` key → `E_DENIED`, so the stored token is unreadable by the page; `open.external` rejects `javascript:` and `file:`; reply escaping round-trips U+2028 and quotes; **an inbound message over `MAX_MESSAGE_BYTES` of UTF-8 is rejected by `@getvalence/bridge` before `postMessage`, with `E_TOO_LARGE`, rather than killing the webview** (a multi-byte string that is under the cap in UTF-16 code units and over it in bytes is refused); **an over-cap *reply* is replaced by `E_TOO_LARGE` rather than sent**; **`data.list` clamps `limit` to 500 and defaults it to 100**; **`after` reads a bucket past the clamp completely, in key order, with no row repeated or skipped, composes with `prefix`, resumes correctly from a cursor key that has since been deleted, and advances past an empty first key (`''` is a valid key, so an absent cursor is `null` and never `''`); `data.count` reports a size past the clamp, honours `prefix`, is scoped to the pair and omits tombstones**; **a built-in's optional *param* is passed through when the app's schema declares it, omitted from the delegation when it does not, refused at the wrong type or under another name, refused on a different built-in, **refused without a `version` above the shipped one** (a param has no `since`, so a sibling method or event at the same version is the only thing `has()` can gate on — and `app.info().bridge` is the app's own schema version, so it gates nothing here), and additive against a method a `--store` build already recorded — while an app's own shipped method may not grow a param at all, and neither `since` nor any other method-level key may change** |
| explicit checks and completion | signed incompatible offer emits bundle.checked with authenticated requiredBridge and no updateReady/pending; invalid signatures never disclose requirements; coalesced checks produce one completion after status publication; explicit checks enforce native mid-session policy and never auto-apply or spend trial strikes; malformed modern declarations fail codegen and absent/pre-19 declarations stay silent; unloaded pages drop completion and mount reads recover state; unattached hosts refuse; debug dev mode skips discovery |
| lifecycle, connectivity and update status (§4.6) | `hidden` then `paused` emits one `app.lifecycle` with `background`, and a repeat of the same state emits nothing; **the two state events are dropped rather than buffered when no page is loaded, while the one-shot events still buffer and flush**; `inactive` and `detached` map to themselves; `app.state()` reports the pair before any event has been emitted, and a lifecycle change during start-up updates it while the resume *work* stays suppressed; `app.online` emits only on change, with the first value derived from the current connectivity rather than waiting for one; **a connectivity report with several interfaces is online when any of them is not `none`**; `sync.done` carries the whole `SyncResult` after every completed UI-isolate run including `changed: 0`, `busy` and `unauthorized`, **including the push a `data.put` fires**, and is emitted after `sync.changed` for the same run; **the one-shot buffer is bounded and drops its oldest with a log**; `bundle.status` is `idle` before any check, `unconfigured` with no `otaBase`, and reports `uptodate`, `rollout`, `bad`, `offline`, `rejected`, `toobig`, `waitingForData`, `busy` and `ready` for the step that stopped the check, with `offered` set once the pointer decoded and `checkedAt` moving only on a completed check; **a step 7 stop caused by `dataSizeCap` is `toobig` both when the cap ran out inside a pair's pull and when a first pair spent it all before a second pair's pull began**; `serving`/`pending`/`trial` match the live state; **`bundle.updateReady` fires on every transition to `pending` — urgent and not — once for two coalesced concurrent checks, and never for a check that stopped before step 8** |
| local notifications (dart test, `valence.test.mjs`) | a native service that refuses to start leaves `initialize()` completing, `unavailable` set to the native code, a logged reason naming `keep.xml` and the icon, `notify.schedule` reporting `blocked`, empty `pending`, no-op `cancel`/`channel`, false `badge`, no native send or prompt, and parameter validation still refusing bad input; **`pendingIds` reports the same IDs as `pending` from one native snapshot, is empty on an unavailable service, and through generated dispatch answers a 64-request queue at the maximum title/body/payload sizes while `notify.pending` on that same queue is refused with `E_TOO_LARGE`**; `doctor`'s `notification icon` row warns with no Android `res` directory, fails for a drawable that is absent, fails for a drawable `res/raw/keep.xml` does not name (including a longer name that merely starts with it), and passes once both exist; **a cold tap that also arrives as a live response reaches the page once, through `notify.initial`, in either arrival order, and only that one echo is dropped** |
| dev diagnostics (widget tests) | startup names the validated upstream origin and disabled OTA behavior; ready, signed reload, update checks and apply each log a dev bypass; startup/resume/periodic checks leave activation evidence unchanged and send no OTA requests; sync remains available; signed startup has no dev warning; release AOT excludes the upstream URL, proxy and dev diagnostics |
| integration (`integration_test`, device or emulator) | **first launch opens the database and paints** — the store and sync rows above run on `sqflite_common_ffi`, which is more permissive than Android's `SQLiteDatabase` (it accepts `execute` for pragmas), so a green unit suite is not evidence the store opens on a phone; cold start in airplane mode renders the built-in bundle with seed data; a corrupt CAS file is detected the first time the server serves it, deleted, and re-downloaded by the next update check; a background sync followed by a UI bridge call (the database must still be open); background then resume after 10 minutes, the server is rebound and the page still works; **each §6 item the app ships actually works on the device** — a biometric prompt appears rather than throwing `no_fragment_activity`, and a reminder scheduled N seconds out really posts and reports `exact` or `inexact` rather than `ok`; **a scheduled window survives a clock change** (`cmd alarm set-time`, then the alarms are still there) **and a reboot**; **a re-arm does not cancel a notification already on screen**; **a widget snapshot reaches a placed widget**, and the provider resolves under the fully-qualified class name |

Reconnect regression rows: an offline foreground check followed by a live report completes a verified pending update and moves checkedAt without reloading or consuming a trial; none-only reports do not check; mixed-interface reports and live-to-live handovers check; concurrent reports coalesce; background reports update online state and sync but defer the update check to resume; invalid signatures remain rejected without pending or updateReady; disposal cancels the subscription. Development mode still suppresses signed update checks.

Adaptive layout regression rows (§4.7): owning-view logical insets exclude keyboard and change after rotation; system font size and accessibility preferences are read independently of app theme; native Android zoom follows settings changes; repeated iOS root scaling does not compound; publication preserves navigation and nonce; initial/reload appearance delivery and typed unsubscribe; AppInfo.fontScale is optional and additive only at num?, and generated delegates compile with and without it.

Push regression rows: exact data-only sync hints only; no payload-supplied config, URLs, tokens or trial transitions; passive startup and explicit permission requests; registration gated on permission/APNs; cold-tap consumption and live-tap race; token rotation; JSON escaping and event cap; disabled-host E_UNSUPPORTED and generated strict nonce/params denials. Device delivery, image and silent-sync checks have not yet run on a device.

Returned-field regression rows: independent app/built-in revisions; reporting-schema parameter coherence; nullable returned fields additive against schema 14; legacy delegation omission; persisted unauthorized/failed/scoped-success outcomes, agreement with returned failures after driver replacement, busy/error preservation and account clearing; signed pending urgency true/false, invalid signature/missing/stale sequence refusal and unchanged activation state.

Core-only host regression rows: a generated core-only host resolves no firebase_* or valence_push packages; the core example APK has no Firebase provider/service or Firebase DEX classes. Opt-in adapter tests map native envelopes (including empty notifications), passive permission, registration, taps and events; core retains exact hints, caps, JSON escaping, disabled-host denials, native token/lease sync and unchanged activation state. Remote push (FCM) was built and run on Android, end to end: foreground, background, killed-process sync, notification taps and image notifications. Token rotation has not been observed yet. iOS is experimental and untested.



Mandatory updates: authenticated newer-host reporting, fixed store destination and unsupported iOS
configuration; signed mandatory block, cold open revalidation and newer withdrawal;
wrong signature/app/seq/floor and malformed requires/minHost cannot establish policy;
blocked trials retain their attempts and queued page calls cannot dispatch;
the store destination is built from `TargetPlatform.<x>.name` as the runtime passes it, so the iOS
branch is reachable, and `doctor`'s `store listing` row compares `appId` with the Android
`applicationId`; a withdrawal persists as a bare seq, so an unblocked install verifies no signature at
launch while a replayed older policy is still refused; a mid-session block leaves no WebView controller
and no bound loopback server, and the host pushes no further events into the old page; **a block survives
a background and a resume with the port still closed and nothing rebound**; **two overlapping withdrawal
checks start the page exactly once, binding one server and spending no trial attempt**; a release that
omits a previously signed `minHost` warns, naming the number.

Background lock result regressions (contracts 5.6): keep `busy` at acquisition, retain committed HTTP pages and static chunks before a later apply or renewal lock, retain readable outbox counts, **retain the classified result with `0 pending` when the final outbox read itself locks, for a page as well as a background run**, preserve auth/offline precedence, preserve primary non-lock error identity/stack across cleanup locks, expose non-lock cleanup failures, retain completed results after release-only locks, **explain an unreleased lease in the log on every path that leaves the cleanup block, including both rethrows, and log a non-lock release failure that is dropped for a primary error**, and tolerate a throwing diagnostic on the lock lines — the `offline pulling` and `offline pushing` lines are ordinary `_log` calls and a throwing sink still reaches the caller through them, which is pre-existing and untested. Fault injections do not prove competing-isolate or WorkManager cancellation behavior.
