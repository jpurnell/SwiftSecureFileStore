import Foundation

/// The same operations as ``SecureFileStore``, run off the caller's isolation so an `await` here
/// never blocks an actor's executor on a `flock` wait or an `fsync`.
///
/// This exists because it is already a live concern, not a hypothetical one: a membership-store
/// actor whose async `grant`/`revoke` calls go straight into blocking disk I/O blocks its own
/// isolated executor for the length of the lock wait and the `fsync` (design proposal, section 4).
///
/// Both this and ``FileStoreLockAsync`` run their blocking work on one dedicated serial
/// `DispatchQueue`, bridged back to the caller with a checked continuation — never
/// `Task.detached` or any other entry into Swift's cooperative thread pool. That pool is sized
/// for compute-bound work that actually yields; a blocking `flock` wait or a synchronous `fsync`
/// parked on it is the same problem this wrapper exists to solve, just moved one layer down.
public enum SecureFileStoreAsync {
    static let queue = DispatchQueue(label: "SwiftSecureFileStore.io", qos: .utility)

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws(FileStoreError) -> T) async throws(FileStoreError) -> T {
        do {
            // Result(catching:) + resume(with:), not a do/catch that re-throws what it caught
            // unchanged: there is nothing here for a catch block to log, because nothing is
            // actually recovered from or remapped on this path.
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                queue.async {
                    continuation.resume(with: Result { try body() })
                }
            }
        } catch let error as FileStoreError {
            throw error
        } catch {
            // body() only ever throws FileStoreError; this branch exists so the function's own
            // typed throws is satisfiable, not because it is expected to run — which is exactly
            // why it is logged rather than silently remapped: reaching it would be a real bug.
            Diagnostics.logger.warning("SecureFileStoreAsync.run: unexpected non-FileStoreError thrown", error: error)
            throw .writeFailed("")
        }
    }

    /// See ``SecureFileStore/requireDirectory(_:)``.
    public static func requireDirectory(_ path: String) async throws(FileStoreError) {
        try await run { () throws(FileStoreError) in try SecureFileStore.requireDirectory(path) }
    }

    /// See ``SecureFileStore/requireFile(_:)``.
    public static func requireFile(_ path: String) async throws(FileStoreError) {
        try await run { () throws(FileStoreError) in try SecureFileStore.requireFile(path) }
    }

    /// See ``SecureFileStore/makeDirectory(_:)``.
    public static func makeDirectory(_ path: String) async throws(FileStoreError) {
        try await run { () throws(FileStoreError) in try SecureFileStore.makeDirectory(path) }
    }

    /// See ``SecureFileStore/read(_:maxSize:)``.
    public static func read(_ path: String, maxSize: Int = 16 * 1024 * 1024) async throws(FileStoreError) -> Data {
        try await run { () throws(FileStoreError) in try SecureFileStore.read(path, maxSize: maxSize) }
    }

    /// See ``SecureFileStore/replace(_:with:)``.
    public static func replace(_ path: String, with data: Data) async throws(FileStoreError) {
        try await run { () throws(FileStoreError) in try SecureFileStore.replace(path, with: data) }
    }

    /// See ``SecureFileStore/stamp(of:)``.
    public static func stamp(of path: String) async -> FileStamp? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: SecureFileStore.stamp(of: path)) }
        }
    }
}
