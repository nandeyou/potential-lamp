import Foundation

/// 朗读片段（设计方案 4.3）：`TextSegmenter` 把段落切成按顺序排列的最小朗读单元。
///
/// 约定：
/// - `id` 是本章内从 0 开始的连续序号（跨段落累加）；
/// - `range` 是所属段落的 UTF-16 半开区间 `[location, location + length)`；
/// - `text` 必须等于段落子串 `paragraph[range]`，禁止改写（否则偏移映射失真）。
public struct SpeechSegment: Equatable, Sendable {

    /// 本章内序号（0 起始，连续）。
    public let id: Int
    /// 所属段落下标（与 `Paragraphs.split` 的段落数组一致）。
    public let paragraphIndex: Int
    /// 段落内 UTF-16 范围（半开区间）。
    public let range: NSRange
    /// 要朗读的原文子串（等于 `paragraph[range]`）。
    public let text: String

    public init(id: Int, paragraphIndex: Int, range: NSRange, text: String) {
        self.id = id
        self.paragraphIndex = paragraphIndex
        self.range = range
        self.text = text
    }

    /// 片段文本的 UTF-16 长度。
    public var utf16Length: Int { range.length }

    /// 片段在段落内的结束位置（不含）。
    public var upperBound: Int { range.location + range.length }
}
