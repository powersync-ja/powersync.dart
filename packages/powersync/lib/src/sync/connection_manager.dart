import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:powersync/src/abort_controller.dart';
import 'package:powersync/src/database/active_instances.dart';
import 'package:powersync/src/sync/options.dart';
import 'package:powersync/src/sync/stream.dart';
import 'package:powersync/src/sync/sync_status.dart';

import '../database/powersync_database.dart';
import '../devtools/devtools.dart' as devtools;
import 'checkpoint_request.dart';
import 'instruction.dart';
import 'status_update.dart';
import 'internal_connector.dart';
import 'stream_utils.dart';
import 'streaming_sync.dart';

/// A (stream name, JSON parameters) pair that uniquely identifies a stream
/// instantiation to subscribe to.
typedef _RawStreamKey = (String, String);

@internal
final class ConnectionManager {
  final PowerSyncDatabase db;
  final ActiveDatabaseGroup _activeGroup;

  ResolvedSyncOptions _currentOptions = ResolvedSyncOptions.resolve(null);

  /// All streams (with parameters) for which a subscription has been requested
  /// explicitly.
  final Map<_RawStreamKey, _ActiveSubscription> _locallyActiveSubscriptions =
      {};

  final StreamController<SyncStatus> _statusController =
      StreamController.broadcast();

  /// Fires when an entry is added or removed from [_locallyActiveSubscriptions]
  /// while we're connected.
  StreamController<void>? _subscriptionsChanged;

  SyncStatus _currentStatus = const SyncStatus.uninitialized();

  SyncStatus get currentStatus => _currentStatus;
  Stream<SyncStatus> get statusStream => _statusController.stream;

  /// The abort controller for the current sync iteration.
  ///
  /// null when disconnected, present when connecting or connected.
  ///
  /// The controller must only be accessed from within a critical section of the
  /// sync mutex.
  (AbortController, StreamingSync)? _abortActiveSync;

  InternalConnector? _lastConnector;
  ResolvedSyncOptions? _lastOptions;

  ConnectionManager(this.db) : _activeGroup = db.group;

  void checkNotConnected() {
    if (_abortActiveSync != null) {
      throw StateError('Cannot update schema while connected');
    }
  }

  void checkConnectedWithRequestsMode() {
    final client = _abortActiveSync?.$2;
    if (client == null) {
      throw disconnected;
    }

    if (_currentOptions.checkpointMode is! RequestsCheckpointMode) {
      throw disabled;
    }
  }

  Future<void> _abortCurrentSync() async {
    if (_abortActiveSync case (final disconnector, _)?) {
      /// Checking `disconnecter.aborted` prevents race conditions
      /// where multiple calls to `disconnect` can attempt to abort
      /// the controller more than once before it has finished aborting.
      if (disconnector.aborted == false) {
        await disconnector.abort();
        _abortActiveSync = null;
      } else {
        /// Wait for the abort to complete. Continue updating the sync status after completed
        await disconnector.onCompletion;
      }
    }
  }

  Future<void> disconnect() async {
    // Also wrap this in the sync mutex to ensure there's no race between us
    // connecting and disconnecting.
    await _activeGroup.syncConnectMutex.lock(() async {
      await _abortCurrentSync();
      _subscriptionsChanged?.close();
      _subscriptionsChanged = null;

      await resolveOfflineSyncStatus();
    });
  }

  Future<void> firstStatusMatching(
    bool Function(SyncStatus) predicate, {
    Future<void>? abort,
  }) {
    return statusStream.waitForFirstMatching(
      predicate: predicate,
      debugName: 'firstStatusMatching',
      abort: abort,
      current: currentStatus,
    );
  }

  List<SubscribedStream> get _subscribedStreams => [
    for (final active in _locallyActiveSubscriptions.values)
      (name: active.name, parameters: active.encodedParameters),
  ];

  Future<void> connect({
    required InternalConnector connector,
    required ResolvedSyncOptions options,
  }) async {
    _lastConnector = connector;
    _lastOptions = options;

    var thisConnectAborter = AbortController();
    final zone = Zone.current;

    late void Function() retryHandler;

    Future<void> connectWithSyncLock() async {
      assert(!thisConnectAborter.aborted);

      // This needs to be a single-subscription controller to ensure we won't
      // miss any events between the current snapshot and when the
      // implementation actually starts listening. That also means that we'll
      // need a new controller per internal connect attempt.
      final subscriptionsChanged = _subscriptionsChanged = StreamController();

      _currentOptions = options;
      // Run follow-up async tasks in the parent zone, a new one is introduced
      // while we hold the lock (and async tasks won't hold the sync lock).
      final client = await zone.run(() {
        // ignore: invalid_use_of_protected_member
        return db.openSyncClient(
          connector: connector,
          options: options,
          initiallyActiveStreams: _subscribedStreams,
        );
      });
      _abortActiveSync = (thisConnectAborter, client);
      zone.run(() {
        _startSyncClient(
          client,
          thisConnectAborter,
          subscriptionsChanged.stream.map((_) => _subscribedStreams),
        );
      });

      thisConnectAborter.onCompletion.whenComplete(retryHandler);
    }

    // If the sync encounters a failure without being aborted, retry
    retryHandler = Zone.current.bindCallback(() async {
      if (!thisConnectAborter.aborted) {
        // Client stopped unexpectedly, wait a bit before retrying.
        final delay = Completer<void>();
        final timer = Timer(options.retryDelay, delay.complete);
        await Future.any([delay.future, thisConnectAborter.onAbort]);
        timer.cancel();
      }

      _activeGroup.syncConnectMutex.lock(() async {
        _subscriptionsChanged?.close();
        _subscriptionsChanged = null;

        // Is this still supposed to be active? (abort is only called within
        // mutex)
        if (!thisConnectAborter.aborted) {
          // We only change _abortActiveSync after disconnecting, which resets
          // the abort controller.
          assert(identical(_abortActiveSync?.$1, thisConnectAborter));

          // We need a new abort controller for this attempt
          thisConnectAborter = AbortController();

          db.logger.warning('Sync client failed, retrying...');
          await connectWithSyncLock();
        }
      });
    });

    await _activeGroup.syncConnectMutex.lock(() async {
      // Disconnect a previous sync client, if one is active.
      await _abortCurrentSync();
      assert(_abortActiveSync == null);

      await connectWithSyncLock();
    });
  }

  /// Starts a sync client returned by [PowerSyncDatabase.openSyncClient] and
  /// keeps it running until [abort] is aborted or the client stops on its own.
  ///
  /// In both cases, [abort] is completed after the client has been shut down.
  void _startSyncClient(
    StreamingSync client,
    AbortController abort,
    Stream<List<SubscribedStream>> activeStreams,
  ) {
    final statusSubscription = client.statusUpdates.listen((update) {
      manuallyChangeSyncStatus(update.applyTo(currentStatus));
    });
    final streamsSubscription = activeStreams.listen(
      client.updateSubscriptions,
    );

    if (devtools.enable) {
      if (devtools.ExposedPowerSyncDatabase.byDatabase[db]
          case final exposed?) {
        client.diagnostics.listen(exposed.diagnostics.add);
      }
    }

    final stopped = client.streamingSync().then<void>(
      (_) {},
      onError: (Object e, StackTrace s) {
        if (!abort.aborted) {
          db.logger.warning('Sync client stopped with an error', e, s);
        }
      },
    );

    Future.any([abort.onAbort, stopped]).whenComplete(() async {
      await streamsSubscription.cancel();
      try {
        await client.abort();
      } catch (e, s) {
        db.logger.warning('Could not abort sync client', e, s);
      } finally {
        await statusSubscription.cancel();
        abort.completeAbort();
      }
    });
  }

  Future<void> reconnect() async {
    final connector = _lastConnector;
    final options = _lastOptions;
    if (connector != null && options != null) {
      await connect(connector: connector, options: options);
    }
  }

  void manuallyChangeSyncStatus(SyncStatus status) {
    if (status != currentStatus) {
      _currentStatus = status;
      _statusController.add(_currentStatus);
    }
  }

  _SyncStreamSubscriptionHandle _referenceStreamSubscription(
    String stream,
    Map<String, Object?>? parameters,
  ) {
    final key = (stream, json.encode(parameters));
    _ActiveSubscription active;

    if (_locallyActiveSubscriptions[key] case final current?) {
      active = current;
    } else {
      active = _ActiveSubscription(
        this,
        name: stream,
        parameters: parameters,
        encodedParameters: key.$2,
      );
      _locallyActiveSubscriptions[key] = active;
      _subscriptionsChanged?.add(null);
    }

    return _SyncStreamSubscriptionHandle(active);
  }

  void _clearSubscription(_ActiveSubscription subscription) {
    assert(subscription.refcount == 0);
    _locallyActiveSubscriptions.remove((
      subscription.name,
      subscription.encodedParameters,
    ));
    _subscriptionsChanged?.add(null);
  }

  Future<void> _subscriptionsCommand(Object? command) async {
    await db.writeTransaction((tx) {
      return tx.execute('SELECT powersync_control(?, ?)', [
        'subscriptions',
        json.encode(command),
      ]);
    });
    _subscriptionsChanged?.add(null);
  }

  Future<void> subscribe({
    required String stream,
    required Map<String, Object?>? parameters,
    Duration? ttl,
    StreamPriority? priority,
  }) async {
    await _subscriptionsCommand({
      'subscribe': {
        'stream': {'name': stream, 'params': parameters},
        'ttl': ttl?.inSeconds,
        'priority': priority,
      },
    });

    await _activeGroup.syncConnectMutex.lock(() async {
      if (_abortActiveSync == null) {
        // Since we're not connected, update the offline sync status to reflect
        // the new subscription.
        // With a connection, the sync client would include it in its state.
        await resolveOfflineSyncStatus();
      }
    });
  }

  Future<void> unsubscribeAll({
    required String stream,
    required Object? parameters,
  }) async {
    await _subscriptionsCommand({
      'unsubscribe': {'name': stream, 'params': parameters},
    });
  }

  Future<void> resolveOfflineSyncStatus() async {
    final row = await db.database.get(
      'SELECT powersync_offline_sync_status() AS r;',
    );

    final status = CoreSyncStatus.fromJson(
      json.decode(row['r'] as String) as Map<String, Object?>,
    );

    manuallyChangeSyncStatus(
      SyncStatusUpdate(core: status).applyTo(SyncStatus.uninitialized()),
    );
  }

  SyncStream syncStream(String name, Map<String, Object?>? parameters) {
    return _SyncStreamImplementation(this, name, parameters);
  }

  Future<CheckpointRequest> requestCheckpoint() async {
    // Only hold the lock to read the active client. Awaiting the request while
    // holding it would block disconnect() until the service responds.
    final client = await _activeGroup.syncConnectMutex.lock(() async {
      checkConnectedWithRequestsMode();
      return _abortActiveSync!.$2;
    });

    final checkpoint = await client.requestCheckpoint();
    return CheckpointRequestImpl(checkpoint, this);
  }

  void close() {
    _statusController.close();
  }
}

final class _SyncStreamImplementation implements SyncStream {
  @override
  final String name;

  @override
  final Map<String, Object?>? parameters;

  final ConnectionManager _connections;

  _SyncStreamImplementation(this._connections, this.name, this.parameters);

  @override
  Future<SyncStreamSubscription> subscribe({
    Duration? ttl,
    StreamPriority? priority,
  }) async {
    await _connections.subscribe(
      stream: name,
      parameters: parameters,
      ttl: ttl,
      priority: priority,
    );

    return _connections._referenceStreamSubscription(name, parameters);
  }

  @override
  Future<void> unsubscribeAll() async {
    await _connections.unsubscribeAll(stream: name, parameters: parameters);
  }
}

final class _ActiveSubscription {
  final ConnectionManager connections;
  var refcount = 0;

  final String name;
  final String encodedParameters;
  final Map<String, Object?>? parameters;

  _ActiveSubscription(
    this.connections, {
    required this.name,
    required this.encodedParameters,
    required this.parameters,
  });

  void decrementRefCount() {
    refcount--;
    if (refcount == 0) {
      connections._clearSubscription(this);
    }
  }
}

final class _SyncStreamSubscriptionHandle implements SyncStreamSubscription {
  final _ActiveSubscription _source;
  var _active = true;

  _SyncStreamSubscriptionHandle(this._source) {
    _source.refcount++;
    _finalizer.attach(this, _source, detach: this);
  }

  @override
  String get name => _source.name;

  @override
  Map<String, Object?>? get parameters => _source.parameters;

  @override
  void unsubscribe() {
    if (_active) {
      _active = false;
      _finalizer.detach(this);
      _source.decrementRefCount();
    }
  }

  @override
  Future<void> waitForFirstSync() async {
    return _source.connections.firstStatusMatching((status) {
      final currentProgress = status.forStream(this);
      return currentProgress?.subscription.hasSynced ?? false;
    });
  }

  static final Finalizer<_ActiveSubscription> _finalizer = Finalizer((sub) {
    sub.connections.db.logger.warning(
      'A subscription to ${sub.name} (with parameters ${sub.parameters}) '
      'leaked! Please ensure calling SyncStreamSubscription.unsubscribe() '
      "when you don't need a subscription anymore. For global "
      'subscriptions, consider storing them in global fields to avoid this '
      'warning.',
    );
  });
}
