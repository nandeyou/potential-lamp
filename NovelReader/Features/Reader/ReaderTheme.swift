import SwiftUI

/// 阅读主题（设计方案 RD-02）：纸白 / 护眼黄 / 豆沙绿 / 夜间黑。
enum ReaderTheme: String, CaseIterable, Identifiable, Sendable {
    case paper
    case eyeCare
    case beanPaste
    case night

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paper:
            return "纸白"
        case .eyeCare:
            return "护眼黄"
        case .beanPaste:
            return "豆沙绿"
        case .night:
            return "夜间黑"
        }
    }

    var isDark: Bool { self == .night }

    var background: Color {
        switch self {
        case .paper:
            return Color(red: 0.98, green: 0.97, blue: 0.94)
        case .eyeCare:
            return Color(red: 0.95, green: 0.91, blue: 0.78)
        case .beanPaste:
            return Color(red: 0.80, green: 0.88, blue: 0.80)
        case .night:
            return Color(red: 0.07, green: 0.07, blue: 0.08)
        }
    }

    var text: Color {
        switch self {
        case .paper:
            return Color(red: 0.16, green: 0.14, blue: 0.12)
        case .eyeCare:
            return Color(red: 0.20, green: 0.16, blue: 0.10)
        case .beanPaste:
            return Color(red: 0.12, green: 0.18, blue: 0.13)
        case .night:
            return Color(red: 0.82, green: 0.82, blue: 0.79)
        }
    }

    var secondaryText: Color {
        switch self {
        case .paper:
            return Color(red: 0.45, green: 0.42, blue: 0.38)
        case .eyeCare:
            return Color(red: 0.45, green: 0.38, blue: 0.26)
        case .beanPaste:
            return Color(red: 0.33, green: 0.42, blue: 0.34)
        case .night:
            return Color(red: 0.55, green: 0.55, blue: 0.53)
        }
    }

    var separator: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.08)
    }

    /// 听书当前段的高亮底色（M4）：四种主题下都能与正文、底色区分，且不压过文字对比度。
    var ttsHighlight: Color {
        switch self {
        case .paper:
            return Color(red: 0.93, green: 0.78, blue: 0.48).opacity(0.32)
        case .eyeCare:
            return Color(red: 0.95, green: 0.72, blue: 0.30).opacity(0.36)
        case .beanPaste:
            return Color(red: 0.95, green: 0.82, blue: 0.42).opacity(0.42)
        case .night:
            return Color(red: 0.86, green: 0.73, blue: 0.55).opacity(0.26)
        }
    }

    /// 应用主题：手动指定用 `theme`；跟随系统时浅色用纸白、深色用夜间黑。
    static func effective(theme: ReaderTheme, followSystem: Bool, systemDark: Bool) -> ReaderTheme {
        guard followSystem else { return theme }
        return systemDark ? .night : .paper
    }
}
