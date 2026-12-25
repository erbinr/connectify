// swift-tools-version: 6.0
import PackageDescription

// Everything that is not a screen: the API, the encryption and the live connection.
// It also builds on Linux, where swift-crypto stands in for CryptoKit, so its tests run without a Mac.
let package = Package(
    name: "ConnectifyCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "ConnectifyCore", targets: ["ConnectifyCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
    ],
    targets: [
        .target(
            name: "ConnectifyCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "Sources/ConnectifyCore"
        ),
        .testTarget(
            name: "ConnectifyCoreTests",
            dependencies: ["ConnectifyCore"],
            path: "Tests/ConnectifyCoreTests",
            resources: [
                .copy("Fixtures"),
            ]
        ),
    ]
)
