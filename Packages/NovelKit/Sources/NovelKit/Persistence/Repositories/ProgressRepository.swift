import Foundation
import GRDB

/// 进度仓储（设计方案 2.3 / 2.4 / 2.5）：统一位置、听书设置与位置镜像的唯一写入者。
///
/// 核心不变量（全部由 `updateLocator` 在**单个事务**内完成）：
/// 1. `reading_progress` 写入规整后的位置（章节 + 段落 + 段内 UTF-16 偏移 + 百分比 + 模式 + 时间）；
/// 2. `listening_progress` 的定位列写成与 `reading_progress` 完全相同的镜像；
/// 3. `book.last_opened_at` 更新为本次时间（书架排序依据；不改 `book.updated_at`）；
/// 4. `reading_history` 按书 upsert（保留原 `id`，章节 ID / 章序 / 章节名快照取库中解析结果，`read_at` 为本次时间）。
///
/// 规整（夹取）规则（设计方案 2.4）：
/// - `chapterID` 命中本书章节 → 以该章为准（`chapter_index` 取库中 `idx`，不信调用方传入的序号）；
/// - `chapterID` 缺失或不属于本书 → 回退到最近章节：取 `clamp(chapterIndex, 0..<count)` 对应的章节，
///   段落与偏移一律归零；
/// - 段落：`clamp(paragraphIndex, 0..<paragraphCount)`；偏移：`clamp(utf16Offset, 0...段长)`；
///   偏移恰好落在段尾且存在下一段时，归到下一段开头（偏移 0）；
/// - 章节没有缓存正文（或正文为空）时，段落与偏移归零，百分比只按章序估算。
///
/// 所有写操作都在调用方给定时间 `at` 下执行；调用方需保证写入按时间顺序发生（设计方案 2.4 单写者约束），
/// 仓储按“后写覆盖”处理。所有失败（校验 / notFound / 约束）都整笔回滚，不留下部分写入。
public struct ProgressRepository: Sendable {

    // MARK: - 公开类型

    /// 听书设置（`listening_progress` 中与位置无关的列）。
    public struct ListeningSettings: Equatable, Sendable {
        /// 用户倍速，0.5…2.0（DB CHECK 约束）。
        public var rate: Double
        /// `AVSpeechSynthesisVoice.identifier`；nil 表示系统默认中文音色。
        public var voiceID: String?
        /// 本章读完是否自动进入下一章。
        public var autoNext: Bool
        /// 最近一次选择的定时档位（15 / 30 / 60）；nil 表示未选择。仅 UI 记忆，不代表正在计时。
        public var timerMinutes: Int?

        public init(rate: Double = 1.0, voiceID: String? = nil, autoNext: Bool = true, timerMinutes: Int? = nil) {
            self.rate = rate
            self.voiceID = voiceID
            self.autoNext = autoNext
            self.timerMinutes = timerMinutes
        }

        /// 与 DB CHECK 约束一致的校验；失败抛 `.validation`，指针分别为 `listening.rate` / `listening.timerMinutes`。
        func validate() throws {
            guard rate.isFinite, rate >= 0.5, rate <= 2.0 else {
                throw AppError.validation(pointer: "listening.rate", message: "语速必须在 0.5–2.0 之间")
            }
            if let timerMinutes, ![15, 30, 60].contains(timerMinutes) {
                throw AppError.validation(pointer: "listening.timerMinutes", message: "定时档位只能是 15 / 30 / 60 分钟")
            }
        }
    }

    /// 规整后的定位结果（`resolvedLocator` 的返回值，也是 `updateLocator` 实际落库的位置）。
    public struct ResolvedLocation: Equatable, Sendable {
        /// 规整后的位置：`chapterID` 一定是本书存在的章节，偏移已按该章缓存正文夹取。
        public var locator: ReadingLocator
        /// 解析到的章节标题（写入历史快照）。
        public var chapterTitle: String
        /// 0…1，按设计方案 2.4 估算，仅用于展示。
        public var percent: Double
        /// 本书章节总数。
        public var totalChapters: Int
    }

    /// `updateLocator` 的完整结果（落库后的四张表快照）。
    public struct LocatorUpdateResult: Equatable, Sendable {
        public var resolved: ResolvedLocation
        public var readingProgress: ReadingProgress
        public var listeningProgress: ListeningProgress
        public var history: ReadingHistory
        /// 写入后的 `book.last_opened_at`（等于本次 `at`）。
        public var bookLastOpenedAt: Double

        /// 实际落库的规整位置（等价于 `readingProgress.locator` 与 `listeningProgress.locator`）。
        public var locator: ReadingLocator { resolved.locator }
        public var percent: Double { resolved.percent }
    }

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 查询

    public func fetchReadingProgress(bookID: String) throws -> ReadingProgress? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try ReadingProgress.fetchOne(db, key: bookID)
            }
        } catch {
            throw AppError.wrapping(operation: "ProgressRepository.fetchReadingProgress", error)
        }
    }

    public func fetchListeningProgress(bookID: String) throws -> ListeningProgress? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try ListeningProgress.fetchOne(db, key: bookID)
            }
        } catch {
            throw AppError.wrapping(operation: "ProgressRepository.fetchListeningProgress", error)
        }
    }

    /// 只读解析：把任意定位按当前目录与缓存正文规整为合法位置，不写库（供阅读器/TTS 打开时定位用）。
    /// 规则与 `updateLocator` 完全一致（共用同一实现）。
    public func resolvedLocator(bookID: String, locator: ReadingLocator) throws -> ResolvedLocation {
        do {
            let writer = self.writer
            return try writer.read { db in
                try Self.resolve(bookID: bookID, locator: locator, in: db)
            }
        } catch {
            throw AppError.wrapping(operation: "ProgressRepository.resolvedLocator", error)
        }
    }

    // MARK: - 定位写入（唯一入口）

    /// 写入统一位置（**单入口、单事务**）：同时写 `reading_progress`、`listening_progress` 位置镜像、
    /// `book.last_opened_at`、`reading_history`，返回落库后的完整结果。
    ///
    /// - 位置规整规则见类型说明；`mode == .listen` 时把 `listening_progress.last_played_at` 更新为 `at`，
    ///   `mode == .read` 时保留原值（新建听书行时为 nil）；
    /// - `listeningSettings` 非空时，在同一事务内一并更新听书设置（语速 / 音色 / 自动下一章 / 定时档位）；
    ///   为 nil 时保留已有设置（新建听书行时用默认值：1.0 / nil / true / nil）；
    /// - 校验先于写入：`listeningSettings` 不合法时抛 `.validation` 且不写任何表；书不存在抛
    ///   `.notFound(entity: "book", id:)`；书没有任何章节抛 `.validation(pointer: "chapterID")`；
    /// - 任何一步失败（含事务中途的约束错误）整笔回滚，四张表都不留下部分写入。
    @discardableResult
    public func updateLocator(
        bookID: String,
        locator: ReadingLocator,
        mode: ReadingMode,
        at timestamp: Double,
        listeningSettings: ListeningSettings? = nil
    ) throws -> LocatorUpdateResult {
        do {
            if let listeningSettings {
                try listeningSettings.validate()
            }
            let writer = self.writer
            return try writer.write { db -> LocatorUpdateResult in
                let resolved = try Self.resolve(bookID: bookID, locator: locator, in: db)
                return try Self.write(
                    bookID: bookID,
                    resolved: resolved,
                    mode: mode,
                    at: timestamp,
                    settings: listeningSettings,
                    in: db
                )
            }
        } catch {
            throw AppError.wrapping(operation: "ProgressRepository.updateLocator", error)
        }
    }

    /// 只更新听书设置（不改位置、不写历史、不动 `book.last_opened_at`）：供暂停时调语速/音色/定时档位使用。
    ///
    /// - `settings` 不合法抛 `.validation`（不写任何表）；
    /// - 书还没有任何进度（无 `reading_progress` 行）时抛 `.notFound(entity: "reading_progress", id:)`；
    /// - `listening_progress` 行已存在：只改设置列与 `updated_at`，位置镜像列保持不变；
    /// - `listening_progress` 行缺失但 `reading_progress` 存在：用 `reading_progress` 的位置补齐镜像行
    ///   （`last_played_at` 为 nil），恢复两表位置一致的不变量。
    @discardableResult
    public func updateListeningSettings(
        bookID: String,
        settings: ListeningSettings,
        at timestamp: Double
    ) throws -> ListeningProgress {
        do {
            try settings.validate()
            let writer = self.writer
            return try writer.write { db -> ListeningProgress in
                guard let reading = try ReadingProgress.fetchOne(db, key: bookID) else {
                    throw AppError.notFound(entity: "reading_progress", id: bookID)
                }
                if var existing = try ListeningProgress.fetchOne(db, key: bookID) {
                    existing.rate = settings.rate
                    existing.voiceID = settings.voiceID
                    existing.autoNext = settings.autoNext
                    existing.timerMinutes = settings.timerMinutes
                    existing.updatedAt = timestamp
                    try existing.save(db)
                    return existing
                }
                let created = ListeningProgress(
                    bookID: bookID,
                    chapterID: reading.chapterID,
                    chapterIndex: reading.chapterIndex,
                    paragraphIndex: reading.paragraphIndex,
                    charOffset: reading.charOffset,
                    rate: settings.rate,
                    voiceID: settings.voiceID,
                    autoNext: settings.autoNext,
                    timerMinutes: settings.timerMinutes,
                    lastPlayedAt: nil,
                    updatedAt: timestamp
                )
                let stored = created
                try stored.insert(db)
                return created
            }
        } catch {
            throw AppError.wrapping(operation: "ProgressRepository.updateListeningSettings", error)
        }
    }

    // MARK: - 内部实现

    /// 解析并规整定位（须在事务内调用）。`LibraryService.refreshTOC` 复用同一实现做目录刷新后的进度校正。
    static func resolve(bookID: String, locator: ReadingLocator, in db: Database) throws -> ResolvedLocation {
        let bookCount = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM book WHERE id = ?",
            arguments: [bookID]
        ) ?? 0
        guard bookCount == 1 else {
            throw AppError.notFound(entity: "book", id: bookID)
        }

        let chapters = try Chapter.fetchAll(
            db,
            sql: "SELECT * FROM chapter WHERE book_id = ? ORDER BY idx ASC",
            arguments: [bookID]
        )
        guard !chapters.isEmpty else {
            throw AppError.validation(pointer: "chapterID", message: "书（\(bookID)）没有章节，无法写入定位")
        }

        let matched = chapters.first { $0.id == locator.chapterID }
        let chapter: Chapter
        if let matched {
            chapter = matched
        } else {
            // 章节不存在（或不属于本书）：按 chapterIndex 夹取到最近章节，段落与偏移归零。
            let target = min(max(locator.chapterIndex, 0), chapters.count - 1)
            chapter = chapters[target]
        }

        let chapterIndex = chapter.index
        let totalChapters = chapters.count
        var paragraphIndex = 0
        var utf16Offset = 0
        var within = 0.0

        // 只有按章节 ID 命中时才采用调用方的段落/偏移；回退到最近章节时一律从该章开头开始。
        if matched != nil,
           let content = try String.fetchOne(
               db,
               sql: "SELECT content FROM cache WHERE chapter_id = ?",
               arguments: [chapter.id]
           ) {
            let paragraphs = Paragraphs.split(content)
            if !paragraphs.isEmpty {
                let lengths = paragraphs.map { $0.utf16.count }
                let totalLength = lengths.reduce(0, +)
                var paragraph = min(max(locator.paragraphIndex, 0), paragraphs.count - 1)
                var offset = min(max(locator.utf16Offset, 0), lengths[paragraph])
                if offset == lengths[paragraph], lengths[paragraph] > 0, paragraph + 1 < paragraphs.count {
                    // 偏移恰好落在段尾：归到下一段开头。
                    paragraph += 1
                    offset = 0
                }
                paragraphIndex = paragraph
                utf16Offset = offset
                if totalLength > 0 {
                    let before = lengths[0..<paragraph].reduce(0, +)
                    within = Double(before + offset) / Double(totalLength)
                }
            }
        }

        let rawPercent = (Double(chapterIndex) + within) / Double(max(totalChapters, 1))
        let percent = min(max(rawPercent, 0), 1)
        let resolvedLocator = ReadingLocator(
            chapterID: chapter.id,
            chapterIndex: chapterIndex,
            paragraphIndex: paragraphIndex,
            utf16Offset: utf16Offset
        )
        return ResolvedLocation(
            locator: resolvedLocator,
            chapterTitle: chapter.title,
            percent: percent,
            totalChapters: totalChapters
        )
    }

    /// 单事务内的四表写入（须在事务内调用）。
    private static func write(
        bookID: String,
        resolved: ResolvedLocation,
        mode: ReadingMode,
        at timestamp: Double,
        settings: ListeningSettings?,
        in db: Database
    ) throws -> LocatorUpdateResult {
        let locator = resolved.locator

        // 1) reading_progress：位置唯一事实来源。
        let reading: ReadingProgress
        if var existing = try ReadingProgress.fetchOne(db, key: bookID) {
            existing.chapterID = locator.chapterID
            existing.chapterIndex = locator.chapterIndex
            existing.paragraphIndex = locator.paragraphIndex
            existing.charOffset = locator.utf16Offset
            existing.percent = resolved.percent
            existing.lastMode = mode
            existing.updatedAt = timestamp
            try existing.save(db)
            reading = existing
        } else {
            let created = ReadingProgress(
                bookID: bookID,
                chapterID: locator.chapterID,
                chapterIndex: locator.chapterIndex,
                paragraphIndex: locator.paragraphIndex,
                charOffset: locator.utf16Offset,
                percent: resolved.percent,
                lastMode: mode,
                updatedAt: timestamp
            )
            let stored = created
            try stored.insert(db)
            reading = created
        }

        // 2) listening_progress：位置镜像 + 设置。
        let listening: ListeningProgress
        if var existing = try ListeningProgress.fetchOne(db, key: bookID) {
            existing.chapterID = locator.chapterID
            existing.chapterIndex = locator.chapterIndex
            existing.paragraphIndex = locator.paragraphIndex
            existing.charOffset = locator.utf16Offset
            if let settings {
                existing.rate = settings.rate
                existing.voiceID = settings.voiceID
                existing.autoNext = settings.autoNext
                existing.timerMinutes = settings.timerMinutes
            }
            if mode == .listen {
                existing.lastPlayedAt = timestamp
            }
            existing.updatedAt = timestamp
            try existing.save(db)
            listening = existing
        } else {
            let base = settings ?? ListeningSettings()
            let created = ListeningProgress(
                bookID: bookID,
                chapterID: locator.chapterID,
                chapterIndex: locator.chapterIndex,
                paragraphIndex: locator.paragraphIndex,
                charOffset: locator.utf16Offset,
                rate: base.rate,
                voiceID: base.voiceID,
                autoNext: base.autoNext,
                timerMinutes: base.timerMinutes,
                lastPlayedAt: mode == .listen ? timestamp : nil,
                updatedAt: timestamp
            )
            let stored = created
            try stored.insert(db)
            listening = created
        }

        // 3) book.last_opened_at（只改这一列；updated_at 归详情/目录刷新）。
        try db.execute(
            sql: "UPDATE book SET last_opened_at = ? WHERE id = ?",
            arguments: [timestamp, bookID]
        )

        // 4) reading_history（每书一行，保留原 id）。
        let history = try HistoryWriter.upsert(
            bookID: bookID,
            chapterID: locator.chapterID,
            chapterIndex: locator.chapterIndex,
            chapterTitle: resolved.chapterTitle,
            readAt: timestamp,
            in: db
        )

        return LocatorUpdateResult(
            resolved: resolved,
            readingProgress: reading,
            listeningProgress: listening,
            history: history,
            bookLastOpenedAt: timestamp
        )
    }
}
