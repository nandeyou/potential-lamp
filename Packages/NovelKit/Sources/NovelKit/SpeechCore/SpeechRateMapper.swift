import Foundation

/// 语速倍速与 `AVSpeechUtterance.rate` 的映射（设计方案 4.9）。
///
/// - 用户倍速 `multiplier ∈ [0.5, 2.0]`，默认 1.0，步进 0.05；
/// - `utteranceRate = clamp(AVSpeechUtteranceDefaultSpeechRate * multiplier, min, max)`；
///   AVFoundation 的默认速率是 0.5、范围 0.0…1.0（因此 0.5x → 0.25，2.0x → 1.0）。
///
/// NovelKit 不依赖 AVFoundation，因此把系统常量作为参数默认值固化在这里，由 App 层用实际常量注入校验。
public enum SpeechRateMapper {

    public static let minMultiplier: Double = 0.5
    public static let maxMultiplier: Double = 2.0
    public static let defaultMultiplier: Double = 1.0
    public static let multiplierStep: Double = 0.05

    /// `AVSpeechUtteranceDefaultSpeechRate`。
    public static let defaultUtteranceRate: Float = 0.5
    /// `AVSpeechUtteranceMinimumSpeechRate`。
    public static let minUtteranceRate: Float = 0.0
    /// `AVSpeechUtteranceMaximumSpeechRate`。
    public static let maxUtteranceRate: Float = 1.0

    /// 夹取到 0.5…2.0；非有限值回退到 1.0。
    public static func clampMultiplier(_ multiplier: Double) -> Double {
        guard multiplier.isFinite else { return defaultMultiplier }
        return min(max(multiplier, minMultiplier), maxMultiplier)
    }

    /// 夹取后对齐到 0.05 步进（用于滑块 / 步进器取值）。
    public static func snapMultiplier(_ multiplier: Double) -> Double {
        let clamped = clampMultiplier(multiplier)
        let steps = (clamped / multiplierStep).rounded()
        let snapped = steps * multiplierStep
        let rounded = (snapped * 100).rounded() / 100
        return clampMultiplier(rounded)
    }

    /// 用户倍速 → `AVSpeechUtterance.rate`。
    public static func utteranceRate(for multiplier: Double) -> Float {
        let raw = Double(defaultUtteranceRate) * clampMultiplier(multiplier)
        let clamped = min(max(raw, Double(minUtteranceRate)), Double(maxUtteranceRate))
        return Float(clamped)
    }

    /// 展示用倍速文案：0.1 的整数倍显示一位小数（如 `"1.0x"`、`"1.5x"`），其余两位（如 `"0.75x"`）。
    public static func multiplierText(_ multiplier: Double) -> String {
        let value = snapMultiplier(multiplier)
        let hundredths = Int((value * 100).rounded())
        if hundredths % 10 == 0 {
            return String(format: "%.1fx", Double(hundredths) / 100)
        }
        return String(format: "%.2fx", Double(hundredths) / 100)
    }
}
