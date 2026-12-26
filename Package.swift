// swift-tools-version: 5.9
import PackageDescription

#if os(Linux)
let libtorrentPkgConfig: String? = "libtorrent-rasterbar"
#else
let libtorrentPkgConfig: String? = nil
#endif

let package = Package(
    name: "SwiftyBitTorrent",
    platforms: [.macOS(.v13), .iOS(.v13)],
    products: [
        .library(name: "SwiftyBitTorrent", targets: ["SwiftyBitTorrent"]),
        .executable(name: "clt-swiftybt", targets: ["clt-swiftybt"])
    ],
    targets: [
        .systemLibrary(
            name: "CLibtorrentRB",
            pkgConfig: libtorrentPkgConfig,
            providers: [
                .apt(["libtorrent-rasterbar-dev", "pkg-config"])
            ]
        ),
        .target(
            name: "SwiftyBitTorrentCore",
            dependencies: [
                .target(name: "CLibtorrentRB", condition: .when(platforms: [.linux]))
            ],
            cxxSettings: [
                .define("SWBT_USE_LIBTORRENT", .when(platforms: [.macOS, .linux])),
                // Homebrew's libtorrent .pc omits Boost's include directory.
                .unsafeFlags(["-I/opt/homebrew/include", "-I/usr/local/include"], .when(platforms: [.macOS]))
            ],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib", "-L/usr/local/lib"], .when(platforms: [.macOS])),
                .linkedLibrary("torrent-rasterbar", .when(platforms: [.macOS, .linux]))
            ]
        ),
        .target(name: "SwiftyBitTorrent", dependencies: ["SwiftyBitTorrentCore"]),
        .executableTarget(name: "clt-swiftybt", dependencies: ["SwiftyBitTorrent"]),
        .testTarget(name: "SwiftyBitTorrentTests", dependencies: ["SwiftyBitTorrent"])
    ],
    cxxLanguageStandard: .cxx17
)
