#if canImport(CloudKit)
  import CloudKit
  import ConcurrencyExtras
  import Dependencies
  import GRDB
  import IssueReporting
  import SQLiteData
  import Testing

  // MANGO PATCH 26 (MonteSprout 120.22) — a row confirmed by a batch build before patch 21 is re-sent.
  //
  // Before patch 21 the batch builder archived a never-uploaded row's OUTGOING record as its
  // `lastKnownServerRecord`; a first save refused with a code that does not clear the server record
  // left a row every probe read as uploaded, patch 9's rescan included. The repair (a metadatabase
  // migration, so once per store, before the engine starts) withdraws that confirmation for every live
  // row whose archive carries no server change tag AND no modification date, and keeps the baseline.
  //
  // ⚠️ The fixture problem. The mock never gives a record a REAL change tag — it keeps its own in a
  // custom `_recordChangeTag` field — so every archive a test engine writes decodes with
  // `recordChangeTag == nil`, i.e. matches the predicate. The predicate is not weakened for that: a
  // "healthy" row here is an archive carrying a real tag, built by `serverArchive` below, which writes
  // the system fields and then CKRecord's own coder keys for the tag (`ETag`) and the modification date
  // (`RecordMtime`). Those key names are CloudKit's private archive format, so
  // `theFixtureDecodesWithARealChangeTag` pins that the fixture still produces what the hardware read
  // saw (MonteSprout 120.22: a non-nil `recordChangeTag` on every acknowledged row) — if an OS changes
  // the format, that test fails first and says why.
  //
  // Guards (neutralize in place, verified 2026-12-29):
  //   - `archivedRecordIsLocallyBuilt` returns `false` (the repair finds nothing) → the migration test,
  //     both engine tests and the predicate test go RED;
  //   - drop `AND NOT "_isDeleted"` from the repair's read → the migration test goes RED on the deleted
  //     row;
  //   - `||` for `&&` in the predicate (either one missing would do) → the predicate test goes RED on the
  //     tag-only and date-only archives.

  /// An archive of `record`'s system fields carrying a real server change tag and modification date —
  /// what an acknowledged row's `lastKnownServerRecord` holds on hardware. `nil`s write a locally built
  /// archive, the pre-patch-21 batch build's shape.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private func serverArchive(
    _ record: CKRecord,
    changeTag: String?,
    modified: Date?,
    mockChangeTag: Int? = nil
  ) -> Data {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    record.encodeSystemFields(with: archiver)
    if let changeTag { archiver.encode(changeTag as NSString, forKey: "ETag") }
    if let modified { archiver.encode(modified as NSDate, forKey: "RecordMtime") }
    // The mock's own tag, so an engine test's archive stays readable by `_SystemFieldsRepresentation`.
    if let mockChangeTag { archiver.encode(mockChangeTag, forKey: "_recordChangeTag") }
    return archiver.encodedData
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private func reminderRecord(_ id: String) -> CKRecord {
    CKRecord(
      recordType: "remindersLists",
      recordID: CKRecord.ID(
        recordName: "\(id):remindersLists",
        zoneID: CKRecordZone.ID(zoneName: "zone", ownerName: CKCurrentUserDefaultName)
      )
    )
  }

  /// Records every issue reported inside a `withIssueReporters([recorder]) { … }` scope.
  private final class SeverityRecordingIssueReporter: IssueReporter, Sendable {
    struct Report: Equatable, Sendable {
      var message: String
      var isWarning: Bool
    }
    let reports = LockIsolated<[Report]>([])

    func reportIssue(
      _ message: @autoclosure () -> String?,
      severity: IssueSeverity,
      fileID: StaticString,
      filePath: StaticString,
      line: UInt,
      column: UInt
    ) {
      let report = Report(message: message() ?? "", isWarning: severity == .warning)
      reports.withValue { $0.append(report) }
    }

    func reportIssue(
      _ error: any Error,
      _ message: @autoclosure () -> String?,
      fileID: StaticString,
      filePath: StaticString,
      line: UInt,
      column: UInt
    ) {
      let report = Report(message: "\(error) \(message() ?? "")", isWarning: false)
      reports.withValue { $0.append(report) }
    }
  }

  @Suite struct TaglessConfirmationRepairTests {
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    @Test func theFixtureDecodesWithARealChangeTag() throws {
      let coder = try NSKeyedUnarchiver(
        forReadingFrom: serverArchive(reminderRecord("1"), changeTag: "tag-1", modified: Date())
      )
      coder.requiresSecureCoding = true
      let record = try #require(CKRecord(coder: coder))
      #expect(record.recordChangeTag == "tag-1")
      #expect(record.modificationDate != nil)
    }

    /// Both must be missing: a tag alone or a date alone is a record the server has seen.
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    @Test func thePredicateNeedsBothTheTagAndTheDateMissing() {
      let record = reminderRecord("1")
      #expect(archivedRecordIsLocallyBuilt(serverArchive(record, changeTag: nil, modified: nil)) == true)
      #expect(
        archivedRecordIsLocallyBuilt(serverArchive(record, changeTag: "t", modified: Date())) == false
      )
      #expect(archivedRecordIsLocallyBuilt(serverArchive(record, changeTag: "t", modified: nil)) == false)
      #expect(archivedRecordIsLocallyBuilt(serverArchive(record, changeTag: nil, modified: Date())) == false)
      #expect(archivedRecordIsLocallyBuilt(Data([0])) == nil)
    }

    /// The upgrade, over a genuinely pre-patch-26 ledger (5.3a's migration-prefix idiom): the stuck row
    /// is withdrawn with its baseline kept; a tagged row, a queued delete, an undecodable archive and a
    /// never-confirmed row are untouched; the undecodable one is reported; a second run is a no-op.
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    @Test func theUpgradeWithdrawsOnlyTaglessConfirmations() throws {
      let metadatabase = try DatabaseQueue()
      try migrate(
        metadatabase: metadatabase,
        upTo: "Mango: carry the sent userModificationTime to the ack"
      )
      let stuck = serverArchive(reminderRecord("1"), changeTag: nil, modified: nil)
      let tagged = serverArchive(reminderRecord("2"), changeTag: "tag-2", modified: Date())
      let deletedStuck = serverArchive(reminderRecord("3"), changeTag: nil, modified: nil)
      let undecodable = Data([0])
      let baseline = Data([0xBA, 0x5E])
      try metadatabase.write { db in
        try db.execute(
          sql: """
            INSERT INTO "sqlitedata_icloud_metadata"
              ("recordPrimaryKey","recordType","zoneName","ownerName","lastKnownServerRecord",
               "_lastKnownServerRecordAllFields","serverUserModificationTime","userModificationTime",
               "_isDeleted")
            VALUES
              ('1','remindersLists','zone','owner', ?, ?, 60, 60, 0),
              ('2','remindersLists','zone','owner', ?, ?, 60, 60, 0),
              ('3','remindersLists','zone','owner', ?, ?, 60, 60, 1),
              ('4','remindersLists','zone','owner', ?, ?, 60, 60, 0),
              ('5','remindersLists','zone','owner', NULL, ?, NULL, 60, 0)
            """,
          arguments: [
            stuck, baseline, tagged, baseline, deletedStuck, baseline, undecodable, baseline, baseline,
          ]
        )
      }

      struct Ledger: Equatable {
        var archive: Data?
        var baseline: Data?
        var mirror: Int64?
        var hasLastKnownServerRecord: Bool
      }
      func ledger() throws -> [Ledger] {
        try metadatabase.read { db in
          try Row.fetchAll(
            db,
            sql: """
              SELECT "lastKnownServerRecord", "_lastKnownServerRecordAllFields",
                     "serverUserModificationTime", "hasLastKnownServerRecord"
                FROM "sqlitedata_icloud_metadata" ORDER BY "recordPrimaryKey"
              """
          ).map {
            Ledger(
              archive: $0["lastKnownServerRecord"],
              baseline: $0["_lastKnownServerRecordAllFields"],
              mirror: $0["serverUserModificationTime"],
              hasLastKnownServerRecord: $0["hasLastKnownServerRecord"]
            )
          }
        }
      }

      let recorder = SeverityRecordingIssueReporter()
      try withIssueReporters([recorder]) {
        try migrate(metadatabase: metadatabase)
      }

      let upgraded = try ledger()
      #expect(
        upgraded == [
          // Withdrawn: no confirmation, no invented mirror — and the baseline, byte for byte.
          Ledger(archive: nil, baseline: baseline, mirror: nil, hasLastKnownServerRecord: false),
          // A record the server has seen: untouched.
          Ledger(archive: tagged, baseline: baseline, mirror: 60, hasLastKnownServerRecord: true),
          // A queued delete routes by its last-known record; never re-sent as a save: untouched.
          Ledger(archive: deletedStuck, baseline: baseline, mirror: 60, hasLastKnownServerRecord: true),
          // Undecodable: no verdict, untouched…
          Ledger(archive: undecodable, baseline: baseline, mirror: 60, hasLastKnownServerRecord: true),
          // Never confirmed already: untouched.
          Ledger(archive: nil, baseline: baseline, mirror: nil, hasLastKnownServerRecord: false),
        ]
      )
      // …and reported (an error), beside one warning naming the repair's count.
      let reports = recorder.reports.value
      #expect(reports.count == 2)
      #expect(
        reports.contains {
          !$0.isWarning && $0.message.contains("1 last-known server record archive(s) could not be decoded")
            && $0.message.contains("remindersLists: 1")
        }
      )
      #expect(
        reports.contains {
          $0.isWarning && $0.message.contains("1 row(s) confirmed by a batch build")
            && $0.message.contains("remindersLists: 1")
        }
      )

      // A second run: the migrator has nothing left to run, and reports nothing.
      let again = SeverityRecordingIssueReporter()
      try withIssueReporters([again]) {
        try migrate(metadatabase: metadatabase)
      }
      #expect(again.reports.value.isEmpty)
      #expect(try ledger() == upgraded)
      // And the repair itself, run again over the repaired ledger, withdraws nothing more.
      let rerun = try withIssueReporters([again]) {
        try metadatabase.write { db in try repairTaglessConfirmations(db) }
      }
      #expect(rerun == TaglessConfirmationRepair(repaired: 0, undecodable: 1))
      #expect(try ledger() == upgraded)
    }
  }

  extension BaseCloudKitTests {
    @MainActor
    final class TaglessConfirmationRepairEngineTests: BaseCloudKitTests, @unchecked Sendable {
      private struct Confirmation: Equatable {
        var hasLastKnownServerRecord: Bool
        var hasBaseline: Bool
        var mirror: Int64?
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func confirmation(_ id: Int) async throws -> Confirmation? {
        try await syncEngine.metadatabase.read { db in
          try Row.fetchOne(
            db,
            sql: """
              SELECT "hasLastKnownServerRecord", "_lastKnownServerRecordAllFields" IS NOT NULL AS "b",
                     "serverUserModificationTime"
                FROM "sqlitedata_icloud_metadata"
               WHERE "recordPrimaryKey" = ? AND "recordType" = 'remindersLists'
              """,
            arguments: ["\(id)"]
          ).map {
            Confirmation(
              hasLastKnownServerRecord: $0["hasLastKnownServerRecord"],
              hasBaseline: $0["b"],
              mirror: $0["serverUserModificationTime"]
            )
          }
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func archive(_ id: Int) async throws -> Data? {
        try await syncEngine.metadatabase.read { db in
          try Data.fetchOne(
            db,
            sql: """
              SELECT "lastKnownServerRecord" FROM "sqlitedata_icloud_metadata"
               WHERE "recordPrimaryKey" = ? AND "recordType" = 'remindersLists'
              """,
            arguments: ["\(id)"]
          )
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func setArchive(_ id: Int, _ data: Data, levelMirror: Bool) async throws {
        try await syncEngine.metadatabase.write { db in
          try db.execute(
            sql: """
              UPDATE "sqlitedata_icloud_metadata"
                 SET "lastKnownServerRecord" = ?,
                     "serverUserModificationTime" =
                       CASE WHEN ? THEN "userModificationTime" ELSE "serverUserModificationTime" END
               WHERE "recordPrimaryKey" = ? AND "recordType" = 'remindersLists'
              """,
            arguments: [data, levelMirror, "\(id)"]
          )
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func ledgerCount() async throws -> Int {
        try await syncEngine.metadatabase.read { db in
          try Int.fetchOne(
            db,
            sql: #"SELECT count(*) FROM "sqlitedata_icloud_pendingRecordZoneChanges""#
          ) ?? -1
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func settleLedger(at expected: Int) async throws {
        for _ in 0..<200 {
          if try await ledgerCount() == expected { return }
          try await Task.sleep(for: .milliseconds(10))
        }
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func serverTitle(_ id: Int) throws -> String? {
        try syncEngine.private.database
          .record(for: RemindersList.recordID(for: id))
          .encryptedValues["title"] as? String
      }

      /// A healthy neighbour (list 2: synced, its archive carrying a real change tag) and the row under
      /// test (list 1), built into a batch with nothing sent. Returns list 1's outgoing record.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func seedHealthyNeighbourAndBuildABatch() async throws -> CKRecord {
        try await userDatabase.userWrite { db in
          try db.seed { RemindersList(id: 2, title: "Business") }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        let neighbour = try syncEngine.private.database.record(for: RemindersList.recordID(for: 2))
        try await setArchive(
          2,
          serverArchive(
            neighbour,
            changeTag: "tag-2",
            modified: Date(),
            mockChangeTag: neighbour._recordChangeTag
          ),
          levelMirror: false
        )
        try await settleLedger(at: 0)

        try await userDatabase.userWrite { db in
          try db.seed { RemindersList(id: 1, title: "Personal") }
        }
        try await settleLedger(at: 1)
        let batch = await syncEngine.nextRecordZoneChangeBatch(syncEngine: syncEngine.private)
        return try #require(batch?.recordsToSave.first)
      }

      /// What a pre-patch-21 batch build left: the outgoing record archived as the server's, the
      /// mirror levelled.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func confirmAsThePrePatch21BatchBuildDid(_ sent: CKRecord) async throws {
        try await setArchive(
          1,
          serverArchive(sent, changeTag: nil, modified: nil),
          levelMirror: true
        )
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func repair() async throws -> TaglessConfirmationRepair {
        let recorder = SeverityRecordingIssueReporter()
        let result = try await withIssueReporters([recorder]) {
          try await syncEngine.metadatabase.write { db in try repairTaglessConfirmations(db) }
        }
        #expect(recorder.reports.value.map(\.isWarning) == [true])
        return result
      }

      /// A-F1's dropped first save, as a pre-patch-21 device holds it: read as uploaded, so a restart
      /// sends nothing. The repair withdraws the confirmation (baseline kept), the next start re-sends
      /// it, and it lands. The healthy neighbour is neither touched nor re-sent.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aDroppedFirstSaveConfirmedByABatchBuild_isResentAndLands() async throws {
        let sent = try await seedHealthyNeighbourAndBuildABatch()
        await withIssueReporters([SeverityRecordingIssueReporter()]) {
          await syncEngine.handleSentRecordZoneChanges(
            failedRecordSaves: [(sent, CKError(.internalError))],
            syncEngine: syncEngine.private
          )
        }
        try await settleLedger(at: 0)
        #expect(throws: (any Error).self) { try self.serverTitle(1) }
        try await confirmAsThePrePatch21BatchBuildDid(sent)
        let neighbourArchive = try await archive(2)

        // Stuck: every reading says uploaded, and a restart sends nothing.
        #expect(
          try await confirmation(1)
            == Confirmation(hasLastKnownServerRecord: true, hasBaseline: true, mirror: 0)
        )
        syncEngine.stop()
        try await syncEngine.start()
        syncEngine.private.state.assertPendingDatabaseChanges([
          .saveZone(SyncEngine.defaultTestZone)
        ])
        syncEngine.private.state.assertPendingRecordZoneChanges([])

        #expect(try await repair() == TaglessConfirmationRepair(repaired: 1, undecodable: 0))
        #expect(
          try await confirmation(1)
            == Confirmation(hasLastKnownServerRecord: false, hasBaseline: true, mirror: nil)
        )
        #expect(try await archive(2) == neighbourArchive)

        // The next start: patch 9 selects it — and only it — and the send lands it.
        syncEngine.stop()
        try await syncEngine.start()
        syncEngine.private.state.assertPendingDatabaseChanges([
          .saveZone(SyncEngine.defaultTestZone)
        ])
        syncEngine.private.state.assertPendingRecordZoneChanges([
          .saveRecord(RemindersList.recordID(for: 1))
        ])
        syncEngine.private.state.add(
          pendingRecordZoneChanges: [.saveRecord(RemindersList.recordID(for: 1))]
        )
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(try serverTitle(1) == "Personal")
        #expect(try serverTitle(2) == "Business")
        let landed = try #require(try await confirmation(1))
        #expect(landed.hasLastKnownServerRecord)
        #expect(landed.mirror == 0)
        #expect(try await archive(2) == neighbourArchive)
      }

      /// The other shape a pre-patch-21 confirmation can hide: the first save DID land (its reply was
      /// lost). The re-send carries no change tag, the server answers with its copy, which merges
      /// against the kept baseline, and the row is confirmed — nothing lost, nothing duplicated.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aLandedFirstSaveConfirmedByABatchBuild_isConfirmedByTheServersAnswer() async throws {
        let sent = try await seedHealthyNeighbourAndBuildABatch()
        _ = try syncEngine.private.database.modifyRecords(saving: [sent])
        try await confirmAsThePrePatch21BatchBuildDid(sent)

        syncEngine.stop()
        #expect(try await repair() == TaglessConfirmationRepair(repaired: 1, undecodable: 0))
        try await syncEngine.start()
        syncEngine.private.state.assertPendingDatabaseChanges([
          .saveZone(SyncEngine.defaultTestZone)
        ])

        syncEngine.private.database.enableInsertConflictsAsServerRecordChanged()
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        #expect(try serverTitle(1) == "Personal")
        let title = try await userDatabase.read { db in
          try RemindersList.find(1).fetchOne(db)?.title
        }
        #expect(title == "Personal")
        let confirmed = try #require(try await confirmation(1))
        #expect(confirmed.hasLastKnownServerRecord)
        #expect(confirmed.hasBaseline)
      }
    }
  }
#endif
