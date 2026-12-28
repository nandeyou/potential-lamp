import Foundation

/// 语速估算器（设计方案 4.2 / 4.6）：根据已完成片段的实际耗时与 UTF-16 长度估算每秒码元数，
/// 为锁屏 / 控制中心的“估算时长、已播时间”提供近似值（系统 TTS 无法预知真实时长）。
///
/// - 基线 `baselineUTF16PerSecond` 归一到用户倍速 1.0x 下的每秒 UTF-16 码元数；
/// - 样本按指数滑动平均（新样本权重 0.3）自适应；首个有效样本直接作为基线；
/// - 样本会夹取到合理区间，避免短暂片段（启动延迟、系统卡顿）把估算拉飞；
/// - 换音色 / 换章节时可调用 `reset()` 回到默认基线。
public struct SpeechRateEstimator: Equatable, Sendable {

    /// 默认基线：中文系统语音在 1.0x 下约每秒 5 个 UTF-16 码元。
    public static let defaultUTF16PerSecond: Double = 5.0
    /// 合理区间（每秒 UTF-16 码元，已归一到 1.0x）。
    public static let plausibleRange: ClosedRange<Double> = 1.5...20.0
    /// 新样本权重。
    public static let smoothingWeight: Double = 0.3

    /// 归一后的基线（每秒 UTF-16 码元 @ 1.0x）。
    public private(set) var baselineUTF16PerSecond: Double
    /// 已采纳的有效样本数。
    public private(set) var sampleCount: Int

    public init(baselineUTF16PerSecond: Double = SpeechRateEstimator.defaultUTF16PerSecond) {
        self.baselineUTF16PerSecond = Self.clampBaseline(baselineUTF16PerSecond)
        self.sampleCount = 0
    }

    /// 重置为默认基线（清空样本）；换音色 / 新会话时调用。
    public mutating func reset(baselineUTF16PerSecond: Double = SpeechRateEstimator.defaultUTF16PerSecond) {
        self = SpeechRateEstimator(baselineUTF16PerSecond: baselineUTF16PerSecond)
    }

    /// 记录一个已完成片段：实际耗时（秒）、片段 UTF-16 长度、当时的用户倍速。
    /// 无效样本（长度 ≤ 0、耗时 ≤ 0、非有限值）被忽略，不改变基线。
    public mutating func record(utf16Length: Int, duration: Double, multiplier: Double = SpeechRateMapper.defaultMultiplier) {
        guard utf16Length > 0, duration.isFinite, duration > 0 else { return }
        let clampedMultiplier = SpeechRateMapper.clampMultiplier(multiplier)
        let observed = (Double(utf16Length) / duration) / clampedMultiplier
        let sample = Self.clampBaseline(observed)
        if sampleCount == 0 {
            baselineUTF16PerSecond = sample
        } else {
            let weight = Self.smoothingWeight
            baselineUTF16PerSecond = Self.clampBaseline((1 - weight) * baselineUTF16PerSecond + weight * sample)
        }
        if sampleCount < Int.max {
            sampleCount += 1
        }
    }

    /// 当前倍速下的估算速度（每秒 UTF-16 码元）；倍速越高速度越快。
    public func utf16PerSecond(multiplier: Double = SpeechRateMapper.defaultMultiplier) -> Double {
        baselineUTF16PerSecond * SpeechRateMapper.clampMultiplier(multiplier)
    }

    /// 估算朗读 `utf16Length` 个码元所需秒数；长度 ≤ 0 返回 0。
    public func estimatedDuration(utf16Length: Int, multiplier: Double = SpeechRateMapper.defaultMultiplier) -> Double {
        guard utf16Length > 0 else { return 0 }
        return Double(utf16Length) / utf16PerSecond(multiplier: multiplier)
    }

    /// 估算已播秒数：已完成片段的总码元数 + 当前片段内已读码元数。
    public func estimatedElapsed(
        completedUTF16: Int,
        currentUTF16: Int = 0,
        multiplier: Double = SpeechRateMapper.defaultMultiplier
    ) -> Double {
        let total = max(0, completedUTF16) + max(0, currentUTF16)
        guard total > 0 else { return 0 }
        return Double(total) / utf16PerSecond(multiplier: multiplier)
    }

    /// 估算进度（0…1）：已播码元数 / 全章总码元数。
    public func estimatedProgress(
        completedUTF16: Int,
        currentUTF16: Int = 0,
        totalUTF16: Int
    ) -> Double {
        guard totalUTF16 > 0 else { return 0 }
        let elapsed = Double(max(0, completedUTF16) + max(0, currentUTF16))
        return min(max(elapsed / Double(totalUTF16), 0), 1)
    }

    private static func clampBaseline(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return defaultUTF16PerSecond }
        return min(max(value, plausibleRange.lowerBound), plausibleRange.upperBound)
    }
}
