import XCTest
@testable import NovelKit

/// 缓存服务验收（M3 / 设计方案 HC-02、HC-03、2.5）：统计、按书 / 全部清理、上限与 LRU 淘汰（保护当前打开的书）。
final class CacheServiceTests: XCTestCase {

    private struct Env {
        let database: AppDatabase
        let books: BookRepository
        let chapters: ChapterRepository
        let caches: CacheRepository
        let progress: ProgressRepository
        let history: HistoryRepository
        let service: CacheService
    }

    /// 书 b1（3 章：b1-c0/c1/c2）+ 书 b2（1 章：b2-c0）+ 书 b3（1 章，无缓存）。
    private func makeEnv() throws -> Env {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database)
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let caches = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)
        let service = CacheService(writer: database.writer)

        try books.add(makeTestBook(id: "b1", title: "书一", totalChapters: 3), chapters: makeTestChapters(bookID: "b1", count: 3))
        try books.add(makeTestBook(id: "b2", title: "书二", totalChapters: 1), chapters: makeTestChapters(bookID: "b2", count: 1))
        try books.add(makeTestBook(id: "b3", title: "书三", totalChapters: 1), chapters: makeTestChapters(bookID: "b3", count: 1))

        // 字节数可控：纯 ASCII 单段，字符数 = UTF-8 字节数
        try caches.store(chapterID: "b1-c0", content: String(repeating: "a", count: 100), at: 1_000)
        try caches.store(chapterID: "b1-c1", content: String(repeating: "b", count: 100), at: 2_000)
        try caches.store(chapterID: "b1-c2", content: String(repeating: "c", count: 100), at: 3_000)
        try caches.store(chapterID: "b2-c0", content: String(repeating: "d", count: 100), at: 1_500)

        return Env(
            database: database,
            books: books,
            chapters: chapters,
            caches: caches,
            progress: progress,
            history: history,
            service: service
        )
    }

    // MARK: - 统计

    func testStatisticsAndUsageByBook() throws {
        let env = try makeEnv()

        let stats = try env.service.statistics()
        XCTAssertEqual(stats.cachedChapterCount, 4)
        XCTAssertEqual(stats.totalBytes, 400)
        XCTAssertEqual(stats.bookCount, 2)

        let usage = try env.service.usageByBook()
        XCTAssertEqual(usage.map(\.bookID), ["b1", "b2", "b3"])
        XCTAssertEqual(usage[0], BookCacheUsage(bookID: "b1", title: "书一", cachedChapterCount: 3, totalChapters: 3, bytes: 300))
        XCTAssertEqual(usage[1], BookCacheUsage(bookID: "b2", title: "书二", cachedChapterCount: 1, totalChapters: 1, bytes: 100))
        XCTAssertEqual(usage[2], BookCacheUsage(bookID: "b3", title: "书三", cachedChapterCount: 0, totalChapters: 1, bytes: 0))
    }

    // MARK: - 清理

    func testClearBookResetsChapterStateAndKeepsProgressAndHistory() throws {
        let env = try makeEnv()
        let update = try env.progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 0),
            mode: .read,
            at: 5_000
        )

        let removed = try env.service.clear(bookID: "b1")
        XCTAssertEqual(removed, 3)
        XCTAssertEqual(try env.service.statistics().cachedChapterCount, 1)
        XCTAssertEqual(try env.service.statistics().totalBytes, 100)

        for id in ["b1-c0", "b1-c1", "b1-c2"] {
            let chapter = try XCTUnwrap(try env.chapters.fetch(id: id))
            XCTAssertEqual(chapter.cacheState, .none)
            XCTAssertEqual(chapter.cachedChars, 0)
            XCTAssertNil(chapter.cachedAt)
            // 保留 last_attempt_at 与 last_error（与 CacheRepository.clear 语义一致）
            XCTAssertNotNil(chapter.lastAttemptAt)
            XCTAssertNil(try env.caches.fetch(chapterID: id))
        }
        // b2 缓存不受影响
        XCTAssertNotNil(try env.caches.fetch(chapterID: "b2-c0"))
        let b2Chapter = try XCTUnwrap(try env.chapters.fetch(id: "b2-c0"))
        XCTAssertEqual(b2Chapter.cacheState, .cached)

        // 进度与历史保留且完全一致
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), update.readingProgress)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), update.listeningProgress)
        XCTAssertEqual(try env.history.fetch(bookID: "b1"), update.history)
        XCTAssertEqual(try env.books.count(), 3)
    }

    func testClearAllOnlyTouchesCacheAndChapterState() throws {
        let env = try makeEnv()
        let update = try env.progress.updateLocator(
            bookID: "b2",
            locator: ReadingLocator(chapterID: "b2-c0", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 0),
            mode: .read,
            at: 5_000
        )

        let removed = try env.service.clearAll()
        XCTAssertEqual(removed, 4)
        let stats = try env.service.statistics()
        XCTAssertEqual(stats.cachedChapterCount, 0)
        XCTAssertEqual(stats.totalBytes, 0)
        XCTAssertEqual(stats.bookCount, 0)

        let allChapters = try env.chapters.fetch(bookID: "b1") + env.chapters.fetch(bookID: "b2") + env.chapters.fetch(bookID: "b3")
        XCTAssertEqual(allChapters.count, 5)
        for chapter in allChapters {
            XCTAssertEqual(chapter.cacheState, .none)
            XCTAssertEqual(chapter.cachedChars, 0)
            XCTAssertNil(chapter.cachedAt)
        }
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b2"), update.readingProgress)
        XCTAssertEqual(try env.history.fetch(bookID: "b2"), update.history)
        XCTAssertEqual(try env.books.count(), 3)
        XCTAssertEqual(try env.chapters.count(bookID: "b1"), 3)
        XCTAssertEqual(try env.service.usageByBook().first { $0.bookID == "b1" }?.cachedChapterCount, 0)
    }

    // MARK: - LRU 淘汰

    func testEnforceLimitEvictsLeastRecentlyAccessedFirst() throws {
        let env = try makeEnv()

        // 按 last_accessed_at 升序淘汰：b1-c0(1000) → b2-c0(1500)，此时 200 ≤ 上限 200，停止。
        let result = try env.service.enforceLimit(maxBytes: 200)
        XCTAssertEqual(result.evictedChapterIDs, ["b1-c0", "b2-c0"])
        XCTAssertEqual(result.bytesBefore, 400)
        XCTAssertEqual(result.bytesAfter, 200)
        XCTAssertEqual(result.remainingCount, 2)

        // 保留最近访问的 b1-c1(2000) 与 b1-c2(3000)
        for id in ["b1-c1", "b1-c2"] {
            XCTAssertNotNil(try env.caches.fetch(chapterID: id))
            XCTAssertEqual(try env.chapters.fetch(id: id)?.cacheState, ChapterCacheState.cached)
        }
        // 被淘汰章节复位为未缓存，保留 last_attempt_at
        for id in ["b1-c0", "b2-c0"] {
            XCTAssertNil(try env.caches.fetch(chapterID: id))
            let chapter = try XCTUnwrap(try env.chapters.fetch(id: id))
            XCTAssertEqual(chapter.cacheState, .none)
            XCTAssertEqual(chapter.cachedChars, 0)
            XCTAssertNil(chapter.cachedAt)
            XCTAssertNotNil(chapter.lastAttemptAt)
        }
        XCTAssertEqual(try env.service.statistics().totalBytes, 200)
        XCTAssertEqual(try env.service.statistics().cachedChapterCount, 2)

        // 再降到 100：只淘汰下一个最久未访问的 b1-c1，b1-c2 仍保留
        let tighter = try env.service.enforceLimit(maxBytes: 100)
        XCTAssertEqual(tighter.evictedChapterIDs, ["b1-c1"])
        XCTAssertEqual(tighter.bytesBefore, 200)
        XCTAssertEqual(tighter.bytesAfter, 100)
        XCTAssertEqual(tighter.remainingCount, 1)
        XCTAssertNil(try env.caches.fetch(chapterID: "b1-c1"))
        XCTAssertNotNil(try env.caches.fetch(chapterID: "b1-c2"))
    }

    func testEnforceLimitProtectsCurrentBookAndStopsWhenOnlyProtectedRemains() throws {
        let env = try makeEnv()

        // 上限 150：先淘汰 b2-c0（访问时间 1500，最早）后剩 300（都是受保护的 b1），停止并保持超限
        let result = try env.service.enforceLimit(maxBytes: 150, protectedBookID: "b1")
        XCTAssertEqual(result.evictedChapterIDs, ["b2-c0"])
        XCTAssertEqual(result.bytesBefore, 400)
        XCTAssertEqual(result.bytesAfter, 300)
        XCTAssertEqual(result.remainingCount, 3)
        XCTAssertEqual(try env.service.statistics().totalBytes, 300)
        for id in ["b1-c0", "b1-c1", "b1-c2"] {
            XCTAssertEqual(try env.chapters.fetch(id: id)?.cacheState, .cached)
        }
        XCTAssertNil(try env.caches.fetch(chapterID: "b2-c0"))
    }

    func testEnforceLimitIsNoOpWhenWithinLimit() throws {
        let env = try makeEnv()
        let result = try env.service.enforceLimit(maxBytes: 400)
        XCTAssertTrue(result.evictedChapterIDs.isEmpty)
        XCTAssertEqual(result.bytesBefore, 400)
        XCTAssertEqual(result.bytesAfter, 400)
        XCTAssertEqual(result.remainingCount, 4)
        XCTAssertEqual(try env.service.statistics().cachedChapterCount, 4)
    }

    func testEnforceLimitZeroEvictsEverythingWhenNoProtectedBook() throws {
        let env = try makeEnv()
        let result = try env.service.enforceLimit(maxBytes: 0)
        XCTAssertEqual(result.evictedChapterIDs, ["b1-c0", "b2-c0", "b1-c1", "b1-c2"])
        XCTAssertEqual(result.bytesAfter, 0)
        XCTAssertEqual(result.remainingCount, 0)
        XCTAssertEqual(try env.service.statistics().totalBytes, 0)
        for id in ["b1-c0", "b1-c1", "b1-c2", "b2-c0"] {
            // 显式写出枚举名：避免 `.none` 被推断为 Optional.none
            XCTAssertEqual(try env.chapters.fetch(id: id)?.cacheState, ChapterCacheState.none)
        }
    }

    func testEnforceLimitRejectsNegativeLimit() throws {
        let env = try makeEnv()
        do {
            _ = try env.service.enforceLimit(maxBytes: -1)
            XCTFail("负数上限应当抛错")
        } catch {
            assertValidationError(error, pointer: "maxBytes")
        }
        XCTAssertEqual(try env.service.statistics().cachedChapterCount, 4)
    }

    func testLimitOptionsMatchDesign() {
        XCTAssertEqual(CacheService.defaultLimitBytes, 100 * 1024 * 1024)
        XCTAssertEqual(CacheService.limitOptionsBytes, [50 * 1024 * 1024, 100 * 1024 * 1024, 300 * 1024 * 1024])
    }
}
