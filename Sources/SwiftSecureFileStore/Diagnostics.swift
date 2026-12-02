import Foundation
#if canImport(os)
import os
#endif

/// A minimal, zero-dependency diagnostic facility for this package's own catch blocks — `os.Logger`
/// on platforms that have it, a plain line on standard error otherwise, behind one call-site shape
/// so neither platform needs special-casing at the call site.
///
/// Every call names a fixed, non-interpolated message plus the error that was caught — never a
/// path's contents — so there is nothing caller-supplied for a privacy annotation to cover: the
/// only value ever logged is `error`'s own description, always `.public`, matching
/// ``FileStoreError``'s own rule that a case names a path but never what is in it.
struct FileStoreDiagnosticLogger {
    #if canImport(os)
    private let underlying = Logger(subsystem: "SwiftSecureFileStore", category: "FileStore")
    #endif

    /// Logs a recovered-from or remapped error. Call this from every catch block that does not
    /// rethrow the exact error it caught.
    func warning(_ message: String, error: Error) {
        #if canImport(os)
        underlying.warning("\(message, privacy: .public): \(String(describing: error), privacy: .public)")
        #else
        FileHandle.standardError.write(Data((message + ": " + String(describing: error) + "\n").utf8))
        #endif
    }
}

enum Diagnostics {
    static let logger = FileStoreDiagnosticLogger()
}
