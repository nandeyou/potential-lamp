import Foundation
import GRDB

/// 章节正文缓存，对应表 `cache`（设计方案 2.3）：一章一行，主键 `chapter_id`。
///
/// 只存清洗后的纯文本（段落之间用 `\n` 分隔、无空行），不存原始 HTML；
/// 改清理规则后清缓存重取即可。
public struct Cache: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "cache"

    /// 主键，外键 → chapter(id)，ON DELETE CASCADE。
    public var chapterID: String
    /// 冗余的书 ID，便于按书清理/统计；外键 → book(id)，ON DELETE CASCADE。
    public var bookID: String
    /// 清洗后的纯文本，段落之间用 `\n` 分隔。
    public var content: String
    /// `content` 的 UTF-16 长度。
    public var charCount: Int
    /// `content` 的 UTF-8 字节数（统计与淘汰用）。
    public var byteSize: Int
    /// 正文 SHA-256（小写十六进制）。
    public var contentHash: String
    /// 首次缓存时间（epoch 秒）。
    public var createdAt: Double
    /// 命中时更新；LRU 淘汰依据（epoch 秒）。
    public var lastAccessedAt: Double

    public init(
        chapterID: String,
        bookID: String,
        content: String,
        charCount: Int,
        byteSize: Int,
        contentHash: String,
        createdAt: Double,
        lastAccessedAt: Double
    ) {
        self.chapterID = chapterID
        self.bookID = bookID
        self.content = content
        self.charCount = charCount
        self.byteSize = byteSize
        self.contentHash = contentHash
        self.createdAt = createdAt
        self.lastAccessedAt = lastAccessedAt
    }

    public init(row: Row) {
        chapterID = row["chapter_id"]
        bookID = row["book_id"]
        content = row["content"]
        charCount = row["char_count"]
        byteSize = row["byte_size"]
        contentHash = row["content_hash"]
        createdAt = row["created_at"]
        lastAccessedAt = row["last_accessed_at"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["chapter_id"] = chapterID
        container["book_id"] = bookID
        container["content"] = content
        container["char_count"] = charCount
        container["byte_size"] = byteSize
        container["content_hash"] = contentHash
        container["created_at"] = createdAt
        container["last_accessed_at"] = lastAccessedAt
    }
}
