import Foundation
import GRDB

/// 目录刷新结果（设计方案 2.5 / TO-04）。
public struct LibraryTOCRefreshResult: Equatable, Sendable {

    /// 刷新后的书（`toc_url` / `total_chapters` / `latest_chapter_title` / `updated_at` 已更新）。
    public let book: Book
    /// 按 URL 命中旧章节并保留下来的章节 ID（顺序对应新目录中首次出现的位置）。
    public let keptChapterIDs: [String]
    /// 新目录中新增的章节 ID。
    public let insertedChapterIDs: [String]
    /// 旧目录中有、新目录中已消失而被删除的章节 ID（其缓存随外键级联删除）。
    public let removedChapterIDs: [String]
    /// 统一位置所在的章节是否被删除并回退到了最近章节（段落与偏移归零）。
    public let progressFellBack: Bool
    /// 发生回退时，回退到的章节 ID；未回退为 nil。
    public let fallbackChapterID: String?

    public var totalChapters: Int { book.totalChapters }
}

/// 书架核心服务（设计方案 2.4 / 2.5）：加入书架（幂等 + 单事务）与目录刷新（按 URL 保留章节 ID 与缓存）。
///
/// 与仓储的分工：`BookRepository.add` 负责单本书的单事务写入与幂等；`LibraryService` 负责把引擎的
/// `BookDetailInfo` / `[TOCEntry]` 组装成 `Book` + `[Chapter]`，以及“目录刷新”这类需要跨章节、
/// 进度、历史多表在**单个事务**内完成的编排。
public struct LibraryService: Sendable {

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 组装（加入书架用）

    /// 把详情与目录组装成待写入的 `Book` 与 `[Chapter]`（不写库，纯函数，便于单测）。
    ///
    /// 规则：
    /// - 目录按 URL 去重（保留首次出现），顺序即 `idx`；去重后为空抛 `.validation(pointer: "entries")`；
    /// - 书名取 `detail.name` 去首尾空白，空则抛 `.validation(pointer: "detail.name")`；
    /// - 作者 / 简介为空白时存 nil；封面存原始地址，本地封面文件名由应用层下载后通过 `BookRepository.update` 回填；
    /// - `detail_url` 取 `detail.finalURL`（详情页最终地址，与 `toc_url` 的解析基准一致），与 `source.id` 组成幂等键；
    /// - 章节 `id` 每次新生成；`title` / `url` 空白抛 `.validation(pointer: "entries[i].…")`；
    /// - `latestChapterTitle` 为最后一章标题，`totalChapters` 为章节数，`lastOpenedAt` 为 nil（首次打开时由进度写入设置）。
    public static func makeBookAndChapters(
        detail: BookDetailInfo,
        entries: [TOCEntry],
        source: BookSource,
        now: Double,
        bookID: String = UUID().uuidString,
        chapterID: () -> String = { UUID().uuidString }
    ) throws -> (book: Book, chapters: [Chapter]) {
        var seen = Set<String>()
        var unique: [TOCEntry] = []
        for entry in entries {
            let url = entry.url.absoluteString
            if seen.insert(url).inserted {
                unique.append(entry)
            }
        }
        guard !unique.isEmpty else {
            throw AppError.validation(pointer: "entries", message: "目录为空，不能加入书架（请先重新加载目录）")
        }
        let title = detail.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw AppError.validation(pointer: "detail.name", message: "书名不能为空")
        }
        let trimmedAuthor = detail.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIntro = detail.intro.trimmingCharacters(in: .whitespacesAndNewlines)

        var chapters: [Chapter] = []
        chapters.reserveCapacity(unique.count)
        for (index, entry) in unique.enumerated() {
            let chapterTitle = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !chapterTitle.isEmpty else {
                throw AppError.validation(pointer: "entries[\(index)].name", message: "章节标题不能为空")
            }
            let url = entry.url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else {
                throw AppError.validation(pointer: "entries[\(index)].url", message: "章节地址不能为空")
            }
            chapters.append(
                Chapter(
                    id: chapterID(),
                    bookID: bookID,
                    index: index,
                    title: chapterTitle,
                    url: url
                )
            )
        }

        let book = Book(
            id: bookID,
            sourceID: source.id,
            sourceName: source.name,
            detailURL: detail.finalURL.absoluteString,
            tocURL: detail.tocURL.absoluteString,
            title: title,
            author: trimmedAuthor.isEmpty ? nil : trimmedAuthor,
            intro: trimmedIntro.isEmpty ? nil : trimmedIntro,
            coverURL: detail.coverURL?.absoluteString,
            coverPath: nil,
            totalChapters: chapters.count,
            latestChapterTitle: chapters.last?.title,
            createdAt: now,
            updatedAt: now,
            lastOpenedAt: nil
        )
        return (book, chapters)
    }

    /// 加入书架：单事务写入 `Book` + 全部 `Chapter`，按 `(source_id, detail_url)` 幂等。
    /// 已存在时返回 `.existing(已有书)`，不覆盖已有目录、缓存与进度。
    @discardableResult
    public func addToBookshelf(
        detail: BookDetailInfo,
        entries: [TOCEntry],
        source: BookSource,
        now: Double,
        bookID: String = UUID().uuidString
    ) throws -> BookshelfAddResult {
        let built = try Self.makeBookAndChapters(detail: detail, entries: entries, source: source, now: now, bookID: bookID)
        return try BookRepository(writer: writer).add(built.book, chapters: built.chapters)
    }

    // MARK: - 目录刷新（TO-04）

    /// 按新目录刷新某本书的章节列表（**单个事务**，任一步失败整笔回滚、原目录保持可用）。
    ///
    /// 规则（设计方案 2.5）：
    /// 1. 新目录按 URL 去重（保留首次出现），顺序即新 `idx`；去重后为空抛 `.validation(pointer: "entries")` 并保留原目录；
    /// 2. 已存在的 URL：保留章节 `id` 与缓存状态 / 缓存行，只更新 `idx` 与 `title`；
    /// 3. 新 URL：生成新章节；旧目录中已不存在的 URL：删除（其缓存随外键级联删除）；
    /// 4. 更新 `book.toc_url`（`tocURL` 非 nil 时）/ `total_chapters` / `latest_chapter_title` / `updated_at`；
    /// 5. 校正 `reading_progress`、`listening_progress` 与 `reading_history`：
    ///    - 位置章节仍在：`chapter_index` 更新为新序号，段落与偏移不变，`percent` 按新总章数重算；
    ///    - 位置章节已被删除：回退到 `clamp(旧 chapter_index, 0..<新总数)` 的章节，段落与偏移归零；
    ///    - 听书位置镜像与阅读位置保持一致（两者指向同一章节、段落、偏移）。
    @discardableResult
    public func refreshTOC(
        bookID: String,
        entries: [TOCEntry],
        tocURL: String? = nil,
        now: Double,
        chapterIDGenerator: @escaping () -> String = { UUID().uuidString }
    ) throws -> LibraryTOCRefreshResult {
        do {
            let writer = self.writer
            return try writer.write { db in
                try Self.performRefresh(
                    bookID: bookID,
                    entries: entries,
                    tocURL: tocURL,
                    now: now,
                    chapterIDGenerator: chapterIDGenerator,
                    in: db
                )
            }
        } catch {
            throw AppError.wrapping(operation: "LibraryService.refreshTOC", error)
        }
    }

    // MARK: - 内部实现

    private static func performRefresh(
        bookID: String,
        entries: [TOCEntry],
        tocURL: String?,
        now: Double,
        chapterIDGenerator: @escaping () -> String,
        in db: Database
    ) throws -> LibraryTOCRefreshResult {
        guard var book = try Book.fetchOne(db, key: bookID) else {
            throw AppError.notFound(entity: "book", id: bookID)
        }

        // 1) 新目录去重 + 校验
        var seen = Set<String>()
        var unique: [TOCEntry] = []
        for entry in entries {
            let url = entry.url.absoluteString
            if seen.insert(url).inserted {
                unique.append(entry)
            }
        }
        guard !unique.isEmpty else {
            throw AppError.validation(pointer: "entries", message: "新目录为空，已取消刷新并保留原目录")
        }
        for (index, entry) in unique.enumerated() {
            if entry.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw AppError.validation(pointer: "entries[\(index)].name", message: "章节标题不能为空")
            }
        }

        // 2) 旧章节
        let existing = try Chapter.fetchAll(
            db,
            sql: "SELECT * FROM chapter WHERE book_id = ? ORDER BY idx ASC",
            arguments: [bookID]
        )
        var existingByURL: [String: Chapter] = [:]
        for chapter in existing where existingByURL[chapter.url] == nil {
            existingByURL[chapter.url] = chapter
        }

        // 3) 先把所有旧章节的 idx 挪到高位，避免重新编号时撞 UNIQUE(book_id, idx)（idx 列有 CHECK idx >= 0，不能用负数）
        if let maxIndex = existing.map(\.index).max(), maxIndex + 1 > 0 {
            try db.execute(
                sql: "UPDATE chapter SET idx = idx + ? WHERE book_id = ?",
                arguments: [maxIndex + 1, bookID]
            )
        }

        // 4) 删除消失的章节（缓存随外键级联删除）
        let removed = existing.filter { !seen.contains($0.url) }
        for chapter in removed {
            try db.execute(sql: "DELETE FROM chapter WHERE id = ?", arguments: [chapter.id])
        }

        // 5) 按新顺序更新保留章节 / 插入新章节
        var keptIDs: [String] = []
        var insertedIDs: [String] = []
        var newChapters: [Chapter] = []
        newChapters.reserveCapacity(unique.count)
        for (index, entry) in unique.enumerated() {
            let url = entry.url.absoluteString
            let title = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if var old = existingByURL[url] {
                old.index = index
                old.title = title
                try old.update(db)
                newChapters.append(old)
                keptIDs.append(old.id)
            } else {
                let chapter = Chapter(
                    id: chapterIDGenerator(),
                    bookID: bookID,
                    index: index,
                    title: title,
                    url: url
                )
                try chapter.insert(db)
                newChapters.append(chapter)
                insertedIDs.append(chapter.id)
            }
        }

        // 6) 更新书元数据
        if let tocURL {
            book.tocURL = tocURL
        }
        book.totalChapters = newChapters.count
        book.latestChapterTitle = newChapters.last?.title
        book.updatedAt = now
        try book.update(db)

        // 7) 校正进度与历史
        let newIDSet = Set(newChapters.map(\.id))
        let titleByID = Dictionary(uniqueKeysWithValues: newChapters.map { ($0.id, $0.title) })
        var fellBack = false
        var fallbackChapterID: String?

        func fixLocator(chapterID: String, chapterIndex: Int, paragraphIndex: Int, utf16Offset: Int) throws -> (ProgressRepository.ResolvedLocation, Bool) {
            let locator = ReadingLocator(
                chapterID: chapterID,
                chapterIndex: chapterIndex,
                paragraphIndex: paragraphIndex,
                utf16Offset: utf16Offset
            )
            let resolved = try ProgressRepository.resolve(bookID: bookID, locator: locator, in: db)
            return (resolved, !newIDSet.contains(chapterID))
        }

        if var reading = try ReadingProgress.fetchOne(db, key: bookID) {
            let (resolved, didFallBack) = try fixLocator(
                chapterID: reading.chapterID,
                chapterIndex: reading.chapterIndex,
                paragraphIndex: reading.paragraphIndex,
                utf16Offset: reading.charOffset
            )
            reading.chapterID = resolved.locator.chapterID
            reading.chapterIndex = resolved.locator.chapterIndex
            reading.paragraphIndex = resolved.locator.paragraphIndex
            reading.charOffset = resolved.locator.utf16Offset
            reading.percent = resolved.percent
            try reading.save(db)
            if didFallBack {
                fellBack = true
                fallbackChapterID = resolved.locator.chapterID
            }
            if var listening = try ListeningProgress.fetchOne(db, key: bookID) {
                listening.chapterID = reading.chapterID
                listening.chapterIndex = reading.chapterIndex
                listening.paragraphIndex = reading.paragraphIndex
                listening.charOffset = reading.charOffset
                try listening.save(db)
            }
            if var history = try ReadingHistory.fetchOne(
                db,
                sql: "SELECT * FROM reading_history WHERE book_id = ? LIMIT 1",
                arguments: [bookID]
            ) {
                history.chapterID = reading.chapterID
                history.chapterIndex = reading.chapterIndex
                history.chapterTitle = resolved.chapterTitle
                try history.save(db)
            }
            return LibraryTOCRefreshResult(
                book: book,
                keptChapterIDs: keptIDs,
                insertedChapterIDs: insertedIDs,
                removedChapterIDs: removed.map(\.id),
                progressFellBack: fellBack,
                fallbackChapterID: fallbackChapterID
            )
        }

        // 没有阅读进度时，听书镜像与历史仍尽量保持一致
        if var listening = try ListeningProgress.fetchOne(db, key: bookID) {
            let (resolved, didFallBack) = try fixLocator(
                chapterID: listening.chapterID,
                chapterIndex: listening.chapterIndex,
                paragraphIndex: listening.paragraphIndex,
                utf16Offset: listening.charOffset
            )
            listening.chapterID = resolved.locator.chapterID
            listening.chapterIndex = resolved.locator.chapterIndex
            listening.paragraphIndex = resolved.locator.paragraphIndex
            listening.charOffset = resolved.locator.utf16Offset
            try listening.save(db)
            if didFallBack {
                fellBack = true
                fallbackChapterID = resolved.locator.chapterID
            }
        }
        if var history = try ReadingHistory.fetchOne(
            db,
            sql: "SELECT * FROM reading_history WHERE book_id = ? LIMIT 1",
            arguments: [bookID]
        ) {
            if let newTitle = titleByID[history.chapterID],
               let index = newChapters.firstIndex(where: { $0.id == history.chapterID }) {
                history.chapterIndex = index
                history.chapterTitle = newTitle
                try history.save(db)
            } else {
                let resolved = try ProgressRepository.resolve(
                    bookID: bookID,
                    locator: ReadingLocator(
                        chapterID: history.chapterID,
                        chapterIndex: history.chapterIndex,
                        paragraphIndex: 0,
                        utf16Offset: 0
                    ),
                    in: db
                )
                history.chapterID = resolved.locator.chapterID
                history.chapterIndex = resolved.locator.chapterIndex
                history.chapterTitle = resolved.chapterTitle
                try history.save(db)
                if !fellBack {
                    fellBack = true
                    fallbackChapterID = resolved.locator.chapterID
                }
            }
        }

        return LibraryTOCRefreshResult(
            book: book,
            keptChapterIDs: keptIDs,
            insertedChapterIDs: insertedIDs,
            removedChapterIDs: removed.map(\.id),
            progressFellBack: fellBack,
            fallbackChapterID: fallbackChapterID
        )
    }
}
