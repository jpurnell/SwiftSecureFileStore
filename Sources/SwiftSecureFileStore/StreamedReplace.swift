import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension SecureFileStore {

    /// Begins replacing `path` a chunk at a time, with the guarantees of ``replace(_:with:)``.
    ///
    /// Opens a new temporary file beside the target, only the owner can open it (mode 0600 passed
    /// to `open(2)` itself, with `O_EXCL | O_NOFOLLOW`, so a planted file or link at that name is
    /// refused rather than written through), retrying a name collision with a fresh suffix up to
    /// five times. Nothing at `path` changes until ``StreamedReplace/commit()``.
    ///
    /// Locking is the caller's, as for ``replace(_:with:)``: hold a ``FileStoreLock`` from here to
    /// the commit when writers can race.
    ///
    /// - Parameter path: The file to replace, named absolutely.
    /// - Returns: A single-owner handle to write to and then commit or abandon.
    /// - Throws: ``FileStoreError/unsafePath(_:)``, or ``FileStoreError/writeFailed(_:)`` when no
    ///   temporary file could be created.
    public static func beginReplace(_ path: String) throws(FileStoreError) -> StreamedReplace {
        try performBeginReplace(path)
    }

    /// The retry loop behind ``beginReplace(_:)``, with the attempt budget, the suffix generator and
    /// `open(2)` itself as parameters so tests can drive collisions and capture the mode and flags
    /// (`@testable import`, not a public hook; the same seams as ``performReplace(_:with:maxAttempts:suffix:)``).
    static func performBeginReplace(
        _ path: String,
        maxAttempts: Int = 5,
        suffix: () -> String = defaultSuffix,
        rawOpen: (String, Int32, mode_t) -> Int32 = { open($0, $1, $2) }
    ) throws(FileStoreError) -> StreamedReplace {
        guard isSafe(path) else { throw .unsafePath(path) }
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        var attempts = 0
        while attempts < maxAttempts {
            attempts += 1
            let temporary = directory + "/." + name + ".tmp-" + suffix()
            let descriptor = rawOpen(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if descriptor >= 0 {
                return StreamedReplace(path: path, temporaryPath: temporary, directory: directory, descriptor: descriptor)
            }
            // Most plausibly EEXIST on a drawn-suffix collision, or a planted link (ELOOP): retried
            // with a fresh suffix rather than treated as final, as performReplace does.
            Diagnostics.logger.warning(
                "beginReplace: attempt failed, retrying with a fresh suffix",
                error: FileStoreError.writeFailed(temporary)
            )
        }
        throw .writeFailed(path)
    }
}

/// A replacement of one file, written a chunk at a time and made visible all at once.
///
/// Created by ``SecureFileStore/beginReplace(_:)``. Write any number of chunks, then
/// ``commit()`` to sync the new file and rename it over the target, or ``abandon()`` to discard it.
/// A reader sees the old file or the new one, never part of either.
///
/// Single-owner and synchronous, like a `FileHandle`: not `Sendable`. A handle dropped without
/// ``commit()`` is abandoned; it never renames implicitly and leaves no temporary file behind.
/// (A crash can still leave one, owner-only and away from the target's name, as
/// ``SecureFileStore/replace(_:with:)`` can.)
public final class StreamedReplace {
    /// The file this replaces.
    public let path: String
    /// The temporary file being written; exposed to tests only.
    let temporaryPath: String
    private let directory: String
    /// Open until commit or abandon; `nil` afterwards, which is what refuses further use.
    private var descriptor: Int32?

    init(path: String, temporaryPath: String, directory: String, descriptor: Int32) {
        self.path = path
        self.temporaryPath = temporaryPath
        self.directory = directory
        self.descriptor = descriptor
    }

    deinit {
        abandon()
    }

    /// Appends `data` to the new file.
    ///
    /// A failed write abandons the replacement: the target is untouched and the handle can no
    /// longer be committed.
    /// - Throws: ``FileStoreError/writeFailed(_:)`` if the write fails, or after ``commit()`` or
    ///   ``abandon()``.
    public func write(_ data: Data) throws(FileStoreError) {
        guard let descriptor else { throw .writeFailed(path) }
        guard !data.isEmpty else { return }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            try handle.write(contentsOf: data)
        } catch {
            Diagnostics.logger.warning("StreamedReplace.write: write failed; abandoning", error: error)
            abandon()
            throw .writeFailed(path)
        }
    }

    /// Syncs the new file to stable storage, renames it over the target, then syncs the directory
    /// (best effort): the same sequence as ``SecureFileStore/replace(_:with:)``. At most once.
    /// - Throws: ``FileStoreError/writeFailed(_:)`` if the sync or rename fails (the target is
    ///   untouched and the temporary file removed), or after a previous ``commit()`` or
    ///   ``abandon()``.
    public func commit() throws(FileStoreError) {
        try commit(sync: { SecureFileStore.durableSync($0) })
    }

    /// ``commit()`` with the sync call as a parameter, so a test can make it fail.
    func commit(sync: (Int32) -> Bool) throws(FileStoreError) {
        guard let descriptor else { throw .writeFailed(path) }
        guard sync(descriptor) else {
            abandon()
            throw .writeFailed(path)
        }
        close(descriptor)
        self.descriptor = nil
        try SecureFileStore.finishReplace(temp: temporaryPath, target: path, directory: directory)
    }

    /// Closes and removes the temporary file, leaving the target as it was. Idempotent, and a
    /// no-op after ``commit()``.
    public func abandon() {
        guard let descriptor else { return }
        close(descriptor)
        unlink(temporaryPath)
        self.descriptor = nil
    }
}
