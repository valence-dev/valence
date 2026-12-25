import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'log.dart';
import 'wire.dart';

/// One row of a bucket, as `data.get` and `data.list` return it.
final class ValenceRow {
  /// Creates a row.
  const ValenceRow(this.key, this.value, this.usn);

  /// The row's key within its bucket.
  final String key;

  /// The decoded JSON value.
  final Object? value;

  /// The server's update sequence number, `-1` for a pending write, or `-2` for a local-only cache row.
  ///
  /// `-1` is part of the contract, not an implementation detail: the page reads "written locally, not yet
  /// synced" off this. A pending *delete* leaves no row, so it cannot be counted this way (§5.5).
  final int usn;
}

/// One outbox entry: a local write waiting for the server to acknowledge it.
final class ValenceOutboxOp {
  /// Creates an op.
  const ValenceOutboxOp(
    this.id,
    this.bucket,
    this.key,
    this.value,
    this.deleted,
  );

  /// The idempotency key the server echoes back in `acked`.
  final String id;

  /// The writable bucket this op belongs to.
  final String bucket;

  /// The row's key.
  final String key;

  /// The JSON text written, or null for a delete.
  final String? value;

  /// Whether this op is a delete (a tombstone).
  final bool deleted;
}

/// The default and maximum `data.list` page sizes (contracts §4.2).
///
/// Without them `data.list({bucket})` over a few thousand rows builds a reply that overruns Binder and
/// kills the WebView — and a WebView death while a trial is on screen spends a strike.
const defaultListLimit = 100;

/// The hard cap `data.list` clamps `limit` to, host-side, rather than trusting the page.
const maxListLimit = 500;

/// Maximum encoded JSON size of one disposable REST cache value (§5.5.1).
const maxCacheValueBytes = 65536;

// Cache is an overlay, not server history. Filtering and key pagination apply to the union once.
// ponytail: handed to sqflite's `table` argument, which works only because `escapeName` quotes reserved
// keywords and passes anything else through verbatim (sqflite_common 2.5.14, `sql_builder.dart`). A
// release that starts quoting identifiers turns this into `FROM "(SELECT …)"` and every read fails at
// once — with no analyzer signal, but loudly in `cache_test.dart`, which walks get/getMany/list/count
// over the union. If that day comes, move the four `db.query` call sites to `rawQuery`, as `count` does.
const _visibleRows =
    '(SELECT bucket, schema, key, value, -2 AS usn, 0 AS deleted FROM cache '
    'UNION ALL SELECT bucket, schema, key, value, usn, deleted FROM kv '
    'WHERE NOT EXISTS (SELECT 1 FROM cache c WHERE c.bucket = kv.bucket '
    'AND c.schema = kv.schema AND c.key = kv.key))';

/// Whether [e] is SQLite refusing because something else holds the file: `SQLITE_BUSY` or `SQLITE_LOCKED`.
///
/// The open that takes `BEGIN EXCLUSIVE` for a schema upgrade is the one that collides, and an app update
/// is when it happens: WorkManager fires the registered periodic job as the UI isolate comes up (§5.6).
bool isDatabaseLocked(Object e) {
  if (e is! DatabaseException) return false;
  // Extended result codes are `code | (n << 8)`, so mask to the primary code. `getResultCode` is null on
  // some platforms, which is why the rendered exception — the one Android actually prints — is the
  // fallback. It is **anchored**, not a `contains`: `toString()` appends the failing SQL and its
  // arguments, and those can be page-supplied, so a loose match would let `data.put(b, 'database is
  // locked', v)` failing for any unrelated reason read as a lock and be retried instead of surfaced.
  final code = (e.getResultCode() ?? 0) & 0xff;
  return code == 5 || code == 6 || _lockedMessage.hasMatch(e.toString());
}

/// `DatabaseException(…)` wraps the message first, so anchoring here cannot reach the SQL or its args.
final _lockedMessage = RegExp(
  r'^DatabaseException\((?:database is locked|database table is locked)',
  caseSensitive: false,
);

/// The schema from contracts §5.1. `user_version` is carried by sqflite's own `version` argument.
const _schemaSql = [
  'CREATE TABLE kv (bucket TEXT NOT NULL, schema INTEGER NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, '
      'usn INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (bucket, schema, key)) WITHOUT ROWID',
  'CREATE INDEX kv_bucket_usn ON kv (bucket, schema, usn)',
  'CREATE TABLE bucket (name TEXT NOT NULL, schema INTEGER NOT NULL, max_usn INTEGER NOT NULL, '
      'synced_at INTEGER, PRIMARY KEY (name, schema))',
  'CREATE TABLE outbox (ordinal INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, bucket TEXT NOT NULL, key TEXT NOT NULL, value TEXT, '
      'deleted INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL)',
  'CREATE TABLE prefs (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
  'CREATE TABLE cache (bucket TEXT NOT NULL, schema INTEGER NOT NULL, key TEXT NOT NULL, '
      'value TEXT NOT NULL, PRIMARY KEY (bucket, schema, key)) WITHOUT ROWID',
];

/// The `kv`, `bucket`, `outbox` and `prefs` tables, with the pragmas and lifetime rules of §5.1.
///
/// **Never close it.** sqflite keys open databases by path *inside the platform plugin*, not per isolate,
/// so a `close()` in a `workmanager` isolate or a widget's `dispose()` invalidates the handle the UI
/// isolate holds, and the next bridge call fails with `database_closed`. [open] caches one instance per
/// path per isolate and there is deliberately no `close`.
final class ValenceStore {
  ValenceStore._(this.db, this.path, this.journalMode, this._log);

  final ValenceLogger _log;

  static final Map<String, Future<ValenceStore>> _open = {};

  /// Opens (or returns the already-open) store at [path].
  /// The first opener in an isolate supplies the cached store's [log] callback.
  ///
  /// Each isolate calls this on the same path and gets the same plugin-side connection back. A background
  /// isolate must call `DartPluginRegistrant.ensureInitialized()` before its first call, or the plugin is
  /// not registered in that isolate at all.
  ///
  /// A failed open is **not** cached. The schema upgrade takes `BEGIN EXCLUSIVE`, so a background isolate
  /// opening while the UI isolate upgrades gets `SQLITE_BUSY` — and caching that rejection would make every
  /// later call in the isolate fail against a database that is now perfectly fine.
  static Future<ValenceStore> open(
    String path, {
    DatabaseFactory? factory,
    ValenceLogger log = defaultValenceLogger,
  }) {
    final existing = _open[path];
    if (existing != null) return existing;
    final opening = databaseOperation(
      'store.open',
      () => _openAt(path, factory ?? databaseFactory, log),
      log,
    );
    _open[path] = opening;
    return opening.catchError((Object e, StackTrace st) {
      if (_open[path] == opening) _open.remove(path);
      // Rethrown with the original trace, so the retry's final failure still points at the open.
      Error.throwWithStackTrace(e, st);
    });
  }

  static Future<ValenceStore> _openAt(
    String path,
    DatabaseFactory factory,
    ValenceLogger log,
  ) async {
    var mode = 'unknown';
    final db = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 3,
        onConfigure: (db) async {
          // Both pragmas return a row, and Android's SQLiteDatabase refuses a row-returning statement
          // through execSQL — so `execute` throws "Queries can be performed using SQLiteDatabase query or
          // rawQuery methods only" and the app dies on its first launch, before any UI. sqflite_common_ffi,
          // the factory every `flutter test` uses, accepts `execute` here, so no unit test catches it.
          final journal = await databaseOperation(
            'store.configure',
            () => db.rawQuery('PRAGMA journal_mode = WAL'),
            log,
          );
          await databaseOperation(
            'store.configure',
            () => db.rawQuery('PRAGMA busy_timeout = 5000'),
            log,
          );
          // rawQuery returns the mode now in effect. A filesystem that cannot do WAL answers `delete`, and
          // the concurrency the rest of the data layer assumes is gone, so report it rather than discard it.
          mode = '${journal.isEmpty ? 'unknown' : journal.first.values.first}'
              .toLowerCase();
        },
        onCreate: (db, _) async {
          for (final sql in _schemaSql) {
            await databaseOperation(
              'store.configure',
              () => db.execute(sql),
              log,
            );
          }
        },
        // Preserve queued payloads and their original insertion order during the v1 upgrade.
        onUpgrade: (db, from, to) async {
          if (from < 2) {
            await databaseOperation(
              'store.configure',
              () => db.execute('ALTER TABLE outbox RENAME TO outbox_v1'),
              log,
            );
            await databaseOperation(
              'store.configure',
              () => db.execute(_schemaSql[3]),
              log,
            );
            await databaseOperation(
              'store.configure',
              () => db.execute(
                'INSERT INTO outbox (id, bucket, key, value, deleted, created_at) '
                'SELECT id, bucket, key, value, deleted, created_at FROM outbox_v1 ORDER BY rowid',
              ),
              log,
            );
            await databaseOperation(
              'store.configure',
              () => db.execute('DROP TABLE outbox_v1'),
              log,
            );
          }
          if (from < 3) {
            await databaseOperation(
              'store.configure',
              () => db.execute(_schemaSql[5]),
              log,
            );
          }
        },
      ),
    );
    return ValenceStore._(db, path, mode, log);
  }

  /// Forgets the per-isolate cache. For tests only; it does **not** close anything.
  static void resetCacheForTests() => _open.clear();

  /// The open connection. Exposed so an app can run its own queries in the same transaction scope.
  final Database db;

  /// The database file's path.
  final String path;

  /// The journal mode that actually took, lowercase. Anything but `wal` means degraded concurrency.
  final String journalMode;

  /// True when WAL took. Log or assert this; a `delete` journal is a real finding, not a detail.
  bool get isWal => journalMode == 'wal';

  // ---------------------------------------------------------------------------
  // Reads
  // ---------------------------------------------------------------------------

  /// Returns a row's value, or null when it is absent or a tombstone.
  Future<Object?> get(String bucket, int schema, String key) async {
    final rows = await databaseOperation(
      'store.get',
      () => db.query(
        _visibleRows,
        columns: ['value'],
        where: 'bucket = ? AND schema = ? AND key = ? AND deleted = 0',
        whereArgs: [bucket, schema, key],
        limit: 1,
      ),
      _log,
    );
    if (rows.isEmpty) return null;
    return jsonDecode(rows.first['value']! as String);
  }

  /// Reads at most 500 requested keys in one query, omitting missing and deleted rows.
  /// Results follow first-requested-key order; duplicate keys appear once (§7.1).
  Future<List<ValenceRow>> getMany(
    String bucket,
    int schema,
    List<String> keys,
  ) async {
    if (keys.length > 500) {
      throw const BridgeError(
        BridgeErrorCode.params,
        'data.getMany accepts at most 500 keys',
      );
    }
    if (keys.isEmpty) return [];
    final unique = keys.toSet();
    final marks = List.filled(unique.length, '?').join(',');
    final rows = await databaseOperation(
      'store.getMany',
      () => db.query(
        _visibleRows,
        columns: ['key', 'value', 'usn'],
        where: 'bucket = ? AND schema = ? AND deleted = 0 AND key IN ($marks)',
        whereArgs: [bucket, schema, ...unique],
      ),
      _log,
    );
    final byKey = {for (final r in rows) r['key']! as String: r};
    return [
      for (final key in unique)
        if (byKey[key] case final r?)
          ValenceRow(key, jsonDecode(r['value']! as String), r['usn']! as int),
    ];
  }

  /// Lists live rows in key order, clamping [limit] to [maxListLimit] and defaulting it to
  /// [defaultListLimit].
  ///
  /// The clamp is host-side on purpose: the page is untrusted, and an unbounded list is the reply that
  /// kills the WebView.
  ///
  /// [after] is the key cursor that makes the clamp survivable: pass the last key of the previous page and
  /// the scan resumes strictly after it, so a bucket of any size has a complete read. Without it a bucket
  /// past [maxListLimit] has none at all, and a prefix is not a general answer — real key spaces are not
  /// evenly distributed, and a truncated list is indistinguishable from a short one. `key` is the leading
  /// column of the primary key, so this stays an index range scan. Paging by key rather than by offset
  /// also means a concurrent sync cannot shift rows across a page boundary.
  Future<List<ValenceRow>> list(
    String bucket,
    int schema, {
    String? prefix,
    int? limit,
    String? after,
  }) async {
    final n = (limit == null || limit <= 0)
        ? defaultListLimit
        : (limit > maxListLimit ? maxListLimit : limit);
    final (where, args) = _liveRowsWhere(bucket, schema, prefix);
    // `after != null`, not `after.isNotEmpty`: the empty string is a valid key — only `.` and `..` are
    // refused (§4.2) — so treating `after: ''` as "no cursor" makes a bucket whose first key is empty
    // hand back that same row for ever, and the bucket has no complete read at all.
    if (after != null) {
      where.write(' AND key > ?');
      args.add(after);
    }
    final rows = await databaseOperation(
      'store.list',
      () => db.query(
        _visibleRows,
        columns: ['key', 'value', 'usn'],
        where: where.toString(),
        whereArgs: args,
        orderBy: 'key',
        limit: n,
      ),
      _log,
    );
    return [
      for (final r in rows)
        ValenceRow(
          r['key']! as String,
          jsonDecode(r['value']! as String),
          r['usn']! as int,
        ),
    ];
  }

  /// Counts live rows, so "how much does this device hold?" and "is this key space empty?" cost one
  /// indexed count rather than every row's JSON.
  Future<int> count(String bucket, int schema, {String? prefix}) async {
    final (where, args) = _liveRowsWhere(bucket, schema, prefix);
    final rows = await databaseOperation(
      'store.count',
      () => db.rawQuery(
        'SELECT COUNT(*) AS n FROM $_visibleRows WHERE $where',
        args,
      ),
      _log,
    );
    return rows.first['n']! as int;
  }

  /// The `(bucket, schema)` filter [list] and [count] share, with an optional key prefix.
  (StringBuffer, List<Object?>) _liveRowsWhere(
    String bucket,
    int schema,
    String? prefix,
  ) {
    final where = StringBuffer('bucket = ? AND schema = ? AND deleted = 0');
    final args = <Object?>[bucket, schema];
    if (prefix != null && prefix.isNotEmpty) {
      // ESCAPE, so a key prefix containing % or _ matches literally.
      where.write(r" AND key LIKE ? ESCAPE '\'");
      args.add(
        '${prefix.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_')}%',
      );
    }
    return (where, args);
  }

  /// The highest applied `usn` for one `(bucket, schema)` pair, or 0 when the pair is unknown.
  Future<int> maxUsn(String bucket, int schema) async {
    final rows = await databaseOperation(
      'store.maxUsn',
      () => db.query(
        'bucket',
        columns: ['max_usn'],
        where: 'name = ? AND schema = ?',
        whereArgs: [bucket, schema],
        limit: 1,
      ),
      _log,
    );
    return rows.isEmpty ? 0 : rows.first['max_usn']! as int;
  }

  /// Every `(bucket, schema)` pair that has completed at least one pull.
  ///
  /// A **set** of schemas per bucket, not a bucket-to-schema map: during a read-only schema bump a device
  /// legitimately holds `plants` v1 *and* v2 at once, because the old UI must keep reading v1 for the trial
  /// to be reversible. A map lets the v1 entry hide the v2 entry, so a satisfied bundle still looks
  /// unsatisfied after a successful pull (§2.3 step 7, §5.4).
  Future<Map<String, Set<int>>> syncedPairs() async {
    final rows = await databaseOperation(
      'store.syncedPairs',
      () => db.query(
        'bucket',
        columns: ['name', 'schema'],
        where: 'synced_at IS NOT NULL',
      ),
      _log,
    );
    final out = <String, Set<int>>{};
    for (final r in rows) {
      out
          .putIfAbsent(r['name']! as String, () => <int>{})
          .add(r['schema']! as int);
    }
    return out;
  }

  /// Every `(bucket, schema)` pair the database holds, synced or not.
  Future<Map<String, Set<int>>> allPairs() async {
    final rows = await databaseOperation(
      'store.allPairs',
      () => db.rawQuery(
        'SELECT name, schema FROM bucket '
        'UNION SELECT bucket AS name, schema FROM cache',
      ),
      _log,
    );
    final out = <String, Set<int>>{};
    for (final r in rows) {
      out
          .putIfAbsent(r['name']! as String, () => <int>{})
          .add(r['schema']! as int);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // Local writes (§5.5)
  // ---------------------------------------------------------------------------

  /// Stores a disposable overlay; null evicts it. The caller enforces the read-only bucket boundary.
  /// Never changes server rows, cursors, freshness or the outbox (§5.5.1).
  // ponytail: retention is page-managed; only each value is capped, not the row count, the total bytes
  // or the age — so a page that never prunes fills the device one 64 KiB value at a time, and this is the
  // only store in the system with no ceiling of its own (K F-77). The upgrade is a compiled per-bucket
  // `maxRows` or one `cacheMaxBytes`, evicting the oldest write first; `cache` is `WITHOUT ROWID` and
  // keyed by (bucket, schema, key) with no written-at column, so "oldest" needs a database migration,
  // which is why §5.5.1 documents the absence and `doctor` reports it instead of this capping silently.
  Future<void> cache(
    String bucket,
    int schema,
    String key,
    Object? value,
  ) async {
    if (value == null) {
      await databaseOperation(
        'store.cache',
        () => db.delete(
          'cache',
          where: 'bucket = ? AND schema = ? AND key = ?',
          whereArgs: [bucket, schema, key],
        ),
        _log,
      );
      return;
    }
    final json = jsonEncode(value);
    if (utf8.encode(json).length > maxCacheValueBytes) {
      throw const BridgeError(
        BridgeErrorCode.tooLarge,
        'cached JSON exceeds 65536 UTF-8 bytes',
      );
    }
    await databaseOperation(
      'store.cache',
      () => db.insert('cache', {
        'bucket': bucket,
        'schema': schema,
        'key': key,
        'value': json,
      }, conflictAlgorithm: ConflictAlgorithm.replace),
      _log,
    );
  }

  /// Drops every overlay because the bundle that wrote them is being given up on (§2.4, §5.5.1).
  ///
  /// A cache key is not versioned by anything a rollback moves: `requires.data` describes the *bucket*
  /// schema, and a release that changes the shape of a REST payload it caches usually leaves that alone.
  /// So after a trial is abandoned, `current` reads back values in the trial's shape, through a union that
  /// prefers the overlay over the server row — the reverted bundle rendering wrong on exactly the data the
  /// rollback existed to escape. §2.4 promises the previous bundle comes back with its data intact, and
  /// its data is the server rows and the outbox, both untouched here. The overlay is disposable by
  /// construction, so throwing it away costs a refetch and keeps the promise.
  Future<void> clearCaches() async {
    final rows = await databaseOperation(
      'store.clearCaches',
      () => db.delete('cache'),
      _log,
    );
    if (rows > 0) _log('store: dropped $rows cached REST overlays');
  }

  /// Removes retained overlays when a store build revokes their compiled grant.
  /// Runs before the runtime exposes any reads; server rows/cursors are untouched.
  Future<void> revokeCachesExcept(Set<String> buckets) async {
    final names = buckets.toList();
    final marks = List.filled(names.length, '?').join(',');
    await databaseOperation(
      'store.revokeCaches',
      () => db.delete(
        'cache',
        where: names.isEmpty ? null : 'bucket NOT IN ($marks)',
        whereArgs: names.isEmpty ? null : names,
      ),
      _log,
    );
  }

  /// Writes a row locally and queues it for push, in one transaction.
  ///
  /// A null [value] is **the delete**: it writes a tombstone and an outbox op with `d: 1`. There is no
  /// other delete method, and no way to store a literal JSON null as a value.
  ///
  /// Writable buckets never change schema, so this always uses schema 1 (§5.4). The caller is responsible
  /// for refusing a bucket that is not writable; the bridge does that with `E_DENIED`.
  Future<void> put(
    String bucket,
    String key,
    Object? value, {
    required String opId,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final json = value == null ? null : jsonEncode(value);
    await databaseOperation(
      'store.put',
      () => db.transaction((txn) async {
        await txn.insert('kv', {
          'bucket': bucket,
          'schema': 1,
          'key': key,
          'value': json ?? 'null',
          'usn': -1,
          'deleted': value == null ? 1 : 0,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await txn.insert('outbox', {
          'id': opId,
          'bucket': bucket,
          'key': key,
          'value': json,
          'deleted': value == null ? 1 : 0,
          'created_at': now,
        });
      }),
      _log,
    );
  }

  /// The queued ops for [bucket], oldest first.
  Future<List<ValenceOutboxOp>> outbox(String bucket, {int limit = 200}) async {
    final rows = await databaseOperation(
      'store.outbox',
      () => db.query(
        'outbox',
        where: 'bucket = ?',
        whereArgs: [bucket],
        orderBy: 'ordinal',
        limit: limit,
      ),
      _log,
    );
    return [
      for (final r in rows)
        ValenceOutboxOp(
          r['id']! as String,
          r['bucket']! as String,
          r['key']! as String,
          r['value'] as String?,
          (r['deleted']! as int) != 0,
        ),
    ];
  }

  /// How many local writes are still waiting to sync, across every writable bucket.
  ///
  /// The page has no other way to ask: a pending delete leaves no row, so counting `usn == -1` undercounts.
  Future<int> pendingWrites() async {
    final rows = await databaseOperation(
      'store.pendingWrites',
      () => db.rawQuery('SELECT COUNT(*) AS n FROM outbox'),
      _log,
    );
    return rows.first['n']! as int;
  }

  /// Which buckets have queued ops. Used to decide what to push.
  Future<Set<String>> outboxBuckets() async {
    final rows = await databaseOperation(
      'store.outboxBuckets',
      () => db.rawQuery('SELECT DISTINCT bucket FROM outbox'),
      _log,
    );
    return {for (final r in rows) r['bucket']! as String};
  }

  // ---------------------------------------------------------------------------
  // Applying server rows (§5.3, §5.5)
  // ---------------------------------------------------------------------------

  /// Applies one pull page in a single transaction and moves `max_usn` to [maxUsnAfter].
  ///
  /// Rows whose key still has an outbox entry are **skipped**: the local write wins until the server
  /// acknowledges it. `max_usn` only moves forward; only [complete] sets `synced_at`, making the pair
  /// count as synced for §2.3 step 7.
  Future<int> applyPullPage({
    required String bucket,
    required int schema,
    required List<Map<String, Object?>> rows,
    required int maxUsnAfter,
    bool complete = true,
  }) async {
    var applied = 0;
    await databaseOperation(
      'store.applyPullPage',
      () => db.transaction((txn) async {
        final blocked = <String>{
          for (final r in await txn.query(
            'outbox',
            columns: ['key'],
            where: 'bucket = ?',
            whereArgs: [bucket],
          ))
            r['key']! as String,
        };
        for (final r in rows) {
          final key = r['k'];
          final usn = r['u'];
          if (key is! String || usn is! int) continue;
          if (blocked.contains(key)) continue;
          final deleted = r['d'] == 1 || r['d'] == true;
          await txn.delete(
            'cache',
            where: 'bucket = ? AND schema = ? AND key = ?',
            whereArgs: [bucket, schema, key],
          );
          await txn.insert('kv', {
            'bucket': bucket,
            'schema': schema,
            'key': key,
            'value': jsonEncode(r['v']),
            'usn': usn,
            'deleted': deleted ? 1 : 0,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          applied++;
        }
        await _bumpBucket(txn, bucket, schema, maxUsnAfter, synced: complete);
      }),
      _log,
    );
    return applied;
  }

  /// Marks an empty/final static pull complete without moving its cursor.
  Future<void> completePull(String bucket, int schema) => databaseOperation(
    'store.completePull',
    () => db.transaction(
      (txn) => _bumpBucket(txn, bucket, schema, 0, synced: true),
    ),
    _log,
  );

  /// Clears the acknowledged ops and applies the echoed rows, in one transaction.
  ///
  /// Echoed rows for keys that *still* have an outbox entry are skipped: a newer local edit waits for its
  /// own acknowledgement. Without that, a push echo clobbers an edit the user made while the push was in
  /// flight.
  Future<void> applyPushAck({
    required String bucket,
    required List<String> acked,
    required List<Map<String, Object?>> rows,
  }) async {
    await databaseOperation(
      'store.applyPushAck',
      () => db.transaction((txn) async {
        for (final id in acked) {
          await txn.delete('outbox', where: 'id = ?', whereArgs: [id]);
        }
        final blocked = <String>{
          for (final r in await txn.query(
            'outbox',
            columns: ['key'],
            where: 'bucket = ?',
            whereArgs: [bucket],
          ))
            r['key']! as String,
        };
        for (final r in rows) {
          final key = r['k'];
          final usn = r['u'];
          if (key is! String || usn is! int) continue;
          if (blocked.contains(key)) continue;
          await txn.insert('kv', {
            'bucket': bucket,
            'schema': 1,
            'key': key,
            'value': jsonEncode(r['v']),
            'usn': usn,
            'deleted': (r['d'] == 1 || r['d'] == true) ? 1 : 0,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }),
      _log,
    );
  }

  Future<void> _bumpBucket(
    DatabaseExecutor txn,
    String bucket,
    int schema,
    int maxUsn, {
    required bool synced,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = await txn.query(
      'bucket',
      columns: ['max_usn'],
      where: 'name = ? AND schema = ?',
      whereArgs: [bucket, schema],
      limit: 1,
    );
    if (existing.isEmpty) {
      await txn.insert('bucket', {
        'name': bucket,
        'schema': schema,
        'max_usn': maxUsn,
        'synced_at': synced ? now : null,
      });
      return;
    }
    final current = existing.first['max_usn']! as int;
    await txn.update(
      'bucket',
      {
        // max_usn only moves forward.
        'max_usn': maxUsn > current ? maxUsn : current,
        if (synced) 'synced_at': now,
      },
      where: 'name = ? AND schema = ?',
      whereArgs: [bucket, schema],
    );
  }

  // ---------------------------------------------------------------------------
  // Seed (§5.2)
  // ---------------------------------------------------------------------------

  /// Imports the bundled seed for each `(bucket, schema)` pair in [schemas], skipping rows already held.
  ///
  /// Returns the rows copied per bucket. A seeded pair deliberately does **not** get `synced_at`, because
  /// §2.3 step 7 is about the server having rows at that schema and a seed proves nothing about that.
  Future<Map<String, int>> importSeed(
    String seedPath,
    Map<String, int> schemas, {
    Map<String, List<int>> additionalSchemas = const {},
  }) async {
    if (schemas.isEmpty) return const {};
    final counts = <String, int>{};
    // ATTACH outside a transaction: SQLite refuses it inside one.
    await databaseOperation(
      'store.importSeed',
      () => db.execute('ATTACH DATABASE ? AS valence_seed', [seedPath]),
      _log,
    );
    try {
      final pairs = {
        for (final e in schemas.entries)
          e.key: {e.value, ...?additionalSchemas[e.key]},
      };
      for (final e in [
        for (final b in pairs.entries)
          for (final n in b.value) MapEntry(b.key, n),
      ]) {
        final from = await maxUsn(e.key, e.value);
        await databaseOperation(
          'store.importSeed',
          () => db.transaction((txn) async {
            await txn.rawDelete(
              'DELETE FROM cache WHERE bucket = ? AND schema = ? '
              'AND key IN (SELECT key FROM valence_seed.kv '
              'WHERE bucket = ? AND schema = ? AND usn > ?)',
              [e.key, e.value, e.key, e.value, from],
            );
            await txn.rawInsert(
              'INSERT OR REPLACE INTO kv (bucket, schema, key, value, usn, deleted) '
              'SELECT bucket, schema, key, value, usn, deleted FROM valence_seed.kv '
              'WHERE bucket = ? AND schema = ? AND usn > ?',
              [e.key, e.value, from],
            );
            // rawInsert returns a last-insert-rowid, which is meaningless on a WITHOUT ROWID table: it reads
            // as 1 for a seed of thousands and looks like a failed import. changes() is the row count.
            final changed = await txn.rawQuery('SELECT changes() AS n');
            counts[e.key] = (counts[e.key] ?? 0) + (changed.first['n']! as int);
            final seedMax = await txn.rawQuery(
              'SELECT MAX(usn) AS m FROM valence_seed.kv WHERE bucket = ? AND schema = ?',
              [e.key, e.value],
            );
            final m = seedMax.first['m'];
            if (m is int && m > from) {
              await _bumpBucket(txn, e.key, e.value, m, synced: false);
            }
          }),
          _log,
        );
      }
    } finally {
      await databaseOperation(
        'store.importSeed',
        () => db.execute('DETACH DATABASE valence_seed'),
        _log,
      );
    }
    return counts;
  }

  // ---------------------------------------------------------------------------
  // Garbage collection (§2.4)
  // ---------------------------------------------------------------------------

  /// Deletes one read-only `(bucket, schema)` pair.
  ///
  /// Refuses a writable bucket, as the second half of the §2.4 rule: no manifest ever lists one in
  /// `requires.data`, so a garbage collector phrased as "delete every pair no manifest requires" would
  /// destroy all of the user's own data on the first commit after an OTA. The guard lives here as well as
  /// in the caller, because one of the two will be the one that is wrong.
  Future<void> dropPair(
    String bucket,
    int schema, {
    required Set<String> writableBuckets,
  }) async {
    if (writableBuckets.contains(bucket)) {
      throw BridgeError(
        BridgeErrorCode.denied,
        'refusing to drop the writable bucket "$bucket": that is user data, and no manifest ever '
        'requires it (contracts §2.4)',
      );
    }
    await databaseOperation(
      'store.dropPair',
      () => db.transaction((txn) async {
        await txn.delete(
          'cache',
          where: 'bucket = ? AND schema = ?',
          whereArgs: [bucket, schema],
        );
        await txn.delete(
          'kv',
          where: 'bucket = ? AND schema = ?',
          whereArgs: [bucket, schema],
        );
        await txn.delete(
          'bucket',
          where: 'name = ? AND schema = ?',
          whereArgs: [bucket, schema],
        );
      }),
      _log,
    );
  }

  /// Deletes every row, cursor and queued write of the given writable [buckets] (contracts §4.4).
  ///
  /// This is the account switch, and nothing else may call it: the rows belong to the account that is
  /// being replaced, and keeping them would show user A's data to user B on a shared phone while a
  /// `max_usn` from A's server numbering silently skipped the start of B's history.
  ///
  /// One transaction, so a crash halfway cannot leave rows without their outbox or a cursor without its
  /// rows. The outbox is cleared **whole**: every op in it belongs to a writable bucket by construction
  /// (`data.put` refuses anything else), and an op left behind would be pushed under the next account's
  /// token. Returns the number of `kv` rows and outbox ops deleted, for the log line.
  ///
  /// The "are there unsent writes?" question is answered **inside** the same transaction, and throws
  /// `E_PENDING` unless [discardPending] is set. Asking first and deleting afterwards leaves a window in
  /// which a `data.put` lands between the two — and that write would then be deleted unsent by a call
  /// whose whole contract is that it refuses to do exactly that.
  Future<(int, int)> clearWritable(
    Set<String> buckets, {
    required bool discardPending,
  }) async {
    var rows = 0;
    var ops = 0;
    final marks = List.filled(buckets.length, '?').join(', ');
    final names = buckets.toList();
    await databaseOperation(
      'store.clearWritable',
      () => db.transaction((txn) async {
        if (!discardPending) {
          final queued =
              (await txn.rawQuery('SELECT COUNT(*) AS n FROM outbox'))
                      .first['n']!
                  as int;
          if (queued > 0) {
            throw BridgeError(
              BridgeErrorCode.pending,
              '$queued local write${queued == 1 ? ' has' : 's have'} not reached the server, and ${queued == 1 ? 'it belongs' : 'they belong'} '
              'to the account being signed out. Sync them first, or pass {"discardPending": true} to '
              'delete them unsent (contracts §4.4).',
            );
          }
        }
        // Only the bucket-named deletes are conditional: `bucket IN ()` is not SQL. The outbox check
        // above, the outbox delete and the freshness reset below are not about any particular bucket,
        // and skipping the lot when the set is empty is how a host that dropped its last writable
        // bucket could switch account over queued writes without ever seeing E_PENDING — and push them
        // under the new account's token the day the bucket came back.
        if (buckets.isNotEmpty) {
          rows = await txn.delete(
            'kv',
            where: 'bucket IN ($marks)',
            whereArgs: names,
          );
          await txn.delete(
            'bucket',
            where: 'name IN ($marks)',
            whereArgs: names,
          );
        }
        ops = await txn.delete('outbox');
        // A REST response can contain account data even in a public read-only bucket.
        await txn.delete('cache');
        // The freshness observations describe the account that just left. Left behind, sync.status()
        // answers 'synced a minute ago' over the new account's empty buckets, before it has ever synced.
        await txn.delete(
          'prefs',
          where: 'key IN (?, ?, ?)',
          whereArgs: [
            'valence.sync.lastSyncedAt',
            'valence.sync.offline',
            'valence.sync.reason',
          ],
        );
      }),
      _log,
    );
    return (rows, ops);
  }

  // ---------------------------------------------------------------------------
  // prefs (§5.6)
  // ---------------------------------------------------------------------------

  /// Reads a pref. Refuses the reserved `valence.` prefix.
  ///
  /// `async`, so the refusal is a rejected future rather than a synchronous throw out of a
  /// Future-returning method — which an unawaited call would turn into an uncatchable crash.
  Future<String?> prefGet(String key) async {
    _refuseReservedPrefKey(key);
    return _prefGet(key);
  }

  /// Writes a pref, or removes it when [value] is null. Refuses the reserved `valence.` prefix. See
  /// [prefGet] on why this is `async`.
  Future<void> prefSet(String key, String? value) async {
    _refuseReservedPrefKey(key);
    return _prefSet(key, value);
  }

  /// The host's own keys, which the reserved prefix exists to protect. Not for app or page code.
  ///
  /// §4.2 reserves `valence.` and the runtime refuses it at the bridge, but the public
  /// [prefGet]/[prefSet] are the only way an app that defines its *own* settings method can store
  /// anything — so the check has to be here too, or that method is a way to clear the sync lease from
  /// page input and let two syncs interleave. Same reasoning as [dropPair] re-checking `writableBuckets`.
  Future<String?> hostPrefGet(String key) => _prefGet(key);

  /// Writes one of the host's own keys. Not for app or page code; see [hostPrefGet].
  Future<void> hostPrefSet(String key, String? value) => _prefSet(key, value);

  static void _refuseReservedPrefKey(String key) {
    if (key == 'valence' || key.startsWith('valence.')) {
      throw BridgeError(
        BridgeErrorCode.denied,
        'the "valence." pref prefix is reserved for the host',
      );
    }
  }

  Future<String?> _prefGet(String key) async {
    final rows = await databaseOperation(
      'store.prefGet',
      () => db.query(
        'prefs',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [key],
        limit: 1,
      ),
      _log,
    );
    return rows.isEmpty ? null : rows.first['value']! as String;
  }

  Future<void> _prefSet(String key, String? value) async {
    if (value == null) {
      await databaseOperation(
        'store.prefSet',
        () => db.delete('prefs', where: 'key = ?', whereArgs: [key]),
        _log,
      );
      return;
    }
    await databaseOperation(
      'store.prefSet',
      () => db.insert('prefs', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace),
      _log,
    );
  }
}

// Keep lock classification out of the generic timing helper and never print SQL/args.
/// Wraps one database operation in the §5.1.1 diagnostics: the named wait line, and the separate
/// `database locked` label when the failure really was contention rather than anything else.
///
/// Library-public rather than private to this file because sync owns three writes of its own — the lease
/// transaction and the observation write among them, the two most likely to contend with the UI isolate —
/// and calling `logDatabaseWait` directly got them the wait line without the lock label.
Future<T> databaseOperation<T>(
  String operation,
  Future<T> Function() action,
  ValenceLogger log,
) => logDatabaseWait(operation, () async {
  try {
    return await action();
  } catch (error) {
    if (isDatabaseLocked(error)) {
      diagnosticLog(log, 'store: database locked operation=$operation');
    }
    rethrow;
  }
}, log);
