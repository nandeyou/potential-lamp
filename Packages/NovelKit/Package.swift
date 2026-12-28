// swift-tools-version: 5.9
import PackageDescription

// NovelKit —— 领域模型 / 本地持久化 / 书源引擎（纯逻辑，不依赖 SwiftUI、AVFoundation）。
// 依赖版本由 Package.resolved 锁定：GRDB（SQLite）、SwiftSoup（CSS 选择器 / HTML 解析，M2 起使用）。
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
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.6.0"),
    ],
    targets: [
        .target(
            name: "NovelKit",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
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
