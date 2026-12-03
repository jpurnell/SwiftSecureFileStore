import Foundation
import Testing
@testable import SwiftSecureFileStore

@Suite("SecureFileStoreAsync and FileStoreLockAsync")
struct AsyncWrapperTests {

    @Test("A round trip through the async wrapper behaves exactly like the synchronous API")
    func roundTrip() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try await SecureFileStoreAsync.requireDirectory(dir)
        try await SecureFileStoreAsync.makeDirectory(dir + "/made")
        let path = dir + "/subjects"
        try await SecureFileStoreAsync.replace(path, with: Data("first".utf8))
        try await SecureFileStoreAsync.requireFile(path)
        #expect(try await SecureFileStoreAsync.read(path) == Data("first".utf8))
        let first = try #require(await SecureFileStoreAsync.stamp(of: path))
        try await SecureFileStoreAsync.replace(path, with: Data("second".utf8))
        #expect(await SecureFileStoreAsync.stamp(of: path) != first)
    }

    @Test("Async errors carry through as the same FileStoreError the synchronous API throws")
    func errorsCarryThrough() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        await #expect(throws: FileStoreError.unreadable(dir + "/absent")) {
            try await SecureFileStoreAsync.requireFile(dir + "/absent")
        }
    }

    /// A private actor, local to this test, whose only job is to prove that an await into
    /// `SecureFileStoreAsync` genuinely suspends rather than blocking the actor's own executor —
    /// the direct test for the concern the design proposal raises about an actor-isolated caller
    /// (`FileMembershipStore`, in the real portfolio) calling straight into blocking disk I/O.
    private actor SlowCaller {
        var order: [String] = []

        func slowOperation() async throws(FileStoreError) {
            order.append("slow-start")
            try await SecureFileStoreAsync.run { () throws(FileStoreError) in
                Thread.sleep(forTimeInterval: 0.2)
            }
            order.append("slow-end")
        }

        func quick() {
            order.append("quick")
        }
    }

    @Test(
        "A second task on the same actor runs while the first awaits SecureFileStoreAsync's work: the actor's own executor is never blocked",
        .timeLimit(.minutes(1))
    )
    func asyncDoesNotBlockCallingActor() async throws {
        let caller = SlowCaller()
        async let slow: Void = caller.slowOperation()
        // 50ms, against a deliberately slow 200ms simulated operation: if the actor were blocked
        // for the operation's duration, `quick()` could not run — let alone complete — until
        // after "slow-end" was recorded.
        try await Task.sleep(for: .milliseconds(50))
        await caller.quick()
        try await slow
        let order = await caller.order
        #expect(order == ["slow-start", "quick", "slow-end"], "quick must land between slow-start and slow-end: \(order)")
    }

    // MARK: - FileStoreLockAsync

    @Test("FileStoreLockAsync acquires and releases, and the lock file it created is owner-only")
    func lockAcquireRelease() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let lock = try await FileStoreLockAsync(path: path, timeout: .seconds(1))
        #expect(Support.mode(of: path) == 0o600)
        await lock.release()
    }

    @Test("FileStoreLockAsync times out against a path a synchronous FileStoreLock already holds")
    func lockTimesOutAgainstSyncHolder() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let holder = try FileStoreLock(path: path)
        defer { holder.release() }
        await #expect(throws: FileStoreError.lockUnavailable(path)) {
            _ = try await FileStoreLockAsync(path: path, timeout: .milliseconds(200))
        }
    }

    @Test("FileStoreLockAsync succeeds once a synchronous holder releases")
    func lockSucceedsOnceSyncHolderReleases() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let holder = try FileStoreLock(path: path)
        holder.release()
        await #expect(throws: Never.self) {
            let lock = try await FileStoreLockAsync(path: path, timeout: .seconds(1))
            await lock.release()
        }
    }

    @Test(
        "A waiter's poll never starves a holder's own queued I/O: two tasks lock, replace, and release against one file",
        .timeLimit(.minutes(1))
    )
    func contendingHoldersDoNotStarveEachOther() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let lockPath = dir + "/store.lock"
        let dataPath = dir + "/data"

        @Sendable func lockWriteRelease(_ tag: String) async throws(FileStoreError) {
            let lock = try await FileStoreLockAsync(path: lockPath, timeout: .seconds(5))
            try await SecureFileStoreAsync.replace(dataPath, with: Data(tag.utf8))
            await lock.release()
        }

        let start = ContinuousClock.now
        async let first: Void = lockWriteRelease("first")
        async let second: Void = lockWriteRelease("second")
        try await first
        try await second
        let elapsed = start.duration(to: .now)
        // Before the fix, a waiter's whole poll loop monopolized the shared queue the holder's
        // replace needed, so the waiter ran to its full 5-second timeout instead of the
        // millisecond-scale wait real contention needs. A generous bound well under that timeout
        // proves the fix, not a guess at the real duration.
        // TIMING: intentional wall-clock assertion against the regression this test guards.
        #expect(elapsed < .seconds(2), "contention should resolve in milliseconds, not time out: \(elapsed)")
    }

    @Test("release is safe to call more than once, and does not leave the lock held")
    func lockReleaseIsIdempotent() async throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/store.lock"
        let lock = try await FileStoreLockAsync(path: path, timeout: .seconds(1))
        await lock.release()
        await lock.release()
        await #expect(throws: Never.self) {
            let fresh = try await FileStoreLockAsync(path: path, timeout: .milliseconds(200))
            await fresh.release()
        }
    }
}
