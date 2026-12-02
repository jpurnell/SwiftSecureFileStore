import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

@Suite("SecureFileStore.read: check-then-read as one operation")
struct ReadTests {

    @Test("read refuses exactly what requireFile refuses, and returns bytes when checks pass")
    func readMatchesRequireFile() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/credentials"
        try SecureFileStore.replace(path, with: Data("secret".utf8))
        #expect(try SecureFileStore.read(path) == Data("secret".utf8))
        #expect(chmod(path, 0o644) == 0)
        #expect(throws: FileStoreError.permissive(path)) { try SecureFileStore.read(path) }
    }

    @Test("read refuses a symbolic link at the path, whatever it points to")
    func readRefusesSymlink() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.replace(dir + "/real", with: Data("x".utf8))
        #expect(symlink(dir + "/real", dir + "/link") == 0)
        #expect(throws: FileStoreError.symbolicLink(dir + "/link")) { try SecureFileStore.read(dir + "/link") }
    }

    @Test("read of an absent path is unreadable, not a wrong-kind or empty result")
    func readAbsent() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        #expect(throws: FileStoreError.unreadable(dir + "/absent")) { try SecureFileStore.read(dir + "/absent") }
    }

    @Test("A FIFO at the path is refused as the wrong kind promptly — O_NONBLOCK keeps open from hanging before fstat runs", .timeLimit(.minutes(1)))
    func readRefusesFIFOWithoutHanging() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/pipe"
        #expect(mkfifo(path, 0o600) == 0)
        #expect(throws: FileStoreError.wrongKind(path)) { try SecureFileStore.read(path) }
    }

    @Test("A file past the size cap is refused with .tooLarge before its bytes are read")
    func readRefusesOversized() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/big"
        try SecureFileStore.replace(path, with: Data(repeating: 0x41, count: 1024))
        #expect(throws: FileStoreError.tooLarge(path)) { try SecureFileStore.read(path, maxSize: 100) }
        // A file at or under the cap still reads normally.
        #expect(try SecureFileStore.read(path, maxSize: 1024).count == 1024)
    }
}
