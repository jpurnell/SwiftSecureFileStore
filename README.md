# SwiftSecureFileStore

Low-level, domain-free file-storage mechanics (cross-process lock, atomic whole-file
replace, strict ownership/permission checks) shared by every secure local file store in
the portfolio, instead of each one reimplementing it independently.

**Status: 1.2.0, shipped.** Phase A built `SecureFileStore`, `FileStoreLock`, and their
async-safe counterparts (`SecureFileStoreAsync`, `FileStoreLockAsync`), tested against
fixtures mimicking every known consumer's real on-disk shape and cleared by SwiftAccessKit's
review as well as the owner's. Phase B — migrating one consumer at a time — is now complete:
`SwiftIdentity`'s `SecureIdentityFiles` (0.13.0), `SwiftAccessKit`'s
`FileSupport`/`FileLock`/`Snapshots.swift` (0.17.0), SwiftMCPServer's `KeyFileImporter`
(8.0.1, the one-time 7.x→8.x key-file import path — its steady-state key store moved to
SQLite in 8.0.0 and is out of this package's scope), and FleetWatch's `StateFiles` (1.3.1,
deployed 2026-12-03 to every enrolled Mac) have all migrated, each keeping its own existing
tests passing unchanged. A fifth, hypothetical consumer (`AccessSessions` in SwiftAccessHost)
was considered and explicitly declined, not deferred — see
`project/plans/proposals/SwiftSecureFileStore.md` section 3 for why its in-memory,
restart-clears-everything behavior is a property of that actor, not a gap this package
should close. No API changed to reach 1.0.0; this release is a stability declaration over
0.1.1, not a design change.

**1.2.0 adds streaming:** `beginReplace` and `openForReading` write and read a file a chunk at
a time with the same guarantees as `replace` and `read`, so a file of any size stays in bounded
memory. Asked for by SwiftSealedStore, which seals large files in segments. Design:
`project/plans/upcoming/StreamedIO.md`.

**Platforms:** macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, and Linux. The full suite
runs on the iOS, tvOS, watchOS and visionOS simulators (iOS under its app sandbox) and on
Linux (Starscream, Swift 6.4.3); it is not only compiled for them. macOS, iOS and visionOS
were declared first (to match SwiftIdentity's floor); tvOS and watchOS in 1.1.0.

## Usage

```swift
import SwiftSecureFileStore

try SecureFileStore.makeDirectory(storageDirectory)
try SecureFileStore.replace(path, with: data)
let bytes = try SecureFileStore.read(path)

// Streamed: any size, bounded memory. Nothing at `path` changes until commit().
let replacement = try SecureFileStore.beginReplace(path)
for chunk in chunks { try replacement.write(chunk) }
try replacement.commit()

let reader = try SecureFileStore.openForReading(path)
defer { reader.close() }
var chunk = try reader.read(upToCount: 65_536)
while !chunk.isEmpty {
    consume(chunk)
    chunk = try reader.read(upToCount: 65_536)
}

// From an actor-isolated caller, so the await never blocks the caller's own executor:
try await SecureFileStoreAsync.replace(path, with: data)
```

## Building and testing

```bash
swift build
swift test
```
