import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

@Suite("SecureFileStore.replace: atomic, symlink-safe, collision-safe")
struct AtomicReplaceTests {

    @Test("replace writes 0600, replaces whole, and leaves no temporary file")
    func replace() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/subjects"
        try SecureFileStore.replace(path, with: Data("first".utf8))
        try SecureFileStore.replace(path, with: Data("second".utf8))
        #expect(try Support.read(path) == "second")
        #expect(Support.mode(of: path) == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir)
        #expect(names == ["subjects"], "no leftover temporary file: \(names)")
    }

    @Test("replace will not write through a symbolic link at the target: it replaces the link, never the file it points to")
    func replaceDoesNotFollow() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.replace(dir + "/victim", with: Data("untouched".utf8))
        #expect(symlink(dir + "/victim", dir + "/target") == 0)
        try SecureFileStore.replace(dir + "/target", with: Data("new".utf8))
        #expect(try Support.read(dir + "/victim") == "untouched")
    }

    // MARK: - 0600 at creation: mode comes from open(2)'s own argument, not a later chmod

    @Test("createTempFile passes exactly 0600 as open(2)'s own mode argument — captured directly, not inferred from the umask")
    func modeArgumentPassedToOpenIsExactly0600() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let temp = dir + "/.probe.tmp"
        var capturedMode: mode_t?
        try SecureFileStore.createTempFile(at: temp, data: Data("x".utf8), rawOpen: { path, flags, mode in
            capturedMode = mode
            return open(path, flags, mode)
        })
        defer { unlink(temp) }
        #expect(
            capturedMode == 0o600,
            "a buggy implementation that opened looser and chmod'd afterward would still pass this call a mode other than 0600, or call rawOpen a second time — neither happens here"
        )
        // Under any realistic default umask (022, 027, 077 — none of which clear owner bits),
        // the on-disk mode should still read back as 0600. This is a secondary confirmation, not
        // the test's main proof, and does not require controlling the process umask.
        #expect(Support.mode(of: temp) == 0o600)
    }

    @Test("The write path never calls chmod or setAttributes after a file is created — a static check on the source, not a runtime behavior")
    func noChmodAfterCreate() throws {
        let sourceFile = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AtomicReplaceTests.swift -> SwiftSecureFileStoreTests/
            .deletingLastPathComponent() // SwiftSecureFileStoreTests/ -> Tests/
            .deletingLastPathComponent() // Tests/ -> package root
            .appendingPathComponent("Sources/SwiftSecureFileStore/SecureFileStore.swift")
        let text = try String(contentsOf: sourceFile, encoding: .utf8)
        let chmodCalls = text.components(separatedBy: "chmod(").count - 1
        // Exactly one: makeDirectory's chmod, immediately after mkdir — not a fix-up on a file
        // write path. The write path (createTempFile/finishReplace) must call neither chmod nor
        // Foundation's setAttributes.
        #expect(chmodCalls == 1, "expected exactly one chmod call (makeDirectory), found \(chmodCalls)")
        #expect(!text.contains("setAttributes("), "the write path must not call Foundation's setAttributes")
    }

    // MARK: - Temp-path collisions

    @Test("A collision at the computed temp path refuses with .writeFailed, not .alreadyExists")
    func tempPathCollision() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let temp = dir + "/.collide.tmp-fixed"
        // Pre-create exactly what createTempFile will try to create.
        #expect(open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600) >= 0)
        defer { unlink(temp) }
        #expect(throws: FileStoreError.writeFailed(temp)) {
            try SecureFileStore.createTempFile(at: temp, data: Data("x".utf8))
        }
    }

    @Test("replace retries with a fresh suffix on collision, and only reports failure after exhausting the budget")
    func collisionRetryExhaustsBudget() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/subjects"
        let suffixes = ["s1", "s2", "s3", "s4", "s5"]
        var created: [String] = []
        for suffix in suffixes {
            let temp = dir + "/.subjects.tmp-" + suffix
            #expect(open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600) >= 0)
            created.append(temp)
        }
        defer { for temp in created { unlink(temp) } }
        var calls = 0
        let suffix: () -> String = {
            defer { calls += 1 }
            return calls < suffixes.count ? suffixes[calls] : "unused-\(calls)"
        }
        #expect(throws: FileStoreError.writeFailed(path)) {
            try SecureFileStore.performReplace(path, with: Data("x".utf8), maxAttempts: 5, suffix: suffix)
        }
        #expect(calls == 5, "every attempt in the budget should have drawn a suffix, got \(calls)")
        #expect(!FileManager.default.fileExists(atPath: path), "a failed replace must not create the target")
    }

    @Test("A fresh suffix (no collision) succeeds on the first attempt")
    func noCollisionSucceedsImmediately() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/subjects"
        var calls = 0
        try SecureFileStore.performReplace(path, with: Data("x".utf8), suffix: {
            calls += 1
            return "unique-\(calls)"
        })
        #expect(calls == 1)
        #expect(try Support.read(path) == "x")
    }

    // MARK: - Write interrupted before rename

    @Test("Calling createTempFile alone leaves the target untouched: the actual write/rename boundary, not a simulation of it")
    func writeInterruptedBeforeRename() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let target = dir + "/subjects"
        let temp = dir + "/.subjects.tmp-interrupted"
        try SecureFileStore.createTempFile(at: temp, data: Data("partial".utf8))
        defer { unlink(temp) }
        #expect(try Support.read(temp) == "partial")
        #expect(Support.mode(of: temp) == 0o600)
        #expect(!FileManager.default.fileExists(atPath: target), "finishReplace was never called, so the target must not exist")
    }

    @Test("finishReplace alone (given an already-written temp file) completes the rename and syncs the directory without crashing")
    func finishReplaceCompletesRename() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let target = dir + "/subjects"
        let temp = dir + "/.subjects.tmp-finish"
        try SecureFileStore.createTempFile(at: temp, data: Data("done".utf8))
        try SecureFileStore.finishReplace(temp: temp, target: target, directory: dir)
        #expect(try Support.read(target) == "done")
        #expect(!FileManager.default.fileExists(atPath: temp))
    }

    // MARK: - Durability: the platform-specific sync call is reached, and Darwin's fallback fires

    @Test("durableSync calls the platform's sync path, and on success does not fall back")
    func durableSyncSuccess() throws {
        var fullCalled = false
        var plainCalled = false
        #if canImport(Darwin)
        let ok = SecureFileStore.durableSync(0, fullFsync: { _ in fullCalled = true; return 0 }, fsync: { _ in plainCalled = true; return 0 })
        #expect(ok)
        #expect(fullCalled)
        #expect(!plainCalled)
        #else
        // On Linux plain `fsync` is the whole durability promise, so it is the call that must be reached.
        // Until 2026-12-21 this branch asserted `!plainCalled` and failed on every Linux run.
        let ok = SecureFileStore.durableSync(0, fsync: { _ in plainCalled = true; return 0 })
        #expect(ok)
        #expect(plainCalled)
        #expect(!fullCalled)
        #endif
    }

    #if canImport(Darwin)
    @Test("When F_FULLFSYNC reports ENOTTY, durableSync falls back to plain fsync rather than failing")
    func durableSyncFallsBackOnENOTTY() throws {
        var plainCalled = false
        let ok = SecureFileStore.durableSync(
            0,
            fullFsync: { _ in errno = ENOTTY; return -1 },
            fsync: { _ in plainCalled = true; return 0 }
        )
        #expect(ok)
        #expect(plainCalled)
    }

    @Test("A full-fsync failure that is not ENOTTY is not masked by a fallback")
    func durableSyncDoesNotMaskOtherFailures() throws {
        var plainCalled = false
        let ok = SecureFileStore.durableSync(
            0,
            fullFsync: { _ in errno = EIO; return -1 },
            fsync: { _ in plainCalled = true; return 0 }
        )
        #expect(!ok)
        #expect(!plainCalled, "EIO is not ENOTTY; there is nothing to fall back for")
    }
    #endif
}
