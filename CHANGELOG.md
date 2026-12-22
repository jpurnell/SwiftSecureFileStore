# Changelog

## [Unreleased]

## [1.2.0] - 2026-12-22

**Streamed read and replace; additive, no existing API or error case changes.** Asked for by
SwiftSealedStore design revision 4, which seals large files in 64 KiB segments and must neither hold
a whole file in memory nor reimplement this package's file rules. Design:
`project/plans/upcoming/StreamedIO.md` (approved 2026-12-22: handles over closures, no default size
cap for streamed reads).

### Added

- **`SecureFileStore.beginReplace(_:)` → `StreamedReplace`** (`write(_:)`, `commit()`, `abandon()`):
  `replace(_:with:)`'s guarantees a chunk at a time. The temporary file is opened 0600 by `open(2)`
  itself with `O_EXCL | O_NOFOLLOW | O_CLOEXEC`, a collision or planted link at its name is retried
  with a fresh suffix (five attempts), and `commit()` is the same full sync, rename and directory
  sync. Nothing at the target changes before `commit()`. A failed write or sync abandons the
  replacement; use after `commit()` or `abandon()` throws `writeFailed`; a handle dropped without
  `commit()` removes its temporary file and never renames.
- **`SecureFileStore.openForReading(_:maxSize:)` → `StreamedRead`** (`size`, `read(upToCount:)`,
  `close()`): `read(_:maxSize:)`'s checks on the same descriptor (`O_NOFOLLOW | O_NONBLOCK |
  O_CLOEXEC`, then `fstat`: a regular file, this user's, no group or other bits), then reads of at
  most the requested count. `maxSize` is optional with no default: memory is bounded by the chunk,
  not the file. A reader opened before a replace keeps reading the old file to its end.
- Both handles are synchronous and single-owner (not `Sendable`); there are no
  `SecureFileStoreAsync` variants in this release.

### Tests

30 new: 16 for streamed replace, 13 for streamed read (including a 64 MiB round trip in 64 KiB
chunks), and a conformance test running both over every consumer-shaped fixture. macOS passes 72;
Linux (Starscream, Swift 6.4.3) passes 70 (the two Darwin-only tests do not run there);
and the iOS, tvOS, watchOS and visionOS 27.2 simulators each pass 72.

## [1.1.0] - 2026-12-22

**Platforms extended to tvOS 17 and watchOS 10; no API change.** The package already compiled for
both, but could not be depended on from a package that declares them. The full test suite (42 tests)
now runs and passes on the tvOS 27.2 and watchOS 27.2 simulators, and on the visionOS simulator
(the 2026-12 note that visionOS had "no local simulator runtime" is closed). macOS passes 42, and
Linux (Starscream, Swift 6.4.3) passes 40: the suite's two Darwin-only tests do not run there.
The platforms are `macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1`, plus Linux.

### Fixed — a test that failed on every Linux run

`durableSyncSuccess`'s non-Darwin branch asserted that plain `fsync` was not called, but on Linux
`fsync` is the whole durability promise (there is no `F_FULLFSYNC`). The library was right and the
test was wrong; it had never been run on Linux, so 1.0.0 carried no Linux result. The test now
expects `fsync` to be called there. No library source changed.

## [1.0.0] - 2026-12-03

**Phase B is complete; no API change.** This release declares stability, not new behavior: all four
real-world migrations the design proposal scheduled have shipped and stayed green on their own
existing test suites —

- `SecureIdentityFiles` (SwiftIdentity 0.13.0)
- `FileSupport`/`FileLock`/`Snapshots.swift` (SwiftAccessKit 0.17.0)
- `KeyFileImporter` (SwiftMCPServer 8.0.1 — the one-time 7.x→8.x key-file import path)
- `StateFiles` (FleetWatch 1.3.1, deployed the same day to every enrolled Mac)

The proposal's one hypothetical fifth consumer, `AccessDaemonCore.AccessSessions` (SwiftAccessHost),
is explicitly declined rather than left open: its in-memory, restart-clears-every-session behavior
is a documented and tested property of an administrative session, not a persistence gap — see the
proposal's section 3. With four real migrations shipped and the one open question settled, nothing
remains against the design this package set out to satisfy.

## [0.1.1] - 2026-12-02

### Fixed — FileStoreLockAsync's waiter could starve the holder it was waiting on

`FileStoreLockAsync.acquire` ran `FileStoreLock.init(path:timeout:)`'s entire poll-and-`Thread.sleep`
loop as one block on `SecureFileStoreAsync.queue` — the same single serial queue every
`SecureFileStoreAsync` call runs on, including a lock *holder's* own `replace`/`read`. A waiter's
whole wait monopolized that queue, so the holder's I/O (which it needed to run before reaching its
own `release()`) queued behind the waiter and never got the chance to — the waiter then ran to its
full timeout instead of the millisecond-scale wait real contention needs. With more instances
contending one file, this compounded into every one of them failing.

Found by SwiftAccessKit migrating `FileMembershipStore` (Phase B item 2): two tasks each locking,
writing, and releasing against one file, reproduced down to `FileStoreLockAsync(path:timeout:
.seconds(5))` → `SecureFileStoreAsync.replace` → `release()`, one task failing `lockUnavailable` at
~5s instead of both finishing in milliseconds.

**Fix:** each queue visit is now exactly one non-blocking syscall (`open`, `flock(..., LOCK_NB)`, or
`close`); the actual wait moved to `Task.sleep`, which suspends the task without occupying the
queue, or any thread, at all. New regression test (`contendingHoldersDoNotStarveEachOther`) runs two
such tasks concurrently and asserts they resolve in well under the timeout; confirmed against the
pre-fix code that it fails at ~5s there and passes in under 1s with the fix.

No public API change.

## [0.1.0] - 2026-12-02

First tagged release, so Phase B's first consumer (SwiftIdentity) has a version to pin
against. Everything below shipped in Phase A or immediately after it; nothing here is new
behavior written for this tag.

### Changed — platforms extended to iOS 17 and visionOS 1

Phase B's first migration (`SecureIdentityFiles` in SwiftIdentity) ships inside a target
SwiftIdentity builds for macOS, iOS, and visionOS alike — there is no macOS-only module
boundary around it. `SwiftSecureFileStore` had declared macOS 14 only, on the premise that no
sandboxed consumer existed yet; that premise no longer holds, so the floor is now
`.macOS(.v14), .iOS(.v17), .visionOS(.v1)`, matching SwiftIdentity's own declared platforms.

Verified, not assumed: the full 41-test suite passed unchanged on a real iOS 27.3 simulator
(iPhone 18 Pro) under its app sandbox — `flock`, `F_FULLFSYNC` (succeeding, not falling back),
the atomic rename, and the containing-directory `fsync` all behave the same as on macOS. The
package also builds clean for visionOS (no local simulator runtime to run tests on, same
target family and toolchain as iOS). No source change was needed; this is a manifest-only
change plus the verification that justified it.

### Added — Phase A: `SecureFileStore`, `FileStoreLock`, and their async-safe counterparts

The file-mechanics layer `project/plans/proposals/SwiftSecureFileStore.md` (fourth revision)
describes: a cross-process exclusive lock, an atomic whole-file replace, and strict
ownership/permission checks on read, built once in isolation and proved against fixtures
mimicking every known consumer's real on-disk shape. No existing consumer
(`SecureIdentityFiles`, `FileSupport`/`FileLock`, `KeyFileImporter`, `StateFiles`) is migrated
by this release — that is Phase B, deliberately unscheduled.

- **`SecureFileStore`**: `stamp(of:)`, `requireDirectory(_:)`, `requireFile(_:)`,
  `makeDirectory(_:)`, `read(_:maxSize:)`, `replace(_:with:)`. Mode 0600/0700 passed to
  `open(2)`/set by `chmod` immediately after `mkdir`, never applied afterward; symlink-safe at
  both the temporary and target paths; a crash-durable rename (`F_FULLFSYNC` on Darwin with an
  `ENOTTY` fallback to `fsync`, `fsync` on Linux, for both the file and its containing
  directory); a bounded retry on temp-path collisions.
- **`FileStoreLock`**: a `final class` (not a struct — a caller that forgets `release()` or
  throws past it does not leak the lock; `deinit` is the backstop) wrapping a cross-process
  `flock`. `init(path:)` blocks until acquired; `init(path:timeout:)` polls on a fixed 10ms
  interval and throws `.lockUnavailable` on timeout instead of waiting indefinitely.
- **`SecureFileStoreAsync`/`FileStoreLockAsync`**: the same operations off the caller's
  isolation, so an `await` here never blocks an actor's executor on a `flock` wait or an
  `fsync`. Both run on one dedicated serial `DispatchQueue` bridged with a checked
  continuation — never `Task.detached` or any other entry into Swift's cooperative thread
  pool. `FileStoreLockAsync` has no unbounded initializer: an unbounded `flock` wait has no
  safe place in that pool.
- **`FileStoreError`**: a single typed-throws error covering every refusal; every case names
  the path, never its contents.

Reviewed by SwiftAccessKit across two rounds (sixteen findings total, none a scope change);
the second round's review covered SwiftMCPServer 8.0.0 moving `APIKeyStore`'s steady-state key
store to SQLite, which retired the write-then-chmod gap this proposal originally cited there
and moved it into the new `KeyFileImporter` one-time import path instead — tracked in the
proposal's fourth revision, not yet a reason to change this package's own API.
