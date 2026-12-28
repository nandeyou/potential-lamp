import Foundation
import GRDB

/// 听书设置 + 位置镜像，对应表 `listening_progress`（设计方案 2.3）：每书一行。
///
/// 注意：位置唯一事实来源是 `ReadingProgress`；本表的 `chapterID / chapterIndex /
/// paragraphIndex / charOffset` 只是镜像快照，所有定位写入都必须经
/// `ProgressRepository.updateLocator` 在同一事务中同时更新两张表。
/// 定时截止时间只在内存中，App 被杀后不恢复计时；`timerMinutes` 仅记忆最近一次档位。
public struct ListeningProgress: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "listening_progress"

    /// 主键，外键 → book(id)，ON DELETE CASCADE。
    public var bookID: String
    public var chapterID: String
    public var chapterIndex: Int
    public var paragraphIndex: Int
    public var charOffset: Int
    /// 用户倍速，0.5…2.0，默认 1.0（DB 层有 CHECK 约束）。
    public var rate: Double
    /// `AVSpeechSynthesisVoice.identifier`；nil 表示系统默认中文音色。
    public var voiceID: String?
    /// 本章读完是否自动进入下一章。
    public var autoNext: Bool
    /// 最近一次选择的定时档位（15/30/60）；nil 表示未选择。仅 UI 记忆，不代表正在计时。
    public var timerMinutes: Int?
    /// 最近一次实际播放时间（epoch 秒）。
    public var lastPlayedAt: Double?
    public var updatedAt: Double

    public init(
        bookID: String,
        chapterID: String,
        chapterIndex: Int,
        paragraphIndex: Int,
        charOffset: Int = 0,
        rate: Double = 1.0,
        voiceID: String? = nil,
        autoNext: Bool = true,
        timerMinutes: Int? = nil,
        lastPlayedAt: Double? = nil,
        updatedAt: Double
    ) {
        self.bookID = bookID
        self.chapterID = chapterID
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.charOffset = charOffset
        self.rate = rate
        self.voiceID = voiceID
        self.autoNext = autoNext
        self.timerMinutes = timerMinutes
        self.lastPlayedAt = lastPlayedAt
        self.updatedAt = updatedAt
    }

    public init(row: Row) {
        bookID = row["book_id"]
        chapterID = row["chapter_id"]
        chapterIndex = row["chapter_index"]
        paragraphIndex = row["paragraph_index"]
        charOffset = row["char_offset"]
        rate = row["rate"]
        voiceID = row["voice_id"]
        autoNext = row["auto_next"]
        timerMinutes = row["timer_minutes"]
        lastPlayedAt = row["last_played_at"]
        updatedAt = row["updated_at"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["book_id"] = bookID
        container["chapter_id"] = chapterID
        container["chapter_index"] = chapterIndex
        container["paragraph_index"] = paragraphIndex
        container["char_offset"] = charOffset
        container["rate"] = rate
        container["voice_id"] = voiceID
        container["auto_next"] = autoNext
        container["timer_minutes"] = timerMinutes
        container["last_played_at"] = lastPlayedAt
        container["updated_at"] = updatedAt
    }

    /// 位置镜像视图（与 `ReadingProgress.locator` 表达同一个位置）。
    public var locator: ReadingLocator {
        ReadingLocator(
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            paragraphIndex: paragraphIndex,
            utf16Offset: charOffset
        )
    }
}
