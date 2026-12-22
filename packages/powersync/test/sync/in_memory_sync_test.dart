import 'dart:async';
import 'dart:convert';

import 'package:async/async.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:powersync/powersync.dart';
import 'package:powersync/src/sync/checkpoint_request.dart';
import 'package:powersync/src/sync/options.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:sqlite_async/sqlite_async.dart';
import 'package:test/test.dart';

import '../server/sync_server/in_memory_sync_server.dart';
import '../utils/abstract_test_utils.dart';
import '../utils/in_memory_http.dart';
import '../utils/test_utils_impl.dart';
import 'protocol.dart';
import 'utils.dart';

void main() {
  group('sync client', () {
    _declareTests('json', false);

    _declareTests('bson', true);
  });
}

void _declareTests(String name, bool bson) {
  final ignoredLogger = Logger.detached('powersync.test')..level = Level.OFF;
  const retryDelay = Duration(milliseconds: 200);
  const defaultOptions = SyncOptions(retryDelay: retryDelay);

  group(name, () {
    late final testUtils = TestUtils();

    late TestDatabase database;
    late MockSyncService syncService;
    late Logger logger;
    late MockServer mockServer;

    var credentialsCallbackCount = 0;
    Future<void> Function(PowerSyncDatabase) uploadData = (db) async {};

    Future<PowerSyncCredentials> credentialsCallback() async {
      credentialsCallbackCount++;
      return PowerSyncCredentials(
        endpoint: mockServer.url.toString(),
        token: 'token$credentialsCallbackCount',
        expiresAt: DateTime.now(),
      );
    }

    void configureServer() {
      final (client, server) = inMemoryServer();
      server.mount((req) => syncService.router(req));
      mockServer = server;

      database.httpClient = client;
    }

    Future<void> connect({
      ConnectRequest? connector,
      SyncOptions? options,
    }) async {
      configureServer();
      await database.connect(
        connector:
            connector ??
            TestConnector(
              credentialsCallback,
              uploadData: (db) => uploadData(db),
            ),
        options: options ?? defaultOptions,
      );
    }

    setUp(() async {
      logger = Logger.detached('powersync.active')..level = Level.ALL;
      credentialsCallbackCount = 0;
      syncService = MockSyncService(useBson: bson);

      (_, database) = await testUtils.openInMemoryDatabase(logger: logger);
      await database.initialize();
    });

    tearDown(() async {
      await database.close();
      await syncService.stop();
    });

    Future<StreamQueue<SyncStatus>> waitForConnection({
      ConnectRequest? connector,
      SyncOptions? options,
      bool connectHere = true,
      bool expectNoWarnings = true,
      bool addKeepLive = true,
    }) async {
      if (expectNoWarnings) {
        logger.onRecord.listen((e) {
          if (e.level >= Level.WARNING) {
            fail('Unexpected log: $e, ${e.stackTrace}');
          }
        });
      }

      if (connectHere) {
        await connect(connector: connector, options: options);
      }
      await syncService.waitForListener;

      expect(database.currentStatus.lastSyncedAt, isNull);
      expect(database.currentStatus.downloading, isFalse);
      final status = StreamQueue(database.statusStream);
      addTearDown(status.cancel);

      if (addKeepLive) {
        syncService.addKeepAlive();
      }

      await expectLater(
        status,
        emitsThrough(isSyncStatus(connected: true, hasSynced: false)),
      );
      return status;
    }

    test('persists completed sync information', () async {
      final status = await waitForConnection();

      syncService.addLine({
        'checkpoint': {
          'last_op_id': '0',
          'buckets': [
            {'bucket': 'bkt', 'checksum': 0},
          ],
        },
      });
      await expectLater(status, emits(isSyncStatus(downloading: true)));

      syncService.addLine({
        'checkpoint_complete': {'last_op_id': '0'},
      });
      await expectLater(
        status,
        emits(isSyncStatus(downloading: false, hasSynced: true)),
      );
      await database.disconnect();

      final independentDb = TestDatabase(
        database: database.database,
        logger: ignoredLogger,
        schema: schema,
      );
      addTearDown(independentDb.close);
      // Even though this database doesn't have a sync client attached to it,
      // is should reconstruct hasSynced from the database.
      await independentDb.initialize();
      expect(independentDb.currentStatus.hasSynced, isTrue);
      // A complete sync also means that all partial syncs have completed
      expect(
        independentDb.currentStatus
            .statusForPriority(StreamPriority(3))
            .hasSynced,
        isTrue,
      );
    });

    // raw tables are only supported by the rust sync client
    test('raw tables with implicit statements', () async {
      final schema = const Schema(
        [],
        rawTables: [
          RawTable.inferred(
            name: 'lists',
            schema: RawTableSchema(tableName: 'lists'),
          ),
        ],
      );

      await database.execute(
        'CREATE TABLE lists (id TEXT NOT NULL PRIMARY KEY, name TEXT);',
      );
      final query = StreamQueue(
        database.watch('SELECT * FROM lists', throttle: Duration.zero),
      );
      await expectLater(query, emits(isEmpty));

      await database.updateSchema(schema);
      await waitForConnection();

      syncService
        ..addLine({
          'checkpoint': Checkpoint(
            lastOpId: '1',
            writeCheckpoint: null,
            checksums: [BucketChecksum(bucket: 'a', priority: 3, checksum: 0)],
          ),
        })
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': [
              {
                'checksum': 0,
                'data': json.encode({'name': 'custom list'}),
                'op': 'PUT',
                'op_id': '1',
                'object_id': 'my_list',
                'object_type': 'lists',
              },
            ],
          },
        })
        ..addLine({
          'checkpoint_complete': {'last_op_id': '1'},
        });

      await expectLater(
        query,
        emits([
          {'id': 'my_list', 'name': 'custom list'},
        ]),
      );

      syncService
        ..addLine({
          'checkpoint': Checkpoint(
            lastOpId: '2',
            writeCheckpoint: null,
            checksums: [BucketChecksum(bucket: 'a', priority: 3, checksum: 0)],
          ),
        })
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': [
              {
                'checksum': 0,
                'op': 'REMOVE',
                'op_id': '2',
                'object_id': 'my_list',
                'object_type': 'lists',
              },
            ],
          },
        })
        ..addLine({
          'checkpoint_complete': {'last_op_id': '2'},
        });

      await expectLater(query, emits(isEmpty));
    });

    test('raw tables with explicit statements', () async {
      final schema = Schema(
        const [],
        rawTables: [
          RawTable(
            name: 'lists',
            put: PendingStatement(
              sql:
                  'INSERT OR REPLACE INTO lists (id, name, _rest) VALUES (?, ?, ?)',
              params: [
                PendingStatementValue.id(),
                PendingStatementValue.column('name'),
                PendingStatementValue.rest(),
              ],
            ),
            delete: PendingStatement(
              sql: 'DELETE FROM lists WHERE id = ?',
              params: [PendingStatementValue.id()],
            ),
          ),
        ],
      );

      await database.execute(
        'CREATE TABLE lists (id TEXT NOT NULL PRIMARY KEY, name TEXT, _rest TEXT);',
      );
      final query = StreamQueue(
        database.watch('SELECT * FROM lists', throttle: Duration.zero),
      );
      await expectLater(query, emits(isEmpty));

      await database.updateSchema(schema);
      await waitForConnection();

      syncService
        ..addLine({
          'checkpoint': Checkpoint(
            lastOpId: '1',
            writeCheckpoint: null,
            checksums: [BucketChecksum(bucket: 'a', priority: 3, checksum: 0)],
          ),
        })
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': [
              {
                'checksum': 0,
                'data': json.encode({
                  'name': 'custom list',
                  'additional_column': 'foo',
                }),
                'op': 'PUT',
                'op_id': '1',
                'object_id': 'my_list',
                'object_type': 'lists',
              },
            ],
          },
        })
        ..addLine({
          'checkpoint_complete': {'last_op_id': '1'},
        });

      await expectLater(
        query,
        emits([
          {
            'id': 'my_list',
            'name': 'custom list',
            '_rest': json.encode({'additional_column': 'foo'}),
          },
        ]),
      );

      syncService
        ..addLine({
          'checkpoint': Checkpoint(
            lastOpId: '2',
            writeCheckpoint: null,
            checksums: [BucketChecksum(bucket: 'a', priority: 3, checksum: 0)],
          ),
        })
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': [
              {
                'checksum': 0,
                'op': 'REMOVE',
                'op_id': '2',
                'object_id': 'my_list',
                'object_type': 'lists',
              },
            ],
          },
        })
        ..addLine({
          'checkpoint_complete': {'last_op_id': '2'},
        });

      await expectLater(query, emits(isEmpty));
    });

    test('direct tables', () async {
      await database.close();
      (_, database) = await testUtils.openInMemoryDatabase(
        schema: Schema([
          .direct('users', [.text('name')]),
        ]),
      );

      await database.initialize();
      expect(
        await database.get('pragma table_list(users)'),
        containsPair('type', 'table'),
      );

      await waitForConnection();
      syncService
        ..addLine(
          checkpoint(lastOpId: 1, buckets: [bucketDescription('bucket')]),
        )
        ..addLine({
          'data': {
            'bucket': 'bucket',
            'data': [
              {
                'checksum': 0,
                'data': json.encode({'name': 'synced user'}),
                'op': 'PUT',
                'op_id': '1',
                'object_id': 'user_id',
                'object_type': 'users',
              },
            ],
          },
        })
        ..addLine(checkpointComplete());
      await database.waitForFirstSync();

      expect(await database.get('SELECT * FROM users'), {
        'id': 'user_id',
        'name': 'synced user',
      });
      await database.disconnect();

      await database.execute('UPDATE users SET name = ?', ['local user']);
      expect(await database.get('SELECT * FROM users'), {
        'id': 'user_id',
        'name': 'local user',
      });
      final CrudTransaction(crud: [entry]) = (await database
          .getNextCrudTransaction())!;
      expect(entry.table, 'users');
      expect(entry.opData, {'name': 'local user'});
    });

    test('marks as connected even without sync line', () async {
      await waitForConnection(addKeepLive: false);
      expect(database.currentStatus.connected, isTrue);
    });

    group('partial sync', () {
      test('updates sync state incrementally', () async {
        final status = await waitForConnection();

        final checksums = [
          for (var prio = 0; prio <= 3; prio++)
            BucketChecksum(
              bucket: 'prio$prio',
              priority: prio,
              checksum: 10 + prio,
            ),
        ];
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '4',
            writeCheckpoint: null,
            checksums: checksums,
          ),
        });
        var operationId = 1;

        void addRow(int priority) {
          syncService.addLine({
            'data': {
              'bucket': 'prio$priority',
              'data': [
                {
                  'checksum': priority + 10,
                  'data': json.encode({'name': 'test', 'email': 'email'}),
                  'op': 'PUT',
                  'op_id': '${operationId++}',
                  'object_id': 'prio$priority',
                  'object_type': 'customers',
                },
              ],
            },
          });
        }

        // Receiving the checkpoint sets the state to downloading
        await expectLater(
          status,
          emits(isSyncStatus(downloading: true, hasSynced: false)),
        );

        // Emit partial sync complete for each priority but the last.
        for (var prio = 0; prio < 3; prio++) {
          addRow(prio);
          syncService.addLine({
            'partial_checkpoint_complete': {
              'last_op_id': operationId.toString(),
              'priority': prio,
            },
          });

          await expectLater(
            status,
            emitsThrough(
              isSyncStatus(downloading: true, hasSynced: false).having(
                (e) => e.statusForPriority(StreamPriority(0)).hasSynced,
                'status for $prio',
                isTrue,
              ),
            ),
          );

          await database.waitForFirstSync(priority: StreamPriority(prio));
          expect(
            await database.getAll('SELECT * FROM customers'),
            hasLength(prio + 1),
          );
        }

        // Complete the sync
        addRow(3);
        syncService.addLine({
          'checkpoint_complete': {'last_op_id': operationId.toString()},
        });

        await expectLater(
          status,
          emitsThrough(isSyncStatus(downloading: false, hasSynced: true)),
        );
        await database.waitForFirstSync();
        expect(await database.getAll('SELECT * FROM customers'), hasLength(4));
      });

      test('remembers last partial sync state', () async {
        final status = await waitForConnection();

        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '0',
            writeCheckpoint: null,
            checksums: [
              BucketChecksum(bucket: 'bkt', priority: 1, checksum: 0),
            ],
          ),
        });
        await expectLater(status, emits(isSyncStatus(downloading: true)));

        syncService.addLine({
          'partial_checkpoint_complete': {'last_op_id': '0', 'priority': 1},
        });
        await database.waitForFirstSync(priority: StreamPriority(1));
        expect(database.currentStatus.hasSynced, isFalse);
        await database.disconnect();
        expect(database.currentStatus.connected, isFalse);

        final independentDb = TestDatabase(
          database: database.database,
          logger: Logger.detached('PowerSync.test'),
          schema: schema,
        );
        addTearDown(independentDb.close);
        await independentDb.initialize();
        expect(independentDb.currentStatus.hasSynced, isFalse);
        // Completing a sync for prio 1 implies a completed sync for prio 0
        expect(
          independentDb.currentStatus
              .statusForPriority(StreamPriority(0))
              .hasSynced,
          isTrue,
        );
        expect(
          independentDb.currentStatus
              .statusForPriority(StreamPriority(3))
              .hasSynced,
          isFalse,
        );
      });

      test(
        "multiple completed syncs don't create multiple sync state entries",
        () async {
          final status = await waitForConnection();

          for (var i = 0; i < 5; i++) {
            syncService.addLine({
              'checkpoint': Checkpoint(
                lastOpId: '0',
                writeCheckpoint: null,
                checksums: [
                  BucketChecksum(bucket: 'bkt', priority: 1, checksum: 0),
                ],
              ),
            });
            await expectLater(status, emits(isSyncStatus(downloading: true)));

            syncService.addLine({
              'checkpoint_complete': {'last_op_id': '0'},
            });

            await expectLater(status, emits(isSyncStatus(downloading: false)));
          }

          final rows = await database.getAll('SELECT * FROM ps_sync_state;');
          expect(rows, hasLength(1));
        },
      );

      test("can read entries when multiple priorities are active", () async {
        // Regression test for https://github.com/powersync-ja/powersync.dart/issues/499
        final status = await waitForConnection();
        final checkpoint = {
          'checkpoint': Checkpoint(
            lastOpId: '0',
            writeCheckpoint: null,
            checksums: [
              BucketChecksum(bucket: 'partial', priority: 1, checksum: 0),
              BucketChecksum(bucket: 'full', priority: 3, checksum: 0),
            ],
          ),
        };

        syncService.addLine(checkpoint);
        syncService.addLine(checkpointComplete());
        await database.waitForFirstSync();

        syncService.addLine(checkpoint);
        await Future<void>.delayed(const Duration(milliseconds: 1));
        syncService.addLine(checkpointComplete(priority: 1));

        await expectLater(
          status,
          emitsThrough(
            isSyncStatus(downloading: true).having(
              (e) => e.priorityStatusEntries,
              'priorityStatusEntries',
              hasLength(2),
            ),
          ),
        );

        final full = database.currentStatus.statusForPriority(
          StreamPriority.fullSyncPriority,
        );
        final partial = database.currentStatus.statusForPriority(
          StreamPriority(1),
        );
        expect(partial.lastSyncedAt!.isAfter(full.lastSyncedAt!), isTrue);
      });
    });

    test('reconnects when token expires', () async {
      await waitForConnection();
      expect(credentialsCallbackCount, 1);
      // When the sync service says the token has expired
      syncService
        ..addLine({'token_expires_in': 0})
        ..endCurrentListener();

      final nextRequest = await syncService.waitForListener;
      expect(nextRequest.headers['Authorization'], 'Token token2');
      expect(credentialsCallbackCount, 2);
    });

    test('reconnects when the sync stream stops sending data', () async {
      database.syncStreamIdleTimeout = const Duration(milliseconds: 500);
      final status = await waitForConnection(expectNoWarnings: false);

      // The connection stays open, but no more lines arrive on it.
      final reconnect = syncService.waitForReconnect();

      await expectLater(
        status,
        emitsThrough(isSyncStatus(downloadError: isA<TimeoutException>())),
      );
      await reconnect;
      // The request for the first stream was aborted.
      expect(mockServer.activeRequests, 1);
    });

    test('keeps a quiet sync stream open while keepalives arrive', () async {
      database.syncStreamIdleTimeout = const Duration(milliseconds: 500);
      await waitForConnection();

      // More than twice the timeout without sync data, but with a keepalive
      // every 200ms. A timeout would log a warning and fail the test.
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        syncService.addKeepAlive();
      }

      expect(database.currentStatus.connected, isTrue);
      expect(database.currentStatus.downloadError, isNull);
    });

    test('reconnects when the sync service never responds', () async {
      database.syncStreamIdleTimeout = const Duration(milliseconds: 500);
      // The first request gets no response at all, not even headers.
      syncService.beforeStreamResponse = () {
        syncService.beforeStreamResponse = null;
        return Completer<void>().future;
      };

      final status = StreamQueue(database.statusStream);
      addTearDown(status.cancel);
      await connect();

      await expectLater(
        status,
        emitsThrough(isSyncStatus(downloadError: isA<TimeoutException>())),
      );
      await syncService.waitForListener;
      // The request that never got a response was aborted.
      expect(mockServer.activeRequests, 1);
    });

    group('pre-expiry token refresh', () {
      // A retry delay far exceeding the reconnect timeout, so that the tests
      // fail if the client only reconnects after treating the refresh as an
      // error.
      const slowRetries = SyncOptions(retryDelay: Duration(minutes: 1));
      const reconnectTimeout = Duration(seconds: 5);

      test('invalidates cached credentials of authenticator', () async {
        configureServer();
        final authenticator = _CachingAuthenticator();
        await database.connect(
          connector: ConnectRequest.downloadOnly(
            endpoint: mockServer.url.toString(),
            authenticator: authenticator,
          ),
          options: slowRetries,
        );
        await waitForConnection(connectHere: false);
        expect(authenticator.events, ['resolve:token1']);

        // When the sync service says the token is about to expire
        syncService.addLine({'token_expires_in': 10});
        final reconnect = syncService.waitForReconnect();

        // The client should reconnect immediately after refreshing the token.
        // The SDK should have evicted the cache before resolving again, so
        // that the next connection uses a fresh token.
        final nextRequest = await reconnect.timeout(reconnectTimeout);
        expect(nextRequest.headers['Authorization'], 'Token token2');
        expect(authenticator.events.take(3), [
          'resolve:token1',
          'invalidate',
          'resolve:token2',
        ]);
      });

      test('fetches new credentials on backend connector', () async {
        final connector = _RecordingInvalidateConnector(credentialsCallback);
        await waitForConnection(connector: connector, options: slowRetries);
        expect(credentialsCallbackCount, 1);

        // When the sync service says the token is about to expire
        syncService.addLine({'token_expires_in': 10});
        final reconnect = syncService.waitForReconnect();

        // The client should reconnect immediately after refreshing the token.
        // The legacy connector fetches new credentials without invalidating
        // the current ones first.
        final nextRequest = await reconnect.timeout(reconnectTimeout);
        expect(nextRequest.headers['Authorization'], 'Token token2');
        expect(credentialsCallbackCount, 2);
        expect(connector.invalidateCount, 0);
      });
    });

    test('handles checkpoints during the upload process', () async {
      final status = await waitForConnection();

      Future<void> expectCustomerRows(dynamic matcher) async {
        final rows = await database.getAll('SELECT * FROM customers');
        expect(rows, matcher);
      }

      final uploadStarted = Completer<void>();
      final uploadFinished = Completer<void>();

      uploadData = (db) async {
        if (await db.getCrudBatch() case final batch?) {
          uploadStarted.complete();
          await uploadFinished.future;
          batch.complete();
        }
      };

      // Trigger an upload
      await database.execute(
        'INSERT INTO customers (id, name, email) VALUES (uuid(), ?, ?)',
        ['local', 'local@example.org'],
      );
      await expectCustomerRows(hasLength(1));
      await uploadStarted.future;

      // Pretend that the connector takes forever in uploadData, but the data
      // gets uploaded before the method returns.
      syncService.addLine({
        'checkpoint': Checkpoint(
          writeCheckpoint: '1',
          lastOpId: '2',
          checksums: [BucketChecksum(bucket: 'a', priority: 3, checksum: 0)],
        ),
      });
      await expectLater(status, emitsThrough(isSyncStatus(downloading: true)));

      syncService
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': [
              {
                'checksum': 0,
                'data': json.encode({
                  'name': 'from local',
                  'email': 'local@example.org',
                }),
                'op': 'PUT',
                'op_id': '1',
                'object_id': '1',
                'object_type': 'customers',
              },
              {
                'checksum': 0,
                'data': json.encode({'name': 'additional', 'email': ''}),
                'op': 'PUT',
                'op_id': '2',
                'object_id': '2',
                'object_type': 'customers',
              },
            ],
          },
        })
        ..addLine({
          'checkpoint_complete': {'last_op_id': '2'},
        });

      // Despite receiving a valid checkpoint with two rows, it should not be
      // visible because we have local data pending.
      await expectCustomerRows(hasLength(1));

      // Mark the upload as completed, this should trigger a write_checkpoint
      // request.
      final sentCheckpoint = Completer<void>();
      syncService.writeCheckpoint = () {
        sentCheckpoint.complete();
        return {
          'data': {'write_checkpoint': '1'},
        };
      };
      uploadFinished.complete();
      await sentCheckpoint.future;

      // This should apply the checkpoint.
      await expectLater(status, emitsThrough(isSyncStatus(downloading: false)));

      // Meaning that the two rows are now visible.
      await expectCustomerRows(hasLength(2));
    });

    group('reports progress', () {
      var lastOpId = 0;

      setUp(() => lastOpId = 0);

      BucketChecksum bucket(String name, int count, {int priority = 3}) {
        return BucketChecksum(
          bucket: name,
          priority: priority,
          checksum: 0,
          count: count,
        );
      }

      void addDataLine(String bucket, int amount) {
        syncService.addLine({
          'data': {
            'bucket': bucket,
            'data': <Map<String, Object?>>[
              for (var i = 0; i < amount; i++)
                {
                  'op_id': '${++lastOpId}',
                  'op': 'PUT',
                  'object_type': bucket,
                  'object_id': '$lastOpId',
                  'checksum': 0,
                  'data': '{}',
                },
            ],
          },
        });
      }

      void addCheckpointComplete([int? priority]) {
        if (priority case final partial?) {
          syncService.addLine({
            'partial_checkpoint_complete': {
              'last_op_id': '$lastOpId',
              'priority': partial,
            },
          });
        } else {
          syncService.addLine({
            'checkpoint_complete': {'last_op_id': '$lastOpId'},
          });
        }
      }

      Future<void> expectProgress(
        StreamQueue<SyncStatus> status, {
        required Object total,
        Map<StreamPriority, Object> priorities = const {},
      }) async {
        await expectLater(
          status,
          emitsThrough(
            isSyncStatus(
              downloading: true,
              downloadProgress: isSyncDownloadProgress(
                progress: total,
                priorities: priorities,
              ),
            ),
          ),
        );
      }

      test('without priorities', () async {
        final status = await waitForConnection();
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '10',
            checksums: [bucket('a', 10)],
          ),
        });
        await expectProgress(status, total: progress(0, 10));

        addDataLine('a', 10);
        await expectProgress(status, total: progress(10, 10));

        addCheckpointComplete();
        await expectLater(
          status,
          emits(isSyncStatus(downloading: false, downloadProgress: isNull)),
        );

        // Emit new data, progress should be 0/2 instead of 10/12
        syncService.addLine({
          'checkpoint_diff': {
            'last_op_id': '12',
            'updated_buckets': [bucket('a', 12)],
            'removed_buckets': const <Object?>[],
          },
        });
        await expectProgress(status, total: progress(0, 2));
        addDataLine('a', 2);
        await expectProgress(status, total: progress(2, 2));
        addCheckpointComplete();
        await expectLater(
          status,
          emits(isSyncStatus(downloading: false, downloadProgress: isNull)),
        );
      });

      test('interrupted sync', () async {
        var status = await waitForConnection();
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '10',
            checksums: [bucket('a', 10)],
          ),
        });
        await expectProgress(status, total: progress(0, 10));
        addDataLine('a', 5);
        await expectProgress(status, total: progress(5, 10));

        // Emulate the app closing - create a new independent sync client.
        await database.disconnect();
        syncService.endCurrentListener();

        status = await waitForConnection();

        // Send same checkpoint again
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '10',
            checksums: [bucket('a', 10)],
          ),
        });

        // Progress should be restored instead of saying e.g 0/5 now.
        await expectProgress(status, total: progress(5, 10));
        addCheckpointComplete();
        await expectLater(
          status,
          emits(isSyncStatus(downloading: false, downloadProgress: isNull)),
        );
      });

      test('interrupted sync with new checkpoint', () async {
        var status = await waitForConnection();
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '10',
            checksums: [bucket('a', 10)],
          ),
        });
        await expectProgress(status, total: progress(0, 10));
        addDataLine('a', 5);
        await expectProgress(status, total: progress(5, 10));

        // Emulate the app closing - create a new independent sync client.
        await database.disconnect();
        syncService.endCurrentListener();

        status = await waitForConnection();

        // Send checkpoint with additional data
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '12',
            checksums: [bucket('a', 12)],
          ),
        });

        await expectProgress(status, total: progress(5, 12));
        addCheckpointComplete();
        await expectLater(
          status,
          emits(isSyncStatus(downloading: false, downloadProgress: isNull)),
        );
      });

      test('interrupt and defrag', () async {
        var status = await waitForConnection();
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '10',
            checksums: [bucket('a', 10)],
          ),
        });
        await expectProgress(status, total: progress(0, 10));
        addDataLine('a', 5);
        await expectProgress(status, total: progress(5, 10));

        // A sync rule deploy could reset buckets, making the new bucket smaller
        // than the existing one.
        await database.disconnect();
        syncService.endCurrentListener();

        status = await waitForConnection();
        syncService.addLine({
          'checkpoint': Checkpoint(lastOpId: '14', checksums: [bucket('a', 4)]),
        });

        // In this special case, don't report 5/4 as progress
        await expectProgress(status, total: progress(0, 4));
      });

      test('different priorities', () async {
        var status = await waitForConnection();
        Future<void> checkProgress(Object prio0, Object prio2) async {
          await expectProgress(
            status,
            priorities: {StreamPriority(0): prio0, StreamPriority(2): prio2},
            total: prio2,
          );
        }

        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '10',
            checksums: [
              bucket('a', 5, priority: 0),
              bucket('b', 5, priority: 2),
            ],
          ),
        });
        await checkProgress(progress(0, 5), progress(0, 10));

        addDataLine('a', 5);
        await checkProgress(progress(5, 5), progress(5, 10));

        addCheckpointComplete(0);
        await checkProgress(progress(5, 5), progress(5, 10));

        addDataLine('b', 2);
        await checkProgress(progress(5, 5), progress(7, 10));

        // Before syncing b fully, send a new checkpoint
        syncService.addLine({
          'checkpoint': Checkpoint(
            lastOpId: '14',
            checksums: [
              bucket('a', 8, priority: 0),
              bucket('b', 6, priority: 2),
            ],
          ),
        });
        await checkProgress(progress(5, 8), progress(7, 14));

        addDataLine('a', 3);
        await checkProgress(progress(8, 8), progress(10, 14));

        addCheckpointComplete(0);

        addDataLine('b', 4);
        await checkProgress(progress(8, 8), progress(14, 14));

        addCheckpointComplete();
        await expectLater(
          status,
          emits(isSyncStatus(downloading: false, downloadProgress: isNull)),
        );
      });
    });

    test('stopping closes connections', () async {
      final status = await waitForConnection();

      syncService.addLine({
        'checkpoint': Checkpoint(
          lastOpId: '4',
          writeCheckpoint: null,
          checksums: [checksum(bucket: 'a', checksum: 0)],
        ),
      });

      await expectLater(status, emits(isSyncStatus(downloading: true)));
      await database.disconnect();

      expect(syncService.controller.hasListener, isFalse);
    });

    test('closes connection after failed checksum', () async {
      final status = await waitForConnection(expectNoWarnings: false);
      syncService.addLine({
        'checkpoint': Checkpoint(
          lastOpId: '4',
          writeCheckpoint: null,
          checksums: [checksum(bucket: 'a', checksum: 10)],
        ),
      });

      await expectLater(status, emits(isSyncStatus(downloading: true)));
      syncService.addLine({
        'checkpoint_complete': {'last_op_id': '10'},
      });
      syncService.endCurrentListener();

      // Should reconnect after delay.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(syncService.controller.hasListener, isTrue);
    });

    test('closes connection after token expires', () async {
      final status = await waitForConnection(expectNoWarnings: false);
      syncService.addLine({
        'checkpoint': Checkpoint(
          lastOpId: '4',
          writeCheckpoint: null,
          checksums: [checksum(bucket: 'a', checksum: 10)],
        ),
      });

      await expectLater(status, emits(isSyncStatus(downloading: true)));
      syncService.addKeepAlive(0);
      syncService.endCurrentListener();

      // Should reconnect after delay.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(syncService.controller.hasListener, isTrue);
    });

    test('uploads writes made while offline', () async {
      // Local write while not connected
      await database.execute(
        'insert into customers (id, name) values (uuid(), ?)',
        ['local customer'],
      );
      uploadData = (db) async {
        final batch = await db.getNextCrudTransaction();
        if (batch != null) {
          await batch.complete();
        }
      };
      syncService.writeCheckpoint = () => {
        'data': {'write_checkpoint': '1'},
      };

      final query = StreamQueue(
        database
            .watch('SELECT name FROM customers')
            .map((e) => e.single['name']),
      );
      expect(await query.next, 'local customer');

      await waitForConnection();

      syncService
        ..addLine({
          'checkpoint': Checkpoint(
            lastOpId: '1',
            writeCheckpoint: '1',
            checksums: [BucketChecksum(bucket: 'a', priority: 3, checksum: 0)],
          ),
        })
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': <Map<String, Object?>>[
              {
                'op_id': '1',
                'op': 'PUT',
                'object_type': 'customers',
                'object_id': '1',
                'checksum': 0,
                'data': json.encode({'name': 'from server'}),
              },
            ],
          },
        })
        ..addLine({
          'checkpoint_complete': {'last_op_id': '1'},
        });

      expect(await query.next, 'from server');
    });

    group('checkpoint requests', () {
      final options = SyncOptions(
        checkpointMode: CheckpointMode.requests(),
        retryDelay: retryDelay,
      );

      test(
        'warns for custom connectors without requests being enabled',
        () async {
          final records = <LogRecord>[];
          logger.onRecord.listen(records.add);

          await waitForConnection(
            connector: TestCustomCheckpointConnector(
              credentialsCallback,
              postCheckpointRequest: (_, _) async {
                return 'stub';
              },
            ),
            expectNoWarnings: false,
          );

          expect(
            records,
            contains(
              isA<LogRecord>().having(
                (e) => e.message,
                'message',
                contains(
                  'CustomCheckpointRequestConnector was used with legacy checkpoints',
                ),
              ),
            ),
          );
        },
      );

      test('requests checkpoints for updates', () async {
        await waitForConnection(options: options);
        await syncService.waitForCheckpointRequest(
          () => syncService.lastCheckpointRequest == 1,
        );
        await pumpEventQueue();

        uploadData = (db) async {
          if (await db.getCrudBatch() case final batch?) {
            await batch.complete();
          }
        };

        await database.execute(
          'INSERT INTO customers (id, name, email) VALUES (?, uuid(), uuid())',
          ['id'],
        );
        final customers = StreamQueue(
          database.watch('SELECT * FROM customers'),
        );
        await expectLater(customers, emits(hasLength(1)));

        // The local write should eventually be uploaded.
        await syncService.waitForCheckpointRequest(
          () => syncService.lastCheckpointRequest == 2,
        );

        syncService
          ..addLine(
            checkpoint(
              lastOpId: 1,
              writeCheckpoint: '2',
              buckets: [bucketDescription('a')],
            ),
          )
          ..addLine({
            'data': {
              'bucket': 'a',
              'data': [
                {
                  'checksum': 0,
                  'op': 'REMOVE',
                  'op_id': '1',
                  'object_id': 'id',
                  'object_type': 'customers',
                },
              ],
            },
          })
          ..addLine(checkpointComplete(lastOpId: '1'));
        await expectLater(customers, emits(isEmpty));
      });

      test(
        'reports download error when requesting checkpoints fails',
        () async {
          syncService.checkpointRequestsSupported = false;
          final status = StreamQueue(database.statusStream);
          addTearDown(status.cancel);

          await connect(options: options);
          await expectLater(
            database.statusStream,
            emitsThrough(isSyncStatus(downloadError: isNotNull)),
          );
        },
      );

      test('reposts current checkpoint until applied', () async {
        await waitForConnection(
          options: SyncOptions(
            retryDelay: retryDelay,
            checkpointMode: RequestsCheckpointMode.unverifiedDuration(
              Duration(milliseconds: 50),
            ),
          ),
        );

        // Because we didn't include the checkpoint in a sync response, it
        // should keep getting requested.
        await syncService.waitForCheckpointRequest(
          () => syncService.amountOfCheckpointRequests == 10,
        );

        // Finally, include the checkpoint.
        syncService.addLine(checkpoint(lastOpId: 0, writeCheckpoint: '1'));
        syncService.addLine(checkpointComplete(lastOpId: '0'));
        await database.waitForFirstSync();

        final requestsBefore = syncService.amountOfCheckpointRequests;
        await Future<void>.delayed(Duration(seconds: 1));
        expect(
          syncService.amountOfCheckpointRequests,
          requestsBefore,
          reason: 'Should not keep posting checkpoint requests',
        );
      });

      test('download is retried on checkpoint request', () async {
        final status = await waitForConnection(
          options: SyncOptions(
            retryDelay: Duration(seconds: 10),
            checkpointMode: CheckpointMode.requests(),
          ),
          expectNoWarnings: false,
        );
        uploadData = (db) async {
          if (await db.getCrudBatch() case final batch?) {
            await batch.complete();
          }
        };

        // Destroy the initial connection by sending a bogus line.
        final sw = Stopwatch()..start();
        syncService.addLine(
          checkpoint(lastOpId: 1, writeCheckpoint: 'invalid line'),
        );
        await expectLater(
          status,
          emitsThrough(isSyncStatus(downloadError: isNotNull)),
        );
        syncService.endCurrentListener();

        // Trigger an upload here. Because the upload needs a seeded sync
        // iteration, we should reconnect immediately instead of after the
        // configured 10s delay.
        await database.execute(
          'INSERT INTO customers (id, email, name) VALUES (uuid(), uuid(), uuid())',
        );
        await expectLater(status, emitsThrough(isSyncStatus(connected: true)));
        final elapsed = sw.elapsed;

        expect(elapsed, lessThan(Duration(seconds: 5)));
      });

      test('can use checkpoint method from connector', () async {
        final didRequestCheckpoint = Completer<void>();
        await waitForConnection(
          connector: TestCustomCheckpointConnector(
            credentialsCallback,
            postCheckpointRequest: (clientId, requestId) async {
              expect(requestId, '1');
              didRequestCheckpoint.complete();
              return requestId;
            },
          ),
          options: options,
        );

        await didRequestCheckpoint.future;
      });

      test('reconciles checkpoint state on token expiry', () async {
        syncService.lastCheckpointRequest = 100;
        await waitForConnection(options: options);
        await syncService.waitForCheckpointRequest(
          () => syncService.amountOfCheckpointRequests == 1,
        );
        await pumpEventQueue();

        // Simulate what would happen if we suddenly switched users after the
        // old token expired. The client expects a checkpoint of 100, for
        // another user the service wouldn't have that counter yet. The client
        // must request a checkpoint with the existing id, allowing the service
        // to recognize that this device + user combo needs higher checkpoint
        // ids.
        syncService.lastCheckpointRequest = 0;
        syncService.addKeepAlive(0);
        syncService.endCurrentListener();

        await syncService.waitForCheckpointRequest(
          () => syncService.amountOfCheckpointRequests == 2,
        );
        expect(syncService.lastCheckpointRequest, 100);
      });

      test('reads sync lines before checkpoint requests are ready', () async {
        final hasInitialRequest = Completer<void>();
        final completeInitialRequest = Completer<void>();
        syncService.beforeCheckpointRequestResponse = () {
          hasInitialRequest.complete();
          return completeInitialRequest.future;
        };

        final status = await waitForConnection(options: options);
        await hasInitialRequest.future;

        syncService.addLine(checkpoint(lastOpId: 0));
        await expectLater(status, emits(isSyncStatus(downloading: true)));

        completeInitialRequest.complete();
      });

      group('requestCheckpoint', () {
        test('fails when disconnected', () async {
          expect(database.requestCheckpoint(), throwsA(disconnected));
        });

        test('fails when connected with legacy mode', () async {
          await waitForConnection();
          expect(database.requestCheckpoint(), throwsA(disabled));
        });

        test('waits until data is applied', () async {
          await waitForConnection(options: options);

          final requested = await database.requestCheckpoint();
          syncService.addLine(checkpoint(lastOpId: 0, writeCheckpoint: '2'));
          expect(requested.hasSynced, false);
          syncService.addLine(checkpointComplete(lastOpId: '0'));

          await requested.waitForSync();
          expect(requested.hasSynced, isTrue);
        });

        test('throws on disconnect but can request again', () async {
          await waitForConnection(options: options);
          final request = await database.requestCheckpoint();

          final failureExpectation = expectLater(
            request.waitForSync(),
            throwsA(disconnected),
          );
          await database.disconnect();
          syncService.endCurrentListener();
          await failureExpectation;

          await waitForConnection(options: options);
          syncService.addLine(checkpoint(lastOpId: 0, writeCheckpoint: '2'));
          syncService.addLine(checkpointComplete(lastOpId: '0'));

          await request.waitForSync();
        });

        test('fails when reconnecting with legacy mode', () async {
          await waitForConnection(options: options);
          final request = await database.requestCheckpoint();

          final failureExpectation = expectLater(
            request.waitForSync(),
            throwsA(disconnected),
          );
          await database.disconnect();
          syncService.endCurrentListener();
          await failureExpectation;

          await waitForConnection();
          await expectLater(request.waitForSync(), throwsA(disabled));
        });

        test('fails on sync errors', () async {
          await waitForConnection(options: options, expectNoWarnings: false);
          final checkpoint = await database.requestCheckpoint();

          final failureExpectation = expectLater(
            checkpoint.waitForSync(),
            throwsA(
              isA<CheckpointRequestException>().having(
                (e) => e.toString(),
                'toString()',
                contains('Sync error while waiting for checkpoint request'),
              ),
            ),
          );
          syncService.addLine({'checkpoint': 'invalid sync line'});
          await failureExpectation;
        });

        test('can abort waiting for requests', () async {
          await waitForConnection(options: options, expectNoWarnings: false);
          final checkpoint = await database.requestCheckpoint();

          final abort = Completer<void>();
          final wasAborted = expectLater(
            checkpoint.waitForSync(abortTrigger: abort.future),
            throwsA(isA<AbortException>()),
          );

          abort.complete();
          await wasAborted;
        });

        test('disconnect aborts pending requests', () async {
          await waitForConnection(options: options);
          await syncService.waitForCheckpointRequest(
            () => syncService.lastCheckpointRequest == 1,
          );

          final requestReceived = Completer<void>();
          final stalledResponse = Completer<void>();
          syncService.beforeCheckpointRequestResponse = () {
            if (!requestReceived.isCompleted) requestReceived.complete();
            // Simulate a service that accepts the request but doesn't respond.
            return stalledResponse.future;
          };

          final failureExpectation = expectLater(
            database.requestCheckpoint(),
            throwsA(disconnected),
          );
          await requestReceived.future;

          try {
            await database.disconnect().timeout(const Duration(seconds: 5));
          } finally {
            stalledResponse.complete();
          }
          await failureExpectation;
        });
      });
    });

    test('checkpoint request can be aborted', () async {
      final requestStarted = Completer<void>();
      syncService.writeCheckpoint = () {
        requestStarted.complete();
        return Completer<Never>().future;
      };

      await waitForConnection();

      // This should eventually request a write checkpoint, which will never
      // complete.
      await database.execute(
        'insert into customers (id, name) values (uuid(), ?)',
        ['trigger upload'],
      );
      await requestStarted.future;

      // We should still be able to disconnect.
      await database.disconnect();
      expect(database.currentStatus.uploading, isFalse);
      expect(database.currentStatus.uploadError, isNull);
    });

    test(
      'does not report outdated status when sync mutex is unavailable',
      () async {
        await database.close();

        final raw = await testUtils.openRawInMemoryDatabase();
        // Mark the database as synced.
        raw
          ..execute('begin')
          ..execute('SELECT powersync_init()')
          ..execute(
            'INSERT INTO ps_sync_state (priority, last_synced_at) VALUES (?, ?)',
            [
              StreamPriority.fullSyncPriority,
              DateTime.now().microsecondsSinceEpoch,
            ],
          )
          ..execute('commit');
        database = testUtils.wrapRaw(
          raw,
          platform: _UnavailableSyncMutexPlatform(),
        );
        await database.initialize();
        expect(database.currentStatus.hasSynced, isTrue);

        expect(
          database.statusStream,
          neverEmits(
            isA<SyncStatus>().having((e) => e.hasSynced, 'hasSynced', isFalse),
          ),
        );
        final firstUpload = Completer<void>();
        await connect(
          connector: TestConnector(
            credentialsCallback,
            uploadData: (db) async {
              if (await db.getNextCrudTransaction() case final tx?) {
                await tx.complete();
                firstUpload.complete();
              }
            },
          ),
        );
        await database.execute(
          'INSERT INTO customers (id, name, email) VALUES (uuid(), ?, ?)',
          ['trigger upload', 'local@example.org'],
        );
        await firstUpload.future;

        await database.disconnect();
        await database.close();
      },
    );

    test('download-only', () async {
      configureServer();
      await database.connect(
        connector: .downloadOnly(
          endpoint: mockServer.url.toString(),
          authenticator: TestConnector(credentialsCallback),
        ),
        options: defaultOptions,
      );
      final status = await waitForConnection(
        connectHere: false,
        // We expect an error log for the blocked checkpoint.
        expectNoWarnings: false,
      );

      // Create local mutation, which is never uploaded
      await database.execute(
        'insert into customers (id, name) values (uuid(), ?)',
        ['customer'],
      );

      // A new checkpoint can't be applied in this state, and should report an
      // error.
      syncService
        ..addLine(checkpoint(lastOpId: 0))
        ..addLine(checkpointComplete(lastOpId: '0'));
      await expectLater(
        status,
        emitsThrough(
          isSyncStatus(
            downloadError: isA<Object>().having(
              (e) => e.toString(),
              'toString()',
              contains('blocked on local mutations, but no uploader is set'),
            ),
          ),
        ),
      );

      // Upgrade to a full connection, which should upload.
      final didUpload = Completer<void>();
      syncService.endCurrentListener();
      await database.connect(
        connector: ConnectRequest(
          endpoint: mockServer.url.toString(),
          authenticator: TestConnector(credentialsCallback),
          uploader: MutationUploader((db) async {
            if (await db.getNextCrudTransaction() case final tx?) {
              didUpload.complete();
              await tx.complete();
            }
          }),
        ),
        options: defaultOptions,
      );
      await didUpload.future;
    });

    test('upload-only', () async {
      final didUpload = Completer<void>();
      // Connecting in upload-only mode should make no SDK-initiated HTTP
      // requests.
      database.httpClient = _DisallowHttpClient();
      var isFirstUpload = true;
      await database.execute('insert into customers (id, name) values (?, ?)', [
        'test1',
        'local mutation',
      ]);
      await database.connect(
        connector: .uploadOnly(
          MutationUploader((db) async {
            if (await db.getNextCrudTransaction() case final tx?) {
              if (isFirstUpload) {
                // Verify that uploads are retried in upload-only mode too.
                isFirstUpload = false;
                throw StateError('expected upload error');
              }

              await tx.complete();
              didUpload.complete();
            }
          }),
        ),
        options: defaultOptions,
      );
      await didUpload.future;

      // Reconnect in download-only mode. This should request a checkpoint
      // because the upload-only mode can't.
      configureServer();
      final targetCheckpointRequest = Completer<String>();
      final releaseCheckpointRequest = Completer<void>();
      var isSeedRequest = true;

      await database.connect(
        connector: .downloadOnly(
          endpoint: mockServer.url.toString(),
          authenticator: _CustomCheckpointAuthenticator((
            clientId,
            requestId,
          ) async {
            if (isSeedRequest) {
              isSeedRequest = false;
            } else {
              targetCheckpointRequest.complete(requestId);
              await releaseCheckpointRequest.future;
            }
            return requestId;
          }),
        ),
        options: SyncOptions(
          retryDelay: retryDelay,
          checkpointMode: CheckpointMode.requests(),
        ),
      );
      await waitForConnection(connectHere: false);

      final customers = StreamQueue(
        database
            .watch('SELECT name FROM customers ORDER BY name')
            .map((rs) => rs.map((row) => row['name'] as String).toList()),
      );
      addTearDown(customers.cancel);
      expect(await customers.next, ['local mutation']);

      final requestId = await targetCheckpointRequest.future;
      syncService
        ..addLine(
          checkpoint(
            lastOpId: 1,
            writeCheckpoint: requestId,
            buckets: [bucketDescription('a')],
          ),
        )
        ..addLine({
          'data': {
            'bucket': 'a',
            'data': [
              {
                'checksum': 0,
                'op': 'PUT',
                'op_id': '1',
                'object_id': 'test1',
                'object_type': 'customers',
                'data': '{"name": "from server"}',
              },
            ],
          },
        })
        ..addLine(checkpointComplete(lastOpId: '1'));

      // The checkpoint can't be applied before the local target is updated.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await database.getAll('SELECT name FROM customers'), [
        {'name': 'local mutation'},
      ]);

      releaseCheckpointRequest.complete();
      await expectLater(customers, emitsThrough(['from server']));
    });

    group('abort', () {
      test('during connect', () async {
        final requestStarted = Completer<void>();

        syncService.router = Router()
          ..post(
            '/sync/stream',
            expectAsync1((Request request) async {
              requestStarted.complete();

              // emulate a network that never connects
              await Completer<void>().future;
            }),
          );

        await connect();
        await requestStarted.future;
        expect(database.currentStatus, isSyncStatus(connecting: true));

        await database.disconnect();
        expect(database.currentStatus.anyError, isNull);
      });

      test('during stream', () async {
        final status = await waitForConnection();
        syncService.addLine({
          'checkpoint': {
            'last_op_id': '0',
            'buckets': [
              {'bucket': 'bkt', 'checksum': 0},
            ],
          },
        });
        await expectLater(status, emits(isSyncStatus(downloading: true)));

        await database.disconnect();
        expect(database.currentStatus.anyError, isNull);
      });
    });

    test('can call disconnect on closed database', () async {
      // Regression test for https://github.com/powersync-ja/powersync.dart/issues/448,
      // calling disconnect() on a closed database should be a harmless no-op.
      final status = await waitForConnection();
      await database.close();
      await expectLater(status, emitsThrough(isSyncStatus(connected: false)));
      await expectLater(status, emitsDone);

      await database.disconnect();
    });
  });
}

final class _UnavailableSyncMutexPlatform extends PowerSyncPlatform {
  @override
  Mutex namedMutex(String identifier) {
    if (identifier.endsWith('-sync')) {
      return _BlockedMutex();
    } else {
      return super.namedMutex(identifier);
    }
  }
}

final class _BlockedMutex implements Mutex {
  @override
  Future<T> lock<T>(
    Future<T> Function() callback, {
    Future<void>? abortTrigger,
  }) async {
    await abortTrigger;
    throw AbortException('lock');
  }
}

final class _CustomCheckpointAuthenticator
    with CustomCheckpointRequestConnector {
  final Future<String> Function(String, String) _postCheckpointRequest;

  _CustomCheckpointAuthenticator(this._postCheckpointRequest);

  @override
  Future<String> resolveCredentials(Future<void> abortSignal) async =>
      'test token';

  @override
  void invalidateCredentials() {}

  @override
  Future<String> postCheckpointRequest(
    String clientId,
    String requestId,
    Future<void> abortSignal,
  ) {
    return _postCheckpointRequest(clientId, requestId);
  }
}

/// An [Authenticator] that caches tokens until it is told to invalidate them.
final class _CachingAuthenticator implements Authenticator {
  final List<String> events = [];
  var _tokenCount = 0;
  String? _cached;

  @override
  Future<String> resolveCredentials(Future<void> abortSignal) async {
    final token = _cached ??= 'token${++_tokenCount}';
    events.add('resolve:$token');
    return token;
  }

  @override
  void invalidateCredentials() {
    events.add('invalidate');
    _cached = null;
  }
}

final class _RecordingInvalidateConnector extends TestConnector {
  var invalidateCount = 0;

  _RecordingInvalidateConnector(super.fetchCredentialsCallback);

  @override
  void invalidateCredentials() {
    invalidateCount++;
    super.invalidateCredentials();
  }
}

final class _DisallowHttpClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    throw UnsupportedError('http');
  }
}
