import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'package:meta/meta.dart';

import 'package:logging/logging.dart';
import 'package:powersync/src/platform_specific/int64.dart';
import 'package:powersync/src/sync/bucket_storage.dart';
import 'package:powersync/src/connector.dart';
import 'package:powersync/src/database/powersync_database.dart';
import 'package:powersync/src/isolate_completer.dart';
import 'package:powersync/src/log_internal.dart';
import 'package:powersync/src/sync/internal_connector.dart';
import 'package:powersync/src/sync/options.dart';
import 'package:powersync/src/sync/streaming_sync.dart';
import 'package:sqlite_async/sqlite_async.dart';

import '../../sync/status_update.dart';
import 'sync_isolate_protocol.dart';

/// A PowerSync managed database.
///
///Native implementation for [PowerSyncDatabase]
///
/// Use one instance per database file.
///
/// Use [PowerSyncDatabase.connect] to connect to the PowerSync service,
/// to keep the local database in sync with the remote database.
///
/// All changes to local tables are automatically recorded, whether connected
/// or not. Once connected, the changes are uploaded.
final class NativePowerSyncDatabase extends BasePowerSyncDatabase {
  NativePowerSyncDatabase({
    required super.schema,
    required super.database,
    required super.logger,
    required super.platform,
  });

  @override
  @internal
  Future<StreamingSync> openSyncClient({
    required InternalConnector connector,
    required ResolvedSyncOptions options,
    required List<SubscribedStream> initiallyActiveStreams,
  }) {
    return _IsolateSyncHandle.spawn(
      this,
      connector,
      options,
      initiallyActiveStreams,
    );
  }
}

/// A [StreamingSync] implementation running in a background isolate.
///
/// The isolate is spawned by [_IsolateSyncHandle.spawn], but it only starts
/// syncing once [streamingSync] is called.
final class _IsolateSyncHandle implements StreamingSync {
  final NativePowerSyncDatabase _db;
  final InternalConnector _connector;

  final ReceivePort _receiveMessages = ReceivePort();
  final ReceivePort _receiveUnhandledErrors = ReceivePort();
  final ReceivePort _receiveExit = ReceivePort();
  final IsolateResultCollection _results = IsolateResultCollection();
  final MutexServer _mutexServer;
  final StreamController<String> _diagnostics = StreamController();
  final StreamController<SyncStatusUpdate> _statusUpdates = StreamController();

  /// Connector calls currently being handled for the sync isolate, keyed by
  /// their abort token.
  final Map<int, Completer<void>> _pendingConnectorCalls = {};

  SyncIsolatePort? _isolatePort;
  final Completer<void> _hasIsolatePort = Completer();
  final Completer<void> _isolateExited = Completer();

  Future<void>? _shutdown;

  _IsolateSyncHandle._(this._db, this._connector)
    : _mutexServer = MutexServer({
        'sync': _db.group.syncMutex,
        'crud': _db.group.crudMutex,
      });

  Logger get _logger => _db.logger;

  SyncIsolatePort get _port => _isolatePort!;

  static Future<_IsolateSyncHandle> spawn(
    NativePowerSyncDatabase db,
    InternalConnector connector,
    ResolvedSyncOptions options,
    List<SubscribedStream> initiallyActiveStreams,
  ) async {
    final handle = _IsolateSyncHandle._(db, connector);
    await handle._spawn(options, initiallyActiveStreams);

    // This isolate owns the sync isolate, so close it when we exit.
    Isolate.current.addOnExitListener(
      handle._port.port,
      response: SyncIsolatePort.closeNotification,
    );

    return handle;
  }

  Future<void> _spawn(
    ResolvedSyncOptions options,
    List<SubscribedStream> initiallyActiveStreams,
  ) async {
    _receiveMessages.listen(_handleMessage);
    _receiveUnhandledErrors.listen((message) {
      // Sample error:
      // flutter: [PowerSync] WARNING: 2023-06-28 16:34:11.566122: Sync Isolate error
      // flutter: [Connection closed while receiving data, #0      IOClient.send.<anonymous closure> (package:http/src/io_client.dart:76:13)
      // #1      Stream.handleError.<anonymous closure> (dart:async/stream.dart:929:16)
      // #2      _HandleErrorStream._handleError (dart:async/stream_pipe.dart:269:17)
      // #3      _ForwardingStreamSubscription._handleError (dart:async/stream_pipe.dart:157:13)
      // #4      _HttpClientResponse.listen.<anonymous closure> (dart:_http/http_impl.dart:707:16)
      // ...
      _logger.severe('Sync Isolate error', message);

      // Fatal errors are enabled, so the isolate will exit soon, which
      // completes the pending streamingSync() call. The connection manager
      // will then reconnect if necessary.
    });
    _receiveExit.listen((message) {
      _logger.fine('Sync Isolate exit');
      _isolateExited.complete();
    });

    final path = _db.database.openFactory.path;
    try {
      await Isolate.spawn(
        _syncIsolate,
        _PowerSyncDatabaseIsolateArgs(
          SyncClientPort(_receiveMessages.sendPort),
          path,
          options,
          jsonEncode(_db.schema),
          _connector.authenticator != null,
          _connector.uploader != null,
          initiallyActiveStreams,
        ),
        debugName: 'Sync $path',
        onError: _receiveUnhandledErrors.sendPort,
        errorsAreFatal: true,
        onExit: _receiveExit.sendPort,
      );
    } catch (_) {
      _releaseResources();
      rethrow;
    }

    await Future.any([_hasIsolatePort.future, _isolateExited.future]);
    if (!_hasIsolatePort.isCompleted) {
      _releaseResources();
      throw StateError('Sync isolate exited before it was ready.');
    }
  }

  Future<void> _handleConnectorCall<T>(
    PortCompleter<T> completer,
    int abortToken,
    Future<T> Function(Future<void> abortSignal) body,
  ) {
    final abortSignal = _pendingConnectorCalls[abortToken] = Completer();
    return completer.handle(() => body(abortSignal.future)).whenComplete(() {
      if (_pendingConnectorCalls.remove(abortToken) case final signal?) {
        signal.complete();
      }
    });
  }

  Future<void> _handleMessage(Object? data) async {
    final (type, payload) = data as SyncIsolateToClientMessage;
    switch (type) {
      case SyncIsolateToClientMessageType.getCredentialsCached:
        final (completer, abortToken) =
            payload as (PortCompleter<PowerSyncCredentials?>, int);
        await _handleConnectorCall(completer, abortToken, (abortSignal) async {
          final token = await _connector.authenticator!.getCredentialsCached(
            abortSignal,
          );
          _logger.fine('Credentials: $token');
          return token;
        });
      case SyncIsolateToClientMessageType.prefetchCredentials:
        _logger.fine('Refreshing credentials');
        final (completer, abortToken, invalidate) =
            payload as (PortCompleter<PowerSyncCredentials?>, int, bool);

        await _handleConnectorCall(completer, abortToken, (abortSignal) {
          return _connector.authenticator!.prefetchCredentials(
            invalidate: invalidate,
            abortSignal: abortSignal,
          );
        });
      case SyncIsolateToClientMessageType.init:
        _isolatePort = SyncIsolatePort(payload as SendPort);
        _hasIsolatePort.complete();
      case SyncIsolateToClientMessageType.uploadCrud:
        final (completer, abortToken) = payload as (PortCompleter<void>, int);
        await _handleConnectorCall(completer, abortToken, (abortSignal) {
          return _connector.uploader!.upload(abortSignal);
        });
      case SyncIsolateToClientMessageType.customCheckpointRequest:
        final (completer, abortToken, clientId, requestId) =
            payload as (PortCompleter<String?>, int, String, String);
        await _handleConnectorCall(completer, abortToken, (abortSignal) async {
          return await _connector.authenticator!.postCheckpointRequest(
            clientId,
            requestId,
            abortSignal,
          );
        });
      case SyncIsolateToClientMessageType.abortConnectorCall:
        _pendingConnectorCalls.remove(payload as int)?.complete();
      case SyncIsolateToClientMessageType.statusUpdate:
        final update = payload as SyncStatusUpdate;
        if (update.downloadError case final SerializedError e) {
          update.downloadError = e.recoverError();
        }
        if (update.uploadError case final SerializedError e) {
          update.uploadError = e.recoverError();
        }

        _statusUpdates.add(update);
      case SyncIsolateToClientMessageType.diagnostics:
        _diagnostics.add(payload as String);
      case SyncIsolateToClientMessageType.log:
        LogRecord record = payload as LogRecord;
        _logger.log(
          record.level,
          record.message,
          record.error,
          record.stackTrace,
        );
      case SyncIsolateToClientMessageType.mutexAcquire:
        final (name, id) = payload as (String, int);
        _mutexServer.acquireRequest(_port, name, id);
      case SyncIsolateToClientMessageType.mutexRelease:
        _mutexServer.releaseRequest(payload as int);
    }
  }

  @override
  Stream<String> get diagnostics => _diagnostics.stream;

  @override
  Stream<SyncStatusUpdate> get statusUpdates => _statusUpdates.stream;

  @override
  Future<void> streamingSync() async {
    final pending = _results.createPending<void>();
    _port.startSync(pending.completer);

    try {
      await pending.future;
    } catch (_) {
      // If we've asked the isolate to stop, errors caused by it shutting down
      // before reporting a result are expected.
      if (_shutdown == null) rethrow;
    }
  }

  @override
  void updateSubscriptions(List<SubscribedStream> streams) {
    _port.sendChangedSubscriptions(streams);
  }

  @override
  Future<Int64> requestCheckpoint() {
    final pending = _results.createPending<Int64>();
    _port.requestCheckpoint(pending.completer);
    return pending.future;
  }

  @override
  Future<void> abort() {
    return _shutdown ??= Future(() async {
      // Sending to the isolate is a no-op if it has already exited.
      _port.sendClose();
      // Only complete after the isolate shuts down. This ensures absolutely no
      // trace of this sync client remains.
      await _isolateExited.future;
      _releaseResources();
    });
  }

  void _releaseResources() {
    _results.close();
    _receiveMessages.close();
    _receiveUnhandledErrors.close();
    _receiveExit.close();
    _diagnostics.close();
    _statusUpdates.close();
    _mutexServer.handleChildIsolateExit();
    for (final pending in _pendingConnectorCalls.values) {
      pending.complete();
    }
    _pendingConnectorCalls.clear();

    if (_isolatePort case final port?) {
      Isolate.current.removeOnExitListener(port.port);
    }
  }
}

class _PowerSyncDatabaseIsolateArgs {
  final SyncClientPort sPort;
  final String databaseName;
  final ResolvedSyncOptions options;
  final String schemaJson;
  final bool hasAuthenticator;
  final bool hasUploader;
  final List<SubscribedStream> initiallyActiveStreams;

  _PowerSyncDatabaseIsolateArgs(
    this.sPort,
    this.databaseName,
    this.options,
    this.schemaJson,
    this.hasAuthenticator,
    this.hasUploader,
    this.initiallyActiveStreams,
  );
}

Future<void> _syncIsolate(_PowerSyncDatabaseIsolateArgs args) async {
  final sPort = args.sPort;
  final rPort = ReceivePort();
  final results = IsolateResultCollection();

  // Because the original database is still active at the time this is called,
  // creating another database at the same path will use the same underlying
  // connection pool.
  final database = SqliteDatabase(path: args.databaseName);
  final mutexes = RemoteMutexes(sPort);

  StreamingSyncImplementation? openedStreamingSync;

  Completer<void> shutdownCompleter = Completer();

  Future<void> shutdown() {
    if (!shutdownCompleter.isCompleted) {
      shutdownCompleter.complete(
        Future(() async {
          await openedStreamingSync?.abort();
          await database.close();

          rPort.close();
          results.close();
        }),
      );
    }

    return shutdownCompleter.future;
  }

  // Is there a way to avoid the overhead if logging is not enabled?
  // This only takes effect in this isolate.
  isolateLogger.level = Level.ALL;
  isolateLogger.onRecord.listen((record) {
    var copy = LogRecord(
      record.level,
      record.message,
      record.loggerName,
      record.error,
      record.stackTrace,
    );
    sPort.sendLog(copy);
  });

  runZonedGuarded(
    () {
      final storage = BucketStorage(database);
      final connectorCalls = _ConnectorCalls(results, sPort);
      final sync = openedStreamingSync = StreamingSyncImplementation(
        adapter: storage,
        schemaJson: args.schemaJson,
        connector: InternalConnector(
          args.hasAuthenticator
              ? _ClientPortAuthenticator(connectorCalls)
              : null,
          args.hasUploader ? _ClientPortUploader(connectorCalls) : null,
        ),
        crudUpdateTriggerStream: database.onChange([
          'ps_crud',
        ], throttle: args.options.crudThrottleTime),
        options: args.options,
        activeSubscriptions: args.initiallyActiveStreams,
        syncMutex: mutexes.mutex('sync'),
        crudMutex: mutexes.mutex('crud'),
      );

      sync.statusUpdates.listen((event) {
        sPort.sendStatusUpdate(event);
      });
      sync.diagnostics.listen((event) {
        sPort.sendDiagnostics(event);
      });

      rPort.listen((message) async {
        if (message == SyncIsolatePort.closeNotification) {
          // We can only send primitive types as close notifications, but we
          // should treat it as a close request.
          message = (ClientToSyncIsolateMessageType.close, null);
        }

        final (type, payload) = message as ClientToSyncIsolateMessage;
        switch (type) {
          case ClientToSyncIsolateMessageType.startSync:
            (payload as PortCompleter<void>).handle(sync.streamingSync);
          case ClientToSyncIsolateMessageType.close:
            shutdown();
          case ClientToSyncIsolateMessageType.changedSubscriptions:
            sync.updateSubscriptions(payload as List<SubscribedStream>);
          case ClientToSyncIsolateMessageType.mutexGranted:
            mutexes.markGranted(payload as int);
          case ClientToSyncIsolateMessageType.requestCheckpoint:
            (payload as PortCompleter<Int64>).handle(sync.requestCheckpoint);
        }
      });

      // Sync is only started once the client sends a startSync message.
      sPort.sendInit(rPort.sendPort);
    },
    (error, stack) async {
      // Properly dispose the database if an uncaught error occurs.
      // Unfortunately, this does not handle disposing while the database is opening.
      // This should be rare - any uncaught error is a bug. And in most cases,
      // it should occur after the database is already open.
      await shutdown();
      Error.throwWithStackTrace(error, stack);
    },
  );
}

/// Forwards connector calls from the sync isolate to the client, along with
/// their abort signals.
final class _ConnectorCalls {
  final IsolateResultCollection _results;
  final SyncClientPort port;
  int _nextAbortToken = 0;

  _ConnectorCalls(this._results, this.port);

  /// Sends a request for a connector call to the client isolate.
  ///
  /// If [abortSignal] completes before we have a response, also asks the client
  /// to abort the call.
  Future<T> abortableCall<T>(
    Future<void> abortSignal,
    void Function(PortCompleter<T> completer, int abortToken) send,
  ) {
    final abortToken = _nextAbortToken++;
    final result = _results.createPending<T>();
    send(result.completer, abortToken);

    var hasResponse = false;
    abortSignal.then((_) {
      if (!hasResponse) port.sendAbortConnectorCall(abortToken);
    });
    return result.future.whenComplete(() => hasResponse = true);
  }
}

final class _ClientPortAuthenticator implements InternalAuthenticator {
  final _ConnectorCalls _calls;

  _ClientPortAuthenticator(this._calls);

  @override
  bool get mightPostCheckpointRequests => true;

  @override
  Future<PowerSyncCredentials?> getCredentialsCached(Future<void> abortSignal) {
    return _calls.abortableCall(
      abortSignal,
      _calls.port.sendGetCredentialsCached,
    );
  }

  @override
  FutureOr<String?> postCheckpointRequest(
    String clientId,
    String requestId,
    Future<void> abortSignal,
  ) {
    return _calls.abortableCall<String?>(abortSignal, (completer, abortToken) {
      _calls.port.sendCustomCheckpointRequest(
        completer,
        abortToken,
        clientId,
        requestId,
      );
    });
  }

  @override
  Future<PowerSyncCredentials?> prefetchCredentials({
    bool invalidate = false,
    required Future<void> abortSignal,
  }) {
    return _calls.abortableCall<PowerSyncCredentials?>(abortSignal, (
      completer,
      abortToken,
    ) {
      _calls.port.sendPrefetchCredentials(completer, abortToken, invalidate);
    });
  }
}

final class _ClientPortUploader implements InternalMutationUploader {
  final _ConnectorCalls _calls;

  _ClientPortUploader(this._calls);

  @override
  Future<void> upload(Future<void> abortSignal) {
    return _calls.abortableCall(abortSignal, _calls.port.sendUploadCrud);
  }
}
