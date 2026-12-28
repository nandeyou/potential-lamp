import Foundation

/// 统一定位 ↔ 朗读片段的映射（设计方案 4.3“位置到片段”）。
///
/// 规则：
/// - 取 `paragraphIndex` 相同且包含 `utf16Offset` 的第一段（半开区间 `[range.location, range.location + range.length)`，
///   边界归下一段：偏移恰为前一段末尾时属于后一段开头）；
/// - 同一段内找不到包含位置时，取该段内起始位置不早于偏移的最近一段（落在空白间隔或段尾之后）；
/// - 该段之后没有片段时，取 `paragraphIndex` 更大的最近一段；再不行取本章第一段；
/// - 空队列返回 nil。
///
/// 前置条件：`segments` 按朗读顺序排列（`SpeechQueueBuilder.build` 的输出）。
public enum SpeechLocatorResolver {

    /// 把统一位置映射为片段下标。
    public static func segmentIndex(for locator: ReadingLocator, in segments: [SpeechSegment]) -> Int? {
        guard !segments.isEmpty else { return nil }
        let offset = locator.utf16Offset

        var fallbackAfterParagraph: Int?
        var sameParagraph: [Int] = []
        sameParagraph.reserveCapacity(4)

        for (index, segment) in segments.enumerated() {
            if segment.paragraphIndex == locator.paragraphIndex {
                sameParagraph.append(index)
            } else if segment.paragraphIndex > locator.paragraphIndex, fallbackAfterParagraph == nil {
                fallbackAfterParagraph = index
            }
        }

        if !sameParagraph.isEmpty {
            for index in sameParagraph {
                let segment = segments[index]
                if segment.range.location <= offset, offset < segment.upperBound {
                    return index
                }
            }
            for index in sameParagraph {
                if segments[index].range.location >= offset {
                    return index
                }
            }
            if let fallbackAfterParagraph {
                return fallbackAfterParagraph
            }
            return 0
        }

        if let fallbackAfterParagraph {
            return fallbackAfterParagraph
        }
        return 0
    }

    /// 把统一位置映射为片段；队列为空返回 nil。
    public static func segment(for locator: ReadingLocator, in segments: [SpeechSegment]) -> SpeechSegment? {
        guard let index = segmentIndex(for: locator, in: segments) else { return nil }
        return segments[index]
    }

    /// 片段内偏移（0 起始，夹取到 `0...range.length`）→ 统一位置。
    public static func locator(
        for segment: SpeechSegment,
        chapterID: String,
        chapterIndex: Int,
        offsetInSegment: Int = 0
    ) -> ReadingLocator {
        let clamped = min(max(offsetInSegment, 0), segment.range.length)
        return ReadingLocator(
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            paragraphIndex: segment.paragraphIndex,
            utf16Offset: segment.range.location + clamped
        )
    }

    /// 本章末尾（最后一段的段尾）位置；空队列返回 nil。
    public static func endLocator(chapterID: String, chapterIndex: Int, segments: [SpeechSegment]) -> ReadingLocator? {
        guard let last = segments.last else { return nil }
        return ReadingLocator(
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            paragraphIndex: last.paragraphIndex,
            utf16Offset: last.upperBound
        )
    }

    /// 本章开头（第一段段首）位置；空队列返回 nil。
    public static func startLocator(chapterID: String, chapterIndex: Int, segments: [SpeechSegment]) -> ReadingLocator? {
        guard let first = segments.first else { return nil }
        return ReadingLocator(
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            paragraphIndex: first.paragraphIndex,
            utf16Offset: first.range.location
        )
    }
}
