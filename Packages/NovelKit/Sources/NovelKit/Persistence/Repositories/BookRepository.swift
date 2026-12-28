import Foundation
import GRDB

/// 加入书架的结果。
public enum BookshelfAddResult: Equatable, Sendable {

    /// 本次新写入的书（含其章节）。
    case inserted(Book)
    /// 按幂等规则命中的已有书；未写入任何内容，也未改动已有书及其章节。
    case existing(Book)

    /// 结果对应的书架条目（无论是新写入还是已有）。
    public var book: Book {
        switch self {
        case let .inserted(book), let .existing(book):
            return book
        }
    }

    public var wasInserted: Bool {
        if case .inserted = self { return true }
        return false
    }
}

/// 书架仓储（设计方案 2.3 / 2.4 / 2.5）：加入书架（幂等 + 单事务）、更新、删除与查询。
///
/// 书源 / 章节 / 缓存 / 进度 / 历史的级联由外键完成（`ON DELETE SET NULL` / `ON DELETE CASCADE`）；
/// 封面文件的清理不属于数据库职责，由应用层在删除书后处理。
public struct BookRepository: Sendable {

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 查询

    public func fetch(id: String) throws -> Book? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Book.fetchOne(db, key: id)
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.fetch", error)
        }
    }

    /// 书架列表：最近打开过的书在前（`last_opened_at` 降序），从未打开的书排在其后（`created_at` 降序）；
    /// 时间相同再按 `id` 升序，保证顺序稳定。
    public func fetchAll() throws -> [Book] {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Book.fetchAll(db, sql: """
                    SELECT * FROM book
                    ORDER BY (last_opened_at IS NULL) ASC, last_opened_at DESC, created_at DESC, id ASC
                    """)
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.fetchAll", error)
        }
    }

    public func count() throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Book.fetchCount(db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.count", error)
        }
    }

    /// 按幂等规则查“这本书是否已在书架”：
    /// - `sourceID != nil`：按 `(source_id, detail_url)` 匹配，与唯一约束 `UNIQUE(source_id, detail_url)` 一致；
    /// - `sourceID == nil`：按 `detail_url` 匹配（不限制 `source_id`）。因为 SQLite 中 NULL 互不相等，
    ///   `UNIQUE(source_id, detail_url)` 对无源书不生效，只能在应用层查重。
    ///
    /// 说明：有 `sourceID` 时不会命中 `source_id IS NULL` 的旧条目（例如书源被删除后重新导入同名书源、再加同一本书，
    /// 会得到一条新条目，旧条目需手动删除）；无 `sourceID` 时会命中同 `detail_url` 的任意已有条目。
    public func findExisting(sourceID: String?, detailURL: String) throws -> Book? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Self.findExisting(sourceID: sourceID, detailURL: detailURL, in: db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.findExisting", error)
        }
    }

    // MARK: - 写入

    /// 加入书架：**单个事务**内写入 `Book` 与其章节，并按幂等规则去重。
    ///
    /// - 先查重：命中已有书时返回 `.existing(已有书)`，不插入新书、不改动已有书、也不写入 `chapters`（即使非空）；
    /// - 未命中：校验章节（见 `ChapterRepository.validateForNewBook`：`bookID` 必须等于 `book.id`，
    ///   `index` 必须恰为 `0..<count`，`id` / `title` / `url` 非空且批内不重复，且不得带缓存状态），
    ///   然后依次写入书与全部章节；任一步失败（校验失败或数据库约束冲突）整笔回滚，书与章节都不留下；
    /// - 阅读/听书进度不在此创建：首次打开书时由 `ProgressRepository.updateLocator` 负责。
    @discardableResult
    public func add(_ book: Book, chapters: [Chapter] = []) throws -> BookshelfAddResult {
        do {
            let writer = self.writer
            return try writer.write { db -> BookshelfAddResult in
                if let existing = try Self.findExisting(sourceID: book.sourceID, detailURL: book.detailURL, in: db) {
                    return .existing(existing)
                }
                let orderedChapters = try ChapterRepository.validateForNewBook(chapters, bookID: book.id)
                let storedBook = book
                try storedBook.insert(db)
                try ChapterRepository.insertValidated(orderedChapters, in: db)
                return .inserted(book)
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.add", error)
        }
    }

    /// 整行更新已有书（详情 / 目录刷新后的元数据、`last_opened_at` 等）；书不存在时抛 `.notFound`。
    /// 调用方应基于 `fetch` 读出的 `Book` 修改，避免误改 `created_at` 等列。
    public func update(_ book: Book) throws {
        do {
            let writer = self.writer
            try writer.write { db in
                guard try Self.exists(id: book.id, in: db) else {
                    throw AppError.notFound(entity: "book", id: book.id)
                }
                let stored = book
                try stored.save(db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.update", error)
        }
    }

    /// 删除书；返回是否确实删除了行。章节、缓存、阅读/听书进度、历史由外键级联删除；封面文件由应用层清理。
    @discardableResult
    public func delete(id: String) throws -> Bool {
        do {
            let writer = self.writer
            return try writer.write { db -> Bool in
                guard try Self.exists(id: id, in: db) else { return false }
                try db.execute(sql: "DELETE FROM book WHERE id = ?", arguments: [id])
                return true
            }
        } catch {
            throw AppError.wrapping(operation: "BookRepository.delete", error)
        }
    }

    // MARK: - 内部实现

    private static func exists(id: String, in db: Database) throws -> Bool {
        let count = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM book WHERE id = ?",
            arguments: [id]
        ) ?? 0
        return count > 0
    }

    /// 幂等查重（须在事务内调用）。命中多条时取最早加入的一本（`created_at` 升序、`id` 升序）。
    private static func findExisting(sourceID: String?, detailURL: String, in db: Database) throws -> Book? {
        if let sourceID {
            return try Book.fetchOne(
                db,
                sql: """
                    SELECT * FROM book
                    WHERE source_id = ? AND detail_url = ?
                    ORDER BY created_at ASC, id ASC
                    LIMIT 1
                    """,
                arguments: [sourceID, detailURL]
            )
        } else {
            return try Book.fetchOne(
                db,
                sql: """
                    SELECT * FROM book
                    WHERE detail_url = ?
                    ORDER BY created_at ASC, id ASC
                    LIMIT 1
                    """,
                arguments: [detailURL]
            )
        }
    }
}
