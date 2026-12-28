import XCTest
import GRDB
@testable import NovelKit

/// 级联与保留语义验收（M1 批次 2b；对应设计方案 2.5 与 M1 验收第 5 条）。
/// 覆盖：删书源（书保留、source_id 置 NULL、source_name 保留、其余数据不变）、删书（章节/缓存/进度/听书进度/历史级联）、
/// 按书清缓存与全部清缓存（只动 cache 与 chapter.cache_state，不动进度/历史/书架）、清历史（只删 reading_history）、
/// 删章节（级联删其缓存；进度保持原样，下次写定位回退最近章节）。
final class CascadeInvariantTests: XCTestCase {

    private struct Env {
        let database: AppDatabase
        let sources: BookSourceRepository
        let books: BookRepository
        let chapters: ChapterRepository
        let cache: CacheRepository
        let progress: ProgressRepository
        let history: HistoryRepository
    }

    /// 书源 s1
    /// + 书 b1（3 章：b1-c0 / b1-c1 已缓存，b1-c2 标记失败；进度在 b1-c0 第 0 段偏移 2）
    /// + 书 b2（2 章：b2-c0 已缓存；进度在 b2-c0，listen 模式带非默认听书设置）。
    private func makePopulatedEnv() throws -> Env {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let sources = BookSourceRepository(writer: database.writer)
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let cache = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)

        try seedTestBook(database, id: "b1", sourceID: "s1", chapterCount: 3)
        try seedTestBook(database, id: "b2", sourceID: "s1", chapterCount: 2)

        try cache.store(chapterID: "b1-c0", content: "第一章第一段。\n第一章第二段。", at: 100)
        try cache.store(chapterID: "b1-c1", content: "第二章正文。", at: 110)
        try chapters.markFailed(chapterID: "b1-c2", error: "超时", at: 120)
        try cache.store(chapterID: "b2-c0", content: "另一本书的正文。", at: 130)

        _ = try progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c0", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 2),
            mode: .read,
            at: 200
        )
        _ = try progress.updateLocator(
            bookID: "b2",
            locator: ReadingLocator(chapterID: "b2-c0", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 0),
            mode: .listen,
            at: 210,
            listeningSettings: ProgressRepository.ListeningSettings(rate: 1.25, voiceID: "v", autoNext: false, timerMinutes: 30)
        )
        return Env(
            database: database,
            sources: sources,
            books: books,
            chapters: chapters,
            cache: cache,
            progress: progress,
            history: history
        )
    }

    // MARK: - 1. 删书源：书保留、source_id 置 NULL、source_name 保留、其余数据不变

    func testDeletingBookSourceKeepsBooksAndDependentDataWithNullSourceID() throws {
        let env = try makePopulatedEnv()

        let booksBefore = try env.books.fetchAll()
        let b1ChaptersBefore = try env.chapters.fetch(bookID: "b1")
        let b2ChaptersBefore = try env.chapters.fetch(bookID: "b2")
        let b1CacheBefore = try env.cache.fetch(chapterID: "b1-c0")
        let b2CacheBefore = try env.cache.fetch(chapterID: "b2-c0")
        let b1ReadingBefore = try env.progress.fetchReadingProgress(bookID: "b1")
        let b1ListeningBefore = try env.progress.fetchListeningProgress(bookID: "b1")
        let b2ReadingBefore = try env.progress.fetchReadingProgress(bookID: "b2")
        let b2ListeningBefore = try env.progress.fetchListeningProgress(bookID: "b2")
        let historyBefore = try env.history.fetchAll()
        let countsBefore = try tableRowCounts(env.database)

        XCTAssertTrue(try env.sources.delete(id: "s1"))
        XCTAssertFalse(try env.sources.delete(id: "s1"), "重复删除返回 false")
        XCTAssertEqual(try env.sources.count(), 0)

        // 书保留：source_id 由外键置 NULL，source_name 快照仍在，其余列不变
        let booksAfter = try env.books.fetchAll()
        XCTAssertEqual(booksAfter.count, 2)
        for (before, after) in zip(booksBefore, booksAfter) {
            XCTAssertEqual(after.id, before.id)
            XCTAssertNil(after.sourceID, "删书源后 source_id 由外键置 NULL")
            XCTAssertEqual(after.sourceName, before.sourceName, "source_name 快照保留")
            var expected = before
            expected.sourceID = nil
            XCTAssertEqual(after, expected, "除 source_id 外书的其它列不变")
        }

        // 章节 / 缓存 / 进度 / 听书进度 / 历史内容完全不变，行数只少一条 book_source
        XCTAssertEqual(try env.chapters.fetch(bookID: "b1"), b1ChaptersBefore)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b2"), b2ChaptersBefore)
        XCTAssertEqual(try env.cache.fetch(chapterID: "b1-c0"), b1CacheBefore)
        XCTAssertEqual(try env.cache.fetch(chapterID: "b2-c0"), b2CacheBefore)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), b1ReadingBefore)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), b1ListeningBefore)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b2"), b2ReadingBefore)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b2"), b2ListeningBefore)
        XCTAssertEqual(try env.history.fetchAll(), historyBefore)
        var expectedCounts = countsBefore
        expectedCounts["book_source"] = 0
        XCTAssertEqual(try tableRowCounts(env.database), expectedCounts)

        // 书仍可读缓存，也仍可写入新位置（历史 / 进度照常更新），且不会恢复 source_id
        XCTAssertEqual(try env.cache.fetchHit(chapterID: "b1-c0", at: 500)?.content, "第一章第一段。\n第一章第二段。")
        let moved = try env.progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 0),
            mode: .read,
            at: 600
        )
        XCTAssertEqual(moved.locator, ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 0))
        XCTAssertEqual(moved.history.chapterID, "b1-c1")
        XCTAssertEqual(try env.history.fetch(bookID: "b1")?.chapterTitle, "第2章 测试")
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 600)
        XCTAssertNil(try env.books.fetch(id: "b1")?.sourceID, "写进度不会恢复 source_id")
    }

    // MARK: - 2. 删书：章节 / 缓存 / 进度 / 听书进度 / 历史级联删除

    func testDeletingBookCascadesToChaptersCacheProgressListeningAndHistory() throws {
        let env = try makePopulatedEnv()

        // b2 的快照（删除 b1 后必须原样保留）
        let b2Book = try XCTUnwrap(try env.books.fetch(id: "b2"))
        let b2Chapters = try env.chapters.fetch(bookID: "b2")
        let b2Cache = try env.cache.fetch(chapterID: "b2-c0")
        let b2Reading = try env.progress.fetchReadingProgress(bookID: "b2")
        let b2Listening = try env.progress.fetchListeningProgress(bookID: "b2")
        let b2History = try env.history.fetch(bookID: "b2")
        let countsBefore = try tableRowCounts(env.database)

        XCTAssertTrue(try env.books.delete(id: "b1"))
        XCTAssertFalse(try env.books.delete(id: "b1"), "重复删除返回 false")
        XCTAssertNil(try env.books.fetch(id: "b1"))

        // b1 的关联数据全部级联消失
        XCTAssertEqual(try env.chapters.count(bookID: "b1"), 0)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b1"), [])
        XCTAssertEqual(try env.cache.count(bookID: "b1"), 0)
        XCTAssertNil(try env.cache.fetch(chapterID: "b1-c0"))
        XCTAssertNil(try env.cache.fetch(chapterID: "b1-c1"))
        XCTAssertNil(try env.progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertNil(try env.progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertNil(try env.history.fetch(bookID: "b1"))

        // b2 与书源完全保留
        XCTAssertEqual(try env.books.fetch(id: "b2"), b2Book)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b2"), b2Chapters)
        XCTAssertEqual(try env.cache.fetch(chapterID: "b2-c0"), b2Cache)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b2"), b2Reading)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b2"), b2Listening)
        XCTAssertEqual(try env.history.fetch(bookID: "b2"), b2History)
        XCTAssertEqual(try env.sources.count(), 1)

        // 行数：book -1、chapter -3、cache -2（b1-c2 本就无缓存行）、进度/听书进度/历史各 -1
        let countsAfter = try tableRowCounts(env.database)
        XCTAssertEqual(countsAfter["book"], (countsBefore["book"] ?? 0) - 1)
        XCTAssertEqual(countsAfter["chapter"], (countsBefore["chapter"] ?? 0) - 3)
        XCTAssertEqual(countsAfter["cache"], (countsBefore["cache"] ?? 0) - 2)
        XCTAssertEqual(countsAfter["reading_progress"], 1)
        XCTAssertEqual(countsAfter["listening_progress"], 1)
        XCTAssertEqual(countsAfter["reading_history"], 1)
        XCTAssertEqual(countsAfter["book_source"], 1)
        XCTAssertEqual(try env.history.fetchAll().map { $0.bookID }, ["b2"])
    }

    // MARK: - 3. 按书清除缓存：只动 cache 与 chapter.cache_state

    func testClearingCacheForOneBookOnlyTouchesCacheAndChapterCacheState() throws {
        let env = try makePopulatedEnv()

        let booksBefore = try env.books.fetchAll()
        let b1ChaptersBefore = try env.chapters.fetch(bookID: "b1")
        let b2ChaptersBefore = try env.chapters.fetch(bookID: "b2")
        let b2CacheBefore = try env.cache.fetch(chapterID: "b2-c0")
        let b1ReadingBefore = try env.progress.fetchReadingProgress(bookID: "b1")
        let b1ListeningBefore = try env.progress.fetchListeningProgress(bookID: "b1")
        let b2ReadingBefore = try env.progress.fetchReadingProgress(bookID: "b2")
        let b2ListeningBefore = try env.progress.fetchListeningProgress(bookID: "b2")
        let historyBefore = try env.history.fetchAll()
        XCTAssertEqual(b1ChaptersBefore.map { $0.cacheState }, [.cached, .cached, .failed])

        let removed = try env.cache.clear(bookID: "b1")
        XCTAssertEqual(removed, 2, "只删除 b1 的两条缓存行")
        XCTAssertEqual(try env.cache.count(bookID: "b1"), 0)
        XCTAssertNil(try env.cache.fetch(chapterID: "b1-c0"))
        XCTAssertNil(try env.cache.fetch(chapterID: "b1-c1"))
        XCTAssertEqual(try env.cache.count(), 1, "b2 的缓存保留")
        XCTAssertEqual(try env.cache.count(bookID: "b2"), 1)

        // b1 章节：c0 / c1 复位为 none（cached_chars=0、cached_at=nil，保留 last_attempt_at 与其它列）；失败章节 c2 不受影响
        let b1ChaptersAfter = try env.chapters.fetch(bookID: "b1")
        XCTAssertEqual(b1ChaptersAfter.count, 3)
        for (index, before) in b1ChaptersBefore.enumerated() {
            let after = b1ChaptersAfter[index]
            XCTAssertEqual(after.id, before.id)
            XCTAssertEqual(after.bookID, before.bookID)
            XCTAssertEqual(after.index, before.index)
            XCTAssertEqual(after.title, before.title)
            XCTAssertEqual(after.url, before.url)
            if index < 2 {
                XCTAssertEqual(before.cacheState, .cached)
                XCTAssertEqual(after.cacheState, .none)
                XCTAssertEqual(after.cachedChars, 0)
                XCTAssertNil(after.cachedAt)
                XCTAssertEqual(after.lastAttemptAt, before.lastAttemptAt, "清除缓存保留 last_attempt_at")
                XCTAssertNil(after.lastError)
            } else {
                XCTAssertEqual(before.cacheState, .failed)
                XCTAssertEqual(after, before, "失败章节（无缓存行）不因清缓存而改变")
            }
        }

        // b2 的缓存与章节不变
        XCTAssertEqual(try env.cache.fetch(chapterID: "b2-c0"), b2CacheBefore)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b2"), b2ChaptersBefore)

        // 书架、阅读进度、听书进度、历史一律不变
        XCTAssertEqual(try env.books.fetchAll(), booksBefore)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), b1ReadingBefore)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), b1ListeningBefore)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b2"), b2ReadingBefore)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b2"), b2ListeningBefore)
        XCTAssertEqual(try env.history.fetchAll(), historyBefore)
        XCTAssertEqual(try env.history.count(), 2)

        // 重复清除 / 未知书：返回 0，不改动任何数据
        XCTAssertEqual(try env.cache.clear(bookID: "b1"), 0)
        XCTAssertEqual(try env.cache.clear(bookID: "unknown"), 0)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b1"), b1ChaptersAfter)
        XCTAssertEqual(try env.books.fetchAll(), booksBefore)
    }

    // MARK: - 4. 清除全部缓存：只动 cache 与 chapter.cache_state

    func testClearingAllCacheOnlyTouchesCacheAndChapterCacheState() throws {
        let env = try makePopulatedEnv()

        let booksBefore = try env.books.fetchAll()
        let b1ChaptersBefore = try env.chapters.fetch(bookID: "b1")
        let b2ChaptersBefore = try env.chapters.fetch(bookID: "b2")
        let readingB1 = try env.progress.fetchReadingProgress(bookID: "b1")
        let readingB2 = try env.progress.fetchReadingProgress(bookID: "b2")
        let listeningB1 = try env.progress.fetchListeningProgress(bookID: "b1")
        let listeningB2 = try env.progress.fetchListeningProgress(bookID: "b2")
        let historyBefore = try env.history.fetchAll()

        XCTAssertEqual(try env.cache.clearAll(), 3, "b1-c0、b1-c1、b2-c0；b1-c2 是失败章节无缓存行")
        XCTAssertEqual(try env.cache.count(), 0)
        XCTAssertEqual(try env.cache.totalBytes(), 0)
        for chapterID in ["b1-c0", "b1-c1", "b2-c0"] {
            XCTAssertNil(try env.cache.fetch(chapterID: chapterID))
        }

        // 原 cached 章节全部复位；失败章节原样保留
        let b1ChaptersAfter = try env.chapters.fetch(bookID: "b1")
        for (before, after) in zip(b1ChaptersBefore, b1ChaptersAfter) {
            if before.cacheState == .cached {
                XCTAssertEqual(after.cacheState, .none)
                XCTAssertEqual(after.cachedChars, 0)
                XCTAssertNil(after.cachedAt)
                XCTAssertEqual(after.lastAttemptAt, before.lastAttemptAt)
                XCTAssertNil(after.lastError)
            } else {
                XCTAssertEqual(after, before, "失败章节不受清缓存影响")
            }
        }
        let b2ChaptersAfter = try env.chapters.fetch(bookID: "b2")
        XCTAssertEqual(b2ChaptersAfter.map { $0.cacheState }, [.none, .none])
        XCTAssertEqual(b2ChaptersAfter[0].cachedChars, 0)
        XCTAssertNil(b2ChaptersAfter[0].cachedAt)
        XCTAssertEqual(b2ChaptersAfter[0].lastAttemptAt, b2ChaptersBefore[0].lastAttemptAt)
        XCTAssertEqual(b2ChaptersAfter[1], b2ChaptersBefore[1], "从未缓存过的章节不变")

        // 其它表全部不变
        XCTAssertEqual(try env.books.fetchAll(), booksBefore)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), readingB1)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b2"), readingB2)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), listeningB1)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b2"), listeningB2)
        XCTAssertEqual(try env.history.fetchAll(), historyBefore)
        XCTAssertEqual(try env.chapters.count(bookID: "b1"), 3)
        XCTAssertEqual(try env.chapters.count(bookID: "b2"), 2)
        XCTAssertEqual(try env.cache.clearAll(), 0, "已无缓存时再清返回 0")
    }

    // MARK: - 5. 清历史：只删 reading_history

    func testClearingHistoryOnlyDeletesReadingHistory() throws {
        let env = try makePopulatedEnv()

        let booksBefore = try env.books.fetchAll()
        let b1ChaptersBefore = try env.chapters.fetch(bookID: "b1")
        let b2ChaptersBefore = try env.chapters.fetch(bookID: "b2")
        let b1c0Cache = try env.cache.fetch(chapterID: "b1-c0")
        let b1c1Cache = try env.cache.fetch(chapterID: "b1-c1")
        let b2c0Cache = try env.cache.fetch(chapterID: "b2-c0")
        let readingB1 = try env.progress.fetchReadingProgress(bookID: "b1")
        let readingB2 = try env.progress.fetchReadingProgress(bookID: "b2")
        let listeningB1 = try env.progress.fetchListeningProgress(bookID: "b1")
        let listeningB2 = try env.progress.fetchListeningProgress(bookID: "b2")
        let countsBefore = try tableRowCounts(env.database)

        XCTAssertEqual(try env.history.clear(), 2)
        XCTAssertEqual(try env.history.count(), 0)
        XCTAssertEqual(try env.history.fetchAll(), [])
        XCTAssertNil(try env.history.fetch(bookID: "b1"))
        XCTAssertNil(try env.history.fetch(bookID: "b2"))

        // 行数只少 reading_history；其余表内容完全不变
        var expectedCounts = countsBefore
        expectedCounts["reading_history"] = 0
        XCTAssertEqual(try tableRowCounts(env.database), expectedCounts)
        XCTAssertEqual(try env.books.fetchAll(), booksBefore)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b1"), b1ChaptersBefore)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b2"), b2ChaptersBefore)
        XCTAssertEqual(try env.cache.fetch(chapterID: "b1-c0"), b1c0Cache)
        XCTAssertEqual(try env.cache.fetch(chapterID: "b1-c1"), b1c1Cache)
        XCTAssertEqual(try env.cache.fetch(chapterID: "b2-c0"), b2c0Cache)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), readingB1)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b2"), readingB2)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), listeningB1)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b2"), listeningB2)

        // 清历史后继续阅读：历史按书重新生成一行，进度照常推进
        let resumed = try env.progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 0),
            mode: .read,
            at: 700
        )
        XCTAssertEqual(try env.history.count(), 1)
        XCTAssertEqual(resumed.history.chapterID, "b1-c1")
        XCTAssertEqual(try env.history.fetch(bookID: "b1")?.chapterTitle, "第2章 测试")
        XCTAssertNil(try env.history.fetch(bookID: "b2"))
        XCTAssertEqual(try env.history.clear(), 1)
        XCTAssertEqual(try env.history.count(), 0)
    }

    // MARK: - 6. 删章节：级联删其缓存；进度逻辑引用保持原样，下次写定位回退最近章节

    func testDeletingChapterCascadesItsCacheAndStaleProgressFallsBackOnNextUpdate() throws {
        let env = try makePopulatedEnv()

        // 先把 b1 的位置移到 b1-c1 段内（offset 2 合法：该章 6 个 UTF-16 码元）
        let before = try env.progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 2),
            mode: .listen,
            at: 300
        )
        XCTAssertEqual(before.locator, ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 2))
        XCTAssertNotNil(try env.cache.fetch(chapterID: "b1-c1"))

        // 直接删章节行（模拟目录刷新后该章消失）：其缓存由外键级联删除；进度是逻辑引用（无外键），保持原样
        try env.database.writer.write { db in
            try db.execute(sql: "DELETE FROM chapter WHERE id = 'b1-c1'")
        }
        XCTAssertNil(try env.cache.fetch(chapterID: "b1-c1"), "删章节级联删除其缓存行")
        XCTAssertEqual(try env.cache.count(), 2)
        XCTAssertEqual(try env.chapters.count(bookID: "b1"), 2)
        XCTAssertEqual(try env.chapters.fetch(bookID: "b1").map { $0.id }, ["b1-c0", "b1-c2"])
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), before.readingProgress, "进度行不随章节删除改变")
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), before.listeningProgress)
        XCTAssertEqual(try env.history.fetch(bookID: "b1"), before.history)

        // 只读解析：旧位置（b1-c1, 章序 1, p0, off2）的章节已不存在 → 按章序 1 夹到现存第 2 个章节 b1-c2（idx 2），段落偏移归零
        let resolved = try env.progress.resolvedLocator(bookID: "b1", locator: before.locator)
        XCTAssertEqual(resolved.locator, ReadingLocator(chapterID: "b1-c2", chapterIndex: 2, paragraphIndex: 0, utf16Offset: 0))
        XCTAssertEqual(resolved.chapterTitle, "第3章 测试")
        XCTAssertEqual(resolved.totalChapters, 2)
        XCTAssertEqual(resolved.percent, 1.0, accuracy: 1e-12, "idx 2 / 总章数 2 夹到 1.0")

        // 再写一次：四张表同步到回退后的位置；历史保留原 id
        let after = try env.progress.updateLocator(bookID: "b1", locator: before.locator, mode: .read, at: 400)
        let fallback = ReadingLocator(chapterID: "b1-c2", chapterIndex: 2, paragraphIndex: 0, utf16Offset: 0)
        XCTAssertEqual(after.locator, fallback)
        XCTAssertEqual(after.readingProgress.locator, fallback)
        XCTAssertEqual(after.listeningProgress.locator, fallback)
        XCTAssertEqual(after.history.chapterID, "b1-c2")
        XCTAssertEqual(after.history.chapterIndex, 2)
        XCTAssertEqual(after.history.chapterTitle, "第3章 测试")
        XCTAssertEqual(after.history.id, before.history.id, "同一本书的历史保留原 id")
        XCTAssertEqual(after.history.readAt, 400)
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), after.readingProgress)
        XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), after.listeningProgress)
        XCTAssertEqual(try env.history.fetch(bookID: "b1"), after.history)
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 400)
    }

    // MARK: - 7. 清缓存后进度保留；重新缓存同一正文后位置可精确恢复

    func testClearingCacheKeepsProgressAndPositionResolvesAgainAfterRecache() throws {
        let env = try makePopulatedEnv()
        let content = "第一章第一段。\n第一章第二段。"

        // 当前进度：b1-c0 第 0 段偏移 2（p0 长 7、p1 长 7、合计 14 → percent = (0 + 2/14) / 3）
        let readingBefore = try XCTUnwrap(try env.progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertEqual(readingBefore.chapterID, "b1-c0")
        XCTAssertEqual(readingBefore.paragraphIndex, 0)
        XCTAssertEqual(readingBefore.charOffset, 2)
        XCTAssertEqual(readingBefore.percent, 1.0 / 21.0, accuracy: 1e-12)

        XCTAssertEqual(try env.cache.clear(bookID: "b1"), 2)
        // 清缓存后进度原样保留
        XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), readingBefore)
        // 无正文可夹取时：章节仍为 b1-c0，段落与偏移归零
        let withoutCache = try env.progress.resolvedLocator(bookID: "b1", locator: readingBefore.locator)
        XCTAssertEqual(withoutCache.locator, ReadingLocator(chapterID: "b1-c0", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 0))

        // 重新缓存同一正文后，用库中保存的旧定位（含段落与偏移）解析：位置与百分比精确恢复
        let restored = try env.cache.store(chapterID: "b1-c0", content: content, at: 800)
        XCTAssertEqual(restored.charCount, content.utf16.count)
        let resolved = try env.progress.resolvedLocator(bookID: "b1", locator: readingBefore.locator)
        XCTAssertEqual(resolved.locator, readingBefore.locator)
        XCTAssertEqual(resolved.chapterTitle, "第1章 测试")
        XCTAssertEqual(resolved.percent, readingBefore.percent, accuracy: 1e-12)
    }
}
