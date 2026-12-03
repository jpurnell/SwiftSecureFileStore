# Design Proposal: SwiftSecureFileStore

**Status:** PROPOSED 2026-12-01, revised four times. First revision, after the owner's own review: section 2 gained a fourth implementation (FleetWatch's `StateFiles`); section 4 promoted `read(_:)`, an async wrapper, and a public test hook out of Future Directions. Second revision, after SwiftAccessKit's review of that draft (nine numbered findings; see their review, incorporated throughout): the public test hook from the first revision is **withdrawn** — it didn't prove what it claimed and was a real production-safety concern on its own — and replaced with `@testable import` against internal helpers; the FleetWatch "live race" framing from the first revision is **corrected** (it isn't one — two files, each one writer; the real gaps are narrower); temp-name collisions, lock blocking/cancellation/timeout, and a directory-sync-after-rename durability guarantee are added, none of which were in either earlier draft. Third revision, after SwiftAccessKit's review of *that* draft (seven further findings, none a scope change — see their sign-off): the 0600 test is strengthened with an explicit umask so it can't pass on a late `chmod`; `FileStoreLock` becomes a class with a `deinit` instead of a struct a caller can leak by forgetting `release()`; the lock's file creation and timeout-polling mechanics are specified; the async wrapper's offload mechanism is settled (a dedicated serial queue bridged with a checked continuation, not the cooperative thread pool) and `FileStoreLockAsync` drops its unbounded initializer entirely, since an unbounded `flock` wait has no safe place in that pool; the durability promise is split by platform (`F_FULLFSYNC` on Darwin, `fsync` on Linux, stated for both the file and the directory); `read(_:)` adds `O_NONBLOCK`/`O_CLOEXEC` and a size cap; the suffix-generator test seam becomes an injectable parameter instead of global mutable state; and three more files inside SwiftAccessKit itself (`Snapshots.swift`, `AuditLog.swift`, `FileSupport.swift`'s own `createFile` call) are added to section 2 as further instances of the same gap, found by SwiftAccessKit's own reviewer. SwiftAccessKit signed off on Phase A starting with those seven folded in. **Fourth revision, after SwiftMCPServer shipped 8.0.0 the same day (2026-12-02, `a4054e1f`) and changed the ground this proposal stood on:** the steady-state `APIKeyStore` write-then-chmod gap this proposal cited in its first three revisions **no longer exists as described** — 8.0.0 moved the key store to an owner-only SQLite database, out of this package's problem domain entirely (section 2's new "Out of scope" entry). The gap didn't close, though: it moved to `KeyFileImporter.swift`, the new one-time 7.x→8.x migration path, which has the identical write-then-chmod pattern three times over, now against a file that can briefly hold keys in the clear rather than digests. Section 2's table, section 3's Phase B list (item 3), and the relevant fixture are corrected accordingly; no API in section 4 changes, and Phase A's scope (build and prove, migrate nothing) is unchanged. Nothing in this package is built yet, and **no existing consumer is migrated by this proposal** — see section 3.

**Objective:** One package for the low-level file mechanics that `SecureIdentityFiles` (SwiftIdentity), `FileSupport`/`FileLock` (SwiftAccessKit), `KeyFileImporter`'s one-time import/rename sequence (SwiftMCPServer, since 8.0.0 — section 2), and `StateFiles` (FleetWatch) each currently reimplement independently: a cross-process exclusive lock, an atomic whole-file replace, and strict ownership/permission checks on read. Build it in isolation, prove it against fixtures that mimic every consumer's real shape, and leave the actual migration of any consumer as a separate, later, deliberately-sequenced step.

**Master Plan Reference:** None yet — this is a new, standalone package with no existing master plan. A `project/master_plan.md` will be created alongside the first release.

## 2. Motivation

**Current situation:** Four packages in the portfolio each own credential- or state-adjacent data in a local file — `SecureIdentityFiles.replace`/`requireFile`/`requireDirectory` for SwiftIdentity's identity store, `FileSupport.replace` + `FileLock` for SwiftAccessKit's `FileMembershipStore`, `KeyFileImporter`'s one-time 7.x→8.x write/rename sequence for SwiftMCPServer's legacy key file (as of 8.0.0 — see the correction below; the steady-state key store itself moved to SQLite and is no longer this proposal's concern), and FleetWatch's `StateFiles` for the ticket/state files its window app and reporter agent share. Each was written independently, by different work at different times, to solve the same problem: one writer at a time, the reader never sees a half-written file, and the file stays private to its owner. (A fifth candidate consumer, the admin app's session store, does not exist as a file yet — see section 3.)

**Workaround:** None — each package just reimplemented the mechanics from scratch. There is no workaround in the sense of a known-bad pattern being repeated; the problem is that the *same* pattern was written four times, with four different levels of care, and nobody has a single place to fix a bug in it.

**Drawback, found by direct comparison (not assumed):**

| | `SecureIdentityFiles` (SwiftIdentity) | `FileSupport`/`FileLock` (SwiftAccessKit) | `KeyFileImporter` (SwiftMCPServer, since 8.0.0 — see correction below) | `StateFiles` (FleetWatch) |
|---|---|---|---|---|
| Atomic write | `open(O_WRONLY\|O_CREAT\|O_EXCL\|O_NOFOLLOW, 0o600)` + write + `fsync` + `rename(2)` | `FileManager.createFile` (no `O_EXCL`, no `O_NOFOLLOW`) + write + `fsync` + `rename(2)` | `JSONSerialization...write(to:)` / `FileManager.moveItem`, then `setAttributes([.posixPermissions: 0o600])` **afterward**, three times (the retained import file, its rename, and the usage sidecar's rename) | `Data.write(to:options:.atomic)`, then `setAttributes` **afterward** — same gap |
| Temp file naming | Hidden dotfile, pid + nanotime suffix | Visible, random UUID suffix | N/A — writes/moves directly to the final retained-copy path, no temp file at all | Opaque (inside Foundation) |
| Symlink safety at the *temporary* path | Yes (`O_EXCL`/`O_NOFOLLOW` refuse a planted link) | No | N/A, per above | Unknown |
| Symlink safety at the *target* path | Yes — `replace` overwrites the link itself, never follows it through to what it points to (tested: `replaceDoesNotFollow`) | Not tested | Not tested — `JSONSerialization...write(to:)` and `moveItem` do not refuse a symlink at the target | Not tested |
| 0600 guaranteed from the moment the file exists | Yes — the mode is passed to `open(2)` itself. In `SecureIdentityFiles` today this is verified only by reading the call and by a static check that the source never calls `chmod`/`setAttributes` afterward, not by a runtime test; this package (section 11, revised after review) adds the runtime test `SecureIdentityFiles` itself does not have, so the static check and the runtime test both exist here, where only the static check existed in the implementation this table otherwise matches | **Assumed, not independently verified** — `createFile(attributes:)` is passed the mode, but whether Foundation applies it atomically at creation on both Darwin and Linux was not traced into Foundation's own source; do not read the "Yes" the first draft of this table gave it as confirmed | **No** — a real window between the write/move landing and the subsequent `chmod`, three times over | **No** — same gap |
| Cross-process lock | Not in this file (SwiftIdentity locks elsewhere, outside the file-mechanics layer) | Dedicated `flock()` on a `.lock` sibling file | None found — the import runs once, under the store's own directory lock (a different lock, serializing the import against concurrent opens, not this file-write sequence against anything else) | **None** — but see the correction below: this is not the lost-update race the first draft of this table called it |
| Read-side ownership/permission checks | Yes — `requireFile`/`requireDirectory` refuse group/other-accessible paths and wrong ownership before any read | None found at this layer | None found at this layer | None found at this layer |
| Unreadable-file handling | `unreadable` failure, path named, contents never are | `StoreError.unreadable`; a damaged file is refused, never treated as empty (tested: `unreadable`, `.oneBadEntry`) | A format newer than this build knows is refused and left untouched (`unsupportedFormat`); not otherwise independently verified here | A decode failure throws `.io(...)` (not silently treated as absent), but a *missing* file and an *unreadable* one are not distinguished the way the other three distinguish them |

**Correction, after SwiftMCPServer's 8.0.0 release moved the key store off flat files entirely:** the second-revision table above characterized `APIKeyStore`'s steady-state storage as a whole-file atomic write with a write-then-chmod gap, the same class of bug as `StateFiles`. As of SwiftMCPServer 8.0.0 (2026-12-02, `a4054e1f`), that is no longer what `APIKeyStore` does: keys are held in an owner-only SQLite database (`api-keys.sqlite`, WAL, `synchronous = FULL`, one `BEGIN IMMEDIATE` transaction per change) through the SwiftSQLite dependency, not through this package's problem domain at all — see "Out of scope" below. The write-then-chmod gap this proposal's earlier revisions found in `APIKeyStore` didn't get fixed; it moved. `KeyFileImporter.swift` (lines 166–177) is the one-time code path that brings a pre-8.0.0 `api-keys.json` into the database and renames the original away, and it has the identical pattern — write or move, then `setAttributes` afterward — three separate times, once each for the retained (possibly digest-rewritten) copy, its final rename, and the usage sidecar's rename. The new table column above replaces the stale `APIKeyStore internals` one with this.

**What is different about this instance, stated because it changes how Phase B should treat it, not just where it lives:** `KeyFileImporter` runs once per directory, during the 7.x→8.x migration window, not on every request the way the old steady-state write path did — so the exposure is narrower in frequency. It is not narrower in stakes: the file it is moving can hold keys in the clear (`keepingPlaintextCopy`, or the moment before the retained copy is rewritten with digests), so a brief ownership/mode gap here is a plaintext-secret gap, not a digest's. This proposal does not resolve which of those properties should dominate Phase B's priority for it; that stays an open question (section 16), now reopened against a different file than the one the second revision named.

**Correction, after SwiftAccessKit's review: FleetWatch's lock gap is real but was overstated as a "live race" in the first draft of this proposal.** Rereading `StateFiles` on the specific point: `ticketURL` is written only by the window app, `stateURL` only by the reporter agent — two different files, each with exactly one writer. A single writer plus an atomic replace has no lost-update race to begin with, with or without a lock; a reader of either file never sees a half-written one either way, since both go through `Data.write(options:.atomic)`. So the missing `flock()` is not today protecting against a concurrent-write collision that doesn't exist in this code. The two findings that *do* hold for `StateFiles`, unchanged from the first draft: the write-then-chmod window (same gap as `KeyFileImporter`'s, above), and not distinguishing a missing file from an unreadable one the way the other three do. Section 3's migration order and section 16's open question are corrected accordingly.

**Out of scope, stated rather than left implicit:** append-only files — the kit's hash-chained audit log, and any snapshot file written by appending rather than by whole-file replacement — are a structurally different class this package does not address. A whole-file atomic replace and an append that must never corrupt a chain under concurrent writers are different problems with different correct answers (the latter typically wants its own serialization discipline, not `rename(2)`). If an append-only store later wants the same ownership/permission checks this package provides for `requireFile`/`requireDirectory`, those are reusable as-is; the write path is not. **Database-backed stores are the same kind of exclusion, added because SwiftMCPServer's primary key store just became one:** `api-keys.sqlite`'s own durability and locking (WAL, `BEGIN IMMEDIATE`, SwiftSQLite's file creation) are SwiftSQLite's problem, not this package's — a SQLite file's write path is nothing like a whole-file `rename(2)` replace, and this proposal takes no position on whether SwiftSQLite's own file-creation mode is correct (that would be its own audit, of a different package, not raised here or by either reviewer so far).

This is not cosmetic duplication, even with the FleetWatch correction above and the `APIKeyStore`→`KeyFileImporter` correction: `KeyFileImporter` and `StateFiles` both independently have the write-then-chmod gap, and `FileSupport`'s own claim to close it is unverified rather than confirmed. Fixing any one of these findings today would still leave the others with the same class of bug, found independently, if ever — and a fifth consumer writing a fifth implementation remains exactly as likely as a fourth one did, as this release just demonstrated: the gap didn't close when `APIKeyStore` moved to SQLite, it resurfaced one file over, in new code, within the same release that was supposed to make keys safer.

**Further instances, found by SwiftAccessKit's own reviewer inside their own package, during review of this proposal's second revision — not a fifth package, but proof the same gap recurs even within one of the four already counted here:** `Snapshots.swift:378-379` does `data.write(to:options:.atomic)` then `setAttributes([.posixPermissions: 0o600])` afterward — the identical write-then-chmod window as `APIKeyStore` and `StateFiles` — and `Snapshots.swift:318` and `:328` repeat it for copies. `AuditLog.swift:270` and `FileSupport.swift:24` both use `createFile(attributes:)`, the same unverified-atomicity case this proposal already flagged for `FileSupport.replace`. That makes three files with the gap or the doubt inside SwiftAccessKit alone, not one — `FileSupport`/`FileLock`'s row in the table above is the tip of it, not the whole of it. (`AuditLog.swift` is append-only and stays out of scope per above; `Snapshots.swift` and the rest of `FileSupport.swift` are whole-file replace, in scope for Phase B.) These are added to the Phase B list in section 3; SwiftAccessKit has said they will own that migration on the kit side.

## 3. Proposed Architecture — and the two-phase plan

**New package**, sibling repository to the others (not nested inside any of the three): `SwiftSecureFileStore`.

```
SwiftSecureFileStore/
  Sources/SwiftSecureFileStore/
    SecureFileStore.swift       — the public sync API (section 4)
    SecureFileStoreAsync.swift  — the async-safe wrapper (section 4)
    FileStoreError.swift        — the unified error type
  Tests/SwiftSecureFileStoreTests/
    AtomicReplaceTests.swift
    ReadTests.swift
    LockTests.swift
    PermissionTests.swift
    AsyncWrapperTests.swift
    ConformanceSuite.swift      — the shared behavior suite (section 11), run once per fixture set
    Fixtures/
      IdentityShapedFixtures.swift    — mimics SecureIdentityFiles' usage
      MembershipShapedFixtures.swift  — mimics FileMembershipStore's usage
      APIKeyShapedFixtures.swift      — mimics KeyFileImporter's one-time import/rename shape (section 2's correction: no longer APIKeyStore's steady state, which moved to SQLite in 8.0.0)
      StateFileShapedFixtures.swift   — mimics FleetWatch's StateFiles usage
```

**Phase A (this proposal): build and prove, migrate nothing.** The package is built, tested against the conformance suite and all four fixture sets, and reaches a state the owner can call "drop-in ready" — but `SwiftIdentity`, `SwiftAccessKit`, `SwiftMCPServer`, and `FleetWatch` all keep their current internals completely untouched. No existing release, in flight or shipped, is put at risk. This phase has no dependency on any other package's schedule.

**Phase B (separate, later, not part of this proposal): migrate one consumer at a time.** Once the releases currently in flight (SwiftIdentity 0.13.0, SwiftAccessKit 0.15.0, SwiftAccessHost 0.4.1, the diagnostics hub 0.10.0) have shipped and been seen working, each existing implementation is replaced by a thin wrapper over this package. The order below is a starting point, not a commitment — the owner has said it can be revisited once Phase A's reference implementation exists and its actual fit against each fixture set is seen:

1. `SecureIdentityFiles` — SwiftIdentity is already a dependency of the kit, so this is the lowest-disruption migration and the most natural base to validate the new package's shape against.
2. `FileMembershipStore`, `Snapshots.swift`, and `AuditLog.swift`/`FileSupport.swift`'s own `createFile` call (SwiftAccessKit) — SwiftAccessKit has confirmed they will own this migration on the kit side; the extra files were found by their own reviewer during this proposal's review (section 2).
3. `KeyFileImporter` (SwiftMCPServer) — corrected from the second revision's `APIKeyStore internals`: SwiftMCPServer 8.0.0 moved the steady-state key store to an owner-only SQLite database (section 2), so there is no longer a per-request whole-file-replace path to migrate. What remains is the one-time 7.x→8.x import/rename sequence, still inherited by every one of the six MCP servers that depend on `APIKeyStore` — but each server only runs it once, during its own migration window, not on an ongoing basis. Whether that narrower-but-plaintext-adjacent exposure (section 2) belongs ahead of or behind `FileMembershipStore` in practice is explicitly open (section 16); it is listed third here only because that was the second revision's position and nothing yet argues for moving it.
4. `StateFiles` (FleetWatch) — last, not because its gaps don't matter, but because (corrected after review, section 2) its missing lock is not protecting against a race that exists in the current code; its real gaps (the write-then-chmod window, missing-vs-unreadable) are no more urgent than the other three's.

Each migration keeps that package's existing tests passing unchanged, plus a mutation check proving the lock and refuse-on-unreadable behaviors still fail the tests when removed (the same discipline `SwiftIdentity`'s `Harness/Mutation` already applies elsewhere). Phase B is intentionally not scheduled by this proposal; the owner decides when.

**Phase B is complete, 2026-12-03.** All four listed migrations shipped: `SecureIdentityFiles` (SwiftIdentity 0.13.0), `FileMembershipStore`/`Snapshots.swift`/`FileSupport.swift`'s `createFile` call (SwiftAccessKit 0.17.0), `KeyFileImporter` (SwiftMCPServer 8.0.1), and `StateFiles` (FleetWatch 1.3.1, deployed the same day to every enrolled Mac). Each kept its own existing tests green, per the discipline above.

**The fifth, not-yet-existing consumer, closed rather than deferred:** the admin app's session store (`AccessDaemonCore.AccessSessions` in `SwiftAccessHost`) is an `actor` holding sessions in memory only, and this proposal's earlier revisions left open whether it should be built on this package once it needed to survive a daemon restart. Reading its own documentation and tests settles that: "a restart ends every one, which for an administrative session is a property" (`AccessSessions.swift`), and `AccessSessionsTests.swift` asserts exactly that under the name `restart` ("a session does not survive a new table: a restart ends every session"). Surviving a restart is not a gap in `AccessSessions` — it is the opposite of what a ten-minute, non-renewing administrative session is for: a restart forcing every live session back through a fresh passkey assertion is the property, not an oversight. This package's whole-file-replace durability would therefore be solving a problem `AccessSessions` has deliberately chosen not to have. **Decision: `AccessSessions` does not migrate onto `SwiftSecureFileStore`, now or later, unless its own design changes first** (and if it ever does gain disk persistence for an unrelated reason, this package is still the right mechanics layer for it — the decision here is about this actor's current contract, not about this package's fitness).

With Phase B's four real migrations shipped and its one hypothetical consumer explicitly declined rather than left dangling, there is nothing open against this proposal. See the CHANGELOG's `1.0.0` entry.

## 4. API Surface

No domain types (no `Membership`, no `APIKey`, no `Role`) — this package knows nothing about who holds what. It is strictly the mechanics layer the comparison in section 2 found duplicated. Two things moved here from Future Directions after the owner's review: a combined `read(_:)` (it closes a real race, not just a convenience — see below) and an async-safe wrapper (promoted from "someday" to the primary recommended entry point — see below). A third thing, a public test hook, was proposed and then **withdrawn** after SwiftAccessKit's review found it didn't actually prove what it claimed and raised a real production-safety concern about shipping it at all — see "On testing the untestable-looking cases" below, which replaces it.

```swift
// Proposed API — synchronous primitive

/// A path's identity and modification time, to notice that it changed underneath a reader.
public struct FileStamp: Equatable, Sendable {
    public let inode: UInt64
    public let size: Int64
    public let seconds: Int
    public let nanoseconds: Int
}

/// Why an operation on a secure path was refused. Every case names the path, never its contents.
public enum FileStoreError: Error, Equatable, Sendable {
    case unsafePath(String)       // relative, or climbs with ".."
    case unreadable(String)       // not there, or could not be opened/decoded
    case symbolicLink(String)     // a link, whatever it points to
    case wrongKind(String)        // file where a directory was expected, or the reverse
    case notOwned(String)         // belongs to another user
    case permissive(String)       // enterable or readable by group or other
    case alreadyExists(String)    // directory creation only
    case lockUnavailable(String)  // the advisory lock could not be acquired, or timed out — see FileStoreLock below
    case writeFailed(String)      // the atomic replace did not complete; the old file is untouched
    case tooLarge(String)         // read(_:) refused a file past its size cap — see read(_:) below
}

/// The file-system rules every secure store in this portfolio needs: owner-only, owned by the
/// user running the service, never reached through a symbolic link, and written so a reader sees
/// the old file or the new one and never half of either.
public enum SecureFileStore {
    /// A path's modification stamp, or `nil` if there is nothing there.
    public static func stamp(of path: String) -> FileStamp?

    /// Refuses a path that is not an owner-only directory owned by this user.
    public static func requireDirectory(_ path: String) throws(FileStoreError)

    /// Refuses a path that is not an owner-only regular file owned by this user.
    public static func requireFile(_ path: String) throws(FileStoreError)

    /// Creates a directory only the owner can enter, whatever the umask says.
    public static func makeDirectory(_ path: String) throws(FileStoreError)

    /// Opens with `O_NOFOLLOW`, checks, and reads a file as one operation: ownership and
    /// permission bits are checked against the **same open file descriptor** this then reads
    /// (`fstat(fd)`, not a separate `lstat(path)` followed by a second `open`), and `O_NOFOLLOW`
    /// on the `open` itself — not a check made afterward — is what refuses a symlink at this
    /// path rather than silently opening what it points to. This is why `read(_:)` exists as its
    /// own function rather than leaving every caller to write `requireFile` followed by its own
    /// read: that two-call sequence has a real gap between the check and the use — a file can be
    /// swapped (for a symlink, or for one owned by someone else) in the moment between them.
    /// Checking the descriptor that is then read closes that gap.
    ///
    /// **What this does not close, stated rather than implied:** only the final path component
    /// is protected this way. A parent directory swapped out from under a caller between calls
    /// is not detected by this function (the same limitation every one of the four existing
    /// implementations already has via `lstat`/`stat` on a path, not a descriptor chain) — this
    /// closes the gap `requireFile`-then-read has that the others don't, not every gap a fully
    /// hardened implementation would need to close.
    ///
    /// **Two more flags, added because a review found the first two drafts left real openings:**
    /// `open` is called with `O_NONBLOCK` as well as `O_NOFOLLOW` — without it, a FIFO planted at
    /// the path blocks the calling thread inside `open` itself, before `fstat` ever runs, so
    /// `wrongKind` is never reached; `O_NONBLOCK` makes that `open` return immediately instead, and
    /// the FIFO is then refused as the wrong kind, not waited on. `O_CLOEXEC` is also set, so the
    /// descriptor is never inherited by a child process spawned while it is briefly open.
    ///
    /// **Size cap:** `maxSize` bounds how much `read(_:)` will hold in memory at once (default
    /// 16 MiB — comfortably above the largest real file in this portfolio today, VaultMCP's
    /// 219-byte `api-keys.json`, section 9). A file whose `fstat`-reported size exceeds it is
    /// refused with `.tooLarge` before any of its bytes are read, so an oversized or adversarially
    /// large file at a path this package was told to trust cannot be pulled fully into memory by
    /// one call.
    public static func read(_ path: String, maxSize: Int = 16 * 1024 * 1024) throws(FileStoreError) -> Data

    /// Writes `data` as a whole: to a new file only the owner can open, created with mode 0600
    /// passed to `open(2)` itself (never applied afterward), flushed, synced, and renamed over
    /// the target — and, closing a gap neither existing `fsync`-then-`rename` implementation
    /// closes today, the **containing directory is synced after the rename**, so the rename
    /// itself survives a crash rather than only the data inside the file it names. Symlink-safe
    /// at both the temporary path (`O_EXCL | O_NOFOLLOW`: a planted file or link at that exact
    /// name is refused, not raced against) and the target (the link itself is replaced, never
    /// followed through to what it points to).
    ///
    /// **Durability promise, split by platform because a review found "fsync" alone overstates
    /// it on one of them:** on Darwin, the file and the directory are both flushed with
    /// `fcntl(fd, F_FULLFSYNC)` — plain `fsync` on Darwin only pushes to the drive's write cache,
    /// not to the platter/cell, so `F_FULLFSYNC` is what this package actually promises there,
    /// falling back to `fsync` only if `F_FULLFSYNC` itself fails with `ENOTTY` (some filesystems
    /// don't support it). On Linux, `fsync` on both the file descriptor and the directory
    /// descriptor is the whole promise — there is no `F_FULLFSYNC` equivalent needed or available.
    /// Like the directory-sync guarantee itself, which platform-specific call actually ran is
    /// review-enforced, not tested (section 11): no unit test observes a crash.
    ///
    /// **Temp-name collisions, specified because a review found the first draft's naming
    /// (pid + nanotime alone) collision-prone once an async wrapper makes two offloaded calls to
    /// the same target from one process plausible:** the suffix is pid + an in-process atomic
    /// counter + nanotime. On the `EEXIST` `open` would still (rarely) return for two calls whose
    /// counter values somehow coincide across processes, `replace` retries with a freshly drawn
    /// suffix up to five times before reporting `.writeFailed` — a caller never sees a spurious
    /// failure from an internal naming collision in the retry budget's range, and the five-retry
    /// ceiling is itself part of what section 11 tests directly (by exhausting it on purpose).
    public static func replace(_ path: String, with data: Data) throws(FileStoreError)
}

/// A cross-process exclusive lock held for the length of a change, covering the data file and
/// any sidecar a caller names alongside it (`APIKeyStore`'s usage sidecar was the precedent that
/// shaped this, before SwiftMCPServer 8.0.0 moved both the keys and the usage sidecar into one
/// SQLite database and retired the sidecar-plus-lock pattern itself — section 2's correction. The
/// precedent is historical, not live code to point at; the shape still applies to `KeyFileImporter`'s
/// *input*, which is exactly a key file plus a usage sidecar on disk, one time, during import).
/// `replace(_:with:)` never takes one implicitly — a caller that does not need cross-process
/// exclusivity (the keyusage sidecar's own coalesced, best-effort writer, per `KeyUsageTests`)
/// is never forced to pay for a lock it did not ask for.
///
/// **Blocking, cancellation, and reentrancy — specified because the first draft of this
/// proposal left them unstated, which a review correctly flagged:**
/// - `init(path:)` blocks until the lock is acquired, matching the `flock`-based implementations
///   this package has actually read (`FileLock`; also `APIKeyStore.acquireLock()` as it existed
///   before SwiftMCPServer 8.0.0 removed it along with the flat-file store it locked — section 2 —
///   cited here as the precedent that shaped this behavior, not as a currently-live call) — this
///   is not a new blocking behavior for either of those, only the first time it is written down. SwiftIdentity's
///   own lock lives outside `SecureIdentityFiles` (section 2) and was not read closely enough here
///   to claim it blocks the same way; this package's behavior is specified on its own terms, not
///   assumed to match a mechanism this proposal didn't verify.
/// - `init(path:timeout:)` is the bounded-wait alternative this package adds that none of the
///   four existing implementations has: throws `.lockUnavailable` if the lock is not acquired
///   within `timeout`, rather than hanging indefinitely behind a stuck holder.
/// - **`flock(2)`'s blocking wait cannot be cancelled by Swift task cancellation.** A task that
///   cancels while blocked in `init(path:)` does not observe the cancellation until the lock is
///   acquired or the process is killed. Callers that need cancellation should use
///   `init(path:timeout:)` with a bound they are willing to wait past, not the unbounded form,
///   from any context where cancellation matters.
/// - **Not reentrant.** Acquiring a lock on a path already locked by the same task deadlocks —
///   again, matching existing behavior rather than introducing new risk, but worth stating
///   explicitly now that one package has more callers than any of the four did individually.
///
/// **A class with a `deinit`, not a struct — changed after a review pointed out a struct's
/// `release()` is opt-in.** A caller that forgets to call it, or throws between acquiring and
/// releasing, leaked the lock under the first draft's `struct`; nothing enforced the pairing.
/// `FileStoreLock` is now a `final class`; its `deinit` calls the same release path `release()` does, so
/// the lock is freed whether a caller calls `release()` explicitly, lets the value go out of
/// scope normally, or throws past it. Calling `release()` explicitly remains the documented way
/// to free it promptly rather than waiting on ARC; `deinit` is the backstop, not the primary path.
///
/// **How the lock file itself is created, specified because the first two drafts left it
/// implicit:** `open(path, O_CREAT | O_NOFOLLOW, 0o600)` — refusing a symlink at the lock path
/// itself, same as every other path this package touches — followed by an owner check
/// (`fstat` on the now-open descriptor, refusing `.notOwned` if it belongs to someone else)
/// before the `flock(2)` call. A lock file that already exists is reused, not recreated; only
/// its creation is `O_CREAT`-guarded.
///
/// **How the timeout form waits, specified because the first two drafts left this implicit
/// too:** `init(path:timeout:)` does not block inside a single `flock(2)` call — it polls with
/// `flock(fd, LOCK_EX | LOCK_NB)` on a fixed interval (10ms) until either the lock is acquired or
/// the timeout elapses, at which point it throws `.lockUnavailable`. The 10ms interval is a
/// constant, not configurable; nothing in this portfolio's real lock-hold durations (a single
/// `replace` call) makes a shorter or adaptive interval worth the complexity.
public final class FileStoreLock {
    public init(path: String) throws(FileStoreError)
    public init(path: String, timeout: Duration) throws(FileStoreError)
    public func release()
    deinit
}
```

**On testing the untestable-looking cases, after the public hook was withdrawn:** the first draft of this proposal added a public `onTempFileCreated` closure parameter to `replace` so tests could observe the moment before `rename` and simulate an interrupted write. SwiftAccessKit's review found two problems with it: the hook fired *after* the temp file was already written, so a buggy implementation that applied the 0600 mode late (exactly the bug this package exists to rule out) could still pass a test built on it; and shipping a public hook capable of making production `replace` skip its own `rename` is a real misuse risk in exchange for a test convenience. Both are better addressed the way every existing test file in this portfolio already addresses the equivalent problem: `@testable import SwiftSecureFileStore` and call the package's own `internal` helpers directly. The internal temp-file-creation step (before `fsync`/`rename`) and the internal suffix generator become `internal`, not `public`, reachable by the test target exactly as `SecureIdentityFilesTests` already reaches `SecureIdentityFiles`'s internals — and because they are the *real* internal implementation, not a stand-in reached through a hook, a test against them proves the actual mode-at-creation and the actual collision behavior, not an approximation of either. No public surface is added for this; section 11 describes the resulting tests directly.

```swift
// Proposed API — async-safe wrapper, the primary way an actor-isolated caller should use this package

/// The same operations as `SecureFileStore`, run off the caller's isolation so an `await` here
/// never blocks an actor's executor on a `flock` wait or an `fsync`.
///
/// This exists because it is already a live concern, not a hypothetical one: `FileMembershipStore`
/// is itself an `actor`, and its async `grant`/`revoke`/`memberships(of:)` call straight into
/// blocking disk I/O today — the actor's isolated executor blocks on real filesystem calls for the
/// length of the lock wait and the `fsync`. Every real consumer of this package (`FileMembershipStore`
/// now, and whichever of `SecureIdentityFiles`/`KeyFileImporter`/`StateFiles` migrate under an actor in
/// Phase B) either has this problem today or inherits it the moment it is wrapped by one — so the
/// shared package should not ship only the blocking primitive and leave every consumer to solve the
/// same offloading problem (or not) on its own.
public enum SecureFileStoreAsync {
    public static func requireDirectory(_ path: String) async throws(FileStoreError)
    public static func requireFile(_ path: String) async throws(FileStoreError)
    public static func makeDirectory(_ path: String) async throws(FileStoreError)
    public static func read(_ path: String, maxSize: Int = 16 * 1024 * 1024) async throws(FileStoreError) -> Data
    public static func replace(_ path: String, with data: Data) async throws(FileStoreError)
    public static func stamp(of path: String) async -> FileStamp?
}

/// The async counterpart to `FileStoreLock` — with one deliberate difference from it, not an
/// oversight: **there is no unbounded `init(path:)` here.** A review pointed out that an
/// unbounded `flock` wait, run from inside Swift's cooperative thread pool (whether via
/// `Task.detached` or an actor's own executor), parks a pool thread for as long as the wait
/// takes; a handful of callers stuck behind a slow holder is enough to starve unrelated
/// concurrent work that shares the same pool. That is a correctness problem for code that runs
/// on the pool, not an implementation detail to settle later — so the async lock offers only the
/// bounded form, and a caller that genuinely wants to wait indefinitely does so explicitly, by
/// passing a timeout long enough to amount to the same thing, not by getting it as the default.
public actor FileStoreLockAsync {
    public init(path: String, timeout: Duration) async throws(FileStoreError)
    public func release() async
}
```

**The offload mechanism, settled rather than left open:** both `SecureFileStoreAsync` and
`FileStoreLockAsync` run their blocking work (the `open`/`read`/`write`/`fsync`/`rename` calls,
and the lock's `LOCK_NB` polling loop) on one dedicated serial `DispatchQueue`, bridged back to
the caller with `withCheckedThrowingContinuation`. Neither uses `Task.detached` or any other
entry point into Swift's cooperative thread pool: that pool is sized for compute-bound work that
actually yields, and this package's whole reason for an async wrapper (section 4's opening
paragraph) is calls that don't yield — a blocking `flock` wait or a synchronous `fsync` parked on
the cooperative pool is the same problem this wrapper exists to get `FileMembershipStore` away
from, just moved one layer down. A single dedicated queue also means every blocking call this
package makes, across every caller, serializes behind the same bounded resource rather than
spawning an unbounded number of detached threads under concurrent load.

`replace(_:with:)` and `read(_:)` take `Data`, not `String` (unlike `SecureIdentityFiles`, which is `String`-only today) — every consumer ultimately reads and writes `Data` (JSON-encoded, in every case but the identity store's own flat text, which is itself `Data` under `String`'s encoding), so this lifts the lowest common denominator rather than the highest; a `String` overload can be added if a caller wants it, with no source break.

The wrapper exists and is the documented, recommended entry point for any actor-isolated caller; the synchronous `SecureFileStore` remains available directly for a caller (like a CLI's `--migrate-keys` one-shot path) that is not actor-isolated and has no isolation to protect.

## 5. MCP Schema

N/A — this is an internal infrastructure package with no public-facing tool surface. Nothing here is called by an AI model directly.

## 6. Constraints & Compliance

**Concurrency:** `SecureFileStore` is a namespace of static functions over `Sendable` value types; `FileStoreLock` holds a raw file descriptor and is not `Sendable` by default (a lock is inherently tied to the thread/task that acquired it until released). `SecureFileStoreAsync` and `FileStoreLockAsync` (section 4) are the primary recommended entry point for any actor-isolated caller — which, per that section's reasoning, is most of them — and exist specifically so an `await` into this package never blocks the caller's own isolated executor on `flock`/`fsync`.
**Determinism:** No randomness except the temporary-file suffix (pid + an atomic counter + nanotime, not nanotime alone — see section 4's `replace`, revised after a review found the first draft's naming collision-prone under concurrent offloaded calls — which is sufficient for uniqueness, not for anything security-sensitive).
**Safety:** No force unwraps. Typed throws (`throws(FileStoreError)`) throughout, matching `SecureIdentityFiles`'s existing convention and this portfolio's general move toward typed throws.
**Linux:** Every function must work identically on Linux (Starscream, Swift 6.4.3) and macOS — `rename(2)`, `open(2)`, `flock(2)`, `lstat`/`stat` are POSIX and already used by at least one of the four existing implementations on both platforms; `#if canImport(Darwin) / Glibc` follows the existing pattern in each. The one platform-specific branch this package adds on purpose is `replace`'s durability call (section 4): `F_FULLFSYNC` on Darwin, `fsync` on Linux, for both the file and its containing directory.
**MCP Ready:** N/A per section 5.

## 7. Source & API Compatibility

**Breaking changes:** None — this is a new package with no existing API surface, and Phase A (this proposal) changes no existing consumer's code at all.
**Incremental adoption:** Yes, by design — Phase B migrates one consumer at a time, each independently, with no forced ordering beyond the sequence in section 3.
**Type-checking risk:** None — no existing symbol in any of the four repos is touched by this proposal.

## 8. Backend Abstraction

N/A — this is file I/O, not compute.

## 9. Resource Budget

**Data read:** One credential/membership/identity file at a time, whatever size the caller's own file is (today: a few hundred bytes to low kilobytes for every real file in this portfolio — the largest observed, VaultMCP's shared `api-keys.json`, is 219 bytes after the digest migration). This package never reads more than one file per call; it has no cache and no corpus.
**Held vs. streamed:** The whole file's `Data` is held only for the duration of one `replace`/read call, then released. A lock's file descriptor is held only between `FileStoreLock.init` and `.release()`.
**Growth:** None — nothing here accumulates across calls. A caller that grows (more keys, more memberships) is the caller's own growth to budget, unaffected by this package.
**Budget:** Low single-digit megabytes peak, effectively zero at rest (no persistent state between calls).
**Measured by:** N/A at this size — a budget test is not warranted for a package with no accumulating state; this will be revisited if a future consumer's file size assumption changes materially.
**Lifetime:** Each call is a complete, bounded operation; nothing here runs as a long-lived process.

## 10. Dependencies

**Internal Dependencies:** None — this is the lowest layer; nothing in the portfolio is beneath it.
**External Dependencies:** None (Foundation and the platform's own `Darwin`/`Glibc` only, matching all four existing implementations).

## 11. Test Strategy

**Reference truth:** The four existing, already-shipped and already-tested implementations are the reference truth — not an external spec (FleetWatch's `StateFiles` has no dedicated test file for its locking behavior, since it has no locking behavior; its fixture proves the gap, not a ported passing case). Every other case below is drawn from a test that already passes against one of the other three today (cited), not invented fresh.

**Conformance suite** (run once per fixture set — identity-shaped, membership-shaped, API-key-shaped, and state-file-shaped — so the same behavior is proven under all four real shapes, not just one):
- An unreadable or damaged file is an error, never read as empty or skipped (`MembershipStoreTests.unreadable`, `.oneBadEntry`).
- A change is never written over a file that cannot be read (`MembershipStoreTests.noOverwriteOfUnreadable`).
- A refused change leaves the file byte-for-byte as it was (`MembershipStoreTests.refusedChangeLeavesNoTrace`).
- `replace` leaves no temporary file behind, on success or failure (`SecureIdentityFilesTests.replace`).
- `replace` at a target that is a symbolic link replaces the link itself, never writes through it to what it points to (`SecureIdentityFilesTests.replaceDoesNotFollow`).
- A lock held by another process/instance is observed, not silently bypassed; two writers on one file do not lose each other's writes (`MembershipStoreTests.twoWriters`).
- An owner-only directory passes `requireDirectory`; one group/other-enterable is refused as permissive; likewise for `requireFile` (`SecureIdentityFilesTests.directoryPermissions`, `.filePermissions`).
- A path belonging to another user is refused, not silently trusted (implied by `SecureIdentityFiles.require`'s `notOwned` case; needs an explicit test — not exercised directly in `SecureIdentityFilesTests` today since the test runs as a single user).
- `makeDirectory` yields 0700 regardless of the process umask, and refuses a path that already exists (`SecureIdentityFilesTests.makeDirectory`).
- A relative path, or one that climbs with `..`, is refused before touching the filesystem (`SecureIdentityFilesTests.unsafePaths`).
- `stamp(of:)` changes when the file is replaced and is `nil` when nothing is there (`SecureIdentityFilesTests.stamps`).
- `read(_:)` refuses a path whose checks fail, exactly as `requireFile` does, and returns the file's bytes when they pass — proving the combined check-then-read is at least as strict as the two-call sequence it replaces (direct test, no existing precedent to cite: this function is new in this package, not ported). A separate case covers the limitation section 4 now states explicitly: a symlink at the target's *parent directory* (not the final component) is not caught by `read(_:)`, matching the same limitation in all four existing implementations — this test exists to document the boundary, not to claim it is closed.
- `SecureFileStoreAsync`'s calls never block the calling task's executor for longer than it takes to hand off — proven by running them from inside a custom, single-threaded actor and asserting a second, unrelated task on that same actor continues running concurrently while the first awaits a deliberately slow (artificially delayed) file operation. This is the direct test for the concern section 4 raises about `FileMembershipStore`'s actor blocking on disk I/O today.
- A caller that never asks for a lock is never given one — `replace`/`read` work standalone, matching `KeyUsageRecorder`'s injectable `writer:` closure precedent (`KeyUsageTests`), which already shows production code in this portfolio that must not be forced to pay for a lock it does not need.
- Every case above passes on Linux (Starscream, Swift 6.4.3) as well as macOS, not macOS alone.

**Cases redesigned or added after SwiftAccessKit's second-revision review, using `@testable import` against the package's own internals rather than the withdrawn public hook (section 4):**
- *0600 at creation.* The withdrawn `onTempFileCreated` hook fired *after* the temp file was written, so it could not actually distinguish "mode passed to `open(2)`" from "file created looser, then `chmod`'d before the hook ran" — exactly the bug this guarantee exists to rule out, and the review caught that the test as designed would pass either way. The internal step that calls `open(2)` (not `public`, reachable from the test target via `@testable import`) is tested directly: call it, `stat` the result immediately in the same call stack, assert 0600, with the process umask deliberately set to `0` (not the default) so the assertion does not depend on — and cannot be accidentally satisfied by — the umask narrowing an otherwise looser mode. A **second** pass of the same test sets the umask to `0o777` instead and asserts the resulting mode is `0000`, not `0600`: a review caught that the umask-0 test alone cannot tell "mode passed to `open(2)`" from "opened looser, then `chmod`'d inside the same internal step before `stat` ever ran" — a late `chmod` would still read back as 0600 under umask 0, but under umask `0o777` it would read back as 0000 only if the mode genuinely came from `open(2)`'s own argument (which the umask can only narrow, never widen) and nothing re-applied it afterward. Both assertions together prove the property of the call made, not an observation during a window. A third, static check — not a runtime test — confirms by source inspection that no file in `Sources/` calls `chmod`/`setAttributes(.posixPermissions:)` anywhere after a file's creation, so the two runtime assertions and the one static guarantee the comparison table (section 2) now cites are all three actually present, not just described.
- *Temp-path collision.* The withdrawn hook also could not arrange a real collision before the real `open` ran, and the test as drafted expected `.alreadyExists`, which section 4 reserves for directory creation — a real inconsistency the review caught. The internal suffix generator takes an `internal` parameter with a default (`internal static func makeTempSuffix(random: () -> UInt32 = SystemRandomNumberGenerator.next)` in shape, not literally this signature) rather than reading global mutable state — a review pointed out that a shared mutable "known value" breaks the moment two of these tests run in parallel, which Swift Testing does by default. A test overrides the parameter directly (no shared state, safe under parallel execution), pre-creates a file at the exact computed path, and calls the internal single-attempt write step directly: it refuses with `EEXIST`-mapped-to-`.writeFailed` (not `.alreadyExists`), proving `O_EXCL` does what it claims without timing. A second test exhausts the real `replace`'s five-retry budget (section 4) by overriding the same parameter to produce five known-colliding values in sequence, pre-creating files at all five, and asserts `.writeFailed` only after the fifth, proving the retry count is what it claims and the ceiling is real.
- *Write interrupted before `rename`.* Rather than throwing out of a hook mid-`replace`, the internal "write and fsync the temp file" step and the internal "rename and sync the directory" step are tested as the two separate internal calls they are (`@testable import` again): call the first alone, assert the temp file exists with the right content and mode, then assert — without ever calling the second — that the *target* path is untouched (or still absent) and only the orphaned temp file is new. This is the actual code structure, not a simulation of it.
- *Directory sync and the platform-specific durability call after rename.* Neither `fsync`'s nor `F_FULLFSYNC`'s effect is observable without an actual crash, so this is not tested by assertion the way the cases above are — it is enforced by code review (the single `replace` implementation has one code path per platform, and the directory-sync call is unconditional on it, not behind a flag that could be silently skipped) and recorded here as a review-enforced guarantee rather than a tested one, the same honest distinction section 2 now draws for `0600`-by-review versus `0600`-by-mode-argument. What *is* tested at runtime: on Darwin, that the `F_FULLFSYNC` code path is reached and its `ENOTTY` fallback to plain `fsync` actually runs when `fcntl` is made to return that error (via a test-only file descriptor wrapper, not a real filesystem that rejects it) — proving the fallback exists and fires, even though the underlying guarantee it provides still cannot be observed.
- *Lock timeout.* `FileStoreLock.init(path:timeout:)` throws `.lockUnavailable` within the specified bound when another `FileStoreLock` already holds the path — tested by holding the lock from one task and asserting the second call's wall-clock duration is close to, not far past, the timeout, and separately that it actually polled (more than one `LOCK_NB` attempt occurred) rather than returning immediately. A second test documents (via a long synchronous `init(path:)` call against a held lock, run with a strict overall test timeout rather than an in-API one) that the *unbounded, synchronous* `FileStoreLock.init(path:)` is not cancelled by task cancellation while blocked in `flock(2)` — an assertion that the limitation is real and present, not a claim that this package works around it, matching section 4's documented warning. (`FileStoreLockAsync` has no unbounded initializer to test this way — section 4 — so this case is specific to the synchronous lock.)
- *Lock file creation and ownership.* A fresh `FileStoreLock.init(path:)` on a path with nothing there creates the lock file with mode 0600 and refuses to proceed (`.notOwned`) if the path already exists owned by another user — the same ownership check `requireFile` performs, applied to the lock file itself, tested directly rather than only described.
- *`FileStoreLock` as a class, not a struct.* A test constructs a `FileStoreLock`, lets it go out of scope without calling `release()`, and asserts a second `FileStoreLock` on the same path can then be acquired — proving `deinit` actually releases the lock rather than only documenting that it should.
- *`read(_:)` against a FIFO.* A test creates a FIFO (`mkfifo`) at the target path and calls `read(_:)` against it with a short overall test timeout: the call must return `.wrongKind` promptly, not hang inside `open`, proving `O_NONBLOCK` is actually doing its job rather than only being present in the flags.
- *`read(_:)`'s size cap.* A test writes a file larger than a small `maxSize` passed explicitly and asserts `.tooLarge`, then asserts (via a byte-counting wrapper around the underlying read, available to the test target through `@testable import`) that the refusal happens before the full file is read into memory, not after.

**Fixture sets**, each a small, realistic stand-in for one consumer's actual on-disk shape (not copied from their tests — built fresh, to their documented format):
- **Identity-shaped**: a `verifiers`-style flat file, exercising `requireFile`/`requireDirectory` and `replace` the way `SecureIdentityFiles` is used today.
- **Membership-shaped**: a `{"version": 1, "memberships": [...]}` JSON file with an advisory lock sibling, exercising `FileStoreLock` + `replace` together the way `FileMembershipStore.mutate` does.
- **API-key-shaped**: a `{"keys": [...]}` JSON file plus a separate usage sidecar — the exact shape `KeyFileImporter` reads as its *input* during a one-time 7.x→8.x import (section 2), not a shape anything reads or writes on an ongoing basis since SwiftMCPServer 8.0.0. Exercises `replace`'s symlink- and collision-safety against the write/rename sequence import performs; does not exercise `FileStoreLock`, since import runs under the store's own directory lock rather than one this package would provide (section 2's correction).
- **State-file-shaped**: two small, independent JSON files (a ticket and a state file), each written by exactly one caller — corrected from the first draft's "genuine two-writer contention," which overstated what `StateFiles` actually does (section 2). This fixture exercises `replace`/`read` on two single-writer files, proving the write-then-chmod and missing-vs-unreadable fixes apply to `StateFiles`'s actual shape; it does not exercise `FileStoreLock` contention, because `StateFiles` has none to migrate onto a lock in the first place.

**Determinism:** All file content in tests is fixed, not randomly generated; the tests above that need a known temp-file suffix pass one directly through the generator's injectable parameter (not a shared mutable global, per the review above — section 4, section 11), so they are safe under Swift Testing's default parallel execution and never depend on another test's state. The suffix is otherwise never asserted on by value, only by uniqueness and absence after a successful or failed operation. Every case that section 2's comparison flagged as genuinely new (not ported from an existing test) now asserts a guaranteed property of a specific internal call or a specific, deliberately-arranged state — never the absence of a race under one set of timing conditions — except the directory-sync and platform-durability cases, honestly stated as review-enforced rather than tested, because no assertion in a unit test can observe either one directly.

## 12. Architecture Decision Review

**ADR Check:**
- [x] Reviewed — none of the four existing repos' `architecture_decisions.md` (where one exists) records a decision to keep these implementations separate; SwiftAccessKit's own answer when asked directly was "I know of no deliberate reason for the duplication."
- [ ] Does this supersede an existing ADR? No.
- [ ] Does this amend an existing ADR? No.
- [x] New ADR required — in **this** package, once Phase A ships: "File-store mechanics are centralized in SwiftSecureFileStore; existing consumers migrate in Phase B, not automatically." Each of the four existing repos should record its own ADR at the point it actually migrates (Phase B), not now.

## 13. Adversarial Review

**Strongest case for a different approach:** Don't build a fifth implementation — audit `SecureIdentityFiles` for the three real gaps (`FileMembershipStore`'s missing `O_NOFOLLOW`/hidden-temp-name, `KeyFileImporter`'s and `StateFiles`'s write-then-chmod window, `StateFiles`'s missing lock entirely), fix those in place, and stop. Four maintained implementations is worse than one extra package, but it is also worse than three fixed-in-place implementations plus the work of inventing a new package's API, test suite, and eventual migration path for all four. (This gap moved once already, from `APIKeyStore` to `KeyFileImporter`, over the course of this proposal's own review — section 2 — which is itself evidence against "fix the three/four we know about and stop": the thing to fix keeps changing shape.)

**Why that's not what's proposed:** `SecureIdentityFiles` is `internal` to decisions SwiftIdentity's locking strategy makes elsewhere (its own lock lives outside this file, per the comparison), and is a `String`-only API, not `Data`. Promoting it in place to a shared dependency means SwiftAccessKit and SwiftMCPServer would both depend on SwiftIdentity for file mechanics that have nothing to do with identity — a layering inversion in the other direction (two packages whose actual business is memberships and API keys reaching into an identity package for disk I/O). A small package with no domain concept of "identity," "membership," or "key" is the correct bottom of the stack; where its reference implementation's code *comes from* (largely `SecureIdentityFiles`, per section 3) is a separate question from where it *lives*.

**Where this design is most likely wrong:** It assumes POSIX file semantics (`open`, `rename`, `flock`, `lstat`) are available and sufficient everywhere this portfolio runs. That's true for every platform in use today (macOS, Linux via Starscream) but would not be true if a Windows target were ever added — `rename(2)`'s atomicity guarantee and `flock(2)` are not both available there in the same shape. Nothing in this portfolio targets Windows today, so this is accepted, not solved.

**What an experienced critic would say:** "You're building a fourth thing to avoid maintaining three things, and the fourth thing still has to be maintained." The response: the fourth thing is maintained once, by whoever touches file-storage security next, instead of the same bug class being independently rediscovered (or not) in three places — which is the actual failure mode the comparison in section 2 already demonstrates happened twice now: once as the original `APIKeyStore`/`StateFiles` duplication this proposal was written to address, and once more when `APIKeyStore` moved to SQLite in 8.0.0 and the identical write-then-chmod gap simply reappeared in the new `KeyFileImporter` code written to replace it — in the same release, by the same team, with the fix for exactly this class of bug already written down in this proposal and not yet shipped anywhere.

## 14. Alternatives Considered

**Alternative 1: Fix each of the four implementations independently in place, no shared package.**
- Advantage: No new package, no new dependency for anyone, smallest possible change.
- Disadvantage: The next bug in this class is found four times again, if it is found at all — exactly what already happened: a third implementation (`APIKeyStore`, at the time) repeated the write-then-chmod gap independently, a fourth (`StateFiles`) repeated it again and omitted the lock entirely, and then — after this proposal was already written and under review — `APIKeyStore`'s own replacement, `KeyFileImporter`, repeated it a fifth time in brand-new code shipped the same week (section 2). Nothing stops a sixth future consumer, or a sixth rewrite of an existing one, from writing the gap in yet again.
- Why rejected: Matches the problem statement in section 2 exactly — this is the status quo, and the status quo is what produced the chmod-after-write gap unnoticed, twice.

**Alternative 2: Promote `SecureIdentityFiles` itself to public API and have the other two packages depend on SwiftIdentity directly.**
- Advantage: No new package to create; reuses already-shipped, already-tested code immediately.
- Disadvantage: Forces two unrelated domains (memberships, API keys) to depend on an identity package for something that is not about identity; `SecureIdentityFiles` is `String`-based where both other consumers need `Data`; SwiftIdentity's own lock lives outside this file today, so the "shared" piece would still be incomplete.
- Why rejected: Layering — see Adversarial Review.

**Alternative 3: A protocol instead of a static-function namespace (`SecureFileStoreProtocol`, with a default/file-backed implementation and room for, e.g., a future in-memory or mocked implementation).**
- Advantage: A consumer could inject a fake for its own unit tests, the way `MembershipStore` already lets `FileMembershipStore` be swapped for a test double; and a protocol is the conventional Swift answer to "how do I make this testable."
- Disadvantage: There is exactly one correct implementation of "atomically replace a file safely" per platform — a protocol earns its keep when more than one legitimate implementation needs to exist, and nothing here has a second one. The actual filesystem behavior under test (symlinks, permissions, `flock` across real processes) is precisely what a fake would not exercise, so a protocol's usual testability win does not apply to this layer. The narrower, real testability gap — a handful of specific moments (mode at creation, temp-path collisions, the write/rename boundary) that are hard to trigger deterministically against the real filesystem — turned out to need no new public surface at all once reviewed: `@testable import` against the package's own internals (section 4, section 11) reaches them directly, the same way every existing test file in this portfolio already reaches its own package's internals.
- Why rejected, not deferred: unlike the earlier draft of this proposal, this is not "a smaller shape for now, revisit later" — the reasoning (there is no second legitimate implementation to swap to) does not change with more information the way the migration order might. If a future consumer genuinely needs a different backend (not a fake — an actually different implementation, e.g. something backed by a different OS primitive), that would be new information this reasoning does not anticipate, and the protocol question would be worth reopening then.

## 15. Future Directions

- A `String`-based overload of `replace`/`read`, if a caller prefers it over encoding to `Data` first (no source break either way — see section 4).
- A fifth fixture shape, if the admin app's session store (or any other future consumer) turns out to have a materially different on-disk shape than the four known today once it is actually built.
- Reopening the protocol-vs-concrete question (section 14, Alternative 3) if a future consumer needs a genuinely different backend — not a test fake, an actually different implementation.

## 16. Open Questions

- ~~Exact package/product name~~ — resolved: `SwiftSecureFileStore` for both the repo and the package, confirmed by the owner.
- ~~Whether a second reviewer should look at the public test-hook's shape~~ — resolved by removing the hook: the review that was asked for found it didn't prove what it claimed, and the fix (section 4) was to withdraw it rather than narrow it. `@testable import` against internals, matching every existing test file in this portfolio, replaces it.
- ~~Whether FleetWatch's lock gap is urgent enough for a narrow immediate fix ahead of Phase B~~ — resolved by correction: it is not a live race (section 2), so there is no urgency argument to answer.
- ~~The exact offload mechanism behind `SecureFileStoreAsync` and `FileStoreLockAsync`~~ — resolved in the third revision: a dedicated serial `DispatchQueue` bridged with a checked continuation, not `Task.detached` or any other entry into the cooperative pool (section 4). `FileStoreLockAsync` also lost its unbounded initializer as part of the same fix — only the timeout form exists there.
- ~~Whether a second reviewer should look at the proposal again after the second revision~~ — resolved: SwiftAccessKit reviewed the second revision, found seven further items (none a scope change), and has signed off on Phase A starting once they are folded in — which this, the third revision, does.
- Phase B's migration order (section 3: SwiftIdentity → SwiftAccessKit → SwiftMCPServer → FleetWatch) remains explicitly revisitable once Phase A's reference implementation exists and its actual fit against each fixture set is seen — the owner has confirmed this stays open, not committed now. SwiftAccessKit's own Phase B scope grew in the third revision (`Snapshots.swift`, `AuditLog.swift`'s `FileSupport.swift` call) and SwiftMCPServer's item changed shape entirely in the fourth (`APIKeyStore internals` → `KeyFileImporter`, section 2) but the order itself is unchanged.
- New in the fourth revision: whether `KeyFileImporter`'s write-then-chmod window should actually rank ahead of `FileMembershipStore` in Phase B priority, not just position in a list — it runs far less often (once per directory, at import) but against a file that can briefly hold plaintext keys, where `FileMembershipStore`'s gaps are narrower in consequence (section 2) but live on every mutation. This proposal takes no position; it is a priority question for whoever schedules Phase B, informed by how many directories still have an unimported `api-keys.json` sitting in the portfolio at that time.
- Whether the directory-sync-after-rename and platform-durability guarantees (section 4, section 11) being review-enforced rather than tested is acceptable for a package multiple security-relevant stores will eventually depend on, or whether either needs a stronger check (e.g., a Linux-specific test using `strace`/`dtrace` to confirm the `fsync` syscall on the directory descriptor actually happens, rather than trusting code review alone). Raised by the same reviewer who found the cases that needed redesigning in the second revision; not yet answered, and not raised again in the third-revision review, so still open rather than newly resolved.
- Whether `FileSupport`'s 0600-at-creation claim, and the same unverified-atomicity question now also raised against `AuditLog.swift:270` (section 2, third revision), should be independently traced into Foundation's source before Phase B migrates `FileMembershipStore` or `AuditLog.swift`, given this package's own `replace` does not rely on `FileManager.createFile` and so does not inherit whatever the answer turns out to be — this matters for *characterizing the gap being closed* at migration time, not for this package's own correctness now.

## 17. Documentation Strategy

**Documentation Type:** Narrative article required — this changed from the first draft's "API docs only" once section 4 grew to four public types across two files (`SecureFileStore`/`FileStoreLock` and their async counterparts).

**Complexity Threshold Check:**
- Does it combine 3+ APIs? Yes — `SecureFileStore`, `FileStoreLock` (with its two initializers and their blocking/cancellation/reentrancy rules), `SecureFileStoreAsync`, and `FileStoreLockAsync` together.
- Does explanation require 50+ lines? Yes — the async-wrapper's own rationale (section 4), the lock's blocking/cancellation/timeout rules, and the retry-on-collision behavior are each already close to that on their own.
- Does it need theory/background context? Yes — why four implementations existed, what the comparison found (including the FleetWatch correction, which is itself worth a reader understanding rather than just the final table), and why a sync primitive plus an async wrapper rather than one or the other.

**Article name:** `UsingSecureFileStore.md` (not `SecureFileStore`, to avoid the DocC parser conflict the template warns about with a name matching a Swift symbol). Covers: why this package exists (the four-implementation comparison, condensed, including what the FleetWatch correction changed, the further SwiftAccessKit-internal instances the third revision added, and the fourth revision's `APIKeyStore`→`KeyFileImporter` correction — itself the clearest illustration of why centralizing this matters, since the gap moved rather than closing); when to reach for the sync primitive vs. the async wrapper, and why the async lock has no unbounded form when the sync one does; `FileStoreLock`'s blocking, timeout, non-reentrant, and class-with-`deinit` rules, including how the lock file itself is created and how the timeout polls; the Darwin/Linux split in `replace`'s durability guarantee; and a pointer to Phase B for anyone arriving here already planning to migrate a consumer.

If Phase B's migration surfaces a need for a second, migration-specific article (e.g., "Migrating onto SwiftSecureFileStore," written once and reused by every consumer), that is Phase B's own documentation task, separate from this one.
