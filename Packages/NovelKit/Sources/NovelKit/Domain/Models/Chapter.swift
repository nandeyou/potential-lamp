import Foundation
import GRDB

/// 章节缓存状态（`chapter.cache_state`）。`cached` 必须与 `cache` 表存在对应行一致。
/// “拉取中”只是内存态，不落库，应用重启后不会残留加载中。
public enum ChapterCacheState: String, Codable, Sendable, CaseIterable {
    case none
    case cached
    case failed
}

/// 章节，对应表 `chapter`（设计方案 2.3）。
public struct Chapter: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "chapter"

    /// UUID 字符串；目录刷新按 URL 匹配时保持不变。
    public var id: String
    /// 外键 → book(id)，ON DELETE CASCADE。
    public var bookID: String
    /// 0 起始的章序，对应列 `idx`。
    public var index: Int
    public var title: String
    /// 章节页绝对 URL。
    public var url: String
    public var cacheState: ChapterCacheState
    /// 清洗后正文 UTF-16 长度。
    public var cachedChars: Int
    /// 缓存时间（epoch 秒）。
    public var cachedAt: Double?
    /// 最近一次拉取时间（epoch 秒）。
    public var lastAttemptAt: Double?
    /// 最近一次失败摘要。
    public var lastError: String?

    public init(
        id: String,
        bookID: String,
        index: Int,
        title: String,
        url: String,
        cacheState: ChapterCacheState = .none,
        cachedChars: Int = 0,
        cachedAt: Double? = nil,
        lastAttemptAt: Double? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.bookID = bookID
        self.index = index
        self.title = title
        self.url = url
        self.cacheState = cacheState
        self.cachedChars = cachedChars
        self.cachedAt = cachedAt
        self.lastAttemptAt = lastAttemptAt
        self.lastError = lastError
    }

    public init(row: Row) {
        id = row["id"]
        bookID = row["book_id"]
        index = row["idx"]
        title = row["title"]
        url = row["url"]
        let stateRaw: String = row["cache_state"]
        cacheState = ChapterCacheState(rawValue: stateRaw) ?? .none
        cachedChars = row["cached_chars"]
        cachedAt = row["cached_at"]
        lastAttemptAt = row["last_attempt_at"]
        lastError = row["last_error"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["id"] = id
        container["book_id"] = bookID
        container["idx"] = index
        container["title"] = title
        container["url"] = url
        container["cache_state"] = cacheState.rawValue
        container["cached_chars"] = cachedChars
        container["cached_at"] = cachedAt
        container["last_attempt_at"] = lastAttemptAt
        container["last_error"] = lastError
    }
}
