import Foundation

/// Mimics `FileMembershipStore`'s own usage: a versioned JSON array, with an advisory lock
/// sibling covering the data file.
enum MembershipShapedFixtures {
    static let name = "membership-shaped"

    static func sample() -> Data {
        Data(#"{"version":1,"memberships":[{"subject":"alice","role":"cms:editor","scope":"cms:news"}]}"#.utf8)
    }
}
