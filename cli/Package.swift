// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "cch",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "cch", targets: ["cch"])],
    dependencies: [.package(name: "cchouse", path: "../app")],
    targets: [
        .target(name: "CCHCLI", dependencies: [.product(name: "CCHCore", package: "cchouse")]),
        .executableTarget(name: "cch", dependencies: ["CCHCLI"]),
        .testTarget(name: "CCHCLITests", dependencies: ["CCHCLI", .product(name: "CCHCore", package: "cchouse")]),
    ]
)
