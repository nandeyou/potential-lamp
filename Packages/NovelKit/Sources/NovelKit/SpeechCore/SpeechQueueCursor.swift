import Foundation

/// 单章朗读队列游标（设计方案 4.4）：纯逻辑的“当前片段 / 推进 / 跳转 / 重置”状态，
/// 供 App 层 `TTSController` 使用，并可在 NovelKit 单测里做长时间随机操作的一致性验证。
///
/// 不变量：
/// - `segments` 为空时 `isFinished == true` 且 `current == nil`；
/// - `isFinished == false` 时 `currentIndex ∈ 0..<segments.count` 且 `current == segments[currentIndex]`；
/// - `advance()` 只前进不后退；读完最后一段后 `isFinished == true`，继续调用仍返回 nil；
/// - `jump(to:)` 把下标夹取到 `0..<segments.count` 并清除完成标记（空队列除外）。
public struct SpeechQueueCursor: Equatable, Sendable {

    public let segments: [SpeechSegment]
    /// 当前片段下标；完成或空队列时为最后一个下标（空队列为 0）。
    public private(set) var currentIndex: Int
    /// 是否已读完本章全部片段。
    public private(set) var isFinished: Bool

    public init(segments: [SpeechSegment], startIndex: Int = 0) {
        self.segments = segments
        if segments.isEmpty {
            self.currentIndex = 0
            self.isFinished = true
        } else {
            self.currentIndex = min(max(startIndex, 0), segments.count - 1)
            self.isFinished = false
        }
    }

    /// 当前要朗读的片段；已完成或空队列为 nil。
    public var current: SpeechSegment? {
        guard !isFinished, segments.indices.contains(currentIndex) else { return nil }
        return segments[currentIndex]
    }

    /// 是否存在下一段（当前未完成）。
    public var hasNext: Bool {
        !isFinished && currentIndex + 1 < segments.count
    }

    /// 当前段之前已完成片段的 UTF-16 总长度。
    public var completedUTF16Length: Int {
        guard !segments.isEmpty else { return 0 }
        return SpeechQueueBuilder.completedUTF16Length(of: segments, before: min(currentIndex, segments.count))
    }

    /// 本章全部片段的 UTF-16 总长度。
    public var totalUTF16Length: Int {
        SpeechQueueBuilder.totalUTF16Length(of: segments)
    }

    /// 推进到下一段；已在本章最后一段时标记完成并返回 nil。
    @discardableResult
    public mutating func advance() -> SpeechSegment? {
        guard !segments.isEmpty else {
            isFinished = true
            return nil
        }
        if currentIndex + 1 < segments.count {
            currentIndex += 1
            isFinished = false
            return segments[currentIndex]
        }
        isFinished = true
        return nil
    }

    /// 跳到指定下标（夹取到合法范围）；空队列保持完成状态。
    public mutating func jump(to index: Int) {
        guard !segments.isEmpty else {
            currentIndex = 0
            isFinished = true
            return
        }
        currentIndex = min(max(index, 0), segments.count - 1)
        isFinished = false
    }

    /// 回到本章第一段重新开始；空队列保持完成状态。
    public mutating func restart() {
        jump(to: 0)
    }
}
