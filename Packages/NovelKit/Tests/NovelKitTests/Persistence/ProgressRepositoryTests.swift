import XCTest
import GRDB
@testable import NovelKit

/// 进度仓储验收（M1 批次 2b）。
/// 覆盖：`updateLocator` 单事务同时写 reading_progress / listening_progress 镜像 / book.last_opened_at / reading_history；
/// 章节、段落、偏移越界时的夹取规则与「章节不存在回退最近章节」；无缓存时归零；听书设置保留与校验；
/// 失败调用不留下部分写入；四表写入在历史写入失败时整笔回滚；`updateListeningSettings` 只改设置。
final class ProgressRepositoryTests: XCTestCase {

    /// 三章书的第 1 章缓存正文：段落 UTF-16 长度 4 / 6 / 4，合计 14。
    private let sampleContent = "第一段。\n第二段内容。\n第三段。"

    private struct Env {
        let database: AppDatabase
        let books: BookRepository
        let chapters: ChapterRepository
        let cache: CacheRepository
        let progress: ProgressRepository
        let history: HistoryRepository
    }

    /// 书源 s1 + 书 b1（b1-c0 / b1-c1 / b1-c2）+ 仅 b1-c0 有缓存 + 书 b2（b2-c0，无缓存）。
    private func makeEnv() throws -> Env {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let cache = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)

        let book = makeTestBook(
            id: "b1",
            sourceID: "s1",
            title: "测试书",
            totalChapters: 3,
            createdAt: 1_000,
            updatedAt: 1_000
        )
        try books.add(book, chapters: makeTestChapters(bookID: "b1", count: 3))
        try cache.store(chapterID: "b1-c0", content: sampleContent, at: 2_000)
        try seedTestBook(database, id: "b2", sourceID: "s1", chapterCount: 1)

        return Env(
            database: database,
            books: books,
            chapters: chapters,
            cache: cache,
            progress: progress,
            history: history
        )
    }

    private func locator(
        chapterID: String = "b1-c0",
        index: Int = 0,
        paragraph: Int = 0,
        offset: Int = 0
    ) -> ReadingLocator {
        ReadingLocator(chapterID: chapterID, chapterIndex: index, paragraphIndex: paragraph, utf16Offset: offset)
    }

    // MARK: - 1. 单入口：一次调用写四张表

    func testUpdateLocatorWritesReadingListeningBookAndHistoryInOneCall() throws {
        let env = try makeEnv()
        let progress = env.progress

        // 先在另一本书 b2 上写一次，稍后确认 b1 的写入不会碰到 b2
        let b2Result = try progress.updateLocator(
            bookID: "b2",
            locator: locator(chapterID: "b2-c0", index: 0, paragraph: 0, offset: 0),
            mode: .read,
            at: 3_000
        )
        let b2Book = try XCTUnwrap(try env.books.fetch(id: "b2"))
        let b2History = try XCTUnwrap(try env.history.fetch(bookID: "b2"))

        let settings = ProgressRepository.ListeningSettings(rate: 1.5, voiceID: "com.example.voice", autoNext: false, timerMinutes: 30)
        let result = try progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c0", index: 0, paragraph: 1, offset: 2),
            mode: .listen,
            at: 5_000,
            listeningSettings: settings
        )

        // 解析结果：p1 段前 4 个 UTF-16 码元 + 段内偏移 2 = 6 / 14；percent = (0 + 6/14) / 3 = 1/7
        let expectedLocator = ReadingLocator(chapterID: "b1-c0", chapterIndex: 0, paragraphIndex: 1, utf16Offset: 2)
        XCTAssertEqual(result.locator, expectedLocator)
        XCTAssertEqual(result.resolved.chapterTitle, "第1章 测试")
        XCTAssertEqual(result.resolved.totalChapters, 3)
        XCTAssertEqual(result.percent, 1.0 / 7.0, accuracy: 1e-12)
        XCTAssertEqual(result.bookLastOpenedAt, 5_000)

        // 1) reading_progress
        let reading = try XCTUnwrap(try progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertEqual(reading.bookID, "b1")
        XCTAssertEqual(reading.chapterID, "b1-c0")
        XCTAssertEqual(reading.chapterIndex, 0)
        XCTAssertEqual(reading.paragraphIndex, 1)
        XCTAssertEqual(reading.charOffset, 2)
        XCTAssertEqual(reading.percent, 1.0 / 7.0, accuracy: 1e-12)
        XCTAssertEqual(reading.lastMode, .listen)
        XCTAssertEqual(reading.updatedAt, 5_000)
        XCTAssertEqual(reading.locator, expectedLocator)
        XCTAssertEqual(result.readingProgress, reading)

        // 2) listening_progress：位置镜像与 reading_progress 完全一致，设置与 last_played_at 一并落库
        let listening = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(listening.bookID, "b1")
        XCTAssertEqual(listening.chapterID, "b1-c0")
        XCTAssertEqual(listening.chapterIndex, 0)
        XCTAssertEqual(listening.paragraphIndex, 1)
        XCTAssertEqual(listening.charOffset, 2)
        XCTAssertEqual(listening.locator, reading.locator, "听书位置镜像必须与 reading_progress 相同")
        XCTAssertEqual(listening.rate, 1.5)
        XCTAssertEqual(listening.voiceID, "com.example.voice")
        XCTAssertFalse(listening.autoNext)
        XCTAssertEqual(listening.timerMinutes, 30)
        XCTAssertEqual(listening.lastPlayedAt, 5_000, "listen 模式更新 last_played_at")
        XCTAssertEqual(listening.updatedAt, 5_000)
        XCTAssertEqual(result.listeningProgress, listening)

        // 3) book.last_opened_at：只改这一列，updated_at 等不变
        let updatedBook = try XCTUnwrap(try env.books.fetch(id: "b1"))
        XCTAssertEqual(updatedBook.lastOpenedAt, 5_000)
        XCTAssertEqual(updatedBook.updatedAt, 1_000, "updateLocator 不改 book.updated_at")
        XCTAssertEqual(updatedBook.createdAt, 1_000)
        XCTAssertEqual(updatedBook.title, "测试书")
        XCTAssertEqual(updatedBook.totalChapters, 3)

        // 4) reading_history：每书一行，章节快照取库中标题
        let history = try XCTUnwrap(try env.history.fetch(bookID: "b1"))
        XCTAssertFalse(history.id.isEmpty)
        XCTAssertEqual(history.bookID, "b1")
        XCTAssertEqual(history.chapterID, "b1-c0")
        XCTAssertEqual(history.chapterIndex, 0)
        XCTAssertEqual(history.chapterTitle, "第1章 测试")
        XCTAssertEqual(history.readAt, 5_000)
        XCTAssertEqual(result.history, history)
        XCTAssertEqual(try env.history.count(), 2)

        // b2 的四类数据完全未受影响
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b2"), b2Result.readingProgress)
        XCTAssertEqual(try progress.fetchListeningProgress(bookID: "b2"), b2Result.listeningProgress)
        XCTAssertEqual(try env.history.fetch(bookID: "b2"), b2History)
        XCTAssertEqual(try env.books.fetch(id: "b2"), b2Book)
    }

    // MARK: - 2. 段落与偏移夹取、段尾归到下一段开头、百分比

    func testUpdateLocatorClampsParagraphAndOffsetAndMovesParagraphEndToNextStart() throws {
        let env = try makeEnv()
        let lengths = Paragraphs.split(sampleContent).map { $0.utf16.count }
        XCTAssertEqual(lengths, [4, 6, 4], "夹具段落长度：4 / 6 / 4，合计 14")

        var clock = 1_000.0
        func call(paragraph: Int, offset: Int) throws -> ProgressRepository.LocatorUpdateResult {
            clock += 100
            return try env.progress.updateLocator(
                bookID: "b1",
                locator: locator(chapterID: "b1-c0", index: 0, paragraph: paragraph, offset: offset),
                mode: .read,
                at: clock
            )
        }

        // (请求段落, 请求偏移) → (期望段落, 期望偏移, 期望 percent)
        let cases: [(requestedParagraph: Int, requestedOffset: Int, expectedParagraph: Int, expectedOffset: Int, expectedPercent: Double)] = [
            (99, 0, 2, 0, 5.0 / 21.0),     // 段落越界 → 夹到末段（段前 10/14，percent = (0 + 5/7) / 3）
            (0, 999, 1, 0, 2.0 / 21.0),    // 偏移越界夹到段尾 → 段尾归到下一段开头（4/14 → /3）
            (1, 999, 2, 0, 5.0 / 21.0),    // 同上，从第 2 段段尾进入第 3 段
            (2, 999, 2, 4, 1.0 / 3.0),     // 末段段尾无下一段：停在末尾（章内 within = 1，percent = (0 + 1) / 3）
            (-3, -9, 0, 0, 0.0),           // 负值 → 夹到 0
            (0, 6, 1, 0, 2.0 / 21.0),      // 偏移超过段长 → 夹到段尾并归到下一段开头
            (0, 4, 1, 0, 2.0 / 21.0),      // 偏移恰等于段尾 → 下一段开头
            (1, 3, 1, 3, 1.0 / 6.0),       // 段内合法偏移：(4 + 3) / 14 = 0.5 → /3
            (2, 0, 2, 0, 5.0 / 21.0),      // 末段开头
        ]

        for item in cases {
            let result = try call(paragraph: item.requestedParagraph, offset: item.requestedOffset)
            let message = "请求 p=\(item.requestedParagraph) off=\(item.requestedOffset)"
            let expected = ReadingLocator(
                chapterID: "b1-c0",
                chapterIndex: 0,
                paragraphIndex: item.expectedParagraph,
                utf16Offset: item.expectedOffset
            )
            XCTAssertEqual(result.locator, expected, message)
            XCTAssertEqual(result.percent, item.expectedPercent, accuracy: 1e-12, message)
            XCTAssertEqual(result.readingProgress.locator, expected, message)
            XCTAssertEqual(result.listeningProgress.locator, expected, message)
            XCTAssertEqual(result.history.chapterID, "b1-c0", message)
            XCTAssertEqual(result.history.chapterTitle, "第1章 测试", message)
            XCTAssertEqual(try env.progress.fetchReadingProgress(bookID: "b1"), result.readingProgress, message)
            XCTAssertEqual(try env.progress.fetchListeningProgress(bookID: "b1"), result.listeningProgress, message)
            XCTAssertEqual(try env.history.fetch(bookID: "b1"), result.history, message)
        }
    }

    // MARK: - 3. 章节夹取与「章节不存在回退最近章节」

    func testUpdateLocatorClampsChapterIndexAndFallsBackToNearestChapterWhenChapterMissing() throws {
        let env = try makeEnv()

        // 只读解析：不写任何表
        let preview = try env.progress.resolvedLocator(
            bookID: "b1",
            locator: locator(chapterID: "gone", index: 99, paragraph: 2, offset: 3)
        )
        XCTAssertEqual(preview.locator, ReadingLocator(chapterID: "b1-c2", chapterIndex: 2, paragraphIndex: 0, utf16Offset: 0))
        XCTAssertEqual(preview.percent, 2.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(preview.chapterTitle, "第3章 测试")
        XCTAssertEqual(preview.totalChapters, 3)
        XCTAssertNil(try env.progress.fetchReadingProgress(bookID: "b1"), "resolvedLocator 不写库")
        XCTAssertNil(try env.progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(try env.history.count(), 0)
        XCTAssertNil(try env.books.fetch(id: "b1")?.lastOpenedAt)

        var clock = 1_000.0
        // (请求章节 id, 请求章序, 请求段落, 请求偏移) → (期望章节 id, 期望章序, 期望段落, 期望偏移, 期望 percent, 期望标题)
        let cases: [(String, Int, Int, Int, String, Int, Int, Int, Double, String)] = [
            ("b1-c0", 99, 1, 2, "b1-c0", 0, 1, 2, 1.0 / 7.0, "第1章 测试"),   // id 命中：以库中 idx 为准，段落偏移照用
            ("gone", 99, 2, 3, "b1-c2", 2, 0, 0, 2.0 / 3.0, "第3章 测试"),    // 章节不存在 → 章序夹到末章，段落偏移归零
            ("gone", -5, 2, 3, "b1-c0", 0, 0, 0, 0.0, "第1章 测试"),          // 章序为负 → 夹到 0，段落偏移归零
            ("gone", 1, 2, 3, "b1-c1", 1, 0, 0, 1.0 / 3.0, "第2章 测试"),     // 章序 1 合法 → 第 2 章，段落偏移归零
            ("b2-c0", 0, 1, 2, "b1-c0", 0, 0, 0, 0.0, "第1章 测试"),          // 别的书的章节 → 不属于本书，按章序回退
            ("", 0, 1, 2, "b1-c0", 0, 0, 0, 0.0, "第1章 测试"),               // 空章节 id → 按章序回退
        ]

        for item in cases {
            clock += 100
            let result = try env.progress.updateLocator(
                bookID: "b1",
                locator: locator(chapterID: item.0, index: item.1, paragraph: item.2, offset: item.3),
                mode: .read,
                at: clock
            )
            let message = "请求 chapterID=\(item.0) index=\(item.1) p=\(item.2) off=\(item.3)"
            let expected = ReadingLocator(
                chapterID: item.4,
                chapterIndex: item.5,
                paragraphIndex: item.6,
                utf16Offset: item.7
            )
            XCTAssertEqual(result.locator, expected, message)
            XCTAssertEqual(result.percent, item.8, accuracy: 1e-12, message)
            XCTAssertEqual(result.resolved.chapterTitle, item.9, message)
            XCTAssertEqual(result.readingProgress.chapterID, item.4, message)
            XCTAssertEqual(result.readingProgress.chapterIndex, item.5, message)
            XCTAssertEqual(result.readingProgress.paragraphIndex, item.6, message)
            XCTAssertEqual(result.readingProgress.charOffset, item.7, message)
            XCTAssertEqual(result.listeningProgress.locator, expected, message)
            XCTAssertEqual(result.history.chapterID, item.4, message)
            XCTAssertEqual(result.history.chapterIndex, item.5, message)
            XCTAssertEqual(result.history.chapterTitle, item.9, message)
            XCTAssertEqual(try env.history.count(), 1, message)
            XCTAssertEqual(try env.history.fetch(bookID: "b1"), result.history, message)
        }
    }

    // MARK: - 4. 章节没有缓存正文：段落与偏移归零，只按章序估算百分比

    func testUpdateLocatorWithoutCacheResetsParagraphAndOffset() throws {
        let env = try makeEnv()

        // b1-c1 尚未缓存：请求的段落/偏移被归零，percent = 1 / 3
        let first = try env.progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c1", index: 1, paragraph: 2, offset: 5),
            mode: .read,
            at: 100
        )
        XCTAssertEqual(first.locator, ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 0))
        XCTAssertEqual(first.percent, 1.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(first.listeningProgress.locator, first.locator)

        // 写入单段正文「只有一段。」（5 个 UTF-16 码元）：偏移越界夹到段尾，末段无下一段，不再跳转
        let cached = try env.cache.store(chapterID: "b1-c1", content: "只有一段。", at: 200)
        XCTAssertEqual(cached.charCount, 5)
        let second = try env.progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c1", index: 1, paragraph: 5, offset: 99),
            mode: .read,
            at: 300
        )
        XCTAssertEqual(second.locator, ReadingLocator(chapterID: "b1-c1", chapterIndex: 1, paragraphIndex: 0, utf16Offset: 5))
        XCTAssertEqual(second.percent, 2.0 / 3.0, accuracy: 1e-12, "章内读完：within = 1.0 → (1 + 1) / 3")
    }

    // MARK: - 5. 听书设置的默认值、随模式更新与跨模式保留

    func testUpdateLocatorDefaultsListeningSettingsAndPreservesThemAcrossModes() throws {
        let env = try makeEnv()
        let progress = env.progress
        let target = locator(chapterID: "b1-c0", index: 0, paragraph: 0, offset: 0)

        // 首次写入为 read 模式、未给设置：听书行用默认值创建，last_played_at 为 nil
        _ = try progress.updateLocator(bookID: "b1", locator: target, mode: .read, at: 100)
        let first = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(first.rate, 1.0)
        XCTAssertNil(first.voiceID)
        XCTAssertTrue(first.autoNext)
        XCTAssertNil(first.timerMinutes)
        XCTAssertNil(first.lastPlayedAt, "read 模式不写 last_played_at")
        XCTAssertEqual(first.updatedAt, 100)
        XCTAssertEqual(first.locator, target)
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b1")?.lastMode, .read)

        // listen 模式 + 显式设置：设置落库，last_played_at = 200
        let settings = ProgressRepository.ListeningSettings(rate: 1.25, voiceID: "v1", autoNext: false, timerMinutes: 60)
        _ = try progress.updateLocator(bookID: "b1", locator: target, mode: .listen, at: 200, listeningSettings: settings)
        let second = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(second.rate, 1.25)
        XCTAssertEqual(second.voiceID, "v1")
        XCTAssertFalse(second.autoNext)
        XCTAssertEqual(second.timerMinutes, 60)
        XCTAssertEqual(second.lastPlayedAt, 200)
        XCTAssertEqual(second.updatedAt, 200)
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b1")?.lastMode, .listen)

        // 回到 read 模式、不给设置：设置保留，last_played_at 停在 200，updated_at 更新
        _ = try progress.updateLocator(bookID: "b1", locator: target, mode: .read, at: 300)
        let third = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(third.rate, 1.25)
        XCTAssertEqual(third.voiceID, "v1")
        XCTAssertFalse(third.autoNext)
        XCTAssertEqual(third.timerMinutes, 60)
        XCTAssertEqual(third.lastPlayedAt, 200, "read 模式保留原 last_played_at")
        XCTAssertEqual(third.updatedAt, 300)
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b1")?.lastMode, .read)

        // 再回 listen 模式、不给设置：设置仍保留，last_played_at 前进到 400
        _ = try progress.updateLocator(bookID: "b1", locator: target, mode: .listen, at: 400)
        let fourth = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertEqual(fourth.rate, 1.25)
        XCTAssertEqual(fourth.voiceID, "v1")
        XCTAssertFalse(fourth.autoNext)
        XCTAssertEqual(fourth.timerMinutes, 60)
        XCTAssertEqual(fourth.lastPlayedAt, 400)
        XCTAssertEqual(fourth.updatedAt, 400)
    }

    // MARK: - 6. 设置校验与输入错误：不留下部分写入

    func testUpdateLocatorValidationFailuresAndMissingTargetsLeaveNothingBehind() throws {
        let env = try makeEnv()
        let progress = env.progress
        let target = locator(chapterID: "b1-c0", index: 0, paragraph: 0, offset: 0)

        // 语速越界 / NaN / 无穷
        for rate in [0.49, 2.01, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertThrowsError(
                try progress.updateLocator(
                    bookID: "b1",
                    locator: target,
                    mode: .listen,
                    at: 100,
                    listeningSettings: ProgressRepository.ListeningSettings(rate: rate)
                )
            ) { error in
                assertValidationError(error, pointer: "listening.rate")
            }
        }
        // 定时档位不在 15 / 30 / 60
        for minutes in [0, 10, 45, 90] {
            XCTAssertThrowsError(
                try progress.updateLocator(
                    bookID: "b1",
                    locator: target,
                    mode: .listen,
                    at: 100,
                    listeningSettings: ProgressRepository.ListeningSettings(timerMinutes: minutes)
                )
            ) { error in
                assertValidationError(error, pointer: "listening.timerMinutes")
            }
        }

        // 全部被拒后：四张表都没有任何该书的残留
        XCTAssertNil(try progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertNil(try progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertNil(try env.history.fetch(bookID: "b1"))
        XCTAssertNil(try env.books.fetch(id: "b1")?.lastOpenedAt)

        // 合法边界值：rate 0.5 / 2.0，timer 15 / 30 / 60
        let low = try progress.updateLocator(
            bookID: "b1",
            locator: target,
            mode: .listen,
            at: 500,
            listeningSettings: ProgressRepository.ListeningSettings(rate: 0.5, voiceID: "v", autoNext: true, timerMinutes: 15)
        )
        XCTAssertEqual(low.listeningProgress.rate, 0.5)
        XCTAssertEqual(low.listeningProgress.timerMinutes, 15)
        let high = try progress.updateLocator(
            bookID: "b1",
            locator: target,
            mode: .listen,
            at: 600,
            listeningSettings: ProgressRepository.ListeningSettings(rate: 2.0, voiceID: "v", autoNext: true, timerMinutes: 60)
        )
        XCTAssertEqual(high.listeningProgress.rate, 2.0)
        XCTAssertEqual(high.listeningProgress.timerMinutes, 60)

        // 已有进度后，一次校验失败的调用不得改动任何表
        let readingBefore = try progress.fetchReadingProgress(bookID: "b1")
        let listeningBefore = try progress.fetchListeningProgress(bookID: "b1")
        let historyBefore = try env.history.fetch(bookID: "b1")
        XCTAssertThrowsError(
            try progress.updateLocator(
                bookID: "b1",
                locator: locator(chapterID: "b1-c1", index: 1, paragraph: 0, offset: 0),
                mode: .read,
                at: 700,
                listeningSettings: ProgressRepository.ListeningSettings(rate: 9.0)
            )
        ) { error in
            assertValidationError(error, pointer: "listening.rate")
        }
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b1"), readingBefore)
        XCTAssertEqual(try progress.fetchListeningProgress(bookID: "b1"), listeningBefore)
        XCTAssertEqual(try env.history.fetch(bookID: "b1"), historyBefore)
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 600)

        // 书不存在
        XCTAssertThrowsError(try progress.updateLocator(bookID: "missing", locator: target, mode: .read, at: 800)) { error in
            assertNotFoundError(error, entity: "book", id: "missing")
        }
        XCTAssertThrowsError(try progress.resolvedLocator(bookID: "missing", locator: target)) { error in
            assertNotFoundError(error, entity: "book", id: "missing")
        }

        // 书没有任何章节：无法定位，不写任何表
        let emptyBook = makeTestBook(
            id: "b-empty",
            sourceID: "s1",
            totalChapters: 0,
            createdAt: 1_000,
            updatedAt: 1_000
        )
        _ = try env.books.add(emptyBook)
        XCTAssertThrowsError(
            try progress.updateLocator(
                bookID: "b-empty",
                locator: ReadingLocator(chapterID: "", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 0),
                mode: .read,
                at: 800
            )
        ) { error in
            assertValidationError(error, pointer: "chapterID")
        }
        XCTAssertNil(try progress.fetchReadingProgress(bookID: "b-empty"))
        XCTAssertNil(try progress.fetchListeningProgress(bookID: "b-empty"))
        XCTAssertNil(try env.history.fetch(bookID: "b-empty"))
        XCTAssertNil(try env.books.fetch(id: "b-empty")?.lastOpenedAt)
        XCTAssertEqual(try env.history.count(), 1, "只有 b1 有一条历史")
    }

    // MARK: - 7. 历史就地更新（保留 id、每书一行）与后写覆盖

    func testUpdateLocatorUpdatesHistoryInPlaceAndKeepsOneRowPerBook() throws {
        let env = try makeEnv()
        let progress = env.progress

        let first = try progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c0", index: 0, paragraph: 0, offset: 0),
            mode: .read,
            at: 100
        )
        let historyID = first.history.id
        XCTAssertFalse(historyID.isEmpty)
        XCTAssertEqual(first.history.chapterTitle, "第1章 测试")

        let second = try progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c1", index: 1, paragraph: 0, offset: 0),
            mode: .listen,
            at: 200
        )
        XCTAssertEqual(second.history.id, historyID, "同一本书的历史行保留原 id")
        XCTAssertEqual(second.history.chapterID, "b1-c1")
        XCTAssertEqual(second.history.chapterIndex, 1)
        XCTAssertEqual(second.history.chapterTitle, "第2章 测试")
        XCTAssertEqual(second.history.readAt, 200)
        XCTAssertEqual(try env.history.count(), 1)
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 200)

        // 后写覆盖：时间更早的写入同样生效（顺序由调用方的单写者约束保证）
        let third = try progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c2", index: 2, paragraph: 0, offset: 0),
            mode: .read,
            at: 150
        )
        XCTAssertEqual(third.history.id, historyID)
        XCTAssertEqual(third.history.chapterID, "b1-c2")
        XCTAssertEqual(third.history.chapterIndex, 2)
        XCTAssertEqual(third.history.chapterTitle, "第3章 测试")
        XCTAssertEqual(third.history.readAt, 150)
        XCTAssertEqual(try env.history.count(), 1)
        XCTAssertEqual(try env.history.fetchAll().map { $0.bookID }, ["b1"])
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 150)

        // 书的其他列始终不被 updateLocator 改动
        let book = try XCTUnwrap(try env.books.fetch(id: "b1"))
        XCTAssertEqual(book.createdAt, 1_000)
        XCTAssertEqual(book.updatedAt, 1_000)
        XCTAssertEqual(book.title, "测试书")
        XCTAssertEqual(book.totalChapters, 3)
    }

    // MARK: - 8. 事务中途失败：四张表一起回滚

    func testUpdateLocatorRollsBackAllWritesWhenHistoryWriteFails() throws {
        let env = try makeEnv()
        let target = locator(chapterID: "b1-c0", index: 0, paragraph: 1, offset: 2)

        // 用触发器让历史的插入/更新失败：此时 reading_progress、listening_progress、book.last_opened_at 已先后写入
        try env.database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_history_insert BEFORE INSERT ON reading_history BEGIN SELECT RAISE(ABORT, 'boom'); END")
            try db.execute(sql: "CREATE TRIGGER fail_history_update BEFORE UPDATE ON reading_history BEGIN SELECT RAISE(ABORT, 'boom'); END")
        }

        XCTAssertThrowsError(
            try env.progress.updateLocator(
                bookID: "b1",
                locator: target,
                mode: .listen,
                at: 5_000,
                listeningSettings: ProgressRepository.ListeningSettings(rate: 1.5)
            )
        ) { error in
            assertConstraintStorageError(error)
        }

        // 整笔回滚：进度、听书进度、last_opened_at、历史都没有留下
        XCTAssertNil(try env.progress.fetchReadingProgress(bookID: "b1"))
        XCTAssertNil(try env.progress.fetchListeningProgress(bookID: "b1"))
        XCTAssertNil(try env.history.fetch(bookID: "b1"))
        XCTAssertNil(try env.books.fetch(id: "b1")?.lastOpenedAt)
        XCTAssertEqual(try env.cache.count(), 1, "与本次写入无关的既有数据不受影响")
        XCTAssertEqual(try env.history.count(), 0)

        // 移除触发器后重试成功
        try env.database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER fail_history_insert")
            try db.execute(sql: "DROP TRIGGER fail_history_update")
        }
        let retried = try env.progress.updateLocator(
            bookID: "b1",
            locator: target,
            mode: .listen,
            at: 5_000,
            listeningSettings: ProgressRepository.ListeningSettings(rate: 1.5)
        )
        XCTAssertEqual(retried.locator, target)
        XCTAssertEqual(retried.readingProgress.updatedAt, 5_000)
        XCTAssertEqual(retried.listeningProgress.updatedAt, 5_000)
        XCTAssertEqual(try env.history.count(), 1)
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 5_000)
    }

    // MARK: - 9. updateListeningSettings：只改设置、补镜像、不动其它表

    func testUpdateListeningSettingsUpdatesOnlySettingsAndRestoresMissingMirror() throws {
        let env = try makeEnv()
        let progress = env.progress

        // 还没有任何进度：notFound(reading_progress)
        XCTAssertThrowsError(
            try progress.updateListeningSettings(bookID: "b1", settings: .init(rate: 1.2), at: 100)
        ) { error in
            assertNotFoundError(error, entity: "reading_progress", id: "b1")
        }
        XCTAssertNil(try progress.fetchListeningProgress(bookID: "b1"))

        let baseline = try progress.updateLocator(
            bookID: "b1",
            locator: locator(chapterID: "b1-c0", index: 0, paragraph: 1, offset: 2),
            mode: .read,
            at: 100,
            listeningSettings: ProgressRepository.ListeningSettings(rate: 1.5, voiceID: "v", autoNext: false, timerMinutes: 30)
        )
        XCTAssertNil(baseline.listeningProgress.lastPlayedAt)

        // 非法设置：校验失败，听书行不变
        XCTAssertThrowsError(
            try progress.updateListeningSettings(bookID: "b1", settings: .init(rate: 3.0), at: 150)
        ) { error in
            assertValidationError(error, pointer: "listening.rate")
        }
        XCTAssertThrowsError(
            try progress.updateListeningSettings(bookID: "b1", settings: .init(timerMinutes: 20), at: 150)
        ) { error in
            assertValidationError(error, pointer: "listening.timerMinutes")
        }
        XCTAssertEqual(try progress.fetchListeningProgress(bookID: "b1"), baseline.listeningProgress)

        // 合法更新：只改设置列与 updated_at；位置镜像、last_played_at、reading_progress、历史、last_opened_at 都不变
        let updated = try progress.updateListeningSettings(
            bookID: "b1",
            settings: ProgressRepository.ListeningSettings(rate: 0.75, voiceID: "v2", autoNext: true, timerMinutes: 15),
            at: 200
        )
        XCTAssertEqual(updated.rate, 0.75)
        XCTAssertEqual(updated.voiceID, "v2")
        XCTAssertTrue(updated.autoNext)
        XCTAssertEqual(updated.timerMinutes, 15)
        XCTAssertNil(updated.lastPlayedAt, "改设置不算实际播放")
        XCTAssertEqual(updated.updatedAt, 200)
        XCTAssertEqual(updated.locator, baseline.locator, "只改设置，不改位置镜像")
        XCTAssertEqual(try progress.fetchListeningProgress(bookID: "b1"), updated)
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b1"), baseline.readingProgress)
        XCTAssertEqual(try env.history.fetch(bookID: "b1"), baseline.history)
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 100, "改设置不动 last_opened_at")

        // 镜像行缺失（例如外部工具删了行）：用 reading_progress 的位置补齐镜像
        try env.database.writer.write { db in
            try db.execute(sql: "DELETE FROM listening_progress WHERE book_id = 'b1'")
        }
        XCTAssertNil(try progress.fetchListeningProgress(bookID: "b1"))
        let restored = try progress.updateListeningSettings(
            bookID: "b1",
            settings: ProgressRepository.ListeningSettings(rate: 1.1, voiceID: nil, autoNext: true, timerMinutes: nil),
            at: 300
        )
        XCTAssertEqual(restored.locator, baseline.locator, "补齐的镜像与 reading_progress 当前定位一致")
        XCTAssertEqual(restored.rate, 1.1)
        XCTAssertNil(restored.voiceID)
        XCTAssertTrue(restored.autoNext)
        XCTAssertNil(restored.timerMinutes)
        XCTAssertNil(restored.lastPlayedAt)
        XCTAssertEqual(restored.updatedAt, 300)
        XCTAssertEqual(try progress.fetchReadingProgress(bookID: "b1"), baseline.readingProgress, "reading_progress 不受影响")
        XCTAssertEqual(try env.history.fetch(bookID: "b1"), baseline.history)
        XCTAssertEqual(try env.books.fetch(id: "b1")?.lastOpenedAt, 100)
    }
}
