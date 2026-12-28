import Foundation
import GRDB

/// 最近阅读仓储（设计方案 2.3 / 2.5）：每书一行（`book_id` 唯一）的辅助表。
///
/// 约定：
/// - 章节 ID / 章序 / 章节名快照都取自数据库中的 `chapter` 行（不信任调用方传入的标题）；
/// - `ProgressRepository.updateLocator` 在同一事务内直接调用 `HistoryWriter.upsert` 写历史，
///   本仓储的 `record` 是同一写法的独立入口（供不涉及位置变更的“重新打开”场景使用）；
/// - **清历史只删 `reading_history`**（`clear()`），不动书架、章节、缓存、阅读/听书进度。
public struct HistoryRepository: Sendable {

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 查询

    public func fetch(bookID: String) throws -> ReadingHistory? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try ReadingHistory.fetchOne(
                    db,
                    sql: "SELECT * FROM reading_history WHERE book_id = ? LIMIT 1",
                    arguments: [bookID]
                )
            }
        } catch {
            throw AppError.wrapping(operation: "HistoryRepository.fetch", error)
        }
    }

    /// 最近阅读列表：`read_at` 降序；时间相同按 `book_id` 升序，保证顺序稳定。
    public func fetchAll() throws -> [ReadingHistory] {
        do {
            let writer = self.writer
            return try writer.read { db in
                try ReadingHistory.fetchAll(
                    db,
                    sql: "SELECT * FROM reading_history ORDER BY read_at DESC, book_id ASC"
                )
            }
        } catch {
            throw AppError.wrapping(operation: "HistoryRepository.fetchAll", error)
        }
    }

    public func count() throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try ReadingHistory.fetchCount(db)
            }
        } catch {
            throw AppError.wrapping(operation: "HistoryRepository.count", error)
        }
    }

    // MARK: - 写入

    /// 记录/刷新一本书的最近阅读（单个事务 upsert）：同一本书只保留一行，更新时保留原 `id`，
    /// 写入 `chapterID`、该章在库中的 `index` 与 `title` 快照、`readAt`。
    ///
    /// - 书不存在抛 `.notFound(entity: "book", id:)`；
    /// - 章节不存在、或章节不属于这本书，抛 `.notFound(entity: "chapter", id:)`；
    /// - 失败时历史表不发生任何变更。
    @discardableResult
    public func record(bookID: String, chapterID: String, readAt: Double) throws -> ReadingHistory {
        do {
            let writer = self.writer
            return try writer.write { db -> ReadingHistory in
                guard try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM book WHERE id = ?",
                    arguments: [bookID]
                ) == 1 else {
                    throw AppError.notFound(entity: "book", id: bookID)
                }
                guard let chapter = try Chapter.fetchOne(db, key: chapterID), chapter.bookID == bookID else {
                    throw AppError.notFound(entity: "chapter", id: chapterID)
                }
                return try HistoryWriter.upsert(
                    bookID: bookID,
                    chapterID: chapter.id,
                    chapterIndex: chapter.index,
                    chapterTitle: chapter.title,
                    readAt: readAt,
                    in: db
                )
            }
        } catch {
            throw AppError.wrapping(operation: "HistoryRepository.record", error)
        }
    }

    /// 清空全部历史（单个事务）：**只删 `reading_history`**，返回删除的行数。
    /// 书架、章节、缓存、阅读进度、听书进度均不受影响（设计方案 2.5）。
    @discardableResult
    public func clear() throws -> Int {
        do {
            let writer = self.writer
            return try writer.write { db -> Int in
                let count = try ReadingHistory.fetchCount(db)
                guard count > 0 else { return 0 }
                try db.execute(sql: "DELETE FROM reading_history")
                return count
            }
        } catch {
            throw AppError.wrapping(operation: "HistoryRepository.clear", error)
        }
    }
}

/// 历史行的事务内 upsert 实现（须在调用方事务中执行），供 `HistoryRepository.record` 与
/// `ProgressRepository.updateLocator` 共用，保证两条入口写出的历史行字段语义一致。
enum HistoryWriter {

    /// 同一本书已有历史行时保留原 `id` 并更新章节快照与 `read_at`；否则插入新行（`id` 为新 UUID 字符串）。
    static func upsert(
        bookID: String,
        chapterID: String,
        chapterIndex: Int,
        chapterTitle: String,
        readAt: Double,
        in db: Database
    ) throws -> ReadingHistory {
        if var existing = try ReadingHistory.fetchOne(
            db,
            sql: "SELECT * FROM reading_history WHERE book_id = ? LIMIT 1",
            arguments: [bookID]
        ) {
            existing.chapterID = chapterID
            existing.chapterIndex = chapterIndex
            existing.chapterTitle = chapterTitle
            existing.readAt = readAt
            try existing.save(db)
            return existing
        }
        let created = ReadingHistory(
            id: UUID().uuidString,
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle,
            readAt: readAt
        )
        let stored = created
        try stored.insert(db)
        return created
    }
}
