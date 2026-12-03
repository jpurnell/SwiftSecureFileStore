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

**Phase B (migrating one consumer at a time) is now underway.** `SwiftIdentity`'s
`SecureIdentityFiles`, `SwiftAccessKit`'s `FileSupport`/`FileLock`, SwiftMCPServer's
`KeyFileImporter` (the one-time 7.x→8.x key-file import path — its steady-state key store
moved to SQLite in 8.0.0 and is out of this package's scope), and FleetWatch's `StateFiles`
each keep their own existing tests passing unchanged as they migrate, per the proposal's
section 3 order.

**Platforms:** macOS 14, iOS 17, visionOS 1 — extended from macOS-only to match
SwiftIdentity's floor, since `SecureIdentityFiles` ships inside a target SwiftIdentity
builds for all three. Verified by running the full test suite on a real iOS simulator
under its app sandbox, not just by compiling for it.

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
