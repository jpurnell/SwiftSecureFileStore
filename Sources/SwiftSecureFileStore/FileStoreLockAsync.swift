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
/// Acquires and releases on the same dedicated serial queue `SecureFileStoreAsync` uses, bridged
/// with a checked continuation.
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

    private static func acquire(path: String, timeout: Duration) async throws(FileStoreError) -> FileStoreLock {
        do {
            // Result(catching:) + resume(with:), not a do/catch that re-throws what it caught
            // unchanged: there is nothing here for a catch block to log, because nothing is
            // actually recovered from or remapped on this path.
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FileStoreLock, Error>) in
                SecureFileStoreAsync.queue.async {
                    continuation.resume(with: Result { try FileStoreLock(path: path, timeout: timeout) })
                }
            }
        } catch let error as FileStoreError {
            throw error
        } catch {
            // FileStoreLock's own initializer only ever throws FileStoreError; reaching this
            // branch would mean something unexpected escaped it, which is worth a log, not a
            // silent remap.
            Diagnostics.logger.warning("FileStoreLockAsync.acquire: unexpected non-FileStoreError thrown", error: error)
            throw .lockUnavailable(path)
        }
    }
}
