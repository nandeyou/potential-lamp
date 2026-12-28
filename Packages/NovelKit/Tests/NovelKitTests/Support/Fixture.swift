import XCTest
@testable import NovelKit

/// 测试夹具加载器（`Tests/NovelKitTests/Fixtures/`）。
///
/// 用 `#filePath` 定位，不依赖 `Bundle.module` 资源规则；CI 在 macOS 上从检出目录直接读取。
enum Fixture {

    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)          // .../Tests/NovelKitTests/Support/Fixture.swift
            .deletingLastPathComponent()         // .../Tests/NovelKitTests/Support
            .deletingLastPathComponent()         // .../Tests/NovelKitTests
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
    }

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: url(name))
    }

    static func text(_ name: String) throws -> String {
        try String(contentsOf: url(name), encoding: .utf8)
    }

    static func html(_ name: String) throws -> HTMLDocument {
        try HTMLDocument.parse(try text(name))
    }
}

/// 断言抛出 `AppError`（可用 `check` 进一步断言分类与文案）。
func assertAppError<T>(
    _ expression: @autoclosure () throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ check: (AppError) -> Void = { _ in }
) {
    do {
        _ = try expression()
        XCTFail("应当抛出 AppError，但没有抛错", file: file, line: line)
    } catch let error as AppError {
        check(error)
    } catch {
        XCTFail("抛出的不是 AppError：\(error)", file: file, line: line)
    }
}
