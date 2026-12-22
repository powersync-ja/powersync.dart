import 'dart:async';
import 'dart:js_interop';

import 'package:meta/meta.dart';
import 'package:powersync/src/sync/status_update.dart';
import 'package:powersync/src/web/worker_utils.dart';
import 'package:sqlite_async/web.dart';
import 'package:web/web.dart' hide Client;

import '../database/powersync_database.dart';
import '../platform_specific/int64.dart';
import '../platform_specific/web.dart';
import '../sync/internal_connector.dart';
import '../sync/options.dart';
import '../sync/streaming_sync.dart';
import 'sync_worker_protocol.dart';

class SyncWorkerHandle implements StreamingSync {
  final PowerSyncDatabase database;
  final InternalConnector connector;
  final SyncOptions options;
  late final WorkerCommunicationChannel _channel;
  List<SubscribedStream> subscriptions;

  final StreamController<SyncStatusUpdate> _status =
      StreamController.broadcast();
  final StreamController<String> _diagnostics = StreamController();
  final Completer<void> _aborted = Completer();

  @visibleForTesting
  SyncWorkerHandle({
    required this.database,
    required this.connector,
    required this.options,
    required MessagePort sendToWorker,
    required SharedWorker? worker,
    required this.subscriptions,
  }) {
    _channel = WorkerCommunicationChannel(
      port: sendToWorker,
      errors: worker != null
          ? EventStreamProviders.errorEvent.forTarget(worker)
          : null,
      logger: database.logger,
      exposedHttpClient: options.httpClient?.call(),
      requestHandler: (type, payload, abortSignal) async {
        switch (type) {
          case SyncWorkerMessageType.requestEndpoint:
            final endpoint = await (database.database as WebSqliteConnection)
                .exposeEndpoint();

            return (
              WebEndpoint(
                databaseName: endpoint.connectName,
                databasePort: endpoint.connectPort,
                lockName: endpoint.lockName,
              ),
              [endpoint.connectPort].toJS,
            );
          case SyncWorkerMessageType.uploadCrud:
            await connector.uploader!.upload(abortSignal);
            return (JSObject(), null);
          case SyncWorkerMessageType.invalidCredentialsCallback:
          case SyncWorkerMessageType.prefetchCredentialsCallback:
            final credentials = await connector.authenticator!
                .prefetchCredentials(
                  invalidate:
                      type == SyncWorkerMessageType.invalidCredentialsCallback,
                  abortSignal: abortSignal,
                );
            return (
              credentials != null
                  ? SerializedCredentials.from(credentials)
                  : null,
              null,
            );
          case SyncWorkerMessageType.credentialsCallback:
            final credentials = await connector.authenticator!
                .getCredentialsCached(abortSignal);
            return (
              credentials != null
                  ? SerializedCredentials.from(credentials)
                  : null,
              null,
            );
          case SyncWorkerMessageType.customCheckpointRequest:
            final request = payload as CustomCheckpointRequest;
            final resolved = await connector.authenticator!
                .postCheckpointRequest(
                  request.clientId,
                  request.requestId,
                  abortSignal,
                );

            return (resolved?.toJS, null);
          default:
            throw StateError('Unexpected message type $type');
        }
      },
    );

    _channel.events.listen((data) {
      final (type, payload) = data;
      if (type == SyncWorkerMessageType.notifySyncStatus) {
        _status.add((payload as SerializedSyncStatusUpdate).toDart());
      } else if (type == SyncWorkerMessageType.handleDiagnostics) {
        _diagnostics.add((payload as JSString).toDart);
      }
    });

    _channel.closed.whenComplete(() {
      _status.close();
      _diagnostics.close();
    });
  }

  static Future<SyncWorkerHandle> start({
    required PowerSyncDatabase database,
    required InternalConnector connector,
    required Uri workerUri,
    required SyncOptions options,
    required List<SubscribedStream> subscriptions,
  }) async {
    final worker = SharedWorker(workerUri.toString().toJS);
    final MessageChannel(:port1, :port2) = MessageChannel();

    // We can't use this port directly because the worker is also used to host
    // databases. So the first step is to establish a sync protocol channel on
    // the shared worker.
    worker.port.start();
    worker.port.postMessage(
      SharedWorkerMessage(isForSyncWorker: true, message: port2),
      [port2].toJS,
    );

    final handle = SyncWorkerHandle(
      options: options,
      database: database,
      connector: connector,
      sendToWorker: port1,
      worker: worker,
      subscriptions: subscriptions,
    );

    // Make sure that the worker is working, or throw immediately.
    await handle._channel.ping();

    return handle;
  }

  @override
  Stream<String> get diagnostics => _diagnostics.stream;

  Future<void> close() async {
    await abort();
    await closeChannel();
  }

  @visibleForTesting
  Future<void> closeChannel() {
    return _channel.close();
  }

  @override
  Future<void> abort() async {
    if (!_aborted.isCompleted) {
      _aborted.complete();
    }

    if (!_channel.isClosed) {
      await _channel.abortSynchronization();
    }
  }

  @override
  Future<Int64> requestCheckpoint() async {
    final checkpoint = await _channel.requestCheckpoint();
    return int64FromBigInt(checkpoint);
  }

  @override
  Stream<SyncStatusUpdate> get statusUpdates => _status.stream;

  /// Asks the worker to start syncing, completing once it has acknowledged
  /// that request.
  Future<void> startSynchronization() async {
    await _channel.startSynchronization(
      database.database.openFactory.path,
      connector,
      ResolvedSyncOptions(options),
      database.schema,
      subscriptions,
      options.httpClient != null,
    );
  }

  @override
  Future<void> streamingSync() async {
    await startSynchronization();
    // The worker keeps syncing until we abort or lose the connection to it.
    await Future.any([_aborted.future, _channel.closed]);
  }

  @override
  void updateSubscriptions(List<SubscribedStream> streams) {
    subscriptions = streams;
    _channel.updateSubscriptions(streams);
  }
}
