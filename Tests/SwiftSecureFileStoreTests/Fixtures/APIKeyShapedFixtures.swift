import Foundation

/// Mimics `KeyFileImporter`'s one-time import *input*: a key file plus a separate usage sidecar
/// — not `APIKeyStore`'s steady state, which moved to a SQLite database in SwiftMCPServer 8.0.0
/// and is out of this package's scope (design proposal, section 2's fourth-revision correction).
enum APIKeyShapedFixtures {
    static let name = "api-key-shaped (KeyFileImporter's one-time import input)"

    static func keys() -> Data {
        Data(#"{"keys":[{"digest":"ab12cd34","name":"door-issued","created":"2026-01-01T00:00:00Z"}]}"#.utf8)
    }

    static func usageSidecar() -> Data {
        Data(#"{"ab12cd34":"2026-01-02T00:00:00Z"}"#.utf8)
    }
}
