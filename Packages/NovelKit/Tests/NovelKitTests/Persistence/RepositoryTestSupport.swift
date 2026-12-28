import XCTest
import GRDB
@testable import NovelKit

// MARK: - 断言辅助

func assertValidationError(
    _ error: Error,
    pointer: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case let AppError.validation(actualPointer, message) = error else {
        XCTFail("期望 AppError.validation，实际：\(error)", file: file, line: line)
        return
    }
    XCTAssertEqual(actualPointer, pointer, "错误位置不符；message = \(message)", file: file, line: line)
}

func assertNotFoundError(
    _ error: Error,
    entity: String,
    id: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case let AppError.notFound(actualEntity, actualID) = error else {
        XCTFail("期望 AppError.notFound，实际：\(error)", file: file, line: line)
        return
    }
    XCTAssertEqual(actualEntity, entity, file: file, line: line)
    XCTAssertEqual(actualID, id, file: file, line: line)
}

func assertConstraintStorageError(
    _ error: Error,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case let AppError.storage(failure) = error else {
        XCTFail("期望 AppError.storage，实际：\(error)", file: file, line: line)
        return
    }
    XCTAssertEqual(failure.kind, .constraint, "期望约束冲突；message = \(failure.message)", file: file, line: line)
}

// MARK: - 书源夹具（raw_json 的字段与派生列/JSON 列一一对应，保证能通过仓储的一致性核对）

func makeRawSourceJSON(
    id: String = "s1",
    name: String = "测试书源",
    enabled: Bool = true,
    charset: String = "utf-8",
    queryCharset: String? = "utf-8",
    baseURL: String = "https://books.example.com",
    searchURL: String = "https://books.example.com/api/search?q={{keyword}}",
    headersJSON: String? = #"{"Accept":"application/json"}"#,
    requestJSON: String? = #"{"timeoutSeconds":15,"retries":1,"minIntervalMs":1000}"#,
    rulesJSON: String = #"{"search":{},"detail":{},"toc":{},"content":{}}"#
) -> String {
    var fields: [String] = [
        "\"schemaVersion\":1",
        "\"id\":\"\(id)\"",
        "\"name\":\"\(name)\"",
        "\"enabled\":\(enabled ? "true" : "false")",
        "\"charset\":\"\(charset)\"",
    ]
    if let queryCharset {
        fields.append("\"queryCharset\":\"\(queryCharset)\"")
    }
    fields.append("\"baseUrl\":\"\(baseURL)\"")
    fields.append("\"searchUrl\":\"\(searchURL)\"")
    if let headersJSON {
        fields.append("\"headers\":\(headersJSON)")
    }
    if let requestJSON {
        fields.append("\"request\":\(requestJSON)")
    }
    fields.append("\"rules\":\(rulesJSON)")
    return "{" + fields.joined(separator: ",") + "}"
}

func makeBookSource(
    id: String = "s1",
    name: String = "测试书源",
    enabled: Bool = true,
    charset: SourceCharset = .utf8,
    queryCharset: KeywordCharset? = .utf8,
    baseURL: String = "https://books.example.com",
    searchURL: String = "https://books.example.com/api/search?q={{keyword}}",
    headersJSON: String = #"{"Accept":"application/json"}"#,
    rawRequestJSON: String? = #"{"timeoutSeconds":15,"retries":1,"minIntervalMs":1000}"#,
    requestJSON: String = #"{"timeoutSeconds":15,"retries":1,"minIntervalMs":1000}"#,
    rulesJSON: String = #"{"search":{},"detail":{},"toc":{},"content":{}}"#,
    createdAt: Double = 1_700_000_000,
    updatedAt: Double = 1_700_000_000,
    lastTestedAt: Double? = nil,
    lastTestOK: Bool? = nil,
    lastError: String? = nil
) -> BookSource {
    let raw = makeRawSourceJSON(
        id: id,
        name: name,
        enabled: enabled,
        charset: charset.rawValue,
        queryCharset: queryCharset?.rawValue,
        baseURL: baseURL,
        searchURL: searchURL,
        headersJSON: headersJSON,
        requestJSON: rawRequestJSON,
        rulesJSON: rulesJSON
    )
    return BookSource(
        id: id,
        name: name,
        enabled: enabled,
        schemaVersion: 1,
        charset: charset,
        queryCharset: queryCharset,
        baseURL: baseURL,
        searchURL: searchURL,
        headersJSON: headersJSON,
        requestJSON: requestJSON,
        rulesJSON: rulesJSON,
        rawJSON: raw,
        createdAt: createdAt,
        updatedAt: updatedAt,
        lastTestedAt: lastTestedAt,
        lastTestOK: lastTestOK,
        lastError: lastError
    )
}

@discardableResult
func seedBookSource(_ database: AppDatabase, id: String = "s1", name: String = "测试书源") throws -> BookSource {
    let source = makeBookSource(id: id, name: name)
    return try BookSourceRepository(writer: database.writer).upsert(source)
}

// MARK: - 书 / 章节夹具

func makeTestBook(
    id: String,
    sourceID: String? = "s1",
    sourceName: String = "测试书源",
    detailURL: String? = nil,
    title: String = "测试书",
    author: String? = "测试作者",
    intro: String? = "测试简介",
    totalChapters: Int = 0,
    latestChapterTitle: String? = nil,
    createdAt: Double = 1_700_000_000,
    updatedAt: Double = 1_700_000_000,
    lastOpenedAt: Double? = nil
) -> Book {
    Book(
        id: id,
        sourceID: sourceID,
        sourceName: sourceName,
        detailURL: detailURL ?? "https://books.example.com/book/\(id)",
        title: title,
        author: author,
        intro: intro,
        totalChapters: totalChapters,
        latestChapterTitle: latestChapterTitle,
        createdAt: createdAt,
        updatedAt: updatedAt,
        lastOpenedAt: lastOpenedAt
    )
}

/// 生成 `count` 个章节：`index` 为 0..<count，id 形如 "<bookID>-c<index>"，url 形如 ".../chapter/<bookID>/<index>"。
func makeTestChapters(bookID: String, count: Int, idPrefix: String? = nil, urlPrefix: String? = nil) -> [Chapter] {
    let resolvedIDPrefix = idPrefix ?? "\(bookID)-c"
    let resolvedURLPrefix = urlPrefix ?? "https://books.example.com/chapter/\(bookID)"
    return (0..<count).map { index in
        Chapter(
            id: "\(resolvedIDPrefix)\(index)",
            bookID: bookID,
            index: index,
            title: "第\(index + 1)章 测试",
            url: "\(resolvedURLPrefix)/\(index)"
        )
    }
}

/// 种一本带章节的测试书（`sourceID != nil` 时要求对应书源已存在）。返回实际落库的书。
@discardableResult
func seedTestBook(
    _ database: AppDatabase,
    id: String,
    sourceID: String? = "s1",
    chapterCount: Int = 3,
    createdAt: Double = 1_000,
    updatedAt: Double = 1_000
) throws -> Book {
    let book = makeTestBook(
        id: id,
        sourceID: sourceID,
        totalChapters: chapterCount,
        createdAt: createdAt,
        updatedAt: updatedAt
    )
    let result = try BookRepository(writer: database.writer).add(
        book,
        chapters: makeTestChapters(bookID: id, count: chapterCount)
    )
    return result.book
}

/// 七张业务表的行数快照（用于级联与保留语义断言）。
func tableRowCounts(_ database: AppDatabase) throws -> [String: Int] {
    let tables = [
        "book_source", "book", "chapter", "cache",
        "reading_progress", "listening_progress", "reading_history",
    ]
    return try database.reader.read { db in
        var counts: [String: Int] = [:]
        for table in tables {
            counts[table] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
        }
        return counts
    }
}
