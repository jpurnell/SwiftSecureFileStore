import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import SwiftSecureFileStore

@Suite("SecureFileStore: paths, permissions, and kind")
struct PermissionTests {

    @Test("A relative path and a path that climbs are refused")
    func unsafePaths() {
        #expect(throws: FileStoreError.unsafePath("relative")) { try SecureFileStore.requireDirectory("relative") }
        #expect(throws: FileStoreError.unsafePath("/tmp/../etc")) { try SecureFileStore.requireDirectory("/tmp/../etc") }
    }

    @Test("An owner-only directory passes; one anyone can enter is refused as permissive")
    func directoryPermissions() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        #expect(throws: Never.self) { try SecureFileStore.requireDirectory(dir) }
        #expect(chmod(dir, 0o755) == 0)
        #expect(throws: FileStoreError.permissive(dir)) { try SecureFileStore.requireDirectory(dir) }
    }

    @Test("A file anyone can read is refused, and a missing one is unreadable")
    func filePermissions() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/credentials"
        try SecureFileStore.replace(path, with: Data("x".utf8))
        #expect(throws: Never.self) { try SecureFileStore.requireFile(path) }
        #expect(chmod(path, 0o644) == 0)
        #expect(throws: FileStoreError.permissive(path)) { try SecureFileStore.requireFile(path) }
        #expect(throws: FileStoreError.unreadable(dir + "/absent")) { try SecureFileStore.requireFile(dir + "/absent") }
    }

    @Test("A symbolic link is refused, whatever it points to")
    func symbolicLink() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.replace(dir + "/real", with: Data("x".utf8))
        #expect(symlink(dir + "/real", dir + "/link") == 0)
        #expect(throws: FileStoreError.symbolicLink(dir + "/link")) { try SecureFileStore.requireFile(dir + "/link") }
    }

    @Test("A directory where a file is expected, and a file where a directory is expected, are the wrong kind")
    func wrongKind() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.replace(dir + "/f", with: Data("x".utf8))
        #expect(throws: FileStoreError.wrongKind(dir)) { try SecureFileStore.requireFile(dir) }
        #expect(throws: FileStoreError.wrongKind(dir + "/f")) { try SecureFileStore.requireDirectory(dir + "/f") }
    }

    @Test("makeDirectory gives 0700, and refuses one that exists")
    func makeDirectory() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        try SecureFileStore.makeDirectory(dir + "/made")
        #expect(Support.mode(of: dir + "/made") == 0o700)
        #expect(throws: FileStoreError.alreadyExists(dir + "/made")) { try SecureFileStore.makeDirectory(dir + "/made") }
    }

    @Test("A stamp changes when a file is replaced, and is nil for a path that is not there")
    func stamps() throws {
        let dir = try Support.directory()
        defer { Support.remove(dir) }
        let path = dir + "/state"
        #expect(SecureFileStore.stamp(of: path) == nil)
        try SecureFileStore.replace(path, with: Data("a".utf8))
        let first = try #require(SecureFileStore.stamp(of: path))
        try SecureFileStore.replace(path, with: Data("b".utf8))
        #expect(SecureFileStore.stamp(of: path) != first)
    }
}
