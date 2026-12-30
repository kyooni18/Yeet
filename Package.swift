// swift-tools-version: 6.0
import Foundation
import PackageDescription

// GenericAI and Tessera are Git submodules. A clone without submodules, and GitHub's source archives, leave their folders empty.
for submodule in ["GenericAI", "Tessera"] {
    guard FileManager.default.fileExists(atPath: Context.packageDirectory + "/third_party/\(submodule)/Package.swift") else {
        fatalError("third_party/\(submodule) is empty. Run `git submodule update --init` in the Yeet checkout. "
            + "GitHub's source archives leave submodules out, so build from a Git clone.")
    }
}

// PDCursesMod has one terminal backend per platform: the VT backend for macOS and Linux, the console backend for Windows.
// The manifest is evaluated on the host, which is the target for native builds.
#if os(Windows)
let cursesBackend = "wincon"
#else
let cursesBackend = "vt"
#endif

// Yeet Remote (`yeet remote`: HTTP + WebSocket server, swift-nio) is built in by default.
// `YEET_WITHOUT_REMOTE=1 swift build` leaves it out; `yeet gateway` and the CLI are unaffected.
let withRemote = Context.environment["YEET_WITHOUT_REMOTE"].map { $0.isEmpty || $0 == "0" } ?? true

let package = Package(
    name: "YeetCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "YeetCore", targets: ["YeetCore"]),
        .library(name: "YeetService", targets: ["YeetService"]),
        // One `yeet` binary: the TUI with no arguments, `remote`, `gateway`, and the CLI subcommands otherwise.
        .executable(name: "yeet", targets: ["YeetTUI"]),
    ],
    dependencies: [
        // The provider layer, a Git submodule pinned to one commit.
        .package(path: "third_party/GenericAI"),
        // The generic terminal layer and screen kit, a Git submodule pinned to one commit.
        .package(path: "third_party/Tessera"),
        // CryptoKit is Apple-only; swift-crypto supplies the same SHA-256 API on Linux and Windows.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        // Newer swift-collections needs experimental compiler features this toolchain lacks.
        .package(url: "https://github.com/apple/swift-collections.git", "1.1.0"..<"1.3.0"),
    ],
    targets: [
        // The system SQLite library backs the memory store. Windows has no system SQLite here, so the store fails closed.
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        // The vendored C terminal library under the Swift TUI. Only the core and the chosen backend are compiled. The
        // backend's `#include`s of `common/` pull in those files, so `common/` is not a separate source list.
        .target(
            name: "CPDCurses",
            path: "Sources/CPDCurses",
            exclude: ["README.md"],
            sources: ["pdcurses", cursesBackend],
            cSettings: [
                .headerSearchPath("."),
                .define("PDC_WIDE"),
                .define("PDC_FORCE_UTF8"),
                // The Apple SDK's Darwin module exports the system curses prototypes, which clash with PDCurses's own
                // definitions (`wgetch`, `mvwgetch`) once a file imports a time header. Clang modules are off here.
                // `-Wno-shorten-64-to-32` silences one upstream `long`→`int` assignment in `getch.c`; the vendored source
                // is kept unmodified.
                .unsafeFlags(["-fno-modules", "-Wno-shorten-64-to-32"], .when(platforms: [.macOS, .iOS])),
            ]
        ),
        // The C surface the Swift TUI calls. It is a separate target so Swift never imports the PDCurses headers, whose
        // names clash with the Apple SDK's curses (see CPDCurses).
        .target(
            name: "CYeetTUI",
            dependencies: ["CPDCurses"],
            path: "Sources/CYeetTUI",
            cSettings: [
                .define("PDC_WIDE"),
                .define("PDC_FORCE_UTF8"),
                // Clang modules are off on Apple for the same reason as in CPDCurses: this file includes <pdcurses.h>.
                .unsafeFlags(["-fno-modules"], .when(platforms: [.macOS, .iOS])),
            ]
        ),
        // The pure-Swift terminal layer: raw mode, input parsing (kitty keys, SGR mouse, bracketed paste), and a diffing
        // renderer with truecolor and synchronized output.
        // The screens' state and lines, free of terminal calls so they can be tested.
        .target(name: "YeetTUIScreens", dependencies: ["YeetCore", .product(name: "Tessera", package: "Tessera"), .product(name: "TesseraTerminal", package: "Tessera")]),
        .executableTarget(
            name: "YeetTUI",
            dependencies: ["CYeetTUI", .product(name: "TesseraTerminal", package: "Tessera"), .product(name: "Tessera", package: "Tessera"), "YeetTUIScreens", "YeetCore", "YeetService", "YeetGateway", .product(name: "GenericAI", package: "GenericAI")]
                + (withRemote ? ["YeetRemote"] : []),
            swiftSettings: withRemote ? [.define("YEET_REMOTE")] : []
        ),
        .target(name: "YeetCore", dependencies: [
            .product(name: "GenericAI", package: "GenericAI"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows])),
            .target(name: "CSQLite", condition: .when(platforms: [.macOS, .iOS, .linux])),
        ]),
        // The service layer turns CLI words into core calls and formats the results. It holds no harness rules.
        .target(name: "YeetService", dependencies: ["YeetCore", .product(name: "GenericAI", package: "GenericAI")]),
        // The `yeet` command line for the subcommands ported so far; the Rust `yeet` binary is the parity oracle.
        // The Remote semantic protocol (docs/REMOTE_PROTOCOL.md in Rust Yeet) and the UI projections the Web and Native
        // clients render, over the Swift harness.
        .target(name: "YeetGateway", dependencies: ["YeetCore", "YeetService", .product(name: "GenericAI", package: "GenericAI")]),
        // Yeet Remote: HTTP + WebSocket server with access-key and passkey auth.
        .target(name: "YeetRemote", dependencies: [
            "YeetGateway", "YeetCore", "YeetService", .product(name: "GenericAI", package: "GenericAI"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows])),
            .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"), .product(name: "NIOWebSocket", package: "swift-nio"),
        ]),
        .testTarget(name: "YeetGatewayTests", dependencies: ["YeetGateway", "YeetCore", .product(name: "GenericAI", package: "GenericAI")],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "YeetCoreTests", dependencies: ["YeetCore"]),
        .testTarget(name: "YeetRemoteTests", dependencies: [
            "YeetRemote", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows])),
        ]),
        .testTarget(name: "YeetServiceTests", dependencies: ["YeetService", "YeetCore"]),
        .testTarget(name: "YeetTUIScreensTests", dependencies: ["YeetTUIScreens", "YeetCore"]),
    ]
)
