import Foundation
import GRDB

/// 最近一次写入位置时的模式（`reading_progress.last_mode`）。
public enum ReadingMode: String, Codable, Sendable, CaseIterable {
    case read
    case listen
}

/// 统一当前位置，对应表 `reading_progress`（设计方案 2.3 / 2.4）：每书一行。
///
/// 这是阅读与听书共用的唯一位置事实来源。`chapter_id` 是逻辑引用（不设外键），
/// 目录刷新时由应用校正；`paragraph_index` 指向 `Cache.content` 按 `\n` 切分后的段落；
/// `char_offset` 为段落内 UTF-16 偏移（手动阅读时为 0，TTS 时精确到词边界）。
public struct ReadingProgress: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "reading_progress"

    /// 主键，外键 → book(id)，ON DELETE CASCADE。
    public var bookID: String
    public var chapterID: String
    /// 0 起始章序，便于显示进度与回退。
    public var chapterIndex: Int
    public var paragraphIndex: Int
    /// 段落内 UTF-16 偏移。
    public var charOffset: Int
    /// 0…1，按章序 + 章内比例估算，仅用于展示。
    public var percent: Double
    public var lastMode: ReadingMode
    public var updatedAt: Double

    public init(
        bookID: String,
        chapterID: String,
        chapterIndex: Int,
        paragraphIndex: Int,
        charOffset: Int = 0,
        percent: Double = 0,
        lastMode: ReadingMode = .read,
        updatedAt: Double
    ) {
        self.bookID = bookID
        self.chapterID = chapterID
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.charOffset = charOffset
        self.percent = percent
        self.lastMode = lastMode
        self.updatedAt = updatedAt
    }

    public init(row: Row) {
        bookID = row["book_id"]
        chapterID = row["chapter_id"]
        chapterIndex = row["chapter_index"]
        paragraphIndex = row["paragraph_index"]
        charOffset = row["char_offset"]
        percent = row["percent"]
        let modeRaw: String = row["last_mode"]
        lastMode = ReadingMode(rawValue: modeRaw) ?? .read
        updatedAt = row["updated_at"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["book_id"] = bookID
        container["chapter_id"] = chapterID
        container["chapter_index"] = chapterIndex
        container["paragraph_index"] = paragraphIndex
        container["char_offset"] = charOffset
        container["percent"] = percent
        container["last_mode"] = lastMode.rawValue
        container["updated_at"] = updatedAt
    }

    /// 统一位置视图（与 `ListeningProgress` 镜像列表达同一个位置）。
    public var locator: ReadingLocator {
        ReadingLocator(
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            paragraphIndex: paragraphIndex,
            utf16Offset: charOffset
        )
    }
}
