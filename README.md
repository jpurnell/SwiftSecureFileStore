# SwiftSecureFileStore

Low-level, domain-free file-storage mechanics (cross-process lock, atomic whole-file
replace, strict ownership/permission checks) shared by every secure local file store in
the portfolio, instead of each one reimplementing it independently.

**Status:** Phase A built: `SecureFileStore`, `FileStoreLock`, and their async-safe
counterparts (`SecureFileStoreAsync`, `FileStoreLockAsync`) exist, are tested against
fixtures mimicking every known consumer's real on-disk shape, and have cleared
SwiftAccessKit's review as well as the owner's. See
`project/plans/proposals/SwiftSecureFileStore.md` for the design, including why four
implementations existed and what a side-by-side comparison of them found.

**No existing consumer is migrated yet.** `SwiftIdentity`'s `SecureIdentityFiles`,
`SwiftAccessKit`'s `FileSupport`/`FileLock`, SwiftMCPServer's `KeyFileImporter` (the
one-time 7.x→8.x key-file import path — its steady-state key store moved to SQLite in
8.0.0 and is out of this package's scope), and FleetWatch's `StateFiles` all keep their
current internals untouched. That migration is Phase B, deliberately unscheduled by the
proposal.

## Usage

```swift
import SwiftSecureFileStore

try SecureFileStore.makeDirectory(storageDirectory)
try SecureFileStore.replace(path, with: data)
let bytes = try SecureFileStore.read(path)

// From an actor-isolated caller, so the await never blocks the caller's own executor:
try await SecureFileStoreAsync.replace(path, with: data)
```

## Building and testing

```bash
swift build
swift test
```
