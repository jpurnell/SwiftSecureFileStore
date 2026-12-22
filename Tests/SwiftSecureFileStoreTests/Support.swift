import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A fresh owner-only directory per test, and the small helpers every test file needs to inspect
/// what `SecureFileStore` left on disk. Mirrors `SwiftIdentity`'s `AdministrationTestSupport`.
enum Support {
    /// A new, empty, owner-only directory under the system temporary directory.
    static func directory() throws -> String {
        let base = NSTemporaryDirectory() + "sfs-\(UUID().uuidString)"
        guard mkdir(base, 0o700) == 0 else {
            struct SetupFailure: Error {}
            throw SetupFailure()
        }
        return base
    }

    /// Removes a directory tree created by a test. Best-effort: a test's own assertions, not this
    /// cleanup, are what should fail the test.
    static func remove(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// A path's POSIX permission bits, or `nil` if nothing is there.
    static func mode(of path: String) -> Int? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Int(info.st_mode) & 0o777
    }

    /// A path's owning user id, or `nil` if nothing is there.
    static func owner(of path: String) -> uid_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_uid
    }

    /// Reads a file as UTF-8 text, for asserting on content without going through the package
    /// under test.
    static func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    /// A deterministic chunk that differs by index, so a large file can be checked chunk by chunk
    /// without holding a copy of it: a misplaced, repeated or missing chunk shows. The chunk's
    /// index, big-endian, opens it; the rest is a fill byte derived from the index. Built with
    /// `Data(repeating:)` rather than byte by byte, so 64 MiB stays fast in a debug build.
    static func pattern(chunk index: Int, size: Int) -> Data {
        var data = Data(repeating: UInt8(truncatingIfNeeded: index % 251), count: size)
        let stamp = Data((0..<8).map { UInt8(truncatingIfNeeded: UInt64(index) >> (56 - 8 * $0)) })
        data.replaceSubrange(0..<min(8, size), with: stamp.prefix(min(8, size)))
        return data
    }
}
