# Changelog

## [Unreleased]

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
