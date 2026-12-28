import Foundation

/// 阅读与听书共用的统一定位：章节 + 段落 + 段落内 UTF-16 偏移（设计方案 2.4）。
///
/// - 位置唯一事实来源是 `ReadingProgress`；`ListeningProgress` 中的定位列只是镜像。
/// - 偏移一律按 UTF-16 码元计，与 `NSRange`、`AVSpeechUtterance.willSpeakRangeOfSpeechString` 对齐。
/// - 手动滚动阅读时 `utf16Offset` 固定为 0（段落开头）。
public struct ReadingLocator: Hashable, Codable, Sendable {
    public var chapterID: String
    public var chapterIndex: Int
    public var paragraphIndex: Int
    public var utf16Offset: Int

    public init(chapterID: String, chapterIndex: Int, paragraphIndex: Int, utf16Offset: Int = 0) {
        self.chapterID = chapterID
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.utf16Offset = utf16Offset
    }
}
