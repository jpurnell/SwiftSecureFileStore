import Foundation

/// Mimics FleetWatch's `StateFiles`: two small, independent JSON files, each written by exactly
/// one caller — not the "genuine two-writer contention" an earlier draft of the design proposal
/// assumed (section 2's correction). This fixture exercises `replace`/`read` on two single-writer
/// files; it does not exercise `FileStoreLock`, because `StateFiles` has none to migrate onto one.
enum StateFileShapedFixtures {
    static let name = "state-file-shaped"

    static func ticket() -> Data {
        Data(#"{"code":"abc123","server":"https://example.com"}"#.utf8)
    }

    static func state() -> Data {
        Data(#"{"phase":"enrolled"}"#.utf8)
    }
}
