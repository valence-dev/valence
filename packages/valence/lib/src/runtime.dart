import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FlutterView;

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show kDebugMode, defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:url_launcher/url_launcher.dart';

import 'config.dart';
import 'appearance.dart';
import 'cookies.dart';

import 'image_share.dart';
import 'log.dart';
import 'links.dart';
import 'manifest.dart';
import 'native_http.dart';
import 'restoration.dart';

import 'permissions.dart';

import 'notifications.dart';

import 'push.dart';
import 'secure.dart';
import 'server.dart';
import 'state.dart';
import 'store.dart';
import 'sync.dart';
import 'updater.dart';
import 'wire.dart';

export 'config.dart' show ValenceConfig, ValenceSyncMode;
export 'cookies.dart' show ValenceCookieJar, ValenceCookies, secureCookieJarKey;
export 'log.dart' show ValenceLogger, defaultValenceLogger;
export 'links.dart' show ValenceLink, ValenceLinks;
export 'manifest.dart'
    show
        ValenceCheckFailure,
        ValenceFileEntry,
        ValenceManifest,
        checkManifest,
        decodePointer,
        fnv1a32,
        isReservedBundlePath,
        isSafeBundlePath;
export 'native_http.dart' show ValenceHttp, ValenceHttpResponse;
export 'permissions.dart'
    show ValencePermissions, ValencePermissionBackend, valencePermissionKinds;

export 'notifications.dart'
    show ValenceNotifications, ValenceNotificationPlatform;

export 'push.dart' show ValencePush, ValencePushMessage, ValencePushTransport;
export 'secure.dart'
    show ValenceSecure, secureAuthTokenKey, secureAuthAccountKey;
export 'server.dart'
    show HostFile, ValenceServer, hostFileContentTypes, normaliseRequestPath;
export 'state.dart' show ValenceState;
export 'store.dart'
    show
        ValenceOutboxOp,
        ValenceRow,
        ValenceStore,
        defaultListLimit,
        isDatabaseLocked,
        maxListLimit;
export 'sync.dart'
    show
        ValenceSync,
        ValenceSyncKind,
        ValenceSyncReason,
        ValenceSyncResult,
        ValenceSyncStatus;
export 'updater.dart'
    show ValenceBundleReason, ValenceBundleStatus, ValenceUpdater;
export 'wire.dart' show BridgeError, BridgeErrorCode, maxMessageBytes;

/// What `app.info` reports.
final class ValenceAppInfo {
  /// Creates an info record.
  const ValenceAppInfo({
    required this.platform,
    required this.host,
    required this.bridge,
    required this.bundle,
    required this.locale,
    this.fontScale = 1,
    this.builtins = 20,
  });

  /// `android`, `ios`, or whatever `Platform.operatingSystem` says.
  final String platform;

  /// The native app's build number, as passed to [Valence.open].
  final int host;

  /// The host's bridge version. This is the generated `hostBridgeVersion`, never a second literal.
  final int bridge;

  /// The seq of the bundle currently being served.
  final int bundle;

  /// The device locale, for example `en_US`.
  final String locale;

  /// System text scale; optional in old generated bridge schemas (§4.7).
  final double fontScale;

  /// Valence capability revision, independent of the app's bridge schema number.
  final int builtins;
}

/// The host's four lifecycle states (§4.6).
///
/// Four, not Flutter's five: `hidden` and `paused` are one transition to [background] as far as a page is
/// concerned, and emitting both would make a page that counts transitions count two for one backgrounding.
/// The names are the wire values, through `.name`.
enum ValenceLifecycle {
  /// On screen and interactive. Flutter's `resumed`.
  foreground,

  /// Not visible. Flutter's `hidden` and `paused`. The last state with a live page: persist here.
  background,

  /// Visible but not interactive — a notification shade, a permission dialog, an incoming call.
  ///
  /// **Not** backgrounded. A page that pauses a video on this flickers.
  inactive,

  /// The engine is detached from any view. Flutter's `detached`.
  ///
  /// Reported for completeness and usually never delivered: there may be no WebView left to run the
  /// script. Never persist from here.
  detached,
}

/// The current lifecycle and connectivity, for `app.state` (§4.6).
final class ValenceAppState {
  /// Creates a state snapshot.
  const ValenceAppState({required this.lifecycle, required this.online});

  /// Where the app is in its lifecycle.
  final ValenceLifecycle lifecycle;

  /// What the OS says about network *interfaces* — not reachability. See §4.6.
  final bool online;
}

/// What the runtime needs from the widget that owns the WebView.
///
/// [ValenceApp] implements it. An app that builds its own WebView can too.
abstract interface class ValenceHostView {
  /// Runs one script in the WebView, or buffers it until the entry page has loaded.
  void runScript(String script);

  /// Whether a page is loaded and can receive a script *now*.
  ///
  /// The §4.6 state events are dropped rather than buffered when this is false, so the runtime has to be
  /// able to ask. Everything else goes through [runScript] and is flushed when the page finishes.
  bool get pageLoaded;

  /// Reloads the WebView from the server's origin.
  Future<void> reloadPage();

  /// Handles `app.ready` from the page: commits a trial, or does nothing for a `current` page.
  Future<void> handleReady();
}

/// The Valence host runtime.
///
/// Open it once in `main()`, hand it to [ValenceApp], and let the generated bridge handlers delegate the
/// built-in methods to it. Everything the spec calls the host — the loopback server, the updater, the
/// store, sync and the trust boundary — lives behind this object.
///
/// ```dart
/// void main() async {
///   final valence = await Valence.open(valenceConfig);
///   final handlers = AppHandlers(valence);
///   runApp(MaterialApp(
///     home: ValenceApp(
///       valence: valence,
///       dispatch: (raw, nonce) => bridgeDispatch(handlers, raw, nonce: nonce),
///     ),
///   ));
/// }
/// ```
final class Valence {
  /// Task-local UI state. ValenceApp connects this to OS restoration (§4.8).
  final restoration = ValenceRestoration();

  /// `state.save`: small UI state only; never credentials or durable records.
  void stateSave(Object? json) => restoration.save(json);

  /// `state.restore`: the last task-local blob, or null in a fresh task.
  Object? stateRestore() => restoration.restore();

  /// Validates a restored task against secure account state before any route is loaded.
  Future<void> prepareRestoration(int seq) async {
    try {
      restoration.bindAccount(await secure.authAccount());
    } on BridgeError {
      // Public/offline startup must survive a missing Keystore. The snapshot cannot be trusted,
      // but the verified root page can still load without restoring anyone's route or draft.
      restoration.clear();
      _log(
        'restoration: account could not be checked; starting with an empty task snapshot',
      );
    }
    restoration.activate(seq);
    // Android hands an Activity it recreates for a retained task the intent that first started it, so
    // after a background process death the launch link or tap may be one this task already delivered.
    final link = links.pendingLaunchUrl;
    final tap = _notifications?.launchIdentity;
    final pushTap = push?.launchIdentity;
    if (link != null && restoration.wasDelivered('link:$link')) {
      links.discardLaunch();
      _log(
        'restoration: this task already delivered its launch link; not replaying it',
      );
    }
    if (tap != null && restoration.wasDelivered('notification:$tap')) {
      _notifications!.discardLaunch();
      _log(
        'restoration: this task already delivered its launch notification; not replaying it',
      );
    }
    if (pushTap != null && restoration.wasDelivered('push:$pushTap')) {
      push!.discardLaunch();
      _log(
        'restoration: this task already delivered its launch push tap; not replaying it',
      );
    }
    final launch = launchDestination;
    if (launch != null && restoration.route != '/') {
      _log(
        'restoration: a $launch launch destination pre-empts the restored route '
        '${restoration.route}; starting at / and keeping the saved draft',
      );
      restoration.preemptRoute();
    }
  }

  /// Which launch mailbox still holds a tap no page has drained, or null (§4.8).
  ///
  /// The three are checked in a fixed order and the name is for the log only — the host does not
  /// route on any of them. Which destination to *apply* stays the page's decision, across sources,
  /// exactly as §6.3 describes; what this answers is the narrower question the host has to answer
  /// before the page exists, which is whether the route the OS handed back is still the one the user
  /// asked for. All three mailboxes are filled inside `Valence.open`, so this is already settled by
  /// the time the first page loads.
  ///
  /// A link carries a path; a notification or push payload is opaque app data this cannot parse, so
  /// a tap that names no destination at all counts as one. §4.8 states that trade and why the
  /// alternative is worse.
  String? get launchDestination {
    if (links.hasPending) return 'link';
    if (_notifications?.hasInitial ?? false) return 'notification';
    if (push?.hasInitial ?? false) return 'push';
    return null;
  }

  Valence._({
    required this.config,
    required this.state,
    required this.store,
    required this.sync,
    required this.updater,
    required this.secure,
    required this.dir,
    required this.hostBuild,
    required this._log,
  });

  /// Opens the runtime: the data store, the seed import, the state file and the updater.
  ///
  /// Does **not** bind the server and does **not** run any §2.4 transition: those belong to the host
  /// widget, because an iOS background launch must not consume a trial.
  ///
  /// [hostBuild] is your native build number, reported by `app.info` so the web app can tell which store
  /// build it is running on.
  ///
  /// [notificationEventAdapter] replaces warm notification scripts for an app-owned
  /// pre-11 event. Use its generated BridgeEvents builder, or return null to drop.
  /// Cold responses remain consume-once through [ValenceNotifications.initial].
  ///
  /// [afterFrame] replaces the post-frame scheduler for store garbage collection, so a widget
  /// test can run that real database work outside the binding's fake async zone. Leave it null.
  static Future<Valence> open(
    ValenceConfig config, {
    int hostBuild = 0,
    ValenceLogger log = defaultValenceLogger,
    http.Client? client,
    Directory? supportDir,
    Directory? documentsDir,
    ValenceSecure? secure,
    ValencePush? push,
    DatabaseFactory? databaseFactory,
    void Function(Future<void> Function())? afterFrame,
    ValencePermissionBackend? permissionBackend,
    ValenceNotificationPlatform? notificationPlatform,
    String? Function(Map<String, Object?> response)? notificationEventAdapter,
  }) async {
    // `open` is awaited in `main()` **before** `runApp`, and `runApp` is what would otherwise create the
    // binding — but the store's directory (path_provider), the seed (rootBundle) and secure storage all
    // travel over platform channels, which need it. Done here rather than asking every app's `main()` to
    // remember, because forgetting fails only on a device: `flutter_test` always has a binding, so the
    // whole unit suite passes while the first real launch dies with "Binding has not yet been
    // initialized" before a single frame. It is idempotent, and it returns an existing test binding
    // unchanged.
    final trace = StartupTrace(log);
    try {
      trace.start('binding');
      WidgetsFlutterBinding.ensureInitialized();
      trace.start('links');
      final links = ValenceLinks(origins: config.linkOrigins, onOpened: (_) {});
      // Capture the OS intent before directory lookup, seed import or widget creation.
      if (Platform.isAndroid || Platform.isIOS) await links.start();
      trace.start('directories');
      final support = supportDir ?? await getApplicationSupportDirectory();
      final dir = Directory('${support.path}${Platform.pathSeparator}valence');
      await dir.create(recursive: true);
      // ponytail: backup exclusion is platform setup, not a Dart call. iOS needs
      // NSURLIsExcludedFromBackupKey on this directory from AppDelegate, Android needs
      // dataExtractionRules/fullBackupContent. See the package README; a plugin would be the upgrade path.

      // The database lives *outside* valence/, because it holds user data and should be backed up.
      trace.start('store');
      final store = await _openStore(
        config,
        support,
        documentsDir,
        log,
        databaseFactory,
      );
      await store.revokeCachesExcept(
        config.cacheBuckets.difference(config.writableBuckets),
      );
      if (!store.isWal) {
        log(
          'store: journal_mode is "${store.journalMode}", not wal; the concurrency the data layer '
          'assumes is not available on this filesystem',
        );
      }

      trace.start('state');
      final stateFile = File('${dir.path}${Platform.pathSeparator}state.json');
      final state = ValenceState.load(stateFile);
      trace.start('services');
      final keystore = secure ?? ValenceSecure(log: log);
      // §4.4: the stored token is the *fallback*. An app with its own refresh loop in Dart keeps its
      // `authToken` callback and nothing here overrides it, which is what makes this additive for a host
      // that already had one.
      final sync = ValenceSync(
        store: store,
        config: config.authToken == null
            ? config.copyWith(authToken: keystore.authToken)
            : config,
        client: client,
        log: log,
      );
      final updater = ValenceUpdater(
        config: config,
        state: state,
        stateFile: stateFile,
        casDir: Directory('${dir.path}${Platform.pathSeparator}cas'),
        manifestsDir: Directory(
          '${dir.path}${Platform.pathSeparator}manifests',
        ),
        store: store,
        sync: sync,
        readAsset: readAsset,
        client: client,
        log: log,
        afterFrame: afterFrame,
      );

      await updater.restoreStorePolicy();

      final valence = Valence._(
        config: config,
        state: state,
        store: store,
        sync: sync,
        updater: updater,
        secure: keystore,
        dir: dir,
        hostBuild: hostBuild,
        log: log,
      );
      // Before the page can reach `http.request`: a build that dropped its jar, or moved it, must not
      // leave the previous origin's session cookie at rest in the Keystore (§4.5.1).
      await valence.cookies.revoke();
      valence.links = links;
      links.onOpened = (link) => valence.emit(
        eventScript('link.opened', {'url': link.url, 'path': link.path}),
      );
      links.onLaunchDelivered = (url) =>
          valence.restoration.markDelivered('link:$url');
      // The widget attaches later, so route the urgent-update callback through the runtime.
      updater.onUpdateReady = (seq) => valence.onUpdateReady?.call(seq);
      updater.onChecked = () {
        if (config.bundleCheckedEvent) {
          valence._emitState(
            eventScript('bundle.checked', {
              'reason': updater.lastReason.name,
              'requiredBridge': updater.lastRequiredBridge,
            }),
          );
        }
      };
      // §4.4: a rejected token is the page's problem to fix, so it has to reach the page. Buffered like
      // every other event, which matters here because a cold start's first sync beats the entry page.
      sync.onUnauthorized = () =>
          valence.emit(eventScript('auth.expired', const <String, Object?>{}));
      valence.permissions = ValencePermissions(
        kinds: config.permissionKinds,
        isForeground: () =>
            valence._view != null &&
            WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
        backend: permissionBackend,
        log: log,
      );

      if (config.notificationsEnabled) {
        trace.start('notifications');
        valence._notifications = ValenceNotifications(
          directory: Directory('${dir.path}/notifications'),
          emit: valence._notificationEmit,
          eventFields: config.notificationEventFields,
          eventAdapter: notificationEventAdapter,
          icon: config.notificationIcon,
          platform: notificationPlatform,
          log: log,
        );
        valence._notifications!.onLaunchDelivered = (identity) =>
            valence.restoration.markDelivered('notification:$identity');
        await valence._notifications!.initialize();
      }
      trace.start('seed');
      await valence._importSeed();
      valence.push = push;
      if (push != null) {
        trace.start('push');
        push.onLaunchDelivered = (identity) =>
            valence.restoration.markDelivered('push:$identity');
        await push.start(
          emit: valence.emit,
          sync: () async {
            await valence.syncNow();
          },
        );
      }

      trace.complete();
      return valence;
    } catch (_) {
      trace.fail();
      rethrow;
    }
  }

  /// Permission service for the UI isolate, never used by background sync.
  late final ValencePermissions permissions;

  /// The app's configuration.
  final ValenceConfig config;

  /// The live activation state.
  final ValenceState state;

  /// The data store. Never closed, by any isolate.
  final ValenceStore store;

  /// The sync driver.
  final ValenceSync sync;

  /// The updater and the state machine.
  final ValenceUpdater updater;

  /// Keystore- and Keychain-backed storage for the bearer token and the page's own secrets (§4.4).
  final ValenceSecure secure;

  /// The optional §4.5.1 cookie jar. Held for the runtime's lifetime, so one secure-storage read serves
  /// every request rather than one per call. Empty and inert unless the build granted an origin.
  late final ValenceCookies cookies = ValenceCookies(
    jar: config.cookieJar,
    origins: config.httpOrigins,
    secure: secure,
    log: _log,
  );

  /// Deep links captured on UI startup. Background workers do not start this listener.
  late final ValenceLinks links;

  /// Consumes the pending startup route and enables link.opened events (?6.3).
  ValenceLink? linkInitial() => links.initial();

  /// Optional store-configured push adapter. Null means push is unsupported.
  ValencePush? push;

  ValencePush get _push =>
      push ??
      (throw const BridgeError(
        BridgeErrorCode.unsupported,
        'push is not configured',
      ));

  /// FCM registration token for the installation, never an authentication token.
  Future<String?> pushToken() => _push.token();

  /// Checks permission, requesting only on an explicit user action.
  Future<String> pushPermission({bool request = false}) =>
      _push.permission(request: request);

  /// Consumes the pending startup notification tap after the page subscribes.
  Future<ValencePushMessage?> pushInitial() => _push.initial();

  /// `<appSupport>/valence/`. Excluded from device backups by platform setup.
  final Directory dir;

  /// The native build number reported by `app.info`.
  final int hostBuild;

  final ValenceLogger _log;

  ValenceServer? _server;
  ValenceHostView? _view;
  ValenceManifest? _manifest;
  ValenceNotifications? _notifications;
  final _notificationEvents = <String>[];

  /// Store-build opt-in. OTA configuration cannot enable native notification handling.
  ValenceNotifications get notifications =>
      _notifications ??
      (throw const BridgeError(
        BridgeErrorCode.unsupported,
        'local notifications are disabled in this host',
      ));

  void _notificationEmit(String script) {
    if (_view != null) {
      emit(script);
      return;
    }
    if (_notificationEvents.length == 16) _notificationEvents.removeAt(0);
    _notificationEvents.add(script);
  }

  /// Called when a bundle marked `urgent` becomes pending. [ValenceApp] sets it to emit
  /// `bundle.updateReady` into the page, which may then call `bundle.applyUpdate`.
  void Function(int seq)? onUpdateReady;

  /// Custom hosts must wire this to their coalesced discovery AND native policy transition.
  /// ValenceApp owns it while attached; direct updater calls do not enforce the native screen.
  Future<void> Function()? onCheckForUpdate;

  /// Refuses `data.cache` from the page being given up on, and drains the writes already admitted.
  ///
  /// Called by [ValenceApp] before `countFailure`, so the clear that follows cannot be raced by a write
  /// that is already inside `store.cache`. Draining is the same argument [_writesInFlight] makes for an
  /// account switch: refusing new writes is not enough when SQLite may commit an older transaction last.
  Future<void> blockCacheWrites() async {
    _rollingBack = true;
    for (final write in _writesInFlight.toList()) {
      try {
        await write;
      } on Object catch (_) {
        // A write that failed is still a write that is over, which is all this needs.
      }
    }
  }

  /// Lets `data.cache` work again, once the document that replaces the given-up page has started.
  void releaseCacheWrites() => _rollingBack = false;

  /// Explicit discovery, without applying a pending bundle (contracts 4.6).
  Future<void> checkBundleUpdate() async {
    final check = onCheckForUpdate;
    if (_view == null || check == null) {
      throw const BridgeError(
        BridgeErrorCode.unsupported,
        'the attached host does not support explicit update checks',
      );
    }
    await check();
  }

  /// The bound server, once the host widget has started it.
  ValenceServer? get server => _server;

  /// The bundle being served.
  ValenceManifest? get manifest => _manifest;

  /// Attaches the widget that owns the WebView. Called by [ValenceApp].
  void attach(ValenceHostView view, {FlutterView? flutterView}) {
    _view = view;
    _flutterView = flutterView;
    for (final script in _notificationEvents) {
      view.runScript(script);
    }
    _notificationEvents.clear();
  }

  FlutterView? _flutterView;

  double get _fontScale {
    final view =
        _flutterView ?? WidgetsBinding.instance.platformDispatcher.implicitView;
    return view == null
        ? 1
        : ValenceAppearance.fromMediaQuery(MediaQueryData.fromView(view))
              .fontScale;
  }

  /// Detaches only the view being disposed, so it cannot authorize permission prompts.
  void detach(ValenceHostView view) {
    if (identical(_view, view)) {
      _view = null;
      onCheckForUpdate = null;
    }
  }

  /// Records the server and manifest the host widget is serving. Called by [ValenceApp].
  void bound(ValenceServer server, ValenceManifest manifest) {
    _server = server;
    _manifest = manifest;
    server.serveManifest(manifest);
    // The server can delete a rotted CAS file and answer 500, but it cannot re-fetch one: §2.3 step 1
    // stops on `pointer.seq <= current`, so a bundle that is already current never reaches step 6. The
    // updater has to be told where to look (§2.4, "CAS integrity is re-checked lazily").
    updater.repairFrom = () =>
        (manifest: manifest, corrupt: server.corruptHashes);
  }

  /// Forgets the server and the bundle the host widget has just taken down (§2.5).
  ///
  /// Closing the socket is not enough on its own. [ValenceApp] rebinds a server whose liveness probe
  /// fails, because iOS reclaims listening sockets during a suspend — so a *deliberately* closed server
  /// that is still referenced looks exactly like a reclaimed one, and the next resume would put the
  /// bundle back on `127.0.0.1` behind a mandatory store-update block. Dropping the manifest with it
  /// keeps a late `app.ready` from the torn-down page out of [ValenceUpdater.commitTrial].
  void unbound() {
    _server = null;
    _manifest = null;
    updater.repairFrom = null;
  }

  /// §5.2: imports the bundled seed on first launch **and after a host upgrade**, not on every launch.
  ///
  /// `Valence.open` is awaited in `main()` before `runApp`, so the extraction is in front of the first
  /// frame: copying a multi-megabyte asset to disk and attaching it every cold start is exactly the launch
  /// cost §2.4 budgets against. The import itself is idempotent — it only copies rows above the local
  /// `max_usn` for the pair — so the stamp only has to be right about *when the asset could have changed*,
  /// which is a host upgrade.
  Future<void> _importSeed() async {
    if (config.dataSchemas.isEmpty) return;
    final seedPath = '${dir.path}${Platform.pathSeparator}seed.db';
    final seedFile = File(seedPath);
    final ByteData asset;
    try {
      asset = await rootBundle.load(config.seedAsset);
    } on Object catch (e) {
      _log(
        'seed: no bundled seed at ${config.seedAsset} ($e); the app starts with an empty store',
      );
      return;
    }
    // The host build plus the asset length: the build alone misses a seed changed by an OTA-era rebuild
    // at the same version, and the length alone misses a same-size replacement across an upgrade.
    final stamp = '$hostBuild.${asset.lengthInBytes}';
    final done =
        await store.hostPrefGet(_seedStamp) == stamp && seedFile.existsSync();
    if (done) {
      _log(
        'seed: skipped; completion marker matches host build and asset length',
      );
      return;
    }
    try {
      await seedFile.writeAsBytes(asset.buffer.asUint8List(), flush: true);
    } on Object catch (e) {
      _log(
        'seed: could not write $seedPath ($e); existing store retained; '
        'the next launch will retry',
      );
      return;
    }
    try {
      final counts = await store.importSeed(
        seedPath,
        config.dataSchemas,
        additionalSchemas: {
          for (final e in config.seedSchemas.entries)
            if (config.dataSchemas.containsKey(e.key) &&
                !config.writableBuckets.contains(e.key))
              e.key: e.value,
        },
      );
      final moved = counts.values.fold<int>(0, (a, b) => a + b);
      if (moved > 0) _log('seed: imported $counts');
    } on Object catch (e) {
      _log(
        'seed: import incomplete: $e; earlier pairs may have committed; '
        'completion marker unchanged; the next launch will retry',
      );
      return;
    }
    // Retry only the marker, never a row import that already committed. The bound and delay match
    // _openStore; non-lock errors cannot be healed by waiting. A failed marker is safe to retry next
    // launch because importSeed checks each pair's current cursor, not the seed's older snapshot.
    for (var attempt = 0; ; attempt++) {
      try {
        await store.hostPrefSet(_seedStamp, stamp);
        if (attempt > 0) _log('seed: completion marker recorded after retry');
        return;
      } on Object catch (e) {
        if (attempt >= 4 || !isDatabaseLocked(e)) {
          _log(
            'seed: rows imported; completion marker not recorded: $e; '
            'existing rows retained; the next launch will retry',
          );
          return;
        }
        _log(
          'seed: completion marker database locked; retrying in one second '
          'operation=seed.marker attempt=${attempt + 1}',
        );
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  // ===========================================================================
  // Built-in bridge methods. The generated BridgeHandlers implementation delegates to these, so the
  // logic ships in this package and only the schema-shaped marshalling is generated.
  // ===========================================================================

  /// `app.ready`. Commits a trial bundle, if the page serving it is the one that called.
  Future<void> appReady() async {
    final view = _view;
    if (view == null) {
      _log('bridge: app.ready arrived before a host view was attached');
      return;
    }
    await view.handleReady();
  }

  /// The current lifecycle and connectivity. [ValenceApp] keeps them up to date; see [noteLifecycle].
  ///
  /// The optimistic defaults are deliberate. A page only ever runs while the app is on screen, and a host
  /// whose connectivity plugin has not answered yet must not tell the page it is offline — the cost of
  /// being wrong the other way is a UI that refuses to try on a working network.
  ValenceLifecycle _lifecycle = ValenceLifecycle.foreground;
  bool _online = true;

  /// `app.state`. The current values of the `app.lifecycle` and `app.online` events (§4.6).
  ValenceAppState appState() =>
      ValenceAppState(lifecycle: _lifecycle, online: _online);

  /// Records a lifecycle transition and emits `app.lifecycle` if it is a change. Called by [ValenceApp].
  void noteLifecycle(ValenceLifecycle lifecycle) {
    if (_lifecycle == lifecycle) return;
    _lifecycle = lifecycle;
    _emitState(eventScript('app.lifecycle', {'state': lifecycle.name}));
  }

  /// Records connectivity and emits `app.online` if it is a change. Called by [ValenceApp].
  void noteOnline(bool online) {
    if (_online == online) return;
    _online = online;
    _emitState(eventScript('app.online', {'online': online}));
  }

  /// Emits a **state** event, or drops it when no page can receive it (§4.6).
  ///
  /// `app.lifecycle` and `app.online` are state, and §4.2's rule for state is to re-derive rather than
  /// replay: a page that was not loaded calls [appState] on mount and gets the current pair, which is the
  /// answer it wanted. Buffering them would be an unbounded queue — a host whose entry page never loads,
  /// on a device moving between networks, has no bound on how many it collects — holding transitions that
  /// are stale by the time anything reads them. The state is recorded either way, so nothing is lost.
  void _emitState(String script) {
    final view = _view;
    if (view == null || !view.pageLoaded) return;
    view.runScript(script);
  }

  /// `bundle.status`. Why the last update check ended as it did, and what is waiting (§4.6).
  ///
  /// Reads state the host already keeps, so a page may poll it: it never starts a network request.
  ValenceBundleStatus bundleStatus() => ValenceBundleStatus(
    serving: _manifest?.seq ?? 0,
    pending: state.pending,
    trial: state.trial,
    reason: updater.lastReason,
    offered: updater.lastOffered,
    checkedAt: updater.lastCheckedAt,
    requiredBridge: updater.lastRequiredBridge,
    minHost: updater.minHost,
  );

  /// Reads the pending manifest's signed urgency without changing the synchronous API.
  Future<ValenceBundleStatus> bundleStatusWithUrgency() async {
    final pending = state.pending;
    final urgent = pending == null
        ? null
        : await updater.pendingUrgent(pending);
    final status = bundleStatus();
    return ValenceBundleStatus(
      serving: status.serving,
      pending: status.pending,
      trial: status.trial,
      reason: status.reason,
      offered: status.offered,
      checkedAt: status.checkedAt,
      urgent: status.pending == pending ? urgent : null,
      requiredBridge: status.requiredBridge,
      minHost: status.minHost,
    );
  }

  /// `app.info`.
  ValenceAppInfo appInfo() => ValenceAppInfo(
    platform: Platform.operatingSystem,
    host: hostBuild,
    bridge: config.bridgeVersion,
    bundle: _manifest?.seq ?? 0,
    locale: Platform.localeName,
    fontScale: _fontScale,
  );

  /// The schema `data.*` resolves [bucket] against.
  ///
  /// A writable bucket is always schema 1. A read-only bucket uses the schema the **active bundle's**
  /// manifest requires, so the old UI keeps reading its own schema and a failed trial reverts with its
  /// data intact (§5.4).
  int schemaFor(String bucket) {
    if (config.writableBuckets.contains(bucket)) return 1;
    final fromManifest = _manifest?.requiresData[bucket];
    if (fromManifest != null) return fromManifest;
    final fromConfig = config.dataSchemas[bucket];
    if (fromConfig != null) return fromConfig;
    throw BridgeError(
      BridgeErrorCode.params,
      'unknown bucket "$bucket"; declare it under "data" or "writable" in valence.config.json',
    );
  }

  /// `data.get`.
  Future<Object?> dataGet(String bucket, String key) =>
      store.get(bucket, schemaFor(bucket), key);

  /// `data.getMany`, using the active bundle's schema just like [dataGet].
  Future<List<ValenceRow>> dataGetMany(String bucket, List<String> keys) =>
      store.getMany(bucket, schemaFor(bucket), keys);

  /// `sync.status`. A local snapshot; never starts a network request.
  Future<ValenceSyncStatus> syncStatus() => sync.status();

  /// `data.list`. The host clamps `limit`, rather than trusting the page (§4.2).
  ///
  /// [after] resumes strictly after that key, which is how a page reads a bucket larger than the clamp.
  Future<List<ValenceRow>> dataList(
    String bucket, {
    String? prefix,
    int? limit,
    String? after,
  }) => store.list(
    bucket,
    schemaFor(bucket),
    prefix: prefix,
    limit: limit,
    after: after,
  );

  /// `data.count`. Live rows only, resolved against the same schema as [dataList].
  Future<int> dataCount(String bucket, {String? prefix}) =>
      store.count(bucket, schemaFor(bucket), prefix: prefix);

  /// `data.put`. A null [value] is the delete. Refuses a bucket that is not writable.
  ///
  /// For disposable REST responses in read-only buckets use [dataCache] instead.
  Future<void> dataPut(String bucket, String key, Object? value) async {
    if (!config.writableBuckets.contains(bucket)) {
      throw BridgeError(
        BridgeErrorCode.denied,
        '"$bucket" is not a writable bucket; add it to "writable" in valence.config.json',
      );
    }
    // Refused here, at the trust boundary, and not only by a server. A key that a server maps into a URL
    // path cannot be pushed: `.` and `..` are the two values `encodeURIComponent` leaves alone, so they
    // resolve away as dot segments and the write lands on the collection or the root. A server that
    // rejects the batch for it — as the reference adapter does — then rejects the *same* queued write on
    // every later run, because push is replayed from the outbox: one bad key and no write in that bucket
    // ever reaches the server again, with no method the page could use to clear it (§5.5).
    if (key == '.' || key == '..') {
      throw BridgeError(
        BridgeErrorCode.params,
        '"$key" is not a usable key; a server cannot address it',
      );
    }
    // Checked here, and the put started in the same synchronous step, so there is no await between the
    // two for a switch to begin in. See [_switchingAccount].
    if (_switchingAccount) {
      throw BridgeError(
        BridgeErrorCode.internal,
        'an account change is in progress and this write would belong to neither account; nothing '
        'was written, so make the write again once auth.setToken settles (contracts §4.4)',
      );
    }
    final write = store.put(
      bucket,
      key,
      value,
      opId: ValenceState.newInstallId(),
    );
    _writesInFlight.add(write);
    try {
      await write;
    } finally {
      _writesInFlight.remove(write);
    }
    // Fire and forget: a local write is durable the moment the transaction commits, and the page must not
    // wait on the network for it.
    unawaited(
      syncNow(buckets: [bucket]).catchError((Object e) {
        _log('sync: background push for $bucket failed: $e');
        return const ValenceSyncResult([], 0, true, ValenceSyncReason.offline);
      }),
    );
  }

  /// `data.cache`: disposable, schema-scoped REST data; never queued for sync (§5.5.1).
  /// A null [value] evicts only the overlay, revealing any server row underneath.
  Future<void> dataCache(String bucket, String key, Object? value) async {
    final schema = schemaFor(bucket);
    if (config.writableBuckets.contains(bucket)) {
      throw const BridgeError(
        BridgeErrorCode.denied,
        'data.cache requires a read-only bucket',
      );
    }
    if (!config.cacheBuckets.contains(bucket)) {
      throw const BridgeError(
        BridgeErrorCode.denied,
        'data.cache requires a compiled cache bucket grant',
      );
    }
    if (key == '.' || key == '..') {
      throw const BridgeError(
        BridgeErrorCode.params,
        'data.cache refuses dot-segment keys',
      );
    }
    if (_switchingAccount) {
      throw const BridgeError(
        BridgeErrorCode.internal,
        'an account change is in progress; cache again once auth.setToken settles',
      );
    }
    if (_rollingBack) {
      throw const BridgeError(
        BridgeErrorCode.denied,
        'this bundle has been given up on and its cache is being dropped; the page that replaces '
        'it will fetch again (contracts §5.5.1)',
      );
    }
    // Join synchronously, before an account transition can start. Its clear waits for this write.
    final write = store.cache(bucket, schema, key, value);
    _writesInFlight.add(write);
    try {
      await write;
    } finally {
      _writesInFlight.remove(write);
    }
  }

  /// The last `max_usn` each pair was reported to the page with, so a run can re-derive `sync.changed`.
  final Map<String, int> _lastSeenUsn = {};

  /// `sync.now`, and every run the host makes on its own.
  ///
  /// The reporting lives here rather than in the host widget because `data.put`'s push goes straight
  /// through this method: a run reported only by the widget's own triggers would leave the page's
  /// freshness line untouched by the writes the page itself made, which is most of what moves an outbox.
  /// The background isolate is the one run that cannot be reported — [backgroundSync] is static and has
  /// no page to reach (§4.6).
  Future<ValenceSyncResult> syncNow({List<String>? buckets}) async {
    final result = await sync.run(
      readSchemas: _manifest?.requiresData ?? config.dataSchemas,
      only: buckets,
    );
    await _reportSync(result);
    return result;
  }

  /// Emits `sync.changed` and then `sync.done` for one completed run (§4.6).
  ///
  /// The order is the contract: the page refetches what moved before it is told the run finished.
  /// `sync.changed` is re-derived rather than replayed — each pair's `max_usn` against the last value the
  /// page was told — because a background run cannot reach the WebView at all (§4.2, §5.6).
  Future<void> _reportSync(ValenceSyncResult result) async {
    try {
      final moved = <String>[];
      final schemas = _manifest?.requiresData ?? config.dataSchemas;
      for (final bucket in {
        ...result.buckets,
        ...schemas.keys,
        ...config.writableBuckets,
      }) {
        final schema = config.writableBuckets.contains(bucket)
            ? 1
            : schemas[bucket] ?? 1;
        final usn = await store.maxUsn(bucket, schema);
        if (_lastSeenUsn[bucket] != usn) {
          _lastSeenUsn[bucket] = usn;
          moved.add(bucket);
        }
      }
      if (moved.isNotEmpty) {
        emit(eventScript('sync.changed', {'buckets': moved}));
      }
      // Every completed run, `changed: 0`, `busy` and `unauthorized` included — that is the whole point:
      // "nothing moved" is the answer a freshness line needs and the one `sync.changed` never sends.
      emit(eventScript('sync.done', {'result': result.toJson()}));
    } on Object catch (e) {
      // Reporting a run must never fail the run: the data is already committed.
      _log('sync: could not report the run: $e');
    }
  }

  /// The pref recording which seed has already been imported (§5.2).
  static const _seedStamp = 'valence.seed.imported';

  /// `prefs.get`. The page may not read the host's own keys.
  ///
  /// The `valence.` refusal lives in [ValenceStore.prefGet], not here, so it also covers an app that
  /// defines its own settings method and reaches the store directly (§4.2). The runtime's own keys go
  /// through `hostPrefGet`/`hostPrefSet`.
  Future<String?> prefsGet(String key) => store.prefGet(key);

  /// `prefs.set`. The page may not write the host's own keys. See [prefsGet].
  Future<void> prefsSet(String key, String? value) => store.prefSet(key, value);

  /// `secure.get`. The page may not read the host's own keys, the stored token among them (§4.4).
  Future<String?> secureGet(String key) => secure.get(key);

  /// `secure.set`. A non-null value: [secureDelete] is the only delete.
  Future<void> secureSet(String key, String value) => secure.set(key, value);

  /// `secure.delete`.
  Future<void> secureDelete(String key) => secure.delete(key);

  Future<void> _authTail = Future<void>.value();

  /// Raised for the whole of an account transition (§4.4), including the wait for the sync lease.
  ///
  /// The lease orders a switch against *sync*, and nothing ordered it against a local write:
  /// [dataPut] takes no lease, and bridge messages dispatch concurrently, so a `data.put` from the
  /// previous account's page could commit after [ValenceStore.clearWritable] and be pushed under the
  /// next account's token. A write that arrives while this is up is refused rather than delayed —
  /// held and applied afterwards it would simply land in the new account's outbox, which is the same
  /// cross-account write by a slower route.
  bool _switchingAccount = false;

  /// Set while a given-up trial is being replaced, so its page cannot refill the cache (§5.5.1).
  ///
  /// `countFailure` deletes the overlays the trial wrote, but the trial's document is still on screen
  /// and still dispatching: the clear, the state save and the bundle swap are all awaits, and a REST
  /// response that lands in any of them calls `data.cache` and writes the trial's shapes straight back.
  /// `current` then comes up and reads them, which is precisely what §2.4's "data intact" forbids and
  /// what clearing the cache exists to prevent. Down again when the replacement document starts.
  bool _rollingBack = false;

  /// Local writes whose transaction may not have committed yet.
  ///
  /// Refusing new writes is not enough on its own: a put that started before [_switchingAccount] went
  /// up still has a transaction to run, and SQLite is free to commit it *after* the clear's. A switch
  /// waits for these to settle first, and none can join while the flag is up.
  final Set<Future<void>> _writesInFlight = {};

  /// `auth.setToken`. A null [token] clears it. The host attaches it to every user-bucket request (§4.4).
  ///
  /// [account] is the app's own opaque id for the user. Recording a **different** one, or signing out
  /// with one recorded, is an account switch: it refuses to run over queued writes unless
  /// [discardPending] is set, and then clears every writable bucket before the new token is stored.
  /// An app that never passes [account] keeps the 0.3 behaviour — the token changes and no row moves.
  Future<void> authSetToken(
    String? token, {
    String? account,
    bool discardPending = false,
  }) {
    final result = _authTail.then(
      (_) => _setAuthToken(
        token,
        account: account,
        discardPending: discardPending,
      ),
    );
    // A refused switch must not poison the queue for the user's next attempt.
    _authTail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  Future<void> _setAuthToken(
    String? token, {
    String? account,
    required bool discardPending,
  }) async {
    final next = (account == null || account.isEmpty) ? null : account;
    // `null` only. An empty string clears the token exactly as it did before R13 — a refresh loop that
    // yields '' on failure, or an app's uninitialised state field, must not be read as "this is a
    // different person" and destroy the user's local data.
    final signOut = token == null;
    final recorded = await secure.authAccount();
    // The *recorded* id changing is the switch. A first id with none recorded is an adoption: that is an
    // app upgrading to this shape with its current user signed in, and wiping there would destroy the
    // data of the user holding the phone. Signing out counts only once an id is recorded, so no app gets
    // a wipe it did not ask for by upgrading its host.
    final switching =
        recorded != null && (signOut || (next != null && next != recorded));
    if (!switching) {
      await _storeToken(token, signOut: signOut, next: next);
      restoration.bindAccount(
        signOut ? null : next ?? recorded,
        adopt: recorded == null && !signOut,
      );
      return;
    }
    await _switchAccount(
      token,
      from: recorded,
      to: signOut ? null : next,
      discardPending: discardPending,
    );
  }

  /// Writes the token, and the recorded id when the call named one.
  ///
  /// Clear the id on sign-out, so the next sign-in of a *third* account is an adoption rather than a
  /// second wipe of data that is already gone. On a switch the new id replaces it; on a refresh it is
  /// unchanged; an app that passes no id at all leaves whatever was recorded alone, which is what makes
  /// a Dart-side refresh loop calling authSetToken(newToken) harmless.
  Future<void> _storeToken(
    String? token, {
    required bool signOut,
    required String? next,
  }) async {
    // Identity first, token second — the same order as [_switchAccount], and for the same reason.
    // Secure storage writes one key at a time, so a keystore failure or a process death between the
    // two writes has to leave the *safe* half committed. On an adoption (nothing recorded yet) the
    // unsafe order loses the id and keeps the token: a later sign-in as somebody else then still sees
    // no recorded id, so it is another adoption rather than a switch, and the first account's rows and
    // queued writes survive under the second account's token. Recording first means that failure
    // leaves the id with the token it already had, and the next different account is a real switch.
    // §4.5.1: the jar goes with the token on *every* sign-out, including the one that is not an account
    // switch because no id was ever recorded — those cookies are still the credentials of the user who
    // just left. A refresh (same account, new bearer) must leave them alone.
    //
    // **Before** the token writes, for the reason §5.3 gives for clearing rows first: the failure
    // between the two steps has to be the recoverable one. A Keystore that cannot delete the jar throws
    // here, so nothing is signed out and the user still holds their own cookies. The other order leaves
    // the token gone and the cookies on disk, where the next sign-in — an adoption, because the id went
    // with the token — would carry the previous user's session under the new user's bearer.
    if (signOut) await cookies.clear();
    if (signOut) {
      await secure.setAuthAccount(null);
    } else if (next != null) {
      await secure.setAuthAccount(next);
    }
    await secure.setAuthToken(token);
  }

  /// The §4.4 switch: clear, then store, **both** under the §5.6 sync lease.
  Future<void> _switchAccount(
    String? token, {
    required String from,
    required String? to,
    required bool discardPending,
  }) async {
    // Up before the lease wait, not after it: the five seconds below are part of the transition, and a
    // write admitted during them is a write this switch cannot attribute to either account.
    _switchingAccount = true;
    try {
      await _switchAccountUnderGuard(
        token,
        from: from,
        to: to,
        discardPending: discardPending,
      );
    } finally {
      _switchingAccount = false;
    }
  }

  Future<void> _switchAccountUnderGuard(
    String? token, {
    required String from,
    required String? to,
    required bool discardPending,
  }) async {
    // A push in flight has already read the old token, and its acknowledgements would land after the
    // wipe — re-creating rows of the account that just left. The lease is the only thing that orders us
    // against it, so failing to take it fails the switch rather than clearing underneath one.
    final wait = Stopwatch()..start();
    var acquired = await sync.acquireLease();
    while (!acquired && wait.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      acquired = await sync.acquireLease();
    }
    if (!acquired) {
      throw BridgeError(
        BridgeErrorCode.internal,
        'a sync is running and did not finish within five seconds; nothing was changed, so call '
        'auth.setToken again',
      );
    }
    try {
      // Snapshot and drain: every write that was already running gets to finish before the clear, and
      // the guard stops any new one joining, so one pass is enough. A write that failed is still a
      // write that is over, which is all this needs.
      for (final write in _writesInFlight.toList()) {
        try {
          await write;
        } on Object {
          // Its own caller already has the error; here it only has to be finished.
        }
      }
      final (rows, ops) = await store.clearWritable(
        config.writableBuckets,
        discardPending: discardPending,
      );
      _log(
        'auth: account switch from "$from" to ${to == null ? 'signed out' : '"$to"'} cleared $rows '
        'row(s) and $ops queued write(s) from ${config.writableBuckets.length} writable bucket(s)',
      );
      // A writable bucket the app has since dropped from its config keeps its rows here, because the
      // clear can only name the buckets it is told about. Say so: those rows belong to the account that
      // just left, and the page can still read them.
      final known = {
        ...config.writableBuckets,
        ...config.dataSchemas.keys,
        ...?_manifest?.requiresData.keys,
      };
      final orphans = [
        for (final b in (await store.allPairs()).keys)
          if (!known.contains(b)) b,
      ];
      if (orphans.isNotEmpty) {
        _log(
          'auth: ${orphans.join(', ')} hold rows and are in neither "writable" nor "data"; the switch '
          'could not clear them, so the previous account is still readable there',
        );
      }
      // Inside the lease: a sync starting between the clear and the token write would pull the previous
      // account's rows straight back under the previous account's token, because the header is built
      // per request, and the new token would then be stored over them.
      // Secure storage writes one key at a time. Remove A's bearer before recording B, then write
      // B's bearer only after B's identity is durable. Every crash/failure between these writes leaves
      // no token, never B's credentials under A's identity (which would also restore A's task draft).
      // Before the token writes, like the rows and for the same reason (§4.5.1): a Keystore that
      // cannot delete the jar throws here, leaving A signed in with A's own cookies, rather than
      // leaving them on disk for B to inherit.
      await cookies.clear();
      await secure.setAuthToken(null);
      await secure.setAuthAccount(to);
      restoration.bindAccount(to);
      await secure.setAuthToken(token);
    } finally {
      await sync.releaseLease();
    }
    // The page may be showing the rows that just went. sync.changed is the event it already listens to
    // for that, and re-deriving it costs nothing here: every writable bucket is empty now.
    for (final bucket in config.writableBuckets) {
      _lastSeenUsn[bucket] = 0;
    }
    if (config.writableBuckets.isNotEmpty || config.cacheBuckets.isNotEmpty) {
      emit(
        eventScript('sync.changed', {
          'buckets': {
            ...config.writableBuckets,
            ...config.cacheBuckets,
          }.toList(),
        }),
      );
    }
  }

  /// `auth.hasToken`. Whether a token is stored — the only thing the page may learn about it.
  Future<bool> authHasToken() => secure.hasAuthToken();

  /// `auth.account`. The opaque id last passed to [authSetToken], or null.
  ///
  /// Also the gate for the `account` and `discardPending` params, which have no `since` of their own:
  /// `has('auth.account')` is false on exactly the hosts that would reject them with `E_PARAMS` (§4.4).
  Future<String?> authAccount() => secure.authAccount();

  /// `http.request`: online text RPC restricted to the host's compiled origins (§4.5).
  Future<ValenceHttpResponse> httpRequest({
    required String url,
    String? method,
    Object? headers,
    String? body,
  }) => ValenceHttp(
    origins: config.httpOrigins,
    maxBodyBytes: config.httpMaxBodyBytes,
    cookies: cookies,
    token: config.authToken ?? secure.authToken,
    onUnauthorized: () =>
        emit(eventScript('auth.expired', const <String, Object?>{})),
    // The same value `app.online` reports, read at the moment the request failed rather than
    // sampled by the page from a second source at some other instant (§4.5, §4.6).
    online: () => _online,
  ).request(url: url, method: method, headers: headers, body: body);

  late final _imageShare = ValenceImageShare(
    manifest: () => manifest,
    casDir: updater.casDir,
  );

  /// `share.image`: bounded PNG/JPEG bytes or an active signed bundle path (§4.11).
  Future<String> shareImage({
    String? bytes,
    String? path,
    String? fileName,
    String? caption,
  }) => _imageShare.share(
    bytes: bytes,
    path: path,
    fileName: fileName,
    caption: caption,
  );

  /// `app.openStore`. Destination is compiled configuration, never page input.
  Future<void> openStore() async {
    final url = storeUrl;
    if (url == null) {
      throw const BridgeError(
        BridgeErrorCode.unsupported,
        'store destination is not configured',
      );
    }
    await openExternal(url.toString());
  }

  /// The platform store URL from store-compiled identity.
  Uri? get storeUrl => valenceStoreUrl(config, defaultTargetPlatform.name);

  /// `open.external`. Only `https:`, `mailto:` and `tel:` leave the app.
  Future<void> openExternal(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !const {'https', 'mailto', 'tel'}.contains(uri.scheme.toLowerCase())) {
      throw BridgeError(
        BridgeErrorCode.denied,
        'open.external accepts https, mailto and tel only, not "$url"',
      );
    }
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw BridgeError(
        BridgeErrorCode.internal,
        'nothing on this device could open $url',
      );
    }
  }

  /// `bundle.applyUpdate`. A full trial promotion, then a reload (§2.4).
  Future<void> applyUpdate() async {
    if (kDebugMode && const String.fromEnvironment('VALENCE_DEV_URL') != '') {
      _log('dev: bundle.applyUpdate skipped; pending bundles are not promoted');
      return;
    }
    final seq = await updater.applyUpdate();
    if (seq == null) return;
    await _view?.reloadPage();
  }

  // ===========================================================================
  // For app code
  // ===========================================================================

  /// Runs an event script in the WebView, buffering it until the entry page exists.
  ///
  /// `window.__valence` does not exist until the entry page has loaded, so an event emitted before that
  /// is silently dropped — and the interesting ones arrive exactly then. Pass a generated builder:
  ///
  /// ```dart
  /// valence.emit(BridgeEvents.syncChanged(buckets: ['plants']));
  /// ```
  void emit(String script) {
    // Every event funnels through here, a built-in's and a plugin's alike (§4.10), so this is where the
    // §4.2 cap belongs. `replyOk`/`replyError` are bounded because an oversized string through the
    // platform channel overruns Binder's shared transaction buffer and kills the WebView — and a
    // WebView death while a trial bundle is on screen spends a strike, so an oversized *event* can get
    // a perfectly healthy bundle marked bad. Every built-in payload is host-bounded and small; a
    // plugin's is whatever the plugin chose to emit, which is what made this reachable.
    if (utf8.encode(script).length > maxMessageBytes) {
      _log('event: dropped an envelope over $maxMessageBytes bytes of UTF-8');
      return;
    }
    _view?.runScript(script);
  }

  /// Writes bytes under the server's reserved `/_host/` prefix and returns the relative URL.
  ///
  /// This is the only path from native bytes to the page: the bridge carries JSON only, capped at
  /// [maxMessageBytes] in each direction (§4.2).
  Future<String> publishHostFile(
    List<int> bytes, {
    required String contentType,
  }) {
    final server = _server;
    if (server == null) {
      throw BridgeError(
        BridgeErrorCode.internal,
        'the loopback server is not bound yet',
      );
    }
    return server.publishHostFile(bytes, contentType: contentType);
  }

  /// Revokes a publication made by [publishHostFile]: its bytes and MIME sidecar are deleted.
  ///
  /// [url] is the relative URL that call returned, which is what the app's own rows hold. Returns whether
  /// a copy was there to delete, so revoking twice is not an error.
  ///
  /// Call it in the **same operation** that deletes the row or file that owned the URL: nothing collects
  /// these copies on its own, and a host-side sweep cannot be added safely, because the URLs live in rows
  /// only the app can read (§3). A revoked URL 404s, but a document that already loaded it may keep
  /// rendering it from the WebView's cache — this reclaims disk, it is not secure erasure.
  Future<bool> revokeHostFile(String url) {
    final server = _server;
    if (server == null) {
      throw BridgeError(
        BridgeErrorCode.internal,
        'the loopback server is not bound yet',
      );
    }
    return server.revokeHostFile(url);
  }

  /// Every `/_host/` publication still on disk, to reconcile against the app's own rows (§3).
  ///
  /// For the copies no delete path can reach: a publish whose owning row never got written. Compare this
  /// with the app's rows and [revokeHostFile] what nothing references.
  Future<List<HostFile>> listHostFiles() {
    final server = _server;
    if (server == null) {
      throw BridgeError(
        BridgeErrorCode.internal,
        'the loopback server is not bound yet',
      );
    }
    return server.listHostFiles();
  }

  /// How many local writes are still waiting to sync, across every writable bucket.
  Future<int> pendingWrites() => store.pendingWrites();

  /// Runs a sync from a background isolate.
  ///
  /// Call `DartPluginRegistrant.ensureInitialized()` first, and open the store on the same path — each
  /// isolate gets the same plugin-side connection back, and **no isolate may close it** (§5.1). This runs
  /// sync only: it never touches the state machine, because a background launch must not consume a trial.
  ///
  /// [kind] is recorded in the §5.6 lease and reported by `sync.status`, so a page and a log can tell a
  /// periodic run from a push-woken one. A host whose push transport calls this passes
  /// [ValenceSyncKind.push]; the default is the periodic job this method was written for.
  static Future<ValenceSyncResult> backgroundSync(
    ValenceConfig config, {
    ValenceLogger log = defaultValenceLogger,
    http.Client? client,
    Directory? supportDir,
    Directory? documentsDir,
    ValenceSecure? secure,
    DatabaseFactory? databaseFactory,
    ValenceSyncKind kind = ValenceSyncKind.background,
  }) async {
    final support = supportDir ?? await getApplicationSupportDirectory();
    final ValenceStore store;
    try {
      store = await _openStore(
        config,
        support,
        documentsDir,
        log,
        databaseFactory,
      );
    } on Object catch (e) {
      // A background run that cannot even open the store has not observed anything, and the UI isolate
      // holding the file is itself about to sync. `busy` is the honest answer and the one the page's
      // freshness line already knows how to not lie about; a throw would be a WorkManager FAILURE instead.
      if (!isDatabaseLocked(e)) rethrow;
      log(
        'sync: the UI isolate holds the database, so this background run did not start '
        'kind=${kind.name}',
      );
      return const ValenceSyncResult([], 0, false, ValenceSyncReason.busy);
    }
    // The same token the UI isolate uses (§4.4). There is no page to tell about a 401 here, so
    // `onUnauthorized` stays null and the log line is the record.
    final keystore = secure ?? ValenceSecure(log: log);
    final sync = ValenceSync(
      store: store,
      config: config.authToken == null
          ? config.copyWith(authToken: keystore.authToken)
          : config,
      client: client,
      log: log,
      kind: kind,
    );
    // The active manifest is not loaded in a background isolate, so the configured schemas are what this
    // can follow. They are the schemas the store build reads, which is the conservative choice.
    //
    // Traced on the way out as well as inside `run`: a WorkManager cancellation tears the isolate down
    // with no `finally` to run, so "entered" with no "left" is what a lease this run failed to release
    // looks like in the log — which is the evidence C F-44 spent four iterations unable to produce.
    diagnosticLog(
      log,
      'sync: background isolate entered kind=${kind.name} pid=$pid',
    );
    try {
      return await sync.run(readSchemas: config.dataSchemas);
    } on Object catch (e) {
      // A backstop, not the classifier. `run` decides between `busy` and `failed` itself, because only it
      // knows whether the lease was taken and what had already been pulled — a distinction this frame
      // cannot make and must not guess at. What is left for here is the lock that escapes *around* the
      // run: releasing the lease, or reading the outbox count on the way out. Work was done by then, so
      // `failed` is the honest answer, and reporting beats throwing for the same reason the locked open
      // above reports: a WorkManager FAILURE buys an exponential backoff for a condition that clears in
      // seconds, on a job Android has already rescheduled (K F-80). Non-locks still reach the job.
      if (!isDatabaseLocked(e)) rethrow;
      log(
        'sync: the database was locked finishing this background run, so its result is incomplete '
        'kind=${kind.name} pid=$pid',
      );
      return const ValenceSyncResult([], 0, false, ValenceSyncReason.failed);
    } finally {
      // Observational, so a throwing sink cannot turn a completed background sync into a WorkManager
      // FAILURE — and cannot be the reason the lease it is tracing goes unreleased.
      diagnosticLog(
        log,
        'sync: background isolate left kind=${kind.name} pid=$pid',
      );
    }
  }

  /// Opens the store at `<appSupport>/<databaseName>`, adopting a 0.3 database left in the application
  /// *documents* directory first.
  ///
  /// 0.3's contract never named a directory — §5.1 said only that the database lives outside `valence/` —
  /// so a conforming 0.3 host could have used either `path_provider` directory, and on Android those are
  /// different places (`files` and `app_flutter`). 0.4 fixes the choice to appSupport, which would
  /// otherwise create an empty database beside a full one and present a fresh install to a user whose
  /// data is still on disk. `host.database` cannot fix it: it names the file, not the directory.
  ///
  /// The package does this rather than the app because it is the only component that knows nothing else
  /// holds the file open yet.
  static Future<ValenceStore> _openStore(
    ValenceConfig config,
    Directory support,
    Directory? documentsDir,
    ValenceLogger log,
    DatabaseFactory? factory,
  ) async {
    final path =
        '${support.path}${Platform.pathSeparator}${config.databaseName}';
    if (!File(path).existsSync()) {
      await _adoptLegacyDatabase(path, config.databaseName, documentsDir, log);
    }
    // A locked open is retried rather than thrown. The schema upgrade takes `BEGIN EXCLUSIVE`, and the
    // launch that runs it is exactly the launch WorkManager fires the registered periodic job on, so the
    // UI isolate and the background isolate race for the file (§5.6). `busy_timeout` does not cover it:
    // the lock is refused before the connection that would wait on it exists. The budget matches the sync
    // lease's own five seconds, after which the caller decides — `backgroundSync` reports `busy`, and
    // `open` rethrows, because an app with no store cannot start.
    for (var attempt = 0; ; attempt++) {
      try {
        return await ValenceStore.open(path, factory: factory, log: log);
      } on Object catch (e) {
        if (attempt >= 4 || !isDatabaseLocked(e)) rethrow;
        log(
          'store: the database is locked by another isolate; retrying in one second '
          'operation=runtime.openStore attempt=${attempt + 1}',
        );
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  /// Moves a 0.3 database and its write-ahead-log sidecars from the documents directory. See [_openStore].
  static Future<void> _adoptLegacyDatabase(
    String path,
    String name,
    Directory? documentsDir,
    ValenceLogger log,
  ) async {
    final Directory documents;
    try {
      documents = documentsDir ?? await getApplicationDocumentsDirectory();
    } on Object catch (e) {
      // A platform without the plugin, or a test binding without it. Nothing to adopt; never fatal.
      log('store: could not look for a 0.3 database: $e');
      return;
    }
    if (documents.path == File(path).parent.path) return;
    final legacy = '${documents.path}${Platform.pathSeparator}$name';
    if (!File(legacy).existsSync()) return;
    final moved = <String>[];
    try {
      // `-wal` first and the `.db` last. Until the `.db` lands the destination is still "no database", so a
      // crash midway leaves the 0.3 copy readable and the next launch retries the whole move. Moving the
      // `.db` alone would discard every commit still in the write-ahead log — for a syncing app, the last
      // sync.
      for (final suffix in const ['-wal', '-shm', '']) {
        final from = File('$legacy$suffix');
        if (!from.existsSync()) continue;
        // ponytail: rename, not copy. Both path_provider directories live in the app's private data on
        // every platform it supports, so they share a filesystem. A cross-device move would throw here and
        // be logged; copy-then-delete is the upgrade path if one ever does.
        from.renameSync('$path$suffix');
        moved.add('$name$suffix');
      }
    } on FileSystemException catch (e) {
      // The UI isolate and a background sync can reach this at the same moment on the launch that migrates
      // (§5.6), and whoever renames first wins. The loser's *source* is what has gone, so that is what to
      // test: the winner moves the `.db` last, so the destination may legitimately not be there yet.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (File(path).existsSync() || !File(legacy).existsSync()) {
        log('store: another isolate moved the 0.3 database first');
        return;
      }
      // We failed with the 0.3 database still in place, so this is a real failure and **falling through
      // would be the data loss this whole method exists to prevent**: opening would create an empty
      // database at the destination, and the next launch would find it there and never adopt again. The
      // rows would be invisible for ever, silently. So fail the launch instead. Nothing has been lost —
      // the 0.3 copy is intact, any sidecar already moved is waiting at the destination, and the next
      // launch resumes the move from wherever it stopped.
      throw FileSystemException(
        'could not move the 0.3 database out of ${documents.path}, and starting without it would hide '
        'rows that are still on disk; the next launch will retry',
        legacy,
        e.osError,
      );
    }
    if (moved.isNotEmpty) {
      log(
        'store: moved the 0.3 database to ${File(path).parent.path} (${moved.join(', ')})',
      );
    }
  }

  /// Reads one asset as bytes. Used for the built-in bundle and the seed.
  static Future<Uint8List> readAsset(String key) async =>
      (await rootBundle.load(key)).buffer.asUint8List();
}
