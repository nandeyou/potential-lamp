import XCTest
import GRDB
@testable import NovelKit

/// v1_initial 迁移与 Record 定义验收（M1 批次 1）。
/// 只依赖内存库与临时文件，不访问网络，可在 macOS / 模拟器直接运行。
final class SchemaV1Tests: XCTestCase {

    // MARK: - 测试夹具

    private func makeSource(id: String = "s1") -> BookSource {
        BookSource(
            id: id,
            name: "示例公开书源",
            enabled: true,
            schemaVersion: 1,
            charset: .utf8,
            queryCharset: .utf8,
            baseURL: "https://books.example.com",
            searchURL: "https://books.example.com/api/search?q={{keyword}}",
            headersJSON: #"{"Accept":"application/json"}"#,
            requestJSON: #"{"timeoutSeconds":15,"retries":1,"minIntervalMs":1000}"#,
            rulesJSON: #"{"search":{},"detail":{},"toc":{},"content":{}}"#,
            rawJSON: #"{"id":"\#(id)","schemaVersion":1}"#,
            createdAt: 1_700_000_000,
            updatedAt: 1_700_000_000
        )
    }

    private func makeBook(id: String = "b1", sourceID: String? = "s1", detailURL: String? = nil) -> Book {
        Book(
            id: id,
            sourceID: sourceID,
            sourceName: "示例公开书源",
            detailURL: detailURL ?? "https://books.example.com/book/\(id)",
            title: "测试书",
            author: "测试作者",
            intro: "测试简介",
            totalChapters: 1,
            latestChapterTitle: "第一章 测试",
            createdAt: 1_700_000_001,
            updatedAt: 1_700_000_001
        )
    }

    private func makeChapter(id: String = "c1", bookID: String = "b1", index: Int = 0, url: String? = nil) -> Chapter {
        Chapter(
            id: id,
            bookID: bookID,
            index: index,
            title: "第\(index + 1)章 测试",
            url: url ?? "https://books.example.com/chapter/\(id)",
            cacheState: .none
        )
    }

    private func makeCache(chapterID: String = "c1", bookID: String = "b1") -> Cache {
        let content = "第一段。\n第二段 😀"
        return Cache(
            chapterID: chapterID,
            bookID: bookID,
            content: content,
            charCount: content.utf16.count,
            byteSize: content.utf8.count,
            contentHash: "hash-\(chapterID)",
            createdAt: 1_700_000_010,
            lastAccessedAt: 1_700_000_011
        )
    }

    private func makeReadingProgress(bookID: String = "b1", chapterID: String = "c1") -> ReadingProgress {
        ReadingProgress(
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: 0,
            paragraphIndex: 1,
            charOffset: 3,
            percent: 0.5,
            lastMode: .listen,
            updatedAt: 1_700_000_020
        )
    }

    private func makeListeningProgress(bookID: String = "b1", chapterID: String = "c1") -> ListeningProgress {
        ListeningProgress(
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: 0,
            paragraphIndex: 1,
            charOffset: 3,
            rate: 1.5,
            voiceID: "com.apple.voice.super-compact.zh-CN.Tingting",
            autoNext: true,
            timerMinutes: 30,
            lastPlayedAt: 1_700_000_021,
            updatedAt: 1_700_000_021
        )
    }

    private func makeHistory(id: String = "h1", bookID: String = "b1", chapterID: String = "c1") -> ReadingHistory {
        ReadingHistory(
            id: id,
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: 0,
            chapterTitle: "第一章 测试",
            readAt: 1_700_000_030
        )
    }

    private func seed(_ database: AppDatabase) throws {
        try database.writer.write { db in
            try self.makeSource().insert(db)
            try self.makeBook().insert(db)
            try self.makeChapter().insert(db)
            try self.makeCache().insert(db)
            try self.makeReadingProgress().insert(db)
            try self.makeListeningProgress().insert(db)
            try self.makeHistory().insert(db)
        }
    }

    private func assertCounts(
        _ database: AppDatabase,
        book: Int,
        chapter: Int,
        cache: Int,
        reading: Int,
        listening: Int,
        history: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try database.writer.read { db in
            XCTAssertEqual(try Book.fetchCount(db), book, "book", file: file, line: line)
            XCTAssertEqual(try Chapter.fetchCount(db), chapter, "chapter", file: file, line: line)
            XCTAssertEqual(try Cache.fetchCount(db), cache, "cache", file: file, line: line)
            XCTAssertEqual(try ReadingProgress.fetchCount(db), reading, "reading_progress", file: file, line: line)
            XCTAssertEqual(try ListeningProgress.fetchCount(db), listening, "listening_progress", file: file, line: line)
            XCTAssertEqual(try ReadingHistory.fetchCount(db), history, "reading_history", file: file, line: line)
        }
    }

    // MARK: - 1. 表 / 索引 / 迁移记录 / 外键开关

    func testMigrationCreatesTablesIndexesAndEnablesForeignKeys() throws {
        let database = try AppDatabase.inMemory()

        let tables = try database.reader.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'grdb_migrations'
                ORDER BY name
                """)
        }
        XCTAssertEqual(tables, [
            "book", "book_source", "cache", "chapter",
            "listening_progress", "reading_history", "reading_progress",
        ])

        let indexes = try database.reader.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'index' AND name LIKE 'idx_%'
                ORDER BY name
                """)
        }
        XCTAssertEqual(indexes, [
            "idx_book_last_opened_at",
            "idx_book_source_enabled",
            "idx_cache_book_id",
            "idx_cache_last_accessed_at",
            "idx_chapter_book_cache_state",
            "idx_reading_history_read_at",
        ])

        let applied = try database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
        }
        XCTAssertEqual(applied, ["v1_initial"])

        let foreignKeysEnabled = try database.reader.read { db in
            try Int.fetchOne(db, sql: "PRAGMA foreign_keys") ?? 0
        }
        XCTAssertEqual(foreignKeysEnabled, 1, "外键约束必须开启")
    }

    // MARK: - 2. 7 张表的 Record 往返一致

    func testRecordsRoundTrip() throws {
        let database = try AppDatabase.inMemory()
        let source = makeSource()
        let book = makeBook()
        let chapter = makeChapter()
        let cache = makeCache()
        let reading = makeReadingProgress()
        let listening = makeListeningProgress()
        let history = makeHistory()

        try database.writer.write { db in
            try source.insert(db)
            try book.insert(db)
            try chapter.insert(db)
            try cache.insert(db)
            try reading.insert(db)
            try listening.insert(db)
            try history.insert(db)
        }

        try database.writer.read { db in
            XCTAssertEqual(try BookSource.fetchOne(db, key: source.id), source)
            XCTAssertEqual(try Book.fetchOne(db, key: book.id), book)
            XCTAssertEqual(try Chapter.fetchOne(db, key: chapter.id), chapter)
            XCTAssertEqual(try Cache.fetchOne(db, key: cache.chapterID), cache)
            XCTAssertEqual(try ReadingProgress.fetchOne(db, key: reading.bookID), reading)
            XCTAssertEqual(try ListeningProgress.fetchOne(db, key: listening.bookID), listening)
            XCTAssertEqual(try ReadingHistory.fetchOne(db, key: history.id), history)
        }

        // 位置镜像与统一位置视图一致
        XCTAssertEqual(reading.locator, listening.locator)
        XCTAssertEqual(reading.locator.utf16Offset, 3)
    }

    // MARK: - 3. 删除书：级联清理

    func testDeletingBookCascadesToChaptersCacheProgressAndHistory() throws {
        let database = try AppDatabase.inMemory()
        try seed(database)

        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM book WHERE id = 'b1'")
        }

        try assertCounts(database, book: 0, chapter: 0, cache: 0, reading: 0, listening: 0, history: 0)
        try database.writer.read { db in
            XCTAssertEqual(try BookSource.fetchCount(db), 1, "删除书不应影响书源")
        }
    }

    // MARK: - 4. 删除书源：书保留、source_id 置空、其余数据不动

    func testDeletingSourceNullsBookSourceIDAndKeepsDependentData() throws {
        let database = try AppDatabase.inMemory()
        try seed(database)

        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM book_source WHERE id = 's1'")
            let book = try Book.fetchOne(db, key: "b1")
            XCTAssertNotNil(book)
            XCTAssertNil(book?.sourceID, "book.source_id 应被外键置为 NULL")
            XCTAssertEqual(book?.sourceName, "示例公开书源", "source_name 快照必须保留")
            XCTAssertEqual(book?.totalChapters, 1)
        }

        try assertCounts(database, book: 1, chapter: 1, cache: 1, reading: 1, listening: 1, history: 1)
    }

    // MARK: - 5. 唯一约束

    func testUniqueConstraints() throws {
        let database = try AppDatabase.inMemory()
        try seed(database)

        // (source_id, detail_url) 重复
        XCTAssertThrowsError(try database.writer.write { db in
            try self.makeBook(id: "b2", sourceID: "s1", detailURL: "https://books.example.com/book/b1").insert(db)
        })

        // (book_id, idx) 重复
        XCTAssertThrowsError(try database.writer.write { db in
            try self.makeChapter(id: "c2", bookID: "b1", index: 0).insert(db)
        })

        // (book_id, url) 重复
        XCTAssertThrowsError(try database.writer.write { db in
            try self.makeChapter(id: "c3", bookID: "b1", index: 1, url: "https://books.example.com/chapter/c1").insert(db)
        })

        // reading_history.book_id 唯一（每书一行）
        XCTAssertThrowsError(try database.writer.write { db in
            try self.makeHistory(id: "h2", bookID: "b1").insert(db)
        })

        // 失败的写入不留下脏数据
        try assertCounts(database, book: 1, chapter: 1, cache: 1, reading: 1, listening: 1, history: 1)

        // 记录 SQLite 的 NULL 语义：source_id 为 NULL 时 (source_id, detail_url) 不冲突。
        // 因此“无源书”的幂等必须由应用层按 detail_url 处理（设计方案 2.3 备注）。
        try database.writer.write { db in
            try self.makeBook(id: "b3", sourceID: nil, detailURL: "https://books.example.com/book/same").insert(db)
            try self.makeBook(id: "b4", sourceID: nil, detailURL: "https://books.example.com/book/same").insert(db)
        }
    }

    // MARK: - 6. CHECK 约束

    func testCheckConstraintsRejectInvalidRows() throws {
        let database = try AppDatabase.inMemory()
        try seed(database)

        // listening_progress.rate 超出 0.5…2.0
        XCTAssertThrowsError(try database.writer.write { db in
            var progress = self.makeListeningProgress()
            progress.rate = 3.0
            try progress.save(db)
        })

        // listening_progress.timer_minutes 只允许 15/30/60
        XCTAssertThrowsError(try database.writer.write { db in
            var progress = self.makeListeningProgress()
            progress.timerMinutes = 45
            try progress.save(db)
        })

        // reading_progress.percent 必须在 0…1
        XCTAssertThrowsError(try database.writer.write { db in
            var progress = self.makeReadingProgress()
            progress.percent = 1.5
            try progress.save(db)
        })

        // 枚举列（Record 层是强类型，只能用 SQL 绕过类型构造非法值）
        XCTAssertThrowsError(try database.writer.write { db in
            try db.execute(sql: "UPDATE chapter SET cache_state = 'bogus' WHERE id = 'c1'")
        })
        XCTAssertThrowsError(try database.writer.write { db in
            try db.execute(sql: "UPDATE reading_progress SET last_mode = 'bogus' WHERE book_id = 'b1'")
        })
        XCTAssertThrowsError(try database.writer.write { db in
            try db.execute(sql: "UPDATE book_source SET charset = 'big5' WHERE id = 's1'")
        })

        // 非法写入全部回滚，原值仍在
        let listening = try database.writer.read { db in
            try ListeningProgress.fetchOne(db, key: "b1")
        }
        XCTAssertEqual(listening?.rate, 1.5)
        XCTAssertEqual(listening?.timerMinutes, 30)
    }

    // MARK: - 7. 文件库：打开 / quick_check / 关闭后重开

    func testFileDatabaseOpenQuickCheckAndReopen() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("NovelKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("novelreader.sqlite")

        let first = try AppDatabase.open(at: url)
        try seed(first)
        XCTAssertTrue(try first.quickCheck())
        try first.close()

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        // 重开：迁移不重复执行、数据仍在、WAL 生效
        let reopened = try AppDatabase.open(at: url)
        defer { try? reopened.close() }

        try reopened.writer.read { db in
            XCTAssertEqual(try Book.fetchCount(db), 1)
            XCTAssertEqual(try Cache.fetchCount(db), 1)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"), ["v1_initial"])
        }
        let journalMode = try reopened.writer.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        XCTAssertEqual(journalMode.lowercased(), "wal")
        XCTAssertTrue(try reopened.quickCheck())
    }
}
