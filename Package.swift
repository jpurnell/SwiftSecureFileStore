// swift-tools-version: 6.2
// legibility:description: The file-mechanics layer every secure store in this portfolio needs, written once.
//
// 6.2, not the local toolchain's default, for the reason SwiftIdentity and SwiftAccessKit record:
// a tools-version above a consumer's compiler is a resolution failure on the machine that matters.

import PackageDescription

let package = Package(
    name: "SwiftSecureFileStore",
    // macOS 14 for the first consumers (server/agent-side). iOS 17 and visionOS 1 added for
    // Phase B's SwiftIdentity migration, matching SwiftIdentity's own floor — its SecureIdentityFiles
    // ships inside the one target SwiftIdentity builds for all three platforms, sandboxed or not.
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "SwiftSecureFileStore",
            targets: ["SwiftSecureFileStore"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.4.3"),
    ],
    targets: [
        // No dependencies of its own, internal or external beyond Foundation/Darwin/Glibc — this
        // is the lowest layer in the portfolio; nothing is beneath it (proposal, section 10).
        .target(
            name: "SwiftSecureFileStore"
        ),
        .testTarget(
            name: "SwiftSecureFileStoreTests",
            dependencies: ["SwiftSecureFileStore"]
        ),
    ]
)
