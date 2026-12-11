/// @docImport '../platform_specific/native/native_open_factory.dart';
/// @docImport '../platform_specific/web/web_open_factory.dart';
library;

import 'dart:async';

import 'package:async/async.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:sqlite3/common.dart';
import 'package:sqlite_async/sqlite_async.dart';

import '../abort_controller.dart';
import '../connector.dart';
import '../crud.dart';
import '../devtools/devtools.dart' as devtools;
import '../devtools/expose_credentials_connector.dart';
import '../log.dart';
import '../platform.dart';
import '../platform_specific/platform_specific.dart';
import '../powersync_update_notification.dart';
import '../schema.dart';
import '../schema_logic.dart' as schema_logic;
import '../sync/bucket_storage.dart';
import '../sync/checkpoint_request.dart';
import '../sync/connection_manager.dart';
import '../sync/internal_connector.dart';
import '../sync/options.dart';
import '../sync/stream.dart';
import '../sync/streaming_sync.dart';
import '../sync/sync_status.dart';
import 'active_instances.dart';
import 'core_version.dart';
import 'encryption_options.dart';

const powerSyncDefaultSqliteOptions = SqliteOptions(
  webSqliteOptions: WebSqliteOptions(
    wasmUri: 'sqlite3.wasm',
    workerUri: 'powersync_db.worker.js',
  ),
);

/// A PowerSync managed database.
///
/// Use one instance per database file.
///
/// Use [PowerSyncDatabase.connect] to connect to the PowerSync service,
/// to keep the local database in sync with the remote database.
///
/// All changes to local tables are automatically recorded, whether connected
/// or not. Once connected, the changes are uploaded.
abstract base class PowerSyncDatabase extends SqliteConnection {
  /// Schema used for the local database.
  Schema get schema;

  @internal
  set schema(Schema schema);

  /// The underlying database.
  ///
  /// For the most part, behavior is the same whether querying on the underlying
  /// database, or on [PowerSyncDatabase]. The main difference is in update notifications:
  /// the underlying database reports updates to the underlying tables, while
  /// [PowerSyncDatabase] reports updates to the higher-level views.
  SqliteDatabase get database;

  /// The Logger used by this [PowerSyncDatabase].
  ///
  /// The default is [autoLogger], which logs to the console in debug builds.
  /// Use [debugLogger] to always log to the console.
  /// Use [attachedLogger] to propagate logs to [Logger.root] for custom logging.
  Logger get logger;

  @Deprecated("This field is unused, pass params to connect() instead")
  Map<String, dynamic>? clientParams;

  late final ConnectionManager _connections;

  /// Current connection status.
  SyncStatus get currentStatus => _connections.currentStatus;

  /// Use this stream to subscribe to connection status updates.
  Stream<SyncStatus> get statusStream => _connections.statusStream;

  late final ActiveDatabaseGroup _activeGroup;

  /// An [ActiveDatabaseGroup] sharing mutexes for the sync client.
  ///
  /// This is used to ensure that, even if two databases to the same file are
  /// open concurrently, they won't both open a sync stream. Doing so would
  /// waste resources.
  @internal
  ActiveDatabaseGroup get group => _activeGroup;

  /// Broadcast stream that is notified of any table updates.
  ///
  /// Unlike in [SqliteDatabase.updates], the tables reported here are the
  /// higher-level views as defined in the [Schema], and exclude the low-level
  /// PowerSync tables.
  @override
  Stream<UpdateNotification> get updates =>
      powerSyncUpdateNotifications(database.updates);

  /// Delay between retrying failed requests.
  /// Defaults to 5 seconds.
  /// Only has an effect if changed before calling [connect].
  @Deprecated('Set option when calling connect() instead')
  Duration retryDelay = const Duration(seconds: 5);

  @protected
  Future<void> get isInitialized;

  PowerSyncDatabase._();

  /// Open a [PowerSyncDatabase].
  ///
  /// Only a single [PowerSyncDatabase] per [path] should be opened at a time.
  ///
  /// The specified [schema] is used for the database.
  ///
  /// A connection pool is used by default, allowing multiple concurrent read
  /// transactions, and a single concurrent write transaction. Write transactions
  /// do not block read transactions, and read transactions will see the state
  /// from the last committed write transaction.
  ///
  /// [logger] defaults to [autoLogger], which logs to the console in debug builds.
  ///
  /// If [encryption] is passed, PowerSync will use an encrypted database. This
  /// requires additional setup, see the [EncryptionOptions] class for details.
  factory PowerSyncDatabase({
    required Schema schema,
    required String path,
    @Deprecated('This argument is not used, set it on the factory instead')
    int maxReaders = SqliteOptions.defaultMaxReaders,
    Logger? logger,
    SqliteOptions sqliteOptions = powerSyncDefaultSqliteOptions,
    EncryptionOptions? encryption,
    PowerSyncPlatform platform = const PowerSyncPlatform(),
  }) {
    return PowerSyncDatabase.withFactory(
      openFactory(path: path, options: sqliteOptions, encryption: encryption),
      schema: schema,
      logger: logger,
      platform: platform,
    );
  }

  /// Open a [PowerSyncDatabase] with a [SqliteOpenFactory].
  ///
  /// The factory determines which database file is opened, as well as any
  /// additional logic to run inside the database isolate before or after opening.
  ///
  /// Depending on the target platform, subclass [NativePowerSyncOpenFactory] or
  /// [WebPowerSyncOpenFactory] (with conditional imports, if you need multi-
  /// platform support) to customize open factories.
  ///
  /// [logger] defaults to [autoLogger], which logs to the console in debug builds.
  factory PowerSyncDatabase.withFactory(
    SqliteOpenFactory openFactory, {
    required Schema schema,
    @Deprecated('This argument is not used, set it on the factory instead')
    int maxReaders = SqliteOptions.defaultMaxReaders,
    Logger? logger,
    PowerSyncPlatform platform = const PowerSyncPlatform(),
  }) {
    return PowerSyncDatabase.withDatabase(
      database: SqliteDatabase.withFactory(openFactory),
      schema: schema,
      logger: logger,
      platform: platform,
    );
  }

  /// Open a PowerSyncDatabase on an existing [SqliteDatabase].
  ///
  /// Migrations are run on the database when this constructor is called.
  ///
  /// [logger] defaults to [autoLogger], which logs to the console in debug builds.
  factory PowerSyncDatabase.withDatabase({
    required Schema schema,
    required SqliteDatabase database,
    Logger? logger,
    @Deprecated("Use [logger] instead") Logger? loggers,
    PowerSyncPlatform platform = const PowerSyncPlatform(),
  }) {
    return openPowerSyncDatabase(
      schema,
      database,
      loggers ?? logger ?? autoLogger,
      platform,
    );
  }

  /// The default [SqliteOpenFactory] for PowerSync databases on the current
  /// platform.
  ///
  /// On native platforms, this returns a [NativePowerSyncOpenFactory]. On the
  /// web, this returns a [WebPowerSyncOpenFactory]. Both of these classes can
  /// be extended if additional customization is necessary, and these instances
  /// can be passed to the [PowerSyncDatabase.withFactory] constructor.
  ///
  /// If [encryption] is passed, PowerSync will use an encrypted database. This
  /// requires additional setup, see the [EncryptionOptions] class for details.
  static SqliteOpenFactory openFactory({
    required String path,
    SqliteOptions options = const SqliteOptions(),
    EncryptionOptions? encryption,
  }) {
    return powerSyncOpenFactory(path, options, encryption);
  }

  /// Check that a supported version of the powersync extension is loaded.
  Future<void> _checkVersion() async {
    // Get version
    String version;
    try {
      final row = await database.get(
        'SELECT powersync_rs_version() as version',
      );
      version = row['version'] as String;
    } catch (e) {
      throw SqliteException(
        extendedResultCode: 1,
        message: 'The powersync extension is not loaded correctly. Details: $e',
      );
    }

    PowerSyncCoreVersion.parse(version).checkSupported();
  }

  /// Wait for initialization to complete.
  ///
  /// While initializing is automatic, this helps to catch and report initialization errors.
  Future<void> initialize() {
    return isInitialized;
  }

  /// Returns a [Future] which will resolve once at least one full sync cycle
  /// has completed (meaninng that the first consistent checkpoint has been
  /// reached across all buckets).
  ///
  /// When [priority] is null (the default), this method waits for the first
  /// full sync checkpoint to complete. When set to a [StreamPriority] however,
  /// it completes once all buckets within that priority (as well as those in
  /// higher priorities) have been synchronized at least once.
  Future<void> waitForFirstSync({StreamPriority? priority}) async {
    bool matches(SyncStatus status) {
      if (priority == null) {
        return status.hasSynced == true;
      } else {
        return status.statusForPriority(priority).hasSynced == true;
      }
    }

    return _connections.firstStatusMatching(matches);
  }

  @protected
  @visibleForTesting
  void setStatus(SyncStatus status) {
    _connections.manuallyChangeSyncStatus(status);
  }

  @override
  bool get closed {
    return database.closed;
  }

  /// Close the database, releasing resources.
  ///
  /// Also [disconnect]s any active connection.
  ///
  /// Once close is called, this connection cannot be used again - a new one
  /// must be constructed.
  @override
  Future<void> close() async {
    // Don't close in the middle of the initialization process.
    await isInitialized;

    if (!database.closed) {
      // Disconnect any active sync connection.
      await disconnect();

      devtools.handleClosed(this);

      // Now we can close the database
      await database.close();

      // If there are paused subscriptions on the status stream, don't delay
      // closing the database because of that.
      _connections.close();
      await _activeGroup.close();
    }
  }

  /// Connect to the PowerSync service, and keep the databases in sync.
  ///
  /// The connection is automatically re-opened if it fails for any reason.
  ///
  /// To set sync parameters used in your sync rules (if any), use
  /// [SyncOptions.params]. [SyncOptions] can also be used to tune the behavior
  /// of the sync client, see that class for more information.
  ///
  /// For [connector], use either a [PowerSyncBackendConnector] or one of the
  /// constructors on [ConnectRequest].
  ///
  /// Status changes are reported on [statusStream].
  Future<void> connect({
    required ConnectRequest connector,
    SyncOptions? options,
    @Deprecated('Use SyncOptions.crudThrottleTime instead')
    Duration? crudThrottleTime,
    Map<String, dynamic>? params,
  }) async {
    // The initialization process acquires a sync connect lock (through
    // updateSchema), so ensure the database is ready before we try to acquire
    // the lock for the connection.
    await initialize();

    final resolvedOptions = ResolvedSyncOptions.resolve(
      options,
      crudThrottleTime: options?.crudThrottleTime ?? crudThrottleTime,
      // ignore: deprecated_member_use_from_same_package
      retryDelay: options?.retryDelay ?? retryDelay,
      params: params,
    );

    var internalConnector = connector.toInternal(this);

    if (resolvedOptions.checkpointMode is! RequestsCheckpointMode &&
        (internalConnector.authenticator?.mightPostCheckpointRequests ??
            false)) {
      logger.warning(
        'A CustomCheckpointRequestConnector was used with legacy checkpoints, '
        'postCheckpointRequest will not get called',
      );
    }

    if (devtools.enable) {
      if (devtools.ExposedPowerSyncDatabase.byDatabase[this]
          case final exposed?) {
        exposed.lastConnectOptions = resolvedOptions;
        devtools.ExposedPowerSyncDatabase.postChangeEvent();

        if (internalConnector.authenticator case final originalAuthenticator?) {
          internalConnector = InternalConnector(
            ExposeCredentialsConnector(originalAuthenticator, this),
            internalConnector.uploader,
          );
        }
      }
    }
    await _connections.connect(
      connector: internalConnector,
      options: resolvedOptions,
    );
  }

  /// Internal method to establish a sync client connection.
  ///
  /// This method will always be wrapped in an exclusive mutex through the
  /// [connect] method and should not be called elsewhere.
  /// This method will only be called internally when no other sync client is
  /// active, so the method should not call [disconnect] itself.
  @protected
  @internal
  Future<RemoteStreamingSyncHandle> connectInternal({
    required InternalConnector connector,
    required ResolvedSyncOptions options,
    required List<SubscribedStream> initiallyActiveStreams,
    required Stream<List<SubscribedStream>> activeStreams,
    required AbortController abort,
    required Zone asyncWorkZone,
  });

  /// Close the sync connection.
  ///
  /// Use [connect] to connect again.
  Future<void> disconnect() async {
    if (!database.closed) {
      await _connections.disconnect();
    }
  }

  /// Disconnect and clear the database.
  ///
  /// Use this when logging out.
  ///
  /// The database can still be queried after this is called, but the tables
  /// would be empty.
  ///
  /// To preserve data in local-only tables, set [clearLocal] to false.
  ///
  /// A [soft] clear deletes publicly visible tables, but keeps internal copies
  /// of data synced in the database. This usually means that if [connect] is
  /// later called again with a JWT from the same user, the first sync is very
  /// fast because all internal data is still available. When a different user
  /// logs in, no old data would be visible at any point. Using soft deletes
  /// is recommended where it's not a security issue that old data could be
  /// reconstructed from internal database tables.
  Future<void> disconnectAndClear({
    bool clearLocal = true,
    bool soft = false,
  }) async {
    await disconnect();

    await writeTransaction((tx) async {
      var flags = 0;
      if (clearLocal) flags |= 1;
      if (soft) flags |= 2;

      await tx.execute('select powersync_clear(?)', [flags]);
    });
    await _connections.resolveOfflineSyncStatus();
  }

  @Deprecated('Use [disconnectAndClear] instead.')
  Future<void> disconnectedAndClear() async {
    await disconnectAndClear();
  }

  /// Whether a connection to the PowerSync service is currently open.
  bool get connected {
    return currentStatus.connected;
  }

  /// Replace the schema with a new version.
  /// This is for advanced use cases - typically the schema should just be
  /// specified once in the constructor.
  ///
  /// Cannot be used while connected - this should only be called before [connect].
  Future<void> updateSchema(Schema schema) async {
    schema.validate();

    await _activeGroup.syncConnectMutex.lock(() async {
      _connections.checkNotConnected();

      this.schema = schema;
      await database.writeTransaction(
        (tx) => schema_logic.updateSchema(tx, schema),
      );
    });
  }

  /// Get an unique id for this client.
  /// This id is only reset when the database is deleted.
  Future<String> getClientId() async {
    final row = await get('SELECT powersync_client_id() as client_id');
    return row['client_id'] as String;
  }

  /// Get upload queue size estimate and count.
  Future<UploadQueueStats> getUploadQueueStats({
    bool includeSize = false,
  }) async {
    if (includeSize) {
      final row = await getOptional(
        'SELECT SUM(length(cast(data as blob)) + 20) as size, count(*) as count FROM ps_crud',
      );
      return UploadQueueStats(
        count: row?['count'] as int? ?? 0,
        size: row?['size'] as int? ?? 0,
      );
    } else {
      final row = await getOptional('SELECT count(*) as count FROM ps_crud');
      return UploadQueueStats(count: row?['count'] as int? ?? 0);
    }
  }

  /// Get a batch of crud data to upload.
  ///
  /// Returns null if there is no data to upload.
  ///
  /// Use this from the [PowerSyncBackendConnector.uploadData]` callback.
  ///
  /// Once the data have been successfully uploaded, call [CrudBatch.complete] before
  /// requesting the next batch.
  ///
  /// Use [limit] to specify the maximum number of updates to return in a single
  /// batch.
  ///
  /// This method does include transaction ids in the result, but does not group
  /// data by transaction. One batch may contain data from multiple transactions,
  /// and a single transaction may be split over multiple batches.
  Future<CrudBatch?> getCrudBatch({int limit = 100}) async {
    final rows = await getAll(
      'SELECT id, tx_id, data FROM ps_crud ORDER BY id ASC LIMIT ?',
      [limit + 1],
    );
    List<CrudEntry> all = [for (var row in rows) CrudEntry.fromRow(row)];

    var haveMore = false;
    if (all.length > limit) {
      all.removeLast();
      haveMore = true;
    }
    if (all.isEmpty) {
      return null;
    }
    final last = all[all.length - 1];
    return CrudBatch(
      crud: all,
      haveMore: haveMore,
      complete: BucketStorage(this).crudCompletionCallback(last.clientId),
    );
  }

  /// Get the next recorded transaction to upload.
  ///
  /// Returns null if there is no data to upload.
  ///
  /// Use this from the [PowerSyncBackendConnector.uploadData]` callback.
  ///
  /// Once the data have been successfully uploaded, call [CrudTransaction.complete] before
  /// requesting the next transaction.
  ///
  /// Unlike [getCrudBatch], this only returns data from a single transaction at a time.
  /// All data for the transaction is loaded into memory.
  Future<CrudTransaction?> getNextCrudTransaction() {
    return getCrudTransactions().firstOrNull;
  }

  /// Returns a stream of completed transactions with local writes against the
  /// database.
  ///
  /// This is typically used from the [PowerSyncBackendConnector.uploadData]
  /// method. Each entry emitted by the stream is a full transaction containing
  /// all local writes made while that transaction was active.
  ///
  /// Unlike [getNextCrudTransaction], which always returns the oldest
  /// transaction that hasn't been [CrudTransaction.complete]d yet, this stream
  /// can be used to receive multiple transactions. Calling
  /// [CrudTransaction.complete] will mark that transaction and all prior
  /// transactions emitted by the stream as completed.
  ///
  /// This can be used to upload multiple transactions in a single batch, e.g.
  /// with:
  ///
  /// ```dart
  /// CrudTransaction? lastTransaction;
  /// final batch = <CrudEntry>[];
  ///
  /// await for (final transaction in powersync.nextCrudTransactions()) {
  ///   batch.addAll(transaction.crud);
  ///   lastTransaction = transaction;
  ///
  ///   if (batch.length > 100) {
  ///     break;
  ///   }
  /// }
  ///
  /// if (batch.isNotEmpty) {
  ///   await uploadBatch(batch);
  ///   lastTransaction!.complete();
  /// }
  /// ```
  ///
  /// If there is no local data to upload, the stream emits a single `onDone`
  /// event.
  Stream<CrudTransaction> getCrudTransactions() async* {
    var lastCrudItemId = -1;
    const sql = '''
WITH RECURSIVE crud_entries AS (
  SELECT id, tx_id, data FROM ps_crud WHERE id = (SELECT min(id) FROM ps_crud WHERE id > ?)
  UNION ALL
  SELECT ps_crud.id, ps_crud.tx_id, ps_crud.data FROM ps_crud
    INNER JOIN crud_entries ON crud_entries.id + 1 = rowid
  WHERE crud_entries.tx_id = ps_crud.tx_id
)
SELECT * FROM crud_entries;
''';

    while (true) {
      final nextTransaction = await getAll(sql, [lastCrudItemId]);
      if (nextTransaction.isEmpty) {
        break;
      }

      final items = [for (var row in nextTransaction) CrudEntry.fromRow(row)];
      final last = items.last;
      final txId = last.transactionId;

      yield CrudTransaction(
        crud: items,
        complete: BucketStorage(this).crudCompletionCallback(last.clientId),
        transactionId: txId,
      );
      lastCrudItemId = last.clientId;
    }
  }

  @override
  Future<T> readTransaction<T>(
    Future<T> Function(SqliteReadContext tx) callback, {
    Duration? lockTimeout,
  }) async {
    await isInitialized;
    return database.readTransaction(callback, lockTimeout: lockTimeout);
  }

  @override
  Future<T> abortableReadLock<T>(
    Future<T> Function(SqliteReadContext tx) callback, {
    Future<void>? abortTrigger,
    String? debugContext,
  }) async {
    await isInitialized;
    return database.abortableReadLock(
      callback,
      abortTrigger: abortTrigger,
      debugContext: debugContext,
    );
  }

  @override
  Future<T> abortableWriteLock<T>(
    Future<T> Function(SqliteWriteContext tx) callback, {
    Future<void>? abortTrigger,
    String? debugContext,
  }) async {
    await isInitialized;
    return database.abortableWriteLock(
      callback,
      abortTrigger: abortTrigger,
      debugContext: debugContext,
    );
  }

  @override
  Stream<ResultSet> watch(
    String sql, {
    List<Object?> parameters = const [],
    Duration? throttle = const Duration(milliseconds: 30),
    Iterable<String>? triggerOnTables,
  }) {
    if (triggerOnTables == null || triggerOnTables.isEmpty) {
      return database.watch(sql, parameters: parameters, throttle: throttle);
    }
    List<String> powersyncTables = [];
    for (String tableName in triggerOnTables) {
      powersyncTables.add(tableName);
      powersyncTables.add(_prefixTableNames(tableName, 'ps_data__'));
      powersyncTables.add(_prefixTableNames(tableName, 'ps_data_local__'));
    }
    return database.watch(
      sql,
      parameters: parameters,
      throttle: throttle,
      triggerOnTables: powersyncTables,
    );
  }

  @protected
  String _prefixTableNames(String tableName, String prefix) {
    String prefixedString = tableName.replaceRange(0, 0, prefix);
    return prefixedString;
  }

  @override
  Future<bool> getAutoCommit() {
    return database.getAutoCommit();
  }

  @override
  Future<void> refreshSchema() async {
    await database.refreshSchema();
  }

  /// Create a [SyncStream] instance for the given [name] and [parameters].
  ///
  /// Use [SyncStream.subscribe] to subscribe to the returned stream.
  SyncStream syncStream(String name, [Map<String, Object?>? parameters]) {
    return _connections.syncStream(name, parameters);
  }

  /// Requests a checkpoint from the PowerSync service.
  ///
  /// The returned request can be awaited (using [CheckpointRequest.waitForSync])
  /// to confirm that the local database has applieed server-side changes up to
  /// the checkpoint. This method requires an active or connecting sync client
  /// connected with [CheckpointMode.requests] and PowerSync service version
  /// 1.24.0 or later.
  ///
  /// It throws a [CheckpointRequestException] if requesting the checkpoint has
  /// failed, e.g. because the database is not connected.
  @experimental
  Future<CheckpointRequest> requestCheckpoint() {
    return _connections.requestCheckpoint();
  }
}

@internal
abstract base class BasePowerSyncDatabase extends PowerSyncDatabase {
  @override
  Schema schema;

  @override
  final SqliteDatabase database;

  @override
  @protected
  late Future<void> isInitialized;

  @override
  Logger logger;

  final PowerSyncPlatform platform;

  BasePowerSyncDatabase({
    required this.schema,
    required this.database,
    required this.logger,
    required this.platform,
  }) : super._() {
    devtools.handleCreated(this);
    isInitialized = baseInit();
  }

  @protected
  Future<void> baseInit() async {
    String identifier = 'memory';
    try {
      identifier = database.openFactory.path;
    } catch (ignore) {
      // The in-memory database used in some tests doesn't have an open factory.
    }

    _activeGroup = ActiveDatabaseGroup.referenceDatabase(identifier, platform);
    if (_activeGroup.refCount > 1) {
      logger.warning(
        'Multiple instances for the same database have been detected. '
        'This can cause unexpected results, please check your PowerSync client '
        'instantiation logic if this is not intentional',
      );
    }
    _connections = ConnectionManager(this);

    await database.initialize();
    await _checkVersion();
    await database.writeTransaction(
      (tx) => tx.execute('SELECT powersync_init();'),
    );
    await updateSchema(schema);
    await _connections.resolveOfflineSyncStatus();
  }

  /// Disconnects, then connects again with the last known options.
  ///
  /// This is only used for the DevTools integration.
  Future<void> reconnect() {
    return _connections.reconnect();
  }
}

@internal
Stream<UpdateNotification> powerSyncUpdateNotifications(
  Stream<UpdateNotification> inner,
) {
  return inner
      .map(
        (update) => PowerSyncUpdateNotification.fromUpdateNotification(update),
      )
      .where((update) => update.isNotEmpty)
      .cast<UpdateNotification>();
}
