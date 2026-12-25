---
name: valence
description: Set up, release and audit the Valence architecture. A Flutter host runs a signed over-the-air web bundle (SvelteKit or any static SPA) on top of an offline-first native SQLite data layer, with incremental sync and a typed bridge generated from one schema. One web codebase serves both the website and the app, and UI changes ship without app-store review.
when_to_use: The user runs /valence, or asks to put a web app inside a mobile app, ship mobile UI changes without store review (OTA or code push), add offline data to a hybrid app, or audit or release an existing valence setup.
argument-hint: "[init|release|doctor] [--channel name] [--rollout 0-100] [--floor seq] [--urgent]"
---

# /valence

For task restoration, follow [contracts §4.8](references/contracts.md#48-task-state-restoration).
Use the template's state.* built-ins; on iOS set the FlutterViewController
restorationIdentifier in Main.storyboard (experimental and untested). Verify
Home → am kill → retained-task reopen, then force-stop and Recents removal.

Builds this architecture as open contracts:

- a **Flutter host** that the stores review rarely;
- a **web UI** shipped as signed OTA bundles;
- **native SQLite** fed by a bundled seed plus incremental sync;
- a **typed bridge** generated from `bridge.schema.json`.

**[references/contracts.md](references/contracts.md) is the spec. Read it fully before writing or reviewing any code.** Every rule below points back to a section of it.

Tooling that ships with this skill (it is tested, so copy it rather than rewriting it):

| File | Use |
|---|---|
| `${CLAUDE_SKILL_DIR}/scripts/valence.mjs` | Zero-dependency CLI: `dev`, `keygen`, `codegen`, `bundle`, `verify`, `pointer`, `seed`, `version` |
| `scripts/valence.test.mjs` (framework repo only, not shipped in the npm package) | The CLI's own tests, including compiling the generated Dart. Run them when you change `valence.mjs`. |
| `${CLAUDE_SKILL_DIR}/templates/` | `bridge.schema.json` (starter IDL), `valence.config.json`, `AGENTS.section.md` (the hand-off rules) |
| **the two published runtimes** | `valence` on pub.dev is the whole Flutter host; `@getvalence/bridge` on npm is the whole web client. **Add them, never write them.** codegen emits only the app-specific half and imports the rest, so a fix ships with an upgrade instead of being hand-applied to every app. |
| `${CLAUDE_SKILL_DIR}/../../agents/` | `valence-docs-scout`, `valence-builder`, `valence-reviewer` |

**If a named agent type isn't installed**, spawn `general-purpose` instead and paste the body of the matching agent file at the top of its prompt.

## Mode

For live web development after init, use the CLI `node valence/valence.mjs dev --web-dir <web app dir>`
and its printed Flutter debug command. Read contracts section 3.1 for the trust grant, supported
server arguments and release exclusion. Use a separate development app id and test accounts.
A `dev:` startup or bypass diagnostic means OTA trials and commits are disabled; restart without
`VALENCE_DEV_URL` before validating signed offline starts or rollback.
Return to a host without the define for signed-bundle, offline and rollback validation. Codegen
and the generated bridge stay unchanged; native/schema changes still require a host rebuild.

For native plugins, follow contracts §4.10: malformed native results are
`E_INTERNAL`; argument decoding still precedes invocation. Only generated
`bridge.g.ts` is schema-checked, not a plugin's hand-maintained npm types.
Refresh vendored tooling with runtime upgrades; the generated-Dart gate compares
the CLI and runtime reserved namespace sets. Plugins have host privileges:
`store.put` bypasses the writable/dot-key page checks, while ordinary pref/secure
APIs and `openExternal` keep their reserved-prefix and scheme checks.

Arguments: `$ARGUMENTS`

- `init`, or empty with no `valence/valence.config.json` in the project: set up the architecture (§Init).
- `release`: sign and stage a new OTA bundle (§Release).
- `doctor`, or empty when a config exists: audit only. Change nothing unless the user asks (§Doctor).

If you were invoked on your own (the user didn't type `/valence`), confirm before **init** or **release**, since both write many files or publish. **doctor** is safe to run.

## Non-negotiables

These are enforced by `valence.mjs`, the builder and the reviewer.

1. **Use the canonical check order and trust nothing before the signature passes.** The order is:
   1. the signature over the exact manifest bytes;
   2. `appId`;
   3. `seq == pointer.seq`;
   4. `seq >= state.floor`;
   5. `requires`;
   6. well-formed paths, hashes and sizes;
   7. each file's sha256 and size.

   The built-in bundle goes through the same path (contracts, top of the file, plus §2.3 and §2.4).
2. **Downloaded bundles never contain native code**, and an OTA update never changes the app's advertised purpose (§7).
3. **The private signing key never enters a repo.** It lives in `~/.valence/keys/` or the `VALENCE_SIGNING_KEY` env var. `valence keygen` and `valence bundle` enforce this, and `bundle` also checks the key against `keyring.json`.
4. **Only our own pages can reach the bridge:**
   - the main frame is locked to `http://127.0.0.1:<port>/`;
   - there are no off-origin subframes;
   - every message carries the per-launch nonce the server put in the entry page;
   - every message is decoded strictly by the generated code;
   - the CSP header comes from the signed manifest (§3, §4.2, §7).
5. **The bridge schema is additive only.** Once a store build ships the schema, `codegen` refuses to change or remove anything in it; add `name.v2` instead (§4.1). A method of the app's own that nothing calls any more can be marked `"retired": true`: the name, `since`, params and return type stay (so `has()` and every shipped bundle are unchanged) and codegen answers it with `E_UNSUPPORTED` instead of demanding a handler, which is what lets the dead native code go. A built-in, a core method and a plugin method cannot be retired, and doctor's `oldest servable bundle` row is the number that says whether a retirement is safe.
6. **First launch works fully offline** from the built-in bundle plus `seed.db`, and never blocks on a download (§5.2, Apple guideline 4.2.3(ii)).
7. **Durable state lives in native SQLite through the bridge.** The web app's localStorage and IndexedDB are only a cache (§3, origin note).
8. **No CRDTs and no general two-way sync.** Server-published buckets are pulled, and user buckets use an outbox with last-writer-wins per key (§5.5).
9. **The host must add real native value** (at least two §6 items), or Apple rejects it as a repackaged website (guideline 4.2). Two of the six — reminders and the home-screen widget — are **only as fresh as the last UI start**, because a background run cannot reach the WebView and the page owns the wording; say so where the app plans around them (§6).
10. **Follow the target project's own AGENTS.md and CLAUDE.md** (formatter, import order, package manager) in every file you write there.

## Init

### Phase 0: Orient (read only)

- Run `git status --short --branch`. Never stash, reset or commit. If the tree is dirty, only touch files this setup owns.
- Read the target's AGENTS.md and CLAUDE.md and note its conventions.
- Detect the following:
  - **The web app.** A `package.json` with `@sveltejs/kit`, `vite`, `next` (static export), `astro` and so on. Note its package manager (from the lockfile), its build command and its static output directory.
  - **An existing Flutter project.** A `pubspec.yaml` with a `flutter:` section.
  - **A monorepo layout.**
- Check the toolchains: `flutter --version`, `dart --version`, `node -v` (Node 22.13 or later). **If any is missing, stop.** Print the official install link. Never install an SDK silently.
- **The web app must be able to build to static files.** If its pages need a server, stop and explain how to switch to SPA mode. For SvelteKit, that means `adapter-static` with `fallback: 'index.html'` and `export const ssr = false` in the root layout. For Next.js, `output: 'export'`. The docs-scout confirms the current syntax.
- **Make the web build reproducible,** or a rollback rebuild is a full download for every phone. Next.js: `generateBuildId` returning the git commit. SvelteKit: `kit.version.name` set to the git commit. The wizard warns when either is missing.

### Phase 1: Docs check (in the background, started now)

Spawn the `valence-docs-scout` agent with `run_in_background: true`. Its prompt:

> Compare the current stack against the baseline table in `${CLAUDE_SKILL_DIR}/SKILL.md` (§Stack baseline) and the policy sources in `${CLAUDE_SKILL_DIR}/references/contracts.md` §7. Target project root: `<root>`. Detected web framework: `<x>`. Local Flutter: `<version>`. Write `<root>/.valence/stack-check.md`.

**Gate:** don't start Phase 4 until its report is in. If it reports **breaking** drift for a layer, adapt that layer's code. Then write the decision under `## Decisions` in `stack-check.md` with the source URL.

### Phase 2: Defaults (ask only what blocks you)

- **Infer:**
  - `appId` from the existing Android `applicationId` or iOS bundle id. Otherwise ask.
  - `host.dir` = `mobile/`.
  - The web paths, from Phase 0.
  - The `data` buckets: `{}` until the user names some.
- **Ask in one AskUserQuestion call, and only for what you can't infer:**
  - the `appId`;
  - the OTA base URL (R2, S3 or any static host; a placeholder is fine for now);
  - the sync backend: an existing API, static chunks (§5.3) or none yet.

### Phase 3: Contracts and keys (main loop, in order)

**If the user already ran `npm create valence@latest`,** most of this phase (and Phase 2) is done: config, vendored CLI, schema, the `@getvalence/bridge` dependency, git attributes, key and codegen. Check each output, skip the steps whose output exists, and don't regenerate the key. Usually only the formatter ignores and the key-backup reminder remain.

1. **Copy the tooling.**
   - Copy `scripts/valence.mjs` to `valence/valence.mjs`.
   - Copy `templates/bridge.schema.json` to `valence/`.
   - Fill `templates/valence.config.json` with the detected values and write it to `valence/valence.config.json`.
   - Add `.valence/dist-ota/` to `.gitignore`.
   - **Write `.gitattributes`, one pattern per line** (git ignores a line with several patterns): `<host.dir>/assets/valence/** -text`, `*.g.dart text eol=lf`, `*.g.ts text eol=lf` and `valence/*.json text eol=lf`. Without it, Git for Windows rewrites the line endings in the built-in bundle and breaks every signature (§1).
   - **Add `bridge.g.ts` to the project's formatter ignores** (`.prettierignore`, Biome `files.ignore`). `codegen --check` tolerates `dart format`, but not changed quote styles.
2. **Generate the signing key** with `node valence/valence.mjs keygen`. Then **tell the user** where the private key is and that they must back it up in their password manager and add it to CI as the `VALENCE_SIGNING_KEY` secret. If it's lost, rotating the key takes a store release, because the keyring is compiled into the host (§2.2).
   - If `keyring.json` already has the `keyId`, **don't** run keygen. Ask the user for the existing key (it lives in their secret store); `valence` refuses to overwrite a keyring entry.
3. **Generate the bridge code** with `node valence/valence.mjs codegen`. It writes `bridge.g.ts`, `bridge.g.dart` and `config.g.dart` — the typed method and event tables, the payload types, the dispatcher and the `ValenceBuiltins` delegations, and nothing else. Every line of runtime they call comes from the two packages.
4. **Add the two runtimes.** In the web app, `@getvalence/bridge` (the wizard declares it in `package.json`; run the install). The Flutter one is `flutter pub add valence`, which the host builder does in Phase 4 because the project may not exist yet.
   - They are versioned independently of this CLI. `flutter pub upgrade valence` and `npm update @getvalence/bridge` are how a host or bridge fix reaches an app — **nothing in `lib/valence/` or `<web lib>/` is ever hand-patched.**

For native plugins, read contracts §4.10. Install the Dart and npm types packages,
list fragment paths in config `plugins`, follow native setup notes and register
instances in `ValenceBuiltins(..., plugins: [...])`. Codegen merges fragments into
the same strict dispatcher; keep runtime code in the packages. New capabilities
need `since` above the store baseline and a store release. A published fragment
declares no `since`; the app stamps it per entry, `{path, since: {"ns.method": N}}`. The framework example's
`plugins/haptics` package is the runnable reference. After changing plugins, regenerate
and test construction of the real app handlers. Generated namespace/method requirements
reject missing registrations in every build mode; doctor's registration row lists
requirements without executing Dart. Native setup still needs device validation.
Distribution is ordinary pub/npm publishing: no registry or marketplace, and
`plugins[].path` always names a file already on disk. A package may extend the host
*without* being a plugin — `valence_push` implements `ValencePushTransport` for the
core `push.*` namespace, so it has no fragment, namespace or `plugins` entry. The
site's plugin directory (`/docs/guides/plugin-directory/`) lists both shapes; it
records that a package exists, not that it was reviewed.

### Phase 4: Build (two builder agents in parallel, with separate files)

Spawn two `valence-builder` agents in a single message. **Each one owns only its listed paths.** Each prompt contains:

- which layer it owns;
- the exact paths;
- the stack versions from `stack-check.md`;
- "Read `${CLAUDE_SKILL_DIR}/references/contracts.md` first";
- the target's conventions;
- "Report the files you changed, the tests you ran and their output."

**Host builder.** It owns `<host.dir>/**`, except the `*.g.dart` files.

**The host runtime is the `valence` package. Do not write it, and do not copy it in.** Everything §2, §3, §4.2, §5 and the WebView rules describe — the loopback server and its nonce, the canonical check order, the activation state machine and its rollback, signature and manifest verification, the SQLite store and the pragmas of §5.1, the seed import, sync and its lease, strict bridge decoding, the navigation lock, the Android back gesture, console capture — is inside it, with the §8 matrix as its own tests. A host that reimplements any of it is the bug this packaging removed.

- Run `flutter create --org <reverse-domain of appId> --project-name <snake name> --platforms android,ios <host.dir>` if the project doesn't exist yet. `flutter create` derives `applicationId` from `--org` and the project name, which is not `appId`: set `applicationId = "<appId>"` in `android/app/build.gradle.kts` (doctor fails a mismatch). Then run `node valence/valence.mjs codegen` again, which writes the Android core library desugaring lines and raises `compileSdk` to 37, both of which the runtime needs before the first build.
- `flutter pub add valence`. That is the whole dependency list for the runtime; the package pins the rest of the verified stack itself.
- Write `lib/main.dart`, which is about twenty lines: open the runtime with the generated config, construct the handlers, and put `ValenceApp` at the root.

  ```dart
  Future<void> main() async {
    final valence = await Valence.open(valenceConfig, hostBuild: <versionCode>);
    final handlers = AppHandlers(valence);
    runApp(MaterialApp(
      home: ValenceApp(
        valence: valence,
        dispatch: (raw, nonce) => bridgeDispatch(handlers, raw, nonce: nonce),
      ),
    ));
  }
  ```

- Write **only this app's** bridge methods, in one class extending the generated `ValenceBuiltins`:

  ```dart
  class AppHandlers extends ValenceBuiltins implements BridgeHandlers {
    AppHandlers(super.valence);

    @override
    Future<void> hapticsTap() async => HapticFeedback.lightImpact();
  }
  ```

  `ValenceBuiltins` already implements `app.*`, `data.*`, `prefs.*`, `sync.*`, `secure.*`, `auth.*`, `open.external` and `bundle.*` by delegating to the package, so only what is genuinely native to this app is left abstract. The analyzer names anything missed. A built-in may be left out of the schema entirely; it may **not** keep its name and change its shape, and `codegen` refuses that rather than letting a wrong delegation reach a device.
- Declare `assets/valence/builtin/`, `assets/valence/builtin/files/` and `assets/valence/seed.db` in `pubspec.yaml`. Flutter asset directories are **not** recursive, so both `builtin` lines are needed.
- Platform setup (the package cannot write native project files):
  - Android: the network security config allowing cleartext to `127.0.0.1` only, and `dataExtractionRules`/`fullBackupContent` excluding `valence/`;
  - iOS: the App Transport Security (ATS) loopback setting, as confirmed by the docs-scout, and `isExcludedFromBackup` on the `valence/` directory.
- Background sync: `Valence.backgroundSync(valenceConfig)` is the callable; registering it with `workmanager` or `BGTaskScheduler` is the host's job, and the package deliberately does not depend on `workmanager` (it applies the Kotlin Gradle Plugin and warns on every Android build).
- Wire in two or more of the §6 native-value items.
- Tests: **the §8 matrix is the package's own suite — do not port it.** What this app's tests cover is its wiring: that its own methods reach the dispatcher, that the built-ins really reach the runtime (a `data.put` that lands in SQLite), that the generated config carries what the spec compiles into a host, and the §4.2 denials through the generated path. Plus one `integration_test` for an offline cold start, which is the only thing that shows the database opens on Android.

**Web builder.** It owns `<web.lib>/**` (except `bridge.g.ts`), the web framework config, the root layout's startup call, `shim.ts` and package scripts.

**The web client is the `@getvalence/bridge` package. Do not write it.** `call`, `has`, `on`, `ready`, `connect`, `installShim`, `inHost`, `BridgeError` and the message cap all live there; the generated `bridge.g.ts` binds this app's method table to it and re-exports them typed. **App code imports from `bridge.g.ts`**, never from the package directly, so `call('data.get', …)` is checked against this app's schema.

- `npm install @getvalence/bridge` (or the project's package manager). The wizard has usually declared it already.
- **Static build:** configure it with root-absolute asset URLs (Vite `base: '/'`, never `./`; SvelteKit [static build configuration](https://getvalence.dev/docs/guides/web-app/#sveltekit-static-build)), so a reload on a nested route still finds them (§3).
- **Root layout:** call `connect()`, then `ready()` once per page load from a mount effect **every rendered path reaches** — including a first-run gate, an empty state, a permission prompt and an error screen, none of which finish a data load. `ready()` at the end of the data load is the usual bug, and it rolls back healthy bundles (§2.4).
- **Shim:** write `shim.ts` with browser fallbacks (`fetch` against the same sync API, `localStorage` for prefs) and install it with `installShim`. Its type is the generated `AppShim`, so a fallback with the wrong signature does not compile.
- **No CSP meta tag.** Inside the app, the host sends the CSP from the signed manifest as a header (§3). The website keeps whatever CSP its hosting sets. If the app calls APIs other than `sync.base`, list their origins in `valence.config.json` under `web.connect`.
- **Package scripts:** add `valence:codegen`, `valence:bundle` and `valence:release`.
- **List, don't rewrite:** report every durable use of localStorage or IndexedDB in app code (file and line) so the user can decide. Don't refactor feature code.

### Phase 5: Integrate and verify (main loop)

Run these in order. Fix and rerun on any failure, up to 3 attempts per failure; after that, report it as a blocker with the output.

1. `node valence/valence.mjs codegen --check`
2. Build the web app, then run `node valence/valence.mjs bundle --builtin`, then `node valence/valence.mjs verify --manifest <host>/assets/valence/builtin/manifest.json --files <host>/assets/valence/builtin/files`.
3. Run `node valence/valence.mjs seed --from <dumps>`. With no data yet, use an empty directory, which gives a valid empty seed. Report any "has no seed file" warnings: those buckets stay empty offline until the first sync.
4. In `<host.dir>`, run `flutter pub get`, then `dart analyze --fatal-infos lib test`, then `flutter test`. The generated Dart has to pass `--fatal-infos` because the app's CI will hold it to that.
   - A failure *inside* `package:valence` is a framework bug, not this app's: report it with the version from `pubspec.lock` rather than editing the package or vendoring around it.
5. If an Android SDK is present (`flutter doctor`), run `flutter build apk --debug`. Build iOS only on macOS.
6. If `flutter devices` lists a device or emulator, run the offline-cold-start `integration_test`. Otherwise report "skipped: no device". Don't count it as passed, and say explicitly that **the first launch has not been shown to open the database**: `sqflite_common_ffi` accepts things Android's `SQLiteDatabase` rejects (§5.1), so the green unit suite is not evidence for that path.

### Phase 6: Independent review

Spawn `valence-reviewer`, never yourself, against the changed files. Fix every CRITICAL and HIGH finding, rerun Phase 5, and re-review only the files that changed. List MEDIUM and LOW findings for the user.

### Degraded mode: no subagents

Phases 1, 4 and 6 spawn agents. If your harness can't (headless, or subagents disabled), don't stop — do the work in the main loop in this order, and **say in the hand-off which steps ran degraded**:

1. **Instead of Phase 1,** read §Stack baseline below and check its dates. Record in `.valence/stack-check.md` that no scout ran and the baseline is unverified for this run. Then be conservative: pin the versions the baseline names rather than resolving `latest`, and treat a build failure inside a listed package as drift to investigate, not as your own bug.
2. **Instead of Phase 4,** write the host first and the web side second, in the file order Phase 4 lists. Read `references/contracts.md` in full before the first file. Run `dart analyze --fatal-infos` after each file rather than at the end, so an error is attributable to what you just wrote.
3. **Phase 5 is unchanged,** and it is now your only safety net. Run every step, and don't let the device step pass silently (see step 6 there).
4. **Instead of Phase 6,** review in a **separate pass**: re-read §2.3, §2.4, §3, §5.1 and §7, then the code, and work `.claude/agents/valence-reviewer.md` as a checklist, writing down the evidence for each item. **Self-review is weaker than independent review, and the hand-off must say so,** with a recommendation to run `/valence doctor` from a fresh session before the first store submission. Never present a self-review as an independent one.

### Phase 7: Hand-off

1. **AGENTS.md.** Append `templates/AGENTS.section.md` to the target's `AGENTS.md`, filling in its paths. Create the file if it doesn't exist. Replace an existing `## Valence` section rather than adding a second one.
2. **CLAUDE.md.** If the target has a `CLAUDE.md` without `@AGENTS.md`, add that line. Claude Code reads AGENTS.md on its own only when there is no CLAUDE.md.
3. **Agents.** Copy `valence-reviewer.md` into the target's `.claude/agents/`, so future changes get the same review.
4. **Report**, in this order:
   - what was built (paths);
   - the stack versions used, and any drift with its decision;
   - test results with real output counts;
   - what was skipped and why;
   - the key backup reminder;
   - next commands: `/valence release --channel beta --rollout 100` and `/valence doctor`.

## Live development

For HMR or a physical-device dev server, read contracts section 3.1. Use the loopback-bound emulator default; a LAN target requires explicit `--allow-lan` and the named cleartext/full-bridge warning. Use a separate development app id and test data, then validate signed behavior without the dev define.

## Release

**For a store submission** (a new native capability, a new feature area, or the first release), build the app's built-in bundle with `node valence/valence.mjs bundle --store` instead of `--builtin`, then build the Flutter app.

- `--store` records the routes and bridge schema the stores reviewed in `.valence/baseline.json`. From then on, `codegen` keeps that schema additive-only, and `valence bundle` warns about routes the stores haven't seen.
- Commit `baseline.json` along with the release.
- **Nothing stops a store build made with plain `--builtin`**, and if that happens the shipped schema stays editable. If the project has CI for store builds, make that job run `valence bundle --store`, and offer to add it.
- **If the project has ever used `valence dev`, prove the dev path is not in the artefact you submit.** Run `node tool/check-release-dev.mjs <apk-or-aab> <dev-origin>` from the `valence` package against the release build; it fails if any AOT library still contains the dev URL or the proxy. The guard is a compile-time constant and a package test keeps it in place (§8), so this is belt-and-braces — but it is the only check that looks at the bytes a store would ship.

The steps below are for **OTA releases**.

1. **Preconditions.** `codegen --check` passes and the web tests pass. State the channel (default `production`) and rollout (default `10`) back to the user.
2. **Build and sign.** Build the web app, then run `node valence/valence.mjs bundle [--floor N] [--urgent]`.
   - If it warns about a **new top-level route**, stop and ask whether the change needs a store update instead (DPLA 3.3.1(B)(a)).
   - If it warns that the route check is **INACTIVE**, there is no routes directory to scan and nothing declared. Add the app's top-level routes as `web.declaredRoutes` in `valence.config.json` and re-run, so later releases are diffed against something. (If instead it says scanning *found only "/"*, the check is working: confirm with the user that the app really has one top-level route before declaring anything.)
   - Raise `--floor` only when the release fixes a security bug. It can never go back down.
   - **Commit `.valence/baseline.json`** afterwards. It holds `lastSeq`, which keeps `seq` increasing across machines and CI.
3. **Verify** the new manifest with `valence verify`.
4. **Stage the pointer** with `node valence/valence.mjs pointer --channel <c> --rollout <n>`.
5. **Upload.**
   - Detect the user's storage tool: `wrangler r2 object put`, `aws s3 sync`, `gsutil rsync` or `rclone`.
   - Print the exact commands in this order: **files, then manifests, then the pointer last**, so devices never see a pointer to missing files.
   - **Run them only after the user explicitly confirms**, because publishing is outward-facing.
6. **Ramp** from 10 to 50 to 100 while watching for `app.ready` timeouts and crash reports.
   - **To roll back, roll forward.** Check out the last good web commit, build it, run `valence bundle` (which gives it a new, higher seq), then point the channel at it.
   - Pointing the channel at an older seq only cancels pending downloads. Devices that already committed the bad bundle keep it until something newer arrives (§2.4).
   - Devices still trying a bad bundle revert on their own after two failed starts.

### Local notifications (schema 11)

When the app ships local reminders, read contracts §6.5 and the [setup guide](https://getvalence.dev/docs/guides/local-notifications/). Add notifications.enabled and a bundled status drawable, run codegen, merge templates/notifications.android.xml into the host manifest, enable core library desugaring and keep drawable/raw resources. Use inherited built-ins, read pending IDs with notify.pendingIds (schema 16) because a full queue of maximum-size requests exceeds the reply cap, reserve ID ranges alongside app-owned reminders, and record exact/inexact/blocked honestly. Install warm listeners before consuming notify.initial. Verify actual delivery, actions and cold taps, clock/timezone changes and reboot on Android. Initialization is passive; permission requests are explicit. iOS gets the delegate path and stays experimental and untested.

The native dependency requires desugaring in every Android adopter, including disabled hosts. `valence codegen` writes the two Gradle lines after the host exists, so run codegen again once `flutter create` has made `android/`, and confirm doctor's `Android desugaring` row passes before the first build. The plugin also sets an Android build floor (contracts §6.1): `compileSdk` 37, which codegen writes over the `flutter create` default, and AGP 9.1.1 with Gradle 9.3.1, which it never edits. Doctor's `Android build` row fails below any of the three. Pre-schema-11 custom notification and badge methods remain app-owned; preserve their shipped shapes. Only since-11+ declarations delegate to built-ins.

## Doctor (read only)

For startup stalls or database-lock warnings, capture the runtime's `startup:` phase
timings, `store: waiting operation=...` lines and app-scoped Android exit-info before
restarting. Preserve the database/account; follow contracts section 5.1.1 and
https://getvalence.dev/docs/guides/startup-diagnostics/. Open completion is
separate from WebView/ready evidence; elapsed waits alone do not identify a cause.

Report a PASS, WARN or FAIL table, with a fix command for each row that isn't a PASS:

- **CLI version.** `node valence/valence.mjs version` against the skill's copy, `node ${CLAUDE_SKILL_DIR}/scripts/valence.mjs version`.
- **The two runtimes are packages, declared and not forked.** `valence` in the host's `pubspec.yaml` and `@getvalence/bridge` in the web app's `package.json`, each at a version range, with `pubspec.lock` and the web lockfile committed. **FAIL** on any of: a `server.dart`, `updater.dart`, `store.dart`, `sync.dart` or `host.dart` in `lib/valence/`; a hand-written `client.ts`; a `dependency_override`, `path:` or `git:` entry for either package; an edit inside `.pub-cache`. Each of those means the next fix to a security path does not reach this app, which is the whole reason the runtime was packaged. **WARN** on `any` as the constraint, or a missing lockfile.
- **Generated code.** `codegen --check`.
- **Docs drift.** Spawn the docs-scout.
- **Bundle and seed.** The built-in bundle verifies, and `seed.db` exists. **"Verifies" only ever meant signatures and hashes, so say that in the row** — a built-in bundle whose `requires.bridge` is above the version the host reports verifies perfectly and cannot start (contracts §2.4 step 1). Compare the two numbers: `requires.bridge` in the built-in `manifest.json` against `hostBridgeVersion` in the generated `bridge.g.dart`, and against any second place the host reports a bridge version. A mismatch is a **FAIL**, not a warning: on a fresh install it means a blank screen.
- **Committed files the layout names.** `.valence/baseline.json` and `.valence/stack-check.md` both exist. Contracts §1 calls them committed and Phase 3 gates on the stack report, but an `init` that never reached the docs-scout phase leaves `stack-check.md` missing — and `init` and `doctor` have both completed without a word about it. **WARN** when it is absent, and name the phase that writes it.
- **Pub resolution.** `flutter pub get` in the host actually resolves, and `pubspec.yaml` matches the pins in §Stack baseline — except where contracts §6 names a tighter constraint for a capability the app ships, which wins. Independently valid constraints do not compose (see the §6 packages row), and this is the one row CI can run cheaply.
- **Policy:**
  - routes compared with `.valence/baseline.json`, and whether that comparison is active at all (`web.declaredRoutes` for an app that routes in JavaScript);
  - no native files in the web output;
  - **the trust boundary, checked at the right layer.** The navigation lock, the no-off-origin-subframes rule, the nonce, the CSP header from `manifest.csp` and the `open.external` scheme allow-list are all inside `package:valence`, so **do not grep the app for them** — an app that uses the package has none of those strings and a grep reports a false FAIL on a correct host. What to check in the app instead: `ValenceApp` is at the root and is handed `dispatch: (raw, nonce) => bridgeDispatch(handlers, raw, nonce: nonce)`; the handlers class `extends ValenceBuiltins`; and no built-in method (`data.*`, `prefs.*`, `sync.*`, `app.*`, `bundle.*`, `secure.*`, `auth.*`, `open.external`) is overridden, because those bodies are where the policy lives. An overridden built-in is a **FAIL**. If the app *is* a pre-0.4 generated host, grep as before and say so in the row, with a pointer to the 0.3 migration;
  - `.gitattributes` covers the built-in bundle;
  - at least two §6 items.
- **Tests.** Run the host and web tests and report the counts. An app's suite covers its *wiring* — its own bridge methods, the built-in delegations reaching the runtime, the §4.2 denials through the generated path. The contracts §8 matrix is the `valence` package's own suite and is **not** expected here; an app that re-tests the state machine against code it does not contain gets a **WARN** for maintaining dead tests.
  When changing the runtime host widget, run `flutter test test/app_widget_test.dart` in `packages/valence` as part of the full suite. It pumps the real host with a stub WebView to cover startup/resume, navigation locks, nonce forwarding, buffered events, trial-ready timing and disposal. This is package evidence, not device or iOS verification; apps do not copy the harness.

### Mechanical checks

On Windows, a timed-out or failed `where.exe flutter.bat` discovery is a FAIL,
not evidence that Flutter is unavailable. Only a completed lookup with no match
reports an absent SDK. Preserve the timeout row and its selected budget. The row
**names the probe, not the Flutter command it never launched**, and its fix is a
PATH check: reusing the Flutter row's message sent a developer to the pub cache
over a dead mapped drive, with `where.exe`'s own output attached as Flutter's.

Both CLI doctors fail with a `Fix:` line on schema/generated bridge drift, invalid store baselines,
verified local OTA requirements above the store bridge, database paths instead of file names,
PEM signing keys in tracked or non-ignored Git files, invalid browser/native origins, and a declared
`links.origins` entry that no Android `VIEW` intent filter serves. Archive
obsolete OTA artifacts outside `dist-ota` before rerunning; never rewrite the store baseline to silence
a compatibility failure. `web.connect` supports URL paths and grants browser CSP access only;
`http.origins` grants native token access and requires exact origins plus a store build.
Database location remains WARN: the CLI reports `<appSupport>/<host.database>` but cannot prove
an installed phone's migration. Verify adoption on a device.
The `oldest servable bundle` row **passes with a number** rather than warning: it reports the lowest
`requires.bridge` among the bundles a device can still be served — every local release plus the built-in
bundle, with the published floor **not** subtracted, because a floor binds only a device that has already
committed a bundle carrying it (§2.2). It is the number a
retirement turns on (§4.1). For each retired method it also searches every servable bundle's files —
discounting the `METHOD_SINCE` table codegen puts in all of them — and either reports that nothing
references it, naming what a text search cannot prove, or measures the references against the published
floor, which is the only lever that ends the hazard: **WARN** with no floor at all, **WARN** with a count
while any referencing bundle is at or above it (those break on every device), and **PASS** with the
residue stated — an install that never committed that floor is still on an older bundle, and no checkout
can see it — once every referencing bundle is below it. Without that split the WARN was unclearable by
any supported action, and a standing warning is how a build output stops being read. It WARNs instead when `baseline.lastSeq` records a release whose manifest is
not on disk, which is what a fresh clone or a CI release pipeline looks like. A `§8` row whose mapped test
file is gone names the mapping and the prune, since a retirement is what usually deletes it. Git scanning excludes ignored files
and history; unavailable Git is WARN. Rotate exposed keys and audit history separately.

**The `CLI build` digest is not snapshot identity, so never decide from it whether to re-read the
spec.** It is a hash of `valence.mjs` alone: `references/contracts.md` and `SKILL.md` can be rewritten
while it does not move, which is what happened the day §4.8 changed every cold start. After
`create-valence update`, read the files it **names** — it lists each one it refreshed and marks those
two as the spec.

Run `node valence/valence.mjs doctor --tests` before the manual audit, and **keep its stderr**: each
check prints `running <name>` before it starts and `<status> <name> (<ms> ms) <detail>` when it
finishes there, while stdout stays one JSON document whose rows each end with their elapsed
milliseconds. If a wrapper or a session timeout kills the run, the trailing `running <name>` with no
result after it is the only thing that names the check that was still going, and stdout is empty.
Every child command is bounded at 180 s by default — one `flutter test` per mapped layer, `flutter pub deps
--json`, and the whole-checkout Git private-key scan — so `--tests` costs the sum of those bounds in a
large checkout. **A timeout row is not a failing test and must not be reported as one:** it names the
bound and says no assertion ran, and a private-key scan that did not finish is never a clean scan.
`--timeout <seconds>` (1 to 3600, per child command, refused outside that range before the first check
runs, and echoed as the stream's first line `child budget <n>s`) moves the bound when 180 s is wrong for the checkout rather than wrong about the app — the
private-key scan grows with the repository — and then the row names the bound you set. Raising it and
rerunning is a legitimate way to turn a timeout row into a result; reporting the timeout as a pass is
not. Do not run a second Flutter command concurrently; doctor runs one at a time, and a concurrent run is the
usual reason a bound is reached. Report every WARN separately: missing stack/baseline, current seed pairs, dependency resolution, native-value declarations, an intent filter `links.origins` does not declare, and unexecuted section 8 mappings. `.valence/test-matrix.json` maps `bridge`, `loopback`, `updater`, `store-sync`, `integration` to host-relative test files. The package owns its invariants; map app wiring and device evidence rather than duplicating the runtime suite.

For batch reads, use `data.getMany` (since 3, max 500 keys). Read outbox depth from `sync.status`, including deletes; its offline flag is the last attempt, not connectivity. From revision 20, `sync.status` also names the holder of the sync lease (`leaseKind`) and its age (`leaseAgeMs`), both null when a run starting now would not be refused, so a `busy` can be reported rather than only observed; the age counts from when the holder **took** the lease, not from the renewal the host writes after every applied page, so two samples during one hold never decrease and no reported age is ever negative; the host log carries the same facts, the `took the lease` line dates the take-time it recorded as `(dated <n>ms ago)` so the pair of lines brackets the reported hold, and a `took the lease` with no `released` is a lease a torn-down background isolate never gave back. A lease row the **current process** wrote is held whichever side of `now` its timestamp falls, unless it is at least the two-minute TTL ahead: a matching pid is a sibling isolate that is running, and before `0.4.0-beta.0` a clock sampled before the lease transaction's wait made a live lease read as future-dated and let two syncs run over one database. `SyncResult.pending` can be absent on older hosts. Set `ota.channel` before codegen; bundles are channel-neutral. OTA bridge defaults to the recorded store baseline; guard newer calls. Declare older seed schemas under `seedSchemas` and use versioned filenames. Test doubles can opt into `BridgeHandlersDefaults`; production hosts extend `ValenceBuiltins`.

## Stack baseline (verified 2026-12-25 from pub.dev, npm, Flutter release JSON and the Apple and Google policy pages, unless a row gives its own date)

| Item | Version | Note |
|---|---|---|
| `valence` (pub.dev) | 0.5.0 | **The host runtime.** `flutter pub add valence`. It brings `webview_flutter`, `sqflite`, `path_provider`, `cryptography`, `crypto`, `http`, `url_launcher`, `connectivity_plus`, `flutter_secure_storage`, `permission_handler` and `device_info_plus` with it, so a host declares none of those itself. Needs Flutter 3.47 or later and Dart 3.13 (the package's own pubspec floor since 0.5), and `minSdk 24` on Android (`flutter_local_notifications`; checked 2026-12-25). Shares its runtime release version with create-valence, @getvalence/bridge and valence_push. |
| `@getvalence/bridge` (npm) | 0.5.0 | **The web client.** ESM, zero runtime dependencies, Node 22.18+ to run its own tests. App code imports it through the generated `bridge.g.ts`, never directly |
| Flutter / Dart | 3.50.4 / 3.14.4 (stable, 2026-12-21) | Valence's floor stays Flutter 3.47. Flutter 3.50 fails Android builds below AGP 9.1.1, Gradle 9.3.1, Kotlin Gradle plugin 2.4.10 (when applied) or JDK 17, and warns below AGP 9.3.1, Gradle 9.5.0 and KGP 2.4.20 ([Flutter](https://docs.flutter.dev/release/breaking-changes/android-build-tool-minimum-versions)). `sqflite` needs Flutter 3.44 or later |
| webview_flutter | 4.14.1 (2026-07-07) | **default WebView**. `flutter_inappwebview` has had no stable release since 6.1.5 (2024-10-08). `webview_flutter_android` 4.14.1 (2026-08-28) is still the newest ([pub.dev versions](https://pub.dev/packages/webview_flutter_android/versions), checked 2026-12-25) and exposes **no `onRenderProcessGone`**, so a renderer eviction kills the host process on Android (contracts §3, "Renderer loss"); a tripwire test fails when that changes |
| sqflite | 2.4.8 (2026-12-18) | Local store, inside the `valence` package. Drift 2.36.0 is fine if the app already uses it for its own tables |
| cryptography | 2.9.0 (2025-11-21) | Ed25519 verify on the device, inside the `valence` package |
| permission_handler | 13.1.1 (checked 2026-12-25) | OS permission groups, inside the `valence` package; [primary package docs](https://pub.dev/packages/permission_handler). 13.x needs `compileSdk` 37, the package floor, and 13.1.1 needs Dart 3.12 / Flutter 3.44. On Android `status` no longer returns `permanentlyDenied`; only `request()` can. iOS is experimental and untested. |
| device_info_plus | 13.3.0 (checked 2026-10-22) | Android SDK number for permissions mappings; [primary package docs](https://pub.dev/packages/device_info_plus). Requires Kotlin 2.2+, AGP 8.12.1+, Gradle 8.13+, iOS 13+ and Xcode 26.1.1+. |
| flutter_secure_storage | 11.2.0 (2026-09-16) | The bearer token and `secure.*` (§4.4), inside the `valence` package. **v11 wraps an AES-GCM record with a Keystore key instead of the deprecated `EncryptedSharedPreferences`**, and needs `minSdk 23`. `resetOnError` is on, so an undecryptable record is dropped rather than thrown — treat every read as "may be absent" (resolved 2026-10-21) |
| firebase_core / firebase_messaging | 5.3.0 / 17.2.0 (floors, checked 2026-12-25) | §6.4 registration tokens. 5.x / 17.x require `minSdk` 24, Firebase Android BoM 35, Apple SDK 13 and macOS 11. Messaging 17 deprecates `getToken` and `onTokenRefresh` in favour of opt-in FID `register()`; the token API keeps working until a host sets `firebase_messaging_installation_id_enabled`, so hosts must leave it unset. On Android, Messaging 17 delivers `onMessage` only while Dart listens, which `ValencePush.start` does. Firebase is supplied by the optional `valence_push` package; core-only hosts do not resolve it. Push hosts require iOS 15.0. iOS is experimental and untested. Sources: https://pub.dev/packages/firebase_core/changelog, https://pub.dev/packages/firebase_messaging/changelog. |
| workmanager | 0.10.11 (2026-12-23) | Background sync; best effort on iOS. **The app's dependency, not the package's** — `valence` gives you `Valence.backgroundSync(config)` and deliberately does not depend on `workmanager`. 0.10.11 works with and without built-in Kotlin, so the Kotlin Gradle Plugin warning is gone; it needs Flutter 3.44+ ([CHANGELOG](https://pub.dev/packages/workmanager/changelog)). §5.6 specifies the triggers, not the package |
| home_widget | 0.11.0 (2026-12-14) | Optional native value (§6). 0.11.0 is marked breaking (generated widgets gain runtime colors and appearance-aware data); read its [CHANGELOG](https://pub.dev/packages/home_widget/changelog) before upgrading from 0.10 |
| flutter_local_notifications | 23.2.0 (checked 2026-12-25; floor `^23.0.4`) | Built-in local reminders (§6.5), inside the `valence` package, so every Android host carries its build floor even with notifications disabled: `minSdk` 24, core library desugaring with `desugar_jdk_libs` 2.1.4, `compileSdk` 37, AGP 9.1.1, and Gradle 9.3.1. The plugin needs Flutter 3.44+ and Dart 3.12+; Valence requires Flutter 3.47+ and Dart 3.13+. 23.1.0 and 23.2.0 list only web, Windows and Apple setup changes. Sources: the package [CHANGELOG](https://pub.dev/packages/flutter_local_notifications/changelog) and [Gradle setup](https://pub.dev/packages/flutter_local_notifications#gradle-setup). |
| the other §6 packages | **not pinned here** | `share_plus` and `local_auth` are named in contracts §6 with the native setup each needs, but no version in this table has been verified against a primary source. Resolve them with the docs-scout before relying on an API. Observed 2026-10-17: `connectivity_plus 7.3.2` and `flutter_local_notifications 19.x` **cannot resolve together** (`dbus ^0.8.0` vs `^0.7.8`, both through Linux-only transitive deps); that old combination needed `connectivity_plus: ^7.3.1`; the built-in reminder dependency (23.0.4 since 2026-11-25) resolves with 7.3.2 without an override (duplicate guidance corrected 2026-11-04; scoped scout evidence: `docs/dependency-baseline.md` in the Valence source repo). Resolve the §6 packages as a set, not one at a time. Latest observed on 2026-12-25, not a pinned baseline: `share_plus` 13.3.1, `local_auth` 3.0.4 (needs Flutter 3.44+); native setup not re-verified. |
| path_provider_android | ^2.3.1 (floor; resolves 2.3.2, checked 2026-12-26) | Ordinary dependency inside `valence`, propagates to adopters. 2.3.0 switched to JNI; 2.3.1 removes a release-mode `ClassNotFoundException`; 2.3.2 needs Flutter 3.47 / Dart 3.13. JNI brings `jni` 1.3.0, which compiles `libdartjni.so` with CMake and the NDK during the host's Android build (Flutter's default `ndkVersion`). Device-checked 2026-12-26 on the example: an install over a 2.2.23 build reused the same store files, and a release (R8) build opened the store. The old pre-JNI pin is gone. Sources: https://pub.dev/api/packages/path_provider_android and https://raw.githubusercontent.com/flutter/packages/main/packages/path_provider/path_provider_android/CHANGELOG.md. |
| path_provider / url_launcher / connectivity_plus / http | 2.1.7 / 6.3.3 / 7.3.2 / 1.7.0 | |
| @sveltejs/kit / adapter-static | 3.7.0 / 4.0.2 | Kit 3 needs Node 22.17+ and TypeScript 6 or 7.1+ (checked 2026-12-25), and always emits `modulepreload` (one reason we don't use `file://`) |
| Apple App Store Review Guidelines | last updated 2026-10-16 | Guidelines 2.5.2, 2.5.19 (no hidden or dormant features), 4.2, 4.3(b), 4.7.x |
| Apple Developer Program License Agreement (DPLA) | updated 2026-10-13 (checked 2026-12-25) | §3.3.1(B): interpreted code is allowed; it must not change the app's purpose, bypass OS security, or create a storefront |
| Google Play Device and Network Abuse policy | retrieved 2026-12-25 | JS in a webview is exempt; no JS interface on untrusted content; run-time loaded interpreted code must not enable policy violations |

## Gotchas (each has cost someone a day)

- **Native requests are invisible to browser network panels.** `http.request` runs in the host, so use `traceBridge` from `@getvalence/bridge`, or `adb logcat -s flutter`. Debug builds also work with `chrome://inspect`. Check a web app against the [web app checklist](https://getvalence.dev/docs/guides/web-app-checklist/) during init. See [Debugging](https://getvalence.dev/docs/guides/debugging/).

- **Image sharing (§4.11, schema 14).** `share.image` accepts exactly one of padded
  standard base64 `bytes` (128 KiB decoded maximum) or active signed bundle `path`
  (5 MiB), optional plain `fileName` and a caption up to 4096 UTF-8 bytes. PNG/JPEG
  only. Use `has()`; adding it needs codegen and a store build. The runtime validates
  and copies bytes into the native sharing plugin; never write a path-reading app
  handler. `selected` means target selection, not delivery; `dismissed` and
  `unavailable` stay distinct. Pre-14 custom declarations keep their handlers and
  cannot be rewritten to the new signature. iOS is experimental and untested.

- **A random loopback port wipes web storage on every launch**, because the origin includes the port. Use a fixed port per install, derived from `appId` and `installId` and kept below 30000 (§3).
- **Never serve from a port you failed to bind.** Another process may own it, so move to a new port. The nonce is what keeps a stranger's page off the bridge.
- **`file://` breaks ES modules on Android WebView**, and service workers in WKWebView need App-Bound Domains, which break script message handlers. Serve from loopback.
- **iOS kills listening sockets while the app is suspended.** Rebind the same port on resume, or lazily loaded chunks will 404.
- **A webview_flutter `JavaScriptChannel` is visible to every frame.** That's why the navigation lock, no off-origin subframes and `frame-src 'none'` are mandatory, not optional.
- **SvelteKit's entry page has an inline boot script**, so a plain `default-src 'self'` CSP renders a blank app. `valence bundle` hashes inline scripts into `manifest.csp`; the host sends that as a header.
- **Git on Windows rewrites line endings** in the built-in bundle and breaks signatures. `.gitattributes` with `-text` is mandatory.
- **A pull or a push echo must not overwrite a row that has a pending outbox entry**, or user edits vanish (§5.3, §5.5).
- **A token is swapped far more often than a user changes, so the host cannot tell the two apart by itself.** Pass your own opaque `account` id with `auth.setToken` on any app a second person can open. Without it, signing user B in leaves A's rows on the device *and* pushes A's queued writes under B's token, because the host reads the stored token when it makes the request, not when the write was queued. With it, the switch refuses over a non-empty outbox (`E_PENDING`), then clears every writable bucket before storing the new token. Gate the params on `has('auth.account')`, never on `app.info().bridge` (§4.4).
- **Pointing the channel at an older seq doesn't roll anyone back.** Roll forward with a new seq instead.
- **Garbage collection must keep the `pending` and `trial` files.** Otherwise a healthy update 404s and gets marked bad.
- **The update check has to stop on `trial` too, or the rollback never sticks.** While a seq is on trial it is above `current` and `pending` is null, so an unguarded check re-pends the bundle that is failing; after two strikes mark it bad, that stale `pending` promotes it straight back with `trialFails` reset, for ever. Stop on `trial`, drop a `pending` that equals the seq you just marked bad or committed, and never promote a `pending` that is in `bad` (§2.3 step 1, §2.4).
- **§2.3 step 7 is a pull, not a check.** Ordinary sync only fetches the pairs the *active* bundle reads, so a bundle that requires a new `(bucket, schema)` pair has no other way to get it. A host that only checks parks the update for ever: `pending` stays null, the app stops updating, and nothing is logged. Pull the missing pair from `since = 0`, and track synced pairs as a set per bucket — a bucket → schema map lets v1 hide v2 during a bump (§2.3, §5.4).
- **Log every reason the updater stops.** A declined update and a failed one look identical from outside: pointer fetched, manifest verified, then silence. Say which step stopped and what it was waiting for, or the only way to debug a phone that will not update is to read the host's source (§2.3).
- **Background launches must not touch the state machine.** iOS BGTask and workmanager runs `main()` without a UI; only the host widget moves `pending` to `trial`.
- **Flutter asset directories aren't recursive.** Declare `assets/valence/builtin/` and `assets/valence/builtin/files/` separately.
- **sqflite on Android rejects row-returning pragmas through `execute()`.** `PRAGMA journal_mode = WAL` and `busy_timeout` have to go through `rawQuery`, or the app dies on its first launch. `sqflite_common_ffi` accepts both, so every unit test passes while the phone can't start (§5.1).
- **sqflite handles are process-wide, not per isolate.** Closing the database in a `workmanager` run or in `dispose()` breaks the UI isolate's handle. Never close it (§5.1).
- **Declaring the Valence assets breaks `flutter test` until they exist.** Flutter refuses to build an asset bundle for a missing directory, so run `valence seed` and `valence bundle --builtin` before any `flutter` command in a fresh checkout.
- **Seed import warnings:** when a launch logs `seed: import incomplete` or `completion marker not recorded`, use [Seed recovery](https://getvalence.dev/docs/guides/seed-recovery/) to distinguish partial rows from bookkeeping failure and report the next launch's recovery separately.
- **The Android back gesture closes the app from any sub-screen** unless the host wraps its scaffold in `PopScope` and asks the WebView first. `onNavigationRequest` never fires for `history.pushState`, so nothing else in the contract hints that the page has history to go back through (§3).
- **`/_host/` bytes are not yours, so they must never be a document.** That branch serves whatever a camera or a download produced, on the bundle's own origin. Send `nosniff`, `default-src 'none'; sandbox`, and a `Content-Type` from an allow-list of non-scriptable types, and keep `/_host/` out of the main-frame navigation allow-list. A `JavaScriptChannel` is per-WebView, not per-document: a `text/html` or `image/svg+xml` response navigated to directly would read the nonce out of the entry page and get the whole bridge (§3, §7). **Derive that type from the leading bytes, not from the file's extension**: a picker's `imageQuality` is a request, not a guarantee, so a gallery pick can be PNG bytes in a `.jpg` path. A published id is immutable, so a correction is a new id. **Nothing collects these copies, so revoke them:** `valence.revokeHostFile(url)` in the same operation that deletes the row that owned the URL, and `valence.listHostFiles()` to reconcile away a publish whose row never got written. Automatic collection is deliberately absent — the URLs live in rows only the app can read — and a revoked URL 404s without recalling what the WebView already cached.
- **Normalise the request path once before choosing a branch,** and 400 an empty, `.` or `..` segment. `//_host/<id>` does not start with `/_host/` and has no extension, so without that step it falls through to the SPA fallback and returns the entry page with HTTP 200 — the exact failure the reserved prefix exists to remove (§3).
- **The host → JS direction is the half that bites.** A single oversized reply kills the webview; if it dies while a trial is on screen, the ready timer times out, the next launch spends the second strike, and a **healthy** bundle lands in `bad`, which is final — a release rolled back for ever with no crash log. The generated `_ok` caps the reply and returns `E_TOO_LARGE` instead, because it still has the `id`. Clamp `data.list`'s `limit` to 500 host-side and default it to 100: `data.list({bucket})` over a few thousand rows is exactly that failure (§4.2).
- **Measure the bridge cap in UTF-8 bytes, not string length.** A 100,000-character Japanese note is ~300 KB and ~100,000 code units, so a length check waves it through. Both packages do this already. A host that caps inbound size must read the `id` before rejecting, or the page's promise never settles — `@getvalence/bridge` has no per-call timeout (§4.2).
- **Step 7's pull is a sync, so it takes the §5.6 lease.** It runs on the same triggers as the ordinary sync, so without the lease a host runs two syncs over the same pair at once. Failing to acquire is stop-and-log, not a failure. Resume from the pair's own `max_usn`, never a hard-coded `since = 0`, or a flaky link restarts the whole pull on every check for ever (§2.3 step 7).
- **The SPA fallback swallows every host route you put after it.** It answers any extensionless path, so a photo id the host doesn't recognise comes back as HTTP 200 with the entry page's HTML — a blank `<img>` and nothing in either log. Serve the host's own routes under the reserved `/_host/` prefix, *before* the manifest lookup, and hand the page a relative URL because the port moves (§3).
- **Build the web app with an absolute base.** With `base: './'` the entry page asks for `./assets/app.js`; served as the fallback for `/a/b` the webview resolves that to `/a/assets/app.js`, which has an extension and so is a real 404. Cold start always loads `/`, so this only appears on a reload or a back gesture onto a nested route — a blank screen with no error. `valence bundle` warns (§3).
- **`jsonEncode` output is safe to embed in `runJavaScript`** (ES2019 allows U+2028), but never concatenate raw strings into scripts.
- **The updater must compare `requires.bridge` against the generated `hostBridgeVersion`.** A second literal drifts: bump the schema, and the host refuses its own built-in bundle with nothing left to serve — on every install, from first launch. §8 tests that a bundle requiring exactly `hostBridgeVersion` is *accepted*, which is the half everyone forgets.
- **A bundle needs a bridge version the host doesn't have?** Build with `--requires-bridge <old>` and guard newer calls with `has()`. Otherwise older hosts never receive the update.

## Calling an existing backend (section 4.5)

Use the built-in `http.request` (since 4, with 3 providing data.getMany and sync.status) for online text RPC. Add exact trusted origins to `http.origins`, regenerate and ship a new host: `ValenceConfig.httpOrigins` is compiled policy; an OTA CSP cannot broaden it. Default deny all. The package attaches the stored auth token, blocks page credential/transport headers, returns every redirect without following it, caps request bodies at 64 KiB, decompressed responses at compiled http.maxBodyBytes (default 65536, range 1..262144), and headers at 16 KiB, and has a 20-second total deadline. [Response size grants](https://getvalence.dev/docs/guides/http-response-limits/) explains adoption and the separate escaped bridge envelope. A token-bearing 401 emits `auth.expired`. Guard new calls with `has()`. For a cookie-paired CSRF token (the Django/Rails default POST shape), opt one origin into `http.cookieJar` (§4.5.1): it must also be in `http.origins` and HTTPS unless loopback, the host replays that origin cookies and mirrors a named cookie into a named header, and the page still cannot read, set or send one. `doctor` has a `cookie jar` row. Do not write a custom HTTP handler or hide service credentials in the APK.

For API sessions that may survive restart, compiled `http.cookieJar.sessionCookieDays` opts into 1–30 days from receipt; omitted keeps session cookies memory-only. Regenerate and rebuild the host. Restarts never renew the deadline; removing the opt-in revokes stored sessions. See [Persistent sessions](https://getvalence.dev/docs/guides/persistent-sessions/).

For offline use of existing REST APIs, adapt them to sections 5.3 and 5.5; `sync.base` is not an arbitrary REST URL. See `examples/rest-sync-adapter/` and the [backend guide](https://getvalence.dev/docs/guides/your-backend/). Partial pull pages use the last included USN, tombstones persist, pushes deduplicate by id, and retry echoes the current winning row. Keep the durable cursor/id database. Android is tested; iOS is experimental and untested.

For sync or schema-gate failures, use the package runtime: pull progress is distinct from completed pairs, push echoes never move cursors, and step 7 holds its lease through pending publication with a five-second bounded acquisition wait. The v2 database migration preserves queued operations in durable insertion order. Test partial HTTP/static pulls and GC/publication interleavings before claiming an update is safe.

## Adaptive UI setup (contracts §4.7)

When wiring the web UI, read [the accessibility guide](../../../docs/accessibility.md) in the framework repo, or https://getvalence.dev/docs/guides/accessibility/ in an installed skill. Add width=device-width viewport metadata and inset-variable content padding. Do not wrap ValenceApp in SafeArea or double-scale Android text. Preserve optional AppInfo.fontScale and app.appearance from the template; subscribe before ready(). Test 200% text, rotation, keyboard and semantic HTML with TalkBack. Android is the validation target; iOS is experimental and untested.

## Opt-in remote push (contracts §6.4)

Remote push is opt-in in schema 12: `push.token`, passive/explicit `push.permission`, consuming `push.initial`, `push.received`, `push.tapped` and `push.tokenChanged`. Firebase runs only in configured hosts; exact data-only sync hints use the existing native sync without touching OTA state. Android notification images use FCM background display; foreground messages reach the page. **Remote push (FCM) was built and run on Android, end to end. That covers foreground, background, killed-process sync, notification taps and image notifications. Token rotation has not been observed yet. iOS is experimental and untested.** For an app opting in, use the supplied `templates/push_background.dart`, register its top-level entry-point callback before `runApp`, initialize Firebase and install `valence_push`, import `package:valence_push/valence_push.dart` and pass `push: createFirebasePush()` to `Valence.open`. Add Firebase project files/native setup as a store release. Never add service-account credentials. Core 5.3 / Messaging 17.2 keep the registration-token API working while FID registration stays off; never set `firebase_messaging_installation_id_enabled`, because it makes the token API fail. Add `valence_push`, `firebase_core` and `firebase_messaging` from pub.dev, and add only the `com.google.gms.google-services` plugin line to the app Gradle file. In the page, register the token through `http.request` (the host attaches the bearer) after permission, on resume and on `push.tokenChanged`; unlink it before `auth.setToken({token: null})` and re-link on `E_PENDING`; catch `E_UNSUPPORTED`, because `has()` follows the schema, not the installed adapter. On the server, the data-only sync hint and a visible notification are two separate FCM HTTP v1 sends. Read the [push guide](https://getvalence.dev/docs/guides/remote-push/).

Bridge version 6 adds `app.lifecycle` (four states, only changes, `hidden`/`paused` both `background`), `app.online` (OS interface state, **not** reachability), `app.state()`, `sync.done` (the whole `SyncResult` after every completed run, `changed: 0` included, emitted after `sync.changed`) and `bundle.status()` (why the last check stopped, the current full status has twelve reasons, including `needsStoreUpdate`; legacy shapes map that value to `rejected`; keep an unknown-value fallback; never a request). Persist on `background`, not `detached`. Pair `app.online` with `SyncResult.reason` rather than replacing it. `rejected` means a release no device will take; `waitingForData` is the healthy stall four hosts read as "no update", and a stop caused by the app's own `dataSizeCap` is `toobig` rather than that (§4.6). Drive `bundle.status()` from `bundle.updateReady`, which fires for **every** pending bundle and not only an `--urgent` one: polling on resume races the check, so the page otherwise learns about an update one resume late. `urgent` is the release asking to be offered mid-session; `applyUpdate` promotes any `pending` regardless. `has()` takes an **event** name as well as a method name, so gate the feature behind an event rather than the subscription: `on()` on a host that never emits it subscribes and silently never fires (§4.3). `createBridge` takes `EVENT_SINCE` as a **required** second argument, so a stale `bridge.g.ts` fails to build instead of answering `false` for every event. `codegen` also refuses one name declared as both a method and an event, and refuses `data.list`'s `after` without `data.count` — the sibling *is* the gate (§4.2).

Signed update checks retry on foreground live-interface reports, including handovers. Background
reports sync only and leave updates to resume. Use the package host; no schema or handler change is
needed. Treat `bundle.status` reason `offline` as the last attempt at `checkedAt` until another check
completes. For reconnect UI wording and checks, read the
[reconnect guide](https://getvalence.dev/docs/guides/update-reconnect/).

Page a bucket larger than the 500-row clamp with `data.list`'s `after` (the last key of the previous page; version 5), and read its size with `data.count`. Without the cursor a bucket past the clamp has no complete read and a truncated list looks like a short one. `after` is a param on a since-1 method, so gate it on `has('data.count')` — the sibling that ships in the same version — never on `has('data.list')` and never on `app.info().bridge >= 5`, which is the app's *own* schema version and is already above 5 in any app that has added five methods of its own. A built-in may grow an optional param as well as an optional returned field; both stay additive against the recorded store baseline. The database sits at `<appSupport>/<databaseName>` — the directory is fixed, and the package adopts a 0.3 database from the documents directory with its `-wal`/`-shm` sidecars rather than starting empty. A locked open is retried, and `backgroundSync` reports `busy` instead of failing the WorkManager job (§5.1, §5.6).

Task restoration follows the recorded account: switch/sign-out clears route and blob; refresh/adoption retains the live draft. Redraw account-owned page UI after a switch; do not put secrets in state.save. A cold start that carries a launch destination — a pending link, `notify.initial` or `push.initial` — pre-empts the restored route: the host opens `/`, logs which source did it, and keeps the draft, so a page applies one destination under §6.3's rule instead of correcting a third it cannot see.

## Deep-link setup

When an app opens OS links, follow contracts §6.3: compile exact `links.origins`, configure native registrations, install one generated `onLink()` subscription after `connect()`, and test cold/warm and repeated intents. Both halves are mandatory and each fails silently alone — no route at all, or a launch whose URL the host rejects as untrusted — so add them in one commit and let `doctor`'s `deep links` row pair them. `assetlinks` and `aasa` generate website association documents; review and host them separately, and neither overwrites an existing one. A forced Android approval proves delivery only. iOS is experimental and untested.

## OS permissions (contracts §4.9)

When the app needs camera, foreground location, notifications, contacts, Bluetooth, microphone or photos, use the package permissions built-ins (since 10). Compile only its needed `permissions.kinds`, copy the matching schema additions, regenerate, add the matching Android declarations and iOS usage keys/macros, then ship a store build. Read [references/permissions.md](references/permissions.md) for native setup before claiming a grant can be requested. Check silently on startup, request only from an explicit user action, handle all five status strings, and observe resume deltas. Never infer permanent denial from an Android status check. Test denial, settings return and queued/background requests. Do not replace the runtime service with generated handler bodies. iOS is experimental and untested.

When gating grown params or reconstructing sync/update status, read contracts "Schema 15 returned-field additions" and the capability/status guide. Declaring AppInfo.builtins requires current optional params on declared built-ins; old schemas remain supported. Never infer built-in support from the app schema number. Revision 20 adds SyncStatus.leaseKind/leaseAgeMs on the same rules; they are a diagnostic, never a schedule, and lease expiry and takeover are unchanged.

Sync outcomes are an open string set: `ok`, `busy`, `offline`, `unauthorized`, `failed`. A non-200 or invalid protocol response reports `failed`, including a 401 sent to a request without a bearer token. Only a bearer-bearing 401 expires authentication. Partial changes remain applied, queued writes remain available for retry, and incomplete runs never advance the last successful unscoped timestamp. Treat every non-`ok` outcome as incomplete, even when `changed` is positive. See contracts section 5.6.

Store-host update prompts and signed mandatory policies are documented in
[Forcing an update](https://getvalence.dev/docs/guides/forcing-an-update/). Revision 17 adds fixed-destination `app.openStore`,
nullable status fields and a native blocker; older runtimes cannot be forced.

For an existing REST API that must work offline, read contracts §5.5.1 and
[the REST cache guide](https://getvalence.dev/docs/guides/rest-cache/).
Revision 18 `data.cache` requires a compiled `cache` bucket grant; regenerate
and ship a store host. Keep user edits in writable buckets, prune stale cache
keys and discard in-flight API results when accounts change. Cache-only data
does not satisfy OTA synced-pair readiness.

Revision 19 reserves `bundle.check` (no params, void) and `bundle.checked` (`reason: string`, `requiredBridge: int?`). Declare new names at since >= 19 and above the recorded store schema, then regenerate and rebuild. Subscribe to completion before the mount read of bundle.status; await bundle.check for a Retry action. Never auto-apply or loop checks from completion. The completion event is opt-in, unbuffered state; updateReady retains pending-only meaning. Use the attached host coalesced policy path, never the updater alone, for explicit discovery. See contracts 4.6 and docs/bundle-checks.md.

After the lease-clock fix, rebuild the native host: acquisition samples time after its transactional lease read, so a queued read respects a sibling renewal and a new lease starts its TTL after the wait. No generated schema/template or CLI change is required. See contracts §5.6.
