// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YeetKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "YeetKit", targets: ["YeetKit"])],
    dependencies: [.package(path: "../GenericAI")],
    targets: [
        .target(name: "YeetKit", dependencies: [.product(name: "GenericAI", package: "GenericAI")]),
        .testTarget(name: "YeetKitTests", dependencies: ["YeetKit"]),
    ]
)
