import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

/// `SecureFileStore.openForReading` and `StreamedRead`: `read(_:maxSize:)`'s checks on the same
/// descriptor, then bounded chunks (design: `project/plans/upcoming/StreamedIO.md`).
@Suite("SecureFileStore.openForReading: checked once, read in chunks")
struct StreamedReadTests {

    @Test("Chunks concatenate to the file, size is the file's size, and end of file is empty every time")
    func chunksConcatenate() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: Data("abcdefghij".utf8))
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        #expect(reader.size == 10)
        #expect(reader.path == path)
        #expect(try reader.read(upToCount: 4) == Data("abcd".utf8))
        #expect(try reader.read(upToCount: 4) == Data("efgh".utf8))
        #expect(try reader.read(upToCount: 4) == Data("ij".utf8))
        #expect(try reader.read(upToCount: 4).isEmpty)
        #expect(try reader.read(upToCount: 4).isEmpty)
    }

    @Test("A read never returns more than the count asked for")
    func neverMoreThanCount() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: Data(repeating: 0x5A, count: 10_000))
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        var total = 0
        var reads = 0
        // 10,000 / 333 rounds up to 31 full or partial chunks; one more read returns end of file.
        for _ in 0..<40 {
            let chunk = try reader.read(upToCount: 333)
            #expect(chunk.count <= 333)
            if chunk.isEmpty { break }
            total += chunk.count
            reads += 1
        }
        #expect(total == 10_000)
        #expect(reads == 31)
    }

    @Test("An empty file opens with size 0 and reads as end of file")
    func emptyFile() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/empty"
        try SecureFileStore.replace(path, with: Data())
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        #expect(reader.size == 0)
        #expect(try reader.read(upToCount: 16).isEmpty)
    }

    @Test("A permissive file is refused before reading")
    func refusesPermissive() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: Data("x".utf8))
        #expect(chmod(path, 0o644) == 0)
        #expect(throws: FileStoreError.permissive(path)) { _ = try SecureFileStore.openForReading(path) }
    }

    @Test("A symbolic link at the path is refused, whatever it points to")
    func refusesSymlink() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.replace(dir + "/real", with: Data("x".utf8))
        #expect(symlink(dir + "/real", dir + "/link") == 0)
        #expect(throws: FileStoreError.symbolicLink(dir + "/link")) { _ = try SecureFileStore.openForReading(dir + "/link") }
    }

    @Test("A directory is refused as the wrong kind")
    func refusesDirectory() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        #expect(throws: FileStoreError.wrongKind(dir)) { _ = try SecureFileStore.openForReading(dir) }
    }

    @Test("A FIFO is refused as the wrong kind without blocking", .timeLimit(.minutes(1)))
    func refusesFIFO() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/pipe"
        #expect(mkfifo(path, 0o600) == 0)
        #expect(throws: FileStoreError.wrongKind(path)) { _ = try SecureFileStore.openForReading(path) }
    }

    @Test("An absent path is unreadable")
    func absent() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        #expect(throws: FileStoreError.unreadable(dir + "/absent")) { _ = try SecureFileStore.openForReading(dir + "/absent") }
    }

    @Test("An unsafe path is refused")
    func unsafePath() throws {
        #expect(throws: FileStoreError.unsafePath("relative")) { _ = try SecureFileStore.openForReading("relative") }
    }

    @Test("No size cap by default; a cap the caller passes refuses a larger file before reading")
    func optionalCap() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/big"
        try SecureFileStore.replace(path, with: Data(repeating: 0x41, count: 1024))
        let uncapped = try SecureFileStore.openForReading(path)
        uncapped.close()
        #expect(throws: FileStoreError.tooLarge(path)) { _ = try SecureFileStore.openForReading(path, maxSize: 100) }
        let atCap = try SecureFileStore.openForReading(path, maxSize: 1024)
        defer { atCap.close() }
        #expect(try atCap.read(upToCount: 2048).count == 1024)
    }

    @Test("A reader opened before a replace commits reads the old file to the end")
    func readerSeesOldFileAcrossCommit() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        try SecureFileStore.replace(path, with: Data("old-content".utf8))
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        #expect(try reader.read(upToCount: 4) == Data("old-".utf8))
        let replace = try SecureFileStore.beginReplace(path)
        try replace.write(Data("NEW".utf8))
        try replace.commit()
        #expect(try reader.read(upToCount: 100) == Data("content".utf8))
        #expect(try SecureFileStore.read(path) == Data("NEW".utf8))
    }

    @Test("read after close throws unreadable; close is idempotent")
    func useAfterClose() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: Data("x".utf8))
        let reader = try SecureFileStore.openForReading(path)
        reader.close()
        reader.close()
        #expect(throws: FileStoreError.unreadable(path)) { _ = try reader.read(upToCount: 1) }
    }

    @Test("A non-positive count is refused rather than read as end of file")
    func nonPositiveCount() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: Data("x".utf8))
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        #expect(throws: FileStoreError.unreadable(path)) { _ = try reader.read(upToCount: 0) }
        #expect(throws: FileStoreError.unreadable(path)) { _ = try reader.read(upToCount: -1) }
        #expect(try reader.read(upToCount: 1) == Data("x".utf8))
    }
}
