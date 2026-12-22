# ``SwiftSecureFileStore``

The file-mechanics layer every secure store in this portfolio needs, written once.

## Overview

`SecureIdentityFiles` (SwiftIdentity), `FileSupport`/`FileLock` (SwiftAccessKit),
`KeyFileImporter` (SwiftMCPServer, since 8.0.0), and `StateFiles` (FleetWatch) each
independently reimplement the same three things: a cross-process exclusive lock, an
atomic whole-file replace, and strict ownership/permission checks on read. This
package is that mechanics layer, built once and proved against fixtures that mimic
every consumer's real on-disk shape.

See `project/plans/proposals/SwiftSecureFileStore.md` for the design this
implements, including why four implementations existed, what a side-by-side
comparison of them found, and the two-phase plan: build and prove this package in
isolation first (Phase A, this release), migrate an existing consumer only later
and one at a time (Phase B, not scheduled by this proposal).

## Topics

### The synchronous primitive

- ``SecureFileStore``
- ``FileStoreLock``
- ``FileStamp``
- ``FileStoreError``

### Streaming

Read or replace a file of any size in bounded memory, with the same guarantees as
``SecureFileStore/read(_:maxSize:)`` and ``SecureFileStore/replace(_:with:)``: checks on
the descriptor that is read, and a replacement that readers see all at once or not at
all. Start one with ``SecureFileStore/openForReading(_:maxSize:)`` or
``SecureFileStore/beginReplace(_:)``. Both handles are synchronous and single-owner.

- ``StreamedRead``
- ``StreamedReplace``

### The async-safe wrapper

Use this from any actor-isolated caller — an `await` here never blocks the
caller's own executor on a `flock` wait or an `fsync`.

- ``SecureFileStoreAsync``
- ``FileStoreLockAsync``
