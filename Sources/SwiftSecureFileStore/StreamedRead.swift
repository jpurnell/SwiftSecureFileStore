import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension SecureFileStore {

    /// Opens `path` to be read in chunks, after the checks ``read(_:maxSize:)`` makes, on the same
    /// descriptor that is then read.
    ///
    /// `O_NOFOLLOW` refuses a symbolic link at the path, `O_NONBLOCK` keeps a planted FIFO from
    /// blocking the open, `O_CLOEXEC` keeps the descriptor from a spawned child; then `fstat` on
    /// that descriptor requires a regular file, owned by this user, with no group or other bits.
    ///
    /// - Parameters:
    ///   - path: The file to read, named absolutely.
    ///   - maxSize: An optional cap; a file larger than it is refused before any byte is read.
    ///     There is no default cap: memory is bounded by the chunk size, not the file.
    /// - Returns: A single-owner handle positioned at the start of the file.
    /// - Throws: ``FileStoreError``.
    public static func openForReading(_ path: String, maxSize: Int64? = nil) throws(FileStoreError) -> StreamedRead {
        guard isSafe(path) else { throw .unsafePath(path) }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ELOOP ? .symbolicLink(path) : .unreadable(path)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            throw .unreadable(path)
        }
        guard kind(of: info) == .file else {
            close(descriptor)
            throw .wrongKind(path)
        }
        guard info.st_uid == geteuid() else {
            close(descriptor)
            throw .notOwned(path)
        }
        guard Int(info.st_mode) & 0o077 == 0 else {
            close(descriptor)
            throw .permissive(path)
        }
        if let maxSize, Int64(info.st_size) > maxSize {
            close(descriptor)
            throw .tooLarge(path)
        }
        return StreamedRead(path: path, descriptor: descriptor, size: Int64(info.st_size))
    }
}

/// One file, read in chunks after a single check.
///
/// Created by ``SecureFileStore/openForReading(_:maxSize:)``. Holds the file it opened: if the
/// path is replaced while this is open, this keeps reading the old file to its end.
///
/// Single-owner and synchronous, like a `FileHandle`: not `Sendable`. ``close()`` is idempotent and
/// `deinit` closes too.
public final class StreamedRead {
    /// The file this reads.
    public let path: String
    /// The file's size in bytes when it was opened.
    public let size: Int64
    /// Open until closed; `nil` afterwards, which is what refuses further reads.
    private var descriptor: Int32?

    init(path: String, descriptor: Int32, size: Int64) {
        self.path = path
        self.descriptor = descriptor
        self.size = size
    }

    deinit {
        close()
    }

    /// Reads up to `count` bytes, and fewer only at the end of the file; an empty `Data` at the
    /// end, every time it is asked.
    /// - Parameter count: The most to return; must be positive.
    /// - Throws: ``FileStoreError/unreadable(_:)`` on a read error, a non-positive `count`, or after
    ///   ``close()``.
    public func read(upToCount count: Int) throws(FileStoreError) -> Data {
        guard let descriptor, count > 0 else { throw .unreadable(path) }
        var buffer = Data(count: count)
        let filled = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var total = 0
            while total < count {
                let got = posixRead(descriptor, base + total, count - total)
                if got > 0 {
                    total += got
                } else if got == 0 {
                    break
                } else if errno != EINTR {
                    return -1
                }
            }
            return total
        }
        guard filled >= 0 else { throw .unreadable(path) }
        buffer.count = filled
        return buffer
    }

    /// Closes the file. Idempotent.
    public func close() {
        guard let descriptor else { return }
        posixClose(descriptor)
        self.descriptor = nil
    }
}

/// `read(2)`, named apart so the method ``StreamedRead/read(upToCount:)`` does not shadow it.
private func posixRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}

/// `close(2)`, named apart so the method ``StreamedRead/close()`` does not shadow it.
private func posixClose(_ descriptor: Int32) {
    _ = close(descriptor)
}
