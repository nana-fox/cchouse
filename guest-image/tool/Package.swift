// swift-tools-version:5.9
import PackageDescription

// Image-builder / soak helper. Not part of cchouse.app: the provisioning NAT NIC lives only here.
let package = Package(
    name: "cchimg",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "cchimg", linkerSettings: [.linkedFramework("Virtualization")]),
        .testTarget(name: "cchimgTests", dependencies: ["cchimg"])
    ]
)
