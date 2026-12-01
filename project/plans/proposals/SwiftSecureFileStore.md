# Design Proposal: SwiftSecureFileStore

**Status:** PROPOSED 2026-12-01, revised the same day after the owner's review (section 2 gains a fourth implementation, FleetWatch's `StateFiles`; section 4 promotes `read(_:)`, the async wrapper, and the `onTempFileCreated` test seam out of Future Directions; section 11's two newest cases are redesigned to prove a deterministic outcome rather than the absence of a race). Written jointly across two sessions (SwiftMCPServer_7_0_0_Migration and SwiftAccessKit); SwiftAccessKit has not yet reviewed this revision (busy on hub deploys) — the owner has asked to wait for that review before Phase A begins, not just the owner's own sign-off. Nothing in this package is built yet, and **no existing consumer is migrated by this proposal** — see section 3.

**Objective:** One package for the low-level file mechanics that `SecureIdentityFiles` (SwiftIdentity), `FileSupport`/`FileLock` (SwiftAccessKit), `APIKeyStore`'s private file handling (SwiftMCPServer), and `StateFiles` (FleetWatch) each currently reimplement independently: a cross-process exclusive lock, an atomic whole-file replace, and strict ownership/permission checks on read. Build it in isolation, prove it against fixtures that mimic every consumer's real shape, and leave the actual migration of any consumer as a separate, later, deliberately-sequenced step.

**Master Plan Reference:** None yet — this is a new, standalone package with no existing master plan. A `project/master_plan.md` will be created alongside the first release.

## 2. Motivation

**Current situation:** Four packages in the portfolio each own credential- or state-adjacent data in a local file — `SecureIdentityFiles.replace`/`requireFile`/`requireDirectory` for SwiftIdentity's identity store, `FileSupport.replace` + `FileLock` for SwiftAccessKit's `FileMembershipStore`, `APIKeyStore`'s private `acquireLock`/`Data.write(options:.atomic)` for SwiftMCPServer's API keys, and FleetWatch's `StateFiles` for the ticket/state files its window app and reporter agent share. Each was written independently, by different work at different times, to solve the same problem: one writer at a time, the reader never sees a half-written file, and the file stays private to its owner. (A fifth candidate consumer, the admin app's session store, does not exist as a file yet — see section 3.)

**Workaround:** None — each package just reimplemented the mechanics from scratch. There is no workaround in the sense of a known-bad pattern being repeated; the problem is that the *same* pattern was written four times, with four different levels of care, and nobody has a single place to fix a bug in it.

**Drawback, found by direct comparison (not assumed):**

| | `SecureIdentityFiles` (SwiftIdentity) | `FileSupport`/`FileLock` (SwiftAccessKit) | `APIKeyStore` internals (SwiftMCPServer) | `StateFiles` (FleetWatch) |
|---|---|---|---|---|
| Atomic write | `open(O_WRONLY\|O_CREAT\|O_EXCL\|O_NOFOLLOW, 0o600)` + write + `fsync` + `rename(2)` | `FileManager.createFile` (no `O_EXCL`, no `O_NOFOLLOW`) + write + `fsync` + `rename(2)` | `Data.write(to:options:.atomic)` (Foundation-internal), then `setAttributes([.posixPermissions: 0o600])` **afterward** | `Data.write(to:options:.atomic)`, then `setAttributes` **afterward** — same gap as `APIKeyStore` |
| Temp file naming | Hidden dotfile, pid + nanotime suffix | Visible, random UUID suffix | Opaque (inside Foundation) | Opaque (inside Foundation) |
| Symlink safety at the *temporary* path | Yes (`O_EXCL`/`O_NOFOLLOW` refuse a planted link) | No | Unknown — not this package's code to audit | Unknown |
| Symlink safety at the *target* path | Yes — `replace` overwrites the link itself, never follows it through to what it points to (tested: `replaceDoesNotFollow`) | Not tested | Not tested | Not tested |
| 0600 guaranteed from the moment the file exists | Yes — the mode is passed to `open(2)` itself, so there is no window | Yes — `createFile` is given the attribute at creation | **No** — a real window between the atomic write landing and the subsequent `chmod` | **No** — same gap |
| Cross-process lock | Not in this file (SwiftIdentity locks elsewhere, outside the file-mechanics layer) | Dedicated `flock()` on a `.lock` sibling file | Dedicated `flock()` on a sibling lock file that explicitly also covers a usage-tracking sidecar | **None at all** — despite the file being explicitly documented as shared by two real processes (the window app writes the ticket, the agent writes the state; its own doc comment says so) |
| Read-side ownership/permission checks | Yes — `requireFile`/`requireDirectory` refuse group/other-accessible paths and wrong ownership before any read | None found at this layer | None found at this layer | None found at this layer |
| Unreadable-file handling | `unreadable` failure, path named, contents never are | `StoreError.unreadable`; a damaged file is refused, never treated as empty (tested: `unreadable`, `.oneBadEntry`) | Not independently verified here | A decode failure throws `.io(...)` (not silently treated as absent), but a *missing* file and an *unreadable* one are not distinguished the way the other three distinguish them |

This is not cosmetic duplication, and the fourth implementation is the clearest evidence of that: `StateFiles` has no lock at all for a file its own author's comment says two processes share, which is a real, currently-live race, not a theoretical one. `APIKeyStore` and `StateFiles` both have the write-then-chmod ordering gap; only `SecureIdentityFiles` checks ownership and permission bits on the read path rather than only on write. Fixing any one of these findings today would still leave the others with the same class of bug, found independently, if ever — and a fifth consumer writing a fifth implementation remains exactly as likely as a fourth one did.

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
      APIKeyShapedFixtures.swift      — mimics APIKeyStore's usage
      StateFileShapedFixtures.swift   — mimics FleetWatch's StateFiles usage
```

**Phase A (this proposal): build and prove, migrate nothing.** The package is built, tested against the conformance suite and all four fixture sets, and reaches a state the owner can call "drop-in ready" — but `SwiftIdentity`, `SwiftAccessKit`, `SwiftMCPServer`, and `FleetWatch` all keep their current internals completely untouched. No existing release, in flight or shipped, is put at risk. This phase has no dependency on any other package's schedule.

**Phase B (separate, later, not part of this proposal): migrate one consumer at a time.** Once the releases currently in flight (SwiftIdentity 0.13.0, SwiftAccessKit 0.15.0, SwiftAccessHost 0.4.1, the diagnostics hub 0.10.0) have shipped and been seen working, each existing implementation is replaced by a thin wrapper over this package. The order below is a starting point, not a commitment — the owner has said it can be revisited once Phase A's reference implementation exists and its actual fit against each fixture set is seen:

1. `SecureIdentityFiles` — SwiftIdentity is already a dependency of the kit, so this is the lowest-disruption migration and the most natural base to validate the new package's shape against.
2. `StateFiles` (FleetWatch) — moved up from "later" to second, not last, because it is the one real, currently-live gap (no lock on a file two processes actually share today), not a latent one. How soon this actually happens is the owner's call; it is sequenced early here only because the risk is real, not because the code is more ready.
3. `FileMembershipStore` (SwiftAccessKit).
4. `APIKeyStore`'s internals (SwiftMCPServer) — last, inherited automatically by every one of the six MCP servers once it lands, since they all depend on the same `APIKeyStore` already.

Each migration keeps that package's existing tests passing unchanged, plus a mutation check proving the lock and refuse-on-unreadable behaviors still fail the tests when removed (the same discipline `SwiftIdentity`'s `Harness/Mutation` already applies elsewhere). Phase B is intentionally not scheduled by this proposal; the owner decides when.

**A fifth, not-yet-existing consumer:** the admin app's session store (`AccessDaemonCore.AccessSessions` in `SwiftAccessHost`) is an `actor` with no file persistence today — it holds sessions in memory only. If and when it needs to survive a daemon restart, it should be built directly on this package from day one rather than retrofitted, since there is no existing implementation of its own to migrate away from. That is a Phase B decision for whoever builds that persistence, not scheduled here.

## 4. API Surface

No domain types (no `Membership`, no `APIKey`, no `Role`) — this package knows nothing about who holds what. It is strictly the mechanics layer the comparison in section 2 found duplicated. Three things moved here from Future Directions after the owner's review: a combined `read(_:)` (it closes a real race, not just a convenience — see below), an async-safe wrapper (promoted from "someday" to the primary recommended entry point — see below), and instrumentable hooks for the handful of moments tests need to control deterministically (replacing the earlier, rejected plan to prove two of the conformance cases by racing against real timing; see section 11).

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
    case lockUnavailable(String)  // the advisory lock could not be acquired
    case writeFailed(String)      // the atomic replace did not complete; the old file is untouched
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

    /// Opens, checks, and reads a file as one operation: ownership, permission bits, and
    /// "not a symlink" are checked against the **same open file descriptor** this then reads
    /// (`fstat(fd)`, not a separate `lstat(path)` followed by a second `open`). This is the
    /// reason `read(_:)` exists as its own function rather than leaving every caller to write
    /// `requireFile` followed by its own read: that two-call sequence has a real gap between
    /// the check and the use — a file can be swapped (for a symlink, or for one owned by
    /// someone else) in the moment between them. Checking the descriptor that is then read
    /// closes that gap; checking the path and opening it separately cannot.
    public static func read(_ path: String) throws(FileStoreError) -> Data

    /// Writes `data` as a whole, symlink-safe at both the temporary path and the target, 0600
    /// from the moment the file exists (no window at a looser mode), replacing the link at a
    /// target rather than what it points to.
    ///
    /// - Parameter onTempFileCreated: Called once the temporary file exists and has been
    ///   written, before the `rename` that makes it live. A test uses this to deterministically
    ///   observe that exact moment (what the file's mode is, what else is at the temp path) or,
    ///   by throwing, to deterministically simulate the write being interrupted before `rename` —
    ///   `replace` catches a throw here, cleans up the temporary file exactly as it would for its
    ///   own I/O failures, and reports `.writeFailed` without ever calling `rename`, leaving the
    ///   original file exactly as it was (section 11). Production callers never pass one. Absent
    ///   by default and adds no behavior when absent — this is a test seam, not a policy hook.
    public static func replace(
        _ path: String, with data: Data,
        onTempFileCreated: ((_ tempPath: String) throws -> Void)? = nil
    ) throws(FileStoreError)
}

/// A cross-process exclusive lock held for the length of a change, covering the data file and
/// any sidecar a caller names alongside it (`APIKeyStore`'s usage sidecar is the precedent).
/// `replace(_:with:)` never takes one implicitly — a caller that does not need cross-process
/// exclusivity (the keyusage sidecar's own coalesced, best-effort writer, per `KeyUsageTests`)
/// is never forced to pay for a lock it did not ask for.
public struct FileStoreLock {
    public init(path: String) throws(FileStoreError)
    public func release()
}
```

```swift
// Proposed API — async-safe wrapper, the primary way an actor-isolated caller should use this package

/// The same operations as `SecureFileStore`, run off the caller's isolation so an `await` here
/// never blocks an actor's executor on a `flock` wait or an `fsync`.
///
/// This exists because it is already a live concern, not a hypothetical one: `FileMembershipStore`
/// is itself an `actor`, and its async `grant`/`revoke`/`memberships(of:)` call straight into
/// blocking disk I/O today — the actor's isolated executor blocks on real filesystem calls for the
/// length of the lock wait and the `fsync`. Every real consumer of this package (`FileMembershipStore`
/// now, and whichever of `SecureIdentityFiles`/`APIKeyStore`/`StateFiles` migrate under an actor in
/// Phase B) either has this problem today or inherits it the moment it is wrapped by one — so the
/// shared package should not ship only the blocking primitive and leave every consumer to solve the
/// same offloading problem (or not) on its own.
public enum SecureFileStoreAsync {
    public static func requireDirectory(_ path: String) async throws(FileStoreError)
    public static func requireFile(_ path: String) async throws(FileStoreError)
    public static func makeDirectory(_ path: String) async throws(FileStoreError)
    public static func read(_ path: String) async throws(FileStoreError) -> Data
    public static func replace(_ path: String, with data: Data) async throws(FileStoreError)
    public static func stamp(of path: String) async -> FileStamp?
}

/// The async counterpart to `FileStoreLock`: acquires off the caller's isolation, released the
/// same way.
public actor FileStoreLockAsync {
    public init(path: String) async throws(FileStoreError)
    public func release() async
}
```

`replace(_:with:)` and `read(_:)` take `Data`, not `String` (unlike `SecureIdentityFiles`, which is `String`-only today) — every consumer ultimately reads and writes `Data` (JSON-encoded, in every case but the identity store's own flat text, which is itself `Data` under `String`'s encoding), so this lifts the lowest common denominator rather than the highest; a `String` overload can be added if a caller wants it, with no source break.

The offload mechanism behind `SecureFileStoreAsync` (a dedicated serial executor, vs. `Task.detached`, vs. a background `DispatchQueue` bridged with a checked continuation) is deliberately left open — see Open Questions (section 16). What is not open is that the wrapper exists and is the documented, recommended entry point for any actor-isolated caller; the synchronous `SecureFileStore` remains available directly for a caller (like a CLI's `--migrate-keys` one-shot path) that is not actor-isolated and has no isolation to protect.

## 5. MCP Schema

N/A — this is an internal infrastructure package with no public-facing tool surface. Nothing here is called by an AI model directly.

## 6. Constraints & Compliance

**Concurrency:** `SecureFileStore` is a namespace of static functions over `Sendable` value types; `FileStoreLock` holds a raw file descriptor and is not `Sendable` by default (a lock is inherently tied to the thread/task that acquired it until released). `SecureFileStoreAsync` and `FileStoreLockAsync` (section 4) are the primary recommended entry point for any actor-isolated caller — which, per that section's reasoning, is most of them — and exist specifically so an `await` into this package never blocks the caller's own isolated executor on `flock`/`fsync`.
**Determinism:** No randomness except the temporary-file suffix (pid + nanotime, following `SecureIdentityFiles`'s precedent, which is sufficient for uniqueness, not for anything security-sensitive).
**Safety:** No force unwraps. Typed throws (`throws(FileStoreError)`) throughout, matching `SecureIdentityFiles`'s existing convention and this portfolio's general move toward typed throws.
**Linux:** Every function must work identically on Linux (Starscream, Swift 6.4.3) and macOS — `rename(2)`, `open(2)`, `flock(2)`, `lstat`/`stat` are POSIX and already used by at least one of the three existing implementations on both platforms; `#if canImport(Darwin) / Glibc` follows the existing pattern in all three.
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
**External Dependencies:** None (Foundation and the platform's own `Darwin`/`Glibc` only, matching all three existing implementations).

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
- A write interrupted between the temporary file landing and the `rename` leaves the original file untouched — deterministic via the same `onTempFileCreated` hook: the hook throws, `replace` propagates that as `.writeFailed` without ever calling `rename`, and the test asserts the target file's contents are exactly what they were before the call (or, for a target that did not exist yet, that it still does not exist) and that only the now-orphaned temporary file is new. This is a guaranteed code path (the hook's throw is caught and turned into an early return before `rename` is reached), not a race against when a real process happens to die.
- `read(_:)` refuses a path whose checks fail, exactly as `requireFile` does, and returns the file's bytes when they pass — proving the combined check-then-read is at least as strict as the two-call sequence it replaces (direct test, no existing precedent to cite: this function is new in this package, not ported).
- `SecureFileStoreAsync`'s calls never block the calling task's executor for longer than it takes to hand off — proven by running them from inside a custom, single-threaded actor and asserting a second, unrelated task on that same actor continues running concurrently while the first awaits a deliberately slow (artificially delayed) file operation. This is the direct test for the concern section 4 raises about `FileMembershipStore`'s actor blocking on disk I/O today.
- A caller that never asks for a lock is never given one — `replace`/`read` work standalone, matching `KeyUsageRecorder`'s injectable `writer:` closure precedent (`KeyUsageTests`), which already shows production code in this portfolio that must not be forced to pay for a lock it does not need.
- Every case above passes on Linux (Starscream, Swift 6.4.3) as well as macOS, not macOS alone.

**The two cases redesigned after the owner's review, now deterministic rather than racing against real timing:**
- *Symlink at the temporary path.* Originally proposed as "plant a symlink at the expected temp name and hope the test's timing wins the race against the real write" — correctly rejected as proving an absence under one set of timing conditions, not a guarantee. The actual claim is simpler than a race: `open(..., O_EXCL | O_NOFOLLOW, ...)` is specified by POSIX to fail with `EEXIST` when *anything* is already at that path, symlink or not, before any write is attempted — there is no race to win because the temp path's own uniqueness (pid + nanotime, per section 4) makes a pre-existing collision exceedingly unlikely in real use, and the *mechanism* doesn't depend on timing at all. The deterministic test: pre-create a file at the exact temp-path pattern `replace` would choose (by calling `replace` once to observe the pattern via `onTempFileCreated`, or, more directly, by stubbing the suffix generation under test to a known value), assert the second `replace` call refuses with `.alreadyExists`/`.symbolicLink` rather than silently succeeding through or around it. No timing dependency: the collision is arranged, not raced for.
- *0600 with no window at creation.* Originally proposed as "poll the file's mode from a second thread during the write and hope to observe a looser mode before it's fixed" — same flaw, proving absence-under-observation rather than a guarantee, and liable to pass for the wrong reason (not polling fast enough) even on a genuinely buggy implementation. The actual claim is that the mode is passed to `open(2)`'s own `mode` argument at creation, not applied afterward — which is a property of the *call made*, not of timing, and is what `onTempFileCreated` (section 4) exists to test directly: the hook fires after the temp file exists and has been written, before `rename`, and the test asserts `stat` on the temp file *at that exact, guaranteed moment* shows 0600 — not "probably didn't observe anything looser," but "the file this test can see, at the one moment this package guarantees it will show it something, is already 0600." This is the test `onTempFileCreated` was added to section 4 to make possible.

**Fixture sets**, each a small, realistic stand-in for one consumer's actual on-disk shape (not copied from their tests — built fresh, to their documented format):
- **Identity-shaped**: a `verifiers`-style flat file, exercising `requireFile`/`requireDirectory` and `replace` the way `SecureIdentityFiles` is used today.
- **Membership-shaped**: a `{"version": 1, "memberships": [...]}` JSON file with an advisory lock sibling, exercising `FileStoreLock` + `replace` together the way `FileMembershipStore.mutate` does.
- **API-key-shaped**: a `{"keys": [...]}` JSON file plus a separate usage sidecar, exercising the "one lock covers two files" pattern `APIKeyStore.acquireLock()` already documents.
- **State-file-shaped**: a pair of small JSON files (a ticket and a state file) written by two independent callers with no shared lock today, exercising `FileStoreLock` + `replace`/`read` together under genuine two-writer contention — the fixture that specifically proves the gap `StateFiles` has today (section 2) is closed by this package.

**Determinism:** All file content in tests is fixed, not randomly generated; the only randomness in the package itself (the temp-file suffix) is never asserted on by value, only by uniqueness and absence after a successful or failed operation. Every case that section 2's comparison flagged as genuinely new (not ported from an existing test) is designed, per the redesign above, to assert a guaranteed property of a specific call or a specific, deliberately-arranged state — never to observe the absence of a race under one set of timing conditions.

## 12. Architecture Decision Review

**ADR Check:**
- [x] Reviewed — none of the four existing repos' `architecture_decisions.md` (where one exists) records a decision to keep these implementations separate; SwiftAccessKit's own answer when asked directly was "I know of no deliberate reason for the duplication."
- [ ] Does this supersede an existing ADR? No.
- [ ] Does this amend an existing ADR? No.
- [x] New ADR required — in **this** package, once Phase A ships: "File-store mechanics are centralized in SwiftSecureFileStore; existing consumers migrate in Phase B, not automatically." Each of the four existing repos should record its own ADR at the point it actually migrates (Phase B), not now.

## 13. Adversarial Review

**Strongest case for a different approach:** Don't build a fifth implementation — audit `SecureIdentityFiles` for the three real gaps (`FileMembershipStore`'s missing `O_NOFOLLOW`/hidden-temp-name, `APIKeyStore`'s and `StateFiles`'s write-then-chmod window, `StateFiles`'s missing lock entirely), fix those in place, and stop. Four maintained implementations is worse than one extra package, but it is also worse than three fixed-in-place implementations plus the work of inventing a new package's API, test suite, and eventual migration path for all four.

**Why that's not what's proposed:** `SecureIdentityFiles` is `internal` to decisions SwiftIdentity's locking strategy makes elsewhere (its own lock lives outside this file, per the comparison), and is a `String`-only API, not `Data`. Promoting it in place to a shared dependency means SwiftAccessKit and SwiftMCPServer would both depend on SwiftIdentity for file mechanics that have nothing to do with identity — a layering inversion in the other direction (two packages whose actual business is memberships and API keys reaching into an identity package for disk I/O). A small package with no domain concept of "identity," "membership," or "key" is the correct bottom of the stack; where its reference implementation's code *comes from* (largely `SecureIdentityFiles`, per section 3) is a separate question from where it *lives*.

**Where this design is most likely wrong:** It assumes POSIX file semantics (`open`, `rename`, `flock`, `lstat`) are available and sufficient everywhere this portfolio runs. That's true for every platform in use today (macOS, Linux via Starscream) but would not be true if a Windows target were ever added — `rename(2)`'s atomicity guarantee and `flock(2)` are not both available there in the same shape. Nothing in this portfolio targets Windows today, so this is accepted, not solved.

**What an experienced critic would say:** "You're building a fourth thing to avoid maintaining three things, and the fourth thing still has to be maintained." The response: the fourth thing is maintained once, by whoever touches file-storage security next, instead of the same bug class being independently rediscovered (or not) in three places — which is the actual failure mode the comparison in section 2 already demonstrates happened once (the chmod-after-write gap existed and nobody but this proposal's own audit had found it yet).

## 14. Alternatives Considered

**Alternative 1: Fix each of the four implementations independently in place, no shared package.**
- Advantage: No new package, no new dependency for anyone, smallest possible change.
- Disadvantage: The next bug in this class is found four times again, if it is found at all — exactly what already happened once: a third implementation (`APIKeyStore`) repeated the write-then-chmod gap independently, and a fourth (`StateFiles`) repeated it again and omitted the lock entirely. Nothing stops a fifth future consumer from writing a sixth implementation.
- Why rejected: Matches the problem statement in section 2 exactly — this is the status quo, and the status quo is what produced the chmod-after-write gap unnoticed, twice.

**Alternative 2: Promote `SecureIdentityFiles` itself to public API and have the other two packages depend on SwiftIdentity directly.**
- Advantage: No new package to create; reuses already-shipped, already-tested code immediately.
- Disadvantage: Forces two unrelated domains (memberships, API keys) to depend on an identity package for something that is not about identity; `SecureIdentityFiles` is `String`-based where both other consumers need `Data`; SwiftIdentity's own lock lives outside this file today, so the "shared" piece would still be incomplete.
- Why rejected: Layering — see Adversarial Review.

**Alternative 3: A protocol instead of a static-function namespace (`SecureFileStoreProtocol`, with a default/file-backed implementation and room for, e.g., a future in-memory or mocked implementation).**
- Advantage: A consumer could inject a fake for its own unit tests, the way `MembershipStore` already lets `FileMembershipStore` be swapped for a test double; and a protocol is the conventional Swift answer to "how do I make this testable."
- Disadvantage: There is exactly one correct implementation of "atomically replace a file safely" per platform — a protocol earns its keep when more than one legitimate implementation needs to exist, and nothing here has a second one. The actual filesystem behavior under test (symlinks, permissions, `flock` across real processes) is precisely what a fake would not exercise, so a protocol's usual testability win does not apply to this layer. The narrower, real testability gap — a handful of specific moments (mid-replace, lock contention) that are hard to trigger deterministically against the real filesystem — is served by the `onTempFileCreated` hook (section 4) and the async-wrapper's own test seam, not by swapping the whole implementation.
- Why rejected, not deferred: unlike the earlier draft of this proposal, this is not "a smaller shape for now, revisit later" — the reasoning (there is no second legitimate implementation to swap to) does not change with more information the way the migration order might. If a future consumer genuinely needs a different backend (not a fake — an actually different implementation, e.g. something backed by a different OS primitive), that would be new information this reasoning does not anticipate, and the protocol question would be worth reopening then.

## 15. Future Directions

- A `String`-based overload of `replace`/`read`, if a caller prefers it over encoding to `Data` first (no source break either way — see section 4).
- A fifth fixture shape, if the admin app's session store (or any other future consumer) turns out to have a materially different on-disk shape than the four known today once it is actually built.
- Reopening the protocol-vs-concrete question (section 14, Alternative 3) if a future consumer needs a genuinely different backend — not a test fake, an actually different implementation.

## 16. Open Questions

- ~~Exact package/product name~~ — resolved: `SwiftSecureFileStore` for both the repo and the package, confirmed by the owner.
- The exact offload mechanism behind `SecureFileStoreAsync` — a dedicated serial executor, `Task.detached`, or a background `DispatchQueue` bridged with a checked continuation. The wrapper's existence and role as the primary entry point (section 4) is settled; the mechanism underneath it is not.
- Whether a second reviewer should look at the `onTempFileCreated` hook's shape itself (section 4, section 11) before it's trusted — not because it proves an absence (the redesign in section 11 specifically avoids that), but because it is the one piece of test-support surface in the public API, and the owner's standing concern is exactly this: a test seam added to production code is worth a second look at whether it could be misused or is shaped more generally than the tests that justify it need.
- Phase B's migration order (section 3: SwiftIdentity → FleetWatch → SwiftAccessKit → SwiftMCPServer) remains explicitly revisitable once Phase A's reference implementation exists and its actual fit against each fixture set is seen — the owner has confirmed this stays open, not committed now.
- Whether FleetWatch's real, live lock gap (section 2) is urgent enough to warrant a narrow, immediate fix *in FleetWatch itself* (add a plain `flock()`, no new dependency) ahead of Phase B's migration, rather than waiting for this package to exist and be adopted there. This proposal does not resolve that — it is a question about FleetWatch's own risk tolerance in the meantime, independent of whether this package gets built.

## 17. Documentation Strategy

**Documentation Type:** Narrative article required — this changed from the first draft's "API docs only" once section 4 grew to four public types across two files (`SecureFileStore`/`FileStoreLock` and their async counterparts).

**Complexity Threshold Check:**
- Does it combine 3+ APIs? Yes — `SecureFileStore`, `FileStoreLock`, `SecureFileStoreAsync`, and `FileStoreLockAsync` together, plus the `onTempFileCreated` test seam, which needs its own explanation of what it is for and, as pointedly, what it is *not* for (section 16's open question about its shape).
- Does explanation require 50+ lines? Yes — the async-wrapper's own rationale (section 4) and the two redesigned deterministic test techniques (section 11) are each already close to that on their own.
- Does it need theory/background context? Yes — why four implementations existed, what the comparison found, and why a sync primitive plus an async wrapper rather than one or the other, are exactly the kind of context a reader reaching for this package cold needs and a bare function doc comment cannot carry.

**Article name:** `UsingSecureFileStore.md` (not `SecureFileStore`, to avoid the DocC parser conflict the template warns about with a name matching a Swift symbol). Covers: why this package exists (the four-implementation comparison, condensed); when to reach for the sync primitive vs. the async wrapper; what `onTempFileCreated` is for and the warning that production code must never pass one; and a pointer to Phase B for anyone arriving here already planning to migrate a consumer.

If Phase B's migration surfaces a need for a second, migration-specific article (e.g., "Migrating onto SwiftSecureFileStore," written once and reused by every consumer), that is Phase B's own documentation task, separate from this one.
