# MANGO-PATCHES — the Mango Grove Labs sqlite-data fork

This fork (`Mango-Grove-Labs/sqlite-data`) is the **org-wide vehicle for library-level fixes**
to [pointfreeco/sqlite-data](https://github.com/pointfreeco/sqlite-data). It is fully
API-compatible with upstream — patches change behavior or the dependency manifest and never
alter an upstream-declared symbol. **One sanctioned exception class: additive,
default-implemented API** (so far the two `SyncEngineDelegate` hooks of patches 12 and 13; patch 14's
defaulted `carriedServerModificationTime:` parameter is internal, not consumer-visible) — code
written against upstream compiles unchanged, and the new surface is consumed by **MangoSync**, the
org's wrapper package, never imported directly by an app. Library bugs get fixed **here**, never
re-implemented or shadowed in an app or wrapper package.

**Consumer branch: `mango/patches-1.12`** — upstream tag `1.12.0` + the patches below.
(Previous: `mango/patches-1.10` = tag `1.10.0`, `mango/patches-1.9` = tag `1.9.0`,
`mango/patches-1.6` = tag `1.6.6` — same stack, kept intact; consumer pins on them stay valid.
Rebased onto 1.12.0 on 2026-09-02; only the manifests conflicted (retuned per step 5 — the 1.12
base swaps `xctest-dynamic-overlay` for `swift-issue-reporting` 2.x in its tools-6.4 manifest and
adds the `Package@swift-6.1.swift` fallback, so consumers must move their own Point-Free
generation in the same update). Upstream 1.10.0→1.12.0 touches the `@Fetch*` observation layer,
statement caching, UUID/string decoding, collations, and tests — of `Sources/SQLiteData/CloudKit/`
only `CloudKitSharing.swift` (share saves route via `database(for:)`, upstream #409) and the
`DefaultSyncEngine` test scaffold, **neither of which any patch touches** — so all six patched
library files came through the retarget byte-identical to `mango/patches-1.10`.)

## The patches

### 1. Park + re-enqueue CASCADE child on `.referenceViolation` save (never local-delete)

*MonteSprout Phase 27.6c — the data-loss fix.*

A CASCADE parent-reference violation on a **save** means the child's parent hasn't landed in
the CloudKit zone *yet* — not that the child should be destroyed. Upstream's failed-save
handler (`SyncEngine.handleSentRecordZoneChanges`, `.referenceViolation` → `onDelete == .cascade`
branch) local-DELETEs the child, which surfaces as user rows that appear and then vanish (a
local-first data-loss bug; hit in the field by MonteSprout testers). The patch mirrors the
library's own failed-**delete** idiom instead: park the row in `UnsyncedRecordID` and re-enqueue
its `.saveRecord` so it lands once the parent syncs. `setNull`/`setDefault` FK actions keep
upstream behavior.

Deliberate consequence (owner call, 2026-07-11): on a parent that is *permanently* gone, the
child is **kept** as a local orphan rather than silently deleted — data over orphan-avoidance.

Known limitations (accepted; observability planned in the consumer's MangoSync work):

- **Unbounded re-send on a permanently-gone parent.** The park re-enqueues the child's save on
  every failure, so a child whose parent never lands re-sends and re-fails each sync round
  indefinitely (network/battery churn + a patch-2 report per round). No cap by design — a cap
  is a data-affecting policy the consumer must choose deliberately.
- **Crash-window park drop.** The re-enqueued `.saveRecord` lives in CKSyncEngine's in-memory
  state until its next serialization; if the process dies before that, the relaunch's fetch-side
  unsynced drain sees `.unknownItem` for the parked ID (the record never reached the server) and
  clears the park row without re-enqueueing. The child is then local-only with no retry until a
  force-re-upload or account-change re-enqueue. Surface via sync-health trends, don't rely on
  the park row as a durable retry ledger. *(Since patch 9 the engine-start rescan re-enqueues the
  never-confirmed child at the next launch, and since 5.3b the park's re-enqueued save also writes
  through the always-on durable ledger — the window now costs a relaunch at most.)*

### 2. Report every silently-dropped failed SAVE with its CKError

*MonteSprout Phase 27.4d — observability for the invisible failure.*

Upstream abandons several failed-save buckets (`.serverRejectedRequest`, the terminal bucket:
`.badDatabase`/`.limitExceeded`/…, and `@unknown default`) with no retry **and no signal** — a
record failing there simply never reaches CloudKit, invisibly. The patch adds a
`reportIssue(...)` naming the record type and CKError code on every such drop (diagnostic only —
control flow unchanged, no per-code special-casing). Hosts bridge IssueReporting to their
telemetry (MonteSprout: IssueReporting→Sentry) so the field failure gets a name.

Known noise: benign duplicate-record conflicts can be reported; triage before reacting.

### 3. Bound the `swift-structured-queries` range (the 1.0(12) sync outage)

*MonteSprout incident 2026-07-18 — total, silent loss of outbound sync in a shipped build.*

Upstream declares `swift-structured-queries` as `from: "0.31.0"` — **unbounded**. Tag 1.6.6 is
written and tested against **0.31.1** (its own `Package.resolved` pins exactly that), but a
consumer's SPM graph happily resolves whatever is newest. MonteSprout resolved **0.33.1**, at
which point `SyncMetadata`'s generated column decoding misaligns: the send path fails reading
every pending record's own metadata row with a bogus
`Expected column 14 ("userModificationTime") to not be NULL` (the column is `INTEGER NOT NULL`
in a STRICT table and always holds a value — `QueryCursor` reports `currentIndex - 1`, i.e.
wherever the decoder gave up, so the named column is an artefact of the misalignment).

The failure is catastrophic rather than noisy because `nextRecordZoneChangeBatch` cannot
distinguish "record is gone" from "I failed to read it" and runs
`state.remove(pendingRecordZoneChanges:)` either way — dropping the record from the upload queue
permanently. **MonteSprout TestFlight 1.0(12) uploaded nothing for six days across two testers'
devices** while the app's sync health reported "ok".

The patch: bound the range to the minor the base tag is tested against. On the 1.6.6 base that
was `.upToNextMinor(from: "0.31.1")`; on the 1.7.0 base, `.upToNextMinor(from: "0.33.2")`; on the
1.9.0 base, `.upToNextMinor(from: "0.35.0")`; on the 1.10.0 base, `.upToNextMinor(from: "0.36.0")`;
on the current 1.12.0 base it is **`.upToNextMinor(from: "0.39.1")`** (1.12.0's own
`Package.resolved` pin — upstream's floor itself moved to 0.39.1). Pre-1.0 minor bumps are breaking by
convention, so same-minor patches stay allowed and **the next minor becomes a deliberate, tested
fork upgrade** (rebase onto an upstream tag that supports it) rather than something a consumer's
resolver decides silently.

⚠️ **This is a class of bug, not a one-off.** Any unbounded `from:` in this manifest can do the
same thing to a consumer. Treat a widened range as a library change requiring the full suite.

**The audit is done (2026-09-02) — every dependency in every manifest is now bounded** (the
1.12.0 base versions the manifest three ways; all three carry the bounds — see the note at the end
of this section). It had been
owed since the 1.6.6 patch: every *other* dependency was still declared `from:` with no ceiling, and
this repo's own `Package.resolved` showed how far they drift — **GRDB was declared `from: "7.6.0"`
and resolved to 7.11.1**, the largest gap in the manifest and the one sitting closest to the storage
layer. Nothing had gone wrong there; the point is that nothing would have told us if it did.
(Tracked as item 8 of the MonteSprout incident; the work happened in this repo.)

Each range is now `.upToNextMinor(from: <the version the base tag's own Package.resolved pins>)`.
The bounds on the current 1.12.0 base (upstream's bare `from:` floor in parentheses):

| dependency | upstream declares | this fork bounds |
| --- | --- | --- |
| GRDB.swift | `from: "7.6.0"` | `.upToNextMinor(from: "7.11.1")` |
| swift-collections | `from: "1.0.0"` | `.upToNextMinor(from: "1.6.0")` |
| swift-concurrency-extras | `from: "1.4.0"` (6.0 manifest: `1.0.0`) | `.upToNextMinor(from: "1.4.1")` |
| swift-custom-dump | `from: "1.3.3"` | `.upToNextMinor(from: "1.7.3")` |
| swift-dependencies | `from: "1.9.0"` | `.upToNextMinor(from: "1.17.1")` |
| swift-issue-reporting (6.4 manifest only) | `from: "2.1.0"` | `.upToNextMinor(from: "2.1.0")` |
| swift-perception | `from: "2.0.0"` | `.upToNextMinor(from: "2.0.12")` |
| swift-sharing | `from: "2.3.0"` | `.upToNextMinor(from: "2.10.1")` |
| swift-snapshot-testing | `from: "1.18.4"` | `.upToNextMinor(from: "1.19.4")` |
| xctest-dynamic-overlay (6.1/6.0 manifests only) | `from: "1.13.0"` | `.upToNextMinor(from: "1.13.0")` |
| swift-docc-plugin | `from: "1.0.0"` | `.upToNextMinor(from: "1.5.0")` |
| swift-tagged | `from: "0.10.0"` | `.upToNextMinor(from: "0.10.0")` |

At the original 2026-09-02 audit (on the 1.10.0 base) the resolved graph was **byte-identical**
before and after: every bound was set to the version already resolved, a pure narrowing of what a
consumer's resolver *may* pick. On a retarget the bounds move WITH the base (rebase procedure
step 5) — that is the "deliberate, tested fork upgrade" the bounds exist to force, and the 1.12.0
retarget was the first one to exercise it. swift-tagged is the one exception to the "read it off
`Package.resolved`" rule — it is trait-gated (`Tagged`, off by default) and so appears in no
resolution of this package; it is bounded at its own declared floor's minor, which pre-1.0 is the
same conservative shape. xctest-dynamic-overlay gets the same treatment for the same reason on a
6.4 toolchain (only the 6.1/6.0 fallback manifests declare it, so a 6.4 resolution never pins it);
on a 6.1–6.3 toolchain it IS resolved, at 1.13.1, matching the bound's minor (this fork built on
6.3.3 until 2026-09-25; it now builds on 6.4, so the committed resolution no longer pins it).

⚠️ **Consequence, deliberately accepted: this fork now caps the minor of every shared Point-Free
dependency in a consumer's graph.** Verified against a TCA-shaped graph (TCA `from: "1.0.0"` +
swift-dependencies + this fork by path): it still **resolves** — TCA declares its own floors far
below these bounds, so no consumer hits a hard resolution failure — but the resolver can no longer
climb past the bound. (The 1.10-era note that swift-dependencies would be held at 1.14.x, showing
as a downgrade from MonteSproutKit's resolved 1.16.0, is obsolete on the 1.12.0 base: the bound is
now 1.17.x, *ahead* of that resolution — the pin will move up, not down.) That is the
intended trade: the failure mode of a bound that is too tight is a **loud** resolution error or a
visible pin move at `/mango-update` time; the failure mode of no bound is silent data loss in the
field. If a consumer ever *needs* a newer minor, the fix is a retarget here (retune, suite twice,
bump pins) — never a widened range in the app.

**Every fallback manifest carries the bounds too.** `Package@swift-6.0.swift` gained them
2026-08-15 (it had declared `swift-structured-queries` as a bare `from:` for the whole 1.9 line —
inert on the toolchains anything here builds with, but the identical hole, and nothing was watching
it). The 1.12.0 base added `Package@swift-6.1.swift`, and that one is **not** inert: the live
`Package.swift` now needs tools 6.4, so on a 6.1–6.3 toolchain (this fork's own until 2026-09-25;
it builds on 6.4 since) the 6.1 fallback is the manifest that actually resolves — it carries the full bound set, including
`xctest-dynamic-overlay` (the pre-2.0 issue-reporting package the 6.1/6.0 manifests still use where
the 6.4 manifest declares `swift-issue-reporting` 2.x). Step 5 of the rebase procedure checks all
three manifests, and `ManifestBoundsTests` watches all three.

### 4. A failed `CKAsset` download must be parked for retry, never written as `NULL`

*MonteSprout, observed 2026-07-19 (Sentry 7619718981); mechanism traced Phase 45.4; implemented
2026-08-10 on `mango/patches-1.9`.*

On the fetch path, upstream's `upsert` builder maps a record's unloadable `CKAsset` (`fileURL`
nil, or `dataManager.load` throwing on CloudKit's *temporary* asset file) to a literal `"NULL"` —
silently (only the schema-backfill builder `updateQuery` pairs its emit with a `reportIssue`).
Where the column is `NOT NULL` — as any "the bytes themselves" column will be — SQLite rejects
the row:

```
SQLite error 19: NOT NULL constraint failed: mediaBlobs.data
INSERT INTO "mediaBlobs" ("id","classroomID","data","createdAt") VALUES (?, ?, NULL, ?) ON CONFLICT…
```

The apply is per-record (each record's upsert runs inside its own `withErrorReporting` within the
shared batch write), so nothing else in the batch is poisoned — but upstream's park catch parks
only `SQLITE_CONSTRAINT_FOREIGNKEY`, so the NOT NULL failure rethrows into the reporter and the
record is gone: the change token advances, and a bytes-column record (written once, never edited)
is **never re-delivered**. A permanent local husk, one generic error report. On a *nullable*
column the same failure is worse: the emitted NULL **overwrites existing good bytes**, with zero
telemetry. Either way, a transient download failure becomes something the engine can't distinguish
from a decision — the same shape as patch 1.

The patch: `upsert` throws a dedicated `AssetDataNotLoadable` instead of emitting `NULL`, and the
apply path parks the record in `UnsyncedRecordID` (patch-1 idiom) with a `reportIssue` naming the
record type and column (patch-2 idiom). Parked ids are re-fetched in batches via
`database.records(for:)`, which downloads assets — so a transient failure gets genuine retry
semantics, and a permanently-missing server asset parks visibly (a report per round) instead of
vanishing. A consumer's NOT NULL bytes column stays load-bearing as defense in depth, but
nullability no longer decides between husk and destruction: on a failed load, no SQL is emitted at
all.

Scope note: `updateQuery` (the schema-migration backfill path) keeps upstream behavior — it
re-downloads each asset-bearing record from the server just before building its query, so its
failure window is far narrower, and no park machinery is in reach there. Extend it patch-4-style
if the backfill path ever shows the same husk.

Trigger context: observed on a device that had just crossed CloudKit Development→Production, so
the field trigger may be stale cross-environment asset references rather than a plain download
failure. The consumer carries the fleet-truth instrument either way (MonteSprout 45.4): the data
doctor's `mediaMissingBlobBytes` counts live items older than 24 h with no blob row, so a real
husk anywhere in the fleet surfaces in its `sync.heal` breadcrumb/summary.

Guard: `FailedAssetDownloadParkTests` injects a stale record straight into
`handleFetchedRecordZoneChanges` (the mock's fetch path re-materializes asset data on delivery,
so an end-to-end test can never present an unloadable asset — exactly the well-behaved path that
masked the bug), asserts park-not-husk on first delivery, old-bytes-survive on update, and
land-and-clear on the loadable re-delivery.

Full context: MonteSprout `docs/incidents/2026-07-18-metadata-decode-blocks-all-uploads.md`
§ Addendum + its `docs/DECISIONS.md` § "2026-08-10 — Phase 45.4".

### 5. A failed local clear in `deleteLocalData()` must throw, never report-and-continue

*MonteSprout incident 2026-07-20 (`resetfresh-left-local-data-cross-env`) — the false-success reset.*

Upstream's `deleteLocalData()` wraps its row-clearing write in `withErrorReporting` (and each
per-table `DELETE` in its own inner `withErrorReporting`), so every failure is swallowed into a
reported issue and the method returns as if it succeeded. The write's final statement is
`setUpSyncEngine(writableDB:)` — a throw there **rolls back the entire transaction**, undoing every
delete, while the metadatabase erase in `tearDownSyncEngine()` (a prior, non-transactional step)
stands. One swallowed failure therefore produces: clean return, sync metadata gone, **every user
row still present** — and a caller that treats "didn't throw" as "cleared" (MonteSprout's
`resetFresh`) renders a false-success report over it. Hit in the field 2026-07-20 (intermittent —
the 2026-07-25 forensic re-run on the same device cleared correctly); mechanism proven in-process
by `DeleteLocalDataFailureTests`.

The patch: both `withErrorReporting` wrappers removed — the write's failure **throws** out of
`deleteLocalData()`. On failure the engine deliberately stays stopped: the rollback removed the
sync triggers, so a running engine would silently track nothing. The library's own account-change
call site already wraps this call in `withErrorReporting`, so the automatic sign-out path keeps
upstream's report-only behavior. Consumers that need rows *verified* gone still verify (MangoSync
`SyncReset` step 4 counts rows after this call) — the patch makes failure visible; it cannot make
the clear atomic with the metadata erase.

⚠️ **Consumer note.** `SyncEngineDelegate`'s documented example (`SyncEngineDelegate.swift:55-62`)
calls this from an alert button as `Task { try await syncEngine.deleteLocalData() }` — which
discards precisely the throw this patch exists to surface. That file is untouched upstream text and
stays that way (divergence costs a rebase conflict for no behavior gain), so the correction lives
here: a consumer writing its own delegate must **handle the error**, not fire-and-forget it.

Dropping the *inner* wrapper has a second consequence worth stating: upstream could **commit a
partial clear** (table A's `DELETE` fails and is swallowed, B and C are emptied,
`setUpSyncEngine(writableDB:)` succeeds → the transaction commits with A alone intact). The patch
makes that impossible — any table's failure aborts the write and rolls back every delete. Failure
now always leaves the database *whole*, which is the better position to retry or report from.

Known limitation — **closed by patch 16** (2026-09-02):

- **A failed clear could not be retried in-process.** `tearDownSyncEngine()` dropped its triggers
  with a bare `drop()` (no `IF EXISTS`), and nothing re-creates them until a fresh `SyncEngine.init`
  — `start()` doesn't, and the only other `setUpSyncEngine` call is the one inside the write that
  just rolled back. A second `deleteLocalData()` therefore threw
  `no such trigger: sqlitedata_icloud_after_primary_key_change_on_…` out of *teardown*, before it
  ever reached the clearing write, masking the original cause; recovery was an app relaunch, not a
  retry. Under upstream this was unreachable in practice because the first failure was silent and
  nobody retried; patch 5 is what puts a caller in a position to try again. Verified by
  reproduction 2026-07-25, and now pinned as a **green** guard by
  `DeleteLocalDataFailureTests.failedClearIsRetryableInProcess`. See § 16.

- **`DeleteLocalDataFailureTests`** — pins the patched contract: `failedClearThrows` (sabotaged
  table → the call throws; rows survive the rollback; metadatabase already erased; engine left
  stopped) + `directCallClearsAndRestarts` (the happy path called directly — prior coverage only
  reached this method through the sign-out handler). Reverting the patch sends `failedClearThrows`
  red (verified 2026-07-25, on the `thrownError != nil` assertion).

### 6. An account-availability transition must park the change for retry, never drop it

*MonteSprout Phase 41.1 — the upload that never resumes.*

Upstream's failed-**save** handler puts `.notAuthenticated` and `.accountTemporarilyUnavailable` in the
terminal "give up silently" bucket (patch 2's bucket), and the failed-**delete** switch abandons them
the same way. So a change that is in flight when iCloud signs out, signs in, or has its per-app toggle
flipped is removed from the queue permanently: the send never happens, and nothing resumes it until an
app relaunch re-enqueues from the metadata ledger. Observed on hardware during MonteSprout's 1.0(15)
device matrix (2026-07-25, Sentry 7633019003): a per-app-toggle window dropped a send, the app's
"Not syncing to iCloud right now" health line lingered past restoration, and the record only landed
after a relaunch.

The patch re-enqueues instead of dropping, on both paths — the patch-1 idiom applied to a different
"a failure the engine can't distinguish from a decision" case:

- **save** → `newPendingRecordZoneChanges.append(.saveRecord(…))`, plus a report worded **"parked a
  failed record save for retry across an account transition"** — deliberately distinct from patch 2's
  "dropped … with no retry" so a host's telemetry can tell an abandoned record from a retried one.
  Metadata is left alone (no `clearServerRecord()`): the server's copy is unknown, not stale.
- **delete** → `state.add(pendingRecordZoneChanges: [.deleteRecord(…)])`. Silent, because upstream
  reports nothing on this path (patch 2 covers saves only) and the branch runs inside the enclosing
  write. Without it, a delete abandoned in a transition leaves the record alive in the zone and the
  next fetch resurrects the row the user deleted.

**Scoped to the two transition codes only** (patch 17 later parks `.quotaExceeded` as its own case,
with its own collapsed report). A genuinely restricted or revoked account
(`.managedAccountRestricted`, `.permissionFailure`, …) keeps upstream's give-up behavior — retrying
those forever is churn that can never succeed. This is also why the retry is *cheap* where patch 1's
is not: CKSyncEngine pauses automatic sync while the account is unavailable, so the parked change
generally waits rather than re-failing every round.

**Not a cross-account leak** (examined 2026-07-25). A parked change cannot follow the user to a
different iCloud account: the pending set is persisted as CKSyncEngine's `stateSerialization` *in the
metadatabase*, and the account-change path's `tearDownSyncEngine()` calls `metadatabase.erase()` — so
the delete-local-data route discards it, while the keep-local-data route re-uploads every local row to
the new account by design anyway.

Known limitations (accepted):

- **A report per retry round.** While a transition lasts, each round that re-fails re-reports. That is
  the deliberate trade against patch 2's invisibility; triage on the wording, not the count.
- **In-memory until serialized — closed by 5.3b.** Originally: the re-enqueued change lived in
  CKSyncEngine's state, so a process death before its next serialization lost the retry (the 1.0(16)
  matrix proved the relaunch did NOT heal on the 1.9 base). Since 5.3b the park's re-enqueue writes
  through the always-on durable ledger — save and delete halves both — and the start drain re-enqueues
  it after any crash; § 9's rescan additionally covers the never-confirmed and stamped-mirror-behind
  shapes.
- **Neither half fixes the host's health signal.** The lingering "not syncing" line is a consumer
  concern (MonteSprout 41.1b), not something the library can clear.

- **`AuthTransitionRetryTests`** — pins the patched contract by injecting failures directly into
  `handleSentRecordZoneChanges` (the `DroppedSaveReportingTests` idiom): both transition codes
  re-enqueue their save, `.notAuthenticated` re-enqueues its delete, and the scope boundary holds in
  both directions (`.limitExceeded` and `.managedAccountRestricted` still drop, save and delete —
  `.quotaExceeded` was the save-side example until patch 17 moved it into the parked set, with its
  own tests in the same file). Reverting the patch sends the three retry tests red and leaves the
  boundary tests green (verified 2026-07-25).

### 7. Mirror the server record's `userModificationTime` into a column

*MonteSprout Phase 41.2b — make an unsent **edit** countable.*

The characterization below proves the blind spot: every consumer count for "waiting to upload" is derived
from `lastKnownServerRecord`, so an **update to an already-synced row** reads as confirmed while its save is
unsent. The comparison that sees it — the metadata's `userModificationTime` versus the server record's own —
had no SQL form, because that value lives in the record's `encryptedValues` and only the all-fields archive
carries it. Reading it meant unarchiving a `CKRecord` per row.

The patch adds **`serverUserModificationTime` (INTEGER, nullable)** to the metadata table and keeps it beside
the archive. `nil` = never reached the server; equal to `userModificationTime` right after a round trip;
**less than** it exactly while a local edit is unsent. So the probe is an ordinary predicate:

```sql
SELECT count(*) FROM "sqlitedata_icloud_metadata"
 WHERE "lastKnownServerRecord" IS NOT NULL
   AND "serverUserModificationTime" < "userModificationTime"
   AND "_isDeleted" = 0
```

Two properties make the mirror trustworthy rather than another thing to drift:

- **One funnel.** Every write of `lastKnownServerRecord` goes through `setLastKnownServerRecord` (plus the
  single insert in `upsertFromServerRecord`), so both are set in the same statement — including the
  **clearing** case, where a nil record nils the mirror rather than leaving a stamp that would read as "in
  sync" with a server copy that no longer exists.
  **Restated by patch 21:** the funnel is for `lastKnownServerRecord` — the *confirmation*. Its values
  twin `_lastKnownServerRecordAllFields` has one writer outside it, the batch build's baseline for a row
  with no confirmed server copy (§ 21). So `_lastKnownServerRecordAllFields` set with
  `lastKnownServerRecord` NULL reads **sent, not confirmed**; the mirror stays NULL there, and
  `lastKnownServerRecord`, `hasLastKnownServerRecord` and `serverUserModificationTime` are first set by
  an ack or a fetch, never by building a batch.
- **A new migration, never an edit to the released one** — the DEBUG `hasSchemaChanges` assertion exists to
  enforce exactly that. `"Mango: mirror the server userModificationTime"` adds the column and backfills
  `= userModificationTime` for rows that already have a server record. That backfill **assumes those rows are
  in sync at migration time**: we cannot know better without unarchiving every blob, it is right for every
  row that isn't mid-edit, and a wrong guess self-corrects on that row's next round trip.

⚠️ **Rebase note.** This is the first Mango patch that touches the **metadatabase schema**. Keep the
migration registered *after* upstream's, keep its name byte-stable (a rename re-runs it and the `ALTER`
fails), and re-record inline snapshots after a rebase — the column appears in every `SyncMetadata` dump.

- **`UnsentUpdateVisibilityTests`** — pins the mirror end to end (nil before first upload · equal after a
  round trip · behind while an edit is unsent, with the SQL predicate counting exactly 1 · level again once
  it lands) and that clearing the server record clears the mirror, driven through the real
  `.serverRejectedRequest` path. **Read via SQL, never via the archived record** — a mirror test that reads
  the thing being mirrored passes with the patch reverted (caught by the vacuity guard, 2026-07-25).

**F2 amendment (fixed 2026-08-15; found in the field as MonteSprout's 1.0(16) matrix F2):** on real
CloudKit the mirror **false-positived on every uploading device** — each ledger read exactly its own
uploaded-row count as "unsent", forever (four data points, 234/9/1/176; downloaded rows always clean;
`docs/incidents/2026-08-15-device-matrix-1.0.16.md` in the consumer repo). Verified before patching, per
the plan's contract: the suspect reproduced exactly — a save ack **without the encrypted custom fields**
(what real CloudKit delivers; the mocked container echoes full records, which is why the suite stayed
green) flows `handleSentRecordZoneChanges` → `refreshLastKnownServerRecord` → `setLastKnownServerRecord`,
and `CKRecord.userModificationTime`'s `?? -1` getter fallback landed in the mirror. The fix, in the
funnel: **only mirror a stamp the record actually carries** — a stampless record leaves the mirror and
the local-stamp max-bump untouched (unknown stays NULL, never an invented time; a slim re-ack can no
longer stomp a previously-correct stamp), while a nil record still nils the mirror. Same discipline the
fetch path always had (`upsertFromServerRecord`'s top guard). Field consequence: the mirror reads NULL
rather than false-positiving where CloudKit acks stay slim — honest, and exactly what § 9's targeted
rescan predicate needs to not degrade into a blanket reupload. Guarded by the two `aStamplessAck…` /
`aStamplessReAck…` tests in `UnsentUpdateVisibilityTests` (verified red on the unpatched funnel,
2026-08-15, on the `-1` mechanism itself).

### 8. A read failure in the send path is parked, never mistaken for a deletion

*MonteSprout incident 2026-07-18, item "the guard is arguably wrong" — the amplifier behind the
1.0(12) outage; implemented 2026-09-02 on `mango/patches-1.10`.*

`nextRecordZoneChangeBatch` builds every outgoing record from two reads — the record's `SyncMetadata`
row, then the user-table row itself — and upstream ran both through `withErrorReporting(…) ?? nil`,
dropping the pending change on `nil`. That `nil` is reached by **two different facts**: "the read
threw" and "there is no such row". Conflating them is what turned the 0.33.1 decode bug into six
days of *silent, unrecoverable* data loss rather than a visible error — the record left the upload
queue permanently, its shape never changed, and nothing ever put it back.

Patch 3 removed the trigger that era actually hit. This patch removes the amplifier, so the next
read failure — a schema change, a corrupt row, a lock timeout, a cancellation — costs a retry
instead of the record: on a **throw**, the provider returns `nil` for this batch while leaving the
`.saveRecord` in CKSyncEngine's state *and* in 5.3b's durable ledger, so the very next send retries
it (and a process death in between is covered by the ledger's start drain). Only a genuinely absent
row still runs `state.remove(pendingRecordZoneChanges:)` + `clearPersistedPendingRecordZoneChanges`
— an absent row really is a deletion, and a record that never leaves the queue is its own bug.

Both reads are patched, not just the metadata one the incident hit: they sit two statements apart in
the same closure with the identical shape, and a corrupt user row (the decode class the incident
*was*) fails at the second.

⚠️ **The distinction cannot be recovered at the call site.** `withErrorReporting`'s
optional-returning overload **flattens `R??` to `R?` itself** (xctest-dynamic-overlay
`ErrorReporting.swift`), so upstream's `?? nil` was a no-op and no unwrapping there could tell the
two apart. Both sites are therefore written as an explicit `do`/`catch` that re-reports through
`reportIssue(error, .sqliteDataCloudKitFailure)` — identical telemetry, minus the flattening. Never
"simplify" them back onto `withErrorReporting`: it silently restores the outage shape.

Known limitation (same shape as patch 1's, deliberately): a **permanently** unreadable row re-enters
the batch builder on every send round and reports each time, with no cap. A cap is a data-affecting
policy the consumer chooses; loud-and-retrying beats silent-and-gone.

Guard: `ReadFailureParkTests` injects each failure as a corrupt row — a garbage
`_lastKnownServerRecordAllFields` blob (`NSKeyedUnarchiver` rejects it) for the metadata read, an
unparseable `dueDate` string for the user-table read — and asserts the change is still queued, the
ledger row still present and the server still stale, then that the repaired send delivers the edit.
`anAbsentMetadataRowStillLeavesTheQueue` pins the boundary that must not drift. Vacuity-verified in
the 5.3a style (neutralize in place, not `git revert`): re-adding the drop to either `catch` turns
that branch's test red and leaves the other green.

(Numbering note: this item briefly shared the number 4 with the asset-park patch while both were
unwritten; the asset patch kept 4 on implementation, this one moved to 8.)

### 9. A stranded row is rescanned at engine start (never a blanket reupload)

*MonteSprout F10 (the 1.0(16) matrix's hard failure); implemented 2026-08-15 on `mango/patches-1.9`.
Evidence + timeline: the consumer's `docs/incidents/2026-08-15-device-matrix-1.0.16.md`.*

The stranding mechanism: while the engine runs, a local write's pending save lives **only in
CKSyncEngine's in-memory state** (the durable `PendingRecordZoneChange` rows are written only while the
engine is *stopped*, and drained at the next start). A process death inside that window loses the change
— and on the 1.9 base nothing at `start()` rescanned the ledger, so the row stayed stranded silently and
permanently: `pending=0` honest-but-blind, recovery only by a manual `forceFullReupload`. Patch 6's
in-memory park shares the window (its "degrades to today's behavior, never worse" note undersold this:
after the force-quit, account restoration demonstrably ran and did not help, and relaunch no longer
healed as it had on the 1.0(15)/1.6.6 base).

The patch: `start()` runs `enqueueStrandedRecordsForCloudKit()` (right after the durable pending-table
drain) — the same no-op-update idiom as the account-change path's `enqueueUnknownRecordsForCloudKit`,
with the **targeted** predicate: live rows (`NOT _isDeleted`) that are **never confirmed**
(`lastKnownServerRecord IS NULL`) or **mirror-behind** (`serverUserModificationTime <
userModificationTime`, patch 7's column — which is why this depends on the § 7 F2 amendment: a flooded
mirror would turn "targeted" into the blanket reupload the consumer explicitly ruled out, and a **NULL
mirror is "unknown", never a trigger** — SQL's `NULL < x` semantics are load-bearing in the predicate).

Scope notes (the rescan's own bounds; both closed by the 5.3 follow-ups below):

- **The rescan itself never touches deletes** (`NOT _isDeleted` — its no-op-update idiom emits a *save*
  per selected row; a tombstone would resurrect). A stranded DELETE is covered by the 5.3b ledger
  instead.
- **Mirror-behind is inert where acks stay slim.** On real CloudKit a confirmed row's mirror stays NULL
  (F2 amendment), so the mirror-behind half fires only where acks carry stamps; the never-confirmed half
  is the rescan's field workhorse — and the slim-acked-edit shape is covered by the 5.3b ledger.

**5.3 follow-ups (both landed 2026-08-15, from the consumer review of this patch):**

- **5.3a — the legacy `-1` sentinel loop.** Pre-amendment rows hold mirror `-1`, which this patch's
  predicate selects at every start while a slim ack never repairs it: an upgraded device would
  blanket-reupload its whole dataset per launch. Fixed by the metadatabase migration `"Mango: null the
  legacy -1 mirror sentinels"` (registered after patch 7's, name byte-stable) — junk becomes honest
  unknown, real stamps and never-confirmed NULLs untouched. Guarded by `LegacySentinelMigrationTests`
  (a genuine pre-upgrade ledger built via the migration-prefix `upTo:` test hook, red-verified without
  the migration) plus the every-start loop characterization.
- **5.3b — the durable pending ledger is ALWAYS-ON.** Upstream wrote the `PendingRecordZoneChange`
  table only while the engine was stopped and wiped it at every start after draining — so a change made
  while running lived solely in CKSyncEngine's memory until its next serialization (the F10 window).
  Now: `didUpdate`/`didDelete` persist on every local change (still via a Task — the trigger cannot
  write re-entrantly from inside the user's transaction, so a crash before the Task lands degrades to
  the old behavior, never worse) · every sent outcome clears its rows, matched by decoding (the archiver
  blob is not byte-stable) · the failure handlers' re-enqueues (patches 1 and 6) write through, making
  the parks crash-durable · the batch builder's drop-forever sites clear (an absent record must leave
  the ledger too, or the start drain resurrects it each launch) · the start wipe is gone — rows persist
  until resolution and the drain's duplicates are absorbed by the engine state's set semantics. The
  fetch-side unsynced drain stays on `UnsyncedRecordID` (already durable, deliberately not duplicated).
  Guarded by `DurablePendingLedgerTests`, kill-restart-shaped for both S5 shapes the rescan cannot see
  (a killed edit on a slim-acked NULL-mirror row · a killed DELETE) plus the clears-on-resolution
  lifecycle contract. Known cost (accepted): the persist runs one small async write per changed row,
  so a bulk operation (a wide cascade delete) pays a burst of tiny ledger writes that upstream paid
  only while stopped — batching this into the trigger itself is upstream's own standing TODO.

- **`EngineStartRescanTests`** — pins the patched contract kill-restart-shaped (`stop()` discards the
  engines and their in-memory pending state, the same loss a force-quit produces, while the durable
  table stays empty because the engine was running): a killed never-confirmed save is re-enqueued at
  start and lands; a killed unsent edit is re-enqueued via the mirror and catches up; and the boundary —
  an in-sync row and a slim-ack NULL-mirror confirmed row are NOT re-enqueued (targeted, never blanket).
  Reverting the patch sends the two rescan tests red (verified 2026-08-15) and leaves the boundary test
  green.

### 10. Lock contention on the metadatabase must be waited out, never fatal

*Found reviewing the 1.10.0 retarget (2026-08-15); implemented the same day on `mango/patches-1.9`.
It is the fix for the two `AccountLifecycleTests` failures 5.3b left behind and the retarget recorded
as "pre-existing and unexplained".*

The metadatabase file has **two writers**: the library's own connection (`defaultMetadatabase`) and the
host's connection, which reaches the same file through the attached `sqlitedata_icloud` schema. Before
5.3b the host side wrote there rarely; **since 5.3b it writes on every local change** — the always-on
pending ledger runs through `userDatabase.write` — so the two contend routinely rather than never.

Neither side was set up to survive that:

- **The library's connection** is built from a fresh `Configuration()`, which copies only
  `observesSuspensionNotifications` from the host's and therefore leaves GRDB's default
  `busyMode = .immediateError` in place. A few milliseconds of ordinary contention became an outright
  `SQLITE_BUSY`.
- **The ledger writes** go through the host's connection, whose busy behavior the library does not own.
  A host that never hardened it (upstream's default; MangoSync hardens to `.timeout(5)`) fails
  instantly — and the first fix makes that *more* likely, because the library's connection now waits
  for the lock and then takes it instead of giving up.

Either failure is swallowed by the `withErrorReporting` around the persist, so the row silently loses
the durability 5.3b exists to give it — degrading to exactly the pre-5.3b behavior patch 9's F10 fix
was written to prevent — plus one reported issue per occurrence in the host's telemetry.

The patch, both halves in `CloudKit/Internal/MetadatabaseBusyMode.swift` (a **new Mango-owned file**, so
the cost inside upstream's own files is one line at each of three call sites):

- `mangoMetadatabaseBusyMode(inheriting:)` — inherit whatever the host chose (a `.timeout`, or a
  `.callback` the host means), and upgrade only the `.immediateError` default to `.timeout(5)`. An
  internal database the library solely owns has no reason to prefer an instant failure to a bounded wait.
- `mangoRetryingTransientContention(_:)` — bounded retries (25/50/100 ms) around the persist and the
  clear, for `SQLITE_BUSY`/`SQLITE_LOCKED` only; anything else rethrows immediately. Mirrors the
  host-side idiom in MangoSync's `Fetch.loadRetrying`. The sleeps use `Task.sleep`, **not**
  `\.continuousClock` — this runs inside the library's own persist `Task` and the suite injects a
  `TestClock` that nothing advances, so riding that clock would hang the suite instead of retrying.

Known limitation (accepted): retries are bounded, so a pathologically long writer still ends in the
swallowed-failure path. That is the pre-existing behavior, not a new one.

- **`MetadatabaseBusyModeTests`** — pins the decision (default upgraded, host's own choice inherited
  verbatim), that waiting *actually happens* (a second connection holds the write lock for 250 ms and
  the metadatabase write survives it), and the wiring (an engine built the ordinary way ends up with a
  waiting connection). Neutralizing `mangoMetadatabaseBusyMode` to return its argument sends three of
  the four red; the inheritance test stays green by construction.
- **`AccountLifecycleTests.signInUploadsLocalRecordsToCloudKit_SkipExistingCloudKitRecords`** and
  **`createSharedRecordWhileSoftLoggedOut`** are the end-to-end guard: they fail with
  `SQLite error 5: database is locked` on the 5.3b base and pass with this patch. Their history is the
  reason the rebase procedure now says an unexplained failure is a finding, not a baseline: they were
  first recorded as "pre-existing, fails the same way on the previous branch" — true, and misleading,
  because 5.3b had introduced them one commit earlier. **A failure that also fails on the previous
  branch is pre-existing; that is not the same as being upstream's.** Running them against a clean
  checkout of the base tag (where they pass) is what separates the two.

### 11. `deleteShare` must read the root record from the record's own database, never `privateCloudDatabase`

*MonteSprout Phase 51.1 — participant readiness; evidence: the consumer's
`docs/research/2026-08-17-collaboration-readiness-audit.md` § 5.4.*

When a `cloudkit.share` record's deletion arrives in a fetch (the owner stopped sharing, or the
participant tapped `UICloudSharingController`'s "Remove Me"), `handleFetchedRecordZoneChanges`
routes it to `deleteShare(shareRecordID:)`, which re-fetches the share's **root record** to
refresh the metadata and clear the cached share. Upstream reads that root record from
`container.privateCloudDatabase` unconditionally — but on a **participant** device the root
record lives in a zone owned by someone else, i.e. in the **shared** database. The read throws
`.zoneNotFound`, the call site's `withErrorReporting` swallows it into a reported issue, and the
stale share (with its participant list) stays cached in `SyncMetadata.share` forever. Every
participant-side share teardown hits this; it is why "Remove Me" silently fails.

The patch is one line: route through `container.database(for: rootRecordID)` (the existing
owner-name router the asset re-fetch path already uses) instead of `privateCloudDatabase`.
Owner-side behavior is unchanged — an owned zone's `ownerName` is `CKCurrentUserDefaultName`,
which routes to the private database exactly as before.

Known limitation (accepted): on real CloudKit a participant who was *removed* may have already
lost read access to the shared zone by the time the deletion is processed — the re-fetch then
throws there too, and the share stays cached until the zone purge that follows deletes the whole
metadata row. The patch fixes the mechanism the library controls (the wrong database); the
real-device teardown ordering is 51.14's device pass to observe.

- **`ParticipantShareDeletionTests`** — accepts an externally-owned share (the `acceptShare`
  idiom), then delivers the share record's deletion on the shared engine and asserts the cached
  share is cleared, the server record stays known, no issue is reported, and the local row
  survives (the share cache is the only thing touched). Red-verified pre-patch 2026-08-17: the
  wrong-database read surfaces as the recorded `.zoneNotFound` (CKError 26) issue plus the stale
  cached share.

### 12. A zone deletion/purge notifies the delegate before the local purge

*MonteSprout Phase 51.1 — the prerequisite for any revocation UX; same evidence base as § 11.*

`handleFetchedDatabaseChanges` reacts to a zone-level `.deleted`/`.purged` event by hard-deleting
every local row in that zone (and, downstream, the FK cascades a consumer schema hangs off those
rows). For a participant whose share was revoked this is **silent annihilation**: upstream's
`SyncEngineDelegate` has exactly one method (`accountChanged`), so no event fires, nothing can be
shown to the user, and nothing can be cleaned up alongside the purge (a consumer's private-table
rows cascade away locally while their CKRecords orphan in the consumer's own private zone).

The patch adds one **additive, default-implemented** delegate method — the fork's first public
API addition (see the preamble; MangoSync's `SharedZoneLifecycle` is the consumer):

```swift
func syncEngine(
  _ syncEngine: SyncEngine,
  willDeleteRecordsInZone zoneID: CKRecordZone.ID,
  scope: CKDatabase.Scope,
  reason: CKDatabase.DatabaseChange.Deletion.Reason
) async
```

Called once per `.deleted`/`.purged` zone **before** the purge write, while the zone's rows are
still readable — so the consumer can snapshot what it needs (a room name for the notice) and
schedule its own cleanup. Observe-only: the purge runs regardless (the zone is already gone
server-side). It fires for both scopes — a consumer distinguishes via `scope` (`.shared` = a
zone shared with the current user); `.encryptedDataReset` re-uploads rather than deletes and
does not notify. The default implementation is a no-op, so upstream-shaped delegates compile
and behave unchanged.

- **`ZonePurgeDelegateTests`** — a shared-zone purge delivers exactly one notice (zone, owner,
  `.shared`, purge) and a probe run *inside* the hook still sees the zone's rows, while the rows
  are gone after the handler returns; and `.encryptedDataReset` stays silent with rows intact.
  Red-verified pre-patch 2026-08-17 (zero notices; the boundary test green by construction).

⚠️ **Patch 12 alone does not deliver the revocation it was built for — see patch 13.** On real
CloudKit a revoked participant never receives a zone deletion; the whole hook was reached only by
the purge case (a zone the owner deleted outright).

### 13. A revoked participant is told by RECORD deletions, not a zone deletion

*MonteSprout Phase 55.2b — the fix round the first two-account device session forced; evidence:
the consumer's `docs/research/2026-08-23-two-account-session-findings.md` finding **F13**.*

Patch 12 hangs the revocation signal off `handleFetchedDatabaseChanges`, on the assumption that
losing access to someone else's record arrives as a zone deletion/purge. Instrumented on hardware
over three consecutive revocations, it does not. The zone belongs to the **owner** and survives; the
participant's shared engine gets `fetchedDatabaseChanges: ✅ Modified zone` followed by
`fetchedRecordZoneChanges: 🗑️ Deleted <rootRecordType> <root>`, `🗑️ Deleted cloudkit.share`. So
`willDeleteRecordsInZone` never fired, the library hard-deleted the root record (and the consumer
schema's `ON DELETE CASCADE` took the entire hierarchy with it) with **no event of any kind**, and
the notice the consumer builds on that hook could not be minted. Patch 12's hook was only ever
reachable for the zone-purge case — an owner deleting a whole zone — which is not what stopping a
share does.

The patch adds a **second** additive, default-implemented delegate method — the fork's only other
API addition after patch 12's — and fires it from the top of `handleFetchedRecordZoneChanges`
(`notifyRevokedShareTeardown`), once per zone, ahead of every local delete below it:

```swift
func syncEngine(
  _ syncEngine: SyncEngine,
  willDeleteSharedRootRecords rootRecordIDs: [CKRecord.ID],
  inZone zoneID: CKRecordZone.ID
) async
```

**Why a new method rather than reusing the zone hook — the review's own finding.** The obvious fix
(fire `willDeleteRecordsInZone` for the share's zone) is wrong, and destructively so. One owner zone
holds **every** hierarchy that owner shares out of it, so a participant given two records from the
same zone sees them in ONE shared zone; revoking one says nothing about the other. A zone-granular
notice would tell a consumer to sweep the record it still has — announcing a loss that did not
happen and deleting the local rows it hangs off that record (in MonteSprout: a co-teacher's own
private notes about a classroom she still has). The signal has to name the roots that actually went.
The default implementation is therefore a **no-op, never a forward to the zone hook**, for the same
reason: silence until a consumer adopts is recoverable, a zone-wide sweep is not.

Three properties carry the correctness, each with a test that fails without it:

- **`.shared` scope only.** The identical pair of deletions reaches the **owner's private** engine
  when *she* stops sharing. Notifying there tells a lead her own room was taken away — the exact
  mirror of the bug. Nothing else separates the two events.
- **Roots only, never any row in the zone.** A deletion is a teardown only if it *is* a root this
  device holds a share for, or *is* that root's cached `cloudkit.share`. Anything else — the owner
  deleting one child row inside a still-shared room — is silent.
- **Both halves, because CloudKit may split the pair across fetch batches.** If only the root
  arrives, the notice must be minted then: by the time the share's deletion turns up in a later
  batch the record and everything readable about it are already gone, which is the same silent
  annihilation one batch further along.

The shared-root set is read from `SyncMetadata.where(\.isShared)` and matched in Swift (the share is
an archived blob — the same reason `deleteShare` reads it that way). Observe-only, like patch 12: the
deletions run regardless. An unreadable metadatabase reports through `withErrorReporting` and
notifies nothing — there is no honest partial answer, since both halves are identified by that read.

- **`SharedRecordRevocationDelegateTests`** — the revocation pair notifies once, naming the root,
  with a probe *inside* the hook proving the row is still readable and gone after it returns; a
  root-only batch still notifies; **one of two rooms in a zone names only the revoked root** while
  the other room's rows survive; an ordinary child deletion in a still-shared zone stays silent; and
  the owner's own unshare (same two records, private scope) stays silent. Red-verified pre-patch
  2026-08-23 (positive tests at zero notices). ⚠️ The negative tests are **green by construction
  pre-patch**, so each was separately proven non-vacuous by mutating the shipped patch: dropping the
  scope guard reddens the owner's-unshare test; matching by zone instead of by root reddens both the
  child-deletion test and the two-rooms test. An earlier draft of the private-scope test deleted an
  *unshared* record and passed with the scope guard deleted — the share is created in it on purpose.

**Consumer notes (not library concerns).** (a) Patch 13 is **inert until a consumer implements the
new method** — MangoSync's `SharedZoneLifecycle` and its host both need the record-granular shape,
so bumping the pin alone does not restore a revocation notice. (b) A participant who leaves
voluntarily produces this same event shape, so a host that shows "you were removed from X" will show
it after her own tap unless it suppresses the notice for a leave it initiated.

### 14. A write the SYNC ENGINE performed is not a user modification

*MonteSprout Phase 55.2b-2 — the second cut blocker from the first two-account device session;
evidence: the consumer's `docs/research/2026-08-23-two-account-session-findings.md` finding **F4**
(iPhone 0 → 180 unsent edits the moment a room was shared; iPad 174 → 354 on the next relaunch —
both ≈ the device's entire row set, while a Console three-way count proved the data intact).*

The user tables' `after_update` trigger maintains the metadata row, and it is the one metadata
trigger with **no `isSynchronizing` guard** — deliberately, because the zone/parent columns it keeps
must follow the server. But it also stamped `userModificationTime = currentTime()`, and that fires
for the sync engine's own apply write just as it does for a user's edit. So applying a fetched record
left the local stamp at the **wall clock** while patch 7's mirror was stamped from the **server
record**, permanently behind it. Every already-present row the server re-delivered then satisfied
`serverUserModificationTime < userModificationTime` forever. Sharing is what made that the whole
device: it re-delivers every record in the zone.

Two halves, each independently guarded:

- **The trigger stamps only a user's write.** `userModificationTime` becomes
  `CASE WHEN isSynchronizing THEN userModificationTime ELSE currentTime() END` — the guard is on that
  one column rather than on the trigger, so the zone/parent maintenance above it is untouched. This
  also makes the ledger agree with the engine: a sync-applied write enqueues no save (the metadata
  callback trigger is `!isSynchronizing`), so it must not read as one waiting.
- **The mirror records the stamp the server record CARRIED.** `upsertFromServerRecord` forces the
  record's stamp up to the local one (`serverRecord.userModificationTime =
  metadata.userModificationTime`) so the merged row can be re-uploaded; mirroring *that* would
  declare an **already-unsent
  local edit settled** the moment any server record for its row arrived — the first fix alone opens
  exactly that hole. The pre-force value is captured and passed to `setLastKnownServerRecord`, whose
  new `carriedServerModificationTime:` parameter defaults to nil so every save-ack caller keeps
  reading the record itself (there it *is* the server's copy verbatim).

**A repair migration, for the same reason 5.3a needed one.** Rows applied under the old trigger hold
a mirror stranded behind a wall-clock stamp, and patch 9's start rescan selects exactly that
predicate — so an upgraded device would re-enqueue its whole downloaded dataset on **every launch**,
the 5.3a loop rebuilt out of two individually-correct patches. `Mango: null mirrors stranded by the
pre-patch-14 apply path` nulls them: at upgrade time a behind-mirror cannot be told from a genuine
unsent edit, so junk becomes honest **unknown** rather than an invented "in sync" stamp (patch 7's
rule). The true positives it also clears are not unguarded — 5.3b's durable pending ledger carries a
stranded save across the launch, and the mirror re-fills on that row's next apply. A NEW migration,
never an edit to a released one.

- **`UnsentUpdateVisibilityTests`** gains three: a re-delivered record leaves the count at 0 with the
  mirror still describing the server's copy; an edit made **after** an apply still counts 1 (the
  discriminator keeps discriminating); and an **already-unsent** edit survives an older server record
  arriving for the same row (the merge keeps the local value and the count stays 1).
  **`LegacySentinelMigrationTests`** gains the upgrade case (stranded → NULL; a *level* mirror and a
  never-confirmed NULL untouched).
- **Guards, verified 2026-08-23 in the 5.3a style — neutralize the mechanism in place, never revert
  the commit.** Restoring the bare `$currentTime()` in the trigger reddens the first two and only
  those (plus `TriggerTests`' generated-SQL snapshot, expected); dropping the
  `carriedServerModificationTime ??` reddens the already-unsent test and only that; `WHERE 0` in the
  migration reddens the migration test while 5.3a's stays green. ⚠️ The 5.3a fixture's non-sentinel
  row was moved to a **level** mirror (60/60): a behind-mirror there is nulled by this migration
  further down the migrator and said nothing about 5.3a's `= -1` specificity either way.
- ⚠️ **Rebase note.** Same class as patch 7 — re-record `TriggerTests`' inline snapshot after a
  rebase (13 `userModificationTime = …` lines), and keep this migration registered second-to-last
  (patch 15's took the last slot).

**Residual — closed by patch 15.** A row that arrived by **fetch** carries a real mirror stamp; edit
it, upload it, and nothing *in the ack* can level the mirror again — real CloudKit's save ack carries
no encrypted fields, and patch 7's F2 rule (never invent a stamp) correctly refuses it. That row read
as an unsent edit after its edit had landed, and patch 9 re-enqueued it once per launch. Patch 14
shrank the loop from *every fetched row* to *fetched-and-locally-edited* rows; § 15 below closes it,
by keeping the stamp the **sent** record carried across the batch → ack boundary.

### 15. The stamp the SENT record carried survives to its ack

*MonteSprout Phase 55b.7 — patch 14's residual, tracked here as Phase 10.2. Not a cut blocker: it
costs a bounded re-upload of rows the server already holds, never data.*

Patch 14 left one shape standing. A mirror that sits **behind** its row's local stamp can only be
levelled by something that knows the stamp on the server's copy, and there are exactly two candidates:
a fetch (which carries it, and is what levels a re-delivered row) or the save ack. Real CloudKit's
save ack has no encrypted fields on it at all, so it carries no stamp — and patch 7's F2 rule rightly
refuses to invent one from the `?? -1` getter fallback. So a row that arrived by fetch, was edited
locally and had that edit accepted by the server kept reading as an unsent edit forever, and patch 9's
start rescan re-enqueued it once per launch.

The stamp is not unknown, though. **This device stamped the record it sent**, in the batch builder,
which is the one place that knows. The patch writes it down there and moves it on the outcome:

- **`sentUserModificationTime` (INTEGER, nullable)**, a new metadata column. `nil` = nothing in
  flight. `nextRecordZoneChangeBatch` writes it for every record in the batch it is about to return —
  read off `batch.recordsToSave` rather than accumulated inside the record provider, so only records
  that actually made the batch are recorded and the whole batch costs one write.
- **The stamp comes off the RECORD, not the metadata row.** `CKRecord.userModificationTime`'s setter
  takes a `max`, so an outgoing record built on an all-fields archive can carry a stamp *higher* than
  `metadata.userModificationTime`. What is on the wire is what the server will hold. A record with no
  stamp at all records nothing — absent stays unknown, never `-1` (patch 7's rule again).
- **A successful ack moves it into the mirror; a failed save discards it.** The move is
  `coalesce(max(mirror, sent), sent, mirror)` — a `max`, never a plain assignment, because the mirror
  must not move backwards: a fetch landing in the same window can already have put a *newer* server
  copy's stamp there. It runs **after** `refreshLastKnownServerRecord`, so an ack that *does* carry
  its encrypted fields still wins on its own merits and the `max` leaves it alone.
- **The window is the point.** A further local edit can land between batch build and ack (see
  `editBetweenBatchAndSentRecordZoneChanges`). It bumps `userModificationTime` and not the sent
  stamp, so the row still reads unsent after the ack — which is the truth: its newest bytes are not
  on the server, and the trigger has already enqueued the save that will take them there.
- **A new migration with no backfill.** At upgrade time nothing this process could know about is in
  flight, and `NULL` already says exactly that. A NEW migration, never an edit to a released one.

⚠️ **Side effect worth knowing: the NULL-mirror slim-ack shape largely goes away in the field.** § 7's
F2 amendment left every slim-acked row with a `NULL` mirror ("unknown"), which is why §§ 9 and 5.3b
describe an edit to such a row as *structurally invisible* to the start rescan — `NULL < x` is never
true — leaving the durable pending ledger as its only guard. On real CloudKit those rows now come out
of their ack with a **real** mirror, because they went through the batch builder first, so a later
edit to one is mirror-behind and the rescan does see it. That is a gain, not a new risk: the stamp is
one this device put on the wire, never the `?? -1` invention F2 forbids. 5.3b's ledger stays the
guard for the shape patch 15 cannot reach — a change that dies **before** its ack. The tests in
`EngineStartRescanTests` / `DurablePendingLedgerTests` still exercise the NULL-mirror shape because
they inject an ack with no batch build; their comments say so.

- **`UnsentUpdateVisibilityTests`** replaces the residual's characterization with its inversion,
  `aSlimAckLevelsTheMirrorFromTheStampTheSentRecordCarried`, and adds
  `anEditBetweenTheBatchAndTheAckIsStillUnsent` (the window) and `aSettledOutcomeLeavesNothingInFlight`
  (the column's invariant, read as SQL, for both an ack and a refusal).
- ⚠️ **Harness limitation, stated in the inversion test.** A mocked record has no `modificationDate`
  — nothing can give it one, it is a read-only system field — so `refreshLastKnownServerRecord`'s
  "is this newer than what I have" guard always answers yes and **the mock's batch build levels a
  confirmed row's mirror optimistically**, which real CloudKit's does not. The inversion therefore
  reaches the behind-mirror state through a **fetch that lands while the save is in flight** (patch
  14's carried stamp puts the older server copy's stamp back in the mirror) rather than through the
  field's own ordering. Same state, reached by real code paths; do not "simplify" that fetch away.
  **Corrected by patch 21:** "only in the mock" held for a *confirmed* row. For a never-uploaded row
  the real path took the same branch (an archive that does not exist has no `modificationDate`), which
  is the defect § 21 fixes.
- **Guards, verified 2026-08-23 in the 5.3a style — neutralize the mechanism in place, never revert
  the commit.** Dropping the batch-build call reddens the inversion and the invariant test and only
  those; emptying the ack-side move's ID list reddens the same two; emptying the failure clear's list
  reddens the invariant test alone. Levelling from the row's **current** `userModificationTime`
  instead of the sent stamp reddens the window test — and also, in the other two suites,
  `aStamplessSaveAckNeverInventsAMirrorStamp`, `aKilledEditOnASlimAckedRowIsReEnqueuedAtStart` and
  `confirmedRowsAreNotRescannedAtStart`, because that naive form *is* the F2 invention patches 7 and
  9 exist to prevent.
- ⚠️ **Rebase note.** Same class as patches 7 and 14 — the column appears in every `SyncMetadata`
  dump, so re-record the inline snapshots after a rebase (12 test files carry them today), and keep
  this migration registered **last**.

### 16. Teardown's trigger drops are idempotent, so a failed clear is retryable in-process

*Closes patch 5's known limitation — no consumer incident; the defect is the one patch 5 made
reachable, and this repo's own reproduction (2026-07-25) is the evidence.*

Upstream's `tearDownSyncEngine()` drops both families of sync trigger with a bare
`DROP TRIGGER` — the per-table ones (`dropTriggers`) and `SyncMetadata`'s callback triggers.
`DROP TRIGGER` on an absent trigger is an error, so teardown is **not idempotent**, and since patch
5 that is reachable: a failed `deleteLocalData()` rolls its write back, the rollback undoes the
`setUpSyncEngine(writableDB:)` that re-creates the triggers, and this teardown's drop — a prior,
already-committed write — stands. The caller patch 5 exists to inform then fixes the cause and calls
again, and upstream's second call died *in teardown* on
`no such trigger: sqlitedata_icloud_after_primary_key_change_on_…`, before it ever reached the
clearing write. The original cause was masked and the only recovery was an app relaunch.

The patch: `drop(ifExists: true)` at both sites (`SyncEngine.tearDownSyncEngine()`'s callback-trigger
loop and the per-table `dropTriggers`). A present trigger is dropped exactly as before; an absent one
is a no-op, so the retry reaches the clear and `setUpSyncEngine(writableDB:)` re-installs the
triggers on the way out. Two lines, no behavior change on any path where the triggers exist.

Accepted trade, stated: the drop no longer *reports* a trigger that should have existed but didn't.
Nothing was ever built on that throw — it names an absent trigger, not a roster mismatch, and every
call site treats teardown's success as the precondition for what follows.

- **Guard: `DeleteLocalDataFailureTests.failedClearIsRetryableInProcess`** — sabotage a rostered
  table, first `deleteLocalData()` throws (patch 5), un-sabotage, second call **clears for real**
  (rows gone, metadatabase empty, engine restarted). Neutralize either `ifExists: true` in place and
  it goes red on `no such trigger`; both halves verified independently 2026-09-02, and each is
  load-bearing on its own.

### 17. A full iCloud account parks the change for retry, never drops it — one report per episode

*MonteSprout Phase 61.1 — the first stranded tester.*

Upstream keeps `.quotaExceeded` in the failed-save handler's terminal bucket (patch 2's, and patch
6's boundary example until now) and the failed-delete switch abandons it the same way. The bucket's
argument — "retrying could never succeed" — is false for quota: the user frees space and the **same**
change succeeds. So every row written while an account is full is removed from the queue for good,
and nothing re-sends it until a cold launch (§ 9's rescan). Observed on hardware 2026-09-16
(MonteSprout build 23, Sentry `7736897474`): a tester's first launch on a full free-tier account
dropped all 45 of her seed records in one second, under a consumer banner promising a retry the
engine never made.

The patch is patch 6's shape applied to one more code, on both paths:

- **save** → `newPendingRecordZoneChanges.append(.saveRecord(…))`, metadata untouched (the server's
  copy is unknown, not stale), written through the 5.3b ledger like every park. CKSyncEngine honours
  the server's `CKRetryAfter` (~5 min on the wire for quota), so a parked save costs one attempt per
  window while the account stays full — cheap and bounded, and it is what makes a "we'll keep
  trying" line true.
- **delete** → `state.add(pendingRecordZoneChanges: [.deleteRecord(…)])`, silent, for patch 6's
  reason: an abandoned delete leaves the record alive in the zone and the next fetch resurrects it.
- **One report per `(zone, code)` per send, naming the count.** Patch 6 reports once per record per
  round (its accepted trade); at quota scale that is 45 records × one attempt per retry window ≈
  hundreds of identical events an hour from ONE phone. The save loop tallies parks into a
  `CollapsedParkKey`/`CollapsedParkTally` (first-seen record types with counts) and reports once
  **after** the loop, worded apart from both patch 2's "dropped … with no retry" and patch 6's
  "parked … across an account transition":
  `sqlite-data sync: parked 45 failed record save(s) for retry until iCloud storage frees —
  zone=<zoneName> ckError=CKErrorCode(rawValue: 25) (25) recordTypes=students×18,observations×3`.
  The first refused save's `CKError` rides along, so a reporter keyed on the error's type (MangoSync's
  `SyncHealthReporter`) still sees code 25. The key is `(zone, code)` rather than just the code so a
  shared room's zone reads as its own episode, and so a second collapsed code — should one ever
  earn it — is never merged into quota's line.

**Still scoped.** `.limitExceeded` (a request too large — resending the same batch cannot shrink it)
and every other terminal code keep upstream's give-up behavior; `.managedAccountRestricted` is the
boundary example on both paths.

Known limitations (accepted):

- **A report per retry round, per zone.** While the account stays full, each round that re-fails
  reports once per zone. That is deliberate — the *rate* is now one event per `CKRetryAfter` window,
  not one per record — and it is what a consumer's "still full" signal is built on.
- **The library cannot clear the consumer's health line.** The parked/dropped distinction reaches
  the host only through the report's wording and the error's code; naming the cause on screen is the
  consumer's (MonteSprout 61.3).

- **`AuthTransitionRetryTests`** (shared with patch 6) — `quotaExceededSave_isParked` (re-enqueued;
  exactly one report, carrying the CKError, the count and the record types — via a recording
  `IssueReporter` installed with `withIssueReporters`, since `withKnownIssue` cannot count),
  `quotaExceededSaves_reportOncePerZoneAndCodePerSend` (three saves, two record types → one report
  naming `3` and `reminders×2,remindersLists×1`), `quotaExceededDelete_isReEnqueuedForRetry`, and
  the boundary in both directions (`terminalBucketSave_isStillDropped` on `.limitExceeded`,
  `managedAccountRestrictedSave_isStillDropped`, `terminalBucketDelete_isStillDropped` on
  `.managedAccountRestricted`). `DroppedSaveReportingTests.terminalBucket_reportsDroppedSave` moved
  its example to `.limitExceeded`. Reverting the `SyncEngine.swift` hunks sends the three
  `quotaExceeded*` tests red (8 expectation failures) and leaves every other test in the file green
  (verified 2026-09-17).

### 18. A save acknowledgement re-stamps the last-known archive, it never replaces it

*MonteSprout Phase 82.9a — the fix for F47, the field divergence diagnosed in the characterization
section "a slim save ack poisons the per-field merge baseline" below. Candidate A of the two that
section offered; the owner picked it 2026-09-23 and build 29
ships it. This is a **data-correctness** patch: before it, another teacher's edit could be lost on a
device for good, behind every probe we have reading healthy.*

The bug in one line: **`_lastKnownServerRecordAllFields` was being written from a record that has no
fields.**

A real CloudKit save ack carries the server's system fields and **none of the encrypted custom values**
(patch 7's F2 amendment records the same fact from the stamp's side, and patch 15 exists because of it).
`refreshLastKnownServerRecord` archived that ack wholesale, so after this device's own upload the archive
held no values at all. That archive is the baseline the next fetch's per-field merge reads
(`upsertFromServerRecord` → `CKRecord.update(with:row:columnNames:)`), where a local column differing
from the baseline is read as *an unsent local edit* and removed from the columns the incoming server
record may write. Against an empty baseline **every non-NULL local column differs**, so the other
writer's edit to any of them was dropped locally while it stood on the server — and permanently, because
the same fetch healed the archive and re-enqueued nothing. The full mechanism, its two surprises (it is
silent, and it needs no local edit — merely having uploaded the row is the precondition) and the
discriminator that named it are in that characterization section.

The patch:

- **`CKRecord.mergingSaveAcknowledgement(_:)`** (`CloudKit+StructuredQueries.swift`) — the ack's system
  fields over the receiver's values. Implemented as *a copy of the ack, with every value key it does not
  set filled in from the receiver*, so a container that echoes saves in full (the mock's default, and
  CloudKit whenever it chooses to echo) still wins on its own merits, exactly as patch 15's `max` does
  for the stamp. Returns the ack untouched if the record IDs disagree or the copy fails.
- **The unencrypted half is deliberately narrow: `CKAsset`s only.** Assets are the one value this library
  stores outside `encryptedValues` (`setAsset(_:forKey:at:)` — the hash and stamp live encrypted beside
  them). Everything else unencrypted is the record's own bookkeeping, including `_recordChangeTag`, which
  must stay the **ack's**: an older one would claim an older server version to `MockSyncEngine`'s
  change-tag ordering. ⚠️ Back-filling plain keys indiscriminately is not merely untidy — CloudKit
  **throws** on a reserved key, which is how this was found (an `NSException` out of the subscript
  setter, mid-test).
- **The values come from the record this device SENT, not from the archive** — `sentRecords`, an
  in-memory `[CKRecord.ID: CKRecord]` on the engine, filled in `nextRecordZoneChangeBatch` beside patch
  15's `recordSentUserModificationTimes` and emptied by every outcome (ack or refusal) and by `stop()`.
  This is the half no desk test could motivate, and the reason it is not optional: the batch builder's
  own `refreshLastKnownServerRecord` call is **skipped** for any row whose archive already carries a
  `modificationDate`, because the outgoing record is built FROM that archive and inherits its date, so
  the guard answers "not newer". The mock sets `modificationDate` on nothing, so at the desk that call is
  always taken and the archive happens to hold what was just sent; **against the real service it is
  always skipped and the archive holds the last *fetch*'s values.** Merging those would have archived a
  copy of the row the server no longer has and left F47 standing in the field with every test green.
  The archive stays the fallback for the window the map cannot cover (a relaunch between send and ack),
  where it is no worse than the behavior this patch replaces.
- **Two call sites, both of them save acks.** `handleSentRecordZoneChanges` passes
  `isSaveAcknowledgement: true` with the sent record (the fetch-side and batch-builder calls are
  unchanged — the batch builder's record is full, and back-filling there would resurrect a value the
  local row has since cleared). `CloudKitSharing.share(record:)`'s post-save update merges too, and needs
  no map: its `lastKnownServerRecord` **is** the record it handed to `modifyRecords`, so it is already
  the values half and `savedRootRecord` is only the new system fields.
- **Interaction with patch 15 (checked, not assumed).** The merged record now carries the sent
  `userModificationTime`, so `setLastKnownServerRecord` mirrors it directly — the value patch 15's
  ack-side move would put there anyway, and that move runs **after** with a `max`, so it leaves it alone.
  Patch 15 keeps its job for the archive-less first save and for a change that dies before its ack. F2's
  rule is not bent: the stamp restored here is one this device put on the wire, never the `?? -1`
  invention.
- **What it does *not* do (and why candidate B was refused).** The alternative — take the server record
  whole whenever the baseline is fieldless — also converges, but in that window the server would win over
  a **genuinely unsent local edit**. Merging keeps the baseline honest instead, so an unsent edit still
  reads as unsent and still wins its column. `slimSaveAck_stillProtectsAGenuinelyUnsentLocalEdit` is that
  line drawn in a test.

- **`SlimSaveAckMergeTests`** — the characterization's four tests, flipped: `slimSaveAck_convergesOnTheLeadsWords`
  (with the archive asserted non-empty right after the upload — the patch itself),
  `slimSaveAck_appliesTheNonNullColumnsToo`, `slimSaveAck_appliesToARowThisDeviceOnlyUploaded`, plus the
  untouched full-echo control `fullSaveAck_convergesOnTheLeadsWords` and two new pins —
  `slimSaveAck_stillProtectsAGenuinelyUnsentLocalEdit` (candidate B's refusal) and
  `slimSaveAck_archivesWhatWasSent_notWhateverTheArchiveHeld`, which removes the mock's coincidence
  rather than simulating the date: it poisons the archive in the window between the batch going out and
  its ack (the seam `NextRecordZoneChangeBatchTests.editBetweenBatchAndSentRecordZoneChanges` uses),
  which is the state the field is always in. **Guard, verified 2026-09-23 in the 5.3a style —
  neutralize in place, never revert the commit:** passing `isSaveAcknowledgement: false` at the ack call
  site reddens exactly the three convergence tests and leaves the control and the unsent-edit pin green;
  passing `sentRecord: nil` there reddens `slimSaveAck_archivesWhatWasSent_notWhateverTheArchiveHeld`
  and only that one. (The unsent-edit pin passes either way by design; it guards against a later
  candidate-B simplification, not against this patch's absence, and the file says so.)
- **Fork suite 364 pass, 15 pre-existing known issues** (2026-09-23) — no snapshot re-recording needed:
  the patch adds no column and changes no `SyncMetadata` dump.
- ⚠️ **Rebase note.** The hunks sit in files patches 7/14/15 already touch. Two to re-check: the
  `nextRecordZoneChangeBatch` tail, where the map is filled next to patch 15's write, and
  `CloudKitSharing.share(record:)` — upstream reshuffles that function more often than `SyncEngine`'s
  ack loop, and the merge there reads two locals by name.
- ⚠️ **Not yet on `mango/patches-1.12`.** This landed on the consumer branch `mango/patches-1.10`, which
  is what MonteSprout pins; the 1.12 stack carries patches 1–17 only until someone retargets it.

### 19. The resign-active send: each database on its own, each outcome recorded, and an expiration handler

*MonteSprout Phase 91.1 — F55, a full-iCloud participant's note that sat `Pending 1` for 20+ minutes
(the consumer's `docs/plans/2026-09-24-84.2-bench-results.md` § F55).*

Upstream's `willResignActive` observer (in `SyncEngine.init`) awaited the **private** database's
`sendChanges` and then the **shared** one's, in order, inside one throwing `Task`, under a background
grant begun with **no expiration handler**. Three defects in one shape:

- **One database's failure skipped the other.** If the private send threw — a full iCloud account, an
  account mid-transition — the shared send was never made. A participant's notes live in somebody
  else's zone, i.e. the **shared** database, so the database that matters to her was the one skipped.
- **The error went nowhere.** A thrown error ended an unobserved `Task`: no report, no log, so a
  consumer's health line read `Last error —` while the change sat pending (F55's exact reading).
- **No expiration handler.** A send still running when the grant expired was never cancelled, and
  the grant was not given back until the send returned — UIKit's termination condition.

The patch:

- **`ResignActiveSend.sendIndependently(_:logger:)`** (Mango-owned file
  `CloudKit/Internal/ResignActiveSend.swift`, platform-neutral) sends each engine on its **own child
  task of one task group** — concurrently, like upstream's public `sendChanges` already does with
  `async let` — and returns one `Result` per database (`.sent` / `.failed(description)` /
  `.cancelled`) in the order given. A `CancellationError` or `CKError.operationCancelled` is
  `.cancelled`.
- **Recorded:** every outcome is logged on the engine's `logger` (`sqlite-data resign-active send:
  shared sent` / `… failed — <error>` / `… cancelled (background time expired)`), and each **failed**
  database is reported once with `reportIssue(error, …)` — the error rides along, so a host reporter
  keyed on the error's type (MangoSync's `SyncHealthReporter`) sees the code. A cancellation is never
  reported: it is the expiration handler working.
- **`ResignActiveBackgroundGrant`** (same file, UIKit only, `@MainActor`) begins the grant **with** an
  expiration handler that cancels the send task and then ends the grant before returning; the send's
  own completion ends it too, and the grant ends exactly once whichever comes first.
- The observer itself shrinks to: read both engines, skip when neither exists, start the send task,
  begin the grant, await, end.

**Not changed:** what a send does per record (patches 2, 6, 17 still decide park vs. drop inside the
batch); the engines are still read at notification time. Whether CKSyncEngine's `sendChanges` actually
throws for a full account is **not known** — the patch removes the skip either way, and the new log
line is how the next device run reads it.

- **`ResignActiveSendTests`** (platform-neutral, a stub `SyncEngineProtocol`) —
  `aFailedPrivateSend_stillSendsTheSharedDatabase` (the F55 shape: private throws quota, shared still
  sends), `aHungPrivateSend_neverDelaysTheSharedDatabase` (the shared send goes out while the private
  one is still in flight), `expiration_cancelsEverySendStillRunning` (both `.cancelled`, no report),
  `aCloudKitCancellation_isACancellationNotAFailure`, `eachFailedDatabase_isReportedOnce_withItsError`.
  The three upstream `AppLifecycleTests` (iOS only — `swift test` on the Mac skips them) pass on an
  iOS simulator through the new observer (`flowdeck test -p . -s sqlite-data-Package -S <sim> --only
  SQLiteDataTests/BaseCloudKitTests/AppLifecycleTests`, 2026-09-26).
- **Guard (neutralize in place, verified 2026-09-26):** replace the task group with upstream's shape — a
  `for` loop awaiting each engine in order, every later engine marked failed once one throws, no
  `reportIssue`, no `operationCancelled` arm — and `swift test --filter ResignActiveSendTests` goes red
  on 4 of 5 (8 issues), the two independence tests among them; `expiration_cancelsEverySendStillRunning`
  stays green by design (a sequential loop cancels too). Restore → green.
- **Fork suite 369 pass, 15 pre-existing known issues** (2026-09-26, macOS).
- ⚠️ **Rebase note.** The only upstream-file hunk is the observer closure in `SyncEngine.init` (the
  `#if os(iOS)` block); a conflict resolved by taking upstream's closure restores the sequential,
  handler-less send **with no compile error**, and the Mac suite cannot see it (the observer is iOS-only)
  — check that the closure still calls `ResignActiveSend.sendIndependently`.

### 20. A transient transport error inside a batch reports once, not once per record

*MonteSprout Phase 91.4 — the noise round.*

A dropped connection mid-send fails every record in the batch with the same transport code, and patch
2 reports each one: a 40-record batch on a flaky network is 40 identical `networkFailure` events in
the same millisecond. Patch 20 collapses the **report** for the codes that describe the wire rather
than the record — `.networkFailure`, `.networkUnavailable`, `.serverResponseLost`,
`.serviceUnavailable`, `.zoneBusy`, `.requestRateLimited` — patch 17's way: tallied per
`(zone, code)` in the save loop (a second `CollapsedParkKey`/`CollapsedParkTally` map,
`collapsedTransientDrops`) and reported once **after** the loop:
`sqlite-data sync: dropped 40 failed record save(s) with no retry on a transient error —
zone=<zoneName> ckError=CKErrorCode(rawValue: 4) (4) recordTypes=observations×38,students×2`.

**Not changed:** control flow. These codes stay in patch 2's dropped bucket — nothing is re-enqueued
here, exactly as upstream (whether CKSyncEngine retries them on its own is its business, not this
patch's). The wording keeps patch 2's "dropped … with no retry" so a host that tells a drop from a park
by the words still reads a drop; the first failure's `CKError` rides along, so a reporter keyed on the
error's type still sees the code. A code that says something about **this** record (`.limitExceeded`,
`.invalidArguments`, `.operationCancelled`, …) keeps patch 2's one report per record.

- **`AuthTransitionRetryTests`** — `networkFailureSaves_reportOncePerZoneAndCodePerSend` (three saves,
  two types → one report naming `3`, `(4)` and `reminders×2,remindersLists×1`, nothing pending) and
  `transientCollapse_keepsCodesApart_andLeavesRecordLevelCodesPerRecord` (two `networkFailure` + one
  `serviceUnavailable` + two `limitExceeded` → 4 reports: one per transient code, one per record-level
  failure).
- **Guard (verified 2026-09-26):** restoring the pre-patch `SyncEngine.swift` (the six codes back in the
  per-record case) sends both tests red; restore → green.
- **Fork suite 387 pass, 15 pre-existing known issues** (2026-09-26, macOS).
- ⚠️ **Rebase note.** A conflict resolved by taking upstream's case list puts the six codes back into
  the per-record bucket **with no compile error** — the two tests above are the only witness.
- Landed on `mango/patches-1.12` only (the adopted consumer base since MonteSprout's MangoSync 0.11
  cascade); `mango/patches-1.10` does not carry it.

### 21. A row is confirmed by an ack, never by a batch build

*MonteSprout Phase 120.1 — the 2026-11-25 bug bash's A-F1 (the consumer's
`docs/research/2026-11-25-bug-bash/A-sqlite-data-sync-engine.md`). Found by reading, not in the field
— but it is the unnamed cause behind 61.x's "`Pending 0` is true under the failure", and the same
family as the 1.0(12) outage: a record leaves the queue while every health line says "ok".*

The batch builder (`nextRecordZoneChangeBatch`'s record provider) called
`refreshLastKnownServerRecord(record)` on each OUTGOING record before returning it. That function's
"is this newer than what I have?" guard takes its `else` branch whenever the archive has no
`modificationDate` — which is always true for a row that has never reached the server, because there
is no archive. So for a brand-new row, **building the batch** ran `setLastKnownServerRecord`:
`lastKnownServerRecord` = the local outgoing record, `hasLastKnownServerRecord` = 1, and patch 7's
mirror levelled from the stamp that record carries. Nothing had gone over the wire.

A first save then refused with any code that does not call `clearServerRecord()` kept the invented
server record: the terminal bucket (`.internalError`, `.limitExceeded`, `.invalidArguments`,
`.operationCancelled`, …), patch 20's transient bucket, `.serverRecordChanged` with no server record,
and the **parked** codes (`.quotaExceeded`, `.notAuthenticated`) for as long as they wait. Every
"is it uploaded?" reading took the row as uploaded — a consumer's never-confirmed count, patch 9's
start rescan (neither half selects it: confirmed, mirror level) and whatever upload proof is built on
those. For the dropped codes the 5.3b ledger row is resolved by the failure outcome too, so nothing
anywhere would ever send the row again; it healed only if the user edited it.

The patch, in `refreshLastKnownServerRecord` behind a new `isBatchBuild:` flag (the batch builder is
its only `true` caller):

- **For a row whose `lastKnownServerRecord` is NULL, the batch build writes the outgoing record to
  `_lastKnownServerRecordAllFields` only** and returns. It does not call `setLastKnownServerRecord`.
  `lastKnownServerRecord`, `hasLastKnownServerRecord` and `serverUserModificationTime` are first set
  by the ack (`handleSentRecordZoneChanges`, unchanged — it already archives a first save through
  patch 18's merge) or by a fetch (`upsertFromServerRecord`, unchanged).
- **The NULL test is read inside the write transaction**, not from the provider's earlier metadata
  read — an ack can land between the two.
- **A confirmed row keeps today's behaviour** (the date-guarded refresh), so nothing changes for an
  edit to an uploaded row, and no existing snapshot moved.
- **Nothing on the wire changes** — the outgoing record is byte-for-byte what it was — so a patched
  device and an unpatched one in the same zone cannot disagree or loop.

⚠️ **The baseline must stay; only the confirmation moves.** The first form of this fix skipped the
batch-build write altogether and was corrected in plan review. `upsertFromServerRecord` skips its
per-field merge when `_lastKnownServerRecordAllFields` is NULL, so a first save that **landed** but
whose reply was lost (a kill between send and ack) would come back — as the conflict answer to the
tagless re-send, or as a plain fetch — with no merge, and an edit made in between would be overwritten
by the older server copy locally and then re-uploaded over itself, i.e. lost on every device. It is
also what patch 18's ack falls back to when `sentRecords` is empty (a relaunch between send and ack),
and what the next batch build builds the outgoing record on.

**The invariant, restated (see § 7):** `_lastKnownServerRecordAllFields` set with
`lastKnownServerRecord` NULL = *sent, not confirmed*.

**What a consumer sees change.** Between a batch build and its ack — normally well under a second —
a new row now reads unconfirmed, where it used to read confirmed. During a full-iCloud episode
(patch 17) the parked rows read unconfirmed until their saves land, so a never-confirmed count stays
above zero for the whole episode: correct, and a change to how earlier snapshots of that state were
read. A row dropped with a permanent code is selected by patch 9's rescan and re-sent **at every
launch** — the deliberate trade against the silent drop, the same accepted shape as patches 1 and 8;
a cap is the consumer's policy call. A row deleted locally between its batch build and its ack routes
its delete by the root's last-known record (the trigger's `rootServerRecord` fallback), exactly as a
never-sent row always has.

- **The mock gains `enableInsertConflictsAsServerRecordChanged()`** (per database, default off). A save
  with no change tag of a record that already exists is refused by the mock with
  `.serverRejectedRequest`; the real service is **assumed** to answer `.serverRecordChanged` with its
  copy. The option makes the mock give the assumed answer. ⚠️ Which answer real CloudKit gives is a
  **hardware read** (the consumer's next pin-class cut) — if it is `.serverRejectedRequest`, the
  engine's existing handler drops the save and clears the server record *and the baseline*, and the
  lost-reply window needs its own patch.
- **`BatchBuildConfirmationTests`** — every test builds a batch first, through the entry point
  CKSyncEngine calls; no earlier suite did that for a never-uploaded row
  (`DroppedSaveReportingTests` / `AuthTransitionRetryTests` inject a failure with no batch build,
  `EngineStartRescanTests` kills the change before the batch is built), which is why this stayed
  invisible at the desk. `aRefusedFirstSave_staysUnconfirmed_andARestartLandsIt` (`.internalError`:
  unconfirmed on every reading, ledger empty, then stop/start lands it),
  `aParkedFirstSave_readsUnconfirmedUntilItsAck` (`.quotaExceeded`),
  `aLandedSaveWithALostReply_keepsALaterEdit_andDeliversIt` (the crash window: batch, the sent record
  placed in the mock store, stop, edit, start, send) and
  `aLandedSaveWithALostReply_isConfirmedByAFetch_andKeepsALaterEdit` (the same window with the fetch
  arriving first — a fetch confirms too).
- **Guards (neutralize in place, verified 2026-11-25):** make the `isBatchBuild` early return
  unreachable → the two refusal tests go red on every unconfirmed reading and the send-first
  crash-window test on its unconfirmed precondition; the fetch-first one stays green. Keep the return
  but drop its baseline write (the no-baseline form) → both crash-window tests go red on her edit,
  the refusal tests on their `hasBaseline` pin alone. Restore → green.
- **Fork suite 391 pass, 15 pre-existing known issues** (2026-11-25, macOS). **No snapshot was
  re-recorded** — the patch adds no column, and no existing test dumps a never-confirmed row between
  its batch build and its outcome.
- ⚠️ **Rebase note.** Two hunks in `SyncEngine.swift`: the `isBatchBuild: true` argument at the batch
  builder's call, and the early return at the top of `refreshLastKnownServerRecord`'s write. A conflict
  resolved by taking upstream's bare `refreshLastKnownServerRecord(record)` call restores the defect
  **with no compile error** (the parameter defaults to `false`) — the two refusal tests are the only
  witness. The mock option lives in `MockCloudDatabase.swift` beside `slimSaveAcks`.
- Landed on `mango/patches-1.12` only; pushed, **not pinned by any consumer until MonteSprout 120.7**
  moves the revision once for patches 21–25.

### 22. A share's cache always resolves

*MonteSprout Phase 120.2 — the 2026-11-25 bug bash's A-F2 and A-F3 (the consumer's
`docs/research/2026-11-25-bug-bash/A-sqlite-data-sync-engine.md`). Found by reading. A-F2 is upstream's
own defect, unchanged on `upstream/main`; it is the likely cause of F55's unexplained 20-minute pending
note that a relaunch healed.*

**A-F2 — the live metadata fetch could hang a whole database.** `CKContainer.shareMetadata` resumed an
unsafe continuation from `perShareMetadataResultBlock` only. An operation-level failure (network lost,
the system cancelling the operation, a whole-request rate limit) arrives through the completion block,
which upstream never set, so the continuation stayed suspended — and `cacheShare` is awaited inside
`handleFetchedRecordZoneChanges`, which CKSyncEngine's serial event delivery waits on: that engine
delivered nothing more until relaunch. A share with no URL built an empty operation whose per-share block
could never run.

The patch (`Internal/CloudContainer.swift`, `fetchShareMetadata(shareURL:shouldFetchRootRecord:run:)`):
- no URL throws `ShareMetadataFetchError.missingURL` before anything runs;
- the per-share block only records its result; **the completion block resumes once** — its error, else
  the recorded result, else `.noResult`; a checked continuation;
- task cancellation cancels the operation (CloudKit completes it with `.operationCancelled`); a fetch
  cancelled before the hand-over never runs it and throws `CancellationError`;
- CloudKit's own timeouts on the operation: request 30 s, resource 60 s (a timeout arrives as a failed
  completion, so it parks below);
- `shouldFetchRootRecord` is honoured (upstream forced `true`; the engine passes `false`);
- `run` is the seam (the live wrapper passes `add(_:)`), and the URL is a parameter, because a test can
  neither drive a real operation nor make a `CKShare` that has a URL.

**A-F3 — a share cache that failed once was never retried.** The only writes of `SyncMetadata.share` on a
receiving device run once per fetched record. A thrown metadata fetch, a failed share fetch from a root's
share reference (`try?`), or an `UPDATE` run before the root's metadata row existed (0 rows, silent
success) left the share NULL with the change token advanced: the room read "not shared" on that device
until the share or its root changed again (patch 13 could not recognise its roots, a participant's
"Leave" failed with `shareNotFound`, the lead's other device listed no co-teachers).

The patch (`SyncEngine.swift`):
- **each of those three parks the share's record ID in `UnsyncedRecordID`** (patch 1's idiom). A thrown
  fetch still rethrows, so it is reported exactly as before; the other two park silently, as their
  upstream forms were silent. `.unknownItem` on the share fetch is not parked (the share is gone).
- **`ShareMetadataFetchError.missingURL` is not parked** — a share with no URL has nothing to fetch.
- **The park is removed by a successful cache** — in the same write as the `UPDATE`, when it matched a
  row — **or by the drain's existing `.unknownItem` answer.** Nothing else removes it: the drain's "this
  ID arrived in the event" clean-up now skips `CKShare` records, since a share arriving can fail to cache
  again. A share with no hierarchical root (a zone-wide share) has nothing to cache on and unparks too.
- **Retried at the next fetch event that carries a change** (the drain re-fetches the parked ID; a
  `CKShare` comes back through the `.share` path) **and at engine start** (`retryParkedShares`, after the
  start task's steps, gated on an available account, each share fetched from its own database). Start
  recognises a share park by its record name — `share-…` (this library's naming) or
  `CKRecordNameZoneWideShare` — and acts only if the fetched record is a `CKShare`; anything else is left
  to the drain.

**Nothing on the wire changes** — no outgoing record differs, so patched and unpatched devices share a
zone without disagreement.

- **The mock gains two one-shot failure hooks**: `MockCloudContainer.shareMetadataFailures` (errors the
  next metadata fetches throw, in order) and `MockCloudDatabase.State.nextRecordFetchFailures` (the next
  `record(for:)` of an ID throws). Both default empty.
- **`ShareCacheResolutionTests`** (6, mock engine): a failed metadata fetch parks and the next fetch event
  caches; a share cached before its root row parks and clears when it lands; a failed share fetch from a
  root reference parks and is retried; a park is retried at engine start; a parked share that is gone is
  unparked by the drain; a share with no URL is not parked. A delivery of a share with its root caches
  twice (the `.share` path and the root's `.reference` path), so the tests arm a failure for each.
  **`LiveShareMetadataFetchTests`** (7, the live wrapper's blocks driven by hand): a completion-only
  failure throws (waited on from an unstructured task with its own bound — a suspended continuation
  ignores Swift Testing's time limit, so a regression would otherwise hang the suite, not fail it); a
  per-share failure throws once at completion; a successful completion with no share throws `.noResult`;
  no URL throws before anything runs; the timeouts and the root-record flag; cancellation cancels the
  operation; a pre-cancelled fetch never runs it.
- **Guards (neutralize in place, verified 2026-11-25):** `parkShare` returning at once plus the
  `changesCount == 0` branch skipping its insert → five of the six engine tests go red (the no-URL test
  stays green, as it should); the `retryParkedShares()` call dropped → the start test goes red; the
  completion block's failure resume dropped → the completion-only test goes red in ~7 s. Restore → green.
- **Fork suite 404 pass, 21 known issues = the 15 pre-existing + the 6 `withKnownIssue` reports these
  tests pin** (a thrown fetch is still reported) (2026-11-25, macOS, twice). **No snapshot re-recorded.**
- ⚠️ **Residuals.** A share whose root row never appears locally (a root in a table this database does
  not sync) stays parked and costs one extra record fetch per fetch event. A park waits for a fetch event
  that carries a change or the next start — not a timer. The drain still asks the event's own database
  for every parked ID (A-F6, patch 25), so a co-teacher's share park is retried by her shared engine's
  events, not the private one's. That CloudKit answers a cancelled-before-start operation through its
  completion block is not relied on (the pre-cancel check), but a cancel racing the hand-over is.
- ⚠️ **Rebase note.** Hunks: `CloudContainer.swift` (the live wrapper — upstream's body restores A-F2
  with no compile error), `SyncEngine.swift` (`cacheShare`, `parkShare`, `retryParkedShares`, its call at
  the end of the start task, the drain's `CKShare` skip, the `.reference` path's `do/catch` in place of
  `try?`, `CKRecord.ID.isShareRecordName`), the two mock hooks. Taking upstream's `try?` `.reference`
  path or its `cacheShare` compiles and only the engine tests notice.
- Landed on `mango/patches-1.12` only; pushed, **not pinned by any consumer until MonteSprout 120.7**.

### 23. Share and unshare keep the merge baseline

*MonteSprout Phase 120.4 — the 2026-11-25 bug bash's A-F4 (the consumer's
`docs/research/2026-11-25-bug-bash/A-sqlite-data-sync-engine.md`), an F47 sibling. Found by reading.*

**The bug.** `share(record:)` (`CloudKitSharing.swift`) and `deleteShare` (`SyncEngine.swift`) refresh a
row's archive from a record fetched from the server moments earlier — and never write that record's values
into the local row. When the server copy carried another device's edit this device had not fetched yet,
the edit landed in `_lastKnownServerRecordAllFields` and not in the row. The fetch that later delivered it
then saw server == baseline (`didSet` false) and row != baseline (`isRowValueModified` true) in
`CKRecord.update(with:row:columnNames:)`, read the stale row as an unsent local edit and dropped the
column; nothing was enqueued; the row's next send (any local edit) built its record from that archive plus
the row and overwrote the other device's edit on the server. `deleteShare` runs before the modifications
of its own batch (deletions first), so a root modification arriving with the share's deletion was dropped
by the very batch that carried it. Consumer shape: the lead renames the room on her iPad, taps Invite on
her iPhone before the rename arrives, and the iPhone keeps the old name and later writes it back.

The patch — patch 18's merge in reverse:
- **`CKRecord.keepingValues(of:)`** (`CloudKit+StructuredQueries.swift`, `package`) — a copy of the
  receiver with every encrypted key (values, per-field stamps, asset hashes, the record stamp) set from the
  baseline or cleared where the baseline lacks it, and every `CKAsset` likewise. System fields (change tag,
  modification date, parent, share reference) stay the receiver's. With no baseline, or one for another
  record, it returns the receiver — upstream's behaviour.
- **`share(record:)`** archives `fetched.mergingSaveAcknowledgement(ack).keepingValues(of: baseline)`;
  **`deleteShare`** archives `rootRecord.keepingValues(of: baseline)`. In both, the baseline is read
  **inside the archiving write**, so a fetch that landed during the CloudKit awaits (and applied its values
  to row and archive alike) is what is kept.
- **What goes over the wire is unchanged.** `share(record:)` still saves the FETCHED root with the share
  (re-saving the server's own values); only the archive differs. Patched and unpatched devices agree.
- **The mirror is unaffected:** the archived record stamp is the baseline's, so patch 7's
  `serverUserModificationTime` keeps the value it had; the fetch that applies the server copy moves it.

- **`ShareBaselineTests`** (8): share and stop-sharing each keep the baseline with full save echoes and
  with slim acks (archive unchanged, share reference archived, the later fetch applies the rename, a later
  send keeps it on the server); the share deletion and the rename in ONE batch applies the rename; a
  genuinely unsent local edit made before the share still wins (the non-ratchet pin — green either way by
  design); the helper on encrypted keys and on assets.
- **Guard (neutralize in place, verified 2026-11-25):** `keepingValues(of:)` returning `self` at once →
  every test but the unsent-edit pin goes red. Restore → green.
- **Fork suite 412 pass, 21 known issues — unchanged** (2026-11-25, macOS, twice). **No snapshot
  re-recorded** (`SharingTests.deleteShare`'s metadata and container snapshots hold as they were).
- ⚠️ **Residual — a send before the fetch.** Between the share/unshare and the fetch that delivers the
  server copy, a send of the row is built on the archive (the NEW change tag, the old values) plus the row,
  so it still overwrites the other device's edit on the server — exactly as before this patch (then the
  row's newer local stamp won over the archived value instead). The window is one fetch long; closing it
  would mean keeping the old change tag too and taking a conflict on every first send after a share.
- ⚠️ **Residual — a values-less baseline stays values-less.** An archive written before patch 18 (a slim
  ack archived whole) carries no encrypted values; sharing or unsharing such a row now keeps it empty
  instead of filling it from the server copy, so patch 18's dropped-edit shape persists for that row until
  a fetch rewrites its archive. Deliberate: falling back to the server values there would reopen A-F4, and
  no current write path produces such an archive.
- ⚠️ **Rebase note.** Hunks: the helper beside `mergingSaveAcknowledgement`, the archiving write of
  `share(record:)` (where patch 18's merge already reads two locals by name) and of `deleteShare` (patch
  11's function). Taking upstream's form of either write compiles and only `ShareBaselineTests` notice.
- Landed on `mango/patches-1.12` only; pushed, **not pinned by any consumer until MonteSprout 120.7**.

### 24. A local edit is stamped after everything this device has seen

*MonteSprout Phase 120.5 — the 2026-11-25 bug bash's A-F5 (the consumer's
`docs/research/2026-11-25-bug-bash/A-sqlite-data-sync-engine.md`). Upstream behaviour; found by reading.*

**The bug.** The user-write trigger (`Internal/Triggers.swift`, `SyncMetadata.update`, inside patch 14's
`isSynchronizing` guard) stamped the row with the plain wall clock. A fetched server record raises the row's
stamp to its own (`setLastKnownServerRecord`'s `max`) and puts its per-field stamps in the archive. With the
other device's clock ahead by Δ, a local edit made within Δ of that fetch took a stamp OLDER than the
archive's stamp for the column; the batch builder's `setValue(_:forKey:at:)` refused it, so the outgoing
record carried the other device's value. The row then differed from its new baseline, so every later fetch
protected the column as an unsent edit (`isRowValueModified`) — the field froze on this device — and the
row's next send (any later edit) wrote the stale local value back over the server. Consumer shape: a
co-teacher's iPad set by hand a few seconds fast fixes a note, the lead corrects it on her iPhone just after,
and her correction never leaves the phone.

The patch — one expression: the stamp is `max(sqlitedata_icloud_currentTime(), userModificationTime + 1)`.
- **Per row, nanoseconds.** The row's own stamp already carries every record-level stamp this device has seen
  of that row (every fetch and every local write raises it), so a local edit is strictly newer than all of
  it — per-field stamps included: the record stamp's setter is a `max`, and every per-field write
  (`setValue`/`setAsset`/`setBytes`/`removeValue`) raises it, so no record carries a field stamp above its
  record stamp.
  No ratchet across rows; `+ 1` ns is invisible against a running clock.
- **Sync-engine writes are unchanged** (patch 14's `isSynchronizing` branch keeps the stamp as it was).
- **The one user-write stamp site.** The metadata insert's `DEFAULT (currentTime())` is a new row with
  nothing to be newer than; the insert's `ON CONFLICT` arm writes no stamp (upstream) and is untouched.
- **Consumers' comparisons hold:** MangoSync's `UploadTruth` (`server < user`) and MonteSprout's
  `MemberAdoption` (`server >= user`) are inequalities; a write after a fetch now reads as unsent (it is),
  where under skew it used to read as settled.

- **`ClockSkewStampTests`** (6): a local edit behind a fetch stamped `now + 10 s` is sent and the column does
  not freeze (the other device's next edit is applied, nothing left to send), with full save echoes and with
  slim acks; the clock ahead of everything seen is the stamp exactly; two writes in one tick stamp strictly
  forward; a skewed row does not lift another row's stamp; a refused field write never leaves its stamp above
  the record's (the pin below).
- **Guard (neutralize in place, verified 2026-11-25):** the `else` back to `$currentTime()` → both skew tests
  and the one-tick test go red. Restore → green.
- **Fork suite 418 pass, 21 known issues — unchanged** (2026-11-25, macOS, twice). ⚠️ **Snapshots
  re-recorded, mechanically:** the test clock is frozen at `0`, so a second write to a seeded row is now
  stamped `1` — `userModificationTime`/`serverUserModificationTime` `0 → 1` in `SchemaChangeTests` (2),
  `SyncEngineDelegateTests.accountChanged`, `FetchRecordZoneChangesTests.createTagRemotelyThenCreateSameTagLocally`,
  `SyncEngineLifecycleTests.writeAndThenStart`, and the trigger SQL in `TriggerTests.triggers`. Nothing else
  in any snapshot moved.
- ⚠️ **Residual — a far-future clock drags this device along.** A record stamped by a device whose clock is
  hours ahead lifts the row's stamp that far, and every later local edit of that row is stamped just past it.
  That is last-writer-wins doing its job for the row; it never spreads to other rows.
- **Not a residual — a field stamp above its record stamp.** The /finish review of this patch named one (a
  pre-patch device's partly refused send leaving a server field stamp above the record's); withdrawn
  2026-11-25: a refused `setValue` leaves the record stamp where it was, and it was already at or above the
  field's stamp (the archive's record stamp is a `max` over its fields). Probe with the trigger neutralized:
  the server record after the refused send reads record `10 s` = field `10 s`. Pinned by
  `ClockSkewStampTests.aRefusedFieldNeverLeavesItsStampAboveTheRecords`.
- ⚠️ **Rebase note.** One hunk, the `else` of patch 14's `Case()`. Taking upstream's form compiles and only
  `ClockSkewStampTests` and `TriggerTests` notice.
- Landed on `mango/patches-1.12` only; pushed, **not pinned by any consumer until MonteSprout 120.7**.

### 25. Three small ones: the retry drain asks each record's own database, upstream #571, the schema backfill skips deleted rows

*MonteSprout Phase 120.6 — the 2026-11-25 bug bash's A-F6, A-F7 (half) and A-F8 (the consumer's
`docs/research/2026-11-25-bug-bash/A-sqlite-data-sync-engine.md`). Upstream behaviour; found by reading.*

**(a) The fetch-side retry drain asks each parked ID's own database (A-F6).** `handleFetchedRecordZoneChanges`
re-fetches every `UnsyncedRecordID` at each fetch event — and upstream asked `syncEngine.database`, the
database of whichever engine was handling the event. The park table holds both scopes (patch 1's
reference-violation parks, FK parks of children that arrived before their parent, patch 4's failed asset
downloads, patch 22's share parks), so a co-teacher's parked shared record was asked of their PRIVATE database
at every private event. The mock answers `.zoneNotFound` (the drain `continue`s, the shared engine retries);
if real CloudKit answers `.unknownItem` — both zones are named alike, only the owner differs — the drain
deletes the park for good and the record is never applied: the permanent husk patch 4 exists to prevent.
Speculative on hardware (one device run would settle it) and fixed anyway: the fix is the router patch 11
already uses. The drain now groups the sorted IDs by zone owner and fetches each group from
`container.database(for:)` (owned zones first; the topological order holds within each group; the
`modifications` list is re-sorted afterwards as before). An event of either scope now applies a parked record
of the other scope.
- **`RetryDrainDatabaseTests`** (2): a participant's parked shared reminder is applied by a PRIVATE-scope
  event and its park cleared; an owned list parked on the device is applied by a SHARED-scope event.
- **Guard (neutralize in place, verified 2026-11-25):** `database.records(for:)` back to
  `syncEngine.database.records(for:)` → both red (the record stays parked and never lands).
- ⚠️ **Residual:** a whole-call throw from one database's `records(for:)` (not a per-record failure) ends that
  event's drain, the other group's records included — as a single-database throw always did; every park
  survives for the next event.

**(b) Upstream #571 — the batch sort is a strict weak ordering (A-F7, half).** Upstream `43de040` taken (source
and its test `CloudKitTests.sendParentsBeforeChildren`; not its `Package.resolved`): `nextRecordZoneChangeBatch`'s
comparator returned `true` for both argument orders when a table had no topological index and for the
`default` case, so parent-before-child order was not guaranteed and patch 1 parked the child for a later
round. It now uses `topologicallyAscending` (saves root-first, deletes root-last) and `default: false`.
- **Guard (verified 2026-11-25):** reversing `43de040`'s source hunk → `sendParentsBeforeChildren` red.
- **Not taken: upstream #418** (delete-then-reinsert of the same id leaves the row untracked; `e72164c`) — it
  rewrites the enqueue path on top of upstream commits the fork does not carry; it waits for the next upstream
  retarget, as does #574.

**(c) The schema-change backfill skips a row whose delete is queued (A-F8).** `updateLocalFromSchemaChange`
read every archive of a table whose schema grew, `_isDeleted` rows included, and its `INSERT … ON CONFLICT DO
UPDATE` re-created a row the user had deleted while its delete was still queued — under `isSynchronizing`, so
no new metadata and no save; once the delete was sent its metadata went, leaving an untracked local ghost. The
read now adds `&& !$0._isDeleted`.
- **`SchemaChangeTests.backfillSkipsARowWhoseDeleteIsQueued`**: two lists, the new column written into both on
  the server, list 2 deleted locally (delete queued), the column added and the engine relaunched → list 1 is
  backfilled (the positive control), list 2 stays gone, also after the queued delete is sent.
- **Guard (neutralize in place, verified 2026-11-25):** dropping `&& !$0._isDeleted` → red (list 2 is back).

- **Fork suite 422 pass, 21 known issues — unchanged** (2026-11-25, macOS); 4 new tests (3 Mango + upstream's
  one); no snapshot re-recorded.
- ⚠️ **Rebase note.** (a) is one block in `handleFetchedRecordZoneChanges`' drain — taking upstream's form
  compiles and only `RetryDrainDatabaseTests` notices; (b) is upstream's own and arrives with any retarget past
  `43de040`; (c) is one `where` clause in `updateLocalFromSchemaChange`.
- Landed on `mango/patches-1.12` only; pushed, **not pinned by any consumer until MonteSprout 120.7**.

### 26. A row confirmed by a batch build before patch 21 is re-sent

*MonteSprout Phase 120.22 — the repair patch 21 left owed: patch 21 stops NEW rows being confirmed by a batch
build; a device that ran a pre-patch-21 build may already hold some. The predicate was read on hardware first
(the consumer's 2026-12-29 bench read).*

A pre-patch-21 batch build archived a never-uploaded row's OUTGOING record as its `lastKnownServerRecord` and
levelled patch 7's mirror. If that first save was then refused with a code that does not clear the server
record (patch 21's list), the row reads uploaded to every probe — patch 9's rescan included — and is never sent
again. Patch 21 cannot see these rows: they are already "confirmed".

**The predicate is the archive's own.** A record that has been through the server carries a server change tag
and a modification date; a record built locally and archived with `encodeSystemFields` carries neither. The
bench read (real iCloud, two iPads, 949 rows each): every acknowledged row's archive decodes with a non-nil
`recordChangeTag` — created, edited, received from another device, shared-zone participant rows alike — and a
locally built archive decodes with `recordChangeTag == nil` and `modificationDate == nil`. Both must be nil.
Bench population of stuck rows: 0, so on the bench this is a no-op; the field is unread.

**The repair** (`TaglessConfirmationRepair.swift`, a Mango-owned file; registered as the metadatabase migration
`"Mango: re-send rows a pre-patch-21 batch build confirmed"`, now the last-registered one). For every row with
`lastKnownServerRecord IS NOT NULL AND NOT _isDeleted` whose archive decodes (plain `NSKeyedUnarchiver` +
`CKRecord(coder:)`, never `_SystemFieldsRepresentation`) with no tag and no date, in the migration's one
transaction:

- `lastKnownServerRecord` → NULL, so `hasLastKnownServerRecord` reads 0 and patch 9's never-confirmed half
  re-sends the row at the next start;
- `serverUserModificationTime` → NULL — the mirror was levelled from a record never sent, so it is invented
  (5.3a's rule: junk becomes honest unknown); the row is left in exactly patch 21's "sent, not confirmed"
  state;
- `_lastKnownServerRecordAllFields` is **kept** — the per-field merge baseline; a first save that did land
  answers the tagless re-send with the server's copy, which must merge against it (patch 21's ⚠️).

A queued delete (`_isDeleted`) is untouched — it routes by its last-known record and a save would resurrect it.
An archive that does not decode is left alone and reported once with the count per record type (an error-level
`reportIssue`, patch 2's rule — never invisible). A repair that found work leaves one **warning**-level
`reportIssue` with the count per record type. Counts only, never a record name. Both are message-only, so
MangoSync's `SyncHealthReporter` (CKError-keyed) does not raise the "not syncing" banner for them.

**Why a migration, not an engine-start pass.** Patch 9 itself runs at every start (a cheap indexed UPDATE); this
one decodes every confirmed archive, and the stuck shape can only come from a pre-patch-21 build, so it is
needed once per store. The migrator is the fork's once-per-store idiom (5.3a, patch 14's repair), it runs when
the metadatabase opens — before `start()` and so before patch 9's rescan — and a migrated store never decodes
its archives again. Idempotent twice over: the migrator never re-runs it, and a direct second run finds nothing
(a repaired row's `lastKnownServerRecord` is NULL and is not read). Residual (accepted): a store that a
pre-patch-21 build writes to AFTER this migration ran (a downgrade) is not repaired again.

**The fixture.** The mock never gives a record a real change tag (it keeps its own in `_recordChangeTag`), so
every test-engine archive decodes tagless and would match. The predicate is not weakened for that: the tests'
healthy rows are archives built with CKRecord's own coder keys for the tag and date (`ETag`, `RecordMtime` —
private format), and `theFixtureDecodesWithARealChangeTag` pins that the fixture still decodes as the hardware
read saw. The engine-level tests therefore call `repairTaglessConfirmations(_:)` directly on a stuck ledger
(the migration has already run at engine init over an empty store); the migration wiring is pinned by the
migration-prefix test.

- **`TaglessConfirmationRepairTests`** (5): the fixture pin; the predicate needs both tag and date missing (and
  an undecodable archive answers `nil`); the upgrade over a genuine pre-patch-26 ledger (`upTo:`) withdraws the
  stuck row with its baseline byte-identical, leaves a tagged row, a queued delete, an undecodable archive and a
  never-confirmed row alone, reports the undecodable one (error) and the count (warning), and a second
  `migrate` and a second direct run are no-ops; `aDroppedFirstSaveConfirmedByABatchBuild_isResentAndLands` (a
  refused first save given the pre-patch-21 confirmation: a restart sends nothing; after the repair the next
  start re-sends only it, it lands, the tagged neighbour is neither touched nor re-sent);
  `aLandedFirstSaveConfirmedByABatchBuild_isConfirmedByTheServersAnswer` (the save had landed: the tagless
  re-send is answered with the server's copy via `enableInsertConflictsAsServerRecordChanged()` and the row is
  confirmed, baseline kept).
- **`LegacySentinelMigrationTests`'s two upgrade tests now migrate `upTo:` the last pre-patch-26 migration** —
  their `X'00'` stand-in archives do not decode and the repair would (correctly) report them.
- **Guards (neutralize in place, verified 2026-12-29):** `archivedRecordIsLocallyBuilt` → `false` → the
  predicate test, the migration test and both engine tests go red; drop `AND NOT "_isDeleted"` → the migration
  test goes red on the deleted row; `||` for `&&` → the predicate test goes red on the tag-only and date-only
  archives.
- **Fork suite 427 pass, 21 known issues — unchanged** (2026-12-29, macOS); no snapshot re-recorded (the
  repair adds no column and runs over empty stores in every existing test).
- ⚠️ **Rebase note.** One registration in `Metadatabase.swift` (name byte-stable, never edited once released) and
  one Mango-owned file; upstream has never touched either region.
- ⚠️ **What the desk cannot show:** the landed-save shape rests on patch 21's assumption that real CloudKit answers
  a tagless save of an existing record with `.serverRecordChanged` (§ 21).

### 27. The record-name check refuses a name that is not ASCII

*Media Browser 13b.0 — found by its data-model tests (that repo's DECISIONS § D51); an upstream defect, present on
upstream `main` when patched.*

`validate(recordName:)` (`Internal/Triggers.swift`) backs the promise of `CloudKitSync.md`: a primary key that
cannot be part of a record name throws `SyncEngine.invalidRecordNameError`. Upstream interpolates the condition
`a AND b AND c` (no leading underscore, at most 255 bytes, every character one byte) after a bare `NOT`, and SQL
reads it as `(NOT (a AND b)) AND c`. So only a name that IS ASCII could be refused:

- a non-ASCII key was written and queued, on the way to a server whose documentation does not allow the name;
- a non-ASCII name over 255 bytes went on to `CKRecord.ID`, which raises a `CKException` Swift cannot catch — **the
  write ended the process** (reproduced: a title of 255 `é`).

The fix is one pair of parentheses. The triggers are temporary, so it takes effect on an existing store at the next
launch — where a row an earlier build let in is already in the metadata. The two rescans that touch every unconfirmed
row in one `UPDATE` (`enqueueStrandedRecordsForCloudKit`, patch 9, at every start; upstream's
`enqueueUnknownRecordsForCloudKit`, at sign-in) therefore **skip a name the check refuses**: its ABORT would cost every
other row the rescan and, at start, the steps after it (schema backfill, `cacheUserTables`). The start rescan reports
one warning with the count of skipped rows, at every start while there are any.

- ⚠️ **What changes for a consumer.** A write to a synced row with a non-ASCII key now throws and rolls back, as an
  underscore or an ASCII name over 255 bytes always did; so does an edit of such a row that an earlier build let in.
  And the first upload of tables written before sync existed runs in one transaction, so ONE such row stops it for
  every table, at every start, with a reported issue (observed; the same as for an underscore key). Deleting the row
  is still allowed. A consumer whose synced tables have generated keys is unaffected; one with a free-text key
  should refuse such a key in the table itself (a `CHECK`), and look for existing ones before it moves its pin.
- Rows that ARRIVE from the server are not checked (`isSynchronizing`), before or after.
- **`RecordNameValidationTests`** (5, one over seven refused names and one over three accepted): non-ASCII names, alone
  and in breach of a second rule, an underscore and one byte too many are refused with nothing written; a rename to
  a non-ASCII key is refused; a name of exactly 255 bytes is sent; a row an earlier build let in stops neither the
  start rescan nor the sign-in one.
- **`TriggerTests`**: the parentheses in two snapshot lines.
- **Guard (neutralize in place, verified 2026-12-30):** back to a bare `NOT` → the rename test goes red and the process
  then ends with that `CKException`, on the long non-ASCII name. The `isValidCloudKitRecordName` filters out of the two
  rescans → both `aRowAnEarlierBuildLetIn_…` tests go red.
- **Fork suite 432 pass, 21 known issues — unchanged** (2026-12-30, macOS).
- ⚠️ **Rebase note.** The parentheses are one line in an upstream file; taking upstream's restores the hole with no
  compile error. When upstream fixes the precedence, drop the parentheses but KEEP the two rescan filters
  (`SyncEngine.swift`): the stricter check is what makes them necessary.

### Characterization — what a "waiting to upload" count derived from `lastKnownServerRecord` cannot see

*MonteSprout Phase 41.2a — no library change; a pinned fact consumers build on.*

Every consumer number for "how much is waiting to upload" is derived from the metadata's server record —
MonteSprout's sync doctor counts `lastKnownServerRecord IS NULL AND _isDeleted = 0`, MangoSync's
`UploadTruth.unconfirmed` derives from `hasLastKnownServerRecord`. Both therefore measure **"has this row ever
reached the server"**, not "are this row's current bytes on the server", and the gap between those two is a
real state: an **update to an already-synced row**. The local write trigger bumps `userModificationTime` and
leaves `lastKnownServerRecord` holding the *previous* server version (`Triggers.swift:234`), so an update whose
save never lands leaves every such count reading **0** while the edit is genuinely unsent.

The discriminator that *does* see it — for whoever implements that probe — is the metadata's
`userModificationTime` versus the server record's own. A successful save stamps the server record from the
metadata (`SyncEngine.swift:2052`) and the ack takes the max (`SyncEngine.swift:2554`, in
`extension Updates<SyncMetadata>`), so the two are equal
after a round trip and diverge exactly while an edit is unsent. It must be read from
**`_lastKnownServerRecordAllFields`**: `userModificationTime` lives in `encryptedValues`, which
`lastKnownServerRecord`'s system-fields archive does not carry.

- **`UnsentUpdateVisibilityTests`** — one test, asserting both halves: after a round trip the times agree and
  the count is 0; after a local edit with no sync round the count is **still** 0, the local time has moved past
  the server's, and the engine's own pending set does hold the save.

### Characterization — a slim save ack poisons the per-field merge baseline (F47)

*MonteSprout Phase 82.8 — no library change; the desk repro of a field divergence, on branch
`f47-repro` off the consumer-pinned `5180dbd`.* ⚠️ **Superseded by patch 18**, which is the fix the
owner picked (candidate A) the next box on; this section is kept as the diagnosis, and its tests now
live on as patch 18's convergence pins under the names § 18 lists. Read it for the mechanism, never
for current behavior.

A real CloudKit save acknowledgement does not carry the record's encrypted custom fields — the fact
patch 7's F2 amendment already records from the stamp's side. `refreshLastKnownServerRecord`
(`SyncEngine.swift`) writes whatever the ack holds into **`_lastKnownServerRecordAllFields`**, and that
archive is the baseline the next fetch's per-field merge reads (`upsertFromServerRecord` →
`CKRecord.update(with:row:columnNames:)`). A column whose local value differs from the baseline is read
as "an unsent local edit" and is removed from the columns the incoming server record may write. Against a
**slim** archive every **non-NULL** local column differs — so another writer's edit to any of them is
dropped locally while it stands on the server. NULL columns match the slim archive and still take the
server's value, which is the discriminator that names the mechanism.

Two properties the hypothesis did not predict, both pinned by the tests:

- **The divergence is permanent and silent.** The fetch that delivered the dropped edit heals the archive
  (it calls `setLastKnownServerRecord` with the full fetched record) and re-enqueues nothing, so both
  sides believe they are in sync while they disagree — MonteSprout's 74.5 reading, twenty minutes of
  three-device disagreement behind clean sync doctors.
- **No local edit is needed.** Any row this device has **uploaded** is exposed until a full fetch of it
  re-heals the archive; "two people in one row inside one unsynced window" is not the precondition.

The mock's save results echo the stored record in full, so reproducing this needed one new test-only
capability: **`MockCloudDatabase.enableSlimSaveAcks()`** (`State.slimSaveAcks`, default **off** —
`package`, additive, no upstream symbol touched), which strips `encryptedValues` from the acknowledged
copy while leaving the stored record and every system field alone.

- **`SlimSaveAckMergeTests`** — the four tests the diagnosis was made of. They were written asserting the
  **divergence**; patch 18 flipped the three `slimSaveAck_*` ones to convergence and renamed them
  accordingly (the control's name and script are unchanged). The divergence wording lives on in the file's
  comments and in git history at `8e05d55`.
- **Limit of the evidence:** `refreshLastKnownServerRecord` only rewrites the archive when the archived
  record carries no `modificationDate` or an older one. The mock sets none, so the rewrite is always
  taken here. Against the real service a fresh save's ack carries a newer `modificationDate` than the
  archive it re-stamps, so the same branch is taken — reasoning, not desk evidence, and the one place a
  real-world narrowing of the trigger could hide. ⚠️ Under patch 18 the branch **not** being taken is the
  safe outcome (the archive keeps its values), where before the patch it was the harmful one.

### Test commits — patch 3 (no library behavior change)

- **`PendingRecordMetadataDecodeTests`** — the tripwire for patch 3. Exercises the send path's
  metadata read for a record awaiting its first upload (root and child, at a realistic wall-clock
  `userModificationTime`) plus an end-to-end "it actually reaches the server" assertion. **Passes
  at 0.31.x; verified 2026-07-18 that all four fail at 0.33.1 with the exact production error and
  query.** Note this suite cannot catch the defect on its own — it runs against the pinned
  resolution, which is precisely why the outage reached the field: the tests and the consuming app
  were in different dependency worlds. To re-check, point `Package.resolved` at 0.33.1 and re-run.
- **`ManifestBoundsTests`** — the guard for the bound itself, added with the 2026-09-02 audit. Parses
  both manifests as **text** (behavior tests structurally cannot see a range) and asserts (a) no
  dependency is declared with a bare `from:`, and (b) every bound's floor is the minor
  `Package.resolved` pins, so a retarget that forgets to retune goes red. Vacuity-checked both ways:
  reverting GRDB to `from: "7.6.0"` in `Package.swift` reddens the live-manifest test *and* the
  floor-match case for `Package.swift`; doing the same in `Package@swift-6.0.swift` reddens the 6.0
  test and only that manifest's floor-match case. Trait-gated dependencies (swift-tagged) are absent
  from `Package.resolved` and are skipped by (b) by design — (a) still covers them.

### Test commits — patches 1–2 (no library behavior change)

- **`ReferenceViolationGuardTests`** — pins patch 1 by injecting the failed save directly into
  `handleSentRecordZoneChanges` with the parent still present locally, so SQLite's own
  `ON DELETE CASCADE` can't mask the handler (the end-to-end `ReferenceViolationTests` all
  delete the parent, which is exactly why upstream's suite stayed green through the behavior
  change). Also repairs two tests the patches make stale: `moveReminderToList` (now asserts
  kept-data: the reminder survives, its move to the deleted list reverts) and
  `createTagRemotely…` (expected `.serverRejectedRequest` report wrapped in `withKnownIssue`).
- **PreviewTests repair** — upstream's timer-driven preview tests race a single fixed
  `testClock.advance` against the auto-sync round and fail most filtered serial runs on vanilla
  1.6.6; repaired with a bounded settle loop + `withKnownIssue(isIntermittent:)` for a residual
  mock-atomicity gap (see that commit's message for the full mechanism).

### Test commits — the 1.10.0 base (no library behavior change, not a Mango patch)

- **`TriggerTests` snapshot re-record.** Tag 1.10.0 ships a *stale* inline snapshot: it raised its
  `swift-structured-queries` floor to 0.36.0, which fixed a redundant paren pair in `IN (…)`
  subquery rendering, but the tag's own recorded SQL still carries the old `IN ((WITH …)))` form.
  `triggers()` therefore fails on **vanilla 1.10.0** — verified against a clean checkout of the tag,
  so it is upstream's defect, not the patch stack's. Upstream fixed it the same day in
  [#522](https://github.com/pointfreeco/sqlite-data/commit/f4bf8e9) ("Re-record snapshots"), which
  is on `main` and **in no release tag**. We take *only* that commit's two `TriggerTests.swift`
  lines, verbatim. Deliberately **not** taken: the rest of #522, which is an unrelated
  `$foo.set(…)` → `.taskLocal($foo, …)` test-API migration that collides with our patched test
  files. Drop this re-record at the first upstream tag that contains #522.
  **Dropped as planned at the 1.12.0 retarget (2026-09-02):** 1.11.0 is the first tag containing
  #522, so the carried lines became upstream's own (the merge deduplicated them — `TriggerTests`
  came through with no fork-side diff) and the rest of #522's `.taskLocal` migration arrived with
  the base. The in-repo `TestLocals` helper still accepts the old `$foo.set(…)` form, so the Mango
  test files (`ZonePurgeDelegateTests`, `SharedRecordRevocationDelegateTests`) keep it — migrate
  them only if upstream ever removes `.set` from `TestLocals`.

## Guard executability — read before trusting step 4

Guard rot is real and it is now the majority of them. Status as re-verified on the 1.10.0 retarget
(2026-08-15):

- **Clean and red as documented — four:** **patch 4, the patch-7 F2 amendment, 5.3a, 5.3b**. Their
  library-source revert applies without conflict (5.3a via its own unregister-the-migration method),
  and each went red on exactly the tests step 4 names, with the documented neighbours staying green.
  These four are the ones you can still trust as written.
- **Red, but only after resolving a conflict — patch 1.** Its `SyncEngine.swift` revert does **not**
  apply cleanly: a bare `git revert` leaves the file unmerged and a 3-way reverse-apply leaves
  conflict markers. Resolving in favour of the revert does produce exactly the documented red (all
  three assertions on `cascadeChild_isParkedAndReEnqueued_notDeleted`, the other two tests green) —
  but that resolution can revert adjacent patch content in the same region, so the red is not
  attributable to patch 1 alone. Treat it as suggestive, not as a clean guard.
- **Inconclusive — patches 5, 6, 7 and 9.** A bare revert conflicts (5, 6, 7) or reverse-applies to
  a no-op (9), because 5.3a/5.3b later rewrote the same `SyncEngine` regions.

None of this is rebase damage: the identical reverts behave the same way on `mango/patches-1.9`,
checked side by side. The step-4 text for the broken five was last truly verified 2026-08-10, before
5.3a/5.3b landed.

**Owed: rewrite the five rotted guards** (patches 1, 5, 6, 7, 9) in the 5.3a style — neutralize the
specific mechanism in place rather than reverting the commit, which is the only approach that stays
stable as later patches touch the same regions. Until then, the load-bearing anti-drop check is
the **byte-identity check**: upstream has never touched `CloudKit/SyncEngine.swift`,
`CloudKit/Internal/Metadatabase.swift` or `CloudKit/SyncMetadata.swift`, so after any retarget

```
git diff <previous mango branch> <new mango branch> -- Sources/SQLiteData/CloudKit/
```

must be **empty**. That is a direct refutation of the exact risk step 4 exists for — patch 6's
removed case-list codes, 5.3b's removed start wipe — and it caught nothing amiss on this retarget.

## Why upstream won't take patches 1–2

Reported as [pointfreeco/sqlite-data#485](https://github.com/pointfreeco/sqlite-data/issues/485);
closed with upstream disputing the framing (re-verified 2026-07-10: upstream `main` post-1.6.6
still carries the CASCADE local-delete). The patches are ours to carry indefinitely.

**Patch 6 is the same class** — "a transient failure is not a verdict on the record" — and rests on
field evidence upstream has not seen, so assume we carry it too. Not reported so far; worth filing if
the auth-transition drop is ever reproduced in a form upstream can run.

## Upstream stance on patch 3

Unlike patches 1–2, patch 3 is **not** a disputed behavior change — bounding a range that upstream
left unbounded is a fix upstream would plausibly accept, and if they take it this patch disappears.
Not reported so far. Two things to do at each rebase: check whether the new upstream tag already
bounds `swift-structured-queries` (if so, drop patch 3 rather than re-applying it), and if it still
doesn't, consider filing it. Re-checked at the 1.10.0 retarget (2026-08-15): upstream **still**
declares it unbounded (`from: "0.36.0"`), so patch 3 is still ours to carry. Not reported so far.

## Consumer rule

- **Pin by revision** (`.package(url: "git@github.com:Mango-Grove-Labs/sqlite-data.git",
  revision: "<sha>")`) — never by branch or version range.
- **All Mango apps pin the *same* revision AND the same URL string** (the SSH form above). SPM
  unifies dependencies by package identity — if two `Package.swift`s in one graph (e.g. an app +
  MangoSync) pin mismatched revisions *or* different URL forms (https vs SSH), resolution
  fails. Bump in lockstep, always.

## Rebase procedure (new upstream release `1.X.Y`)

**Form of the retarget (how every one has actually been executed — 1.9, 1.10, 1.12):** the stack
is NOT rebuilt by cherry-picking onto the tag. The new branch continues the existing linear patch
line: cut `mango/patches-1.X` **at the previous branch's tip**, land the upstream
`<old-tag>..<new-tag>` diff as **one single-parent commit** (`git merge --no-commit <tag>` for the
3-way content, then commit the index with `git commit-tree <tree> -p HEAD`, never a two-parent
merge commit), resolving conflicts per step 3's traps. This keeps every historical patch SHA an
ancestor (old consumer pins stay valid by construction) and makes the **byte-identity check**
(step 4 / Guard executability) the proof that no patch was dropped. Step 3's ordered cherry-pick
list is the fallback form if the linear line is ever abandoned — and, always, the map of which
patch owns which region when a conflict does hit.

1. `git remote add upstream https://github.com/pointfreeco/sqlite-data.git` (if absent);
   `git fetch upstream --tags`.
2. Cut `mango/patches-1.X` from tag `1.X.Y`.
3. Cherry-pick, in order: patch 1 (park guard), patch 2 (dropped-save reporting), patch 3
   (the `swift-structured-queries` bound in `Package.swift`), **patch 4 (the asset park —
   `upsert` throws `AssetDataNotLoadable`, the apply path parks instead of emitting `NULL`)**,
   **patch 5 (the throwing
   `deleteLocalData()` clear)**, **patch 6 (auth-transition park-and-retry)**, **patch 7 (the mirrored
   server `userModificationTime` — schema, so keep its migration registered after upstream's) plus its
   F2 amendment commit (the stampless-ack mirror guard in `setLastKnownServerRecord`)**, **patch 9
   (the engine-start targeted rescan — `enqueueStrandedRecordsForCloudKit` + its `start()` call
   site)**, **the 5.3a sentinel-nulling migration commit (metadatabase schema — keep its migration
   registered after patch 7's, name byte-stable; also carries the `package`/`upTo:` migrate hook its
   test needs)**, **the 5.3b always-on-ledger commit (didUpdate/didDelete persist + the
   handleSentRecordZoneChanges clears + the batch-builder clears + the removed start wipe — the wipe
   removal is the piece a conflict resolved by taking upstream silently reverts)**, **patch 10 (the
   metadatabase busy mode + the ledger-write retries — its logic lives in the Mango-owned
   `CloudKit/Internal/MetadatabaseBusyMode.swift`, so only the three one-line call sites can conflict)**,
   **patch 11 (the one-line `database(for:)` routing in `deleteShare`)**, **patch 12 (the
   `willDeleteRecordsInZone` delegate hook — protocol method + default impl in
   `SyncEngineDelegate.swift`, notify loop at the top of `handleFetchedDatabaseChanges`; a conflict
   resolved by taking upstream's `SyncEngineDelegate.swift` silently drops the whole API)**,
   **patch 13 (the record-deletion revocation notice — the second `SyncEngineDelegate` method +
   default impl in `SyncEngineDelegate.swift`, `notifyRevokedShareTeardown` plus its one call at the
   top of `handleFetchedRecordZoneChanges`; same conflict trap as patch 12, and without it patch 12
   is an API that fires for nothing a participant ever sees)**, **patch 14 (the `isSynchronizing`
   guard on `SyncMetadata.update`'s `userModificationTime` in `Internal/Triggers.swift`, the
   `carriedServerModificationTime` capture + parameter across `upsertFromServerRecord` and
   `setLastKnownServerRecord`, and its repair migration — metadatabase data-only, keep it registered
   LAST and its name byte-stable; also re-record `TriggerTests`' generated-SQL snapshot, which the
   trigger half changes on 13 lines)**,
   **patch 15 (the `sentUserModificationTime` column + its two `SyncEngine` helpers —
   `recordSentUserModificationTimes` at the end of `nextRecordZoneChangeBatch`,
   `levelMirrorsFromSentStamps` on the ack, the discard on a refused save — and its repair migration,
   metadatabase data-only, registered LAST, after patch 14's, name byte-stable)**,
   **patch 8 (the two `do`/`catch` read-failure parks inside `nextRecordZoneChangeBatch`'s record
   provider; a conflict resolved by taking upstream restores `withErrorReporting(…) ?? nil`, which
   compiles fine and silently reinstates the drop — check both reads)**,
   **patch 16 (the two `drop(ifExists: true)` calls — `tearDownSyncEngine()`'s callback-trigger loop
   and the per-table `dropTriggers`; a conflict resolved by taking upstream restores the bare
   `drop()` on both, which compiles fine and silently re-breaks the in-process retry — check both)**,
   **patch 17 (the `.quotaExceeded` case on BOTH `handleSentRecordZoneChanges` switches — save parks
   + tallies into `collapsedParkedSaves`, delete re-enqueues — the one collapsed `reportIssue` loop
   after the save loop, and the two private `CollapsedPark*` types; a conflict resolved by taking
   upstream's case lists puts `.quotaExceeded` back in the terminal bucket on both switches with no
   compile error — the same trap as patch 6's removed codes, check both lists)**,
   **patch 19 (the Mango-owned `CloudKit/Internal/ResignActiveSend.swift` plus the one hunk in
   `SyncEngine.init`'s iOS-only `willResignActive` observer; taking upstream's closure restores the
   sequential, handler-less send with no compile error and no Mac test failure — check the call)**,
   **patch 21 (the `isBatchBuild: true` argument at the batch builder's `refreshLastKnownServerRecord`
   call and the early return it guards — a never-confirmed row gets the values baseline only; taking
   upstream's bare call restores the false confirmation with no compile error — check the argument)**,
   **patch 22 (the live `fetchShareMetadata` wrapper in `CloudContainer.swift`; in `SyncEngine.swift`
   `cacheShare`/`parkShare`/`retryParkedShares`, the start task's trailing call, the drain's `CKShare`
   skip and the `.reference` path's `do/catch` — taking upstream's wrapper or its `try?` restores the hang
   or the silent loss with no compile error — check each)**,
   **patch 27 (the parentheses after `WHERE NOT` in `validate(recordName:)`, `Internal/Triggers.swift` — upstream's
   line compiles and silently lets non-ASCII names through — and the `isValidCloudKitRecordName` filters in the two
   rescans, `SyncEngine.swift`)**,
   the test
   commits (take them from the tip of the previous `mango/patches-*` branch). Resolve conflicts by **idiom, not line
   number** — the `SyncEngine` error-handling region drifts. Patch 3 conflicts every time, because the
   rebase re-inherits upstream's `from:` declaration — take **ours**, retuned to the new base tag's
   own tested minor (step 5). Patches 1, 4, 5 and 6 all live in
   `SyncEngine`'s error-handling region and are the likeliest to need re-application by idiom; patch 6
   in particular *removes* two codes from each of two upstream case lists, so a conflict resolved by
   taking upstream's list silently reverts it (no compile error — the codes just stop retrying).
4. **Vacuity guard (required), once per behavior patch.** Each patch commit also carries its guard
   tests and this doc's text, so a bare `git revert --no-commit` deletes the test file (a 0-test
   run, not a red one) and conflicts on `MANGO-PATCHES.md` — after the revert, restore everything
   but the library source (`git checkout HEAD -- MANGO-PATCHES.md Tests/`) before running the
   filter (verified the guards this way on the 1.9 rebase, 2026-08-10):
   - `git revert --no-commit <patch-1 sha>` → `swift test --filter ReferenceViolationGuardTests`
     must go **red** on `cascadeChild_isParkedAndReEnqueued_notDeleted` (all three assertions);
     `git reset --hard` → green.
   - `git revert --no-commit <patch-4 sha>` → `swift test --filter FailedAssetDownloadParkTests`
     must go **red** on both tests (the park assertions fail; the husk's NOT NULL constraint error
     surfaces as the recorded issue); `git reset --hard` → green.
   - `git revert --no-commit <patch-5 sha>` → `swift test --filter DeleteLocalDataFailureTests`
     must go **red** on `failedClearThrows` (the `thrownError != nil` assertion); `git reset --hard`
     → green.
   - `git revert --no-commit <patch-6 sha>` → `swift test --filter AuthTransitionRetryTests` must go
     **red** on all three retry tests (`notAuthenticatedSave_…`,
     `accountTemporarilyUnavailableSave_…`, `notAuthenticatedDelete_…`) while the three boundary tests
     stay green; `git reset --hard` → green.
   - `git revert --no-commit <patch-7 sha>` → `swift test --filter UnsentUpdateVisibilityTests` must go
     **red** on `theMirroredServerStampMakesAnUnsentEditCountable` *and*
     `clearingTheServerRecordClearsTheMirror`, while the characterization test
     (`anUnsentUpdateIsInvisibleToEveryNeverConfirmedCount`) stays green — it describes upstream behavior,
     which the patch does not change. `git reset --hard` → green.
   - `git revert --no-commit <patch-7 F2-amendment sha>` → `swift test --filter
     UnsentUpdateVisibilityTests` must go **red** on `aStamplessSaveAckNeverInventsAMirrorStamp` *and*
     `aStamplessReAckPreservesTheEarlierMirrorStamp` (both on the `-1` mechanism), while the other three
     stay green; `git reset --hard` → green.
   - `git revert --no-commit <patch-9 sha>` → `swift test --filter EngineStartRescanTests` must go
     **red** on `aKilledNeverConfirmedSaveIsReEnqueuedAtStart` *and* `aKilledUnsentEditIsReEnqueuedAtStart`
     (the row stays stranded across the restart), while `confirmedRowsAreNotRescannedAtStart` stays
     green; `git reset --hard` → green.
   - **5.3a is checked differently** — a bare revert of its commit also removes the `package`/`upTo:`
     migrate hook, so the restored test file fails to *compile* (loud, but not a red assertion).
     The meaningful check: unregister only the `"Mango: null the legacy -1 mirror sentinels"`
     migration block → `swift test --filter LegacySentinelMigrationTests` must go **red** on
     `theUpgradeNullsLegacySentinelsAndPreservesRealStamps` (the `-1` survives the upgrade); restore
     → green. The loop characterization (`aLegacySentinelLoopsTheRescanOnEveryStart`) stays green
     either way — it pins the mechanism, not the fix.
   - `git revert --no-commit <5.3b sha>` → `swift test --filter DurablePendingLedgerTests` must go
     **red** on all three tests (`aKilledEditOnASlimAckedRowIsReEnqueuedAtStart`,
     `aKilledDeleteIsReEnqueuedAtStart`, `theLedgerClearsOnResolution` — the ledger is never written
     while the engine runs); `git reset --hard` → green.

   - Neutralize `mangoMetadatabaseBusyMode` to `return hostBusyMode` (a bare revert of patch 10 also
     deletes its test file) → `swift test --filter MetadatabaseBusyMode` must go **red** on
     `aDefaultHostConfigurationStillGetsABoundedBusyTimeout`,
     `aHeldWriteLockIsWaitedOutRatherThanFailingImmediately` and
     `theEnginesMetadatabaseConnectionWaitsForALock`, while `theHostsOwnBusyTimeoutIsInheritedVerbatim`
     stays green (it pins the other half); restore → green.
   - Neutralize patch 11 in place (put `deleteShare`'s root-record read back on
     `container.privateCloudDatabase`) → `swift test --filter ParticipantShareDeletionTests` must go
     **red** on `aShareDeletionOnAParticipantClearsTheCachedShare` (a recorded `.zoneNotFound` issue
     plus the stale cached share); restore → green. (Neutralize-in-place from the start — this patch
     shares `SyncEngine.swift` with the five whose bare reverts already rot.)
   - Neutralize patch 8 in place (re-add `state.remove(pendingRecordZoneChanges:)` +
     `clearPersistedPendingRecordZoneChanges` to either `catch` in `nextRecordZoneChangeBatch`'s
     record provider) → `swift test --filter ReadFailureParkTests` must go **red** on
     `aFailedMetadataReadParksTheRecord` for the metadata `catch` and on
     `aFailedRecordReadParksTheRecord` for the user-row `catch` — each branch takes down only its own
     test, and `anAbsentMetadataRowStillLeavesTheQueue` stays green either way (it pins the boundary);
     restore → green.
   - Neutralize patch 16 in place (put either `drop(ifExists: true)` back to a bare `drop()` —
     `tearDownSyncEngine()`'s callback-trigger loop or the per-table `dropTriggers`) → `swift test
     --filter DeleteLocalDataFailureTests` must go **red** on `failedClearIsRetryableInProcess`
     (`no such trigger: …` out of the retry's teardown), while `failedClearThrows` and
     `directCallClearsAndRestarts` stay green; restore → green. Both halves redden it independently
     (verified 2026-09-02).
   - Neutralize patch 17 in place (move `.quotaExceeded` back into the terminal case list on either
     `handleSentRecordZoneChanges` switch and delete its own case) → `swift test --filter
     AuthTransitionRetryTests` must go **red** on `quotaExceededSave_isParked` +
     `quotaExceededSaves_reportOncePerZoneAndCodePerSend` for the save switch and on
     `quotaExceededDelete_isReEnqueuedForRetry` for the delete switch, while the six patch-6 tests
     stay green (they pin the neighbours); restore → green (verified 2026-09-17 by reverting both).
   - Neutralize patch 19 in place (swap `ResignActiveSend.sendIndependently`'s task group for a
     sequential loop that stops sending after the first throw) → `swift test --filter
     ResignActiveSendTests` must go **red** on `aFailedPrivateSend_stillSendsTheSharedDatabase` and
     `aHungPrivateSend_neverDelaysTheSharedDatabase`; restore → green (verified 2026-09-26). Then grep
     that `SyncEngine.init`'s `willResignActive` observer still calls `sendIndependently` — the only
     hunk in an upstream file, iOS-only, invisible to the Mac suite.
   - Neutralize patch 21 in place (make the `isBatchBuild` early return in
     `refreshLastKnownServerRecord` unreachable) → `swift test --filter BatchBuildConfirmationTests`
     must go **red** on `aRefusedFirstSave_staysUnconfirmed_andARestartLandsIt` and
     `aParkedFirstSave_readsUnconfirmedUntilItsAck`; then, restored, drop only its baseline write →
     red on both `aLandedSaveWithALostReply_…` tests; restore → green (verified 2026-11-25).
   - Neutralize patch 22 in place (`parkShare` returns at once and the `changesCount == 0` branch skips
     its insert) → `swift test --filter ShareCacheResolutionTests` must go **red** on every test but
     `aShareWithNoURL_isNotParked`; restored, drop the start task's `retryParkedShares()` call → red on
     `aParkedShare_isRetriedAtEngineStart`; restored, drop the completion block's failure resume in
     `fetchShareMetadata` → red on `aCompletionOnlyFailure_throws_neverHangs` (bounded, ~7 s — never a
     hang); restore → green (verified 2026-11-25).
   - Neutralize patch 27 in place (`WHERE NOT (…)` in `validate(recordName:)` back to a bare `WHERE NOT …`)
     → `swift test --filter RecordNameValidationTests` must go **red** on
     `renamingAKeyToANonASCIIOne_isRefused` and then end the process with a `CKException` on the long
     non-ASCII name; restored, drop the `isValidCloudKitRecordName` filters from the two rescans in
     `SyncEngine.swift` → red on both `aRowAnEarlierBuildLetIn_…` tests; restore → green (verified 2026-12-30).
   - Neutralize patch 12 in place (delete the notify loop at the top of
     `handleFetchedDatabaseChanges`) → `swift test --filter ZonePurgeDelegateTests` must go **red** on
     `aSharedZonePurgeNotifiesTheDelegateBeforeDeletingLocalRows` (zero notices), while
     `anEncryptedDataResetDoesNotNotifyTheDelegate` stays green (it pins the boundary); restore →
     green.

   A rebase that skips these can silently drop a guard. **Before running any of them, read
   "Guard executability" above** — of the pre-Phase-8 guards only five still revert cleanly
   (patch 10's is the fifth); patches 8, 11, 12, 16, 17, 21, 22 and 27 are **neutralize-in-place by definition** (above)
   and don't rot the same way. The byte-identity check described there is the check that actually
   rules out a dropped patch.

   ⚠️ **Run every guard at the branch TIP, by neutralizing the mechanism in place — never by checking
   out a mid-stack commit.** The stack is not buildable commit-by-commit: patch 3 replays with the
   *previous* base's bound and is only retuned in the final commit (step 5), so every intermediate
   commit resolves a `swift-structured-queries` minor the new base's source does not compile against.
   Bisecting the stack fails at the compiler, not at a test.
4b. **Baseline the suite on the previous branch — and prove a "pre-existing" failure is upstream's.**
   Run the full suite on the outgoing `mango/patches-*` branch and diff the failure lists; a failure
   present on both is pre-existing. **Pre-existing is not the same as upstream's** — it only means the
   cause landed before this rebase, which includes our own last patch. Run any such failure against a
   **clean checkout of the base tag**: if it passes there, it is ours, and it is a finding, not a
   baseline. That distinction is exactly what the 1.10.0 retarget got wrong (the two
   `AccountLifecycleTests` failures were 5.3b's, one commit old — now fixed by patch 10), and it is
   what proved `TriggerTests.triggers()` genuinely *was* upstream's stale snapshot.
5. **Manifest check (required):** retune **every** bound in **every** manifest — `Package.swift`,
   `Package@swift-6.1.swift` (since the 1.12.0 base), and `Package@swift-6.0.swift` — to the new
   base tag's own `Package.resolved` pins — the new upstream tag's tested minors, not the previous
   branch's literals. Since 2026-09-02 that is the whole
   dependency list, not just `swift-structured-queries` (§ 3's table). **`ManifestBoundsTests` is
   the automated half of this check**: it fails if any dependency is declared with a bare `from:`,
   and it fails if a bound's floor no longer matches the `Package.resolved` pin — so a rebase that
   forgets to retune goes red instead of shipping. It reads the manifests as text, which is the only
   thing that can catch this: **no behavior test can**, because the suite resolves via this repo's
   own `Package.resolved` and stays green on any version, which is exactly how the original outage
   reached the field. What still needs the eye is the *judgment* — that the new floor is the version
   the new base is genuinely tested against. Two 1.12-era wrinkles: which fallback manifest is
   *live* depends on the toolchain (on 6.1–6.3, `Package@swift-6.1.swift` is the one that actually
   resolves; `Package@swift-6.0.swift` stays inert everywhere we build but drifts silently — it
   spent the whole 1.9 line unbounded before anyone looked), and the committed `Package.resolved`
   is **toolchain-shaped**: re-resolving on a 6.1–6.3 toolchain swaps the tag's
   `swift-issue-reporting` pin for `xctest-dynamic-overlay` (and drops the 6.4-graph-only pins),
   which is expected — commit the resolution this fork's own toolchain produces, since that is what
   the suite runs against, and re-commit it when the toolchain moves (2026-09-25: 6.3.3 → 6.4 put
   the tag's `swift-issue-reporting` pin back; DECISIONS § 1.12.0 retarget, item 3 addendum).
6. Full `swift test` green (known-intermittent issues aside), twice. "Green" means no unexplained
   failure — see 4b before writing one off.
7. Push the branch; update consumers' `Package.swift` `revision:` pins in lockstep.
