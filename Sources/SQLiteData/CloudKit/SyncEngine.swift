#if canImport(CloudKit)
  public import CloudKit
  package import ConcurrencyExtras
  import Dependencies
  public import GRDB
  public import IssueReporting
  import OrderedCollections
  public import OSLog
  import Observation
  public import StructuredQueries
  import StructuredQueriesSQLite
  #if EXCLUDE_EXPORTS
    public import StructuredQueriesSQLiteCore
  #endif
  import SwiftData
  import TabularData

  #if canImport(UIKit)
    import UIKit
  #endif

  /// An object that manages the synchronization of local and remote SQLite data.
  ///
  /// See <doc:CloudKitSync> for more information.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  public final class SyncEngine: Observable, Sendable {
    package let userDatabase: UserDatabase
    package let logger: Logger
    package let metadatabase: any DatabaseWriter
    package let tables: [any SynchronizableTable]
    package let privateTables: [any SynchronizableTable]
    let tablesByName: [String: any SynchronizableTable]
    package let tablesByOrder: [String: Int]
    let foreignKeysByTableName: [String: [ForeignKey]]
    package let syncEngines = LockIsolated<SyncEngines>(SyncEngines())
    package let defaultZone: CKRecordZone
    let delegate: (any SyncEngineDelegate)?
    let defaultSyncEngines:
      @Sendable (any DatabaseReader, SyncEngine)
        -> (private: any SyncEngineProtocol, shared: any SyncEngineProtocol)
    package let container: any CloudContainer
    let dataManager = Dependency(\.dataManager)
    private let observationRegistrar = ObservationRegistrar()
    private let notificationsObserver = LockIsolated<(any NSObjectProtocol)?>(nil)
    private let activityCounts = LockIsolated(ActivityCounts())
    private let startTask = LockIsolated<Task<Void, Never>?>(nil)
    /// MANGO PATCH 18 (F47) — the records currently in flight, by ID, as this device put them on the
    /// wire.
    ///
    /// A save ack carries no encrypted custom fields, so it cannot say what the server now holds; the
    /// record this device *sent* can, and this is the only place that knows it. Same shape and the same
    /// reason as patch 15's `sentUserModificationTime`, one level up: that column carries the stamp, this
    /// carries the values. In memory rather than a column because it is needed only between a batch and
    /// its outcome, and because the fallback when it is missing (the last-known archive) is exactly
    /// today's behavior — a lost entry costs a stale baseline, never a wrong one.
    ///
    /// Every outcome removes its entry (`handleSentRecordZoneChanges`, both the saved and the failed
    /// buckets), so the map is bounded by what is genuinely in flight.
    private let sentRecords = LockIsolated<[CKRecord.ID: CKRecord]>([:])
    #if DEBUG && canImport(DeveloperToolsSupport)
      private let previewTimerTask = LockIsolated<Task<Void, Never>?>(nil)
    #endif

    /// The error message used when a write occurs to a record for which the current user does not
    /// have permission.
    ///
    /// This error is thrown from any database write to a row for which the current user does
    /// not have permissions to write, as determined by its `CKShare` (if applicable). To catch
    /// this error try casting it to `DatabaseError` and checking its message:
    ///
    /// ```swift
    /// do {
    ///   try await database.write { db in
    ///     Reminder.find(id)
    ///       .update { $0.title = "Personal" }
    ///       .execute(db)
    ///   }
    /// } catch let error as DatabaseError where error.message == SyncEngine.writePermissionError {
    ///   // User does not have permission to write to this record.
    /// }
    /// ```
    public static let writePermissionError =
      "co.pointfree.SQLiteData.CloudKit.write-permission-error"
    public static let invalidRecordNameError =
      "co.pointfree.SQLiteData.CloudKit.invalid-record-name-error"

    /// Initialize a sync engine.
    ///
    /// - Parameters:
    ///   - database: The database to synchronize to CloudKit.
    ///   - tables: A list of tables that you want to synchronize _and_ that you want to be
    ///     shareable with other users on CloudKit.
    ///   - privateTables: A list of tables that you want to synchronize to CloudKit but that
    ///     you do not want to be shareable with other users.
    ///   - containerIdentifier: The container identifier in CloudKit to synchronize to. If omitted
    ///     the container will be determined from the entitlements of your app.
    ///   - defaultZone: The zone for all records to be stored in.
    ///   - startImmediately: Determines if the sync engine starts right away or requires an
    ///     explicit call to ``start()``. By default this argument is `true`.
    ///   - delegate: A delegate object that can be notified of events and override default sync
    ///     engine behavior.
    ///   - logger: The logger used to log events in the sync engine. By default a `.disabled`
    ///     logger is used, which means logs are not printed.
    public convenience init<
      each T1: PrimaryKeyedTable & _SendableMetatype,
      each T2: PrimaryKeyedTable & _SendableMetatype
    >(
      for database: any DatabaseWriter,
      tables: repeat (each T1).Type,
      privateTables: repeat (each T2).Type,
      containerIdentifier: String? = nil,
      defaultZone: CKRecordZone = CKRecordZone(zoneName: "co.pointfree.SQLiteData.defaultZone"),
      startImmediately: Bool? = nil,
      delegate: (any SyncEngineDelegate)? = nil,
      logger: Logger = isTesting
        ? Logger(.disabled) : Logger(subsystem: "SQLiteData", category: "CloudKit")
    ) throws
    where
      repeat (each T1).PrimaryKey.QueryOutput: IdentifierStringConvertible,
      repeat (each T1).TableColumns.PrimaryColumn: WritableTableColumnExpression,
      repeat (each T2).PrimaryKey.QueryOutput: IdentifierStringConvertible,
      repeat (each T2).TableColumns.PrimaryColumn: WritableTableColumnExpression
    {
      @Dependency(\.context) var context
      let containerIdentifier =
        containerIdentifier
        ?? ModelConfiguration(groupContainer: .automatic).cloudKitContainerIdentifier
        ?? (context != .live ? "container" : nil)
      var allTables: [any SynchronizableTable] = []
      var allPrivateTables: [any SynchronizableTable] = []
      for table in repeat each tables {
        allTables.append(SynchronizedTable(for: table))
      }
      for privateTable in repeat each privateTables {
        allPrivateTables.append(SynchronizedTable(for: privateTable))
      }
      let userDatabase = UserDatabase(database: database)

      guard context == .live
      else {
        let privateDatabase = MockCloudDatabase(databaseScope: .private)
        let sharedDatabase = MockCloudDatabase(databaseScope: .shared)
        let container = MockCloudContainer(
          containerIdentifier: containerIdentifier ?? "iCloud.co.pointfree.SQLiteData.Tests",
          privateCloudDatabase: privateDatabase,
          sharedCloudDatabase: sharedDatabase
        )
        privateDatabase.set(container: container)
        sharedDatabase.set(container: container)
        try self.init(
          container: container,
          defaultZone: defaultZone,
          defaultSyncEngines: { _, syncEngine in
            (
              private: MockSyncEngine(
                database: privateDatabase,
                parentSyncEngine: syncEngine,
                state: MockSyncEngineState()
              ),
              shared: MockSyncEngine(
                database: sharedDatabase,
                parentSyncEngine: syncEngine,
                state: MockSyncEngineState()
              )
            )
          },
          userDatabase: userDatabase,
          logger: logger,
          delegate: delegate,
          tables: allTables,
          privateTables: allPrivateTables
        )
        try setUpSyncEngine()
        if startImmediately ?? !isTesting {
          _ = try start()
        }
        return
      }

      guard let containerIdentifier else {
        throw SchemaError.noCloudKitContainer
      }

      let container = CKContainer(identifier: containerIdentifier)
      try self.init(
        container: container,
        defaultZone: defaultZone,
        defaultSyncEngines: { metadatabase, syncEngine in
          (
            private: CKSyncEngine(
              CKSyncEngine.Configuration(
                database: container.privateCloudDatabase,
                stateSerialization: try? metadatabase.read { db in
                  try StateSerialization
                    .find(#bind(.private))
                    .select(\.data)
                    .fetchOne(db)
                },
                delegate: syncEngine
              )
            ),
            shared: CKSyncEngine(
              CKSyncEngine.Configuration(
                database: container.sharedCloudDatabase,
                stateSerialization: try? metadatabase.read { db in
                  try StateSerialization
                    .find(#bind(.shared))
                    .select(\.data)
                    .fetchOne(db)
                },
                delegate: syncEngine
              )
            )
          )
        },
        userDatabase: userDatabase,
        logger: logger,
        delegate: delegate,
        tables: allTables,
        privateTables: allPrivateTables
      )
      try setUpSyncEngine()
      if startImmediately ?? !isTesting {
        _ = try start()
      }
    }

    package init(
      container: any CloudContainer,
      defaultZone: CKRecordZone,
      defaultSyncEngines:
        @escaping @Sendable (
          any DatabaseReader,
          SyncEngine
        ) -> (private: any SyncEngineProtocol, shared: any SyncEngineProtocol),
      userDatabase: UserDatabase,
      logger: Logger,
      delegate: (any SyncEngineDelegate)?,
      tables: [any SynchronizableTable],
      privateTables: [any SynchronizableTable] = []
    ) throws {
      let allTables = OrderedSet((tables + privateTables).map(HashableSynchronizedTable.init))
        .map(\.type)
      self.tables = allTables
      self.privateTables = privateTables
      self.delegate = delegate

      let foreignKeysByTableName = Dictionary(
        uniqueKeysWithValues: try userDatabase.read { db in
          try allTables.map { table -> (String, [ForeignKey]) in
            func open<T>(
              _: some SynchronizableTable<T>
            ) throws -> (String, [ForeignKey]) {
              (
                T.tableName,
                try PragmaForeignKeyList<T>
                  .join(PragmaTableInfo<T>.all) { $0.from.eq($1.name) }
                  .select {
                    ForeignKey.Columns(
                      table: $0.table,
                      from: $0.from,
                      to: $0.to,
                      onUpdate: $0.onUpdate,
                      onDelete: $0.onDelete,
                      isNotNull: $1.isNotNull
                    )
                  }
                  .fetchAll(db)
              )
            }
            return try open(table)
          }
        }
      )
      self.container = container
      self.defaultZone = defaultZone
      self.defaultSyncEngines = defaultSyncEngines
      self.userDatabase = userDatabase
      self.logger = logger
      self.metadatabase = try defaultMetadatabase(
        logger: logger,
        url: try URL.metadatabase(
          databasePath: userDatabase.path,
          containerIdentifier: container.containerIdentifier
        ),
        configuration: userDatabase.configuration
      )
      self.tablesByName = Dictionary(
        uniqueKeysWithValues: self.tables.map { ($0.base.tableName, $0) }
      )
      self.foreignKeysByTableName = foreignKeysByTableName
      tablesByOrder = try SQLiteData.tablesByOrder(
        userDatabase: userDatabase,
        tables: allTables,
        tablesByName: tablesByName
      )
      #if os(iOS)
        @Dependency(\.defaultNotificationCenter) var defaultNotificationCenter
        notificationsObserver.withValue {
          $0 = defaultNotificationCenter.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: nil
          ) { [syncEngines, logger] _ in
            // MANGO PATCH 19 (F55) — each database is sent independently (one's failure never skips
            // the other), each outcome is recorded, and the background grant has an expiration
            // handler that cancels the sends and gives the grant back. `Internal/ResignActiveSend`.
            _ = Task { @MainActor in
              let engines = syncEngines.withValue {
                [$0.private, $0.shared].compactMap { $0 }
              }
              guard !engines.isEmpty else { return }
              let grant = ResignActiveBackgroundGrant()
              let send = Task {
                await ResignActiveSend.sendIndependently(engines, logger: logger)
              }
              grant.begin { send.cancel() }
              _ = await send.value
              grant.end()
            }
          }
        }
      #endif
      try validateSchema()
    }

    deinit {
      notificationsObserver.withValue {
        guard let observer = $0
        else { return }
        NotificationCenter.default.removeObserver(observer)
      }
    }

    nonisolated package func setUpSyncEngine() throws {
      try userDatabase.write { db in
        try setUpSyncEngine(writableDB: db)
      }
    }

    nonisolated package func setUpSyncEngine(writableDB db: Database) throws {
      let attachedMetadatabasePath: String? =
        try PragmaDatabaseList
        .where { $0.name.eq(String.sqliteDataCloudKitSchemaName) }
        .select(\.file)
        .fetchOne(db)
      if let attachedMetadatabasePath {
        let metadatabaseName =
          metadatabase.path.isEmpty
          ? try URL.metadatabase(
            databasePath: "",
            containerIdentifier: self.container.containerIdentifier
          )
          .lastPathComponent
          : URL(filePath: metadatabase.path).lastPathComponent
        let attachedMetadatabaseName =
          URL(string: attachedMetadatabasePath)?.lastPathComponent ?? ""
        @Dependency(\.context) var context
        if metadatabaseName != attachedMetadatabaseName
          && !(context == .preview && attachedMetadatabaseName.isEmpty)
        {
          throw SchemaError(
            reason: .metadatabaseMismatch(
              attachedPath: attachedMetadatabasePath,
              syncEngineConfiguredPath: metadatabase.path
            ),
            debugDescription: """
              Metadatabase attached in 'prepareDatabase' does not match metadatabase prepared in \
              'SyncEngine.init'. Are different CloudKit container identifiers being provided?
              """
          )
        }
      } else {
        try #sql(
          """
          ATTACH DATABASE \(bind: metadatabase.path) AS \(quote: .sqliteDataCloudKitSchemaName)
          """
        )
        .execute(db)
      }
      db.add(function: $currentTime)
      db.add(function: SyncEngine.$isSynchronizing)
      db.add(function: $didUpdate)
      db.add(function: $didDelete)
      db.add(function: $hasPermission)
      db.add(function: $currentZoneName)
      db.add(function: $currentOwnerName)

      for trigger in SyncMetadata.callbackTriggers(for: self) {
        try trigger.execute(db)
      }

      for table in tables {
        try table.base.createTriggers(
          foreignKeysByTableName: foreignKeysByTableName,
          tablesByName: tablesByName,
          defaultZone: defaultZone,
          privateTables: privateTables,
          db: db
        )
      }
    }

    /// Starts the sync engine if it is stopped.
    ///
    /// When a sync engine is started it will upload all data stored locally that has not yet
    /// been synchronized to CloudKit, and will download all changes from CloudKit since the
    /// last time it synchronized.
    ///
    /// > Note: By default, sync engines start syncing when initialized.
    public func start() async throws {
      try await start().value
    }

    /// Determines if the sync engine is currently sending local changes to the CloudKit server.
    ///
    /// It is an observable value, which means if it is accessed in a SwiftUI view, or some other
    /// observable context, then the view will automatically re-render when the value changes. As
    /// such, it can be useful for displaying a progress view to indicate that work is currently
    /// being done to synchronize changes.
    public var isSendingChanges: Bool {
      sendingChangesCount > 0
    }

    /// Determines if the sync engine is currently processing changes being sent to the device
    /// from CloudKit.
    ///
    /// It is an observable value, which means if it is accessed in a SwiftUI view, or some other
    /// observable context, then the view will automatically re-render when the value changes. As
    /// such, it can be useful for displaying a progress view to indicate that work is currently
    /// being done to synchronize changes.
    public var isFetchingChanges: Bool {
      fetchingChangesCount > 0
    }

    /// Determines if the sync engine is currently sending or receiving changes from CloudKit.
    ///
    /// This value is true if either of ``isSendingChanges`` or ``isFetchingChanges`` is true.
    /// It is an observable value, which means if it is accessed in a SwiftUI view, or some other
    /// observable context, then the view will automatically re-render when the value changes. As
    /// such, it can be useful for displaying a progress view to indicate that work is currently
    /// being done to synchronize changes.
    public var isSynchronizing: Bool {
      isSendingChanges || isFetchingChanges
    }

    /// Stops the sync engine if it is running.
    ///
    /// All edits made after stopping the sync engine will not be synchronized to CloudKit.
    /// You must start the sync engine again using ``start()`` to synchronize the changes.
    public func stop() {
      guard isRunning else { return }
      #if DEBUG && canImport(DeveloperToolsSupport)
        previewTimerTask.withValue {
          $0?.cancel()
          $0 = nil
        }
      #endif
      // MANGO PATCH 18 (F47) — nothing this engine put on the wire can still be acknowledged once it
      // has stopped, and a stopped engine is what a sign-out or a local wipe goes through. Keeping the
      // entries would let a record ID reused by a later, different row inherit an archive of values
      // that row never had. See `sentRecords`.
      sentRecords.withValue { $0.removeAll() }
      observationRegistrar.withMutation(of: self, keyPath: \.isRunning) {
        syncEngines.withValue {
          $0 = SyncEngines()
        }
      }
    }

    /// Determines if the sync engine is currently running or not.
    public var isRunning: Bool {
      observationRegistrar.access(self, keyPath: \.isRunning)
      return syncEngines.withValue {
        $0.isRunning
      }
    }

    private func start() throws -> Task<Void, Never> {
      guard !isRunning else { return Task {} }
      observationRegistrar.withMutation(of: self, keyPath: \.isRunning) {
        syncEngines.withValue {
          let (privateSyncEngine, sharedSyncEngine) = defaultSyncEngines(metadatabase, self)
          $0 = SyncEngines(
            private: privateSyncEngine,
            shared: sharedSyncEngine
          )
        }
      }

      let previousRecordTypes = try metadatabase.read { db in
        try RecordType.all.fetchAll(db)
      }
      let currentRecordTypes = try userDatabase.read { db in
        let namesAndSchemas =
          try SQLiteSchema
          .where {
            $0.type.eq(#bind(.table))
              && $0.tableName.in(tables.map { $0.base.tableName })
          }
          .fetchAll(db)
        return try namesAndSchemas.compactMap { schema -> RecordType? in
          guard let sql = schema.sql, let table = tablesByName[schema.name]
          else { return nil }
          func open<T>(_: some SynchronizableTable<T>) throws -> RecordType {
            try RecordType(
              tableName: schema.name,
              schema: sql,
              tableInfo: Set(
                PragmaTableInfo<T>
                  .select {
                    TableInfo.Columns(
                      defaultValue: $0.defaultValue,
                      isPrimaryKey: $0.isPrimaryKey,
                      name: $0.name,
                      isNotNull: $0.isNotNull,
                      type: $0.type
                    )
                  }
                  .fetchAll(db)
              )
            )
          }
          return try open(table)
        }
      }
      let previousRecordTypeByTableName = Dictionary(
        uniqueKeysWithValues: previousRecordTypes.map {
          ($0.tableName, $0)
        }
      )
      let currentRecordTypeByTableName = Dictionary(
        uniqueKeysWithValues: currentRecordTypes.map {
          ($0.tableName, $0)
        }
      )

      #if DEBUG && canImport(DeveloperToolsSupport)
        @Dependency(\.context) var context
        @Dependency(\.continuousClock) var clock
        if context == .preview {
          previewTimerTask.withValue {
            $0?.cancel()
            $0 = Task { @Sendable [weak self] in
              await withErrorReporting {
                while true {
                  guard let self else { break }
                  try await clock.sleep(for: .seconds(1))
                  try await self.syncChanges()
                }
              }
            }
          }
        }
      #endif
      let startTask = Task<Void, Never> {
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          guard try await container.accountStatus() == .available
          else { return }
          syncEngines.withValue {
            $0.private?.state.add(pendingDatabaseChanges: [.saveZone(defaultZone)])
          }
          try await uploadRecordsToCloudKit(
            previousRecordTypeByTableName: previousRecordTypeByTableName,
            currentRecordTypeByTableName: currentRecordTypeByTableName
          )
          // MANGO PATCH 9 — see `enqueueStrandedRecordsForCloudKit`.
          try await enqueueStrandedRecordsForCloudKit()
          try await updateLocalFromSchemaChange(
            previousRecordTypeByTableName: previousRecordTypeByTableName,
            currentRecordTypeByTableName: currentRecordTypeByTableName
          )
          try await cacheUserTables(recordTypes: currentRecordTypes)
        }
        // MANGO PATCH 22 — see `retryParkedShares`. Outside the block above, so a failed start
        // step does not skip it; gated on the account the same way.
        guard (try? await container.accountStatus()) == .available
        else { return }
        await retryParkedShares()
      }
      self.startTask.withValue {
        $0?.cancel()
        $0 = startTask
      }
      return startTask
    }

    /// Fetches pending remote changes from the server.
    ///
    /// Use this method to ensure the sync engine immediately fetches all pending remote changes
    /// before your app continues. This isn't necessary in normal use, as the engine automatically
    /// syncs your app's records. It is useful, however, in scenarios where you require more control
    /// over sync, such as pull-to-refresh.
    ///
    /// - Parameter options: The options to use when fetching changes.
    public func fetchChanges(
      _ options: CKSyncEngine.FetchChangesOptions = CKSyncEngine.FetchChangesOptions()
    ) async throws {
      await startTask.withValue(\.self)?.value
      let (privateSyncEngine, sharedSyncEngine) = syncEngines.withValue {
        ($0.private, $0.shared)
      }
      guard let privateSyncEngine, let sharedSyncEngine
      else { return }
      async let `private`: Void = privateSyncEngine.fetchChanges(options)
      async let shared: Void = sharedSyncEngine.fetchChanges(options)
      _ = try await (`private`, shared)
    }

    /// Sends pending local changes to the server.
    ///
    /// Use this method to ensure the sync engine sends all pending local changes to the server
    /// before your app continues. This isn't necessary in normal use, as the engine automatically
    /// syncs your app's records. It is useful, however, in scenarios where you require greater
    /// control over sync, such as a "Backup now" button.
    ///
    /// - Parameter options: The options to use when sending changes.
    public func sendChanges(
      _ options: CKSyncEngine.SendChangesOptions = CKSyncEngine.SendChangesOptions()
    ) async throws {
      await startTask.withValue(\.self)?.value
      let (privateSyncEngine, sharedSyncEngine) = syncEngines.withValue {
        ($0.private, $0.shared)
      }
      guard let privateSyncEngine, let sharedSyncEngine
      else { return }
      async let `private`: Void = privateSyncEngine.sendChanges(options)
      async let shared: Void = sharedSyncEngine.sendChanges(options)
      _ = try await (`private`, shared)
    }

    /// Synchronizes local and remote pending changes.
    ///
    /// Use this method to ensure the sync engine immediately fetches all pending remote changes
    /// _and_ sends all pending local changes to the server. This isn't necessary in normal use,
    /// as the engine automatically syncs your app's records. It is useful, however, in scenarios
    /// where you require greater control over sync.
    ///
    /// - Parameters:
    ///   - fetchOptions: The options to use when fetching changes.
    ///   - sendOptions: The options to use when sending changes.
    public func syncChanges(
      fetchOptions: CKSyncEngine.FetchChangesOptions = CKSyncEngine.FetchChangesOptions(),
      sendOptions: CKSyncEngine.SendChangesOptions = CKSyncEngine.SendChangesOptions()
    ) async throws {
      try await sendChanges(sendOptions)
      try await fetchChanges(fetchOptions)
    }

    private func cacheUserTables(recordTypes: [RecordType]) async throws {
      try await userDatabase.write { db in
        try RecordType
          .upsert { recordTypes.map { RecordType.Draft($0) } }
          .execute(db)
      }
    }

    private func uploadRecordsToCloudKit(
      previousRecordTypeByTableName: [String: RecordType],
      currentRecordTypeByTableName: [String: RecordType]
    ) async throws {
      try await enqueueLocallyPendingChanges()
      try await userDatabase.write { db in
        // MANGO 5.3b — upstream wiped the ledger here after draining it into memory, which is
        // exactly the crash window this patch closes: rows now persist until their send RESOLVES
        // (`handleSentRecordZoneChanges` clears them; the batch builder clears drop-forevers), so
        // no blanket delete. Re-drained duplicates are absorbed by the engine state's set
        // semantics.

        let newTableNames = currentRecordTypeByTableName.keys.filter { tableName in
          previousRecordTypeByTableName[tableName] == nil
        }

        try $_isSynchronizingChanges.withValue(false) {
          for tableName in newTableNames {
            try self.uploadRecordsToCloudKit(tableName: tableName, db: db)
          }
        }
      }
    }

    // MANGO 5.3b — the durable pending ledger is ALWAYS-ON. Upstream writes the
    // `PendingRecordZoneChange` table only while the engine is stopped, so a change made while it
    // runs exists solely in CKSyncEngine's in-memory state until the next serialization — the
    // crash window that stranded the consumer's S5 rows in the two shapes patch 9's rescan cannot
    // see (an edit to a slim-acked NULL-mirror row; a DELETE). Lifecycle now: every local change
    // persists a row (didUpdate/didDelete, running or not) · every sent outcome clears its rows
    // (success AND failure — the failure handlers re-enqueue through the ledger) · the batch
    // builder's drop-forever sites clear (else an absent record loops the start drain) · the
    // existing start drain re-enqueues whatever is left. Rows are matched by DECODING — the
    // NSKeyedArchiver blob is not byte-stable — which is fine because the table only ever holds
    // unresolved changes. Inserts are deliberately not deduplicated (a bulk first-start upload
    // would pay O(n²)); duplicates are bounded by edits-between-syncs, cleared together on
    // resolution, and deduplicated by the engine state's set semantics on drain.
    private func persistPendingRecordZoneChanges(
      _ changes: [CKSyncEngine.PendingRecordZoneChange]
    ) async {
      guard !changes.isEmpty else { return }
      // MANGO PATCH 10 — a `SQLITE_BUSY` here would be swallowed below and silently cost this row its
      // durability. See `mangoRetryingTransientContention`.
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await mangoRetryingTransientContention {
          try await userDatabase.write { db in
            try PendingRecordZoneChange
              .insert { changes.map { PendingRecordZoneChange($0) } }
              .execute(db)
          }
        }
      }
    }

    private func clearPersistedPendingRecordZoneChanges(
      _ changes: [CKSyncEngine.PendingRecordZoneChange]
    ) async {
      guard !changes.isEmpty else { return }
      let targets = Set(changes)
      // MANGO PATCH 10 — same contention class as the persist above; a swallowed failure here leaves
      // resolved rows in the ledger for the next start drain to re-enqueue.
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await mangoRetryingTransientContention {
          try await userDatabase.write { db in
            let rows = try GRDB.Row.fetchAll(
              db,
              sql: """
                SELECT rowid, "pendingRecordZoneChange"
                  FROM "\(String.sqliteDataCloudKitSchemaName)_pendingRecordZoneChanges"
                """
            )
            let matched = rows.compactMap { row -> Int64? in
              guard
                let data = row["pendingRecordZoneChange"] as Data?,
                let change = CKSyncEngine.PendingRecordZoneChange.DataRepresentation(
                  queryBinding: .blob([UInt8](data))
                ),
                targets.contains(change.queryOutput)
              else { return nil }
              return row["rowid"] as Int64?
            }
            for rowid in matched {
              try db.execute(
                sql: """
                  DELETE FROM "\(String.sqliteDataCloudKitSchemaName)_pendingRecordZoneChanges"
                   WHERE rowid = ?
                  """,
                arguments: [rowid]
              )
            }
          }
        }
      }
    }

    private func enqueueLocallyPendingChanges() async throws {
      let pendingRecordZoneChanges = try await metadatabase.read { db in
        try PendingRecordZoneChange
          .select(\.pendingRecordZoneChange)
          .fetchAll(db)
      }
      let changesByIsPrivate = Dictionary(grouping: pendingRecordZoneChanges) {
        switch $0 {
        case .deleteRecord(let recordID), .saveRecord(let recordID):
          recordID.zoneID.ownerName == CKCurrentUserDefaultName
        @unknown default:
          false
        }
      }
      syncEngines.withValue {
        $0.private?.state.add(pendingRecordZoneChanges: changesByIsPrivate[true] ?? [])
        $0.shared?.state.add(pendingRecordZoneChanges: changesByIsPrivate[false] ?? [])
      }
    }

    private func enqueueUnknownRecordsForCloudKit() async throws {
      try await userDatabase.write { db in
        try $_isSynchronizingChanges.withValue(false) {
          try SyncMetadata
            // MANGO PATCH 27 — see `enqueueStrandedRecordsForCloudKit`.
            .where { !$0.hasLastKnownServerRecord && $0.recordName.isValidCloudKitRecordName }
            .update { $0.recordPrimaryKey = $0.recordPrimaryKey }
            .execute(db)
        }
      }
    }

    // MANGO PATCH 9 — a stranded row must be rescanned at engine start.
    //
    // While the engine runs, a local write's pending save lives only in CKSyncEngine's in-memory
    // state (the durable `PendingRecordZoneChange` rows are written only while the engine is
    // stopped), so a process death in that window loses the change — and nothing at start
    // re-enqueued it: the row stayed stranded permanently while `pending = 0` read honest-but-blind
    // (MonteSprout 1.0(16) matrix, F10). This re-enqueues, at start, exactly the rows the ledger
    // already knows are stranded: never confirmed, plus mirror-behind (an unsent edit, visible via
    // patch 7's `serverUserModificationTime`). Live rows only — a locally-deleted row's stranded
    // DELETE is out of scope here (re-enqueueing it as a save would resurrect it). A NULL mirror
    // is "unknown", never a trigger: on real CloudKit a slim save ack leaves confirmed rows with a
    // NULL mirror (patch 7's F2 amendment), and selecting those would degrade this targeted rescan
    // into the blanket reupload the consumer ruled out. Same no-op-update idiom as
    // `enqueueUnknownRecordsForCloudKit` above: the metadata trigger routes each row to the right
    // engine's pending set.
    //
    // MANGO PATCH 27 — a row whose record name the check now refuses, but that an earlier build let in,
    // is skipped: this is one UPDATE inside the start task, so the check's ABORT would cost every other
    // stranded row its rescan, and the start its remaining steps, at every start. Reported, never silent.
    private func enqueueStrandedRecordsForCloudKit() async throws {
      let skipped = try await userDatabase.write { db in
        try $_isSynchronizingChanges.withValue(false) {
          let stranded = SyncMetadata.where {
            // The mirror-behind half is a raw fragment: SQL's NULL comparison semantics are
            // load-bearing here (`NULL < x` is NULL → not selected — unknown never triggers).
            !$0._isDeleted
              && (!$0.hasLastKnownServerRecord
                || #sql("\($0.serverUserModificationTime) < \($0.userModificationTime)"))
          }
          try stranded
            .where { $0.recordName.isValidCloudKitRecordName }
            .update { $0.recordPrimaryKey = $0.recordPrimaryKey }
            .execute(db)
          return try stranded
            .where { !$0.recordName.isValidCloudKitRecordName }
            .fetchCount(db)
        }
      }
      if skipped > 0 {
        reportIssue(
          """
          \(skipped) row(s) cannot be sent to iCloud: the primary key does not make a valid record \
          name. See 'SyncEngine.invalidRecordNameError'.
          """,
          severity: .warning
        )
      }
    }

    private func uploadRecordsToCloudKit<T>(
      table: some SynchronizableTable<T>,
      db: Database
    ) throws {
      // try T.update { $0.primaryKey = $0.primaryKey }.execute(db)
      try #sql(
        """
        UPDATE \(T.self) SET \(quote: T.primaryKey.name) = \(quote: T.primaryKey.name)
        """
      )
      .execute(db)
    }

    private func uploadRecordsToCloudKit(tableName: String, db: Database) throws {
      guard let table = self.tablesByName[tableName]
      else { return }
      func open<T>(_ table: some SynchronizableTable<T>) throws {
        try uploadRecordsToCloudKit(table: table, db: db)
      }
      try open(table)
    }

    private func updateLocalFromSchemaChange(
      previousRecordTypeByTableName: [String: RecordType],
      currentRecordTypeByTableName: [String: RecordType]
    ) async throws {
      let tablesWithChangedSchemas = currentRecordTypeByTableName.filter { tableName, recordType in
        previousRecordTypeByTableName[tableName]?.schema != recordType.schema
      }

      for (tableName, currentRecordType) in tablesWithChangedSchemas {
        guard let table = tablesByName[tableName]
        else { continue }
        func open<T>(_ table: some SynchronizableTable<T>) async throws {
          let previousRecordType = previousRecordTypeByTableName[tableName]
          let changedColumns = currentRecordType.tableInfo.subtracting(
            previousRecordType?.tableInfo ?? []
          )
          .map(\.name)
          // MANGO PATCH 25 — a row whose delete is still queued (`_isDeleted`) is not backfilled:
          // the INSERT below would re-create it locally under `isSynchronizing`, and once the
          // delete is sent its metadata goes, leaving an untracked local ghost (A-F8).
          let lastKnownServerRecords = try await metadatabase.read { db in
            try SyncMetadata
              .where { $0.recordType.eq(tableName) && !$0._isDeleted }
              .select(\._lastKnownServerRecordAllFields)
              .fetchAll(db)
          }
          for case .some(let lastKnownServerRecord) in lastKnownServerRecords {
            let query = try await updateQuery(
              for: table,
              record: lastKnownServerRecord,
              columnNames: T.TableColumns.writableColumns.map(\.name),
              changedColumnNames: changedColumns
            )
            try await userDatabase.write { db in
              try #sql(query).execute(db)
            }
          }
        }
        try await open(table)
      }
    }

    // MANGO PATCH 16 — teardown must be idempotent, so a failed clear is retryable IN-PROCESS.
    //
    // Upstream drops with a bare `DROP TRIGGER`, which throws `no such trigger: …` whenever the
    // triggers are already gone. That is not hypothetical since patch 5: a failed
    // `deleteLocalData()` rolls its write back, and the rollback undoes the
    // `setUpSyncEngine(writableDB:)` that re-creates the triggers, while THIS teardown's drop
    // (a prior, already-committed write) stands. The caller patch 5 exists to inform then fixes
    // the cause and calls again — and upstream's second call died right here, in teardown, before
    // reaching the clearing write, masking the original cause. Recovery was an app relaunch.
    //
    // `ifExists: true` makes the drop a no-op on an absent trigger, so the retry reaches the
    // clear and `setUpSyncEngine(writableDB:)` re-creates the triggers on the way out. Nothing
    // else changes: a present trigger is dropped exactly as before.
    // Repro/guard: `DeleteLocalDataFailureTests.failedClearIsRetryableInProcess`.
    package func tearDownSyncEngine() throws {
      try userDatabase.write { db in
        for table in tables.reversed() {
          try table.base
            .dropTriggers(defaultZone: defaultZone, privateTables: privateTables, db: db)
        }
        for trigger in SyncMetadata.callbackTriggers(for: self).reversed() {
          try trigger.drop(ifExists: true).execute(db)
        }
      }
      try metadatabase.erase()
      try migrate(metadatabase: metadatabase)
    }

    /// Deletes synchronized data locally on device and restarts the sync engine.
    ///
    /// This method is called automatically by the sync engine when it detects the device's iCloud
    /// account has logged out or changed. To customize this behavior, provide a
    /// ``SyncEngineDelegate`` to the sync engine and implement
    /// ``SyncEngineDelegate/syncEngine(_:accountChanged:)``.
    ///
    /// > Important: It is only appropriate to call this method when the device's iCloud account
    /// > logs out or changes.
    ///
    /// > Warning: If the clear fails, this method **throws** and the sync engine is deliberately
    /// > left **stopped** (MANGO PATCH 5). The failed write is rolled back — so every row survives
    /// > and the sync triggers are gone, which is why a running engine would silently track
    /// > nothing — while the metadatabase erase that precedes it stands. Once the cause of the
    /// > failure is fixed, calling this method again recovers in-process: the teardown's trigger
    /// > drops are idempotent (MANGO PATCH 16), so the retry reaches the clear and re-installs
    /// > the triggers. No relaunch required.
    ///
    /// - Throws: Any error raised while clearing the synchronized tables or re-installing the
    ///   sync triggers. Upstream reported these as issues and returned normally; this fork
    ///   propagates them so a caller cannot mistake a failed clear for a successful one.
    public func deleteLocalData() async throws {
      stop()
      try tearDownSyncEngine()
      // MANGO PATCH 5 — a failed clear must THROW, never report-and-continue.
      //
      // Upstream wraps this write in `withErrorReporting` (outer) and each per-table delete in its
      // own `withErrorReporting` (inner), so every failure is swallowed into a reported issue and
      // the method returns as if it succeeded. Worse, the write's final statement is
      // `setUpSyncEngine(writableDB:)`, whose throw rolls back the WHOLE transaction — every
      // delete undone — while `tearDownSyncEngine()`'s metadatabase erase (a prior,
      // non-transactional step) stands. Field shape: a "successful" reset that erased the sync
      // metadata and left every user row in place (MonteSprout incident
      // `2026-07-20-resetfresh-left-local-data-cross-env`; repro: `DeleteLocalDataFailureTests`).
      //
      // The engine is deliberately NOT restarted on failure: after the rollback the sync triggers
      // are gone, so a running engine would silently track nothing — stopped is the honest state.
      // The library's own account-change call site already wraps this call in
      // `withErrorReporting`, so the automatic sign-out path keeps upstream's report-only behavior.
      try await userDatabase.write { db in
        for table in tables {
          func open<T>(_: some SynchronizableTable<T>) throws {
            try T.delete().execute(db)
          }
          try open(table)
        }
        try setUpSyncEngine(writableDB: db)
      }
      try await start()
    }

    @DatabaseFunction(
      "sqlitedata_icloud_didUpdate",
      as: ((
        String,
        String,
        String,
        String,
        String,
        [String]?.JSONRepresentation
      ) -> Void).self
    )
    func didUpdate(
      recordName: String,
      zoneName: String,
      ownerName: String,
      oldZoneName: String,
      oldOwnerName: String,
      descendantRecordNames: [String]?
    ) {
      var oldChanges: [CKSyncEngine.PendingRecordZoneChange] = []
      var newChanges: [CKSyncEngine.PendingRecordZoneChange] = []

      let oldZoneID = CKRecordZone.ID(zoneName: oldZoneName, ownerName: oldOwnerName)
      let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)

      if oldZoneID != zoneID {
        oldChanges.append(.deleteRecord(CKRecord.ID(recordName: recordName, zoneID: oldZoneID)))
        for descendantRecordName in descendantRecordNames ?? [] {
          oldChanges.append(
            .deleteRecord(CKRecord.ID(recordName: descendantRecordName, zoneID: oldZoneID))
          )
        }
        newChanges.append(.saveRecord(CKRecord.ID(recordName: recordName, zoneID: zoneID)))
        for descendantRecordName in descendantRecordNames ?? [] {
          newChanges.append(
            .saveRecord(CKRecord.ID(recordName: descendantRecordName, zoneID: zoneID))
          )
        }
      } else {
        newChanges.append(
          .saveRecord(CKRecord.ID(recordName: recordName, zoneID: zoneID))
        )
      }

      // MANGO 5.3b — persist ALWAYS, not only while stopped (see
      // `persistPendingRecordZoneChanges`). Still a Task: the trigger cannot write re-entrantly
      // from inside the user's transaction (upstream's own TODO), so the write is asynchronous —
      // a crash between the user write and this landing degrades to today's behavior, never worse.
      // TODO(upstream): Perform this work in a trigger instead of a task.
      Task { [changes = oldChanges + newChanges] in
        await persistPendingRecordZoneChanges(changes)
      }
      guard isRunning else { return }
      let oldSyncEngine = self.syncEngines.withValue {
        oldZoneID.ownerName == CKCurrentUserDefaultName ? $0.private : $0.shared
      }
      let syncEngine = self.syncEngines.withValue {
        zoneID.ownerName == CKCurrentUserDefaultName ? $0.private : $0.shared
      }
      oldSyncEngine?.state.add(pendingRecordZoneChanges: oldChanges)
      syncEngine?.state.add(pendingRecordZoneChanges: newChanges)
    }

    @DatabaseFunction(
      "sqlitedata_icloud_didDelete",
      as: ((String, CKRecord?.SystemFieldsRepresentation, CKShare?.SystemFieldsRepresentation)
        -> Void).self
    )
    func didDelete(recordName: String, record: CKRecord?, share: CKShare?) {
      let zoneID = record?.recordID.zoneID ?? defaultZone.zoneID
      var changes: [CKSyncEngine.PendingRecordZoneChange] = [
        .deleteRecord(
          CKRecord.ID(
            recordName: recordName,
            zoneID: zoneID
          )
        )
      ]
      if let share {
        changes.append(.deleteRecord(share.recordID))
      }
      // MANGO 5.3b — persist ALWAYS (same shape as `didUpdate` above).
      Task { [changes] in
        await persistPendingRecordZoneChanges(changes)
      }
      guard isRunning else { return }

      let syncEngine = self.syncEngines.withValue {
        zoneID.ownerName == CKCurrentUserDefaultName ? $0.private : $0.shared
      }
      syncEngine?.state.add(pendingRecordZoneChanges: changes)
    }

    package func acceptShare(metadata: ShareMetadata) async throws {
      guard let rootRecordID = metadata.hierarchicalRootRecordID
      else {
        reportIssue("Attempting to share without root record information.")
        return
      }
      let container = type(of: container).createContainer(identifier: metadata.containerIdentifier)
      _ = try await container.accept(metadata)
      try await syncEngines.shared?.fetchChanges(
        CKSyncEngine.FetchChangesOptions(
          scope: .zoneIDs([rootRecordID.zoneID]),
          operationGroup: nil
        )
      )
    }

    /// Whether or not the ``SyncEngine`` is currently writing changes to the database.
    ///
    /// See <doc:CloudKitSync#Updating-triggers-to-be-compatible-with-synchronization> for more info.
    @DatabaseFunction("sqlitedata_icloud_syncEngineIsSynchronizingChanges")
    public static var isSynchronizing: Bool {
      if _isCreatingTemporaryTrigger {
        reportIssue(
          """
          Invoked 'SyncEngine.isSynchronizing' at trigger creation, which is unexpected. Use \
          'SyncEngine.$isSynchronizing' to invoke at trigger execution, instead.
          """
        )
      }
      return _isSynchronizingChanges
    }

    @available(*, deprecated, message: "Use 'SyncEngine.$isSynchronizing', instead.")
    public static func isSynchronizingChanges() -> some QueryExpression<Bool> {
      $isSynchronizing
    }

    private var sendingChangesCount: Int {
      get {
        observationRegistrar.access(self, keyPath: \.isSendingChanges)
        return activityCounts.withValue(\.sendingChangesCount)
      }
      set {
        observationRegistrar.withMutation(of: self, keyPath: \.isSendingChanges) {
          activityCounts.withValue { $0.sendingChangesCount = newValue }
        }
      }
    }
    private var fetchingChangesCount: Int {
      get {
        observationRegistrar.access(self, keyPath: \.isFetchingChanges)
        return activityCounts.withValue(\.fetchingChangesCount)
      }
      set {
        observationRegistrar.withMutation(of: self, keyPath: \.isFetchingChanges) {
          activityCounts.withValue { $0.fetchingChangesCount = newValue }
        }
      }
    }
  }

  extension PrimaryKeyedTable {
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    fileprivate static func createTriggers(
      foreignKeysByTableName: [String: [ForeignKey]],
      tablesByName: [String: any SynchronizableTable],
      defaultZone: CKRecordZone,
      privateTables: [any SynchronizableTable],
      db: Database
    ) throws {
      let parentForeignKey =
        foreignKeysByTableName[tableName]?.count == 1
        ? foreignKeysByTableName[tableName]?.first
        : nil

      for trigger in metadataTriggers(
        parentForeignKey: parentForeignKey,
        defaultZone: defaultZone,
        privateTables: privateTables
      ) {
        try trigger.execute(db)
      }
    }

    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    fileprivate static func dropTriggers(
      defaultZone: CKRecordZone,
      privateTables: [any SynchronizableTable],
      db: Database
    ) throws {
      for trigger in metadataTriggers(
        parentForeignKey: nil,
        defaultZone: defaultZone,
        privateTables: privateTables
      )
      .reversed() {
        // MANGO PATCH 16 — see `tearDownSyncEngine()`: the per-table half of the same idempotent
        // drop. This is the loop the retry actually died in (`no such trigger:
        // sqlitedata_icloud_after_primary_key_change_on_…`).
        try trigger.drop(ifExists: true).execute(db)
      }
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine: CKSyncEngineDelegate {
    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
      guard let event = Event(event)
      else {
        reportIssue("Unrecognized event received: \(event)")
        return
      }
      await handleEvent(event, syncEngine: syncEngine)
    }

    package func handleEvent(_ event: Event, syncEngine: any SyncEngineProtocol) async {
      #if DEBUG
        logger.log(event, syncEngine: syncEngine)
      #endif

      switch event {
      case .accountChange(let changeType):
        await handleAccountChange(changeType: changeType, syncEngine: syncEngine)
      case .stateUpdate(let stateSerialization):
        await handleStateUpdate(stateSerialization: stateSerialization, syncEngine: syncEngine)
      case .fetchedDatabaseChanges(let modifications, let deletions):
        await handleFetchedDatabaseChanges(
          modifications: modifications,
          deletions: deletions,
          syncEngine: syncEngine
        )
      case .sentDatabaseChanges:
        break
      case .fetchedRecordZoneChanges(let modifications, let deletions):
        await handleFetchedRecordZoneChanges(
          modifications: modifications,
          deletions: deletions,
          syncEngine: syncEngine
        )
      case .sentRecordZoneChanges(
        let savedRecords,
        let failedRecordSaves,
        let deletedRecordIDs,
        let failedRecordDeletes
      ):
        await handleSentRecordZoneChanges(
          savedRecords: savedRecords,
          failedRecordSaves: failedRecordSaves,
          deletedRecordIDs: deletedRecordIDs,
          failedRecordDeletes: failedRecordDeletes,
          syncEngine: syncEngine
        )

      case .willFetchRecordZoneChanges:
        await MainActor.run {
          fetchingChangesCount += 1
        }
      case .didFetchRecordZoneChanges:
        await MainActor.run {
          fetchingChangesCount -= 1
        }

      case .willFetchChanges:
        await MainActor.run {
          fetchingChangesCount += 1
        }
      case .didFetchChanges:
        await MainActor.run {
          fetchingChangesCount -= 1
        }

      case .willSendChanges:
        await MainActor.run {
          sendingChangesCount += 1
        }
      case .didSendChanges:
        await MainActor.run {
          sendingChangesCount -= 1
        }

      @unknown default:
        break
      }
    }

    public func nextRecordZoneChangeBatch(
      _ context: CKSyncEngine.SendChangesContext,
      syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
      await nextRecordZoneChangeBatch(
        reason: context.reason,
        options: context.options,
        syncEngine: syncEngine
      )
    }

    package func nextRecordZoneChangeBatch(
      reason: CKSyncEngine.SyncReason = .scheduled,
      options: CKSyncEngine.SendChangesOptions = CKSyncEngine.SendChangesOptions(scope: .all),
      syncEngine: any SyncEngineProtocol
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
      var changes = await pendingRecordZoneChanges(options: options, syncEngine: syncEngine)
      guard !changes.isEmpty
      else { return nil }

      changes.sort { lhs, rhs in
        switch (lhs, rhs) {
        case (.saveRecord(let lhs), .saveRecord(let rhs)):
          return topologicallyAscending(
            lhsTableName: lhs.tableName,
            rhsTableName: rhs.tableName,
            rootFirst: true
          )
        case (.deleteRecord(let lhs), .deleteRecord(let rhs)):
          return topologicallyAscending(
            lhsTableName: lhs.tableName,
            rhsTableName: rhs.tableName,
            rootFirst: false
          )
        case (.saveRecord, .deleteRecord):
          return false
        case (.deleteRecord, .saveRecord):
          return true
        default:
          return false
        }
      }

      #if DEBUG
        let state = LockIsolated(NextRecordZoneChangeBatchLoggingState())
        defer {
          let state = state.withValue(\.self)
          if let tabularDescription = state.tabularDescription {
            logger.debug(
              """
              SQLiteData (\(syncEngine.database.databaseScope.label).db) \
              nextRecordZoneChangeBatch: \(reason)
                \(tabularDescription)
              """
            )
          }
        }
      #endif

      let batch = await syncEngine.recordZoneChangeBatch(pendingChanges: changes) { recordID in
        // MANGO PATCH 8 — a failed READ is not a deletion. Upstream ran this read through
        // `withErrorReporting(…) ?? nil` and then dropped the pending change on `nil`, which is
        // reached by BOTH "the read threw" and "there is no such row". That conflation is the
        // amplifier that turned the 1.0(12) decode bug into six days of silent, unrecoverable
        // upload loss (MANGO-PATCHES § 8): the record left the queue permanently and no retry ever
        // touched it again. Park a read failure instead — return `nil` for this batch WITHOUT
        // removing the pending change from the engine's state or the durable ledger, so the next
        // send (or, via the ledger, the next launch) tries again. Only a genuinely absent metadata
        // row still leaves the queue.
        //
        // Written as an explicit `do`/`catch` on purpose: `withErrorReporting`'s optional-returning
        // overload FLATTENS `R??` to `R?` all by itself, so no amount of unwrapping at the call site
        // can recover the distinction — the failure has to be caught here.
        let metadataRow: (SyncMetadata, CKRecord?)?
        do {
          metadataRow = try await metadatabase.read { db in
            try SyncMetadata
              .find(recordID)
              .select { ($0, $0._lastKnownServerRecordAllFields) }
              .fetchOne(db)
          }
        } catch {
          // Matches `withErrorReporting`'s contract: report anything but a cancellation, and in
          // both cases park rather than drop.
          if !(error is CancellationError) {
            reportIssue(error, .sqliteDataCloudKitFailure)
          }
          #if DEBUG
            state.withValue {
              $0.events.append("⚠️ Metadata read failed (parked)")
              $0.recordTypes.append("")
              $0.recordNames.append(recordID.recordName)
            }
          #endif
          return nil
        }
        guard let (metadata, allFields) = metadataRow
        else {
          syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
          // MANGO 5.3b — a drop-forever leaves the queue AND the ledger, or the start drain
          // resurrects it every launch.
          await clearPersistedPendingRecordZoneChanges([.saveRecord(recordID)])
          return nil
        }

        var missingTable: CKRecord.ID?
        var missingRecord: CKRecord.ID?
        var sentRecord: CKRecord.ID?
        #if DEBUG
          defer {
            state.withValue { [missingTable, missingRecord, sentRecord] in
              if let missingTable {
                $0.events.append("⚠️ Missing table")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(missingTable.recordName)
              }
              if let missingRecord {
                $0.events.append("⚠️ Missing record")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(missingRecord.recordName)
              }
              if let sentRecord {
                $0.events.append("➡️ Sending")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(sentRecord.recordName)
              }
            }
          }
        #endif

        guard let table = tablesByName[metadata.recordType]
        else {
          syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
          await clearPersistedPendingRecordZoneChanges([.saveRecord(recordID)])
          missingTable = recordID
          return nil
        }
        func open<T>(_: some SynchronizableTable<T>) async -> CKRecord? {
          // MANGO PATCH 8 — the same conflation, one read later: the user-table row. A throw here is
          // a corrupt row / schema mismatch / lock timeout, not a deletion, so it parks exactly like
          // the metadata read above; only a row that is really gone leaves the queue.
          // NB: Fake 'sending' result.
          nonisolated(unsafe) var result: T.QueryOutput?
          do {
            try await userDatabase.read { db in
              result =
                try T
                .unscoped
                .where {
                  #sql("\($0.primaryKey) = \(bind: metadata.recordPrimaryKey)")
                }
                .fetchOne(db)
            }
          } catch {
            if !(error is CancellationError) {
              reportIssue(error, .sqliteDataCloudKitFailure)
            }
            #if DEBUG
              state.withValue {
                $0.events.append("⚠️ Record read failed (parked)")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(recordID.recordName)
              }
            #endif
            return nil
          }
          guard let row = result
          else {
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            await clearPersistedPendingRecordZoneChanges([.saveRecord(recordID)])
            missingRecord = recordID
            return nil
          }

          let record =
            allFields
            ?? CKRecord(
              recordType: metadata.recordType,
              recordID: recordID
            )
          if let parentRecordName = metadata.parentRecordName,
            !privateTables.contains(where: { $0.base.tableName == metadata.recordType })
          {
            record.parent = CKRecord.Reference(
              recordID: CKRecord.ID(
                recordName: parentRecordName,
                zoneID: recordID.zoneID
              ),
              action: .none
            )
          } else {
            record.parent = nil
          }

          record.update(
            with: T(queryOutput: row),
            userModificationTime: metadata.userModificationTime
          )
          // MANGO PATCH 21 — building a batch confirms nothing. See `isBatchBuild`.
          await refreshLastKnownServerRecord(record, isBatchBuild: true)
          sentRecord = recordID
          return record
        }
        return await open(table)
      }
      // MANGO PATCH 15 — write down the stamp each record in this batch is carrying, before it goes
      // out. This is the only moment it is knowable: the ack that comes back from real CloudKit has
      // no encrypted fields on it, so it cannot say which `userModificationTime` the server accepted,
      // and patch 7's F2 rule (never invent a stamp) rightly refuses to guess. Read off the batch
      // rather than accumulated inside the provider closure above, so only records that actually made
      // it into the batch are recorded, in one write for the whole batch.
      if let batch {
        await recordSentUserModificationTimes(batch.recordsToSave)
        // MANGO PATCH 18 (F47) — and keep the records themselves, for the same reason and the same
        // window. See `sentRecords`.
        // Copies, not the batch's own instances: what is archived must be what went out, and nothing
        // downstream may edit it under us.
        sentRecords.withValue { sentRecords in
          for record in batch.recordsToSave {
            sentRecords[record.recordID] = (record.copy() as? CKRecord) ?? record
          }
        }
      }
      return batch
    }

    /// MANGO PATCH 15 — see ``SyncMetadata/sentUserModificationTime``.
    ///
    /// Records the stamp each outgoing record carries. Deliberately reads the stamp off the record
    /// itself rather than off the metadata row: the record is what is on the wire, and it can carry a
    /// stamp the metadata does not (`CKRecord.userModificationTime`'s setter takes a max). A record
    /// with no stamp at all records nothing — an absent stamp is unknown, never `-1` (patch 7's rule).
    private func recordSentUserModificationTimes(_ records: [CKRecord]) async {
      let sentStamps: [(recordID: CKRecord.ID, stamp: Int64)] = records.compactMap { record in
        guard record.encryptedValues[CKRecord.userModificationTimeKey] != nil
        else { return nil }
        return (record.recordID, record.userModificationTime)
      }
      guard !sentStamps.isEmpty
      else { return }
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          for (recordID, stamp) in sentStamps {
            try SyncMetadata
              .find(recordID)
              .update { $0.sentUserModificationTime = #bind(stamp) }
              .execute(db)
          }
        }
      }
    }

    /// MANGO PATCH 15 — the ack half of ``SyncMetadata/sentUserModificationTime``.
    ///
    /// A successful save ack means the server now holds a record carrying the stamp this device sent,
    /// so that stamp — and only that stamp — becomes the mirror. `max` rather than a plain assignment:
    /// the mirror must never move backwards, because a fetch landing in the same window can already
    /// have put a *newer* server copy's stamp there. A further local edit inside the window bumps
    /// `userModificationTime` and not the sent stamp, so such a row keeps reading as unsent, which is
    /// the truth — its newest bytes are not on the server.
    private func levelMirrorsFromSentStamps(of recordIDs: [CKRecord.ID]) async {
      guard !recordIDs.isEmpty
      else { return }
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          try SyncMetadata
            .findAll(recordIDs)
            .update {
              $0.serverUserModificationTime = #sql(
                """
                coalesce(\
                max(\($0.serverUserModificationTime), \($0.sentUserModificationTime)), \
                \($0.sentUserModificationTime), \
                \($0.serverUserModificationTime)\
                )
                """
              )
              $0.sentUserModificationTime = #bind(nil)
            }
            .execute(db)
        }
      }
    }

    /// MANGO PATCH 15 — the failure half. A refused save settles its batch just as an ack does: the
    /// stamp it was carrying never reached the server, so it must not survive to be moved into the
    /// mirror by some later ack. (The next batch build overwrites it anyway; keeping the column's
    /// meaning — "a record carrying this is in flight" — literally true is what makes that safe.)
    private func clearSentUserModificationTimes(of recordIDs: [CKRecord.ID]) async {
      guard !recordIDs.isEmpty
      else { return }
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          try SyncMetadata
            .findAll(recordIDs)
            .update { $0.sentUserModificationTime = #bind(nil) }
            .execute(db)
        }
      }
    }

    private func pendingRecordZoneChanges(
      options: CKSyncEngine.SendChangesOptions,
      syncEngine: any SyncEngineProtocol
    ) async -> [CKSyncEngine.PendingRecordZoneChange] {
      var changes = syncEngine.state.pendingRecordZoneChanges.filter(options.scope.contains)
      guard !changes.isEmpty
      else { return [] }

      let deletedRecordIDs: [CKRecord.ID] = changes.compactMap {
        switch $0 {
        case .saveRecord(_):
          return nil
        case .deleteRecord(let recordID):
          return recordID
        @unknown default:
          return nil
        }
      }

      if syncEngine.database.databaseScope == .shared {
        let (sharesToDelete, recordsWithRoot):
          ([CKShare?], [(lastKnownServerRecord: CKRecord?, rootLastKnownServerRecord: CKRecord?)]) =
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              guard !deletedRecordIDs.isEmpty
              else { return ([], []) }

              return try await metadatabase.read { db in
                let sharesToDelete =
                  try SyncMetadata
                  .findAll(deletedRecordIDs)
                  .where(\.isShared)
                  .select(\.share)
                  .fetchAll(db)

                let recordsWithRoot =
                  try With {
                    SyncMetadata
                      .findAll(deletedRecordIDs)
                      .where { $0.parentRecordName.is(nil) }
                      .select {
                        RecordWithRoot.Columns(
                          parentRecordName: $0.parentRecordName,
                          recordName: $0.recordName,
                          lastKnownServerRecord: $0.lastKnownServerRecord,
                          rootRecordName: $0.recordName,
                          rootLastKnownServerRecord: $0.lastKnownServerRecord
                        )
                      }
                      .union(
                        all: true,
                        SyncMetadata
                          .join(RecordWithRoot.all) { $1.recordName.is($0.parentRecordName) }
                          .select { metadata, tree in
                            RecordWithRoot.Columns(
                              parentRecordName: metadata.parentRecordName,
                              recordName: metadata.recordName,
                              lastKnownServerRecord: metadata.lastKnownServerRecord,
                              rootRecordName: tree.rootRecordName,
                              rootLastKnownServerRecord: tree.rootLastKnownServerRecord
                            )
                          }
                      )
                  } query: {
                    RecordWithRoot
                      .select { ($0.lastKnownServerRecord, $0.rootLastKnownServerRecord) }
                  }
                  .fetchAll(db)

                return (sharesToDelete, recordsWithRoot)
              }
            }
            ?? ([], [])

        let shareRecordIDsToDelete = sharesToDelete.compactMap(\.?.recordID)

        for recordWithRoot in recordsWithRoot {
          guard
            let lastKnownServerRecord = recordWithRoot.lastKnownServerRecord,
            let rootLastKnownServerRecord = recordWithRoot.rootLastKnownServerRecord
          else { continue }
          guard let rootShareRecordID = rootLastKnownServerRecord.share?.recordID
          else { continue }
          guard shareRecordIDsToDelete.contains(rootShareRecordID)
          else { continue }
          changes.removeAll(where: { $0 == .deleteRecord(lastKnownServerRecord.recordID) })
          syncEngine.state.remove(
            pendingRecordZoneChanges: [.deleteRecord(lastKnownServerRecord.recordID)]
          )
        }
      }

      await withErrorReporting(.sqliteDataCloudKitFailure) {
        guard !deletedRecordIDs.isEmpty
        else { return }
        try await userDatabase.write { db in
          try SyncMetadata
            .findAll(deletedRecordIDs)
            .delete()
            .execute(db)
        }
      }

      return changes
    }

    package func handleAccountChange(
      changeType: CKSyncEngine.Event.AccountChange.ChangeType,
      syncEngine: any SyncEngineProtocol
    ) async {
      guard syncEngine === syncEngines.private
      else { return }

      switch changeType {
      case .signIn:
        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(defaultZone)])
        await withErrorReporting {
          try await enqueueUnknownRecordsForCloudKit()
        }
        await delegate?.syncEngine(self, accountChanged: changeType)
      case .signOut, .switchAccounts:
        guard let delegate
        else {
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await deleteLocalData()
          }
          return
        }
        await delegate.syncEngine(self, accountChanged: changeType)

      @unknown default:
        break
      }
    }

    package func handleStateUpdate(
      stateSerialization: CKSyncEngine.State.Serialization,
      syncEngine: any SyncEngineProtocol
    ) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          try StateSerialization.upsert {
            StateSerialization.Draft(
              scope: syncEngine.database.databaseScope,
              data: stateSerialization
            )
          }
          .execute(db)
        }
      }
    }

    package func handleFetchedDatabaseChanges(
      modifications: [CKRecordZone.ID],
      deletions: [(zoneID: CKRecordZone.ID, reason: CKDatabase.DatabaseChange.Deletion.Reason)],
      syncEngine: any SyncEngineProtocol
    ) async {
      // MANGO patch 12 — a zone deletion/purge is about to hard-delete every local row in the
      // zone with no other signal; notify the delegate first, while the rows are still
      // readable (revocation UX on a shared zone is impossible without this). The hook
      // observes only — the purge below runs regardless. `.encryptedDataReset` re-uploads
      // rather than deletes and does not notify.
      if let delegate {
        for (zoneID, reason) in deletions {
          switch reason {
          case .deleted, .purged:
            await delegate.syncEngine(
              self,
              willDeleteRecordsInZone: zoneID,
              scope: syncEngine.database.databaseScope,
              reason: reason
            )
          case .encryptedDataReset:
            break
          @unknown default:
            break
          }
        }
      }
      let defaultZoneDeleted =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var defaultZoneDeleted = false
            for (zoneID, reason) in deletions {
              switch reason {
              case .deleted, .purged:
                try deleteRecords(in: zoneID, db: db)
                if zoneID == self.defaultZone.zoneID {
                  defaultZoneDeleted = true
                }
              case .encryptedDataReset:
                try uploadRecords(in: zoneID, db: db)
              @unknown default:
                reportIssue("Unknown deletion reason: \(reason)")
              }
            }
            return defaultZoneDeleted
          }
        }
        ?? false
      if defaultZoneDeleted {
        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(self.defaultZone)])
      }
      @Sendable
      func deleteRecords(in zoneID: CKRecordZone.ID, db: Database) throws {
        let recordTypes = Dictionary(
          grouping:
            try SyncMetadata
            .where { $0.zoneName.eq(zoneID.zoneName) && $0.ownerName.eq(zoneID.ownerName) }
            .select { ($0.recordType, $0.recordPrimaryKey) }
            .fetchAll(db),
          by: \.0
        )
        .mapValues {
          $0.map(\.1)
        }
        for (recordType, primaryKeys) in recordTypes {
          guard let table = tablesByName[recordType]
          else { continue }
          func open<T: PrimaryKeyedTable>(_: some SynchronizableTable<T>) {
            withErrorReporting(.sqliteDataCloudKitFailure) {
              try T.unscoped.where { #sql("\($0.primaryKey)").in(primaryKeys) }.delete().execute(db)
            }
          }
          open(table)
        }
      }
      @Sendable
      func uploadRecords(in zoneID: CKRecordZone.ID, db: Database) throws {
        let recordTypes = Set(
          try SyncMetadata
            .where(\.hasLastKnownServerRecord)
            .select(\.lastKnownServerRecord)
            .fetchAll(db)
            .compactMap { $0?.recordID.zoneID == zoneID ? $0?.recordType : nil }
        )
        var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        for recordType in recordTypes {
          guard let table = tablesByName[recordType]
          else { continue }
          func open<T>(_: some SynchronizableTable<T>) {
            withErrorReporting(.sqliteDataCloudKitFailure) {
              pendingRecordZoneChanges.append(
                contentsOf: try T.unscoped.select(\._recordName).fetchAll(db).map {
                  .saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
                }
              )
            }
          }
          open(table)
        }
        syncEngine.state.add(pendingRecordZoneChanges: pendingRecordZoneChanges)
      }
    }

    package func handleFetchedRecordZoneChanges(
      modifications: [CKRecord] = [],
      deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)] = [],
      syncEngine: any SyncEngineProtocol
    ) async {
      // MANGO patch 13 — a revoked participant is told by RECORD deletions, not a zone deletion,
      // so patch 12's pre-purge hook never fires for the case it was built for. Notify here too,
      // before anything below deletes a row. See `notifyRevokedShareTeardown`.
      await notifyRevokedShareTeardown(deletions: deletions, syncEngine: syncEngine)
      let deletedRecordIDsByRecordType = OrderedDictionary(
        grouping: deletions.sorted { lhs, rhs in
          topologicallyAscending(
            lhsTableName: lhs.recordType,
            rhsTableName: rhs.recordType,
            rootFirst: false
          )
        },
        by: \.recordType
      )
      .mapValues { $0.map(\.recordID) }
      for (recordType, recordIDs) in deletedRecordIDsByRecordType {
        if let table = tablesByName[recordType] {
          func open<T>(_: some SynchronizableTable<T>) async {
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              try await userDatabase.write { db in
                try T
                  .unscoped
                  .where {
                    #sql("\($0.primaryKey)").in(
                      SyncMetadata.findAll(recordIDs)
                        .select(\.recordPrimaryKey)
                    )
                  }
                  .delete()
                  .execute(db)

                try UnsyncedRecordID
                  .findAll(recordIDs)
                  .delete()
                  .execute(db)
              }
            }
          }
          await open(table)
        } else if recordType == CKRecord.SystemType.share {
          for shareRecordID in recordIDs {
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              try await deleteShare(shareRecordID: shareRecordID)
            }
          }
        } else {
          // NB: Deleting a record from a table we do not currently recognize.
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await userDatabase.write { db in
              try SyncMetadata
                .findAll(recordIDs)
                .delete()
                .execute(db)
            }
          }
        }
      }

      let unsyncedRecords =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          var unsyncedRecordIDs = try await userDatabase.write { db in
            Set(
              try UnsyncedRecordID.all
                .fetchAll(db)
                .map(CKRecord.ID.init(unsyncedRecordID:))
            )
          }
          let modificationRecordIDs = Set(modifications.map(\.recordID))
          // MANGO PATCH 22 — a share's park is removed only by a successful cache (or the drain's
          // `.unknownItem` answer below), never by the share merely arriving: its cache can fail
          // again.
          let unsyncedRecordIDsToDelete = Set(
            modifications.filter { !($0 is CKShare) }.map(\.recordID)
          )
          .intersection(unsyncedRecordIDs)
          unsyncedRecordIDs.subtract(modificationRecordIDs)
          if !unsyncedRecordIDsToDelete.isEmpty {
            try await userDatabase.write { db in
              try UnsyncedRecordID
                .findAll(unsyncedRecordIDsToDelete)
                .delete()
                .execute(db)
            }
          }
          let batchSize = 150
          let orderedUnsyncedRecordIDs = unsyncedRecordIDs.sorted {
            topologicallyAscending(
              lhsTableName: $0.tableName,
              rhsTableName: $1.tableName,
              rootFirst: true
            )
          }
          // MANGO PATCH 25 — each parked ID is fetched from its OWN database
          // (`container.database(for:)`, by zone owner — patch 11's router), never from the
          // database of whichever engine is handling this event. The park table holds both
          // scopes; a shared-zone ID asked of the private database could answer `.unknownItem`
          // (both zones carry the same name, only the owner differs), and that answer deletes the
          // park for good below (A-F6). Grouping keeps the topological order within each group.
          let recordIDsByOwnedZone = Dictionary(
            grouping: orderedUnsyncedRecordIDs,
            by: { $0.zoneID.ownerName == CKCurrentUserDefaultName }
          )
          var unsyncedRecords: [CKRecord] = []
          for isOwnedZone in [true, false] {
            guard
              let recordIDs = recordIDsByOwnedZone[isOwnedZone],
              let firstRecordID = recordIDs.first
            else { continue }
            let database = container.database(for: firstRecordID)
            for start in stride(from: 0, to: recordIDs.count, by: batchSize) {
              let recordIDsBatch =
                recordIDs
                .dropFirst(start)
                .prefix(batchSize)
              let results = try await database.records(for: Array(recordIDsBatch))
              for (recordID, result) in results {
                switch result {
                case .success(let record):
                  unsyncedRecords.append(record)
                case .failure(let error as CKError) where error.code == .unknownItem:
                  try await userDatabase.write { db in
                    try UnsyncedRecordID.find(recordID).delete().execute(db)
                  }
                case .failure:
                  continue
                }
              }
            }
          }
          return unsyncedRecords
        }
        ?? [CKRecord]()

      let modifications = (modifications + unsyncedRecords).sorted { lhs, rhs in
        topologicallyAscending(
          lhsTableName: lhs.recordType,
          rhsTableName: rhs.recordType,
          rootFirst: true
        )
      }

      enum ShareOrReference {
        case share(CKShare)
        case reference(CKShare.Reference)
      }
      let shares: [ShareOrReference] =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var shares: [ShareOrReference] = []
            for record in modifications {
              if let share = record as? CKShare {
                shares.append(.share(share))
              } else {
                upsertFromServerRecord(record, db: db)
                if let shareReference = record.share {
                  shares.append(.reference(shareReference))
                }
              }
            }
            return shares
          }
        }
        ?? []

      await withTaskGroup(of: Void.self) { group in
        for share in shares {
          group.addTask {
            switch share {
            case .share(let share):
              await withErrorReporting(.sqliteDataCloudKitFailure) {
                try await self.cacheShare(share)
              }
            case .reference(let shareReference):
              let record: CKRecord
              do {
                record = try await syncEngine.database.record(for: shareReference.recordID)
              } catch let error as CKError where error.code == .unknownItem {
                return
              } catch {
                // MANGO PATCH 22 — a failed share fetch is parked; the drain re-fetches it.
                await self.parkShare(shareReference.recordID)
                return
              }
              guard let share = record as? CKShare
              else { return }
              await withErrorReporting(.sqliteDataCloudKitFailure) {
                try await self.cacheShare(share)
              }
            }
          }
        }
      }
    }

    // MANGO PATCH 13 — a revoked participant's zone is not deleted; its records are.
    //
    // Patch 12 hangs the only revocation signal a consumer gets off `handleFetchedDatabaseChanges`,
    // on the assumption that losing access to someone else's record arrives as a zone
    // deletion/purge. On real CloudKit it does not: the zone belongs to the owner and stays, and
    // what lands on the participant's *shared* engine is a pair of ordinary record deletions — the
    // hierarchy's root record and its `cloudkit.share` — inside a zone reported as merely
    // *modified*. So the hook never fired, the root row was hard-deleted (and a consumer schema's
    // `ON DELETE CASCADE` took the whole room with it) with no event of any kind, and the notice a
    // teacher should have seen could not be minted. Measured on hardware, three revocations in a
    // row, MonteSprout Phase 55.2 finding F13.
    //
    // It reports **root record IDs**, not a zone, and that is the whole design decision. One owner
    // zone holds every hierarchy that owner shares out of it, so a participant given two records
    // from the same zone sees them in ONE shared zone — and losing one says nothing about the
    // other. A zone-granular notice here would tell a consumer to sweep the record it still has:
    // announce a loss that did not happen, and delete the local rows it hangs off that record.
    // Hence patch 13's own delegate method (`willDeleteSharedRootRecords:inZone:`, additive and
    // default-implemented like patch 12's) rather than a reuse of the zone hook.
    //
    // Two more things it is deliberately careful about:
    //
    //   - **Only `.shared`.** The same pair of deletions reaches the *owner's* private engine when
    //     she stops sharing, where it means the opposite; and an ordinary record deletion in her own
    //     zone is a delete-from-another-device.
    //   - **Both halves of the pair, because CloudKit may split it across fetch batches.** A share
    //     record's deletion names its root through the share cached against that root's metadata;
    //     a root record's deletion is recognised by the same cached share. If only the root arrives,
    //     the notice must be minted then — by the time the share's own deletion turns up the record
    //     and everything readable about it are already gone.
    //
    // Observe-only, like patch 12: the deletions below run regardless. Fired once per zone, ahead
    // of any local delete, while the rows are still readable — which is the whole value of it, and
    // what the consumer's own ordering alarm (MonteSprout 54.12) checks from the other side.
    private func notifyRevokedShareTeardown(
      deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)],
      syncEngine: any SyncEngineProtocol
    ) async {
      guard
        let delegate,
        syncEngine.database.databaseScope == .shared,
        !deletions.isEmpty
      else { return }

      // Every hierarchy this device holds a share for. The share is an archived blob, so the match
      // is made in Swift rather than SQL — the same reason `deleteShare` reads it this way — and
      // the set is one row per shared record, not per row in the zone.
      let sharedRoots =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await metadatabase.read { db in
            try SyncMetadata
              .where(\.isShared)
              .select { ($0.share, $0.recordName, $0.zoneName, $0.ownerName) }
              .fetchAll(db)
          }
        } ?? []
      guard !sharedRoots.isEmpty else { return }

      let deletedRecordIDs = Set(deletions.map(\.recordID))
      var rootsByZone: [CKRecordZone.ID: [CKRecord.ID]] = [:]
      var zoneOrder: [CKRecordZone.ID] = []
      for (share, recordName, zoneName, ownerName) in sharedRoots {
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
        let rootRecordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
        // Either half identifies the same teardown: the root going, or its share going.
        guard
          deletedRecordIDs.contains(rootRecordID)
            || share.map({ deletedRecordIDs.contains($0.recordID) }) == true
        else { continue }
        if rootsByZone[zoneID] == nil { zoneOrder.append(zoneID) }
        rootsByZone[zoneID, default: []].append(rootRecordID)
      }

      for zoneID in zoneOrder {
        await delegate.syncEngine(
          self,
          willDeleteSharedRootRecords: rootsByZone[zoneID] ?? [],
          inZone: zoneID
        )
      }
    }

    private func topologicallyAscending(
      lhsTableName: String?,
      rhsTableName: String?,
      rootFirst: Bool
    ) -> Bool {
      switch (lhsTableName, rhsTableName) {
      case (nil, nil), (nil, _):
        return false
      case (_, nil):
        return true
      case (.some(let lhs), .some(let rhs)):
        let lhsIndex = tablesByOrder[lhs] ?? (rootFirst ? .max : .min)
        let rhsIndex = tablesByOrder[rhs] ?? (rootFirst ? .max : .min)
        guard lhsIndex != rhsIndex
        else {
          return lhs < rhs
        }
        return rootFirst ? lhsIndex < rhsIndex : lhsIndex > rhsIndex
      }
    }

    package func handleSentRecordZoneChanges(
      savedRecords: [CKRecord] = [],
      failedRecordSaves: [(record: CKRecord, error: CKError)] = [],
      deletedRecordIDs: [CKRecord.ID] = [],
      failedRecordDeletes: [CKRecord.ID: CKError] = [:],
      syncEngine: any SyncEngineProtocol
    ) async {
      for savedRecord in savedRecords {
        // MANGO PATCH 18 (F47) — a save ack only re-stamps the archive; it never replaces its values.
        // The values come from the record this device sent, falling back to the archive itself.
        await refreshLastKnownServerRecord(
          savedRecord,
          isSaveAcknowledgement: true,
          sentRecord: sentRecords.withValue { $0[savedRecord.recordID] }
        )
      }
      // MANGO PATCH 18 (F47) — settle the in-flight map on every outcome, ack or refusal, so it stays
      // bounded by what is genuinely on the wire.
      sentRecords.withValue { sentRecords in
        for recordID in savedRecords.map(\.recordID) + failedRecordSaves.map(\.record.recordID) {
          sentRecords[recordID] = nil
        }
      }
      // MANGO PATCH 15 — settle what this batch had in flight. The move runs AFTER the refresh above
      // deliberately: when an ack DOES carry its encrypted fields (the mocked container, and whatever
      // CloudKit chooses to echo) the record's own stamp is the better source and lands first; the
      // `max` here then leaves it alone. A refused save discards its stamp instead of moving it.
      await levelMirrorsFromSentStamps(of: savedRecords.map(\.recordID))
      await clearSentUserModificationTimes(of: failedRecordSaves.map(\.record.recordID))

      // MANGO 5.3b — every reported outcome, success or failure, RESOLVES its durable ledger rows;
      // the failure handlers below then re-enqueue through the ledger (see the persist at the end),
      // so "parked for retry" stays crash-durable while "dropped" stays dropped, matching upstream.
      var resolvedChanges: [CKSyncEngine.PendingRecordZoneChange] = []
      resolvedChanges.append(contentsOf: savedRecords.map { .saveRecord($0.recordID) })
      resolvedChanges.append(contentsOf: failedRecordSaves.map { .saveRecord($0.record.recordID) })
      resolvedChanges.append(contentsOf: deletedRecordIDs.map { .deleteRecord($0) })
      resolvedChanges.append(contentsOf: failedRecordDeletes.keys.map { .deleteRecord($0) })
      await clearPersistedPendingRecordZoneChanges(resolvedChanges)

      var newPendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
      var newPendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] = []
      let reEnqueuedDeletes = LockIsolated<[CKSyncEngine.PendingRecordZoneChange]>([])
      defer {
        syncEngine.state.add(pendingDatabaseChanges: newPendingDatabaseChanges)
        syncEngine.state.add(pendingRecordZoneChanges: newPendingRecordZoneChanges)
      }
      // MANGO PATCH 17 — the saves a full iCloud account refused are parked for retry (the case below),
      // and their reports are COLLAPSED: one per (zone, code) per send, naming the count. A batch of
      // 45 records refused at once, re-sent every `CKRetryAfter` window while the account stays full,
      // would otherwise be hundreds of identical events an hour from ONE phone (Sentry 7736897474 was
      // 45 in a second). The tally is keyed like the report is worded, so a second zone (a shared
      // room's) or a second collapsed code ever added reads as its own episode, never merged.
      var collapsedParkedSaves: OrderedDictionary<CollapsedParkKey, CollapsedParkTally> = [:]
      // MANGO PATCH 20 — the same collapse for the transient transport codes, which stay DROPPED (their
      // control flow is upstream's); a separate tally because the report is worded as a drop, not a park.
      var collapsedTransientDrops: OrderedDictionary<CollapsedParkKey, CollapsedParkTally> = [:]
      for (failedRecord, error) in failedRecordSaves {
        func clearServerRecord() async {
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await userDatabase.write { db in
              try SyncMetadata
                .find(failedRecord.recordID)
                .update { $0.setLastKnownServerRecord(nil) }
                .execute(db)
            }
          }
        }

        // MonteSprout fork (27.4d): the library abandons several failed *save* buckets with no retry
        // and no signal — a record that fails in one of them simply never reaches CloudKit, invisibly
        // (the field "the classroom never lands on her account" failure). Surface every such dropped
        // save to the issue reporter with its CKError, so the app's IssueReporting→Sentry bridge
        // (Phase 27.1c) NAMES the otherwise-unnamed error and the app can raise a "not syncing" state.
        // Diagnostic only — this does NOT change control flow, and it reports GENERICALLY (no
        // special-casing per code) so it catches whatever the tester's actual error turns out to be.
        func reportDroppedSave() {
          reportIssue(
            error,
            """
            sqlite-data sync: dropped a failed record save with no retry — \
            recordType=\(failedRecord.recordType) ckError=\(error.code) (\(error.code.rawValue))
            """
          )
        }

        // MonteSprout fork (41.1): the parked-for-retry twin of the report above. Deliberately
        // WORDED DIFFERENTLY so a host's telemetry can tell "this record was abandoned" from "this
        // record will be retried" — the two demand opposite responses from whoever reads the event.
        func reportParkedSave() {
          reportIssue(
            error,
            """
            sqlite-data sync: parked a failed record save for retry across an account transition — \
            recordType=\(failedRecord.recordType) ckError=\(error.code) (\(error.code.rawValue))
            """
          )
        }

        switch error.code {
        case .serverRecordChanged:
          guard let serverRecord = error.serverRecord else { continue }
          await upsertFromServerRecord(serverRecord)
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))

        case .zoneNotFound:
          let zone = CKRecordZone(zoneID: failedRecord.recordID.zoneID)
          newPendingDatabaseChanges.append(.saveZone(zone))
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          await clearServerRecord()

        case .unknownItem:
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          await clearServerRecord()

        case .serverRejectedRequest:
          reportDroppedSave()
          await clearServerRecord()

        case .referenceViolation:
          guard
            let recordPrimaryKey = failedRecord.recordID.recordPrimaryKey,
            let table = tablesByName[failedRecord.recordType],
            foreignKeysByTableName[table.base.tableName]?.count == 1,
            let foreignKey = foreignKeysByTableName[table.base.tableName]?.first
          else {
            continue
          }
          // MonteSprout fork (27.6c): a CASCADE parent-reference violation on a *save* means the
          // child's parent hasn't landed in the zone YET — not that the child should be destroyed.
          // Upstream local-DELETEs the child here, which surfaces as user rows that appear and then
          // vanish (a local-first data-loss bug). Instead, mirror the failed-*delete* handler below:
          // park the row as unsynced and re-enqueue its save so it lands once the parent syncs. The
          // non-destructive FK actions (setNull/setDefault) keep their upstream behavior.
          if foreignKey.onDelete == .cascade {
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              try await userDatabase.write { db in
                try UnsyncedRecordID.insert {
                  UnsyncedRecordID(recordID: failedRecord.recordID)
                } onConflictDoUpdate: { _ in
                }
                .execute(db)
              }
            }
            newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
            continue
          }
          func open<T>(_: some SynchronizableTable<T>) async throws {
            try await userDatabase.write { db in
              try $_isSynchronizingChanges.withValue(false) {
                switch foreignKey.onDelete {
                case .cascade:
                  // MonteSprout fork (27.6c): handled above (parked + re-enqueued, never deleted).
                  break
                case .restrict:
                  preconditionFailure(
                    "'RESTRICT' foreign key actions not supported for parent relationships."
                  )
                case .setDefault:
                  guard
                    let recordType = try RecordType.find(T.tableName).fetchOne(db),
                    let columnInfo = recordType.tableInfo.first(where: {
                      $0.name == foreignKey.from
                    })
                  else { return }
                  let defaultValue = columnInfo.defaultValue ?? "NULL"
                  try #sql(
                    """
                    UPDATE \(T.self)
                    SET \(quote: foreignKey.from, delimiter: .identifier) = (\(raw: defaultValue))
                    WHERE (\(T.primaryKey)) = (\(bind: recordPrimaryKey))
                    """
                  )
                  .execute(db)
                  break
                case .setNull:
                  try #sql(
                    """
                    UPDATE \(T.self)
                    SET \(quote: foreignKey.from, delimiter: .identifier) = NULL
                    WHERE (\(T.primaryKey)) = (\(bind: recordPrimaryKey))
                    """
                  )
                  .execute(db)
                case .noAction:
                  preconditionFailure(
                    "'NO ACTION' foreign key actions not supported for parent relationships."
                  )
                }
              }
            }
          }
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await open(table)
          }

        case .permissionFailure:
          guard
            let recordPrimaryKey = failedRecord.recordID.recordPrimaryKey,
            let table = tablesByName[failedRecord.recordType]
          else { continue }
          func open<T>(_: some SynchronizableTable<T>) async throws {
            do {
              let serverRecord = try await container.sharedCloudDatabase.record(
                for: failedRecord.recordID
              )
              await upsertFromServerRecord(serverRecord, force: true)
            } catch let error as CKError where error.code == .unknownItem {
              try await userDatabase.write { db in
                try T
                  .unscoped
                  .where { #sql("\($0.primaryKey) = \(bind: recordPrimaryKey)") }
                  .delete()
                  .execute(db)
              }
            }
          }
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await open(table)
          }

        case .batchRequestFailed:
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          break

        // MonteSprout fork (41.1): an account-availability transition is not a verdict on the
        // record. Upstream drops these saves into the terminal bucket below — no retry — so a send
        // that lands inside an iCloud sign-in/sign-out or per-app-toggle window leaves the row
        // permanently unsent, and nothing resumes it until an app relaunch re-enqueues from the
        // ledger (observed on hardware 2026-07-25, MonteSprout 1.0(15) matrix, Sentry 7633019003).
        // Re-enqueue the save instead, patch-1 style: CKSyncEngine holds the pending change while
        // the account is unavailable and sends it once availability returns.
        //
        // Scoped to the two TRANSITION codes only. A genuinely revoked or restricted account
        // (.managedAccountRestricted, .permissionFailure, …) keeps upstream's give-up behavior —
        // retrying those forever would be churn with no possible success.
        case .notAuthenticated, .accountTemporarilyUnavailable:
          reportParkedSave()
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          continue

        // MANGO PATCH 17 — a full iCloud account is not a verdict on the record either. Upstream (and
        // patch 6's boundary, until now) keeps `.quotaExceeded` in the terminal bucket below, whose
        // argument — "retrying could never succeed" — is false for quota: the user frees space and the
        // SAME save succeeds. Observed on hardware 2026-09-16 (MonteSprout build 23, Sentry
        // 7736897474): a tester's first launch on a full account dropped every one of her 45 seed
        // records, under a banner promising a retry the engine never made. Park the save instead,
        // patch-6 style; CKSyncEngine honours the server's `CKRetryAfter` (~5 min on the wire), so a
        // parked quota save costs one attempt per window while the account stays full — cheap and
        // bounded. The report is collapsed per (zone, code) per send — see `collapsedParkedSaves`.
        //
        // Still scoped: `.limitExceeded` (a request too large — resending the same batch cannot
        // shrink it) and every other terminal code keep upstream's give-up behavior.
        case .quotaExceeded:
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          collapsedParkedSaves[
            CollapsedParkKey(zoneID: failedRecord.recordID.zoneID, code: error.code),
            default: CollapsedParkTally(error: error)
          ]
          .count(failedRecord.recordType)
          continue

        // MANGO PATCH 20 — a transient transport error fails a whole batch at once, one record at a
        // time: a dropped connection mid-send is N identical `networkFailure` reports in the same
        // millisecond, one per record (MonteSprout 91.4). Same bucket and same control flow as the
        // terminal case below (nothing re-enqueued here — unchanged from upstream); only the REPORT is
        // collapsed, patch-17 style: one per (zone, code) per send, naming the count and the types.
        // Scoped to the codes that describe the wire, not the record — a code that says something
        // about THIS record (`.limitExceeded`, `.invalidArguments`, …) keeps its own report each.
        case .networkFailure, .networkUnavailable, .serverResponseLost, .serviceUnavailable,
          .zoneBusy, .requestRateLimited:
          collapsedTransientDrops[
            CollapsedParkKey(zoneID: failedRecord.recordID.zoneID, code: error.code),
            default: CollapsedParkTally(error: error)
          ]
          .count(failedRecord.recordType)
          continue

        case .operationCancelled,
          .internalError, .partialFailure, .badContainer, .missingEntitlement,
          .invalidArguments, .resultsTruncated, .assetFileNotFound,
          .assetFileModified, .incompatibleVersion, .constraintViolation, .changeTokenExpired,
          .badDatabase, .limitExceeded, .userDeletedZone, .tooManyParticipants,
          .alreadyShared, .managedAccountRestricted, .participantMayNeedVerification,
          .assetNotAvailable:
          reportDroppedSave()
          continue
        #if canImport(FoundationModels)
          case .participantAlreadyInvited:
            continue
        #endif
        @unknown default:
          reportDroppedSave()
          continue
        }
      }
      // MANGO PATCH 17 — one report per collapsed episode. Worded apart from BOTH patch 2's "dropped …
      // with no retry" and patch 6's "parked … across an account transition", so a host's telemetry
      // can tell the three apart; the CKError rides along so a reporter keyed on the error's type
      // (MangoSync's `SyncHealthReporter`) still sees the code. Reported OUTSIDE the enclosing loop,
      // after every save has been sorted, so the count is the whole batch's.
      for (key, tally) in collapsedParkedSaves {
        reportIssue(
          tally.error,
          """
          sqlite-data sync: parked \(tally.total) failed record save(s) for retry until iCloud storage \
          frees — zone=\(key.zoneID.zoneName) ckError=\(key.code) (\(key.code.rawValue)) \
          recordTypes=\(tally.recordTypesSummary)
          """
        )
      }
      // MANGO PATCH 20 — one report per transient episode. Keeps patch 2's "dropped … with no retry"
      // wording (the control flow is patch 2's bucket, and a host that tells a drop from a park by the
      // words must still read a drop), plus the count and the record types; the CKError rides along.
      for (key, tally) in collapsedTransientDrops {
        reportIssue(
          tally.error,
          """
          sqlite-data sync: dropped \(tally.total) failed record save(s) with no retry on a transient \
          error — zone=\(key.zoneID.zoneName) ckError=\(key.code) (\(key.code.rawValue)) \
          recordTypes=\(tally.recordTypesSummary)
          """
        )
      }

      let enqueuedUnsyncedRecordID =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var enqueuedUnsyncedRecordID = false
            for (failedRecordID, error) in failedRecordDeletes {
              switch error.code {
              case .referenceViolation:
                enqueuedUnsyncedRecordID = true
                try UnsyncedRecordID.insert {
                  UnsyncedRecordID(recordID: failedRecordID)
                } onConflictDoUpdate: { _ in
                }
                .execute(db)
                syncEngine.state.remove(pendingRecordZoneChanges: [.deleteRecord(failedRecordID)])
                break
              case .batchRequestFailed:
                syncEngine.state.add(pendingRecordZoneChanges: [.deleteRecord(failedRecordID)])
                reEnqueuedDeletes.withValue { $0.append(.deleteRecord(failedRecordID)) }
                break
              // MonteSprout fork (41.1): the failed-DELETE half of the same fix. A delete abandoned
              // inside an account transition leaves the record alive in the zone, so the next fetch
              // resurrects the row the teacher deleted — the same "a transition is not a verdict"
              // shape as the save side above. Re-enqueue rather than drop; the transition codes only.
              // Silent by design: upstream reports nothing on this path (patch 2 covers saves only),
              // and this branch runs inside the enclosing write, which is no place to report from.
              case .notAuthenticated, .accountTemporarilyUnavailable:
                syncEngine.state.add(pendingRecordZoneChanges: [.deleteRecord(failedRecordID)])
                reEnqueuedDeletes.withValue { $0.append(.deleteRecord(failedRecordID)) }
                break
              // MANGO PATCH 17 — the failed-DELETE half, for the same reason as patch 6's: a delete
              // abandoned under a full account would leave the record alive in the zone, and the next
              // fetch would resurrect the row the user deleted. Re-enqueue, silently (same reasoning as
              // the case above); the quota clears when space frees, exactly as for the save.
              case .quotaExceeded:
                syncEngine.state.add(pendingRecordZoneChanges: [.deleteRecord(failedRecordID)])
                reEnqueuedDeletes.withValue { $0.append(.deleteRecord(failedRecordID)) }
                break
              case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                .operationCancelled, .internalError, .partialFailure,
                .badContainer, .requestRateLimited, .missingEntitlement, .invalidArguments,
                .resultsTruncated, .assetFileNotFound, .assetFileModified, .incompatibleVersion,
                .constraintViolation, .changeTokenExpired, .badDatabase,
                .limitExceeded, .userDeletedZone, .tooManyParticipants, .alreadyShared,
                .managedAccountRestricted, .participantMayNeedVerification, .serverResponseLost,
                .assetNotAvailable, .permissionFailure,
                .unknownItem, .serverRecordChanged, .serverRejectedRequest, .zoneNotFound:
                break
              #if canImport(FoundationModels)
                case .participantAlreadyInvited:
                  break
              #endif
              @unknown default:
                break
              }
            }
            return enqueuedUnsyncedRecordID
          }
        }
        ?? false
      // MANGO 5.3b — re-enqueued changes (parks, retries) write through to the ledger so they
      // survive a process death exactly like a fresh local change would. (The fetch-side unsynced
      // drain's re-enqueues are already durable via `UnsyncedRecordID` and deliberately not
      // duplicated here.)
      await persistPendingRecordZoneChanges(
        newPendingRecordZoneChanges + reEnqueuedDeletes.withValue(\.self)
      )
      if enqueuedUnsyncedRecordID {
        await handleFetchedRecordZoneChanges(syncEngine: syncEngine)
      }
    }

    // MANGO PATCH 22 (MonteSprout Phase 120.2, bug bash A-F3) — a share's cache always resolves:
    // it lands, or the share's record ID is parked in `UnsyncedRecordID` and retried.
    //
    // Upstream's only writes of `SyncMetadata.share` on a receiving device run once per fetched
    // record. A thrown metadata fetch, a failed share fetch from a root's reference (`try?`) or an
    // `UPDATE` that ran before the root's metadata row existed (0 rows, silent success) left `share`
    // NULL with the change token advanced — the room read "not shared" on that device until the
    // share or its root changed again (patch 13 could not recognise the roots; "Leave" failed with
    // `shareNotFound`).
    //
    // Now each of those parks the share's record ID. The fetch-side drain re-fetches a parked ID at
    // the next fetch event (a CKShare comes back through the `.share` path, here), and engine start
    // retries share parks (`retryParkedShares`). The park is deleted by a successful cache — the
    // only thing that removes it, since a share merely arriving can fail again — or by the drain's
    // `.unknownItem` answer (the share is gone). A share with no URL is never parked: there is
    // nothing to fetch. A thrown fetch still rethrows, so it is reported as before.
    private func cacheShare(_ share: CKShare) async throws {
      let metadata: ShareMetadata
      do {
        metadata = try await container.shareMetadata(for: share, shouldFetchRootRecord: false)
      } catch ShareMetadataFetchError.missingURL {
        return
      } catch {
        await parkShare(share.recordID)
        throw error
      }
      try await userDatabase.write { db in
        guard let rootRecordID = metadata.hierarchicalRootRecordID
        else {
          // A zone-wide share has no root to cache on; nothing left to retry.
          try UnsyncedRecordID.find(share.recordID).delete().execute(db)
          return
        }
        try SyncMetadata
          .find(rootRecordID)
          .update { $0.share = #bind(share) }
          .execute(db)
        if db.changesCount == 0 {
          try UnsyncedRecordID.insert {
            UnsyncedRecordID(recordID: share.recordID)
          } onConflictDoUpdate: { _ in
          }
          .execute(db)
        } else {
          try UnsyncedRecordID.find(share.recordID).delete().execute(db)
        }
      }
    }

    /// MANGO PATCH 22 — park a share whose cache did not land. See `cacheShare`.
    private func parkShare(_ shareRecordID: CKRecord.ID) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          try UnsyncedRecordID.insert {
            UnsyncedRecordID(recordID: shareRecordID)
          } onConflictDoUpdate: { _ in
          }
          .execute(db)
        }
      }
    }

    /// MANGO PATCH 22 — engine start retries parked shares, so a park does not wait for a fetch
    /// event that carries a change. A share park is recognised by its record name (`share-…`, this
    /// library's naming, or CloudKit's zone-wide share name) and confirmed by the fetched record
    /// being a `CKShare`; anything else is left to the fetch-side drain. Each is fetched from its
    /// own database.
    private func retryParkedShares() async {
      let parkedShareIDs =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await metadatabase.read { db in
            try UnsyncedRecordID.all
              .fetchAll(db)
              .map(CKRecord.ID.init(unsyncedRecordID:))
              .filter(\.isShareRecordName)
          }
        }
        ?? []
      for shareRecordID in parkedShareIDs {
        let record: CKRecord
        do {
          record = try await container.database(for: shareRecordID).record(for: shareRecordID)
        } catch let error as CKError where error.code == .unknownItem {
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await userDatabase.write { db in
              try UnsyncedRecordID.find(shareRecordID).delete().execute(db)
            }
          }
          continue
        } catch {
          continue
        }
        guard let share = record as? CKShare
        else { continue }
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await cacheShare(share)
        }
      }
    }

    func deleteShare(shareRecordID: CKRecord.ID) async throws {
      let shareAndRecordNameAndZone = try await metadatabase.read { db in
        try SyncMetadata
          .where(\.isShared)
          .select { ($0.share, $0.recordName, $0.zoneName, $0.ownerName) }
          .fetchAll(db)
          .first(where: { share, _, _, _ in share?.recordID == shareRecordID }) ?? nil
      }
      guard let (_, recordName, zoneName, ownerName) = shareAndRecordNameAndZone
      else { return }
      let rootRecordID = CKRecord.ID(
        recordName: recordName,
        zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
      )
      // MANGO patch 11 — on a participant device the share's root record lives in the *shared*
      // database; reading `privateCloudDatabase` unconditionally makes every participant-side
      // share deletion ("Remove Me", owner unshare) throw `.zoneNotFound`, swallowed into a
      // reported issue at the call site, stranding the cached share forever. Route by the
      // record's zone owner instead (the same `database(for:)` the asset re-fetch path uses).
      let rootRecord = try await container.database(for: rootRecordID).record(for: rootRecordID)
      try await userDatabase.write { db in
        // MANGO PATCH 23 (A-F4) — `rootRecord` is the server's copy, fetched just now, and its values
        // never reach the local row. Archived whole, another device's unfetched edit to the root sat in
        // the merge baseline and not in the row — and deletions are processed before modifications, so
        // a root modification in this very batch was then read as "the row holds an unsent local edit"
        // and dropped, and the row's next send overwrote it on the server. Keep the baseline's values
        // (read under this write), take only the system fields (the share reference is gone).
        let baseline =
          try SyncMetadata
          .find(rootRecordID)
          .select(\._lastKnownServerRecordAllFields)
          .fetchOne(db) ?? nil
        try SyncMetadata
          .find(rootRecordID)
          .update {
            $0.setLastKnownServerRecord(rootRecord.keepingValues(of: baseline))
            $0.share = #bind(nil)
          }
          .execute(db)
      }
    }

    private func upsertFromServerRecord(
      _ serverRecord: CKRecord,
      force: Bool = false
    ) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          upsertFromServerRecord(serverRecord, force: force, db: db)
        }
      }
    }

    private func upsertFromServerRecord(
      _ serverRecord: CKRecord,
      force: Bool = false,
      db: Database
    ) {
      withErrorReporting(.sqliteDataCloudKitFailure) {
        guard
          let recordPrimaryKey = serverRecord.recordID.recordPrimaryKey,
          serverRecord.encryptedValues[CKRecord.userModificationTimeKey] != nil
        else {
          return
        }

        try SyncMetadata.insert {
          SyncMetadata(
            recordPrimaryKey: recordPrimaryKey,
            recordType: serverRecord.recordType,
            zoneName: serverRecord.recordID.zoneID.zoneName,
            ownerName: serverRecord.recordID.zoneID.ownerName,
            parentRecordPrimaryKey: serverRecord.parent?.recordID.recordPrimaryKey,
            parentRecordType: serverRecord.parent?.recordID.tableName,
            lastKnownServerRecord: serverRecord,
            _lastKnownServerRecordAllFields: serverRecord,
            share: nil,
            userModificationTime: serverRecord.userModificationTime,
            // Patch 7: the insert half of the mirror (the update half is `setLastKnownServerRecord`).
            serverUserModificationTime: serverRecord.userModificationTime
          )
        } onConflict: {
          ($0.recordPrimaryKey, $0.recordType)
        } doUpdate: {
          if tablesByName[serverRecord.recordType] == nil {
            $0.setLastKnownServerRecord(serverRecord)
          } else {
            $0.zoneName = serverRecord.recordID.zoneID.zoneName
            $0.ownerName = serverRecord.recordID.zoneID.ownerName
          }
        }
        .execute(db)

        guard
          let metadata = try SyncMetadata.find(serverRecord.recordID).fetchOne(db),
          let table = tablesByName[serverRecord.recordType]
        else {
          return
        }

        // MANGO PATCH 14 — capture the stamp the SERVER record actually carried, before the line
        // below forces it up to the local time so the merged row can be re-uploaded. Patch 7's
        // mirror is read as "the stamp on the server's copy"; taking it off the forced-up record
        // would make an already-unsent local edit read as settled the moment any server record for
        // the same row arrived. Non-nil by the guard at the top of this function.
        let carriedServerModificationTime = serverRecord.userModificationTime

        serverRecord.userModificationTime = metadata.userModificationTime

        func open<T>(_ table: some SynchronizableTable<T>) throws {
          var columnNames: [String] = T.TableColumns.writableColumns.map(\.name)
          if !force,
            let allFields = metadata._lastKnownServerRecordAllFields,
            let row = try T.unscoped.find(#sql("\(bind: metadata.recordPrimaryKey)")).fetchOne(db)
          {
            serverRecord.update(
              with: allFields,
              row: T(queryOutput: row),
              columnNames: &columnNames,
              parentForeignKey: foreignKeysByTableName[T.tableName]?.count == 1
                ? foreignKeysByTableName[T.tableName]?.first
                : nil
            )
          }

          do {
            try $_currentZoneID.withValue(serverRecord.recordID.zoneID) {
              try #sql(upsert(table, record: serverRecord, columnNames: columnNames)).execute(db)
            }
            try UnsyncedRecordID.find(serverRecord.recordID).delete().execute(db)
            try SyncMetadata
              .find(serverRecord.recordID)
              .update {
                $0.setLastKnownServerRecord(
                  serverRecord,
                  // MANGO PATCH 14 — see `carriedServerModificationTime`.
                  carriedServerModificationTime: carriedServerModificationTime
                )
              }
              .execute(db)
          } catch let error as AssetDataNotLoadable {
            // MANGO PATCH 4 — a failed asset download parks for retry, patch-1 idiom: the parked
            // ID is re-fetched (with its assets) by the unsynced drain on the next fetch round.
            // Skipping `setLastKnownServerRecord` above keeps the record un-applied. Diagnostic
            // per the patch-2 idiom — the park must never be invisible.
            reportIssue(
              """
              sqlite-data sync: asset data not loadable, parked for retry — \
              recordType=\(serverRecord.recordType) column=\(error.columnName)
              """
            )
            try UnsyncedRecordID.insert {
              UnsyncedRecordID(recordID: serverRecord.recordID)
            } onConflictDoUpdate: { _ in
            }
            .execute(db)
          } catch {
            guard
              let error = error as? DatabaseError,
              error.resultCode == .SQLITE_CONSTRAINT,
              error.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY
            else {
              throw error
            }
            try UnsyncedRecordID.insert {
              UnsyncedRecordID(recordID: serverRecord.recordID)
            } onConflictDoUpdate: { _ in
            }
            .execute(db)
          }
        }
        try open(table)
      }
    }

    /// Archives `record` as this row's last known server record, if it is newer than what is archived.
    ///
    /// - Parameters:
    ///   - record: the record to archive as the last known server record.
    ///   - isSaveAcknowledgement: MANGO PATCH 18 (F47) — `record` came back from a *save*, not a fetch,
    ///     so it is the server's receipt for what this device sent and **not** a full copy of the row.
    ///     See ``CKRecord/mergingSaveAcknowledgement(_:)``.
    ///   - sentRecord: MANGO PATCH 18 (F47) — the record this device put on the wire, when it is still
    ///     known (`sentRecords`). It, not the archive, is what the server now holds.
    ///   - isBatchBuild: MANGO PATCH 21 — `record` is an OUTGOING record the batch builder is about to
    ///     hand to CloudKit; nothing has gone over the wire. For a row with no confirmed server copy
    ///     (`lastKnownServerRecord` NULL) it is written to `_lastKnownServerRecordAllFields` ONLY.
    private func refreshLastKnownServerRecord(
      _ record: CKRecord,
      isSaveAcknowledgement: Bool = false,
      sentRecord: CKRecord? = nil,
      isBatchBuild: Bool = false
    ) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          let metadata = try SyncMetadata.find(record.recordID).fetchOne(db)
          // MANGO PATCH 21 — a row is confirmed by an ack (or a fetch), never by a batch build.
          //
          // Upstream archived the outgoing record of a never-uploaded row right here, through
          // `setLastKnownServerRecord`, which set `lastKnownServerRecord` (so `hasLastKnownServerRecord`
          // read 1) and levelled patch 7's mirror from the stamp the outgoing record carries — before
          // a byte had left the device. A first save then refused with any code that does not clear
          // the server record (the terminal bucket, patch 20's transient bucket, and the PARKED codes
          // while they wait) left a row that every "is it uploaded?" reading took as uploaded: the
          // never-confirmed counts, patch 9's start rescan (neither half selects it) and a consumer's
          // upload proof. With the 5.3b ledger row cleared by the failure outcome, nothing would ever
          // send it again (MonteSprout bug bash 2026-11-25, A-F1).
          //
          // So for a row with no confirmed server copy the batch build writes the VALUES BASELINE only
          // and leaves `lastKnownServerRecord`, `hasLastKnownServerRecord` and
          // `serverUserModificationTime` for the ack or a fetch to set. Read under this write
          // transaction, not from the provider's earlier read: an ack can land between the two.
          //
          // ⚠️ The baseline MUST still be written. `upsertFromServerRecord` skips its per-field merge
          // when `_lastKnownServerRecordAllFields` is NULL, so a first save that LANDED but whose reply
          // was lost (a kill between send and ack) would come back as a conflict with no merge, and an
          // edit made in between would be overwritten by the older server copy — here and, once that
          // copy is re-uploaded, on every device. It is also what patch 18's ack falls back to after a
          // relaunch. "`_lastKnownServerRecordAllFields` set with `lastKnownServerRecord` NULL" now
          // means exactly: sent, not confirmed.
          if isBatchBuild, let metadata, metadata.lastKnownServerRecord == nil {
            let sentBaseline: CKRecord? = record
            try SyncMetadata
              .find(record.recordID)
              .update { $0._lastKnownServerRecordAllFields = #bind(sentBaseline) }
              .execute(db)
            return
          }
          // MANGO PATCH 18 (F47) — a real CloudKit save acknowledgement carries no encrypted custom
          // fields (patch 7's F2 amendment records the same fact from the stamp's side). Archiving it
          // wholesale left `_lastKnownServerRecordAllFields` EMPTY of values, and that archive is the
          // baseline the next fetch's per-field merge reads (`upsertFromServerRecord` ->
          // `CKRecord.update(with:row:columnNames:)`): a local column differing from the baseline is
          // read as an unsent local edit and removed from the columns the incoming server record may
          // write. Against an empty baseline EVERY non-NULL local column differs, so another writer's
          // edit was dropped locally while it stood on the server — permanently and silently, because
          // that same fetch healed the archive and re-enqueued nothing (MonteSprout 74.5 / 82.8; the
          // repro is `SlimSaveAckMergeTests`).
          //
          // The record this device SENT is the true new server state; only the system fields (change
          // tag, modification date) can come from the ack. So merge, never replace: the ack's system
          // fields over the sent record's values, and any value the ack *does* carry still wins.
          // Patch 15 ("the stamp the SENT record carried survives to its ack") is the precedent for
          // carrying sent state to the ack site; it stays, for the archive-less first save, and its
          // `max` leaves the stamp this merge now restores alone.
          //
          // ⚠️ The values MUST come from the sent record and not from the archive, and no desk test can
          // show why: the batch builder's own `refreshLastKnownServerRecord` call above is **skipped**
          // for any row whose archive already carries a `modificationDate` (the guard below answers
          // "not newer" — the outgoing record is built FROM the archive and inherits its date). The
          // mock never sets `modificationDate` on anything, so at the desk that call is always taken
          // and the archive happens to hold the sent values; against the real service it is always
          // skipped, and the archive holds the values of the last *fetch*. Merging those would archive
          // a copy of the row the server no longer has and leave F47 standing in the field while every
          // test here went green. The archive is the fallback only for the window the map cannot cover.
          let recordToArchive =
            isSaveAcknowledgement
            ? (sentRecord ?? metadata?._lastKnownServerRecordAllFields)?
              .mergingSaveAcknowledgement(record) ?? record
            : record
          func updateLastKnownServerRecord() throws {
            try SyncMetadata
              .find(record.recordID)
              .update { $0.setLastKnownServerRecord(recordToArchive) }
              .execute(db)
          }

          if let lastKnownDate = metadata?.lastKnownServerRecord?.modificationDate {
            if let recordDate = record.modificationDate, lastKnownDate < recordDate {
              try updateLastKnownServerRecord()
            }
          } else {
            try updateLastKnownServerRecord()
          }
        }
      }
    }

    private func updateQuery<T>(
      for _: some SynchronizableTable<T>,
      record: CKRecord,
      columnNames: some Collection<String>,
      changedColumnNames: some Collection<String>
    ) async throws -> QueryFragment {
      let nonPrimaryKeyChangedColumns =
        changedColumnNames
        .filter {
          $0 != T.primaryKey.name && record.hasSet(key: $0)
        }
      guard
        !nonPrimaryKeyChangedColumns.isEmpty
      else {
        return ""
      }
      var record = record
      let recordHasAsset = nonPrimaryKeyChangedColumns.contains { columnName in
        record[columnName] is CKAsset
      }
      if recordHasAsset {
        record = try await container.database(for: record.recordID).record(for: record.recordID)
      }

      var query: QueryFragment = "INSERT INTO \(T.self) ("
      query.append(columnNames.map { "\(quote: $0)" }.joined(separator: ", "))
      query.append(") VALUES (")
      query.append(
        columnNames
          .map { columnName in
            if let asset = record[columnName] as? CKAsset {
              let data = try? asset.fileURL.map { try dataManager.wrappedValue.load($0) }
              if data == nil {
                reportIssue("Asset data not found on disk")
              }
              return data?.queryFragment ?? "NULL"
            } else {
              return record.encryptedValues[columnName]?.queryFragment ?? "NULL"
            }
          }
          .joined(separator: ", ")
      )
      query.append(") ON CONFLICT(\(quote: T.primaryKey.name)) DO UPDATE SET ")
      query.append(" ")
      query.append(
        nonPrimaryKeyChangedColumns
          .map { columnName in
            if let asset = record[columnName] as? CKAsset {
              let data = try? asset.fileURL.map { try dataManager.wrappedValue.load($0) }
              if data == nil {
                reportIssue("Asset data not found on disk")
              }
              return
                "\(quote: columnName) = \(data?.queryFragment ?? #""excluded".\#(quote: columnName)"#)"
            } else {
              return """
                \(quote: columnName) = \
                \(record.encryptedValues[columnName]?.queryFragment ?? #""excluded".\#(quote: columnName)"#)
                """
            }
          }
          .joined(separator: ",")
      )
      return query
    }
  }

  @available(macOS 14, iOS 17, tvOS 17, watchOS 10, *)
  extension CKSyncEngine.PendingRecordZoneChange {
    var id: CKRecord.ID? {
      switch self {
      case .saveRecord(let id):
        return id
      case .deleteRecord(let id):
        return id
      @unknown default:
        return nil
      }
    }
  }

  extension CKRecord.ID {
    /// MANGO PATCH 22 — the record names a `CKShare` gets: this library's `share-<root name>`, or
    /// CloudKit's zone-wide share name.
    var isShareRecordName: Bool {
      recordName.hasPrefix("share-") || recordName == CKRecordNameZoneWideShare
    }

    var tableName: String? {
      guard
        let i = recordName.utf8.lastIndex(of: UTF8.CodeUnit(ascii: ":")),
        let j = recordName.utf8.index(i, offsetBy: 1, limitedBy: recordName.utf8.endIndex)
      else { return nil }
      let recordTypeBytes = recordName.utf8[j...]
      guard !recordTypeBytes.isEmpty else { return nil }
      return String(Substring(recordTypeBytes))
    }

    var recordPrimaryKey: String? {
      guard
        let i = recordName.utf8.lastIndex(of: UTF8.CodeUnit(ascii: ":"))
      else { return nil }
      let recordPrimaryKeyBytes = recordName.utf8[..<i]
      guard
        !recordPrimaryKeyBytes.isEmpty
      else { return nil }
      return String(Substring(recordPrimaryKeyBytes))
    }
  }

  extension String {
    package static let sqliteDataCloudKitSchemaName = "sqlitedata_icloud"
    package static let sqliteDataCloudKitFailure = "SQLiteData CloudKit Failure"
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension URL {
    package static func metadatabase(
      databasePath: String,
      containerIdentifier: String?
    ) throws -> URL {
      let databasePath = databasePath.isEmpty ? ":memory:" : databasePath
      guard let databaseURL = URL(string: databasePath)
      else {
        struct InvalidDatabasePath: Error {}
        throw InvalidDatabasePath()
      }
      guard !databaseURL.isInMemory
      else {
        return URL(string: "file:\(String.sqliteDataCloudKitSchemaName)?mode=memory&cache=shared")!
      }
      return
        databaseURL.deletingLastPathComponent().appending(
          component: ".\(databaseURL.deletingPathExtension().lastPathComponent)"
        )
        .appendingPathExtension("metadata\(containerIdentifier.map { "-\($0)" } ?? "").sqlite")
    }

    package var isInMemory: Bool {
      path.isEmpty
        || path.hasPrefix(":memory:")
        || absoluteString.hasPrefix(":memory:")
        || URLComponents(url: self, resolvingAgainstBaseURL: false)?
          .queryItems?
          .contains(where: { $0.name == "mode" && $0.value == "memory" })
          == true
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  package struct SyncEngines {
    private let rawValue: (private: any SyncEngineProtocol, shared: any SyncEngineProtocol)?
    init() {
      rawValue = nil
    }
    init(private: any SyncEngineProtocol, shared: any SyncEngineProtocol) {
      rawValue = (`private`, shared)
    }
    var isRunning: Bool {
      rawValue != nil
    }
    package var `private`: (any SyncEngineProtocol)? {
      guard let `private` = rawValue?.private
      else {
        if isRunning {
          reportIssue("Private sync engine has not been set.")
        }
        return nil
      }
      return `private`
    }
    package var `shared`: (any SyncEngineProtocol)? {
      guard let `shared` = rawValue?.shared
      else {
        if isRunning {
          reportIssue("Shared sync engine has not been set.")
        }
        return nil
      }
      return `shared`
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension Database {
    /// Attaches the metadatabase to an existing database connection.
    ///
    /// Invoke this method when preparing your database connection in order to allow querying the
    /// ``SyncMetadata`` table (see <doc:CloudKitSync#Accessing-CloudKit-metadata> for more info):
    ///
    /// ```swift
    /// func appDatabase() -> any DatabaseWriter {
    ///   var configuration = Configuration()
    ///   configuration.prepareDatabase = { db in
    ///     db.attachMetadatabase()
    ///     …
    ///   }
    /// }
    /// ```
    ///
    /// By default this method will use the container identifier assigned in your app's
    /// entitlements. If you wish to use a different container identifier then you can provide
    /// the `containerIdentifier` argument.
    ///
    /// See <doc:PreparingDatabase> for more information on preparing your database.
    ///
    /// - Parameter containerIdentifier: The identifier of the CloudKit container used to
    /// synchronize data. Defaults to the value set in the app's entitlements.
    public func attachMetadatabase(containerIdentifier: String? = nil) throws {
      @Dependency(\.context) var context
      let containerIdentifier =
        containerIdentifier
        ?? ModelConfiguration(groupContainer: .automatic).cloudKitContainerIdentifier
        ?? (context != .live ? "container" : nil)

      guard let containerIdentifier else {
        throw SyncEngine.SchemaError.noCloudKitContainer
      }

      let databasePath = try PragmaDatabaseList.select(\.file).fetchOne(self)
      guard let databasePath else {
        struct PathError: Error {}
        throw SyncEngine.SchemaError(
          reason: .unknown,
          debugDescription: """
            Expected to load a database path from the connection, but failed to do so.
            """
        )
      }
      let url = try URL.metadatabase(
        databasePath: databasePath,
        containerIdentifier: containerIdentifier
      )
      let path = url.isInMemory ? url.absoluteString : url.path(percentEncoded: false)
      let database: any DatabaseWriter =
        url.isInMemory
        ? try DatabaseQueue(path: path)
        : try DatabasePool(path: path)
      _ = try database.read { db in
        try #sql("SELECT 1").execute(db)
      }
      try #sql(
        """
        ATTACH DATABASE \(bind: path) AS \(quote: .sqliteDataCloudKitSchemaName)
        """
      )
      .execute(self)
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine {
    package struct SchemaError: LocalizedError {
      package enum Reason {
        case cycleDetected
        case invalidForeignKey(ForeignKey)
        case invalidForeignKeyAction(ForeignKey)
        case invalidTableName(String)
        case metadatabaseMismatch(attachedPath: String, syncEngineConfiguredPath: String)
        case noCloudKitContainer
        case nonNullColumnsWithoutDefault(tableName: String, columnNames: [String])
        case unknown
        case uniquenessConstraint
      }
      package let reason: Reason
      package let debugDescription: String

      package var errorDescription: String? {
        "Could not synchronize data with iCloud."
      }

      static let noCloudKitContainer = Self(
        reason: .noCloudKitContainer,
        debugDescription: """
          No default CloudKit container found. Make sure to enable iCloud entitlements in your \
          app's "Signing & Capabilities" and add a container identifier.
          """
      )
    }

    fileprivate func validateSchema() throws {
      let tableNames = Set(tables.map { $0.base.tableName })
      for tableName in tableNames {
        if tableName.contains(":") {
          throw SyncEngine.SchemaError(
            reason: .invalidTableName(tableName),
            debugDescription: "Table name contains invalid character ':'"
          )
        }
      }
      try userDatabase.read { db in
        for (tableName, foreignKeys) in foreignKeysByTableName {
          let invalidForeignKey = foreignKeys.first(where: { tablesByName[$0.table] == nil })
          if let invalidForeignKey {
            throw SyncEngine.SchemaError(
              reason: .invalidForeignKey(invalidForeignKey),
              debugDescription: """
                Foreign key \
                \(tableName.debugDescription).\(invalidForeignKey.from.debugDescription) \
                references table \(invalidForeignKey.table.debugDescription) that is not \
                synchronized. Update 'SyncEngine.init' to synchronize \
                \(invalidForeignKey.table.debugDescription). 
                """
            )
          }

          if foreignKeys.count == 1,
            let foreignKey = foreignKeys.first,
            [.restrict, .noAction].contains(foreignKey.onDelete)
          {
            throw SyncEngine.SchemaError(
              reason: .invalidForeignKeyAction(foreignKey),
              debugDescription: """
                Foreign key \(tableName.debugDescription).\(foreignKey.from.debugDescription) \
                action not supported. Must be 'CASCADE', 'SET DEFAULT' or 'SET NULL'.
                """
            )
          }
        }

        for table in tables {
          func open<T>(_: some SynchronizableTable<T>) throws {
            let columnsWithUniqueConstraints = try PragmaIndexList<T>
              .where { $0.isUnique && $0.origin.neq("pk") }
              .select(\.name)
              .fetchAll(db)
            if !columnsWithUniqueConstraints.isEmpty {
              throw SyncEngine.SchemaError(
                reason: .uniquenessConstraint,
                debugDescription: """
                  Uniqueness constraints are not supported for synchronized tables.
                  """
              )
            }
          }
          try open(table)
        }
      }
    }
  }

  package protocol SynchronizableTable<Base>: Hashable, Sendable {
    associatedtype Base: PrimaryKeyedTable & _SendableMetatype
    where
      Base.PrimaryKey.QueryOutput: IdentifierStringConvertible,
      Base.TableColumns.PrimaryColumn: WritableTableColumnExpression
    var base: Base.Type { get }
  }

  package struct SynchronizedTable<
    Base: PrimaryKeyedTable & _SendableMetatype
  >: SynchronizableTable
  where
    Base.PrimaryKey.QueryOutput: IdentifierStringConvertible,
    Base.TableColumns.PrimaryColumn: WritableTableColumnExpression
  {
    package init(for table: Base.Type = Base.self) {}
    package var base: Base.Type { Base.self }
  }

  private struct HashableSynchronizedTable: Hashable {
    let type: any SynchronizableTable
    init(_ type: any SynchronizableTable) {
      self.type = type
    }
    func hash(into hasher: inout Hasher) {
      hasher.combine(ObjectIdentifier(type.base))
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.type.base == rhs.type.base
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private func tablesByOrder(
    userDatabase: UserDatabase,
    tables: [any SynchronizableTable],
    tablesByName: [String: any SynchronizableTable]
  ) throws -> [String: Int] {
    let tableDependencies = try userDatabase.read { db in
      var dependencies: OrderedDictionary<HashableSynchronizedTable, [any SynchronizableTable]> =
        [:]
      for table in tables {
        func open<T>(_: some SynchronizableTable<T>) throws -> [String] {
          try PragmaForeignKeyList<T>
            .order(by: \.table)
            .select(\.table)
            .fetchAll(db)
        }
        let toTables = try open(table)
        for toTable in toTables {
          guard let toTableType = tablesByName[toTable]
          else { continue }
          dependencies[HashableSynchronizedTable(table), default: []].append(toTableType)
        }
      }
      return dependencies
    }

    var visited = Set<HashableSynchronizedTable>()
    var marked = Set<HashableSynchronizedTable>()
    var result: [String: Int] = [:]
    for table in tableDependencies.keys {
      try visit(table: table)
    }
    return result

    func visit(table: HashableSynchronizedTable) throws {
      guard !visited.contains(table)
      else { return }
      guard !marked.contains(table)
      else {
        throw SyncEngine.SchemaError(
          reason: .cycleDetected,
          debugDescription: """
            Cycles are not currently permitted in schemas, e.g. a table that references itself.
            """
        )
      }

      marked.insert(table)
      for dependency in tableDependencies[table] ?? [] {
        try visit(table: HashableSynchronizedTable(dependency))
      }
      marked.remove(table)
      visited.insert(table)
      result[table.type.base.tableName] = result.count
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension Updates<SyncMetadata> {
    mutating func setLastKnownServerRecord(
      _ lastKnownServerRecord: CKRecord?,
      carriedServerModificationTime: Int64? = nil
    ) {
      self.zoneName = lastKnownServerRecord?.recordID.zoneID.zoneName ?? self.zoneName
      self.ownerName = lastKnownServerRecord?.recordID.zoneID.ownerName ?? self.ownerName
      self.lastKnownServerRecord = #bind(lastKnownServerRecord)
      self._lastKnownServerRecordAllFields = #bind(lastKnownServerRecord)
      // MonteSprout fork (41.2b, patch 7): mirror the server record's own stamp beside the archive.
      // Every write of `lastKnownServerRecord` funnels through here, so the mirror cannot drift from what
      // it describes — including the clearing case, where a nil record must nil the mirror rather than
      // leave a time that would read as "in sync" with a server copy that no longer exists.
      //
      // F2 amendment (patch 7, 1.0(16) matrix): only mirror a stamp the record actually CARRIES. A real
      // CloudKit save ack arrives without the encrypted custom fields, so `userModificationTime`'s getter
      // falls back to -1 — writing that made every uploaded row read as an unsent edit forever, and a
      // later slim re-ack stomped a previously-correct stamp. A stampless record leaves the mirror (and
      // the local-stamp max-bump) untouched: "unknown" stays NULL, never becomes an invented time. The
      // fetch path already enforces this at the top of `upsertFromServerRecord`; this is the save-ack
      // path's version of the same discipline.
      //
      // PATCH 14 (F4): the fetch path passes `carriedServerModificationTime` — the stamp the server
      // record held before `upsertFromServerRecord` forced it up to the local time so the merged row
      // could be re-uploaded. Mirroring the forced-up value would declare an already-unsent local edit
      // settled the moment any server record for its row arrived. Save-ack callers pass nothing and
      // keep reading the record itself, which is the server's copy verbatim there.
      if let lastKnownServerRecord {
        if lastKnownServerRecord.encryptedValues[CKRecord.userModificationTimeKey] != nil {
          self.serverUserModificationTime = #bind(
            carriedServerModificationTime ?? lastKnownServerRecord.userModificationTime
          )
          self.userModificationTime = #sql(
            """
            max(\(self.userModificationTime), \(lastKnownServerRecord.userModificationTime))
            """
          )
        }
      } else {
        self.serverUserModificationTime = #bind(nil)
      }
    }
  }

  // MANGO PATCH 4 — thrown by `upsert` when a fetched record's `CKAsset` cannot be loaded
  // (`fileURL` nil, or the temporary asset file unreadable). Upstream maps that failure to a
  // literal `NULL`, silently: on a `NOT NULL` bytes column the row's insert fails and the record
  // is dropped from the fetch permanently (the change token advances — a permanent local husk);
  // on a nullable column it would *overwrite existing good bytes with NULL*, with zero telemetry.
  // A failed download is a transient condition, not a decision — the caller parks the record in
  // `UnsyncedRecordID` so the next fetch round re-downloads the asset and retries.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  struct AssetDataNotLoadable: Error {
    let columnName: String
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private func upsert<T>(
    _: some SynchronizableTable<T>,
    record: CKRecord,
    columnNames: some Collection<String>
  ) throws -> QueryFragment {
    let setColumnNames = T.TableColumns.writableColumns.map(\.name)
      .filter { record.hasSet(key: $0) }
    guard !setColumnNames.isEmpty
    else {
      return ""
    }
    let columnNames = columnNames.filter { setColumnNames.contains($0) }
    let hasNonPrimaryKeyColumns = columnNames.contains { $0 != T.primaryKey.name }
    var query: QueryFragment = "INSERT INTO \(T.self) ("
    query.append(setColumnNames.map { "\(quote: $0)" }.joined(separator: ", "))
    query.append(") VALUES (")
    query.append(
      try setColumnNames
        .map { columnName in
          if let asset = record[columnName] as? CKAsset {
            @Dependency(\.dataManager) var dataManager
            // MANGO PATCH 4 — a failed asset load must not be written as `NULL`; see
            // `AssetDataNotLoadable` above.
            guard
              let fileURL = asset.fileURL,
              let data = try? dataManager.load(fileURL)
            else {
              throw AssetDataNotLoadable(columnName: columnName)
            }
            return data.queryFragment
          } else {
            return record.encryptedValues[columnName]?.queryFragment ?? "NULL"
          }
        }
        .joined(separator: ", ")
    )
    query.append(") ON CONFLICT(\(quote: T.primaryKey.name)) DO")
    if hasNonPrimaryKeyColumns {
      query.append(" UPDATE SET ")
      query.append(
        columnNames
          .filter { $0 != T.primaryKey.name }
          .map {
            """
            \(quote: $0) = "excluded".\(quote: $0)
            """
          }
          .joined(separator: ", ")
      )
    } else {
      query.append(" NOTHING")
    }
    return query
  }

  @TaskLocal package var _isSynchronizingChanges = false
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @TaskLocal package var _currentZoneID: CKRecordZone.ID?
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @DatabaseFunction("sqlitedata_icloud_currentZoneName")
  func currentZoneName() -> String? {
    _currentZoneID?.zoneName
  }
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @DatabaseFunction("sqlitedata_icloud_currentOwnerName")
  func currentOwnerName() -> String? {
    _currentZoneID?.ownerName
  }

  private struct ActivityCounts {
    var sendingChangesCount = 0
    var fetchingChangesCount = 0
  }

  // MANGO PATCH 17 — one collapsed park report per (zone, code) per send. The key is the identity
  // of an episode as the report words it; the tally is what the one report says about it. Patch 20
  // reuses both for its collapsed transient DROP reports (a separate map, a separate wording).
  private struct CollapsedParkKey: Hashable {
    let zoneID: CKRecordZone.ID
    let code: CKError.Code
  }

  private struct CollapsedParkTally {
    /// The first refused save's error — what the one report is filed under, so a reporter keyed on
    /// the error's type still sees a `CKError` carrying the code.
    let error: CKError
    private(set) var countsByRecordType: OrderedDictionary<String, Int> = [:]

    init(error: CKError) {
      self.error = error
    }

    mutating func count(_ recordType: String) {
      countsByRecordType[recordType, default: 0] += 1
    }

    var total: Int { countsByRecordType.values.reduce(0, +) }

    /// `students×18,observations×3` — the record types in first-seen order, so a reader can tell a
    /// seed batch from a stray edit without a second event.
    var recordTypesSummary: String {
      countsByRecordType.map { "\($0.key)×\($0.value)" }.joined(separator: ",")
    }
  }

  #if DEBUG
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    private struct NextRecordZoneChangeBatchLoggingState {
      var events: [String] = []
      var recordTypes: [String] = []
      var recordNames: [String] = []
      var tabularDescription: String? {
        guard !events.isEmpty
        else { return nil }
        var dataFrame: DataFrame = [
          "event": events,
          "recordType": recordTypes,
          "recordName": recordNames,
        ]
        dataFrame.sort(
          on: ColumnID("event", String.self),
          ColumnID("recordType", String.self),
          ColumnID("recordName", String.self)
        )
        var formattingOptions = FormattingOptions(
          maximumLineWidth: 120,
          maximumCellWidth: 80,
          maximumRowCount: 50,
          includesColumnTypes: false
        )
        formattingOptions.includesRowAndColumnCounts = false
        formattingOptions.includesRowIndices = false
        return
          dataFrame
          .description(options: formattingOptions)
          .replacing("\n", with: "\n  ")
      }
    }
  #endif
#endif
