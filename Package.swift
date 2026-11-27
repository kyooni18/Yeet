// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YeetCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "YeetCore", targets: ["YeetCore"])],
    dependencies: [.package(path: "../GenericAI")],
    targets: [
        .target(name: "YeetCore", dependencies: [.product(name: "GenericAI", package: "GenericAI")]),
        .testTarget(name: "YeetCoreTests", dependencies: ["YeetCore"]),
    ]
)
