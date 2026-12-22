# Design Proposal: SwiftSealedStore, shared at-rest encryption

**MOVED 2026-12-22:** the live copy is `SwiftSealedStore/project/plans/proposals/SealedStore.md`; this copy is frozen at the commit that created the sibling package.

**Status:** Proposed, revision 3, 2026-12-22. Not approved. Revision 1 placed this inside SwiftSecureFileStore; the owner's answers of 2026-12-21 changed it (Section 15 records them): **a sibling package** `SwiftSealedStore`, **key IDs are fingerprints**, **a derived key per seal**, swift-crypto accepted, **SwiftIdentity has no deployed sealed blobs**, and **tvOS, watchOS and visionOS are in scope**. Revision 3 (2026-12-22): the context is a **typed `SealingContext`** (owner: "why not do the typed version now?"), and the tvOS and watchOS suites have been run (Section 3). This file lives in SwiftSecureFileStore's proposals folder because the new package does not exist yet; it moves into `SwiftSealedStore/project/plans/proposals/` when that is scaffolded.
**Written by:** the session managing the 12-21 releases. Claims about the four existing implementations are from reading their source on 2026-12-21; UNVERIFIED marks the rest.
**Reads with:** `development-guidelines-project/plans/proposals/PostQuantumMigration.md` (the "Rules" list, rules 1, 2, 4, 5; the symmetric-key table); `project/plans/proposals/SwiftSecureFileStore.md` (the 1.0.0 file-mechanics design); stack-map gap `seal` (#15), capability `sealed-store`.
**Estimate:** about 2 to 3 agent-days for the package, its Linux and Apple-platform runs, and the four migrations (UNVERIFIED guess; no migration of stored encrypted data has been timed).

## 1. Objective

One reviewed way to encrypt a value or a whole file at rest with a symmetric key, so every package that seals local data does it the same way. The post-quantum proposal fixes the shape: **AES-256-GCM only** (symmetric; the inventory found no public-key encryption of data), a **versioned header carrying an algorithm identifier and a key ID**, **two keys live during rotation**, **each value bound to a context**, and **migration of the existing formats**.

**Master Plan Reference:** stack-map gap #15; post-quantum migration step 7 ("planned packages adopt from birth: sealed store #15").

## 2. Motivation

**Current situation (read from source 2026-12-21).** Four packages seal data with CryptoKit or swift-crypto's `AES.GCM`, each separately:

| Package | Type | What it seals | Format | Context (AAD) | Key custody |
|---|---|---|---|---|---|
| swift-oauth | `EncryptedFileClientStorage` | the whole credential file | `AES.GCM` `combined` (12-byte nonce, ciphertext, 16-byte tag), no header | none | caller supplies a `SymmetricKey` |
| SwiftMCPClient | `EncryptedFileRegistrationStore` (`RegistrationRecordStore.swift`) | the whole registration file | same `combined` | none | **the same key as the swift-oauth file** (`CredentialStoreKey`, one Keychain item) |
| SwiftPushInbox | `AESGCMSealer` (`HistorySealer.swift`), key from `KeychainHistoryKey` | push history | same `combined` | none | Keychain, this device only |
| SwiftIdentity | `SealingKey` | one-time-code keys, per value | `combined` as `[UInt8]` | **the subject, as AAD** | key file or Keychain bytes |

**Pain points, ranked by what can go wrong:**
1. **No header, so no key ID and no rotation.** The post-quantum inventory records "none; no key ID in the sealed form (replacing it orphans everything)" for SwiftIdentity, and "none" for the others.
2. **Same key, no context, two files.** swift-oauth's credential file and SwiftMCPClient's registration file share a key and have no authenticated context. A ciphertext from one file opens as the other and fails only at decode (the code's own comment: "decrypted-but-undecodable means a format change"). Whether that is exploitable depends on the decoders; it is a defence the design lacks, not a demonstrated attack.
3. **Four copies to review.** A pen test should read one.
4. **No algorithm control.** Nothing records which algorithm made a blob, so nothing can refuse a wrong one.
5. **A single key seals everything it ever touches.** Random 96-bit nonces under one long-lived key hit the NIST limit of 2^32 invocations per key in a whole-file store rewritten on every change (Section 4 removes this).

**Drawback of the status quo:** the post-quantum rules cannot be met by any of the four without changing its stored format, and four separate migrations are four chances to lose a user's credentials.

## 3. Proposed Architecture

**A new sibling package, `SwiftSealedStore`.** (Owner, 2026-12-21.) SwiftSecureFileStore stays as it is: the file-mechanics layer with no external dependencies. The new package is above it.

**Package layout:**
- Library product `SwiftSealedStore`, one target, plus a test target.
- Dependencies: `SwiftSecureFileStore` (`from: "1.0.0"`, for locking, atomic replace and permission checks in `SealedFile`) and `swift-crypto` (`from: "5.2.0"`, the post-quantum floor; `import Crypto` is the API, Rule 5: no cryptographic algorithm is implemented in our code). `swift-docc-plugin` for docs.
- **No SwiftKeychain.** It is 0.5.1, so it cannot appear in this package's public API (release train Rule 6) and a dependency on it would stop this package at 0.x. Key custody stays with the consumers (Section 3.1).
- **Platforms: macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, and Linux.** The owner asked for tvOS, watchOS and visionOS. SwiftSecureFileStore declares only macOS 14, iOS 17 and visionOS 1 today, and `SealedFile` needs it everywhere. **Checked 2026-12-21 (step 1 of the work, done):**
  - **Compiles for the tvOS, watchOS and visionOS simulator SDKs** (`xcodebuild build -scheme SwiftSecureFileStore`, no source change): all three `BUILD SUCCEEDED`.
  - **Runs on visionOS:** the full suite, 42 tests, passes on the Apple Vision Pro simulator.
  - **Runs on tvOS and watchOS too (2026-12-22):** the runtimes (tvOS 27.2, watchOS 27.2) were installed but no devices existed; I created two (an Apple TV 4K and an Apple Watch Series 12) and ran `xcodebuild test`: **42 of 42 pass on each**. So the file locking, atomic replace and permission checks have now run on all five Apple platforms and Linux.
  - **Linux (Starscream, Swift 6.4.3): 40 of 40 pass** after one fix. The first run failed one test, `durableSync calls the full-fsync path, and on success does not fall back`: its non-Darwin branch asserted that plain `fsync` was *not* called, but on Linux plain `fsync` is the whole durability promise. The library was right and the test was wrong; it had never been run on Linux. Fixed in `AtomicReplaceTests.swift` (uncommitted).
  - **Consequence:** SwiftSecureFileStore needs a **1.1.0** that adds `.tvOS(.v17)` and `.watchOS(.v10)` to its `platforms`, plus the test fix. Additive; no API change. The platform declaration is what lets a dependent package declare those platforms at all.

**Files (Sources/SwiftSealedStore/):**
- `SealedFormat.swift`: header layout, parse and write (Section 4).
- `SealingKeyRing.swift`: one active key, any number of retired keys, keyed by fingerprint.
- `SealedValue.swift`: `seal` and `open`.
- `SealedFile.swift`: read and write a sealed file through `SecureFileStore.read` and `.replace`.
- `LegacyFormat.swift`: the opt-in reader for the three existing formats that need one (Section 6).
- `SealedStoreError.swift`: a **new error type** (a new case on a public enum breaks callers' exhaustive switches).
- `SwiftSealedStore.docc/` with `SealingGuide.md` (Section 16).

### 3.1 Key custody is not here

Where a key lives is the application's decision (swift-oauth's own documentation says so, and a key beside the file protects nothing). The package takes a `SealingKeyRing` built from `SymmetricKey` values the caller loads. The Keychain-backed sources stay where they are (`CredentialStoreKey` in SwiftMCPClient, `KeychainHistoryKey` in SwiftPushInbox); they hand the package a key.

## 4. API Surface

```swift
/// 16 bytes derived from the key, identifying which key sealed a blob.
/// HMAC-SHA-256(key, "SwiftSealedStore key id v1"), truncated to 16 bytes.
public struct SealingKeyID: Hashable, Sendable, CustomStringConvertible {
    public init(for key: SymmetricKey)          // 256-bit keys only
    public var description: String { get }      // lowercase hex, 32 characters
}

public struct SealingKeyRing: Sendable {
    /// `active` seals; every key (active and retired) can open.
    public init(active: SymmetricKey, retired: [SymmetricKey] = []) throws(SealedStoreError)
    public var activeID: SealingKeyID { get }
    public var retiredIDs: [SealingKeyID] { get }
}

/// An explicit allow-list (post-quantum rule 1): never "whatever the header says".
public struct SealedAlgorithmPolicy: Sendable {
    public static let aes256GCM: SealedAlgorithmPolicy      // the only value in 1.0
}

/// What a sealed blob is for. Authenticated and bound into the derived key, so a blob sealed
/// for one context opens for no other.
public struct SealingContext: Hashable, Sendable {
    /// `namespace`: the owning package, `purpose`: what is sealed. Both are 1...64 characters from
    /// `a-z 0-9 . -` (so `"swift-oauth"`, `"client-storage"`); anything else throws. `subject` is an
    /// optional per-value discriminator (a user or connection), any UTF-8, at most 128 bytes.
    public init(namespace: String, purpose: String, subject: String? = nil) throws(SealedStoreError)
}

public enum SealedValue {
    public static func seal(_ plaintext: Data, context: SealingContext,
                            keys: SealingKeyRing) throws(SealedStoreError) -> Data
    public static func open(_ sealed: Data, context: SealingContext, keys: SealingKeyRing,
                            policy: SealedAlgorithmPolicy = .aes256GCM,
                            legacy: LegacyFormat? = nil) throws(SealedStoreError) -> Opened
    public struct Opened: Sendable {
        public let plaintext: Data
        public let keyID: SealingKeyID
        public let needsResealing: Bool     // opened by a retired key, or in a legacy format
    }
}

public enum SealedFile {
    /// `nil` when there is no file yet. A file that exists but cannot be opened throws.
    public static func read(_ path: String, context: SealingContext, keys: SealingKeyRing,
                            legacy: LegacyFormat? = nil,
                            maxSize: Int = 16 * 1024 * 1024) throws(SealedStoreError) -> SealedValue.Opened?
    public static func write(_ plaintext: Data, to path: String, context: SealingContext,
                             keys: SealingKeyRing) throws(SealedStoreError)
}
```

### 4.1 A derived key for every seal (owner decision)

The ring's key is a **master key**, never used to encrypt directly. Each `seal` draws a fresh 32-byte random salt and derives a one-use encryption key:

`encryptionKey = HKDF-SHA256(ikm: masterKey, salt: salt, info: "SwiftSealedStore v1" ‖ header-through-key-ID ‖ encodedContext, outputByteCount: 32)`

**`encodedContext`** is unambiguous by construction: `0x01`, a 1-byte length and the namespace, a 1-byte length and the purpose, then `0x00` (no subject) or `0x01`, a 1-byte length and the subject. Length-prefixing means `("a", "b:c")` and `("a:b", "c")` can never encode alike, which a concatenated string (`"totp-key:" + subject`) cannot promise.

Consequences:
- **No invocation limit.** The NIST 2^32 bound for random 96-bit nonces applies per encryption key; each derived key is used once, so the bound never binds, however often a file is rewritten and however long the master key lives. This closes pain point 5 and removes the "rotate before 2^32" advice.
- **Context is bound twice:** into the derived key (a blob for another context cannot even derive the right key) and into the AAD.
- A master key that leaks one derived key does not expose the master.
- Cost: one HKDF per seal or open (microseconds) and 32 more bytes per blob.
- The 12-byte nonce is still random and still written, so the blob stays a standard AES-GCM construction that any independent implementation can open given the derived key.

### 4.2 Wire format, version 1

All integers big-endian. **Fixed header of 66 bytes**, then ciphertext, then the 16-byte tag. Overhead per blob is 82 bytes.

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `SEAL` (`53 45 41 4C`) |
| 4 | 1 | format version `0x01` |
| 5 | 1 | algorithm `0x01` = AES-256-GCM (`0x00` and unknown values refused) |
| 6 | 16 | key ID (the fingerprint of the master key that was active) |
| 22 | 32 | salt |
| 54 | 12 | nonce |
| 66 | n | ciphertext |
| 66+n | 16 | tag |

**Authenticated data** = header bytes 0 through 65, followed by `encodedContext` (Section 4.1). The context is not stored; a mismatch is indistinguishable from a wrong key and is reported as one `authenticationFailed`. A header edit (algorithm, key ID, salt, nonce, version) changes either the derived key or the AAD, so it fails the open.

**Key ID as a fingerprint (owner decision).** The ID is derived, so two different keys cannot share one and a ring built from the wrong key is detected at construction (a duplicate fingerprint is refused). It is derived with HMAC under a fixed label, not by hashing the key bare, so it cannot double as a key-confirmation oracle for other uses of the same key. **Keys must be random 256-bit values, not derived from a password:** a fingerprint in the clear would let an attacker with the file test a guessed low-entropy key offline (the GCM tag already allows that test, so this is no new weakness, but the guide says it).

## 5. MCP Schema

N/A. A Swift library with no tool surface; secrets must not pass through an AI tool call.

## 6. Migration of the existing formats

Each existing format is `AES.GCM.combined` with no header. A legacy blob is recognised by **not** starting with the magic and **only when the caller passes `legacy:`**. Opening a legacy blob is opt-in per call, returns `needsResealing = true`, and the caller writes back in format 1. No automatic downgrade: when a store's legacy window has closed, a legacy blob is `unsupportedFormat`. `LegacyFormat.combinedAESGCM(authenticating: Data?)` carries what the old reader did. A legacy blob whose first four bytes are `SEAL` (probability 2^-32 for a random nonce) is tried as format 1 first and as legacy if that fails and `legacy:` was passed.

| # | Consumer | Change | Context | Legacy path |
|---|---|---|---|---|
| 1 | swift-oauth `EncryptedFileClientStorage` | write format 1; public `init(url:key:)` kept (the `SymmetricKey` becomes the master key); a key-ring initializer added | `(swift-oauth, client-storage)` | yes: `.combinedAESGCM(authenticating: nil)` |
| 2 | SwiftMCPClient `EncryptedFileRegistrationStore` | same, with the key still from `CredentialStoreKey` | `(swiftmcpclient, registration-store)` (differs from #1, which fixes pain point 2 on the next write) | yes |
| 3 | SwiftPushInbox `AESGCMSealer` | a new conformance behind the existing `HistorySealer` seam; `PlainSealer` for a phone is untouched | `(swiftpushinbox, history)` | yes (the Mac history file) |
| 4 | SwiftIdentity `SealingKey` | seal per value; context `(swiftidentity, totp-key, subject)` | the subject, now a typed field | **none**: the owner confirmed no deployed sealed blobs, so this is a replacement |

**Order:** #3 first (lowest stakes, proves the path on a real consumer), then #4 (no data at risk), then #1 and #2 in one coordinated window (they share a key and a Keychain item, and their contexts diverge at once). **Each is a release of its own package with its own change; this proposal does not perform them.** For #4 a check is needed that changing `SealingKey`'s sealed form is not a breaking change to SwiftIdentity's public API (UNVERIFIED; its `SealingKey` is public).

**Real consumer for SwiftSealedStore's 1.0 (Rule 5):** the first migration that ships, most likely #3 (SwiftPushInbox) or #1 (swift-oauth). The package stays 0.x until one of them resolves the tag from a clean resolve and passes its own tests.

## 7. Source & API Compatibility

- **SwiftSecureFileStore is unchanged** unless Section 3's platform check shows tvOS or watchOS needs fixes; then it gets an additive 1.1.0 (new platform declarations, no API change).
- SwiftSealedStore is a new package: no existing callers. Consumers adopt one at a time, each additively (a new initializer next to the old).
- Rule 6: no 0.x type in the public API; `SymmetricKey` is swift-crypto's (5.x).
- Pre-1.0 until the first real consumer passes; then 1.0 under the release train's gates.

## 8. Backend Abstraction

N/A. One AES-GCM pass and one HKDF per operation at the sizes involved; swift-crypto is the only backend, on every platform (CryptoKit-backed on Apple platforms).

## 9. Dependencies

**Internal:** SwiftSecureFileStore 1.x. **External:** `swift-crypto` `from: "5.2.0"` (owner-accepted 2026-12-21), `swift-docc-plugin`. UNVERIFIED: that swift-crypto 5.2.0 builds on tvOS and watchOS with Swift 6.2 manifests (it supports them to my knowledge; confirm in step 1).

## 10. Test Strategy

**Reference truth (independent of our code):**
1. **NIST AES-GCM known-answer vectors** (SP 800-38D / the McGrew and Viega specification test cases with 256-bit keys and AAD): the sealing step, given a fixed derived key and nonce through an internal test seam, must reproduce the published ciphertext and tag. Values are copied from the published vectors into fixtures with the source recorded, not written from memory.
2. **HKDF-SHA256 test vectors from RFC 5869** for the derivation step.
3. **A cross-implementation fixture:** Python's `cryptography` package (`HKDF`, `AESGCM`) produces format-1 blobs with this proposal's header, salt, info and AAD layout; the package must open them, and the package's blobs must open in Python. This is what catches a layout or AAD bug that a self-consistent round trip cannot.
4. **Legacy fixtures:** a blob from each of the three legacy implementations (run the real code at the commit before migration, record the bytes), opened through `LegacyFormat` and resealed.

**Validation trace (required).** Master key 32 bytes `00 01 02 ... 1F`, context `(namespace "test", purpose "ctx", no subject)`, plaintext `"hello"`, salt 32 bytes `C0...DF`, nonce 12 bytes `A0...AB`. Expected: header `53 45 41 4C 01 01`, then the key ID (HMAC-SHA-256 of that key under the label, first 16 bytes), the salt and nonce, then the ciphertext and tag. **The key ID, derived key, ciphertext and tag are computed once with the independent Python implementation and recorded in the fixture together with the script that produced them; they are not written into this proposal because they would be invented.** The test asserts the whole blob byte for byte.

**Categories:**
- **Golden path:** round trip at 0 bytes, 1 byte, 1 MiB; the 16 MiB cap; a context with an empty, over-64-character or out-of-charset namespace or purpose, or a subject over 128 bytes, refused at construction; `encodedContext` golden bytes for four contexts, and the ambiguity pair `("a", "b:c")` versus `("a:b", "c")` encoding differently.
- **Tampering:** flip each byte of the header, salt, nonce, ciphertext and tag; each must throw and never return plaintext. Truncation at every offset.
- **Context binding:** a blob for context A refuses context B; **a blob from #1's file refuses to open as #2's** (pain point 2 as a test).
- **Key ring:** open with a retired key (`needsResealing == true`); unknown key ID; swapping the header's key ID fails; a non-256-bit key refused; a ring with a duplicate key refused.
- **Derived-key property:** 100,000 seals of one plaintext give 100,000 distinct salts and distinct ciphertexts (a sanity check, not a proof); two seals never share a derived key.
- **Algorithm policy:** algorithm `0x00` and `0x02` refused; a header claiming an algorithm the policy does not list is refused.
- **Legacy:** each fixture; refused when `legacy:` is nil; the `SEAL`-prefixed collision case.
- **Files:** atomic replace through `SecureFileStore`; a 0o644 file refused by the existing permission check; two writers under the lock; a file that does not exist reads as `nil`, one that is corrupt throws.
- **Platforms:** macOS, iOS, tvOS, watchOS and visionOS simulators build and run the suite; Linux on Starscream (release train item 20; `~/starscream-env.sh` was missing on this Mac on 2026-12-18, verify the procedure).
- **No secret in the record:** a planted-secret test: no plaintext, master key, derived key or salt in any diagnostic event or error description.

## 11. Architecture Decision Review

- [ ] New package: its ADR log starts with this decision: **"Sealing is its own package above SwiftSecureFileStore, not part of it."**
- [ ] ADR: **"One derived key per seal (HKDF with a stored salt); the ring's keys are master keys."**
- [ ] ADR: **"Key IDs are fingerprints."**
- Supersedes nothing in SwiftSecureFileStore (its "no external dependencies" statement stays true). Implements post-quantum rules 1, 2 and 4.

## 12. Adversarial Review

**Strongest case for a different approach.** *Do less: fix the four in place.* Add a context to the three whole-file stores and a version byte, and stop. Pain point 2 (the swap) is closed by two lines of AAD per package, with no new package, dependency or format. The critic's view: a new package with a derived-key scheme is a lot of cryptographic design for three small file stores. Our counter is that the post-quantum rules (key ID, rotation, two live keys) need a shared format anyway, and doing them four times is worse; but the case for the minimal fix is real, which is why Alternative 1 stays on the page.

**Where this design is most likely wrong.**
1. *The derived-key scheme is custom composition.* HKDF-SHA256 from a master key with a stored random salt, then AES-256-GCM, is a standard pattern (it is the shape of several well-known file-encryption designs), but the exact `info` layout is ours, and "no algorithm is implemented in our code" does not mean "no protocol is designed in our code". Mitigation: the cross-implementation test (Section 10.3) and an independent review of the `info` and AAD layout before 1.0. This is the part most worth a second reader.
2. *Context choice is still the caller's.* The type rejects empty, over-long and malformed contexts and makes the encoding unambiguous, but two packages that pick the same `(namespace, purpose)` recreate pain point 2, and no type can stop that. Mitigation: the namespace is the owning package's name by convention, and each migration's test asserts its own context differs from every other consumer's.
3. *A fingerprint in the clear* identifies which key a file uses and confirms a guessed key to an attacker with the file. Sound for random 256-bit keys; wrong if a caller derives a key from a password. The guide forbids it, but the API accepts any 256-bit `SymmetricKey`.
4. *Retired keys never expire.* A compromised retired key still opens old blobs. The ring does not force deletion, and there is no removal date. (A future direction.)
5. *tvOS and watchOS are untested for SwiftSecureFileStore* (Section 3). If its locking does not build there, the sealed store's reach on those platforms depends on a change to a package outside this proposal.

**What an experienced critic would say.** "You designed a key-derivation protocol for credential files that nobody has attacked in a decade; use the file as-is plus a context and stop." Response: the owner asked for the per-file key knowing the format would change; the protocol is two standard primitives composed in the standard way, with independent vectors and a second-implementation check, and an independent review is a gate before 1.0.

## 13. Alternatives Considered

**Alternative 1: Fix the four in place (a context and a version byte each).** Advantage: no new package, smallest change. Disadvantage: four formats, no shared key ring, no single review target, post-quantum key-ID rule implemented four times. Rejected as the end state; kept as the fallback if the owner declines the package.

**Alternative 2: Add it to SwiftSecureFileStore as a second product.** Advantage: one fewer package. Disadvantage: SwiftPM resolves swift-crypto for every consumer of the package whichever product they import, ending the file layer's zero-dependency property. **Rejected by the owner, 2026-12-21: a sibling package.**

**Alternative 3: ChaCha20-Poly1305.** Advantage: constant-time without AES hardware. Disadvantage: the post-quantum proposal fixes AES-256-GCM, every target platform has AES hardware, and two algorithms double the review surface. The algorithm byte leaves room.

**Alternative 4: Use the Keychain for the values themselves.** Advantage: no custom format. Disadvantage: an item per credential, a growing prompt surface (swift-oauth's docs reject it), and nothing for Linux or files. Rejected.

**Alternative 5: Random nonces under the master key, no derivation (revision 1).** Advantage: a shorter header and no KDF. Disadvantage: the 2^32 invocation limit applies to the master key. Rejected by the owner for the derived key.

## 14. Future Directions

- A second algorithm selectable by the algorithm byte, or AES-GCM-SIV if swift-crypto offers it.
- A key-removal date on retired keys, and a ring that warns on an expired one.
- A key-recovery companion (gap #16) that wraps the ring.
- A conformance suite other packages run against their own stores.

## 15. Open Questions

**Answered by the owner, 2026-12-21:**
1. Placement: **a sibling package**, `SwiftSealedStore`.
2. Key ID: **a fingerprint**.
3. Per-file key: **build it now** (Section 4.1).
4. swift-crypto: **accepted**.
5. Is any SwiftIdentity sealed blob deployed? **No, not yet** (read from the owner's reply "no, not yet, unfortunately"; confirm). Migration #4 drops its legacy path.
7. tvOS and watchOS (and visionOS): **in scope**.

**Answered 2026-12-22:**
6. Migration timing: **after SwiftSealedStore ships, each when its package is next released** (order in Section 6).
8. Context convention: **typed now** (`SealingContext`).
9. Package name: **`SwiftSealedStore`**.
10. Independent review: **both**: a separate agent before 0.1.0, and a reviewer with cryptographic experience before 1.0.
11. SwiftSecureFileStore 1.1.0: **run the suite on the simulators first** (done 2026-12-22: tvOS and watchOS both 42 of 42, Section 3). Whether to release it now is the one thing left to confirm.

**Still open:** only the release of SwiftSecureFileStore 1.1.0 (platform declarations and the Linux test fix), now that its suites have passed on tvOS, watchOS and visionOS.

## 16. Documentation Strategy

**Documentation Type:** Narrative Article Required.
- Combines 3+ APIs? Yes (key ring, `SealedValue`, `SealedFile`, `LegacyFormat`).
- Explanation requires 50+ lines? Yes (the wire format, derivation, context binding, rotation, migration).
- Needs theory? Yes (why a context, why a derived key, why a fingerprint).
**Article:** `SealingGuide.md` (matches no Swift symbol). README states platforms and that keys must be random; CHANGELOG, master plan and the stack map (`sealed-store` provided here) are reconciled in the same release.

## Order of work, once approved

1. Build SwiftSecureFileStore for tvOS and watchOS (simulators) and Linux; report (Section 3).
2. Scaffold SwiftSealedStore with the development guidelines; commit this proposal in.
3. Red tests from the fixtures (Section 10), then green: format, key ring, `SealedValue`, `SealedFile`, `LegacyFormat`.
4. Independent review of the format and derivation; Linux and the five Apple platforms; gate 0/0.
5. Tag 0.1.0; migrate #3 (SwiftPushInbox) against it; on its clean-resolve pass, 1.0.0.
6. Migrations #4, then #1 and #2 together, each in its own package.

## Review checklist

- [ ] Module placement: sibling package (owner-decided)
- [ ] ADRs drafted (Section 11)
- [ ] Reference truth fixtures with sources (NIST, RFC 5869, Python oracle)
- [ ] Independent review of the derivation and AAD layout
- [ ] tvOS and watchOS build of SwiftSecureFileStore confirmed
- [ ] Linux run on Starscream
- [ ] Gate 0 errors and 0 warnings, no suppressions
- [ ] Owner approval, then move to `upcoming/`
