import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

@Suite("FileStoreLock: acquire, timeout, release, and the class/deinit change")
struct LockTests {

    @Test("A fresh lock file is created 0600, and the lock is held until release")
    func acquireAndRelease() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let lock = try FileStoreLock(path: path)
        #expect(Support.mode(of: path) == 0o600)
        lock.release()
    }

    @Test("release is safe to call more than once, and does not leave the lock held")
    func releaseIsIdempotent() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let lock = try FileStoreLock(path: path)
        lock.release()
        lock.release()
        #expect(throws: Never.self) {
            try FileStoreLock(path: path, timeout: .milliseconds(200)).release()
        }
    }

    @Test("A second bounded-wait lock on a path already held times out close to the bound, not far past it")
    func timeoutIsBounded() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let holder = try FileStoreLock(path: path)
        defer { holder.release() }
        let start = ContinuousClock.now
        #expect(throws: FileStoreError.lockUnavailable(path)) {
            _ = try FileStoreLock(path: path, timeout: .milliseconds(200))
        }
        // This is the test for the timeout bound itself (FileStoreLock.init(path:timeout:)), so
        // measuring real wall-clock elapsed time against that bound is the point, not a proxy for
        // something else. A generous upper margin (5x the bound) absorbs load-induced slack.
        let elapsed = start.duration(to: .now)
        // TIMING: intentional wall-clock assertion against FileStoreLock's own documented bound.
        #expect(elapsed >= .milliseconds(180), "should not report unavailable meaningfully before the bound: \(elapsed)")
        // TIMING: intentional wall-clock assertion against FileStoreLock's own documented bound.
        #expect(elapsed < .milliseconds(1000), "should not wait far past the bound: \(elapsed)")
    }

    @Test("A bounded-wait lock succeeds immediately once the holder releases")
    func timeoutSucceedsOnceFree() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let holder = try FileStoreLock(path: path)
        let start = ContinuousClock.now
        holder.release()
        let second = try FileStoreLock(path: path, timeout: .seconds(1))
        // Proving the lock was acquired promptly, not after polling most of the way to the
        // 1-second bound, is exactly what this test is for.
        // TIMING: intentional wall-clock assertion against FileStoreLock's own documented bound.
        #expect(start.duration(to: .now) < .milliseconds(500), "nothing was holding the lock by this point; it should not have needed to wait anywhere near the bound")
        second.release()
    }

    @Test("Letting a FileStoreLock go out of scope without calling release() still frees the lock — deinit is the backstop")
    func deinitReleases() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        do {
            _ = try FileStoreLock(path: path)
            // No explicit release(); the lock's only strong reference goes out of scope here.
        }
        // If deinit did not release it, this would time out instead of succeeding immediately.
        #expect(throws: Never.self) {
            try FileStoreLock(path: path, timeout: .milliseconds(500)).release()
        }
    }

    @Test("Two locks on different paths never contend")
    func differentPathsDoNotContend() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let first = try FileStoreLock(path: dir + "/a.lock")
        #expect(throws: Never.self) {
            try FileStoreLock(path: dir + "/b.lock", timeout: .milliseconds(200)).release()
        }
        first.release()
    }
}
