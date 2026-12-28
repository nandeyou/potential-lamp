import Foundation
import GRDB

/// 章节仓储（设计方案 2.3 / 2.4 / 2.5）：章节查询、加入书架时的批量写入与缓存状态更新。
///
/// 章节的“拉取中”只是内存态，不落库；`cache_state` 只有 `none / cached / failed` 三种持久值。
public struct ChapterRepository: Sendable {

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 查询

    /// 某本书的全部章节，按 `idx` 升序。
    public func fetch(bookID: String) throws -> [Chapter] {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Chapter.fetchAll(
                    db,
                    sql: "SELECT * FROM chapter WHERE book_id = ? ORDER BY idx ASC",
                    arguments: [bookID]
                )
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.fetch(bookID:)", error)
        }
    }

    public func fetch(id: String) throws -> Chapter? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Chapter.fetchOne(db, key: id)
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.fetch(id:)", error)
        }
    }

    /// 按 `(book_id, url)` 查章节（目录刷新按 URL 匹配旧章节用）；不存在返回 nil。
    public func fetch(bookID: String, url: String) throws -> Chapter? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Chapter.fetchOne(
                    db,
                    sql: "SELECT * FROM chapter WHERE book_id = ? AND url = ? LIMIT 1",
                    arguments: [bookID, url]
                )
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.fetch(bookID:url:)", error)
        }
    }

    public func count(bookID: String) throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM chapter WHERE book_id = ?",
                    arguments: [bookID]
                ) ?? 0
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.count(bookID:)", error)
        }
    }

    // MARK: - 缓存状态更新

    /// 标记章节已缓存：`cache_state = cached`、写入 `cached_chars` / `cached_at` / `last_attempt_at`，并清空 `last_error`。
    ///
    /// 只更新章节行本身；`cache` 表正文由 `CacheRepository`（批次 2b）写入，两者应在同一事务边界内配合（设计方案 2.4）。
    /// `charCount` 为负数抛 `.validation`；章节不存在抛 `.notFound`；失败时章节行不变。
    public func markCached(chapterID: String, charCount: Int, at: Double) throws {
        guard charCount >= 0 else {
            throw AppError.validation(pointer: "charCount", message: "charCount 不能为负数")
        }
        do {
            let writer = self.writer
            try writer.write { db in
                guard var chapter = try Chapter.fetchOne(db, key: chapterID) else {
                    throw AppError.notFound(entity: "chapter", id: chapterID)
                }
                chapter.cacheState = .cached
                chapter.cachedChars = charCount
                chapter.cachedAt = at
                chapter.lastAttemptAt = at
                chapter.lastError = nil
                try chapter.save(db)
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.markCached", error)
        }
    }

    /// 标记最近一次拉取失败：`cache_state = failed`、`last_error`（截断到 500 字符，nil 表示清空）、`last_attempt_at`；
    /// 不动 `cached_chars` 与 `cached_at`。章节不存在抛 `.notFound`。
    public func markFailed(chapterID: String, error: String?, at: Double) throws {
        let summary = SummaryText.truncated(error)
        do {
            let writer = self.writer
            try writer.write { db in
                guard var chapter = try Chapter.fetchOne(db, key: chapterID) else {
                    throw AppError.notFound(entity: "chapter", id: chapterID)
                }
                chapter.cacheState = .failed
                chapter.lastError = summary
                chapter.lastAttemptAt = at
                try chapter.save(db)
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.markFailed", error)
        }
    }

    /// 清除缓存后复位章节状态（设计方案 2.4）：`cache_state = none`、`cached_chars = 0`、`cached_at = NULL`；
    /// 不动 `last_attempt_at` 与 `last_error`。章节不存在抛 `.notFound`。
    public func markCacheCleared(chapterID: String) throws {
        do {
            let writer = self.writer
            try writer.write { db in
                guard var chapter = try Chapter.fetchOne(db, key: chapterID) else {
                    throw AppError.notFound(entity: "chapter", id: chapterID)
                }
                chapter.cacheState = .none
                chapter.cachedChars = 0
                chapter.cachedAt = nil
                try chapter.save(db)
            }
        } catch {
            throw AppError.wrapping(operation: "ChapterRepository.markCacheCleared", error)
        }
    }

    // MARK: - 批量写入（供 BookRepository.add 与后续目录刷新复用；不开事务，由调用方事务包裹）

    /// 校验“新书章节列表”，返回按 `idx` 升序排列后的副本。
    ///
    /// 规则（不符即抛 `.validation`，`pointer` 为字段路径）：
    /// - 每章 `bookID` 必须等于 `bookID`；
    /// - `idx` 必须恰为 `0..<count`（从 0 连续、无缺号、无重复）；
    /// - `id`、`title`、`url` 去除首尾空白后非空，且批内 `id` 互不重复、`url` 互不重复；
    /// - 新加入书架的章节不得带缓存状态或缓存元数据（`cacheState == .none`、`cachedChars == 0`、
    ///   `cachedAt == nil`、`lastAttemptAt == nil`、`lastError == nil`）。
    ///
    /// 错误信息中的 `chapters[n]` 下标按排序后的顺序计。
    static func validateForNewBook(_ chapters: [Chapter], bookID: String) throws -> [Chapter] {
        let ordered = chapters.sorted { $0.index < $1.index }
        var seenIDs = Set<String>()
        var seenURLs = Set<String>()
        for (position, chapter) in ordered.enumerated() {
            let pointer = "chapters[\(position)]"
            if chapter.bookID != bookID {
                throw AppError.validation(
                    pointer: "\(pointer).bookID",
                    message: "章节所属书 id（\(chapter.bookID)）与待加入的书（\(bookID)）不一致"
                )
            }
            if chapter.index != position {
                throw AppError.validation(
                    pointer: "\(pointer).index",
                    message: "章节序号必须是从 0 开始的连续整数：期望 \(position)，实际 \(chapter.index)"
                )
            }
            if chapter.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw AppError.validation(pointer: "\(pointer).id", message: "章节 id 不能为空")
            }
            if chapter.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw AppError.validation(pointer: "\(pointer).title", message: "章节标题不能为空")
            }
            if chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw AppError.validation(pointer: "\(pointer).url", message: "章节 url 不能为空")
            }
            if chapter.cacheState != .none
                || chapter.cachedChars != 0
                || chapter.cachedAt != nil
                || chapter.lastAttemptAt != nil
                || chapter.lastError != nil
            {
                throw AppError.validation(pointer: pointer, message: "新加入书架的章节不应带缓存状态或缓存元数据")
            }
            guard seenIDs.insert(chapter.id).inserted else {
                throw AppError.validation(pointer: "\(pointer).id", message: "章节 id 在本次写入中重复：\(chapter.id)")
            }
            guard seenURLs.insert(chapter.url).inserted else {
                throw AppError.validation(pointer: "\(pointer).url", message: "章节 url 在本次写入中重复：\(chapter.url)")
            }
        }
        return ordered
    }

    /// 在调用方已开启的事务中逐条插入已校验的章节；任何一条失败都会抛错，由外层事务整体回滚。
    static func insertValidated(_ chapters: [Chapter], in db: Database) throws {
        for var chapter in chapters {
            try chapter.insert(db)
        }
    }
}
