// swift-tools-version: 5.9
import PackageDescription

// NovelKit —— 领域模型 / 本地持久化 / 书源引擎（纯逻辑，不依赖 SwiftUI、AVFoundation）。
// 依赖版本由 Package.resolved 锁定；SwiftSoup 在 M2 批次（书源引擎）引入。
let package = Package(
    name: "NovelKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "NovelKit", targets: ["NovelKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "NovelKit",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/NovelKit"
        ),
        .testTarget(
            name: "NovelKitTests",
            dependencies: ["NovelKit"],
            path: "Tests/NovelKitTests"
        ),
    ]
)
