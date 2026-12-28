import XCTest
import GRDB
@testable import NovelKit

/// 章节仓储验收（M1 批次 2a）。
/// 覆盖：按书查询与计数、按 (book_id, url) 查询、缓存状态三种迁移（cached / failed / none）只改约定字段、
/// 错误摘要截断、不存在的章节统一抛 notFound 且不改动任何数据。
final class ChapterRepositoryTests: XCTestCase {

    /// 内存库 + 书源 s1 + 书 b1（3 章）。
    private func makeSeededDatabase() throws -> (database: AppDatabase, books: BookRepository, chapters: ChapterRepository) {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let book = makeTestBook(id: "b1", sourceID: "s1", totalChapters: 3)
        try books.add(book, chapters: makeTestChapters(bookID: "b1", count: 3))
        return (database, books, chapters)
    }

    // MARK: - 1. 查询与计数

    func testFetchCountAndLookup() throws {
        let env = try makeSeededDatabase()
        let chapters = env.chapters

        let all = try chapters.fetch(bookID: "b1")
        XCTAssertEqual(all.map { $0.id }, ["b1-c0", "b1-c1", "b1-c2"], "按 idx 升序")
        XCTAssertEqual(all.map { $0.index }, [0, 1, 2])
        XCTAssertEqual(try chapters.count(bookID: "b1"), 3)
        XCTAssertEqual(try chapters.count(bookID: "b-unknown"), 0)
        XCTAssertEqual(try chapters.fetch(bookID: "b-unknown"), [])

        let second = try chapters.fetch(id: "b1-c1")
        XCTAssertEqual(second?.title, "第2章 测试")
        XCTAssertEqual(second?.url, "https://books.example.com/chapter/b1/1")
        XCTAssertEqual(second?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(second?.cachedChars, 0)
        XCTAssertNil(second?.cachedAt)
        XCTAssertNil(second?.lastAttemptAt)
        XCTAssertNil(second?.lastError)
        XCTAssertNil(try chapters.fetch(id: "missing"))

        XCTAssertEqual(try chapters.fetch(bookID: "b1", url: "https://books.example.com/chapter/b1/1"), second)
        XCTAssertNil(try chapters.fetch(bookID: "b1", url: "https://books.example.com/chapter/b1/unknown"))
        XCTAssertNil(try chapters.fetch(bookID: "b-unknown", url: "https://books.example.com/chapter/b1/1"))
    }

    // MARK: - 2. markCached：写入缓存字段并清空 last_error

    func testMarkCachedSetsCacheFieldsAndClearsLastError() throws {
        let env = try makeSeededDatabase()
        let chapters = env.chapters

        // 先失败再成功：last_error 必须被清空
        try chapters.markFailed(chapterID: "b1-c1", error: "超时", at: 100)
        try chapters.markCached(chapterID: "b1-c1", charCount: 1234, at: 200)

        let cached = try chapters.fetch(id: "b1-c1")
        XCTAssertEqual(cached?.cacheState, .cached)
        XCTAssertEqual(cached?.cachedChars, 1234)
        XCTAssertEqual(cached?.cachedAt, 200)
        XCTAssertEqual(cached?.lastAttemptAt, 200)
        XCTAssertNil(cached?.lastError)

        // 其它章节不受影响
        let untouched = try chapters.fetch(id: "b1-c0")
        XCTAssertEqual(untouched?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(untouched?.cachedChars, 0)
        XCTAssertNil(untouched?.cachedAt)
        XCTAssertNil(untouched?.lastAttemptAt)
        XCTAssertNil(untouched?.lastError)

        // 负数长度：校验失败、不改动数据
        XCTAssertThrowsError(try chapters.markCached(chapterID: "b1-c0", charCount: -1, at: 300)) { error in
            assertValidationError(error, pointer: "charCount")
        }
        let stillNone = try chapters.fetch(id: "b1-c0")
        XCTAssertEqual(stillNone?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(stillNone?.cachedChars, 0)
        XCTAssertNil(stillNone?.cachedAt)
    }

    // MARK: - 3. markFailed：只改失败相关字段

    func testMarkFailedOnlyTouchesFailureFields() throws {
        let env = try makeSeededDatabase()
        let chapters = env.chapters

        try chapters.markCached(chapterID: "b1-c0", charCount: 800, at: 100)

        let longError = String(repeating: "错", count: 600)
        try chapters.markFailed(chapterID: "b1-c0", error: longError, at: 200)

        let failed = try chapters.fetch(id: "b1-c0")
        XCTAssertEqual(failed?.cacheState, .failed)
        XCTAssertEqual(failed?.lastAttemptAt, 200)
        XCTAssertEqual(failed?.lastError?.count, 500, "错误摘要截断到 500 字符")
        XCTAssertEqual(failed?.lastError, String(longError.prefix(500)))
        XCTAssertEqual(failed?.cachedChars, 800, "markFailed 不改 cached_chars")
        XCTAssertEqual(failed?.cachedAt, 100, "markFailed 不改 cached_at")

        // error 为 nil：清空摘要，状态仍为 failed
        try chapters.markFailed(chapterID: "b1-c1", error: nil, at: 300)
        let failedWithoutError = try chapters.fetch(id: "b1-c1")
        XCTAssertEqual(failedWithoutError?.cacheState, .failed)
        XCTAssertNil(failedWithoutError?.lastError)
        XCTAssertEqual(failedWithoutError?.lastAttemptAt, 300)
        XCTAssertEqual(failedWithoutError?.cachedChars, 0)
        XCTAssertNil(failedWithoutError?.cachedAt)
    }

    // MARK: - 4. markCacheCleared：只复位缓存字段

    func testMarkCacheClearedResetsCacheFieldsAndKeepsAttemptInfo() throws {
        let env = try makeSeededDatabase()
        let chapters = env.chapters

        try chapters.markCached(chapterID: "b1-c0", charCount: 500, at: 100)
        try chapters.markCacheCleared(chapterID: "b1-c0")
        let cleared = try chapters.fetch(id: "b1-c0")
        XCTAssertEqual(cleared?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(cleared?.cachedChars, 0)
        XCTAssertNil(cleared?.cachedAt)
        XCTAssertEqual(cleared?.lastAttemptAt, 100, "清除缓存保留 last_attempt_at")
        XCTAssertNil(cleared?.lastError)

        // 失败过的章节清除缓存：保留 last_attempt_at 与 last_error
        try chapters.markFailed(chapterID: "b1-c1", error: "解析失败", at: 150)
        try chapters.markCacheCleared(chapterID: "b1-c1")
        let clearedFailed = try chapters.fetch(id: "b1-c1")
        XCTAssertEqual(clearedFailed?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(clearedFailed?.cachedChars, 0)
        XCTAssertNil(clearedFailed?.cachedAt)
        XCTAssertEqual(clearedFailed?.lastAttemptAt, 150)
        XCTAssertEqual(clearedFailed?.lastError, "解析失败")

        // 从未缓存过的章节清除缓存：无害，字段保持不变
        try chapters.markCacheCleared(chapterID: "b1-c2")
        let untouched = try chapters.fetch(id: "b1-c2")
        XCTAssertEqual(untouched?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(untouched?.cachedChars, 0)
        XCTAssertNil(untouched?.cachedAt)
        XCTAssertNil(untouched?.lastAttemptAt)
        XCTAssertNil(untouched?.lastError)
    }

    // MARK: - 5. 不存在的章节：统一 notFound，不改动任何数据

    func testCacheStateUpdatesFailCleanlyForMissingChapter() throws {
        let env = try makeSeededDatabase()
        let chapters = env.chapters

        XCTAssertThrowsError(try chapters.markCached(chapterID: "missing", charCount: 10, at: 100)) { error in
            assertNotFoundError(error, entity: "chapter", id: "missing")
        }
        XCTAssertThrowsError(try chapters.markFailed(chapterID: "missing", error: "x", at: 100)) { error in
            assertNotFoundError(error, entity: "chapter", id: "missing")
        }
        XCTAssertThrowsError(try chapters.markCacheCleared(chapterID: "missing")) { error in
            assertNotFoundError(error, entity: "chapter", id: "missing")
        }

        XCTAssertEqual(try chapters.count(bookID: "b1"), 3)
        XCTAssertNil(try chapters.fetch(id: "missing"))
    }
}
