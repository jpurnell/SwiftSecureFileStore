import Foundation

/// Mimics `SecureIdentityFiles`' own usage: a flat, line-oriented verifiers file.
enum IdentityShapedFixtures {
    static let name = "identity-shaped"

    static func sample() -> Data {
        Data("verifier-record-1\nverifier-record-2\n".utf8)
    }
}
