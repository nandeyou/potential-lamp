import Foundation
import GRDB

/// 最近阅读（辅助表），对应表 `reading_history`（设计方案 2.3）：每书一行（`book_id` 唯一）。
///
/// 清历史只删本表，不影响书架、进度与缓存。
public struct ReadingHistory: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "reading_history"

    /// UUID 字符串。
    public var id: String
    /// 外键 → book(id)，ON DELETE CASCADE；同时受 UNIQUE(book_id) 约束。
    public var bookID: String
    /// 最近一次打开/朗读到的章节。
    public var chapterID: String
    public var chapterIndex: Int
    /// 章节名快照，列表展示用，避免联表。
    public var chapterTitle: String
    /// 最近阅读/听书时间（epoch 秒）。
    public var readAt: Double

    public init(
        id: String,
        bookID: String,
        chapterID: String,
        chapterIndex: Int,
        chapterTitle: String,
        readAt: Double
    ) {
        self.id = id
        self.bookID = bookID
        self.chapterID = chapterID
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.readAt = readAt
    }

    public init(row: Row) {
        id = row["id"]
        bookID = row["book_id"]
        chapterID = row["chapter_id"]
        chapterIndex = row["chapter_index"]
        chapterTitle = row["chapter_title"]
        readAt = row["read_at"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["id"] = id
        container["book_id"] = bookID
        container["chapter_id"] = chapterID
        container["chapter_index"] = chapterIndex
        container["chapter_title"] = chapterTitle
        container["read_at"] = readAt
    }
}
