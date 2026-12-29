#if canImport(CloudKit)
  import CloudKit
  package import Foundation
  package import GRDB
  import IssueReporting

  /// What one run of ``repairTaglessConfirmations(_:)`` found.
  package struct TaglessConfirmationRepair: Equatable, Sendable {
    /// Rows whose confirmation was withdrawn (`lastKnownServerRecord` set to NULL), so patch 9's start
    /// rescan re-sends them.
    package var repaired: Int
    /// Rows whose archive could not be decoded at all. Left exactly as they were, and reported.
    package var undecodable: Int

    package init(repaired: Int, undecodable: Int) {
      self.repaired = repaired
      self.undecodable = undecodable
    }
  }

  /// MANGO PATCH 26 — a row confirmed by a batch build before patch 21 is re-sent.
  ///
  /// Before patch 21 the batch builder archived the OUTGOING record of a never-uploaded row as its
  /// `lastKnownServerRecord`. A row whose first save was then refused with a code that does not clear
  /// the server record read as uploaded to every probe — patch 9's rescan included — and was never sent
  /// again (patch 21's ledger entry has the whole mechanism). Patch 21 stops new ones; this repairs the
  /// ones a device already holds from a pre-patch-21 build.
  ///
  /// The predicate is the archive's own: a record that has ever been through the server carries a
  /// server change tag and a modification date; a record built locally and archived with
  /// `encodeSystemFields` carries neither. Both must be missing. Read on hardware before the patch was
  /// written (MonteSprout 120.22, 2026-12-29, two iPads, 949 rows each): every acknowledged row's
  /// archive decodes with a non-nil `recordChangeTag` — created, edited, received from another device,
  /// shared-zone participant rows alike — and a locally built archive decodes with both nil.
  ///
  /// For each live row (`NOT _isDeleted` — a queued delete routes by its last-known record and is not
  /// re-sent as a save) whose archive matches:
  /// - `lastKnownServerRecord` → NULL (so `hasLastKnownServerRecord` reads 0 and patch 9's
  ///   never-confirmed half selects it at the next start);
  /// - `serverUserModificationTime` → NULL: the mirror was levelled from the unsent record, so it is
  ///   invented — junk becomes honest unknown (5.3a's rule), and the row lands in exactly patch 21's
  ///   "sent, not confirmed" state;
  /// - `_lastKnownServerRecordAllFields` is KEPT: it is the per-field merge baseline, and a first save
  ///   that did land answers the re-send with the server's copy, which must merge against it (patch
  ///   21's ⚠️ on why the baseline stays).
  ///
  /// An archive that does not decode is not a verdict on anything: it is left alone and reported
  /// (patch 2's rule — never invisible). Counts only, never a record name. A repair that found work
  /// leaves one warning-level report with the count.
  ///
  /// Runs once per store, as a metadatabase migration (the fork's once-per-store idiom, 5.3a/patch 14),
  /// so a migrated store never decodes its archives again, and it runs before the engine starts —
  /// before patch 9's rescan reads the ledger. A second run over the same rows finds nothing: a repaired
  /// row's `lastKnownServerRecord` is NULL and is no longer read.
  package func repairTaglessConfirmations(_ db: Database) throws -> TaglessConfirmationRepair {
    struct Key {
      var recordPrimaryKey: String
      var recordType: String
    }
    var stuck: [Key] = []
    var stuckTypes: [String: Int] = [:]
    var undecodableTypes: [String: Int] = [:]
    let cursor = try Row.fetchCursor(
      db,
      sql: """
        SELECT "recordPrimaryKey", "recordType", "lastKnownServerRecord"
          FROM "\(String.sqliteDataCloudKitSchemaName)_metadata"
         WHERE "lastKnownServerRecord" IS NOT NULL AND NOT "_isDeleted"
        """
    )
    while let row = try cursor.next() {
      let recordType: String = row["recordType"]
      let archive: Data = row["lastKnownServerRecord"]
      switch archivedRecordIsLocallyBuilt(archive) {
      case .some(true):
        stuck.append(Key(recordPrimaryKey: row["recordPrimaryKey"], recordType: recordType))
        stuckTypes[recordType, default: 0] += 1
      case .some(false):
        continue
      case .none:
        undecodableTypes[recordType, default: 0] += 1
      }
    }
    for key in stuck {
      try db.execute(
        sql: """
          UPDATE "\(String.sqliteDataCloudKitSchemaName)_metadata"
             SET "lastKnownServerRecord" = NULL, "serverUserModificationTime" = NULL
           WHERE "recordPrimaryKey" = ? AND "recordType" = ?
          """,
        arguments: [key.recordPrimaryKey, key.recordType]
      )
    }
    func describe(_ types: [String: Int]) -> String {
      types.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
    }
    let result = TaglessConfirmationRepair(
      repaired: stuck.count,
      undecodable: undecodableTypes.values.reduce(0, +)
    )
    if result.undecodable > 0 {
      reportIssue(
        """
        \(String.sqliteDataCloudKitFailure): \(result.undecodable) last-known server record \
        archive(s) could not be decoded while checking for rows confirmed by a batch build; left as \
        they are (\(describe(undecodableTypes))).
        """
      )
    }
    if result.repaired > 0 {
      reportIssue(
        """
        \(String.sqliteDataCloudKitFailure): \(result.repaired) row(s) confirmed by a batch build \
        before patch 21 (no server change tag) will be sent again (\(describe(stuckTypes))).
        """,
        severity: .warning
      )
    }
    return result
  }

  /// Whether an archived `lastKnownServerRecord` was built on this device and never came back from the
  /// server: no change tag AND no modification date. `nil` when the archive does not decode.
  ///
  /// Decoded with a plain `NSKeyedUnarchiver` + `CKRecord(coder:)` — the system fields only, and never
  /// through `_SystemFieldsRepresentation`, whose test-only `_recordChangeTag` is the mock's stand-in
  /// and says nothing about the real tag.
  package func archivedRecordIsLocallyBuilt(_ archive: Data) -> Bool? {
    guard let coder = try? NSKeyedUnarchiver(forReadingFrom: archive)
    else { return nil }
    coder.requiresSecureCoding = true
    defer { coder.finishDecoding() }
    guard let record = CKRecord(coder: coder)
    else { return nil }
    return record.recordChangeTag == nil && record.modificationDate == nil
  }
#endif
