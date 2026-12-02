import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A path's identity and modification time, to notice that it changed underneath a reader.
///
/// A replaced file has a new inode, so a change is seen even when the size and the clock's second
/// are the same.
public struct FileStamp: Equatable, Sendable {
    /// The file's inode.
    public let inode: UInt64
    /// The file's size in bytes.
    public let size: Int64
    /// Whole seconds of the modification time.
    public let seconds: Int
    /// The nanoseconds past that second.
    public let nanoseconds: Int
}

/// The file-system rules every secure store in this portfolio needs: owner-only, owned by the
/// user running the service, never reached through a symbolic link, and written so a reader sees
/// the old file or the new one and never half of either.
///
/// See `project/plans/proposals/SwiftSecureFileStore.md` for the design this implements.
public enum SecureFileStore {

    enum Kind {
        case file
        case directory
        case link
        case other
    }

    static func examine(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    static func kind(of info: stat) -> Kind {
        switch Int(info.st_mode) & Int(S_IFMT) {
        case Int(S_IFREG): .file
        case Int(S_IFDIR): .directory
        case Int(S_IFLNK): .link
        default: .other
        }
    }

    static func isSafe(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("..")
    }

    static func require(_ expected: Kind, at path: String, owner: uid_t) throws(FileStoreError) {
        guard isSafe(path) else { throw .unsafePath(path) }
        guard let info = examine(path) else { throw .unreadable(path) }
        let actual = kind(of: info)
        guard actual != .link else { throw .symbolicLink(path) }
        guard actual == expected else { throw .wrongKind(path) }
        guard info.st_uid == owner else { throw .notOwned(path) }
        guard Int(info.st_mode) & 0o077 == 0 else { throw .permissive(path) }
    }

    /// A path's modification stamp, or `nil` if there is nothing there (a link is itself, not what
    /// it points to).
    public static func stamp(of path: String) -> FileStamp? {
        guard let info = examine(path) else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return FileStamp(inode: UInt64(info.st_ino), size: Int64(info.st_size), seconds: Int(time.tv_sec), nanoseconds: Int(time.tv_nsec))
    }

    /// Refuses a path that is not an owner-only directory owned by this user.
    /// - Throws: ``FileStoreError``.
    public static func requireDirectory(_ path: String) throws(FileStoreError) {
        try require(.directory, at: path, owner: geteuid())
    }

    /// Refuses a path that is not an owner-only regular file owned by this user.
    /// - Throws: ``FileStoreError``.
    public static func requireFile(_ path: String) throws(FileStoreError) {
        try require(.file, at: path, owner: geteuid())
    }

    /// Creates a directory that only the owner can enter, whatever the umask says. The parent must
    /// exist.
    /// - Throws: ``FileStoreError/alreadyExists(_:)`` if something is there, otherwise ``FileStoreError``.
    public static func makeDirectory(_ path: String) throws(FileStoreError) {
        guard isSafe(path) else { throw .unsafePath(path) }
        guard mkdir(path, 0o700) == 0 else { throw errno == EEXIST ? .alreadyExists(path) : .writeFailed(path) }
        guard chmod(path, 0o700) == 0 else { throw .writeFailed(path) }
    }

    // MARK: - Reading

    /// Opens with `O_NOFOLLOW`, checks, and reads a file as one operation: ownership and
    /// permission bits are checked against the **same open file descriptor** this then reads
    /// (`fstat(fd)`, not a separate `lstat(path)` followed by a second `open`), so a file swapped
    /// for a symlink or for one owned by someone else between a check and a use cannot slip
    /// through. `O_NOFOLLOW` on the `open` itself is what refuses a symlink at this exact path,
    /// not a check made afterward.
    ///
    /// **What this does not close:** only the final path component is protected this way. A
    /// parent directory swapped out from under a caller between calls is not detected (the same
    /// limitation every existing implementation in this portfolio has via `lstat`/`stat` on a
    /// path, not a descriptor chain).
    ///
    /// `O_NONBLOCK` is set on the `open` call so a FIFO planted at the path cannot block the
    /// calling thread inside `open` itself, before `fstat` ever runs — it is then refused as the
    /// wrong kind, not waited on. `O_CLOEXEC` keeps the descriptor from being inherited by a child
    /// process spawned while it is briefly open.
    ///
    /// - Parameters:
    ///   - path: The file to read.
    ///   - maxSize: The most this will hold in memory at once. A file whose reported size exceeds
    ///     it is refused with ``FileStoreError/tooLarge(_:)`` before any of its bytes are read.
    /// - Throws: ``FileStoreError``.
    public static func read(_ path: String, maxSize: Int = 16 * 1024 * 1024) throws(FileStoreError) -> Data {
        guard isSafe(path) else { throw .unsafePath(path) }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            // O_NOFOLLOW makes open(2) itself refuse a symlink (ELOOP) rather than succeeding
            // with a descriptor whose fstat would show it — the kind(of:) check below this guard
            // can never actually observe a link for that reason; this is where that refusal
            // surfaces instead.
            throw errno == ELOOP ? .symbolicLink(path) : .unreadable(path)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw .unreadable(path)
        }
        // No `.link` case to guard against here: O_NOFOLLOW already refused it above, before a
        // descriptor whose fstat could show one was ever obtained.
        let actual = kind(of: info)
        guard actual == .file else {
            close(fd)
            throw .wrongKind(path)
        }
        guard info.st_uid == geteuid() else {
            close(fd)
            throw .notOwned(path)
        }
        guard Int(info.st_mode) & 0o077 == 0 else {
            close(fd)
            throw .permissive(path)
        }
        guard info.st_size <= Int64(maxSize) else {
            close(fd)
            throw .tooLarge(path)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            return try handle.readToEnd() ?? Data()
        } catch {
            throw .unreadable(path)
        }
    }

    // MARK: - Atomic replace

    /// Writes `data` as a whole: to a new file only the owner can open, created with mode 0600
    /// passed to `open(2)` itself (never applied afterward), flushed, synced, and renamed over the
    /// target — and, closing a gap neither `SecureIdentityFiles` nor `FileSupport` close today, the
    /// containing directory is synced after the rename too, so the rename itself survives a crash
    /// rather than only the data inside the file it names.
    ///
    /// Symlink-safe at both the temporary path (`O_EXCL | O_NOFOLLOW`: a planted file or link at
    /// that exact name is refused, not raced against) and the target (the link itself is replaced,
    /// never followed through to what it points to).
    ///
    /// **Durability:** on Darwin, `fcntl(fd, F_FULLFSYNC)` — plain `fsync` on Darwin only pushes to
    /// the drive's write cache — falling back to `fsync` if `F_FULLFSYNC` itself is unsupported
    /// (`ENOTTY`); on Linux, `fsync` is the whole promise. See `durableSync`, below.
    ///
    /// **Temp-name collisions:** the suffix is a process id, an in-process atomic counter, and a
    /// nanosecond timestamp — not the timestamp alone. On a collision at the temporary path,
    /// `replace` retries with a freshly drawn suffix up to five times before reporting
    /// ``FileStoreError/writeFailed(_:)``.
    ///
    /// - Throws: ``FileStoreError``.
    public static func replace(_ path: String, with data: Data) throws(FileStoreError) {
        guard isSafe(path) else { throw .unsafePath(path) }
        try performReplace(path, with: data)
    }

    /// The retry loop behind ``replace(_:with:)``, with the attempt budget and the suffix
    /// generator exposed so tests can drive both deterministically (`@testable import`, not a
    /// public hook — see the design proposal, section 4, "On testing the untestable-looking
    /// cases").
    static func performReplace(
        _ path: String, with data: Data, maxAttempts: Int = 5, suffix: @escaping () -> String = defaultSuffix
    ) throws(FileStoreError) {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        var attempts = 0
        while attempts < maxAttempts {
            attempts += 1
            let temp = directory + "/." + name + ".tmp-" + suffix()
            do {
                try createTempFile(at: temp, data: data)
            } catch {
                // Any failure creating the temp file — most plausibly EEXIST on a drawn-suffix
                // collision — is retried with a fresh suffix rather than treated as final.
                Diagnostics.logger.warning("performReplace: attempt failed, retrying with a fresh suffix", error: error)
                continue
            }
            try finishReplace(temp: temp, target: path, directory: directory)
            return
        }
        throw .writeFailed(path)
    }

    /// Opens a brand-new temp file exclusively (`O_EXCL | O_NOFOLLOW`, mode 0600 passed to
    /// `open(2)` itself), writes `data`, and durably syncs it. Refuses with
    /// ``FileStoreError/writeFailed(_:)`` for any failure — including a name collision — rather
    /// than ``FileStoreError/alreadyExists(_:)``, which section 4 of the design proposal reserves
    /// for directory creation. Leaves no partial file behind on failure.
    ///
    /// `rawOpen` is `open(2)` itself, as a parameter, so a test can capture the exact mode
    /// argument this passes without touching the process's real umask (a global, and so a race
    /// against every other test that creates a file concurrently) to observe it.
    static func createTempFile(
        at path: String, data: Data, rawOpen: (String, Int32, mode_t) -> Int32 = { open($0, $1, $2) }
    ) throws(FileStoreError) {
        let fd = rawOpen(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw .writeFailed(path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        do {
            try handle.write(contentsOf: data)
        } catch {
            Diagnostics.logger.warning("createTempFile: write failed", error: error)
            close(fd)
            unlink(path)
            throw .writeFailed(path)
        }
        guard durableSync(fd) else {
            close(fd)
            unlink(path)
            throw .writeFailed(path)
        }
        close(fd)
    }

    /// Renames `temp` over `target` and, best-effort, syncs `directory` so the rename itself
    /// survives a crash. The directory sync is review-enforced, not tested by assertion (design
    /// proposal, section 11): no unit test can observe an `fsync`'s effect without an actual crash.
    /// A directory that cannot even be opened to sync is skipped silently — this is a durability
    /// concern under a crash, not a correctness concern for the running process, and `rename` has
    /// already succeeded by the time it is reached.
    static func finishReplace(temp: String, target: String, directory: String) throws(FileStoreError) {
        guard rename(temp, target) == 0 else {
            unlink(temp)
            throw .writeFailed(target)
        }
        let dirFd = open(directory, O_RDONLY)
        guard dirFd >= 0 else { return }
        _ = durableSync(dirFd)
        close(dirFd)
    }

    /// The suffix a fresh ``performReplace(_:with:maxAttempts:suffix:)`` attempt draws: a process
    /// id, an in-process atomic counter, and a nanosecond timestamp. Sufficient for uniqueness
    /// under concurrent offloaded calls from one process; not for anything security-sensitive.
    static func defaultSuffix() -> String {
        "\(getpid())-\(suffixCounter.next())-\(String(DispatchTime.now().uptimeNanoseconds, radix: 16))"
    }

    static let suffixCounter = SuffixCounter()

    /// A small, lock-protected counter — not `Atomics`, to keep this package dependency-free
    /// (design proposal, section 10).
    // Justification: `value`, the only mutable state, is read and written only inside next(), which holds `lock` for the whole access.
    final class SuffixCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt32 = 0

        func next() -> UInt32 {
            lock.lock()
            defer { lock.unlock() }
            value &+= 1
            return value
        }
    }

    // MARK: - Durability

    #if canImport(Darwin)
    /// `fcntl(fd, F_FULLFSYNC)`, falling back to `fsync` if the filesystem does not support it
    /// (`ENOTTY`). The two syscalls are parameters, defaulted to the real ones, so a test can force
    /// the fallback path without a filesystem that genuinely refuses `F_FULLFSYNC`.
    static func durableSync(_ fd: Int32, fullFsync: (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) }, fsync plainFsync: (Int32) -> Int32 = { fsync($0) }) -> Bool {
        if fullFsync(fd) == 0 { return true }
        guard errno == ENOTTY else { return false }
        return plainFsync(fd) == 0
    }
    #else
    /// `fsync` is the whole durability promise on Linux; no `F_FULLFSYNC` equivalent exists.
    static func durableSync(_ fd: Int32, fsync plainFsync: (Int32) -> Int32 = { fsync($0) }) -> Bool {
        plainFsync(fd) == 0
    }
    #endif
}
