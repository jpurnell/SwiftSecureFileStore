# Design Proposal: streamed read and replace (SwiftSecureFileStore 1.2.0)

**Status:** **Shipped in 1.2.0**, 2026-12-22 (macOS and the four Apple simulators 72/72; Linux on Starscream 70/70). Approved 2026-12-22 (owner: "handles are better yes, let's avoid size limits right now, we don't know enough to pick a number").
**Asked for by:** SwiftSealedStore design revision 4 (approved 2026-12-22), Sections 4.3 and 9: large files are sealed and opened a segment at a time, so the file layer must read and replace a file without holding it in memory. First consumers: SwiftSealedStore's `SealedFile` streams, then VaultMCP's restricted tier through it.
**Reads with:** `SwiftSecureFileStore.md` (the 1.0.0 design: sections 4 and 11 on `read`, `replace`, durability and testing seams); `../../SwiftSealedStore/project/plans/upcoming/SealedStore.md`.
**Estimate:** about 1 agent-day including the five Apple simulators and Linux (UNVERIFIED guess).

## 1. Objective

Add a **streamed replace** and a **streamed read** with exactly the guarantees of today's `replace(_:with:)` and `read(_:maxSize:)`, so a caller can write or read a file of any size in bounded memory. Additive: no existing API changes, no new error cases, no new dependencies.

## 2. Motivation

`read` loads the whole file (capped at 16 MiB by default) and `replace` takes the whole file as one `Data` (checked 2026-12-22). SwiftSealedStore revision 4 seals large files in 65,536-byte segments and must:
- write segments as it produces them, with the same atomic, durable, symlink-safe replace;
- read segments one at a time from a file whose permissions and ownership were checked on the very descriptor being read.

Without this, `SealedFile` would either hold whole files in memory (defeating streaming) or reimplement the file rules this package exists to keep in one place.

## 3. Proposed Architecture

Two small handle types in the existing target, built from the existing internals: `createTempFile`'s open flags, `durableSync`, `finishReplace`, `defaultSuffix` and the retry budget for writing; `read`'s open-check sequence for reading. Both are **synchronous and single-owner** (not `Sendable`), like a `FileHandle`.

**Files:** `Sources/SwiftSecureFileStore/StreamedReplace.swift`, `StreamedRead.swift`; tests `StreamedReplaceTests.swift`, `StreamedReadTests.swift`, and the conformance suite extended.

## 4. API Surface

```swift
extension SecureFileStore {
    /// Begins replacing `path`: opens a new owner-only temporary file beside it
    /// (O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode 0600 passed to open(2)), retrying a
    /// suffix collision up to five times, as replace(_:with:) does. Nothing at `path` changes
    /// until commit().
    public static func beginReplace(_ path: String) throws(FileStoreError) -> StreamedReplace

    /// Opens `path` for reading in chunks, with read(_:maxSize:)'s checks made on the same
    /// descriptor: O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, then fstat: a regular file, owned by
    /// this user, no group or other bits, and no larger than `maxSize` when one is given.
    public static func openForReading(_ path: String, maxSize: Int64? = nil) throws(FileStoreError) -> StreamedRead
}

public final class StreamedReplace {
    public let path: String
    /// Appends to the temporary file. After commit() or abandon(): writeFailed(path).
    public func write(_ data: Data) throws(FileStoreError)
    /// Full sync of the temporary file, rename over `path`, then a best-effort directory sync:
    /// the same sequence as replace(_:with:). At most once.
    public func commit() throws(FileStoreError)
    /// Closes and removes the temporary file; `path` is untouched. Idempotent.
    public func abandon()
    /// A handle dropped without commit() is abandoned: it never renames implicitly, and never
    /// leaves its temporary file behind (a crash still can, as with replace(_:with:)).
    deinit
}

public final class StreamedRead {
    public let path: String
    /// The file's size when opened, from fstat.
    public let size: Int64
    /// Up to `count` bytes; an empty Data at end of file. After close(): unreadable(path).
    public func read(upToCount count: Int) throws(FileStoreError) -> Data
    /// Idempotent; deinit closes too.
    public func close()
}
```

**Semantics worth stating:**
- **Readers see the old file or the new one, never half.** A `StreamedRead` opened before a commit keeps reading the old file to the end (it holds the old inode); one opened after sees the new file.
- **Locking is the caller's,** exactly as for `replace(_:with:)`: hold `FileStoreLock` across `beginReplace` to `commit` when writers can race.
- **`maxSize` is optional** for streamed reads, since memory no longer scales with the file; a caller may still cap it, and an oversized file is refused before any byte is read.
- **Errors reuse `FileStoreError`:** no new case (a new case on a public enum breaks callers' exhaustive switches). Use after commit, abandon or close is reported as `writeFailed` or `unreadable` for the path.
- **No async variants in 1.2.0.** `SecureFileStoreAsync` wraps whole-file calls on its serial queue; a handle that crosses isolation would need to be `Sendable`, which a single-owner file handle should not pretend to be. SwiftSealedStore's API is synchronous. A future `SecureFileStoreAsync.replace(_:chunks:)` over an `AsyncSequence` is noted in Section 15.

## 5. MCP Schema

N/A.

## 6. Constraints & Compliance

Same as 1.0.0: owner-only modes passed to `open(2)`, `O_NOFOLLOW` at the final component, descriptor-based checks, full fsync on Darwin. No logging of file contents; `Diagnostics` names paths only.

## 7. Source & API Compatibility

Additive minor release, **1.2.0**. No existing signature, behaviour or error case changes. `replace(_:with:)` may be reimplemented over `StreamedReplace` only if every existing test passes unchanged; otherwise it stays as it is.

## 8. Backend Abstraction

N/A.

## 9. Resource Budget

Memory: the caller's chunk, plus nothing buffered by the handles. Disk: the temporary file grows to the new file's size beside the old one until commit (as today).

## 10. Dependencies

None added. Foundation, Darwin/Glibc only.

## 11. Test Strategy

Tests first, through the existing seams (`rawOpen`, `durableSync`'s injected calls, the suffix generator), plus:
- **Replace:** many chunks produce exactly their concatenation; zero chunks produce an empty file; the target is unchanged until `commit` (read between writes); the temporary file is 0600 from `open(2)` (captured mode, as the 1.0 test does); a planted file or symlink at the temporary name is refused and retried with a new suffix; `abandon` removes the temporary file and leaves the target; a handle dropped without `commit` leaves the target and no temporary file; `write` and `commit` after `commit` or `abandon` throw `writeFailed`; a sync failure on commit throws, removes the temporary file and leaves the target; the target being a symlink is replaced as a link, not followed; the directory sync runs after the rename (review-enforced, as in 1.0).
- **Read:** chunks concatenate to the file; `size` matches; end of file returns empty `Data` repeatedly; refuses a symlink, a FIFO (without blocking), a directory, another owner's file, a 0644 file, and a file over `maxSize`, all before reading; a reader opened before a concurrent `commit` reads the old content to the end.
- **Large file:** a file of 64 MiB written and read in 64 KiB chunks round-trips, checked chunk by chunk against a generated pattern so the test itself never holds the file. *Changed during implementation (2026-12-22):* the planned resident-set measurement was dropped. It would be coarse and unreliable across the simulators and Linux, and the bound is structural instead: `write` hands each chunk straight to the descriptor and `read(upToCount:)` allocates only `count` bytes; neither handle buffers.
- **Conformance suite:** the existing shared suite runs against streamed replace as well.
- **Platforms:** macOS; the iOS, tvOS, watchOS and visionOS simulators; Linux on Starscream.

## 12. Architecture Decision Review

No new ADR: this extends the 1.0.0 decisions (descriptor-based checks, atomic replace) to chunked I/O. The proposal is its own record.

## 13. Adversarial Review

- *A long-lived temporary file is a bigger window than a whole-file replace.* It is owner-only and invisible at the target path; a crash leaves it behind, as `replace` already can. A cleanup helper for stale `.name.tmp-*` files is a future direction, not this release.
- *A handle API invites misuse* (commit twice, write after commit, forget to commit). Each is a thrown error or a safe default (`deinit` abandons, never renames).
- *A reader's size is a snapshot.* `size` is the size at open; a file replaced afterwards is a different inode and does not affect the open reader. A file appended in place by a non-cooperating writer is outside this package's model (it only ever replaces).

## 14. Alternatives Considered

1. **Closure-scoped APIs** (`replace(path) { writer in … }`): no lifetime to manage, but the body's errors and this package's typed `FileStoreError` cannot both be typed, and SwiftSealedStore's stream writer needs a value it can hold between calls. Rejected.
2. **An `AsyncSequence`-based replace only.** Fits async callers, but SwiftSealedStore is synchronous. Deferred (Section 15).
3. **`~Copyable` handles with `consuming commit()`.** The compiler would forbid use after commit, but noncopyable types do not cross the boundaries SwiftSealedStore needs (stored in its own writer class) without friction on Swift 6.2 toolchains. Revisit later.

## 15. Future Directions

- `SecureFileStoreAsync` variants over `AsyncSequence` chunks.
- A cleanup helper for stale temporary files after a crash.

## 16. Open Questions

1. Handles over closure-scoped calls: **yes** (owner, 2026-12-22).
2. `openForReading`'s `maxSize`: **optional, no default cap** (owner, 2026-12-22: "we don't know enough to pick a number"). A caller may pass one.

## 17. Documentation Strategy

DocC comments on both types; a short "Streaming" section in the package's README and DocC landing page. CHANGELOG 1.2.0 entry.
