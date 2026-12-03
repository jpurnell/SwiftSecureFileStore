import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A cross-process exclusive lock held for the length of a change, covering the data file and
/// any sidecar a caller names alongside it.
///
/// `replace(_:with:)` never takes one implicitly — a caller that does not need cross-process
/// exclusivity is never forced to pay for a lock it did not ask for.
///
/// **A class with a `deinit`, not a struct.** A struct's `release()` is opt-in: a caller that
/// forgets it, or throws between acquiring and releasing, leaks the lock. `deinit` calls the same
/// release path `release()` does, so the lock is freed whether a caller releases explicitly, lets
/// the value go out of scope, or throws past it. Calling `release()` explicitly remains the
/// documented way to free it promptly; `deinit` is the backstop, not the primary path.
///
/// **Lock file creation:** `open(path, O_CREAT | O_NOFOLLOW, 0o600)` — refusing a symlink at the
/// lock path itself — followed by an ownership check on the now-open descriptor before `flock`.
/// A lock file that already exists is reused, not recreated.
///
/// **Blocking, timeout, and reentrancy:**
/// - `init(path:)` blocks until the lock is acquired, matching the `flock`-based implementations
///   this package's design proposal read (`FileLock`, and `APIKeyStore.acquireLock()` as it
///   existed before SwiftMCPServer 8.0.0 retired it with the flat-file store it locked).
/// - `init(path:timeout:)` polls with `flock(fd, LOCK_EX | LOCK_NB)` on a fixed 10ms interval
///   until it acquires the lock or the timeout elapses, throwing ``FileStoreError/lockUnavailable(_:)``
///   on the latter — the bounded-wait alternative none of this package's reference implementations
///   has.
/// - **`flock(2)`'s blocking wait cannot be cancelled by Swift task cancellation.** A task that
///   cancels while blocked in `init(path:)` does not observe it until the lock is acquired or the
///   process is killed. A caller that needs cancellation should use `init(path:timeout:)`.
/// - **Not reentrant.** Acquiring a lock on a path already locked by the same task deadlocks.
public final class FileStoreLock {
    private let descriptor: Int32
    private var released = false

    static func openLockFile(at path: String) throws(FileStoreError) -> Int32 {
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw .lockUnavailable(path) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw .lockUnavailable(path)
        }
        guard info.st_uid == geteuid() else {
            close(fd)
            throw .notOwned(path)
        }
        return fd
    }

    /// A single non-blocking attempt — `LOCK_NB` makes this return immediately whether or not
    /// the lock was contended, never waiting. Exposed for ``FileStoreLockAsync``, which polls
    /// this one call at a time rather than ever running a whole wait loop on its shared queue.
    static func attemptLock(_ fd: Int32) -> Bool {
        flock(fd, LOCK_EX | LOCK_NB) == 0
    }

    /// Closes a descriptor opened by ``openLockFile(at:)`` that was never turned into a
    /// ``FileStoreLock`` — the timeout-abandoned case. Exposed for the same reason as
    /// ``attemptLock(_:)``.
    static func closeDescriptor(_ fd: Int32) {
        close(fd)
    }

    /// Blocks until the lock at `path` is acquired.
    /// - Throws: ``FileStoreError``.
    public init(path: String) throws(FileStoreError) {
        let fd = try Self.openLockFile(at: path)
        guard flock(fd, LOCK_EX) == 0 else {
            close(fd)
            throw .lockUnavailable(path)
        }
        descriptor = fd
    }

    /// Waits up to `timeout` for the lock at `path`.
    /// - Throws: ``FileStoreError/lockUnavailable(_:)`` if it is not acquired in time, otherwise
    ///   ``FileStoreError``.
    public init(path: String, timeout: Duration) throws(FileStoreError) {
        let fd = try Self.openLockFile(at: path)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        // The deadline check is the real bound; this count is a defensive backstop (coding
        // guidelines: every loop needs a maximum iteration count) generous enough — at the 10ms
        // poll interval below — to cover any `timeout` this package's own callers pass today.
        let maximumPolls = 1_000_000
        for _ in 0..<maximumPolls {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                descriptor = fd
                return
            }
            guard clock.now < deadline else {
                close(fd)
                throw .lockUnavailable(path)
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        close(fd)
        throw .lockUnavailable(path)
    }

    /// Wraps a descriptor ``FileStoreLockAsync`` has already locked itself, one non-blocking
    /// `flock` attempt at a time. Not public: a caller outside this module acquires through one
    /// of the two throwing initializers above, which open and lock the descriptor together.
    init(lockedDescriptor fd: Int32) {
        descriptor = fd
    }

    /// Releases the lock. Safe to call more than once, or not at all — `deinit` is the backstop.
    public func release() {
        guard !released else { return }
        released = true
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    deinit {
        release()
    }
}
