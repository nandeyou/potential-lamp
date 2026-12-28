import XCTest
@testable import NovelKit

/// 书架服务验收（M3 / 设计方案 2.4、2.5、TO-04）：加入书架（组装、幂等、单事务）与目录刷新
/// （按 URL 保留章节 ID 与缓存、删除消失章节、进度夹取与镜像/历史校正）。
final class LibraryServiceTests: XCTestCase {

    // MARK: - 夹具

    private func makeURL(_ path: String) -> URL {
        URL(string: "https://books.example.com\(path)")!
    }

    private func makeDetail(
        name: String = "星海拾遗",
        author: String = "林间客",
        intro: String = "简介",
        coverURL: URL? = URL(string: "https://books.example.com/covers/1001.jpg"),
        tocURL: String = "/book/1001",
        finalURL: String = "/book/1001"
    ) -> BookDetailInfo {
        BookDetailInfo(
            name: name,
            author: author,
            intro: intro,
            coverURL: coverURL,
            tocURL: makeURL(tocURL),
            finalURL: makeURL(finalURL)
        )
    }

    private func entries(_ pairs: [(name: String, path: String)]) -> [TOCEntry] {
        pairs.map { TOCEntry(name: $0.name, url: makeURL($0.path)) }
    }

    private func seedBook(
        _ database: AppDatabase,
        id: String = "b1",
        paths: [String],
        titles: [String]? = nil,
        bookTitle: String = "测试书"
    ) throws {
        try seedBookSource(database)
        let book = makeTestBook(
            id: id,
            title: bookTitle,
            totalChapters: paths.count,
            createdAt: 1_000,
            updatedAt: 1_000
        )
        let chapters = paths.enumerated().map { index, path in
            Chapter(
                id: "\(id)-c\(index)",
                bookID: id,
                index: index,
                title: titles?[index] ?? "第\(index + 1)章 旧",
                url: makeURL(path).absoluteString
            )
        }
        try BookRepository(writer: database.writer).add(book, chapters: chapters)
    }

    // MARK: - 组装

    func testMakeBookAndChaptersBuildsBookFromDetailAndEntries() throws {
        let source = makeBookSource(id: "s1", name: "测试书源")
        let sourceWithCover = makeDetail(
            name: "  星海拾遗  ",
            author: " 林间客 ",
            intro: " 一段简介 ",
            coverURL: URL(string: "https://books.example.com/covers/1001.jpg"),
            tocURL: "/book/1001/toc.html",
            finalURL: "/book/1001"
        )
        let list = entries([
            (" 第一章 旧灯 ", "/chapter/1.html"),
            ("第二章 潮声", "/chapter/2.html"),
            ("第二章 潮声（重复链接）", "/chapter/2.html"),
            ("第三章 归途", "/chapter/3.html")
        ])
        var counter = 0
        let built = try LibraryService.makeBookAndChapters(
            detail: sourceWithCover,
            entries: list,
            source: source,
            now: 5_000,
            bookID: "b1",
            chapterID: {
                counter += 1
                return "ch-\(counter)"
            }
        )

        let book = built.book
        XCTAssertEqual(book.id, "b1")
        XCTAssertEqual(book.sourceID, "s1")
        XCTAssertEqual(book.sourceName, "测试书源")
        XCTAssertEqual(book.detailURL, "https://books.example.com/book/1001")
        XCTAssertEqual(book.tocURL, "https://books.example.com/book/1001/toc.html")
        XCTAssertEqual(book.title, "星海拾遗")
        XCTAssertEqual(book.author, "林间客")
        XCTAssertEqual(book.intro, "一段简介")
        XCTAssertEqual(book.coverURL, "https://books.example.com/covers/1001.jpg")
        XCTAssertNil(book.coverPath)
        XCTAssertEqual(book.totalChapters, 3)
        XCTAssertEqual(book.latestChapterTitle, "第三章 归途")
        XCTAssertEqual(book.createdAt, 5_000)
        XCTAssertEqual(book.updatedAt, 5_000)
        XCTAssertNil(book.lastOpenedAt)

        XCTAssertEqual(built.chapters.map(\.id), ["ch-1", "ch-2", "ch-3"])
        XCTAssertEqual(built.chapters.map(\.index), [0, 1, 2])
        XCTAssertEqual(built.chapters.map(\.title), ["第一章 旧灯", "第二章 潮声", "第三章 归途"])
        XCTAssertEqual(built.chapters.map(\.url), [
            "https://books.example.com/chapter/1.html",
            "https://books.example.com/chapter/2.html",
            "https://books.example.com/chapter/3.html"
        ])
        XCTAssertTrue(built.chapters.allSatisfy { $0.bookID == "b1" })
        XCTAssertTrue(built.chapters.allSatisfy { $0.cacheState == .none && $0.cachedChars == 0 && $0.cachedAt == nil })
    }

    func testMakeBookAndChaptersNormalizesEmptyOptionalFieldsAndRejectsInvalidInput() throws {
        let source = makeBookSource(id: "s1", name: "测试书源")
        let minimal = makeDetail(name: "星海拾遗", author: "   ", intro: "\n", coverURL: nil)
        let built = try LibraryService.makeBookAndChapters(
            detail: minimal,
            entries: entries([("第一章", "/1.html")]),
            source: source,
            now: 1_000,
            bookID: "b1",
            chapterID: { "c1" }
        )
        XCTAssertNil(built.book.author)
        XCTAssertNil(built.book.intro)
        XCTAssertNil(built.book.coverURL)
        XCTAssertEqual(built.book.totalChapters, 1)

        XCTAssertThrowsError(try LibraryService.makeBookAndChapters(detail: minimal, entries: [], source: source, now: 1_000)) { error in
            assertValidationError(error, pointer: "entries")
        }
        XCTAssertThrowsError(try LibraryService.makeBookAndChapters(
            detail: makeDetail(name: "   "),
            entries: entries([("第一章", "/1.html")]),
            source: source,
            now: 1_000
        )) { error in
            assertValidationError(error, pointer: "detail.name")
        }
        XCTAssertThrowsError(try LibraryService.makeBookAndChapters(
            detail: minimal,
            entries: entries([("第一章", "/1.html"), ("  ", "/2.html")]),
            source: source,
            now: 1_000
        )) { error in
            assertValidationError(error, pointer: "entries[1].name")
        }
    }

    // MARK: - 加入书架

    func testAddToBookshelfWritesOnceAndIsIdempotent() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database)
        let source = try XCTUnwrap(try BookSourceRepository(writer: database.writer).fetch(id: "s1"))
        let service = LibraryService(writer: database.writer)
        let detail = makeDetail()
        let list = entries([("第一章 旧灯", "/chapter/1.html"), ("第二章 潮声", "/chapter/2.html"), ("第三章 归途", "/chapter/3.html")])

        let first = try service.addToBookshelf(detail: detail, entries: list, source: source, now: 1_000, bookID: "b1")
        XCTAssertTrue(first.wasInserted)
        XCTAssertEqual(first.book.id, "b1")

        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        XCTAssertEqual(try books.count(), 1)
        XCTAssertEqual(try chapters.count(bookID: "b1"), 3)
        XCTAssertEqual(try books.fetch(id: "b1"), first.book)

        // 重复加入（即使详情 / 目录已变化）不产生新书，也不改动已有目录与章节 ID
        let changed = makeDetail(name: "星海拾遗（新）", intro: "新简介")
        let changedEntries = entries([("全新第一章", "/chapter/9.html")])
        let second = try service.addToBookshelf(detail: changed, entries: changedEntries, source: source, now: 2_000, bookID: "b2")
        XCTAssertFalse(second.wasInserted)
        XCTAssertEqual(second.book.id, "b1")
        XCTAssertEqual(second.book.title, "星海拾遗")
        XCTAssertEqual(second.book.createdAt, 1_000)
        XCTAssertEqual(try books.count(), 1)
        let stored = try chapters.fetch(bookID: "b1")
        XCTAssertEqual(stored.count, 3)
        XCTAssertEqual(Set(stored.map(\.id)).count, 3)
        XCTAssertEqual(stored.map(\.title), ["第一章 旧灯", "第二章 潮声", "第三章 归途"])
    }

    func testAddToBookshelfValidationFailureLeavesNothingWritten() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database)
        let source = try XCTUnwrap(try BookSourceRepository(writer: database.writer).fetch(id: "s1"))
        let service = LibraryService(writer: database.writer)

        XCTAssertThrowsError(try service.addToBookshelf(
            detail: makeDetail(),
            entries: entries([("第一章", "/chapter/1.html"), (" ", "/chapter/2.html")]),
            source: source,
            now: 1_000,
            bookID: "b1"
        )) { error in
            assertValidationError(error, pointer: "entries[1].name")
        }
        XCTAssertEqual(try BookRepository(writer: database.writer).count(), 0)
        XCTAssertEqual(try ChapterRepository(writer: database.writer).count(bookID: "b1"), 0)
        XCTAssertEqual(try CacheRepository(writer: database.writer).count(), 0)
    }

    // MARK: - 目录刷新：保留 ID 与缓存、插入 / 删除、更新元数据与进度

    func testRefreshTOCKeepsIDsAndCacheAndDeletesRemovedChapters() throws {
        let database = try AppDatabase.inMemory()
        try seedBook(
            database,
            paths: ["/c/0", "/c/1", "/c/2", "/c/3", "/c/4"],
            titles: ["第1章 旧", "第2章 旧", "第3章 旧", "第4章 旧", "第5章 旧"]
        )
        let chapters = ChapterRepository(writer: database.writer)
        let caches = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)
        let books = BookRepository(writer: database.writer)
        let service = LibraryService(writer: database.writer)

        // c0 / c1 / c3 有缓存；进度停在第 4 章（b1-c3）
        try caches.store(chapterID: "b1-c0", content: String(repeating: "a", count: 100), at: 1_000)
        try caches.store(chapterID: "b1-c1", content: String(repeating: "b", count: 100), at: 2_000)
        try caches.store(chapterID: "b1-c3", content: String(repeating: "c", count: 100), at: 3_000)
        let update = try progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c3", chapterIndex: 3, paragraphIndex: 0, utf16Offset: 0),
            mode: .read,
            at: 4_000
        )
        XCTAssertEqual(update.percent, 0.6, accuracy: 1e-9)

        let newEntries = entries([
            ("第5章 改", "/c/4"),
            ("第2章 改", "/c/1"),
            ("第6章 新", "/c/new"),
            ("第4章 改", "/c/3")
        ])
        let result = try service.refreshTOC(
            bookID: "b1",
            entries: newEntries,
            tocURL: "https://books.example.com/book/1001/newtoc.html",
            now: 9_000,
            chapterIDGenerator: { "new-id" }
        )

        XCTAssertEqual(result.keptChapterIDs, ["b1-c4", "b1-c1", "b1-c3"])
        XCTAssertEqual(result.insertedChapterIDs, ["new-id"])
        XCTAssertEqual(result.removedChapterIDs, ["b1-c0", "b1-c2"])
        XCTAssertFalse(result.progressFellBack)
        XCTAssertNil(result.fallbackChapterID)

        // 书元数据
        XCTAssertEqual(result.book.tocURL, "https://books.example.com/book/1001/newtoc.html")
        XCTAssertEqual(result.book.totalChapters, 4)
        XCTAssertEqual(result.book.latestChapterTitle, "第4章 改")
        XCTAssertEqual(result.book.updatedAt, 9_000)
        XCTAssertEqual(result.book.createdAt, 1_000)
        XCTAssertEqual(result.book.title, "测试书")
        XCTAssertEqual(result.book.lastOpenedAt, 4_000)
        XCTAssertEqual(try books.fetch(id: "b1"), result.book)

        // 章节：顺序、ID、标题；保留章节的缓存状态与缓存行不变
        let reloaded = try chapters.fetch(bookID: "b1")
        XCTAssertEqual(reloaded.map(\.id), ["b1-c4", "b1-c1", "new-id", "b1-c3"])
        XCTAssertEqual(reloaded.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(reloaded.map(\.title), ["第5章 改", "第2章 改", "第6章 新", "第4章 改"])
        let c1 = try XCTUnwrap(reloaded.first { $0.id == "b1-c1" })
        XCTAssertEqual(c1.cacheState, .cached)
        XCTAssertEqual(c1.cachedChars, 100)
        XCTAssertEqual(c1.cachedAt, 2_000)
        let c3 = try XCTUnwrap(reloaded.first { $0.id == "b1-c3" })
        XCTAssertEqual(c3.cacheState, .cached)
        XCTAssertEqual(c3.cachedChars, 100)

        // 缓存：保留章节缓存仍在且访问时间不变；被删章节缓存级联删除
        let c1Cache = try XCTUnwrap(try caches.fetch(chapterID: "b1-c1"))
        XCTAssertEqual(c1Cache.lastAccessedAt, 2_000)
        XCTAssertEqual(c1Cache.byteSize, 100)
        XCTAssertNotNil(try caches.fetch(chapterID: "b1-c3"))
        XCTAssertNil(try caches.fetch(chapterID: "b1-c0"))
        XCTAssertNil(try caches.fetch(chapterID: "b1-c2"))
        XCTAssertEqual(try caches.count(bookID: "b1"), 2)

        // 进度：章节保留，索引更新为新序号；段落 / 偏移不变；百分比按新总章数重算（3 / 4）
        let reading = try XCTUnwrap(try progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertEqual(reading.chapterID, "b1-c3")
        XCTAssertEqual(reading.chapterIndex, 3)
        XCTAssertEqual(reading.paragraphIndex, 0)
        XCTAssertEqual(reading.charOffset, 0)
        XCTAssertEqual(reading.percent, 0.75, accuracy: 1e-9)
        XCTAssertEqual(reading.lastMode, .read)
        XCTAssertEqual(reading.updatedAt, 4_000)

        let listening = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(listening.chapterID, "b1-c3")
        XCTAssertEqual(listening.chapterIndex, 3)
        XCTAssertEqual(listening.paragraphIndex, 0)
        XCTAssertEqual(listening.charOffset, 0)

        let historyRow = try XCTUnwrap(try history.fetch(bookID: "b1"))
        XCTAssertEqual(historyRow.chapterID, "b1-c3")
        XCTAssertEqual(historyRow.chapterIndex, 3)
        XCTAssertEqual(historyRow.chapterTitle, "第4章 改")
        XCTAssertEqual(historyRow.readAt, 4_000)
    }

    func testRefreshTOCFallsBackToNearestChapterWhenProgressChapterRemoved() throws {
        let database = try AppDatabase.inMemory()
        try seedBook(
            database,
            paths: ["/c/0", "/c/1", "/c/2", "/c/3", "/c/4"],
            titles: ["第1章 旧", "第2章 旧", "第3章 旧", "第4章 旧", "第5章 旧"]
        )
        let chapters = ChapterRepository(writer: database.writer)
        let caches = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)
        let service = LibraryService(writer: database.writer)

        // 第 5 章（b1-c4）有 3 段缓存；进度在该章第 2 段偏移 1
        try caches.store(chapterID: "b1-c4", content: "甲。\n乙乙。\n丙丙丙。", at: 2_000)
        let update = try progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c4", chapterIndex: 4, paragraphIndex: 1, utf16Offset: 1),
            mode: .read,
            at: 5_000
        )
        XCTAssertEqual(update.locator.paragraphIndex, 1)
        XCTAssertEqual(update.locator.utf16Offset, 1)

        // 新目录删掉 /c/2 与 /c/4，剩 3 章
        let result = try service.refreshTOC(
            bookID: "b1",
            entries: entries([("第1章 新", "/c/0"), ("第2章 新", "/c/1"), ("第4章 新", "/c/3")]),
            now: 6_000
        )

        XCTAssertEqual(result.keptChapterIDs, ["b1-c0", "b1-c1", "b1-c3"])
        XCTAssertTrue(result.insertedChapterIDs.isEmpty)
        XCTAssertEqual(result.removedChapterIDs, ["b1-c2", "b1-c4"])
        XCTAssertTrue(result.progressFellBack)
        XCTAssertEqual(result.fallbackChapterID, "b1-c3")
        XCTAssertEqual(result.totalChapters, 3)

        // 被删章节的缓存级联删除
        XCTAssertNil(try caches.fetch(chapterID: "b1-c4"))

        // 回退到 clamp(旧 index 4, 0..<3) = 新 index 2 的章节，段落与偏移归零
        let reading = try XCTUnwrap(try progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertEqual(reading.chapterID, "b1-c3")
        XCTAssertEqual(reading.chapterIndex, 2)
        XCTAssertEqual(reading.paragraphIndex, 0)
        XCTAssertEqual(reading.charOffset, 0)
        XCTAssertEqual(reading.percent, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(reading.updatedAt, 5_000)

        let listening = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(listening.chapterID, "b1-c3")
        XCTAssertEqual(listening.chapterIndex, 2)
        XCTAssertEqual(listening.paragraphIndex, 0)
        XCTAssertEqual(listening.charOffset, 0)

        let historyRow = try XCTUnwrap(try history.fetch(bookID: "b1"))
        XCTAssertEqual(historyRow.chapterID, "b1-c3")
        XCTAssertEqual(historyRow.chapterIndex, 2)
        XCTAssertEqual(historyRow.chapterTitle, "第4章 新")
        XCTAssertEqual(historyRow.readAt, 5_000)

        XCTAssertEqual(try chapters.fetch(bookID: "b1").map(\.id), ["b1-c0", "b1-c1", "b1-c3"])
    }

    func testRefreshTOCUpdatesIndexKeepsParagraphOffsetWhenChapterMoves() throws {
        let database = try AppDatabase.inMemory()
        try seedBook(database, paths: ["/c/0", "/c/1", "/c/2"], titles: ["第1章 旧", "第2章 旧", "第3章 旧"])
        let caches = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)
        let service = LibraryService(writer: database.writer)

        // b1-c2 正文两段：UTF-16 长度 7 与 5，共 12
        try caches.store(chapterID: "b1-c2", content: "一二三四五六。\n七八九十。", at: 2_000)
        let before = try progress.updateLocator(
            bookID: "b1",
            locator: ReadingLocator(chapterID: "b1-c2", chapterIndex: 2, paragraphIndex: 1, utf16Offset: 2),
            mode: .read,
            at: 5_000
        )
        XCTAssertEqual(before.locator.paragraphIndex, 1)
        XCTAssertEqual(before.locator.utf16Offset, 2)
        // (2 + (7 + 2) / 12) / 3
        XCTAssertEqual(before.percent, (2.0 + 9.0 / 12.0) / 3.0, accuracy: 1e-9)

        // 新目录把 /c/2 提前到第 1 章，并带一个重复 URL（应去重）
        let result = try service.refreshTOC(
            bookID: "b1",
            entries: entries([("第3章 新", "/c/2"), ("第1章 新", "/c/0"), ("第2章 新", "/c/1"), ("重复项", "/c/2")]),
            now: 6_000
        )
        XCTAssertEqual(result.keptChapterIDs, ["b1-c2", "b1-c0", "b1-c1"])
        XCTAssertTrue(result.insertedChapterIDs.isEmpty)
        XCTAssertTrue(result.removedChapterIDs.isEmpty)
        XCTAssertFalse(result.progressFellBack)
        XCTAssertEqual(result.totalChapters, 3)
        XCTAssertEqual(result.book.latestChapterTitle, "第2章 新")

        // 章节保留 ID 与缓存；索引重排
        XCTAssertEqual(try ChapterRepository(writer: database.writer).fetch(bookID: "b1").map(\.id), ["b1-c2", "b1-c0", "b1-c1"])
        XCTAssertEqual(try caches.fetch(chapterID: "b1-c2")?.lastAccessedAt, 2_000)
        XCTAssertEqual(try caches.fetch(chapterID: "b1-c2")?.content, "一二三四五六。\n七八九十。")

        // 位置：章节仍存在 → 段落 / 偏移不变，章序与百分比按新目录重算：(0 + 9 / 12) / 3 = 0.25
        let reading = try XCTUnwrap(try progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertEqual(reading.chapterID, "b1-c2")
        XCTAssertEqual(reading.chapterIndex, 0)
        XCTAssertEqual(reading.paragraphIndex, 1)
        XCTAssertEqual(reading.charOffset, 2)
        XCTAssertEqual(reading.percent, (9.0 / 12.0) / 3.0, accuracy: 1e-9)
        XCTAssertEqual(reading.updatedAt, 5_000)

        let listening = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(listening.chapterID, "b1-c2")
        XCTAssertEqual(listening.chapterIndex, 0)
        XCTAssertEqual(listening.paragraphIndex, 1)
        XCTAssertEqual(listening.charOffset, 2)

        let historyRow = try XCTUnwrap(try history.fetch(bookID: "b1"))
        XCTAssertEqual(historyRow.chapterID, "b1-c2")
        XCTAssertEqual(historyRow.chapterIndex, 0)
        XCTAssertEqual(historyRow.chapterTitle, "第3章 新")
        XCTAssertEqual(historyRow.readAt, 5_000)
    }

    func testRefreshTOCRejectsInvalidInputAndKeepsOldCatalog() throws {
        let database = try AppDatabase.inMemory()
        try seedBook(database, paths: ["/c/0", "/c/1", "/c/2"])
        let chapters = ChapterRepository(writer: database.writer)
        let books = BookRepository(writer: database.writer)
        let service = LibraryService(writer: database.writer)
        let before = try XCTUnwrap(try books.fetch(id: "b1"))

        XCTAssertThrowsError(try service.refreshTOC(bookID: "b1", entries: [], now: 9_000)) { error in
            assertValidationError(error, pointer: "entries")
        }
        XCTAssertThrowsError(try service.refreshTOC(
            bookID: "b1",
            entries: entries([("正常章节", "/c/0"), ("   ", "/c/1")]),
            now: 9_000
        )) { error in
            assertValidationError(error, pointer: "entries[1].name")
        }
        XCTAssertThrowsError(try service.refreshTOC(
            bookID: "no-such-book",
            entries: entries([("第1章", "/c/0")]),
            now: 9_000
        )) { error in
            assertNotFoundError(error, entity: "book", id: "no-such-book")
        }

        // 原目录与书元数据保持不变
        XCTAssertEqual(try chapters.fetch(bookID: "b1").map(\.id), ["b1-c0", "b1-c1", "b1-c2"])
        XCTAssertEqual(try chapters.fetch(bookID: "b1").map(\.index), [0, 1, 2])
        XCTAssertEqual(try books.fetch(id: "b1"), before)
    }
}
