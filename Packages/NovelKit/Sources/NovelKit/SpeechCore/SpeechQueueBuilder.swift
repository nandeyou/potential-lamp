import Foundation

/// 朗读队列构建（设计方案 4.3 / 4.4）：把一章的段落数组构建为可朗读的片段队列。
///
/// 约定：
/// - 空章节（无段落，或切分后没有可朗读片段）抛 `AppError.emptyContent`，不进入 TTS 队列；
/// - 队列只包含当前章的片段，不跨章合并（下一章需要时再由调用方加载）。
public enum SpeechQueueBuilder {

    /// 构建一章的朗读队列；`id` 从 0 开始连续编号。
    ///
    /// - Throws: `AppError.emptyContent`（没有可朗读内容）。
    public static func build(paragraphs: [String]) throws -> [SpeechSegment] {
        guard !paragraphs.isEmpty else {
            throw AppError.emptyContent("章节没有可朗读的段落")
        }
        let segments = TextSegmenter.segments(for: paragraphs, startingID: 0)
        guard !segments.isEmpty else {
            throw AppError.emptyContent("章节没有可朗读的文本")
        }
        return segments
    }

    /// 队列的总 UTF-16 长度（所有片段文本长度之和），用于锁屏时长估算。
    public static func totalUTF16Length(of segments: [SpeechSegment]) -> Int {
        segments.reduce(0) { $0 + $1.utf16Length }
    }

    /// 前 `index` 个片段（不含 `index`）的 UTF-16 长度之和；`index` 越界时按边界夹取。
    public static func completedUTF16Length(of segments: [SpeechSegment], before index: Int) -> Int {
        guard index > 0 else { return 0 }
        let upper = min(index, segments.count)
        var total = 0
        for i in 0..<upper {
            total += segments[i].utf16Length
        }
        return total
    }
}
