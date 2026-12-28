import XCTest
@testable import NovelKit

/// M5 性能与存储压测（设计方案 §M5 验收第 2 条）：
/// 1. 导入 50 个源的批量包在 2 秒内完成校验（纯函数，不联网）；
/// 2. 2000 章目录的插入与读取；
/// 3. 100 轮缓存 / 清理 / 淘汰循环后占用不超上限、章节状态与缓存表一致、`quick_check` 通过；
/// 4. 连续快速切章 50 次后数据库最终进度等于最后一次可见位置、无旧写入回滚、`quick_check` 通过。
///
/// 说明：本文件全部在内存数据库上运行，不发起任何网络请求；UI 滚动流畅度需真机验收（见 docs/M5-验收记录.md）。
final class StressTests: XCTestCase {

    // MARK: - 辅助

    private func makeDatabase() throws -> AppDatabase {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database)
        return database
    }

    /// 50 个源全过校验的批量包 JSON 文本（以示例夹具为模板，仅改 `id` 与 `name`）。
    private func makeFiftySourceBatchText() throws -> String {
        let template = try SourceTestSupport.exampleDictionary()
        var sources: [[String: Any]] = []
        sources.reserveCapacity(50)
        for index in 0..<50 {
            var object = template
            object["id"] = "stress-\(index)"
            object["name"] = "压测书源 \(index)"
            sources.append(object)
        }
        let package: [String: Any] = [
            "format": "novelreader.sources",
            "version": 1,
            "exportedAt": "2026-12-28T00:00:00Z",
            "sources": sources,
        ]
        return try SourceTestSupport.jsonString(package)
    }

    // MARK: - 1. 50 源批量包校验

    func testBatchValidationOfFiftySourcesCompletesWithinTwoSeconds() throws {
        // 空库（不预置书源）：导入后库里应恰好是这一批 50 条
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)
        XCTAssertTrue(try repository.allIDs().isEmpty)
        let text = try makeFiftySourceBatchText()

        let started = ProcessInfo.processInfo.systemUptime
        let preview = try repository.previewImport(jsonText: text)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        print("[Stress] 50 源批量包校验耗时：\(elapsed)s")

        XCTAssertTrue(preview.isBatch)
        XCTAssertTrue(preview.isValid, "50 源批量包不应有校验错误：\(preview.issues.prefix(3))")
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertTrue(preview.duplicateIDs.isEmpty)
        XCTAssertTrue(preview.conflictingIDs.isEmpty)
        XCTAssertEqual(preview.sources.count, 50)
        XCTAssertEqual(preview.ids, (0..<50).map { "stress-\($0)" })
        XCTAssertLessThan(elapsed, 2.0, "50 源批量包校验耗时 \(elapsed) 秒，超过 2 秒上限")

        // 校验通过后整批导入，单事务落库 50 条
        let result = try repository.importSources(from: preview, replaceExisting: false, now: 2_000)
        XCTAssertEqual(result.insertedIDs.count, 50)
        XCTAssertTrue(result.replacedIDs.isEmpty)
        XCTAssertEqual(try repository.allIDs().count, 50)
        XCTAssertTrue(try database.quickCheck())
    }

    // MARK: - 2. 2000 章目录

    func testTwoThousandChapterCatalogInsertAndFetch() throws {
        let database = try makeDatabase()
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)

        let chapterCount = 2_000
        let book = makeTestBook(id: "big", title: "两千章大目录", totalChapters: chapterCount)
        let input = makeTestChapters(bookID: "big", count: chapterCount)

        let insertStarted = ProcessInfo.processInfo.systemUptime
        try books.add(book, chapters: input)
        let insertElapsed = ProcessInfo.processInfo.systemUptime - insertStarted

        let fetchStarted = ProcessInfo.processInfo.systemUptime
        let fetched = try chapters.fetch(bookID: "big")
        let fetchElapsed = ProcessInfo.processInfo.systemUptime - fetchStarted

        XCTAssertEqual(fetched.count, chapterCount)
        XCTAssertEqual(try chapters.count(bookID: "big"), chapterCount)
        XCTAssertEqual(fetched.map(\.index), Array(0..<chapterCount))
        XCTAssertEqual(fetched.first?.id, "big-c0")
        XCTAssertEqual(fetched.first?.title, "第1章 测试")
        XCTAssertEqual(fetched.last?.id, "big-c1999")
        XCTAssertEqual(fetched.last?.title, "第2000章 测试")
        XCTAssertTrue(fetched.allSatisfy { $0.cacheState == ChapterCacheState.none })

        // 首页 / 末页抽样访问与按 URL 反查
        XCTAssertEqual(try chapters.fetch(id: "big-c0")?.index, 0)
        XCTAssertEqual(try chapters.fetch(id: "big-c1999")?.index, 1999)
        XCTAssertEqual(
            try chapters.fetch(bookID: "big", url: "https://books.example.com/chapter/big/1999")?.id,
            "big-c1999"
        )
        XCTAssertEqual(try books.fetch(id: "big")?.totalChapters, chapterCount)

        XCTAssertTrue(try database.quickCheck())
        print("[Stress] 2000 章目录：插入 \(insertElapsed)s，读取 \(fetchElapsed)s")
    }

    // MARK: - 3. 100 轮缓存 / 清理 / 淘汰

    func testHundredRoundsOfCacheClearAndEvictionKeepStateConsistent() throws {
        let database = try makeDatabase()
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let caches = CacheRepository(writer: database.writer)
        let service = CacheService(writer: database.writer)

        let chapterCount = 100
        let content = String(repeating: "a", count: 100) // 纯 ASCII：100 字符 = 100 字节 = cachedChars
        let unitBytes = 100
        let maxBytes = 500

        try books.add(
            makeTestBook(id: "stress", title: "压测书", totalChapters: chapterCount),
            chapters: makeTestChapters(bookID: "stress", count: chapterCount)
        )

        func assertFullConsistency(file: StaticString = #filePath, line: UInt = #line) throws {
            let stats = try service.statistics()
            var cachedCount = 0
            for index in 0..<chapterCount {
                let chapterID = "stress-c\(index)"
                let chapter = try XCTUnwrap(try chapters.fetch(id: chapterID), file: file, line: line)
                let cached = try caches.fetch(chapterID: chapterID)
                if cached != nil {
                    cachedCount += 1
                    XCTAssertEqual(chapter.cacheState, .cached, "章节 \(chapterID) 有缓存行但状态不是 cached", file: file, line: line)
                    XCTAssertEqual(chapter.cachedChars, unitBytes, file: file, line: line)
                    XCTAssertNotNil(chapter.cachedAt, file: file, line: line)
                } else {
                    XCTAssertEqual(chapter.cacheState, ChapterCacheState.none, "章节 \(chapterID) 无缓存行但状态不是 none", file: file, line: line)
                    XCTAssertEqual(chapter.cachedChars, 0, file: file, line: line)
                    XCTAssertNil(chapter.cachedAt, file: file, line: line)
                }
            }
            XCTAssertEqual(cachedCount, stats.cachedChapterCount, file: file, line: line)
            XCTAssertEqual(cachedCount * unitBytes, stats.totalBytes, file: file, line: line)
            // 有缓存行时只涉及这一本书，全部清空后 bookCount 回到 0
            XCTAssertEqual(stats.bookCount, cachedCount > 0 ? 1 : 0, file: file, line: line)
        }

        var totalEvicted = 0
        var totalCleared = 0

        for round in 0..<100 {
            let chapterID = "stress-c\(round)"
            let timestamp = Double(1_000 + round * 10)
            try caches.store(chapterID: chapterID, content: content, at: timestamp)

            let eviction = try service.enforceLimit(maxBytes: maxBytes)
            totalEvicted += eviction.evictedChapterIDs.count

            // 每章恰好 100 字节：淘汰字节数 = 淘汰章数 × 100，且清理后不超上限
            XCTAssertEqual(
                eviction.bytesBefore - eviction.bytesAfter,
                eviction.evictedChapterIDs.count * unitBytes,
                "第 \(round) 轮淘汰字节数与淘汰章数不符"
            )
            XCTAssertLessThanOrEqual(eviction.bytesAfter, maxBytes, "第 \(round) 轮淘汰后超过上限")
            XCTAssertEqual(eviction.bytesBefore, eviction.bytesAfter + eviction.evictedChapterIDs.count * unitBytes)

            let stats = try service.statistics()
            XCTAssertEqual(stats.totalBytes, eviction.bytesAfter, "第 \(round) 轮统计字节数与淘汰结果不一致")
            XCTAssertEqual(stats.cachedChapterCount, eviction.remainingCount, "第 \(round) 轮统计章数与淘汰结果不一致")
            XCTAssertLessThanOrEqual(stats.totalBytes, maxBytes)
            XCTAssertEqual(try caches.totalBytes(), stats.totalBytes)

            // 本轮刚写入的章节一定还在（它是最近访问的，且本轮只淘汰最旧的）
            let current = try XCTUnwrap(try chapters.fetch(id: chapterID))
            XCTAssertEqual(current.cacheState, .cached, "第 \(round) 轮刚缓存的章节不应被淘汰或状态错乱")

            // 每 10 轮做一次整书清理，并做全量一致性核对
            if round % 10 == 9 {
                let cleared = try service.clear(bookID: "stress")
                totalCleared += cleared
                XCTAssertEqual(cleared, eviction.remainingCount, "第 \(round) 轮整书清理数量应等于淘汰后的剩余章数")

                let afterClear = try service.statistics()
                XCTAssertEqual(afterClear.cachedChapterCount, 0)
                XCTAssertEqual(afterClear.totalBytes, 0)
                XCTAssertEqual(afterClear.bookCount, 0)
                XCTAssertEqual(try caches.totalBytes(), 0)
                try assertFullConsistency()
            }
        }

        XCTAssertGreaterThan(totalEvicted, 0, "100 轮中应发生过 LRU 淘汰")
        XCTAssertGreaterThan(totalCleared, 0, "100 轮中应发生过整书清理")
        try assertFullConsistency()
        XCTAssertTrue(try database.quickCheck())
        XCTAssertEqual(try books.count(), 1)
    }

    // MARK: - 4. 连续快速切章 50 次

    func testFiftyRapidChapterSwitchesEndWithLastVisibleLocator() throws {
        let database = try makeDatabase()
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let caches = CacheRepository(writer: database.writer)
        let progress = ProgressRepository(writer: database.writer)
        let history = HistoryRepository(writer: database.writer)

        let chapterCount = 50
        try books.add(
            makeTestBook(id: "flip", title: "快速切章", totalChapters: chapterCount),
            chapters: makeTestChapters(bookID: "flip", count: chapterCount)
        )
        // 每章 3 段、每段 10 个 UTF-16 码元；切章目标段落与偏移都落在段内，规整后与请求一致
        let content = [
            String(repeating: "甲", count: 10),
            String(repeating: "乙", count: 10),
            String(repeating: "丙", count: 10),
        ].joined(separator: "\n")
        for index in 0..<chapterCount {
            try caches.store(chapterID: "flip-c\(index)", content: content, at: 5_000)
        }

        var lastLocator = ReadingLocator(chapterID: "flip-c0", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 0)
        var lastTimestamp = 0.0
        var lastResult: ProgressRepository.LocatorUpdateResult?

        // 模拟 50 次连续切章（每次写入都是独立事务、时间戳递增，与 UI 串行化后的写入顺序一致）
        for step in 0..<chapterCount {
            let locator = ReadingLocator(
                chapterID: "flip-c\(step)",
                chapterIndex: step,
                paragraphIndex: step % 3,
                utf16Offset: (step * 2) % 10
            )
            let timestamp = 10_000 + Double(step)
            let result = try progress.updateLocator(bookID: "flip", locator: locator, mode: .read, at: timestamp)
            XCTAssertEqual(result.locator, locator, "第 \(step) 次切章后落库位置应与请求一致")
            lastLocator = locator
            lastTimestamp = timestamp
            lastResult = result
        }

        let final = try XCTUnwrap(lastResult)
        XCTAssertEqual(final.locator, lastLocator)
        // 第 50 章（下标 49）、第 2 段（下标 1）、段内偏移 8：章内比例 (10 + 8) / 30 = 0.6，总进度 (49 + 0.6) / 50
        let expectedPercent = (49.0 + 0.6) / 50.0
        XCTAssertEqual(final.percent, expectedPercent, accuracy: 1e-9, "总进度应为 (章序 + 章内比例) / 总章数")
        XCTAssertEqual(final.bookLastOpenedAt, lastTimestamp)

        // 最终数据库进度 = 最后一次可见位置（旧写入没有回滚覆盖）
        let reading = try XCTUnwrap(try progress.fetchReadingProgress(bookID: "flip"))
        XCTAssertEqual(reading.percent, expectedPercent, accuracy: 1e-9)
        XCTAssertEqual(reading.locator, lastLocator)
        XCTAssertEqual(reading.chapterID, "flip-c49")
        XCTAssertEqual(reading.chapterIndex, 49)
        XCTAssertEqual(reading.paragraphIndex, 49 % 3)
        XCTAssertEqual(reading.charOffset, (49 * 2) % 10)
        XCTAssertEqual(reading.lastMode, .read)
        XCTAssertEqual(reading.updatedAt, lastTimestamp)
        XCTAssertEqual(reading, final.readingProgress)

        // 听书进度镜像位置与阅读进度一致
        let listening = try XCTUnwrap(try progress.fetchListeningProgress(bookID: "flip"))
        XCTAssertEqual(listening.locator, lastLocator)
        XCTAssertEqual(listening, final.listeningProgress)

        // 最近阅读指向最后一次切到的章节
        let recent = try XCTUnwrap(try history.fetch(bookID: "flip"))
        XCTAssertEqual(recent.chapterID, "flip-c49")
        XCTAssertEqual(recent.chapterIndex, 49)
        XCTAssertEqual(recent.chapterTitle, "第50章 测试")
        XCTAssertEqual(recent.readAt, lastTimestamp)
        XCTAssertEqual(recent, final.history)

        // 书架 last_opened_at 等于最后一次写入时间
        XCTAssertEqual(try books.fetch(id: "flip")?.lastOpenedAt, lastTimestamp)

        // 章节与缓存未被进度写入破坏
        XCTAssertEqual(try chapters.count(bookID: "flip"), chapterCount)
        XCTAssertEqual(try caches.totalBytes() > 0, true)
        XCTAssertTrue(try database.quickCheck())
    }
}
