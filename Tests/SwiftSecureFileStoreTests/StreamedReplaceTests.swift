import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

/// `SecureFileStore.beginReplace` and `StreamedReplace`: the guarantees of `replace(_:with:)`,
/// written a chunk at a time (design: `project/plans/upcoming/StreamedIO.md`, sections 4 and 11).
@Suite("SecureFileStore.beginReplace: streamed, atomic, symlink-safe")
struct StreamedReplaceTests {

    /// Names in `dir` other than the ones a test placed there on purpose.
    private func leftovers(in dir: String, expecting expected: Set<String>) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir)).subtracting(expected)
    }

    @Test("Chunks written then committed become exactly their concatenation, 0600, with no temporary file left")
    func chunksConcatenate() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/history"
        let replace = try SecureFileStore.beginReplace(path)
        try replace.write(Data("one,".utf8))
        try replace.write(Data())
        try replace.write(Data("two,".utf8))
        try replace.write(Data("three".utf8))
        try replace.commit()
        #expect(try Support.read(path) == "one,two,three")
        #expect(Support.mode(of: path) == 0o600)
        #expect(try leftovers(in: dir, expecting: ["history"]).isEmpty)
    }

    @Test("Committing with no writes produces an empty file")
    func zeroChunksIsEmptyFile() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/empty"
        let replace = try SecureFileStore.beginReplace(path)
        try replace.commit()
        #expect(try SecureFileStore.read(path).isEmpty)
    }

    @Test("The target keeps its old content until commit, however much has been written")
    func targetUnchangedUntilCommit() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        try SecureFileStore.replace(path, with: Data("old".utf8))
        let replace = try SecureFileStore.beginReplace(path)
        try replace.write(Data("new-part-1".utf8))
        #expect(try Support.read(path) == "old")
        try replace.write(Data("new-part-2".utf8))
        #expect(try Support.read(path) == "old")
        try replace.commit()
        #expect(try Support.read(path) == "new-part-1new-part-2")
    }

    @Test("The temporary file is created with exactly 0600 passed to open(2) itself, with O_EXCL and O_NOFOLLOW")
    func temporaryFileModeAndFlags() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/target"
        var capturedMode: mode_t?
        var capturedFlags: Int32?
        let replace = try SecureFileStore.performBeginReplace(path, rawOpen: { name, flags, mode in
            capturedMode = mode
            capturedFlags = flags
            return open(name, flags, mode)
        })
        defer { replace.abandon() }
        #expect(capturedMode == 0o600)
        let flags = try #require(capturedFlags)
        #expect(flags & O_EXCL == O_EXCL)
        #expect(flags & O_NOFOLLOW == O_NOFOLLOW)
        #expect(flags & O_CREAT == O_CREAT)
        #expect(Support.mode(of: replace.temporaryPath) == 0o600)
    }

    @Test("A planted file at the temporary name is never written to: a fresh suffix is drawn")
    func collisionRetries() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/target"
        let planted = dir + "/.target.tmp-taken"
        try SecureFileStore.replace(planted, with: Data("planted".utf8))
        var calls = 0
        let replace = try SecureFileStore.performBeginReplace(path, suffix: {
            calls += 1
            return calls == 1 ? "taken" : "fresh"
        })
        try replace.write(Data("mine".utf8))
        try replace.commit()
        #expect(calls == 2)
        #expect(try Support.read(planted) == "planted", "the planted file is untouched")
        #expect(try Support.read(path) == "mine")
    }

    @Test("A planted symbolic link at the temporary name is refused, not followed")
    func plantedSymlinkAtTemporaryName() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/target"
        try SecureFileStore.replace(dir + "/victim", with: Data("victim".utf8))
        #expect(symlink(dir + "/victim", dir + "/.target.tmp-taken") == 0)
        var calls = 0
        let replace = try SecureFileStore.performBeginReplace(path, suffix: {
            calls += 1
            return calls == 1 ? "taken" : "fresh"
        })
        try replace.write(Data("mine".utf8))
        try replace.commit()
        #expect(try Support.read(dir + "/victim") == "victim")
        #expect(try Support.read(path) == "mine")
    }

    @Test("After the attempt budget, beginReplace reports writeFailed and creates nothing")
    func collisionBudgetExhausted() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/target"
        try SecureFileStore.replace(dir + "/.target.tmp-taken", with: Data("x".utf8))
        var calls = 0
        #expect(throws: FileStoreError.writeFailed(path)) {
            _ = try SecureFileStore.performBeginReplace(path, maxAttempts: 3, suffix: {
                calls += 1
                return "taken"
            })
        }
        #expect(calls == 3)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("An unsafe path is refused before anything is created")
    func unsafePathRefused() throws {
        #expect(throws: FileStoreError.unsafePath("relative/path")) {
            _ = try SecureFileStore.beginReplace("relative/path")
        }
        #expect(throws: FileStoreError.unsafePath("/tmp/../etc/x")) {
            _ = try SecureFileStore.beginReplace("/tmp/../etc/x")
        }
    }

    @Test("abandon removes the temporary file and leaves the target as it was; a second abandon is harmless")
    func abandonLeavesTarget() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        try SecureFileStore.replace(path, with: Data("old".utf8))
        let replace = try SecureFileStore.beginReplace(path)
        try replace.write(Data("new".utf8))
        replace.abandon()
        replace.abandon()
        #expect(try Support.read(path) == "old")
        #expect(try leftovers(in: dir, expecting: ["state"]).isEmpty)
    }

    @Test("A handle dropped without commit is abandoned: no rename, no temporary file left")
    func droppedHandleAbandons() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        try SecureFileStore.replace(path, with: Data("old".utf8))
        do {
            let replace = try SecureFileStore.beginReplace(path)
            try replace.write(Data("never committed".utf8))
        }
        #expect(try Support.read(path) == "old")
        #expect(try leftovers(in: dir, expecting: ["state"]).isEmpty)
    }

    @Test("write and commit after commit throw writeFailed, and the committed file is unchanged")
    func useAfterCommit() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        let replace = try SecureFileStore.beginReplace(path)
        try replace.write(Data("done".utf8))
        try replace.commit()
        #expect(throws: FileStoreError.writeFailed(path)) { try replace.write(Data("more".utf8)) }
        #expect(throws: FileStoreError.writeFailed(path)) { try replace.commit() }
        #expect(try Support.read(path) == "done")
    }

    @Test("write and commit after abandon throw writeFailed and create nothing")
    func useAfterAbandon() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        let replace = try SecureFileStore.beginReplace(path)
        replace.abandon()
        #expect(throws: FileStoreError.writeFailed(path)) { try replace.write(Data("x".utf8)) }
        #expect(throws: FileStoreError.writeFailed(path)) { try replace.commit() }
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(try leftovers(in: dir, expecting: []).isEmpty)
    }

    @Test("A failed sync on commit throws writeFailed, removes the temporary file and leaves the target")
    func syncFailureOnCommit() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        try SecureFileStore.replace(path, with: Data("old".utf8))
        let replace = try SecureFileStore.beginReplace(path)
        try replace.write(Data("new".utf8))
        #expect(throws: FileStoreError.writeFailed(path)) { try replace.commit(sync: { _ in false }) }
        #expect(try Support.read(path) == "old")
        #expect(try leftovers(in: dir, expecting: ["state"]).isEmpty)
        #expect(throws: FileStoreError.writeFailed(path)) { try replace.write(Data("x".utf8)) }
    }

    @Test("A symbolic link at the target is replaced as a link: the file it points to is untouched")
    func targetSymlinkReplacedNotFollowed() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.replace(dir + "/victim", with: Data("untouched".utf8))
        #expect(symlink(dir + "/victim", dir + "/target") == 0)
        let replace = try SecureFileStore.beginReplace(dir + "/target")
        try replace.write(Data("new".utf8))
        try replace.commit()
        #expect(try Support.read(dir + "/victim") == "untouched")
        #expect(try SecureFileStore.read(dir + "/target") == Data("new".utf8))
    }

    @Test("Replacing a 64 MiB file in 64 KiB chunks round-trips byte for byte")
    func largeFileRoundTrip() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/large"
        let chunk = 64 * 1024
        let chunks = 1024
        let replace = try SecureFileStore.beginReplace(path)
        for index in 0..<chunks {
            try replace.write(Support.pattern(chunk: index, size: chunk))
        }
        try replace.commit()
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        #expect(reader.size == Int64(chunk * chunks))
        for index in 0..<chunks {
            let got = try reader.read(upToCount: chunk)
            #expect(got == Support.pattern(chunk: index, size: chunk), "chunk \(index)")
        }
        #expect(try reader.read(upToCount: chunk).isEmpty)
    }

    @Test("The streamed write path never calls chmod or setAttributes: a static check on the source")
    func noChmodInStreamedSources() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/SwiftSecureFileStore")
        for name in ["StreamedReplace.swift", "StreamedRead.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            #expect(!text.contains("chmod("), "\(name) must not chmod")
            #expect(!text.contains("setAttributes("), "\(name) must not call setAttributes")
        }
    }
}
