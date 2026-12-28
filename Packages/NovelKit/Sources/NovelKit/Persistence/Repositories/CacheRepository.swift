import Foundation
import GRDB
import CryptoKit

/// 缓存仓储（设计方案 2.3 / 2.4 / 2.5）：章节正文缓存的写入、命中读取、清除与统计。
///
/// 不变量：
/// - `cache` 只存清洗后的规范纯文本（`Paragraphs.join(Paragraphs.split(content))`：段落用单个 `\n` 分隔、无空行），
///   阅读、听书、位置偏移全部以该文本为唯一来源；
/// - `store` 在**单个事务**内 upsert `cache` 并同步 `chapter` 的缓存状态（`cache_state=cached`、
///   `cached_chars`、`cached_at`、`last_attempt_at`、清空 `last_error`），与设计方案 2.4「缓存写入」一致；
/// - `clear(bookID:)` / `clearAll()` 在单个事务内删 `cache` 并把对应章节复位为 `cache_state=none`、
///   `cached_chars=0`、`cached_at=NULL`（保留 `last_attempt_at` / `last_error`，与 `ChapterRepository.markCacheCleared` 一致），
///   **不动**书架、进度、听书进度与历史。
public struct CacheRepository: Sendable {

    /// 单章缓存正文的 UTF-8 上限：超过 2 MB 不缓存（设计方案 1.6 限额）。
    public static let maxContentBytes = 2 * 1024 * 1024

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 查询

    /// 读取缓存（不改 `last_accessed_at`）；不存在返回 nil。用于纯展示/统计。
    public func fetch(chapterID: String) throws -> Cache? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Cache.fetchOne(db, key: chapterID)
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.fetch", error)
        }
    }

    /// 命中读取（设计方案 2.5「缓存命中：更新 last_accessed_at」）：存在则把 `last_accessed_at`
    /// 改写为 `timestamp`（只改这一列）并返回缓存行；不存在返回 nil 且不写库。
    public func fetchHit(chapterID: String, at timestamp: Double) throws -> Cache? {
        do {
            let writer = self.writer
            return try writer.write { db -> Cache? in
                guard var cache = try Cache.fetchOne(db, key: chapterID) else {
                    return nil
                }
                if cache.lastAccessedAt != timestamp {
                    try db.execute(
                        sql: "UPDATE cache SET last_accessed_at = ? WHERE chapter_id = ?",
                        arguments: [timestamp, chapterID]
                    )
                    cache.lastAccessedAt = timestamp
                }
                return cache
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.fetchHit", error)
        }
    }

    /// 全部缓存行数。
    public func count() throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Cache.fetchCount(db)
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.count", error)
        }
    }

    /// 某本书的缓存行数。
    public func count(bookID: String) throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM cache WHERE book_id = ?",
                    arguments: [bookID]
                ) ?? 0
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.count(bookID:)", error)
        }
    }

    /// 全部缓存正文的 UTF-8 字节总数（`SUM(byte_size)`，无缓存时为 0）。
    public func totalBytes() throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(byte_size), 0) FROM cache") ?? 0
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.totalBytes", error)
        }
    }

    // MARK: - 写入

    /// 写入/覆盖某章缓存并同步章节缓存状态（**单个事务**），返回实际落库的缓存行。
    ///
    /// - 正文先规范化为 `Paragraphs.canonical(content)`（统一换行、去空行）；规范后为空抛
    ///   `.validation(pointer: "content")`；UTF-8 超过 `maxContentBytes`（2 MB）同样抛 `.validation(pointer: "content")`；
    /// - 章节不存在抛 `.notFound(entity: "chapter", id:)`；失败时 `chapter` 与 `cache` 都不发生任何变更；
    /// - 派生的 `char_count`（UTF-16 码元数）、`byte_size`（UTF-8 字节数）、`content_hash`（UTF-8 正文的 SHA-256 小写十六进制）
    ///   由仓储统一计算，调用方无需也不应自行填写；
    /// - 覆盖已有缓存时保留首次缓存时间 `created_at`，内容与 `last_accessed_at` 以本次为准；
    /// - 章节侧写入 `cache_state=cached`、`cached_chars=char_count`、`cached_at=timestamp`、
    ///   `last_attempt_at=timestamp`，并清空 `last_error`（与 `ChapterRepository.markCached` 语义一致）。
    @discardableResult
    public func store(chapterID: String, content: String, at timestamp: Double) throws -> Cache {
        do {
            let canonical = Paragraphs.canonical(content)
            guard !canonical.isEmpty else {
                throw AppError.validation(pointer: "content", message: "缓存正文不能为空")
            }
            let byteSize = canonical.utf8.count
            guard byteSize <= Self.maxContentBytes else {
                throw AppError.validation(
                    pointer: "content",
                    message: "单章正文超过 2 MB 上限，不缓存（实际 \(byteSize) 字节）"
                )
            }
            let charCount = canonical.utf16.count
            let contentHash = Self.sha256Hex(ofUTF8: canonical)

            let writer = self.writer
            return try writer.write { db -> Cache in
                guard var chapter = try Chapter.fetchOne(db, key: chapterID) else {
                    throw AppError.notFound(entity: "chapter", id: chapterID)
                }
                let existingCreatedAt = try Double.fetchOne(
                    db,
                    sql: "SELECT created_at FROM cache WHERE chapter_id = ?",
                    arguments: [chapterID]
                )
                let cache = Cache(
                    chapterID: chapterID,
                    bookID: chapter.bookID,
                    content: canonical,
                    charCount: charCount,
                    byteSize: byteSize,
                    contentHash: contentHash,
                    createdAt: existingCreatedAt ?? timestamp,
                    lastAccessedAt: timestamp
                )
                var storedCache = cache
                try storedCache.save(db)

                chapter.cacheState = .cached
                chapter.cachedChars = charCount
                chapter.cachedAt = timestamp
                chapter.lastAttemptAt = timestamp
                chapter.lastError = nil
                try chapter.save(db)
                return cache
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.store", error)
        }
    }

    // MARK: - 清除（只动 cache 与 chapter 缓存状态）

    /// 清除某本书的全部缓存（单个事务）：删 `cache` 中该书的行，并把对应章节复位为
    /// `cache_state=none`、`cached_chars=0`、`cached_at=NULL`（保留 `last_attempt_at` / `last_error`）。
    /// 返回删除的缓存行数。**不动**书架、章节 ID/目录、阅读进度、听书进度与历史（设计方案 2.5）。
    @discardableResult
    public func clear(bookID: String) throws -> Int {
        do {
            let writer = self.writer
            return try writer.write { db -> Int in
                let chapterIDs = try String.fetchAll(
                    db,
                    sql: "SELECT chapter_id FROM cache WHERE book_id = ? ORDER BY chapter_id ASC",
                    arguments: [bookID]
                )
                guard !chapterIDs.isEmpty else { return 0 }
                try db.execute(sql: "DELETE FROM cache WHERE book_id = ?", arguments: [bookID])
                try Self.resetChapters(chapterIDs, in: db)
                return chapterIDs.count
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.clear(bookID:)", error)
        }
    }

    /// 清除全部缓存（单个事务，语义同 `clear(bookID:)`）：返回删除的缓存行数。
    /// **不动**书架、章节、进度、听书进度与历史。
    @discardableResult
    public func clearAll() throws -> Int {
        do {
            let writer = self.writer
            return try writer.write { db -> Int in
                let chapterIDs = try String.fetchAll(
                    db,
                    sql: "SELECT chapter_id FROM cache ORDER BY chapter_id ASC"
                )
                guard !chapterIDs.isEmpty else { return 0 }
                try db.execute(sql: "DELETE FROM cache")
                try Self.resetChapters(chapterIDs, in: db)
                return chapterIDs.count
            }
        } catch {
            throw AppError.wrapping(operation: "CacheRepository.clearAll", error)
        }
    }

    // MARK: - 内部实现

    /// 把给定章节复位为未缓存（与 `ChapterRepository.markCacheCleared` 的字段变更一致）。
    private static func resetChapters(_ chapterIDs: [String], in db: Database) throws {
        for chapterID in chapterIDs {
            guard var chapter = try Chapter.fetchOne(db, key: chapterID) else { continue }
            chapter.cacheState = .none
            chapter.cachedChars = 0
            chapter.cachedAt = nil
            try chapter.save(db)
        }
    }

    /// UTF-8 文本的 SHA-256，小写十六进制。
    static func sha256Hex(ofUTF8 text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
