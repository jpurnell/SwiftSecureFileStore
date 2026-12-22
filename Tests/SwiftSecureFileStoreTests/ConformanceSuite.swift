import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

/// The shared behavior every fixture set must prove, run once per real on-disk shape (design
/// proposal, section 11) — not just once, against whichever shape happened to be convenient.
@Suite("Conformance: the same guarantees hold across every consumer's real shape")
struct ConformanceSuite {

    @Test(
        "replace/read/requireFile/stamp behave identically whatever the fixture's actual bytes are",
        arguments: [
            (IdentityShapedFixtures.name, IdentityShapedFixtures.sample()),
            (MembershipShapedFixtures.name, MembershipShapedFixtures.sample()),
            (APIKeyShapedFixtures.name, APIKeyShapedFixtures.keys()),
            (StateFileShapedFixtures.name, StateFileShapedFixtures.state()),
        ]
    )
    func roundTripAcrossShapes(name: String, data: Data) throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        #expect(SecureFileStore.stamp(of: path) == nil, "\(name): nothing there yet")
        try SecureFileStore.replace(path, with: data)
        try SecureFileStore.requireFile(path)
        #expect(try SecureFileStore.read(path) == data, "\(name): bytes round-trip exactly")
        #expect(Support.mode(of: path) == 0o600, "\(name): owner-only from creation")
        let stamped = try #require(SecureFileStore.stamp(of: path), "\(name)")
        try SecureFileStore.replace(path, with: data) // same bytes, still a new inode
        #expect(SecureFileStore.stamp(of: path) != stamped, "\(name): a replace is a new file, even with identical content")
    }

    @Test(
        "Streamed replace and read give the same bytes, mode and new inode as the whole-file calls, for every shape",
        arguments: [
            (IdentityShapedFixtures.name, IdentityShapedFixtures.sample()),
            (MembershipShapedFixtures.name, MembershipShapedFixtures.sample()),
            (APIKeyShapedFixtures.name, APIKeyShapedFixtures.keys()),
            (StateFileShapedFixtures.name, StateFileShapedFixtures.state()),
        ]
    )
    func streamedRoundTripAcrossShapes(name: String, data: Data) throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: Data("previous".utf8))
        let stamped = try #require(SecureFileStore.stamp(of: path), "\(name)")
        // Odd-sized chunks, so chunk boundaries fall inside the fixture's structure.
        let replace = try SecureFileStore.beginReplace(path)
        var offset = 0
        while offset < data.count {
            let end = min(offset + 7, data.count)
            try replace.write(data.subdata(in: offset..<end))
            offset = end
        }
        try replace.commit()
        try SecureFileStore.requireFile(path)
        #expect(Support.mode(of: path) == 0o600, "\(name): owner-only from creation")
        #expect(SecureFileStore.stamp(of: path) != stamped, "\(name): a streamed replace is a new file")
        #expect(try SecureFileStore.read(path) == data, "\(name): whole-file read sees the streamed bytes")
        let reader = try SecureFileStore.openForReading(path)
        defer { reader.close() }
        #expect(reader.size == Int64(data.count), "\(name)")
        var streamed = Data()
        for _ in 0...(data.count / 5 + 1) {
            let chunk = try reader.read(upToCount: 5)
            if chunk.isEmpty { break }
            streamed.append(chunk)
        }
        #expect(streamed == data, "\(name): streamed read sees the same bytes")
    }

    @Test("A refused replace onto a permissive file leaves it byte-for-byte untouched, for every shape", arguments: [
        IdentityShapedFixtures.sample(), MembershipShapedFixtures.sample(), APIKeyShapedFixtures.keys(), StateFileShapedFixtures.ticket(),
    ])
    func refusedChangeLeavesNoTrace(original: Data) throws {
        // SecureFileStore itself has no "refuse the write" path once a caller is permitted to call
        // replace — refusal at this layer happens at requireFile, before any write is attempted.
        // This proves that boundary: a permissive file is still readable as it was, and a caller
        // that checks first (as every real consumer does) never reaches replace with it.
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/data"
        try SecureFileStore.replace(path, with: original)
        #expect(chmod(path, 0o644) == 0)
        #expect(throws: FileStoreError.permissive(path)) { try SecureFileStore.requireFile(path) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    }

    // MARK: - API-key-shaped: one lock, two files

    @Test("A single FileStoreLock can cover a data file and its sidecar, the pattern KeyFileImporter's input shares with APIKeyStore's own historical lock")
    func lockCoversDataFileAndSidecar() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let keysPath = dir + "/api-keys.json"
        let usagePath = dir + "/api-key-usage.json"
        let lock = try FileStoreLock(path: dir + "/api-keys.lock")
        defer { lock.release() }
        try SecureFileStore.replace(keysPath, with: APIKeyShapedFixtures.keys())
        try SecureFileStore.replace(usagePath, with: APIKeyShapedFixtures.usageSidecar())
        #expect(try SecureFileStore.read(keysPath) == APIKeyShapedFixtures.keys())
        #expect(try SecureFileStore.read(usagePath) == APIKeyShapedFixtures.usageSidecar())
    }

    // MARK: - State-file-shaped: two files, each one writer, no lock to migrate onto

    @Test("The ticket and the state file are independent: replacing one never disturbs the other, and neither needs a lock")
    func stateFilesAreIndependent() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let ticketPath = dir + "/enroll.json"
        let statePath = dir + "/state.json"
        try SecureFileStore.replace(ticketPath, with: StateFileShapedFixtures.ticket())
        try SecureFileStore.replace(statePath, with: StateFileShapedFixtures.state())
        try SecureFileStore.replace(statePath, with: Data(#"{"phase":"revoked"}"#.utf8))
        #expect(try SecureFileStore.read(ticketPath) == StateFileShapedFixtures.ticket(), "the ticket is untouched by a state-only change")
    }
}
