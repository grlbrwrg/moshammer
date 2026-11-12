// swift-tools-version: 6.2

import PackageDescription

// One package for the whole app (ADR 0003).
// - `MoshammerApp` is the iOS app. xtool packs the single automatic library
//   product named in `xtool.yml` into an .app bundle. Its sources are wrapped in
//   `#if canImport(UIKit)` so that `swift build` / `swift test` work on Linux.
// - Every other target must build and test on Linux and must not import UIKit,
//   SwiftUI, Speech, CoreText or Security.
// No `platforms` entry is needed for Linux; `.iOS(.v26)` sets the deployment target
// xtool writes into Info.plist (`MinimumOSVersion`).
// libghostty-vt static archives are fetched/built by Scripts/fetch-ghostty-vt.sh
// (docs/ghostty-vt.md). The absolute path is required: xtool builds through a
// wrapper package, so the cwd is not the package root.
let ghosttyVT = "\(Context.packageDirectory)/Vendor/ghostty-vt"

let package = Package(
    name: "Moshammer",
    platforms: [
        .iOS(.v26),
    ],
    products: [
        // xtool requires the app to be exactly this automatic-type library product.
        .library(name: "MoshammerApp", targets: ["MoshammerApp"]),
    ],
    dependencies: [
        // ADR 0004
        .package(url: "https://github.com/mattt/swift-toml.git", exact: "2.1.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        // ADR 0005: apple/swift-nio-ssh 0.15.1, vendored with a small patch (external signer, keepalive).
        .package(path: "Vendor/swift-nio-ssh"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.100.0"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
    ],
    targets: [
        .target(
            name: "MoshammerApp",
            dependencies: [
                "TerminalCore",
                "Transport",
                "MoshKit",
                "MoshammerConfig",
                "KeyStore",
                "SessionKit",
            ]
        ),

        // Platform-independent glue between an engine, a transport, the key store and the
        // config (session pump, connection state, known-hosts file, profile → connection
        // mapping, app lock rules). Linux-testable.
        // MoshKit: the Mosh session transport (resume, SSH fallback, snapshot store; ADR 0011).
        .target(
            name: "SessionKit",
            dependencies: [
                "TerminalCore", "Transport", "MoshKit", "KeyStore", "MoshammerConfig",
                // SHA-256 of config files (config backup and host sync, ADR 0017).
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),

        .target(
            name: "CGhosttyVT",
            linkerSettings: [
                .unsafeFlags(["-L\(ghosttyVT)/linux-x86_64"], .when(platforms: [.linux])),
                .unsafeFlags(["-L\(ghosttyVT)/ios-arm64"], .when(platforms: [.iOS])),
                .linkedLibrary("ghostty-vt", .when(platforms: [.linux, .iOS])),
            ]
        ),
        .target(name: "TerminalCore", dependencies: ["CGhosttyVT"]),
        .target(
            name: "Transport",
            dependencies: [
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                // Network.framework sockets on Apple platforms only (ADR 0005).
                .product(
                    name: "NIOTransportServices",
                    package: "swift-nio-transport-services",
                    condition: .when(platforms: [.iOS, .macOS])
                ),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .target(
            name: "MoshKit",
            dependencies: [
                // TerminalTransport, and SSH exec for the mosh-server bootstrap.
                "Transport",
                // Raw AES block function for our AES-OCB3 (ADR 0002).
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                // UDP socket (BSD sockets on every platform).
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .target(name: "MoshammerConfig", dependencies: [.product(name: "TOML", package: "swift-toml")]),
        .target(
            name: "KeyStore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ]
        ),

        .testTarget(name: "CGhosttyVTTests", dependencies: ["CGhosttyVT"]),
        .testTarget(name: "TerminalCoreTests", dependencies: ["TerminalCore"]),
        .testTarget(
            name: "TransportTests",
            dependencies: ["Transport", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "MoshKitTests",
            dependencies: [
                "MoshKit",
                "Transport",
                // Signing with the committed test key (SSH bootstrap in the interop tests).
                .product(name: "Crypto", package: "swift-crypto"),
                // The lossy UDP relay of the interop tests.
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .testTarget(name: "MoshammerConfigTests", dependencies: ["MoshammerConfig"], exclude: ["Fixtures"]),
        .testTarget(name: "KeyStoreTests", dependencies: ["KeyStore"]),
        .testTarget(
            name: "SessionKitTests",
            dependencies: ["SessionKit", "TerminalCore", "Transport", "MoshKit", "KeyStore", "MoshammerConfig"]
        ),
    ]
)
