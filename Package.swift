// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WeChatExplorer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "WeChatExplorerCore",
            targets: ["WeChatExplorerCore"]
        ),
        .executable(
            name: "WeChatExplorerApp",
            targets: ["WeChatExplorerApp"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/sqlcipher/SQLCipher.swift.git", from: "4.22.0"),
        .package(url: "https://github.com/facebook/zstd.git", from: "1.5.7")
    ],
    targets: [
        .target(
            name: "WeChatExplorerCore",
            dependencies: [
                .product(name: "SQLCipher", package: "SQLCipher.swift"),
                .product(name: "libzstd", package: "zstd")
            ],
            cSettings: [
                .define("SQLITE_HAS_CODEC")
            ],
            swiftSettings: [
                .define("SQLITE_HAS_CODEC")
            ],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("Network"),
                .linkedFramework("PDFKit")
            ]
        ),
        .executableTarget(
            name: "WeChatExplorerApp",
            dependencies: [
                "WeChatExplorerCore"
            ],
            exclude: [
                "Resources/Info.plist"
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "WeChatExplorerCoreTests",
            dependencies: [
                "WeChatExplorerCore",
                .product(name: "SQLCipher", package: "SQLCipher.swift")
            ],
            cSettings: [
                .define("SQLITE_HAS_CODEC")
            ],
            swiftSettings: [
                .define("SQLITE_HAS_CODEC")
            ]
        )
    ]
)
