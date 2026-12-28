import XCTest
import GRDB
@testable import NovelKit

/// 书架仓储验收（M1 批次 2a）。
/// 覆盖：加入书架单事务写 Book + Chapters、幂等规则（有 source_id 按 (source_id, detail_url)；无 source_id 按 detail_url）、
/// 校验失败与中途约束失败都不留下脏数据、更新/删除/排序。
final class BookRepositoryTests: XCTestCase {

    // MARK: - 1. 新书 + 章节：一次事务写入

    func testAddNewBookWithChaptersWritesBookAndChapters() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)

        let book = makeTestBook(id: "b1", sourceID: "s1", totalChapters: 3)
        let input = makeTestChapters(bookID: "b1", count: 3)
        // 故意打乱入参顺序：仓储按 idx 排序后写入
        let shuffled = [input[2], input[0], input[1]]

        let result = try books.add(book, chapters: shuffled)
        XCTAssertEqual(result, .inserted(book))
        XCTAssertTrue(result.wasInserted)
        XCTAssertEqual(result.book, book)
        XCTAssertEqual(try books.fetch(id: "b1"), book)
        XCTAssertEqual(try books.count(), 1)
        XCTAssertEqual(try chapters.fetch(bookID: "b1"), input, "章节按 idx 升序保存与返回")
        XCTAssertEqual(try chapters.count(bookID: "b1"), 3)

        // 进度/历史/缓存不在加入书架时创建
        try database.reader.read { db in
            XCTAssertEqual(try ReadingProgress.fetchCount(db), 0)
            XCTAssertEqual(try ListeningProgress.fetchCount(db), 0)
            XCTAssertEqual(try ReadingHistory.fetchCount(db), 0)
            XCTAssertEqual(try Cache.fetchCount(db), 0)
        }
    }

    // MARK: - 2. 有 source_id：按 (source_id, detail_url) 幂等

    func testAddIsIdempotentForSourcedBook() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)

        let original = makeTestBook(id: "b1", sourceID: "s1", title: "原书名")
        let originalChapters = makeTestChapters(bookID: "b1", count: 2)
        XCTAssertEqual(try books.add(original, chapters: originalChapters), .inserted(original))

        // 同一 (source_id, detail_url)：不同 id、不同书名、带不同章节 → 命中已有书，全部忽略
        let duplicate = makeTestBook(id: "b2", sourceID: "s1", detailURL: original.detailURL, title: "重复书名")
        let duplicateChapters = makeTestChapters(bookID: "b2", count: 3)
        let result = try books.add(duplicate, chapters: duplicateChapters)

        XCTAssertEqual(result, .existing(original))
        XCTAssertFalse(result.wasInserted)
        XCTAssertEqual(result.book, original)
        XCTAssertEqual(try books.count(), 1, "不得插入第二本")
        XCTAssertNil(try books.fetch(id: "b2"))
        XCTAssertEqual(try books.fetch(id: "b1")?.title, "原书名", "已有书不得被改写")
        XCTAssertEqual(try chapters.fetch(bookID: "b1"), originalChapters, "已有书的章节不得被改写")
        XCTAssertEqual(try chapters.count(bookID: "b2"), 0, "重复加入时传入的章节必须被忽略")

        XCTAssertEqual(try books.findExisting(sourceID: "s1", detailURL: original.detailURL), original)
        XCTAssertNil(try books.findExisting(sourceID: "s1", detailURL: "https://books.example.com/book/unknown"))
        XCTAssertNil(try books.findExisting(sourceID: "s-other", detailURL: original.detailURL))
    }

    // MARK: - 3. 同 detail_url、不同 source_id：视为不同的书

    func testAddSameDetailURLFromDifferentSourceCreatesSeparateBook() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        try seedBookSource(database, id: "s2", name: "第二书源")
        let books = BookRepository(writer: database.writer)

        let url = "https://books.example.com/book/shared"
        let first = makeTestBook(id: "b1", sourceID: "s1", detailURL: url)
        let second = makeTestBook(id: "b2", sourceID: "s2", sourceName: "第二书源", detailURL: url)

        XCTAssertEqual(try books.add(first), .inserted(first))
        XCTAssertEqual(try books.add(second), .inserted(second))
        XCTAssertEqual(try books.count(), 2, "不同 source_id 的同一 detail_url 视为不同书")
        XCTAssertEqual(try books.findExisting(sourceID: "s1", detailURL: url), first)
        XCTAssertEqual(try books.findExisting(sourceID: "s2", detailURL: url), second)
    }

    // MARK: - 4. 无 source_id：按 detail_url 幂等

    func testAddNilSourceBookIsIdempotentByDetailURL() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)

        let url = "https://books.example.com/book/local"
        let first = makeTestBook(id: "b1", sourceID: nil, sourceName: "本地缓存", detailURL: url)
        XCTAssertEqual(try books.add(first), .inserted(first))

        // SQLite 中 NULL 互不相等，UNIQUE(source_id, detail_url) 对无源书不生效：第二次必须按 detail_url 命中
        let duplicate = makeTestBook(id: "b2", sourceID: nil, sourceName: "本地缓存", detailURL: url)
        XCTAssertEqual(try books.add(duplicate), .existing(first))
        XCTAssertEqual(try books.count(), 1, "无源书重复加入不得产生第二行")
        XCTAssertNil(try books.fetch(id: "b2"))

        // 无 source_id 时只按 detail_url 匹配（不限 source_id）：会命中已有的带源书
        let sourcedURL = "https://books.example.com/book/sourced"
        let sourced = makeTestBook(id: "b3", sourceID: "s1", detailURL: sourcedURL)
        XCTAssertEqual(try books.add(sourced), .inserted(sourced))
        let nilCandidate = makeTestBook(id: "b4", sourceID: nil, sourceName: "本地缓存", detailURL: sourcedURL)
        XCTAssertEqual(try books.add(nilCandidate), .existing(sourced))
        XCTAssertEqual(try books.count(), 2)

        // 已知边界（按“有 source_id 按 (source_id, detail_url)”的规则）：
        // 书源被删除后旧书 source_id 变为 NULL；重新导入同一书源再加同一本书时不会命中旧条目，会得到一条新书，旧书需手动删除。
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM book_source WHERE id = 's1'")
        }
        XCTAssertNil(try books.fetch(id: "b3")?.sourceID)
        try seedBookSource(database, id: "s1")
        let readded = makeTestBook(id: "b5", sourceID: "s1", detailURL: sourcedURL)
        XCTAssertEqual(try books.add(readded), .inserted(readded))
        XCTAssertEqual(try books.count(), 3)
        XCTAssertNotNil(try books.fetch(id: "b3"), "旧的无源条目保持原样")
    }

    // MARK: - 5. 校验失败：书与章节都不留下

    func testAddValidationFailuresLeaveNothingBehind() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let book = makeTestBook(id: "b1", sourceID: "s1", totalChapters: 2)

        // 1) 章节序号缺号（0, 2）
        var gap = makeTestChapters(bookID: "b1", count: 2)
        gap[1].index = 2
        XCTAssertThrowsError(try books.add(book, chapters: gap)) { error in
            assertValidationError(error, pointer: "chapters[1].index")
        }

        // 2) 章节序号重复（0, 0）
        var duplicatedIndex = makeTestChapters(bookID: "b1", count: 2)
        duplicatedIndex[1].index = 0
        XCTAssertThrowsError(try books.add(book, chapters: duplicatedIndex)) { error in
            assertValidationError(error, pointer: "chapters[1].index")
        }

        // 3) 章节属于别的书
        let wrongBook = makeTestChapters(bookID: "b-other", count: 2)
        XCTAssertThrowsError(try books.add(book, chapters: wrongBook)) { error in
            assertValidationError(error, pointer: "chapters[0].bookID")
        }

        // 4) 章节标题为空白
        var blankTitle = makeTestChapters(bookID: "b1", count: 1)
        blankTitle[0].title = "   "
        XCTAssertThrowsError(try books.add(book, chapters: blankTitle)) { error in
            assertValidationError(error, pointer: "chapters[0].title")
        }

        // 5) 章节 url 为空
        var blankURL = makeTestChapters(bookID: "b1", count: 1)
        blankURL[0].url = ""
        XCTAssertThrowsError(try books.add(book, chapters: blankURL)) { error in
            assertValidationError(error, pointer: "chapters[0].url")
        }

        // 6) 批内章节 id 重复
        var duplicatedID = makeTestChapters(bookID: "b1", count: 2)
        duplicatedID[1].id = duplicatedID[0].id
        XCTAssertThrowsError(try books.add(book, chapters: duplicatedID)) { error in
            assertValidationError(error, pointer: "chapters[1].id")
        }

        // 7) 批内章节 url 重复
        var duplicatedURL = makeTestChapters(bookID: "b1", count: 2)
        duplicatedURL[1].url = duplicatedURL[0].url
        XCTAssertThrowsError(try books.add(book, chapters: duplicatedURL)) { error in
            assertValidationError(error, pointer: "chapters[1].url")
        }

        // 8) 新书章节带缓存状态
        var cachedChapter = makeTestChapters(bookID: "b1", count: 1)
        cachedChapter[0].cacheState = .cached
        cachedChapter[0].cachedChars = 100
        cachedChapter[0].cachedAt = 1_700_000_100
        XCTAssertThrowsError(try books.add(book, chapters: cachedChapter)) { error in
            assertValidationError(error, pointer: "chapters[0]")
        }

        // 9) 章节 id 为空
        var blankID = makeTestChapters(bookID: "b1", count: 1)
        blankID[0].id = ""
        XCTAssertThrowsError(try books.add(book, chapters: blankID)) { error in
            assertValidationError(error, pointer: "chapters[0].id")
        }

        // 全部被拒之后：没有任何书或章节残留
        XCTAssertEqual(try books.count(), 0)
        XCTAssertEqual(try chapters.count(bookID: "b1"), 0)
        try database.reader.read { db in
            XCTAssertEqual(try Chapter.fetchCount(db), 0)
        }
    }

    // MARK: - 6. 中途约束失败：整笔回滚

    func testAddRollsBackBookWhenChapterInsertFailsMidTransaction() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)

        // 先放一本无关的书，并占住章节主键 "taken-id"
        let other = makeTestBook(id: "b-other", sourceID: "s1", detailURL: "https://books.example.com/book/other")
        let otherChapter = Chapter(
            id: "taken-id",
            bookID: "b-other",
            index: 0,
            title: "别人的章节",
            url: "https://books.example.com/chapter/other/0"
        )
        try database.writer.write { db in
            var storedBook = other
            try storedBook.insert(db)
            var storedChapter = otherChapter
            try storedChapter.insert(db)
        }

        // 新书 b1 的章节列表本身合法（idx 连续、批内 id/url 不重复），但第二章主键与已有行冲突
        let book = makeTestBook(id: "b1", sourceID: "s1", totalChapters: 2)
        let firstChapter = Chapter(
            id: "fresh-id",
            bookID: "b1",
            index: 0,
            title: "第一章",
            url: "https://books.example.com/chapter/b1/0"
        )
        let conflictingChapter = Chapter(
            id: "taken-id",
            bookID: "b1",
            index: 1,
            title: "第二章",
            url: "https://books.example.com/chapter/b1/1"
        )

        XCTAssertThrowsError(try books.add(book, chapters: [firstChapter, conflictingChapter])) { error in
            assertConstraintStorageError(error)
        }

        // 整笔回滚：书没留下，先插入的第一章也没留下，原数据完好
        XCTAssertNil(try books.fetch(id: "b1"), "书不应残留")
        XCTAssertNil(try chapters.fetch(id: "fresh-id"), "先插入的第一章必须随事务回滚")
        XCTAssertEqual(try books.count(), 1)
        XCTAssertEqual(try chapters.count(bookID: "b1"), 0)
        XCTAssertEqual(try chapters.count(bookID: "b-other"), 1)
        XCTAssertEqual(try chapters.fetch(id: "taken-id"), otherChapter)

        // 修正冲突后重试成功
        let retryBook = makeTestBook(id: "b1", sourceID: "s1", totalChapters: 2)
        let retryChapters = makeTestChapters(bookID: "b1", count: 2)
        XCTAssertEqual(try books.add(retryBook, chapters: retryChapters), .inserted(retryBook))
        XCTAssertEqual(try chapters.count(bookID: "b1"), 2)
        XCTAssertEqual(try books.count(), 2)
    }

    // MARK: - 7. 更新、删除与书架排序

    func testUpdateDeleteAndShelfOrdering() throws {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)

        let b1 = makeTestBook(id: "b1", sourceID: "s1", detailURL: "https://books.example.com/book/1", createdAt: 100, lastOpenedAt: nil)
        let b2 = makeTestBook(id: "b2", sourceID: "s1", detailURL: "https://books.example.com/book/2", createdAt: 200, lastOpenedAt: 50)
        let b3 = makeTestBook(id: "b3", sourceID: "s1", detailURL: "https://books.example.com/book/3", createdAt: 300, lastOpenedAt: 500)
        try books.add(b1)
        try books.add(b2, chapters: makeTestChapters(bookID: "b2", count: 2))
        try books.add(b3)

        // 最近打开在前（降序），从未打开的排在其后（按加入时间降序）
        XCTAssertEqual(try books.fetchAll().map { $0.id }, ["b3", "b2", "b1"])

        // 整行更新
        var edited = b1
        edited.title = "改名后的书"
        edited.tocURL = "https://books.example.com/toc/b1"
        edited.totalChapters = 10
        edited.latestChapterTitle = "第十章"
        edited.updatedAt = 400
        edited.lastOpenedAt = 900
        try books.update(edited)
        XCTAssertEqual(try books.fetch(id: "b1"), edited)
        XCTAssertEqual(try books.fetchAll().map { $0.id }, ["b1", "b3", "b2"], "last_opened_at 更新后排序随之变化")

        // 更新不存在的书 → notFound
        let missing = makeTestBook(id: "missing", sourceID: nil, detailURL: "https://books.example.com/book/missing", title: "不存在")
        XCTAssertThrowsError(try books.update(missing)) { error in
            assertNotFoundError(error, entity: "book", id: "missing")
        }
        XCTAssertEqual(try books.count(), 3)

        // 删除：级联清理章节；返回是否删除了行
        XCTAssertTrue(try books.delete(id: "b2"))
        XCTAssertNil(try books.fetch(id: "b2"))
        XCTAssertEqual(try chapters.count(bookID: "b2"), 0, "删除书应级联删除章节")
        XCTAssertEqual(try books.count(), 2)
        XCTAssertFalse(try books.delete(id: "b2"), "重复删除返回 false")

        XCTAssertEqual(try books.findExisting(sourceID: "s1", detailURL: "https://books.example.com/book/1"), edited)
        XCTAssertNil(try books.findExisting(sourceID: "s1", detailURL: "https://books.example.com/book/2"))
    }
}
