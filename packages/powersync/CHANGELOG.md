## 2.6.6 (unreleased)

- Fix `getUploadQueueStats(includeSize: true)` reporting 20 bytes per entry instead of the size of the
  queued data ([#519](https://github.com/powersync-ja/powersync.dart/issues/519)).
- Web: Close the database connection opened by the shared sync worker when syncing stops, so that the
  database can be deleted after `close()` ([#512](https://github.com/powersync-ja/powersync.dart/issues/512)).

## 2.6.5

- Update the PowerSync core extension to [0.5.5](https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.5).
  Synced changes to existing rows are now applied as an `UPDATE` instead of a `DELETE` followed by an
  `INSERT`, so they run `UPDATE` triggers on internal `ps_data__` tables and keep their rowid.

## 2.6.4

- Managed tables (the `Table.direct` constructor) are now in [beta](https://docs.powersync.com/resources/feature-status).

## 2.6.3

- Fix the pre-expiry token refresh not calling `Authenticator.invalidateCredentials()`, which caused
  caching authenticators to reconnect with a token about to expire.
- Enable `PRAGMA recursive_triggers` on web, matching native platforms and the other PowerSync SDKs.
  `REPLACE` statements now run `DELETE` triggers for the rows they replace.

## 2.6.2

- Fix failed assertion when multiple priority entries are in status ([#499](https://github.com/powersync-ja/powersync.dart/issues/499)).

## 2.6.1

- Support `code_assets` v2.0.0

## 2.6.0

- Update PowerSync SQLite core extension to 0.5.4 ([release notes](https://github.com/powersync-ja/powersync-sqlite-core/releases/tag/v0.5.4)).
- The DevTools extension is now based on the shared [PowerSync DevTools](https://releases.powersync.com/announcements/powersync-devtools-inspect-your-app-s-live-database). This improves the SQL inspector, reports per-bucket progress, allows subscribing to Sync Streams and has a cleaner UI.
- Allow connecting in download-only and upload-only mode.
- Fix `disconnect()`, `disconnectAndClear()` and `close()` hanging while a `requestCheckpoint()` call waits for an
  unresponsive service. Pending checkpoint requests now fail with a `CheckpointRequestException` on disconnect.
- Support [direct tables](https://docs.powersync.com/client-sdks/advanced/performance-optimization#managed-views-vs-managed-tables).

## 2.5.0

- Add `soft` parameter to `disconnectAndClear`, which can be used to keep an internal copy around for a
  faster sync when connecting again.
- Bundle [PowerSync agent skills](github.com/powersync-ja/agent-skills) with this package, install them with
  `dart run skills@ get`.
- Add `PowerSyncPlatform`, which can be used to customize this package creates mutexes.
- Add `FileMutex` to `package:powersync/native.dart`, which is a mutex implementation based on file locks.
- Protocol changes to the shared sync worker, remember to re-run `dart run powersync:setup_web` after upgrading.

## 2.4.0

- Add `SyncOptions.checkpointMode`, which can be used to replace a legacy implementation for write checkpoints
  with a newer and more efficient endpoint.
- Add `PowerSyncDatabase.requestCheckpoint`, which can be used to "sync now": The checkpoint completes once all
  source data created before the checkpoint has synced.
- Reduce log noise from attachments service ([#408](https://github.com/powersync-ja/powersync.dart/issues/408)).
- Fix errors that can't be sent across isolates disrupting the sync isolate.
- Update PowerSync SQLite core extension to 0.5.3, improving error messages for failed internal SQL statements.

## 2.3.3

- Restore the ability to call `disconnect()` on closed databases.
- Internal: Update PowerSync SQLite core extension to latest version.

## 2.3.2

- Fix state after calling `disconnect()` not consistently representing the correct sync status.

## 2.3.1

- Fix `BucketStorage.select()` acquiring a write lock for read-only queries.
- Restore SQLCipher support on native platforms.

## 2.3.0

- Add `SyncOptions.httpClient` to `SyncOptions`. It can be set to make PowerSync use a custom HTTP client when connecting to the PowerSync Service.
- Support `sqlite3_web` versions 0.9.x.

## 2.2.0

- Fix `disconnect()` call leaving stale database isolates behind.
- Web: Update to SQLite 3.53.1.
- Web: Support OPFS-based file systems in Safari without additional headers.
- Support latest versions of `package:hooks` and `package:code_assets`.

## 2.1.0

- Add a DevTools extension to inspect running PowerSync databases in your app.

## 2.0.2

- Update PowerSync SQLite core extension to version 0.4.13.
- Fix changes in active Sync Stream subscriptions causing a reconnect delay.

## 2.0.1

- Fix documentation not generating.

## 2.0.0

- Upgrade sqlite packages: Version 3.x of `sqlite3`, 0.6.x of `sqlite3_web`, 0.14.x of `sqlite_async`.
  - Remember to download updated db workers and `sqlite3.wasm` files after upgrading!
  - __Breaking__: Remove `package:powersync/sqlite3_open.dart`, since SQLite is now loaded through [build hooks](https://pub.dev/documentation/sqlite3/latest/topics/hook-topic.html) exclusively.
  - __Breaking__: Remove `AbstractPowerSyncOpenFactory` and `PowerSyncOpenFactory`. If you want to customize how databases
    are opened, use conditional imports for `package:powersync/native.dart` and `package:powersync/web.dart` to extend
    `NativePowerSyncOpenFactory` or `WebPowerSyncOpenFactory`, respectively.
  - Improve performance of native databases.
  - Native databases can now be opened on multiple isolates or Flutter engines (e.g. for background tasks).
    They will automatically share write locks and table updates. Note that only one instance may connect to the PowerSync service though.
  - For Chrome browsers, we now use OPFS by default instead of IndexedDB. This improves performance. Existing databases are still loaded from IndexedDB.
  - The `maxReaders` parameter on `PowerSyncDatabase` constructors is no longer functional, set that parameter on
  `SqliteOptions` instead.
  - Add `watchUnthrottled` and `onChangeUnthrottled` as variants of `watch` and `onChange` that only take backpressure
    from paused subscriptions into account withut using a fixed delay.
  - Add `abortableReadLock` and `abortableWriteLock`, which can be used to acquire a read/write context with a flexible
    abort signal instead of a fixed timeout.
- __Breaking__: The `powersync_core`, `powersync_sqlcipher` and `powersync_flutter_libs` packages have been removed.
  The `powersync` package now provides the entire SDK for all platforms (both for Flutter and standalone Dart apps).
- __Breaking__: The `powersync_sleep` and `powersync_connection_name` SQL functions have been removed. Also, it is
  no longer possible to define additional user-defined functions in Dart.
- Add encryption support to the `powersync` package (see the `EncryptionOptions` class for details).
- Remove the legacy Dart sync client. The new Rust client has been the default since version 1.17.0.
- Deprecate re-exports of other packages (`package:powersync/sqlite_async.dart`, `package:powersync/sqlite3_common.dart`,
  `package:powersync/sqlite3.dart`). Instead, add a dependency on the respective package and import it directly.
- Remove `powersync_sync.worker.js`. `powersync_db.worker.js` now covers both database access and sync.
- Fix sync isolate retry loop ([#397](https://github.com/powersync-ja/powersync.dart/issues/397)).

## 1.18.0

- Add `RawTable.inferred` constructor, which can be used to specify raw tables without manual `put` and `delete` statements.
- Update PowerSync SQLite core extension to version `0.4.11`.

## 1.17.0

 - **FEAT**: Custom App Metadata ([#354](https://github.com/powersync-ja/powersync.dart/issues/354)). ([8188bb90](https://github.com/powersync-ja/powersync.dart/commit/8188bb90b50eceb486e33cd5aa4b976c4a133899))
 - **FEAT**: Update core to 0.4.10 ([#361](https://github.com/powersync-ja/powersync.dart/issues/361)). ([d28dcd9d](https://github.com/powersync-ja/powersync.dart/commit/d28dcd9d8e94d90f57dd3b002717e79af7654eca))

## 1.16.2

 - Support latest version of sqlite_async.

## 1.16.1

 - Web: Fix decoding sync streams on status.

## 1.16.0

- Add `getCrudTransactions()` returning a stream of completed transactions for uploads.
- Add experimental support for [sync streams](https://docs.powersync.com/usage/sync-streams).
- Add new attachments helper implementation in `package:powersync_core/attachments/attachments.dart`.
- Add SwiftPM support.

## 1.15.2

 - Fix excessive memory consumption during large sync.

## 1.15.1

 - Support latest versions of `package:sqlite3` and `package:sqlite_async`.
 - Stream client: Improve `disconnect()` while a connection is being opened.
 - Stream client: Support binary sync lines with Rust client and compatible PowerSync service versions.
 - Sync client: Improve parsing error responses.

## 1.15.0

 - Update the PowerSync core extension to `0.4.2`.
 - Add support for [raw tables](https://docs.powersync.com/usage/use-case-examples/raw-tables), which are user-managed
   regular SQLite tables instead of the JSON-based views managed by PowerSync.

## 1.14.1

 - Rust client: Fix uploading local writs after reconnect.
 - `PowerSyncDatabase.withDatabase`: Rename `loggers` parameter to `logger` for consistency.
 - Fix parsing HTTP errors for sync service unavailability.

## 1.14.0

Add a new sync client implementation written in Rust instead of Dart. While
this client is still experimental, we intend to make it the default in the 
future. The main benefit of this client is faster sync performance, but 
upcoming features will also require this client.
We encourage interested users to try it out by passing `SyncOptions` to the
`connect` method:

```dart
database.connect(
  connector: YourConnector(),
  options: const SyncOptions(
    syncImplementation: SyncClientImplementation.rust,
  ),
);
```

Switching between the clients can be done at any time without compatibility
issues. If you run into issues with the new client, please reach out to us!

## 1.13.1

- Use `package:http` instead of `package:fetch_client` on the web (since the former now uses fetch as well).
- Allow disconnecting in the credentials callback of a connector.
- Deprecate retry and CRUD upload durations as fields and independent parameters. Use the new `SyncOptions` class instead.
- Fix sync progress report after a compaction or defragmentation on the sync service.

## 1.13.0

* Report real-time progress information about downloads through `SyncStatus.downloadProgress`.
* Add `trackPreviousValues` option on `Table` which sets `CrudEntry.previousValues` to previous values on updates.
* Add `trackMetadata` option on `Table` which adds a `_metadata` column that can be used for updates.
  The configured metadata is available through `CrudEntry.metadata`.
* Add `ignoreEmptyUpdates` option which skips creating CRUD entries for updates that don't change any values.

## 1.12.4

 - Update a dependency to the latest release.

## 1.12.3

This updates `powersync_core` to version `1.2.3`, which includes these changes:

 - Introduce locks to avoid duplicate sync streams when multiple instances of the same database are opened.
 - Refactor connect / disconnect internally.
 - Warn when multiple instances of the same database are opened.
 - Fix race condition causing data not to be applied while an upload is in progress.
 - Web: Fix token invalidation logic when a sync worker is used.

## 1.12.2

 - Update a dependency to the latest release.

## 1.12.1

 - Update a dependency to the latest release.

## 1.12.0

 - Support bucket priorities and partial syncs.

## 1.11.3

 - Update a dependency to the latest release.

## 1.11.2

 - Web: Support running in contexts where web workers are unavailable.
 - Web: Fix sync worker logs not being disabled.
 - `powersync_sqlcipher`: Web support.

## 1.11.1

 - Fix `statusStream` emitting the same sync status multiple times.

## 1.11.0

 - Increase limit on number of columns per table to 1999.
 - Avoid deleting the $local bucket on connect().

## 1.10.0

- This package now uses the `powersync_core` package to provide its base functionality.

## 1.9.3

- Update a dependency to the latest release.

## 1.9.2

- [Web] Automatically flush IndexedDB storage to fix durability issues

## 1.9.1

- Flutter Web Beta release

## 1.9.0

- **FEAT**: Use a sync worker for web that offloads the task of synchronizing databases to a separate worker, allowing it to be coordinated across tabs even when the database itself is not in a shared worker.

## 1.8.9

- **FIX**: issue where CRUD uploads were not triggered when the SDK reconnected to the PowerSync service after being offline.

## 1.8.8

- Update dependency `powersync_flutter_libs`

## 1.8.7

- **FIX**: Validate duplicate table names. ([47f71888](https://github.com/powersync-ja/powersync.dart/commit/47f71888e9adcdcec08c8ee59cb46ac52bd46640))

## 1.8.6

- Update dependency `sqlite_async` to v0.9.0

## 1.8.5

- Update dependency `powersync_flutter_libs`

## 1.8.4

- **FEAT**: Added a warning if connector `uploadData` functions don't process CRUD items completely.

## 1.8.3

- **FIX**: Pass maxReaders parameter to `PowerSyncDatabase.withFactory()`.

## 1.8.2

- Added `refreshSchema()`, allowing queries and watch calls to work against updated schemas.

## 1.8.1

- Fix powersync_flutter_libs dependency

## 1.8.0

- Requires `journeyapps/powersync-service` v0.5.0 or later when self-hosting
- Use powersync-sqlite-core v0.2.1
- Customize `User-Agent` header
- Add `client_id` parameter to sync requests
- Persist `lastSyncedAt`
- Emit update notifications for watch queries on `disconnectAndClear()`
- Validate that the `powersync-sqlite-core` version number is in a compatible range of `^0.2.0`
- Always cast `target_op` (write checkpoints) to ensure it's an integer
- Sync optimizations for MOVE and REMOVE operations

## 1.7.0

- **FEAT**: Include schema validation check
- **FEAT**: Include new table check for maximum number of columns allowed

## 1.6.7

- **CHORE**: Update dependency powersync_flutter_libs

## 1.6.6

- **CHORE**: Update dependency powersync_flutter_libs

## 1.6.5

- **CHORE**: Update dependency `powersync_flutter_libs`

## 1.6.4

- **FIX**: `hasSynced` status should be reset after `disconnectAndClear` has been called. ([5e12a079](https://github.com/powersync-ja/powersync.dart/commit/5e12a07918ca16d3dcf90f26a42c5a61c09fb978))

## 1.6.3

- **FIX**: Move JS to dev dependencies and lower version range ">=0.6.7 <0.8.0"

## 1.6.2

- **FEAT**: Introduces a custom script to download the sqlite3 wasm and powersync worker files. The command `dart run powersync:setup_web` must be run in the application's folder.

## 1.6.1

- **FIX**: Reintroduce waitForFirstSync.

## 1.6.0

- Web support is now included in the standard release but remains in alpha. Web support may have some limitations or bugs.

## 1.6.0-alpha.1

- Added support for client parameters when connecting.
- Fix watch query parameter `triggerOnTables` to prepend powersync view names.
- Upgrade dependency `sqlite_async` to version 0.8.1.
- Fix issue where `hasSynced` is cleared when offline.

## 1.5.5

- Fix issue where `hasSynced` is cleared when offline.

## 1.5.4

- Fix watch query parameter `triggerOnTables` to prepend powersync view names.
- Upgrade dependency `sqlite_async` to version 0.8.1.

## 1.5.3

- Added support for client parameters when connecting.

## 1.5.2

- Refactor `waitForFirstSync()` to iterate through the stream and remove the use of a `Future`.
- Fix sync connection not immediately closed when calling `db.disconnect()` (#114).

## 1.5.1

- Adds a hasSynced flag to check if initial data has been synced.
- Adds a waitForFirstSync method to check if the first full sync has completed.

## 1.5.0

- Upgrade minimum Dart SDK constraint to `3.4.0`.
- Upgrade `sqlite_async` to version 0.7.0 which updates all Database types to use a `CommonDatabase` interface.

## 1.4.2

- Fix `Bad state: Future already completed` error when calling `disconnectAndClear()`.

## 1.4.1

- Upgrades dependency `powersync_flutter_libs` to version `0.1.0`.

## 1.4.0

- Introduces the use of the `powersync-sqlite-core` native extension. This is our common Rust core which means all PowerSync SDKs now use the same core logic for PowerSync functionality, improving maintainability and support.
- Added a new package dependency on `powersync_flutter_libs` for loading the extension.

## 1.3.0-alpha.9

- Updated sqlite_async to use Navigator locks for limiting sync stream implementations in multiple tabs

## 1.3.0-alpha.8

- **FIX**(powersync-attachements-helper): pubspec file (#29).
- **DOCS**: update readme and getting started (#51).
- Updates and uses the latest `sqlite_async` package.

## 1.3.0-alpha.7

- Updates and uses the latest `sqlite_async` alpha.

## 1.3.0-alpha.6

- Fix `Bad state: Future already completed` error when calling `disconnectAndClear()`.

## 1.3.1

- Fix "Checksum mismatch" issue when calling `PowerSyncDatabase.connect` multiple times.

## 1.3.0

- Add `crudThrottleTime` option to arguments when running `PowerSyncDatabase.connect` to set throttle time for crud operations.

## 1.3.0-alpha.5

- Update `sqlite_async.dart` dependency
- Fix issue where sync stream connection would fail to connect https://github.com/powersync-ja/powersync.dart/issues/11

## 1.3.0-alpha.4

- Merge master branch in and resolve conflicts

## 1.3.0-alpha.3

- Fixed issue where disconnectAndClear would prevent subsequent sync connection on native platforms and would fail to clear the database on web.

## 1.3.0-alpha.2

- **FIX**(powersync-attachements-helper): pubspec file (#29).
- **DOCS**: update readme and getting started (#51).

## 1.3.0-alpha.1

- Added initial support for Web platform.

## 1.2.2

- Deprecate DevConnector and related

## 1.2.1

- Fix indexes incorrectly dropped after the first run.
- Fix `viewName` override causing `view "..." already exists` errors after the first run.

## 1.2.0

This release improves the default log output and errors to better assist in debugging.

Breaking changes:

- `PowerSyncCredentials` constructor is no longer const, and the `endpoint` URL is validated in the constructor.
- Different error and exception classes are now used by the library, including `CredentialsException`, `SyncResponseException` and `PowerSyncProtocolException`, instead of more generic `AssertionError` and `HttpException`.

Other changes:

- The library now logs to the console in debug builds by default. To get the old behavior, use `logger: attachedLogger` in the `PowerSyncDatabase` constructor.
- Log messages have been improved to better explain the sync process and errors.

## 1.1.1

- Fix error occasionally occurring when calling `powersync.connect()` right when opening the database.
- Update getting started docs.

## 1.1.0

- Fix delete operations rejected by the server not being reverted locally.
- Expand `SyncStatus` to include `connected`, `downloading`, `uploading` status, as well as the last errors.
- Fix `SyncStatus.connected` to be updated when calling `PowerSyncDatabase.disconnect()`.
- Fix network error messages only containing a single character in some cases.
- Update `sqlite_async` dependency:
  - Supports catching errors in transactions and continuing the transaction.
  - Add `tx.closed` and `db/tx.getAutoCommit()`
- Update `uuid` dependency:
  - Now uses `CryptoRNG` from `uuid` package now that the performance improvements are upstream.
- Requires Dart ^3.2.0 / Flutter ^3.16.0.

## 1.0.0

- Start using stable version range.

## 0.4.2

- Improve HTTP error messages.
- Enable SQLite recursive triggers.
- Support overriding view names.
- _Breaking change:_ Validate schema definitions for duplicates.
  Remove `id` column and indexes from any tables in the schema if present.

## 0.4.1

- Use Apache 2.0 license.
- Update uuid dependency.

## 0.4.0

Improvements:

- Some parameters to `PowerSyncCredentials` are now optional.
- Upgrade dependencies.

## 0.4.0-preview.6

New functionality:

- Include transaction ids on crud entries, allowing transactions to be grouped together.
- Simplify implementation of `PowerSyncBackendConnector` by automatically handling token caching.

Fixes:

- Only check token expiration on the server, avoiding issues when the local time is out of sync.
- Fix some edge case errors that would kill the sync Isolate.
- Fix errors when disconnecting shortly after connecting.

Breaking changes:

- `PowerSyncDatabase.disconnect()` now returns `Future<void>` instead of `void`.
- Subclasses of `PowerSyncBackendConnector` must now implement `fetchCredentials()` instead of `refreshCredentials()` + `getCredentials()`.

Other changes:

- Update sqlite_async dependency to 0.4.0: <https://pub.dev/packages/sqlite_async/changelog>

## 0.3.0-preview.5

- Link github repository.

## 0.3.0-preview.4

The low-level SQLite-related code is extracted into a separate [sqlite_async](https://pub.dev/packages/sqlite_async) package.
`sqlite_async` handles the the database connection, connection pooling, Isolate management, queries,
transactions, default options, watching, and migrations.

The `powersync` package now just adds automatic sync and dynamic schema management on top. This makes it easy to switch between
using PowerSync, or just using a local database directly.

Breaking changes:

- `TableUpdate` renamed to `UpdateNotification`.
- `PowerSyncDatabase.connectionFactory()` renamed to `PowerSyncDatabase.isolateConnectionFactory()`,
  and should only be used to pass the connection to a different isolate.
- All tables apart from `ps_crud` are dropped and re-created when upgrading to this version.
  This will not result in any data loss, but a full re-sync is required.

Fixes:

- Fix queries not watching the correct tables in some cases.
- Fix performance issues on bulk insert/update/delete.

Other changes:

- Views and triggers are now persisted in the database, instead of using temporary views.
  - This allows reading the views using other tools.
  - It is still not possible to update the views using other tools, since triggers use the custom `powersync_diff` function to compute changes.

## 0.2.0-preview.3

- Use new write checkpoint API for reduced latency on data upload.
- Improve consistency when custom primary keys are used.
- Fix error on `getOptional()`.
- Use `gen_random_uuid()` as an alias for `uuid()` (custom function for SQLite).

## 0.2.0-preview.2

- Performance improvements in downloading changes.

## 0.2.0-preview.1

Breaking change:

- Rename internal tables to all start with `ps_`. All existing local data is deleted and re-synced.

Other changes:

- Add support for local indexes.
- Add support for local-only tables - no changes recorded, and not synced with the remote service.
- Add support for insert-only tables - records changes, but does not persist data or download from the remote service.
- Add `executeBatch()` API: execute the same statement with multiple parameter sets.
- Add `computeWithDatabase()` API: execute a function in the database isolate, with low-level synchronous database access.
- Add `onChange()` call to receive notifications of changes to a set of tables.
- Improve `watch()` to only listen for updates to relevant tables.
- Faster `uuid()` implementation.

## 0.1.1-preview.2

- Require Flutter SDK.

## 0.1.1-preview.1

- First public version.
