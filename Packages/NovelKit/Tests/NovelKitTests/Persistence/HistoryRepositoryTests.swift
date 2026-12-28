import XCTest
import GRDB
@testable import NovelKit

/// 最近阅读仓储验收（M1 批次 2b）。
/// 覆盖：按书 upsert（保留原 id、章节快照取自数据库）、列表排序、notFound 不改动数据、清空只删历史表。
final class HistoryRepositoryTests: XCTestCase {

    private func makeSeeded() throws -> (database: AppDatabase, history: HistoryRepository, chapters: ChapterRepository) {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        try seedTestBook(database, id: "b1", chapterCount: 3)
        try seedTestBook(database, id: "b2", chapterCount: 2)
        return (
            database,
            HistoryRepository(writer: database.writer),
            ChapterRepository(writer: database.writer)
        )
    }

    // MARK: - 1. 每书一行 + 章节快照取自数据库 + 列表排序

    func testRecordUpsertsOneRowPerBookAndUsesChapterSnapshotFromDatabase() throws {
        let env = try makeSeeded()
        let history = env.history

        let first = try history.record(bookID: "b1", chapterID: "b1-c1", readAt: 100)
        XCTAssertFalse(first.id.isEmpty)
        XCTAssertEqual(first.bookID, "b1")
        XCTAssertEqual(first.chapterID, "b1-c1")
        XCTAssertEqual(first.chapterIndex, 1)
        XCTAssertEqual(first.chapterTitle, "第2章 测试")
        XCTAssertEqual(first.readAt, 100)
        XCTAssertEqual(try history.count(), 1)
        XCTAssertEqual(try history.fetch(bookID: "b1"), first)

        // 改动章节标题（模拟库中标题变化）：再次 record 同一本书，保留原 id、快照取库中最新标题
        try env.database.writer.write { db in
            guard var chapter = try Chapter.fetchOne(db, key: "b1-c1") else { return }
            chapter.title = "第2章 改名后"
            try chapter.save(db)
        }
        let second = try history.record(bookID: "b1", chapterID: "b1-c0", readAt: 200)
        XCTAssertEqual(second.id, first.id, "同一本书只保留一行，更新时保留原 id")
        XCTAssertEqual(second.chapterID, "b1-c0")
        XCTAssertEqual(second.chapterIndex, 0)
        XCTAssertEqual(second.chapterTitle, "第1章 测试")
        XCTAssertEqual(second.readAt, 200)
        XCTAssertEqual(try history.count(), 1)
        XCTAssertEqual(try history.fetch(bookID: "b1"), second)

        // 再指回改过名的章节：标题快照跟随数据库
        let third = try history.record(bookID: "b1", chapterID: "b1-c1", readAt: 250)
        XCTAssertEqual(third.id, first.id)
        XCTAssertEqual(third.chapterTitle, "第2章 改名后")
        XCTAssertEqual(third.chapterIndex, 1)

        // 第二本书 + 列表排序（read_at 降序）
        let other = try history.record(bookID: "b2", chapterID: "b2-c0", readAt: 150)
        XCTAssertNotEqual(other.id, first.id)
        XCTAssertEqual(try history.count(), 2)
        XCTAssertEqual(try history.fetchAll().map { $0.bookID }, ["b1", "b2"])
        XCTAssertEqual(try history.fetchAll().first, third)

        // 推进 b2 的时间：排序改变
        let otherLater = try history.record(bookID: "b2", chapterID: "b2-c1", readAt: 300)
        XCTAssertEqual(otherLater.id, other.id)
        XCTAssertEqual(try history.fetchAll().map { $0.bookID }, ["b2", "b1"])
        XCTAssertEqual(try history.fetchAll().map { $0.readAt }, [300, 250])
    }

    // MARK: - 2. notFound 不改动数据

    func testRecordFailsCleanlyForMissingBookOrChapter() throws {
        let env = try makeSeeded()
        let history = env.history

        let existing = try history.record(bookID: "b1", chapterID: "b1-c0", readAt: 100)

        // 书不存在
        XCTAssertThrowsError(try history.record(bookID: "missing", chapterID: "b1-c0", readAt: 200)) { error in
            assertNotFoundError(error, entity: "book", id: "missing")
        }
        // 章节不存在
        XCTAssertThrowsError(try history.record(bookID: "b1", chapterID: "missing", readAt: 200)) { error in
            assertNotFoundError(error, entity: "chapter", id: "missing")
        }
        // 章节属于另一本书
        XCTAssertThrowsError(try history.record(bookID: "b1", chapterID: "b2-c0", readAt: 200)) { error in
            assertNotFoundError(error, entity: "chapter", id: "b2-c0")
        }

        XCTAssertEqual(try history.count(), 1)
        XCTAssertEqual(try history.fetch(bookID: "b1"), existing, "失败的 record 不得改动已有历史")
        XCTAssertNil(try history.fetch(bookID: "b2"))
        XCTAssertNil(try history.fetch(bookID: "missing"))
    }

    // MARK: - 3. 清空只删历史表

    func testClearDeletesOnlyHistoryRows() throws {
        let env = try makeSeeded()
        let history = env.history
        let books = BookRepository(writer: env.database.writer)
        let chapters = env.chapters

        try history.record(bookID: "b1", chapterID: "b1-c0", readAt: 100)
        try history.record(bookID: "b2", chapterID: "b2-c0", readAt: 200)
        let countsBefore = try tableRowCounts(env.database)
        let bookBefore = try books.fetchAll()
        let b1Chapters = try chapters.fetch(bookID: "b1")
        let b2Chapters = try chapters.fetch(bookID: "b2")
        let chaptersBefore = b1Chapters + b2Chapters

        XCTAssertEqual(try history.clear(), 2)
        XCTAssertEqual(try history.count(), 0)
        XCTAssertEqual(try history.fetchAll(), [])
        XCTAssertNil(try history.fetch(bookID: "b1"))
        XCTAssertEqual(try history.clear(), 0, "重复清空返回 0")

        // 除 reading_history 外，其余表行数与内容完全不变
        var expected = countsBefore
        expected["reading_history"] = 0
        XCTAssertEqual(try tableRowCounts(env.database), expected)
        XCTAssertEqual(try books.fetchAll(), bookBefore)
        let b1After = try chapters.fetch(bookID: "b1")
        let b2After = try chapters.fetch(bookID: "b2")
        XCTAssertEqual(b1After + b2After, chaptersBefore)
    }
}
