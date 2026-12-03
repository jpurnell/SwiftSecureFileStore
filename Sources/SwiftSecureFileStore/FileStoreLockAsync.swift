import Foundation

/// The async counterpart to ``FileStoreLock`` — with one deliberate difference, not an oversight:
/// **there is no unbounded `init(path:)` here.** An unbounded `flock` wait, run from inside
/// Swift's cooperative thread pool, parks a pool thread for as long as the wait takes; a handful
/// of callers stuck behind a slow holder is enough to starve unrelated concurrent work that
/// shares the same pool. That is a correctness problem for code that runs on the pool, not an
/// implementation detail — so this offers only the bounded form. A caller that genuinely wants to
/// wait indefinitely does so explicitly, by passing a timeout long enough to amount to the same
/// thing, not by getting it as the default.
///
/// Acquiring visits the same dedicated serial queue `SecureFileStoreAsync` uses, but only for one
/// non-blocking syscall at a time (see `acquire`, below) — never for the wait itself, which would
/// starve any other `SecureFileStoreAsync` work queued behind it, including a lock holder's own.
/// Releasing never visits the queue at all.
public actor FileStoreLockAsync {
    private var lock: FileStoreLock?

    /// Waits up to `timeout` for the lock at `path`, off the caller's isolation.
    /// - Throws: ``FileStoreError/lockUnavailable(_:)`` if it is not acquired in time, otherwise
    ///   ``FileStoreError``.
    public init(path: String, timeout: Duration) async throws(FileStoreError) {
        lock = try await Self.acquire(path: path, timeout: timeout)
    }

    /// Releases the lock. Safe to call more than once. `async` only to match ``FileStoreLock``'s
    /// shape at the call site; there is no queue hop inside, because unlike acquiring, releasing
    /// a held lock (`flock(LOCK_UN)` plus `close`) never blocks.
    public func release() async {
        guard let held = lock else { return }
        lock = nil
        held.release()
    }

    /// Acquires the lock at `path` within `timeout` without ever holding
    /// `SecureFileStoreAsync.queue` for longer than one syscall.
    ///
    /// The first version of this ran `FileStoreLock.init(path:timeout:)`'s entire
    /// poll-and-`Thread.sleep` loop as a single `queue.async` block. That queue is the same one
    /// every `SecureFileStoreAsync` call runs on — including a lock *holder's* own `replace` or
    /// `read` — so a waiter's whole wait monopolized it and starved the holder's I/O: the very
    /// thing the holder needed to run before it could reach its own `release()`. Found by
    /// SwiftAccessKit migrating `FileMembershipStore` (two tasks each locking, writing, and
    /// releasing against one file; the second task's wait outlasted the first task's write, and
    /// with more contending instances it compounded into every one of them failing).
    ///
    /// Fixed by making each queue visit exactly one non-blocking syscall (`open`,
    /// `flock(..., LOCK_NB)`, or `close`) and moving the actual wait to `Task.sleep`, which
    /// suspends this task without occupying the queue — or any thread — at all.
    private static func acquire(path: String, timeout: Duration) async throws(FileStoreError) -> FileStoreLock {
        let fd = try await SecureFileStoreAsync.run { () throws(FileStoreError) in try FileStoreLock.openLockFile(at: path) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        // Same defensive backstop as FileStoreLock.init(path:timeout:)'s own loop, at the same
        // 10ms interval (coding guidelines: every loop needs a maximum iteration count).
        let maximumPolls = 1_000_000
        for _ in 0..<maximumPolls {
            let acquired = try await SecureFileStoreAsync.run { () throws(FileStoreError) in FileStoreLock.attemptLock(fd) }
            if acquired {
                return FileStoreLock(lockedDescriptor: fd)
            }
            guard clock.now < deadline else {
                try await SecureFileStoreAsync.run { () throws(FileStoreError) in FileStoreLock.closeDescriptor(fd) }
                throw .lockUnavailable(path)
            }
            // Cancellation is ignored here, matching init(path:timeout:)'s own documented
            // contract: the bounded wait is time-bounded, not cancellable.
            try? await Task.sleep(for: .milliseconds(10))
        }
        try await SecureFileStoreAsync.run { () throws(FileStoreError) in FileStoreLock.closeDescriptor(fd) }
        throw .lockUnavailable(path)
    }
}
