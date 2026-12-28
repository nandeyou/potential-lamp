import Foundation
import GRDB

/// 缓存总体统计（设计方案 HC-02）。
public struct CacheStatistics: Equatable, Sendable {
    /// 已缓存章节数（`cache` 行数）。
    public let cachedChapterCount: Int
    /// 已缓存正文的 UTF-8 字节总数。
    public let totalBytes: Int
    /// 有缓存的书本数。
    public let bookCount: Int

    public init(cachedChapterCount: Int, totalBytes: Int, bookCount: Int) {
        self.cachedChapterCount = cachedChapterCount
        self.totalBytes = totalBytes
        self.bookCount = bookCount
    }
}

/// 单本书的缓存占用（缓存管理页按书展示用）。
public struct BookCacheUsage: Equatable, Sendable, Identifiable {
    public let bookID: String
    public let title: String
    public let cachedChapterCount: Int
    public let totalChapters: Int
    public let bytes: Int

    public var id: String { bookID }

    public init(bookID: String, title: String, cachedChapterCount: Int, totalChapters: Int, bytes: Int) {
        self.bookID = bookID
        self.title = title
        self.cachedChapterCount = cachedChapterCount
        self.totalChapters = totalChapters
        self.bytes = bytes
    }
}

/// LRU 淘汰结果。
public struct CacheEvictionResult: Equatable, Sendable {
    /// 被淘汰的章节 ID（按淘汰顺序，即 `last_accessed_at` 升序）。
    public let evictedChapterIDs: [String]
    /// 淘汰前总字节数。
    public let bytesBefore: Int
    /// 淘汰后总字节数。
    public let bytesAfter: Int
    /// 淘汰后剩余缓存章节数。
    public let remainingCount: Int

    public init(evictedChapterIDs: [String], bytesBefore: Int, bytesAfter: Int, remainingCount: Int) {
        self.evictedChapterIDs = evictedChapterIDs
        self.bytesBefore = bytesBefore
        self.bytesAfter = bytesAfter
        self.remainingCount = remainingCount
    }
}

/// 缓存服务（设计方案 HC-02 / HC-03 / 2.5）：统计、按书 / 全部清理、缓存上限与 LRU 淘汰。
///
/// 不变量：
/// - 清理只删 `cache` 行并把对应章节复位为 `cache_state=none`、`cached_chars=0`、`cached_at=NULL`
///   （保留 `last_attempt_at` / `last_error`），**不动**书架、目录、进度、听书进度与历史；
/// - LRU 淘汰按 `last_accessed_at` 升序删，排除当前打开的书（`protectedBookID`，该书最后被淘汰：
///   只读它之外的缓存，直到低于上限；若只剩它仍超限则停止并保持超限，不删当前打开的书）；
/// - 每次淘汰与章节状态复位在同一事务内完成。
public struct CacheService: Sendable {

    /// 默认缓存上限：100 MB（HC-03）。
    public static let defaultLimitBytes = 100 * 1024 * 1024
    /// 设置页可选档位：50 / 100 / 300 MB（HC-03）。
    public static let limitOptionsBytes: [Int] = [
        50 * 1024 * 1024,
        100 * 1024 * 1024,
        300 * 1024 * 1024
    ]

    private let writer: any DatabaseWriter
    private let cache: CacheRepository

    public init(writer: any DatabaseWriter) {
        self.writer = writer
        self.cache = CacheRepository(writer: writer)
    }

    // MARK: - 统计

    public func statistics() throws -> CacheStatistics {
        do {
            let writer = self.writer
            return try writer.read { db in
                let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM cache") ?? 0
                let bytes = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(byte_size), 0) FROM cache") ?? 0
                let books = try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT book_id) FROM cache") ?? 0
                return CacheStatistics(cachedChapterCount: count, totalBytes: bytes, bookCount: books)
            }
        } catch {
            throw AppError.wrapping(operation: "CacheService.statistics", error)
        }
    }

    /// 按书统计缓存占用：返回书架上的每一本书（没有缓存的也返回，方便管理页展示），
    /// 按占用字节降序、书名升序、`bookID` 升序排列。
    public func usageByBook() throws -> [BookCacheUsage] {
        do {
            let writer = self.writer
            return try writer.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT b.id AS book_id, b.title AS title, b.total_chapters AS total_chapters,
                           COUNT(c.chapter_id) AS cached_count,
                           COALESCE(SUM(c.byte_size), 0) AS bytes
                    FROM book b
                    LEFT JOIN cache c ON c.book_id = b.id
                    GROUP BY b.id
                    ORDER BY bytes DESC, b.title ASC, b.id ASC
                    """)
                return rows.map { row in
                    let bookID: String = row["book_id"]
                    let title: String = row["title"]
                    let totalChapters: Int = row["total_chapters"]
                    let cachedCount: Int = row["cached_count"]
                    let bytes: Int = row["bytes"]
                    return BookCacheUsage(
                        bookID: bookID,
                        title: title,
                        cachedChapterCount: cachedCount,
                        totalChapters: totalChapters,
                        bytes: bytes
                    )
                }
            }
        } catch {
            throw AppError.wrapping(operation: "CacheService.usageByBook", error)
        }
    }

    // MARK: - 清理

    /// 清除某本书的全部缓存，返回删除的缓存行数（不删书、不动进度与历史）。
    @discardableResult
    public func clear(bookID: String) throws -> Int {
        try cache.clear(bookID: bookID)
    }

    /// 清除全部缓存，返回删除的缓存行数（不删书、不动进度与历史）。
    @discardableResult
    public func clearAll() throws -> Int {
        try cache.clearAll()
    }

    // MARK: - 上限与 LRU 淘汰

    /// 把缓存总字节数降到 `maxBytes` 以下（LRU；`protectedBookID` 对应的书不参与淘汰，最后才淘汰）。
    ///
    /// - `maxBytes < 0` 抛 `.validation(pointer: "maxBytes")`；
    /// - 未超限时不删除任何行，返回空的 `evictedChapterIDs`；
    /// - 超限时按 `last_accessed_at` 升序（相同时间按 `chapter_id` 升序）逐条删除 `cache` 行并把章节复位为未缓存，
    ///   直到总字节数 ≤ `maxBytes` 或只剩受保护的书 / 没有可淘汰的行；
    /// - 整个淘汰过程在单个事务内完成。
    @discardableResult
    public func enforceLimit(maxBytes: Int, protectedBookID: String? = nil) throws -> CacheEvictionResult {
        guard maxBytes >= 0 else {
            throw AppError.validation(pointer: "maxBytes", message: "缓存上限不能为负数")
        }
        do {
            let writer = self.writer
            return try writer.write { db -> CacheEvictionResult in
                let bytesBefore = try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(byte_size), 0) FROM cache") ?? 0
                var remainingBytes = bytesBefore
                var evicted: [String] = []
                while remainingBytes > maxBytes {
                    let row: Row?
                    if let protectedBookID {
                        row = try Row.fetchOne(db, sql: """
                            SELECT chapter_id, byte_size FROM cache
                            WHERE book_id <> ?
                            ORDER BY last_accessed_at ASC, chapter_id ASC
                            LIMIT 1
                            """, arguments: [protectedBookID])
                    } else {
                        row = try Row.fetchOne(db, sql: """
                            SELECT chapter_id, byte_size FROM cache
                            ORDER BY last_accessed_at ASC, chapter_id ASC
                            LIMIT 1
                            """)
                    }
                    guard let row else { break }
                    let chapterID: String = row["chapter_id"]
                    let byteSize: Int = row["byte_size"]
                    try db.execute(sql: "DELETE FROM cache WHERE chapter_id = ?", arguments: [chapterID])
                    try db.execute(
                        sql: "UPDATE chapter SET cache_state = 'none', cached_chars = 0, cached_at = NULL WHERE id = ?",
                        arguments: [chapterID]
                    )
                    remainingBytes -= byteSize
                    evicted.append(chapterID)
                }
                let remainingCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM cache") ?? 0
                return CacheEvictionResult(
                    evictedChapterIDs: evicted,
                    bytesBefore: bytesBefore,
                    bytesAfter: max(remainingBytes, 0),
                    remainingCount: remainingCount
                )
            }
        } catch {
            throw AppError.wrapping(operation: "CacheService.enforceLimit", error)
        }
    }
}
