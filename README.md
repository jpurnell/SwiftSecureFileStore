# SwiftSecureFileStore

Low-level, domain-free file-storage mechanics (cross-process lock, atomic whole-file
replace, strict ownership/permission checks) shared by every secure local file store in
the portfolio, instead of each one reimplementing it independently.

**Status:** Design proposal stage. See `project/plans/proposals/SwiftSecureFileStore.md`.
Nothing is built yet, and no existing consumer (`SwiftIdentity`'s `SecureIdentityFiles`,
`SwiftAccessKit`'s `FileSupport`/`FileLock`, `SwiftMCPServer`'s `APIKeyStore`) is migrated
by this package — see the proposal's Phase A / Phase B split.
