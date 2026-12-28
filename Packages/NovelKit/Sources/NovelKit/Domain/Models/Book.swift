import Foundation
import GRDB

/// 书架条目，对应表 `book`（设计方案 2.3）。
///
/// 列名与设计表一一对应；属性用 Swift 驼峰命名，在 `init(row:)` / `encode(to:)` 中显式映射。
/// 时间列为 Unix epoch 秒（REAL），这里用 `Double` 保存，避免 GRDB 默认的 Date 字符串格式与设计不一致。
public struct Book: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "book"

    /// UUID 字符串。
    public var id: String
    /// 外键 → book_source(id)，ON DELETE SET NULL；书源被删除后为 nil。
    public var sourceID: String?
    /// 加入书架时的书源名快照（书源删除后仍保留）。
    public var sourceName: String
    /// 规范化后的详情页 URL。与 sourceID 组成唯一约束 (source_id, detail_url)。
    public var detailURL: String
    /// 最近一次成功解析的目录 URL；刷新目录用。
    public var tocURL: String?
    public var title: String
    public var author: String?
    /// 简介（纯文本）。
    public var intro: String?
    /// 原始封面地址。
    public var coverURL: String?
    /// 本地封面相对文件名（只存文件名，不存绝对路径）。
    public var coverPath: String?
    /// 冗余字段，随目录刷新更新。
    public var totalChapters: Int
    /// 目录最后一章标题。
    public var latestChapterTitle: String?
    /// 加入时间（epoch 秒）。
    public var createdAt: Double
    /// 最近更新时间：详情/目录刷新（epoch 秒）。
    public var updatedAt: Double
    /// 最近阅读或听书时间（epoch 秒），书架排序依据。
    public var lastOpenedAt: Double?

    public init(
        id: String,
        sourceID: String?,
        sourceName: String,
        detailURL: String,
        tocURL: String? = nil,
        title: String,
        author: String? = nil,
        intro: String? = nil,
        coverURL: String? = nil,
        coverPath: String? = nil,
        totalChapters: Int = 0,
        latestChapterTitle: String? = nil,
        createdAt: Double,
        updatedAt: Double,
        lastOpenedAt: Double? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.detailURL = detailURL
        self.tocURL = tocURL
        self.title = title
        self.author = author
        self.intro = intro
        self.coverURL = coverURL
        self.coverPath = coverPath
        self.totalChapters = totalChapters
        self.latestChapterTitle = latestChapterTitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastOpenedAt = lastOpenedAt
    }

    public init(row: Row) {
        id = row["id"]
        sourceID = row["source_id"]
        sourceName = row["source_name"]
        detailURL = row["detail_url"]
        tocURL = row["toc_url"]
        title = row["title"]
        author = row["author"]
        intro = row["intro"]
        coverURL = row["cover_url"]
        coverPath = row["cover_path"]
        totalChapters = row["total_chapters"]
        latestChapterTitle = row["latest_chapter_title"]
        createdAt = row["created_at"]
        updatedAt = row["updated_at"]
        lastOpenedAt = row["last_opened_at"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["id"] = id
        container["source_id"] = sourceID
        container["source_name"] = sourceName
        container["detail_url"] = detailURL
        container["toc_url"] = tocURL
        container["title"] = title
        container["author"] = author
        container["intro"] = intro
        container["cover_url"] = coverURL
        container["cover_path"] = coverPath
        container["total_chapters"] = totalChapters
        container["latest_chapter_title"] = latestChapterTitle
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
        container["last_opened_at"] = lastOpenedAt
    }
}
