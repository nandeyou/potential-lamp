import AVFoundation
import Foundation

/// 音色选项（只包含系统已安装的中文语音，设计方案 4.9）。
struct VoiceOption: Identifiable, Equatable {
    /// `AVSpeechSynthesisVoice.identifier`。
    let id: String
    let name: String
    let language: String
    let quality: AVSpeechSynthesisVoiceQuality

    var languageText: String {
        switch language {
        case "zh-CN":
            return "中文（中国大陆）"
        case "zh-TW":
            return "中文（中国台湾）"
        case "zh-HK":
            return "中文（中国香港）"
        case "zh-MO":
            return "中文（中国澳门）"
        default:
            if language.hasPrefix("zh-Hans") { return "中文（简体）" }
            if language.hasPrefix("zh-Hant") { return "中文（繁体）" }
            return language
        }
    }

    var qualityText: String {
        switch quality {
        case .default:
            return "默认"
        case .enhanced:
            return "增强"
        case .premium:
            return "高级"
        @unknown default:
            return "系统"
        }
    }
}

/// 解析后的可朗读音色。
struct ResolvedVoice {
    let identifier: String
    let displayName: String
    let language: String
    /// true 表示保存的音色已不存在，回退到了默认中文音色（需提示用户一次并写回新 id）。
    let didFallBack: Bool
    let voice: AVSpeechSynthesisVoice
}

/// 系统中文音色目录（设计方案 4.9）：只列 `language` 以 `zh` 开头的系统已安装音色，
/// `zh-CN`（含 `zh-Hans`）优先，其余中文按语言与名称排序；不提供购买 / 下载引导。
enum VoiceCatalog {

    /// 调试开关：模拟“无中文音色”路径（设置页 DEBUG 区可打开）。
    static let simulateNoVoiceKey = "debug.simulateNoVoice"

    /// 读取系统语音列表；`simulateNoVoice == true` 时返回空列表（用于验证无音色错误路径）。
    static func systemVoices(simulateNoVoice: Bool = false) -> [AVSpeechSynthesisVoice] {
        if simulateNoVoice { return [] }
        return AVSpeechSynthesisVoice.speechVoices()
    }

    /// 过滤并排序中文音色。
    static func options(from voices: [AVSpeechSynthesisVoice]) -> [VoiceOption] {
        let chinese = voices.filter { isChinese($0.language) }
        return chinese.sorted { lhs, rhs in
            let leftRank = rank(lhs.language)
            let rightRank = rank(rhs.language)
            if leftRank != rightRank { return leftRank < rightRank }
            if lhs.language != rhs.language { return lhs.language < rhs.language }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.identifier < rhs.identifier
        }.map {
            VoiceOption(id: $0.identifier, name: $0.name, language: $0.language, quality: $0.quality)
        }
    }

    /// 选择音色：保存的 `voice_id`（仍存在）→ 列表首个中文音色（`zh-CN` 优先）→ 无 → nil（无中文音色）。
    ///
    /// - `savedVoiceID` 非空但已不存在（卸载 / 换机）时，回退到默认中文音色并标记 `didFallBack = true`；
    /// - `voices` 里没有任何中文语音时返回 nil，由调用方进入 `.noVoice` 错误，不退回英文朗读。
    static func resolve(savedVoiceID: String?, voices: [AVSpeechSynthesisVoice]) -> ResolvedVoice? {
        let chinese = voices.filter { isChinese($0.language) }
        guard !chinese.isEmpty else { return nil }
        let sorted = options(from: chinese)

        if let savedVoiceID, !savedVoiceID.isEmpty {
            if let option = sorted.first(where: { $0.id == savedVoiceID }),
               let voice = chinese.first(where: { $0.identifier == savedVoiceID }) {
                return ResolvedVoice(
                    identifier: option.id,
                    displayName: option.name,
                    language: option.language,
                    didFallBack: false,
                    voice: voice
                )
            }
            if let fallback = defaultVoice(from: sorted, chinese: chinese) {
                return ResolvedVoice(
                    identifier: fallback.identifier,
                    displayName: fallback.displayName,
                    language: fallback.language,
                    didFallBack: true,
                    voice: fallback.voice
                )
            }
            return nil
        }
        return defaultVoice(from: sorted, chinese: chinese)
    }

    private static func defaultVoice(from sorted: [VoiceOption], chinese: [AVSpeechSynthesisVoice]) -> ResolvedVoice? {
        for option in sorted {
            if let voice = chinese.first(where: { $0.identifier == option.id }) {
                return ResolvedVoice(
                    identifier: option.id,
                    displayName: option.name,
                    language: option.language,
                    didFallBack: false,
                    voice: voice
                )
            }
        }
        return nil
    }

    private static func isChinese(_ language: String) -> Bool {
        language.lowercased().hasPrefix("zh")
    }

    /// 排序权重：`zh-CN` / `zh-Hans` 系列优先（0），其余中文（1）。
    private static func rank(_ language: String) -> Int {
        let normalized = language.replacingOccurrences(of: "_", with: "-").lowercased()
        if normalized == "zh-cn" || normalized == "zh-hans" || normalized == "zh-hans-cn" {
            return 0
        }
        return 1
    }
}
