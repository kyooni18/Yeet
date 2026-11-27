// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YeetCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "YeetCore", targets: ["YeetCore"]),
        .library(name: "YeetService", targets: ["YeetService"]),
    ],
    dependencies: [
        .package(path: "../GenericAI"),
        // CryptoKit is Apple-only; swift-crypto supplies the same SHA-256 API on Linux and Windows.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
    ],
    targets: [
        .target(name: "YeetCore", dependencies: [
            .product(name: "GenericAI", package: "GenericAI"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows])),
        ]),
        // The service layer turns CLI words into core calls and formats the results. It holds no harness rules.
        .target(name: "YeetService", dependencies: ["YeetCore"]),
        .testTarget(name: "YeetCoreTests", dependencies: ["YeetCore"]),
        .testTarget(name: "YeetServiceTests", dependencies: ["YeetService", "YeetCore"]),
    ]
)
