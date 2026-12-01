# Design Proposal: SwiftSecureFileStore

**Status:** PROPOSED 2026-12-01, for the owner. Written jointly across two sessions (SwiftMCPServer_7_0_0_Migration and SwiftAccessKit); shared with SwiftAccessKit for review before any code is written. Nothing in this package is built yet, and **no existing consumer is migrated by this proposal** — see section 3.

**Objective:** One package for the low-level file mechanics that `SecureIdentityFiles` (SwiftIdentity), `FileSupport`/`FileLock` (SwiftAccessKit), and `APIKeyStore`'s private file handling (SwiftMCPServer) each currently reimplement independently: a cross-process exclusive lock, an atomic whole-file replace, and strict ownership/permission checks on read. Build it in isolation, prove it against fixtures that mimic all three consumers' real shapes, and leave the actual migration of any consumer as a separate, later, deliberately-sequenced step.

**Master Plan Reference:** None yet — this is a new, standalone package with no existing master plan. A `project/master_plan.md` will be created alongside the first release.

## 2. Motivation

**Current situation:** Three packages in the portfolio each own credential-adjacent data in a local file — `SecureIdentityFiles.replace`/`requireFile`/`requireDirectory` for SwiftIdentity's identity store, `FileSupport.replace` + `FileLock` for SwiftAccessKit's `FileMembershipStore`, and `APIKeyStore`'s private `acquireLock`/`Data.write(options:.atomic)` for SwiftMCPServer's API keys. Each was written independently, by different work at different times, to solve the same problem: one writer at a time, the reader never sees a half-written file, and the file stays private to its owner.

**Workaround:** None — each package just reimplemented the mechanics from scratch. There is no workaround in the sense of a known-bad pattern being repeated; the problem is that the *same* pattern was written three times, with three different levels of care, and nobody has a single place to fix a bug in it.

**Drawback, found by direct comparison (not assumed):**

| | `SecureIdentityFiles` (SwiftIdentity) | `FileSupport`/`FileLock` (SwiftAccessKit) | `APIKeyStore` internals (SwiftMCPServer) |
|---|---|---|---|
| Atomic write | `open(O_WRONLY\|O_CREAT\|O_EXCL\|O_NOFOLLOW, 0o600)` + write + `fsync` + `rename(2)` | `FileManager.createFile` (no `O_EXCL`, no `O_NOFOLLOW`) + write + `fsync` + `rename(2)` | `Data.write(to:options:.atomic)` (Foundation-internal), then `setAttributes([.posixPermissions: 0o600])` **afterward** |
| Temp file naming | Hidden dotfile, pid + nanotime suffix | Visible, random UUID suffix | Opaque (inside Foundation) |
| Symlink safety at the *temporary* path | Yes (`O_EXCL`/`O_NOFOLLOW` refuse a planted link) | No | Unknown — not this package's code to audit |
| Symlink safety at the *target* path | Yes — `replace` overwrites the link itself, never follows it through to what it points to (tested: `replaceDoesNotFollow`) | Not tested | Not tested |
| 0600 guaranteed from the moment the file exists | Yes — the mode is passed to `open(2)` itself, so there is no window | Yes — `createFile` is given the attribute at creation | **No** — there is a real window between the atomic write landing and the subsequent `chmod` |
| Cross-process lock | Not in this file (SwiftIdentity locks elsewhere, outside the file-mechanics layer) | Dedicated `flock()` on a `.lock` sibling file | Dedicated `flock()` on a sibling lock file that explicitly also covers a usage-tracking sidecar |
| Read-side ownership/permission checks | Yes — `requireFile`/`requireDirectory` refuse group/other-accessible paths and wrong ownership before any read | None found at this layer | None found at this layer |
| Unreadable-file handling | `unreadable` failure, path named, contents never are | `StoreError.unreadable`; a damaged file is refused, never treated as empty (tested: `unreadable`, `oneBadEntry`) | Not independently verified here |

This is not cosmetic duplication. `APIKeyStore`'s write-then-chmod ordering is a narrower but real exposure the other two do not have, and only `SecureIdentityFiles` checks ownership and permission bits on the read path rather than only on write. Fixing any one of these findings today would still leave the other two implementations with the same class of bug, found independently, if ever.

## 3. Proposed Architecture — and the two-phase plan

**New package**, sibling repository to the others (not nested inside any of the three): `SwiftSecureFileStore`.

```
SwiftSecureFileStore/
  Sources/SwiftSecureFileStore/
    SecureFileStore.swift       — the public API (section 4)
    FileStoreError.swift        — the unified error type
  Tests/SwiftSecureFileStoreTests/
    AtomicReplaceTests.swift
    LockTests.swift
    PermissionTests.swift
    ConformanceSuite.swift      — the shared behavior suite (section 11), run three times
    Fixtures/
      IdentityShapedFixtures.swift   — mimics SecureIdentityFiles' usage
      MembershipShapedFixtures.swift — mimics FileMembershipStore's usage
      APIKeyShapedFixtures.swift     — mimics APIKeyStore's usage
```

**Phase A (this proposal): build and prove, migrate nothing.** The package is built, tested against the conformance suite and the three fixture sets, and reaches a state the owner can call "drop-in ready" — but `SwiftIdentity`, `SwiftAccessKit`, and `SwiftMCPServer` all keep their current internals completely untouched. No existing release, in flight or shipped, is put at risk. This phase has no dependency on the other two packages' schedules.

**Phase B (separate, later, not part of this proposal): migrate one consumer at a time.** Once the releases currently in flight (SwiftIdentity 0.13.0, SwiftAccessKit 0.15.0, SwiftAccessHost 0.4.1, the diagnostics hub 0.10.0) have shipped and been seen working, each of the three existing implementations is replaced by a thin wrapper over this package, in the order: `SecureIdentityFiles` first (SwiftIdentity is already a dependency of the kit, so this is the lowest-disruption migration and the most natural base to validate the new package's shape against), then `FileMembershipStore`, then `APIKeyStore`'s internals last (which every one of the six MCP servers inherits automatically, since they all depend on the same `APIKeyStore` already). Each migration keeps that package's existing tests passing unchanged, plus a mutation check proving the lock and refuse-on-unreadable behaviors still fail the tests when removed (the same discipline `SwiftIdentity`'s `Harness/Mutation` already applies elsewhere). Phase B is intentionally not scheduled by this proposal; the owner decides when.

## 4. API Surface

No domain types (no `Membership`, no `APIKey`, no `Role`) — this package knows nothing about who holds what. It is strictly the mechanics layer the comparison in section 2 found duplicated.

```swift
// Proposed API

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

    /// Writes `data` as a whole, symlink-safe at both the temporary path and the target, 0600
    /// from the moment the file exists (no window at a looser mode), replacing the link at a
    /// target rather than what it points to.
    public static func replace(_ path: String, with data: Data) throws(FileStoreError)
}

/// A cross-process exclusive lock held for the length of a change, covering the data file and
/// any sidecar a caller names alongside it (`APIKeyStore`'s usage sidecar is the precedent).
public struct FileStoreLock {
    public init(path: String) throws(FileStoreError)
    public func release()
}
```

`replace(_:with:)` takes `Data`, not `String` (unlike `SecureIdentityFiles.replace`, which is `String`-only today) — every one of the three consumers ultimately writes `Data` (JSON-encoded), so this lifts the lowest common denominator rather than the highest; a `String` overload can be added if a caller wants it, with no source break.

## 5. MCP Schema

N/A — this is an internal infrastructure package with no public-facing tool surface. Nothing here is called by an AI model directly.

## 6. Constraints & Compliance

**Concurrency:** `SecureFileStore` is a namespace of static functions over `Sendable` value types; `FileStoreLock` holds a raw file descriptor and is not `Sendable` by default (a lock is inherently tied to the thread/task that acquired it until released) — callers that need to hold it across an `await` wrap it the way `APIKeyStore.acquireLock()`'s callers already do.
**Determinism:** No randomness except the temporary-file suffix (pid + nanotime, following `SecureIdentityFiles`'s precedent, which is sufficient for uniqueness, not for anything security-sensitive).
**Safety:** No force unwraps. Typed throws (`throws(FileStoreError)`) throughout, matching `SecureIdentityFiles`'s existing convention and this portfolio's general move toward typed throws.
**Linux:** Every function must work identically on Linux (Starscream, Swift 6.4.3) and macOS — `rename(2)`, `open(2)`, `flock(2)`, `lstat`/`stat` are POSIX and already used by at least one of the three existing implementations on both platforms; `#if canImport(Darwin) / Glibc` follows the existing pattern in all three.
**MCP Ready:** N/A per section 5.

## 7. Source & API Compatibility

**Breaking changes:** None — this is a new package with no existing API surface, and Phase A (this proposal) changes no existing consumer's code at all.
**Incremental adoption:** Yes, by design — Phase B migrates one consumer at a time, each independently, with no forced ordering beyond the sequence in section 3.
**Type-checking risk:** None — no existing symbol in any of the three repos is touched by this proposal.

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

**Reference truth:** The three existing, already-shipped and already-tested implementations are the reference truth — not an external spec. Every case below is drawn from a test that already passes against one of them today (cited), not invented fresh.

**Conformance suite** (run once per fixture set — identity-shaped, membership-shaped, and API-key-shaped — so the same behavior is proven under all three real shapes, not just one):
- An unreadable or damaged file is an error, never read as empty or skipped (`MembershipStoreTests.unreadable`, `.oneBadEntry`).
- A change is never written over a file that cannot be read (`MembershipStoreTests.noOverwriteOfUnreadable`).
- A refused change leaves the file byte-for-byte as it was (`MembershipStoreTests.refusedChangeLeavesNoTrace`).
- `replace` leaves no temporary file behind, on success or failure (`SecureIdentityFilesTests.replace`).
- `replace` at a target that is a symbolic link replaces the link itself, never writes through it to what it points to (`SecureIdentityFilesTests.replaceDoesNotFollow`).
- A symbolic link at the *temporary* path (planted before the real write lands) is refused, not followed — new case, not covered by any existing test (`SecureIdentityFiles`'s `O_EXCL|O_NOFOLLOW` implies it; no test exercises it directly today, so this is this package's first genuinely new coverage, not a port).
- The file is 0600 from the instant it exists — no window at a looser mode observable by a concurrent `stat` (new case, same reasoning: today's tests check the final mode, not the absence of a window).
- A lock held by another process/instance is observed, not silently bypassed; two writers on one file do not lose each other's writes (`MembershipStoreTests.twoWriters`).
- An owner-only directory passes `requireDirectory`; one group/other-enterable is refused as permissive; likewise for `requireFile` (`SecureIdentityFilesTests.directoryPermissions`, `.filePermissions`).
- A path belonging to another user is refused, not silently trusted (implied by `SecureIdentityFiles.require`'s `notOwned` case; needs an explicit test — not exercised directly in `SecureIdentityFilesTests` today since the test runs as a single user).
- `makeDirectory` yields 0700 regardless of the process umask, and refuses a path that already exists (`SecureIdentityFilesTests.makeDirectory`).
- A relative path, or one that climbs with `..`, is refused before touching the filesystem (`SecureIdentityFilesTests.unsafePaths`).
- A crash (simulated: process killed) between the temporary write landing and the `rename` leaves the original file intact and only a stale, inert temporary file behind — new case; the existing tests check the *success* path's cleanup, not an interrupted one.
- `stamp(of:)` changes when the file is replaced and is `nil` when nothing is there (`SecureIdentityFilesTests.stamps`).
- Every case above passes on Linux (Starscream, Swift 6.4.3) as well as macOS, not macOS alone.
- The lock does not force itself onto a path that does not ask for one — `KeyUsageRecorder`'s injectable `writer:` closure (`KeyUsageTests`) shows the existing precedent for keeping the atomic-write primitive decoupled from any particular locking policy; this package's `replace` must stay usable without a `FileStoreLock` for a caller (like the keyusage sidecar) that does its own coalescing and does not want every write gated on a lock it does not need.

**Fixture sets**, each a small, realistic stand-in for one consumer's actual on-disk shape (not copied from their tests — built fresh, to their documented format):
- **Identity-shaped**: a `verifiers`-style flat file, exercising `requireFile`/`requireDirectory` and `replace` the way `SecureIdentityFiles` is used today.
- **Membership-shaped**: a `{"version": 1, "memberships": [...]}` JSON file with an advisory lock sibling, exercising `FileStoreLock` + `replace` together the way `FileMembershipStore.mutate` does.
- **API-key-shaped**: a `{"keys": [...]}` JSON file plus a separate usage sidecar, exercising the "one lock covers two files" pattern `APIKeyStore.acquireLock()` already documents.

**Determinism:** All file content in tests is fixed, not randomly generated; the only randomness in the package itself (the temp-file suffix) is never asserted on by value, only by uniqueness and absence after a successful or failed operation.

## 12. Architecture Decision Review

**ADR Check:**
- [x] Reviewed — none of the three existing repos' `architecture_decisions.md` (where one exists) records a decision to keep these three implementations separate; SwiftAccessKit's own answer when asked directly was "I know of no deliberate reason for the duplication."
- [ ] Does this supersede an existing ADR? No.
- [ ] Does this amend an existing ADR? No.
- [x] New ADR required — in **this** package, once Phase A ships: "File-store mechanics are centralized in SwiftSecureFileStore; existing consumers migrate in Phase B, not automatically." Each of the three existing repos should record its own ADR at the point it actually migrates (Phase B), not now.

## 13. Adversarial Review

**Strongest case for a different approach:** Don't build a fourth implementation — audit `SecureIdentityFiles` for the two real gaps (`FileMembershipStore`'s missing `O_NOFOLLOW`/hidden-temp-name, `APIKeyStore`'s write-then-chmod window), fix those two in place, and stop. Three maintained implementations is worse than one extra package, but it is also worse than two fixed-in-place implementations plus the work of inventing a new package's API, test suite, and eventual migration path for all three.

**Why that's not what's proposed:** `SecureIdentityFiles` is `internal` to decisions SwiftIdentity's locking strategy makes elsewhere (its own lock lives outside this file, per the comparison), and is a `String`-only API, not `Data`. Promoting it in place to a shared dependency means SwiftAccessKit and SwiftMCPServer would both depend on SwiftIdentity for file mechanics that have nothing to do with identity — a layering inversion in the other direction (two packages whose actual business is memberships and API keys reaching into an identity package for disk I/O). A small package with no domain concept of "identity," "membership," or "key" is the correct bottom of the stack; where its reference implementation's code *comes from* (largely `SecureIdentityFiles`, per section 3) is a separate question from where it *lives*.

**Where this design is most likely wrong:** It assumes POSIX file semantics (`open`, `rename`, `flock`, `lstat`) are available and sufficient everywhere this portfolio runs. That's true for every platform in use today (macOS, Linux via Starscream) but would not be true if a Windows target were ever added — `rename(2)`'s atomicity guarantee and `flock(2)` are not both available there in the same shape. Nothing in this portfolio targets Windows today, so this is accepted, not solved.

**What an experienced critic would say:** "You're building a fourth thing to avoid maintaining three things, and the fourth thing still has to be maintained." The response: the fourth thing is maintained once, by whoever touches file-storage security next, instead of the same bug class being independently rediscovered (or not) in three places — which is the actual failure mode the comparison in section 2 already demonstrates happened once (the chmod-after-write gap existed and nobody but this proposal's own audit had found it yet).

## 14. Alternatives Considered

**Alternative 1: Fix each of the three implementations independently in place, no shared package.**
- Advantage: No new package, no new dependency for anyone, smallest possible change.
- Disadvantage: The next bug in this class is found three times again, if it is found at all; nothing stops a fourth future consumer from writing a fifth implementation.
- Why rejected: Matches the problem statement in section 2 exactly — this is the status quo, and the status quo is what produced the chmod-after-write gap unnoticed.

**Alternative 2: Promote `SecureIdentityFiles` itself to public API and have the other two packages depend on SwiftIdentity directly.**
- Advantage: No new package to create; reuses already-shipped, already-tested code immediately.
- Disadvantage: Forces two unrelated domains (memberships, API keys) to depend on an identity package for something that is not about identity; `SecureIdentityFiles` is `String`-based where both other consumers need `Data`; SwiftIdentity's own lock lives outside this file today, so the "shared" piece would still be incomplete.
- Why rejected: Layering — see Adversarial Review.

**Alternative 3: A protocol instead of a static-function namespace (`SecureFileStoreProtocol`, with a default/file-backed implementation and room for, e.g., a future in-memory or mocked implementation).**
- Advantage: Testability without touching the real filesystem; a consumer could inject a fake for its own unit tests the way `MembershipStore` already lets `FileMembershipStore` be swapped for a test double.
- Disadvantage: None of the three existing implementations are called through a protocol today — each is a concrete type/namespace its owner calls directly — and the actual filesystem behavior (symlinks, permissions, `flock` across real processes) is exactly what needs proving, which a fake would not exercise.
- Why rejected for now, not permanently: section 4's API is deliberately the smaller, static-function shape to match what exists; if Phase B migration work finds a real need for a protocol (e.g., VaultMCP's own `CredentialDirectory` wanting to inject a test double the way `KeyUsageRecorder` already injects a `writer:` closure), that is a natural, additive extension at that point, not a reason to delay Phase A.

## 15. Future Directions

- A `Data`-returning `read(_:)` counterpart to `replace`, if a consumer wants the strict-ownership-check-then-read sequence as one call instead of two.
- An async/actor-isolated wrapper, if a future consumer is already actor-isolated and wants to avoid holding a raw lock descriptor across its own isolation boundary.
- Extending the conformance suite with a fourth fixture shape if a future consumer (the admin app's own session store, or a FleetWatch file) has a materially different shape than the three known today.

## 16. Open Questions

- Exact package/product name within the repo (`SwiftSecureFileStore` as the package name is assumed throughout; could instead be `SecureFileStore` with the repo carrying the longer name) — the owner's call, low stakes either way.
- Whether the "symlink at the temporary path" and "0600 from creation, no window" cases (flagged above as genuinely new, not ported from an existing test) need a second reviewer's sign-off on the exact test technique before they're trusted as proof, given they're proving the *absence* of a race rather than a deterministic outcome.
- Whether Phase B's migration order (SwiftIdentity → SwiftAccessKit → SwiftMCPServer) should be revisited once Phase A's reference implementation exists and its actual fit against each fixture set is seen, rather than committed now.

## 17. Documentation Strategy

**Documentation Type:** API docs only for Phase A. `SecureFileStore`'s five functions and `FileStoreLock`'s two members do not combine into a narrative worth a `.docc` article on their own — each is independently simple, and the interesting narrative (why three implementations existed, what the comparison found) lives in this proposal and in the eventual ADR, not in API documentation.

**Complexity Threshold Check:**
- Does it combine 3+ APIs? No — the whole public surface is one enum namespace and one small struct.
- Does explanation require 50+ lines? No, per-symbol.
- Does it need theory/background context? The *comparison* does (section 2), but that belongs in the proposal/ADR, not a DocC article about how to call `replace`.

If Phase B's migration surfaces a need for a narrative article (e.g., "Migrating onto SwiftSecureFileStore," written once and reused by all three consumers), that is Phase B's own documentation task.
