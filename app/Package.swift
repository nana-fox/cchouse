// swift-tools-version:5.9
import Foundation
import PackageDescription

// libcch_gateway.a: the official Rust build, `../rust/target/release` (cargo build --release in rust/).
// Override with CCH_GATEWAY_LIB_DIR (absolute, or relative to app/). There is no silent fallback:
// a missing library or a header that differs from rust/cch-gateway/include/cch_gateway.h stops here.
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let gatewayLibDir = ProcessInfo.processInfo.environment["CCH_GATEWAY_LIB_DIR"]
    .map { $0.hasPrefix("/") ? $0 : packageDir + "/" + $0 }
    ?? packageDir + "/../rust/target/release"

let fm = FileManager.default
guard fm.fileExists(atPath: gatewayLibDir + "/libcch_gateway.a") else {
    fatalError("cchouse: missing \(gatewayLibDir)/libcch_gateway.a — run `cargo build --release` in rust/ or set CCH_GATEWAY_LIB_DIR")
}
let vendoredHeader = packageDir + "/Sources/CCHGatewayC/include/cch_gateway.h"
let crateHeader = packageDir + "/../rust/cch-gateway/include/cch_gateway.h"
if fm.fileExists(atPath: crateHeader), !fm.contentsEqual(atPath: crateHeader, andPath: vendoredHeader) {
    fatalError("cchouse: Sources/CCHGatewayC/include/cch_gateway.h differs from rust/cch-gateway/include/cch_gateway.h — re-vendor it")
}

let package = Package(
    name: "cchouse",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CCHCore", targets: ["CCHCore"]),
        .executable(name: "cchouse", targets: ["cchouse"]),
    ],
    dependencies: [
        // Exact: 1.99.x is the 2.0 preview line. 1.99.5 builds with Swift 6.2 / Xcode 26 (upstream #876; 1.99.4 did not, issue #2).
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.5"),
        // Streaming decoder for the pinned Claude Code binary.
        .package(url: "https://github.com/facebook/zstd", exact: "1.5.7"),
        // In-app updater framework; linked only into the cchouse executable target.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        // Pure logic shared with cli/: paths, config codecs, wire protocols, policies.
        .target(name: "CCHCore"),
        .target(
            name: "CCHGatewayC",
            linkerSettings: [
                .unsafeFlags(["-L", gatewayLibDir]),
                .linkedLibrary("cch_gateway"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(name: "CCHGateway", dependencies: ["CCHGatewayC"]),
        .target(
            name: "CCHouseKit",
            dependencies: ["CCHCore", "CCHGateway", .product(name: "SwiftTerm", package: "SwiftTerm"),
                           .product(name: "libzstd", package: "zstd")],
            linkerSettings: [.linkedFramework("Virtualization")]
        ),
        .executableTarget(
            name: "cchouse",
            dependencies: ["CCHouseKit", .product(name: "Sparkle", package: "Sparkle")]
        ),
        .testTarget(name: "CCHCoreTests", dependencies: ["CCHCore"]),
        .testTarget(name: "CCHGatewayTests", dependencies: ["CCHGateway"]),
        .testTarget(name: "CCHouseKitTests", dependencies: ["CCHouseKit", "CCHCore", .product(name: "libzstd", package: "zstd")]),
    ]
)
