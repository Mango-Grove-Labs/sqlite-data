#if canImport(CloudKit)
  import CloudKit
  import Foundation
  import IssueReporting
  import SQLiteData
  import SQLiteDataTestSupport
  import Testing

  // MANGO PATCH 27 (Media Browser 13b.0) — the record-name check rejects a name that is not ASCII.
  //
  // Upstream writes the check as `WHERE NOT <a AND b AND c>` without parentheses, and SQL reads that as
  // `(NOT (a AND b)) AND c`: `c` is "every character is one byte". So the check could only ever refuse a
  // name that IS ASCII; a name that is not was written, whatever else was wrong with it, although the
  // documentation promises `SyncEngine.invalidRecordNameError`. One that was also over 255 bytes went on
  // to `CKRecord.ID`, which raises an exception that Swift cannot catch: the write ended the process.
  //
  // Guard (neutralize in place): `WHERE NOT (…)` in `validate(recordName:)` back to `WHERE NOT …`
  // reddens `renamingAKeyToANonASCIIOne_isRefused` and then ENDS THE TEST PROCESS with that `CKException`,
  // on the long non-ASCII argument of `aRecordNameThatICloudCannotUse_isRefused`. Dropping the
  // `isValidCloudKitRecordName` filters from the two rescans in `SyncEngine` reddens both
  // `aRowAnEarlierBuildLetIn_…` tests.
  extension BaseCloudKitTests {
    @MainActor
    @Suite
    final class RecordNameValidationTests: BaseCloudKitTests, @unchecked Sendable {
      /// CloudKit's limit on a record name, in bytes.
      nonisolated private static let limit = 255
      /// What the library appends to a tag's title to name its record.
      nonisolated private static let suffix = ":tags"

      nonisolated private static let refusedTitles = [
        "café",
        "日本語",
        "🏖️",
        // Not ASCII, and in breach of another rule as well: these slipped through too.
        "_café",
        String(repeating: "é", count: limit),
        // The rules the check has always enforced.
        "_tag",
        String(repeating: "a", count: limit - suffix.utf8.count + 1),
      ]

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: refusedTitles)
      func aRecordNameThatICloudCannotUse_isRefused(title: String) async throws {
        let error = await #expect(throws: DatabaseError.self) {
          try await self.userDatabase.userWrite { db in
            try Tag.insert { Tag(title: title) }.execute(db)
          }
        }
        #expect(error?.message == SyncEngine.invalidRecordNameError)
        try await assertNothingWasWritten()
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func renamingAKeyToANonASCIIOne_isRefused() async throws {
        try await userDatabase.userWrite { db in
          try Tag.insert { Tag(title: "cafe") }.execute(db)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        let error = await #expect(throws: DatabaseError.self) {
          try await self.userDatabase.userWrite { db in
            try Tag.find("cafe").update { $0.title = "café" }.execute(db)
          }
        }
        #expect(error?.message == SyncEngine.invalidRecordNameError)
        let titles = try await userDatabase.read { db in try Tag.select(\.title).fetchAll(db) }
        #expect(titles == ["cafe"])
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: [
        "tag",
        "a_tag: with ~ punctuation",
        String(repeating: "a", count: limit - suffix.utf8.count),
      ])
      func aRecordNameThatICloudCanUse_isSent(title: String) async throws {
        try await userDatabase.userWrite { db in
          try Tag.insert { Tag(title: title) }.execute(db)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        let record = try syncEngine.private.database.record(
          for: CKRecord.ID(recordName: title + Self.suffix, zoneID: syncEngine.defaultZone.zoneID)
        )
        #expect(record.recordType == Tag.tableName)
      }

      /// A row that a build before this patch let in is already in the metadata, never confirmed. The
      /// start rescan (patch 9) is one UPDATE over every such row, so the check must not abort it: the
      /// other stranded rows still go up.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aRowAnEarlierBuildLetIn_doesNotStopTheStartRescan() async throws {
        // `write` runs as the sync engine, which the check exempts: the metadata an earlier build left.
        try await userDatabase.write { db in
          try Tag.insert { Tag(title: "café") }.execute(db)
        }
        try await userDatabase.userWrite { db in
          try Tag.insert { Tag(title: "stranded") }.execute(db)
        }
        // Only the rescan may find the row again: wait for its durable pending row, then lose it.
        var lost = 0
        for _ in 0..<200 where lost == 0 {
          lost = try await syncEngine.metadatabase.write { db in
            try db.execute(sql: #"DELETE FROM "sqlitedata_icloud_pendingRecordZoneChanges""#)
            return db.changesCount
          }
          if lost == 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(lost == 1)
        syncEngine.stop()
        let recorder = SeverityRecordingIssueReporter()
        try await withIssueReporters([recorder]) {
          try await syncEngine.start()
        }
        #expect(recorder.reports.value.map(\.isWarning) == [true])
        #expect(recorder.reports.value.first?.message.hasPrefix("1 row(s)") == true)
        syncEngine.private.state.assertPendingDatabaseChanges([
          .saveZone(SyncEngine.defaultTestZone)
        ])
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        let unconfirmed = try await syncEngine.metadatabase.read { db in
          try SyncMetadata.where { !$0.hasLastKnownServerRecord }.select(\.recordName).fetchAll(db)
        }
        #expect(unconfirmed == ["café:tags"])
      }

      /// The same for the rescan at sign-in, which is the same UPDATE over every unconfirmed row.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aRowAnEarlierBuildLetIn_doesNotStopTheSignInRescan() async throws {
        try await userDatabase.write { db in
          try Tag.insert { Tag(title: "café") }.execute(db)
          try Tag.insert { Tag(title: "waiting") }.execute(db)
        }
        await syncEngine.handleAccountChange(
          changeType: .signIn(currentUser: CKRecord.ID(recordName: "user")),
          syncEngine: syncEngine.private
        )
        syncEngine.private.state.assertPendingDatabaseChanges([
          .saveZone(SyncEngine.defaultTestZone)
        ])
        syncEngine.private.state.assertPendingRecordZoneChanges([
          .saveRecord(
            CKRecord.ID(recordName: "waiting:tags", zoneID: syncEngine.defaultZone.zoneID))
        ])
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func assertNothingWasWritten(
        sourceLocation: SourceLocation = #_sourceLocation
      ) async throws {
        let tags = try await userDatabase.read { db in try Tag.fetchCount(db) }
        #expect(tags == 0, sourceLocation: sourceLocation)
        let metadata = try await syncEngine.metadatabase.read { db in
          try SyncMetadata.fetchCount(db)
        }
        #expect(metadata == 0, sourceLocation: sourceLocation)
      }
    }
  }
#endif
