import Foundation

/// 文本规范化与分段（设计方案 3.4 第 6 步）。只做清洗，不做切分规则以外的加工：
/// `\r\n` / `\r` → `\n`；NBSP、全角空格、制表符 → 普通空格；删除零宽字符（U+200B、U+FEFF、U+200C）；
/// 每行压缩连续空白并 trim；丢弃空行；段落之间用单个 `\n` 连接。
/// 最终段落数组与 `Paragraphs.split` 的切分结果一致（`Paragraphs.split(ParagraphNormalizer.normalized(text))`）。
public enum ParagraphNormalizer {

    /// 规范化后的多行文本（段落以 `\n` 分隔、无空行）。
    public static func normalized(_ text: String) -> String {
        paragraphs(from: text).joined(separator: "\n")
    }

    /// 切分为规范化段落数组。
    public static func paragraphs(from text: String) -> [String] {
        let unified = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var result: [String] = []
        for rawLine in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = cleanLine(String(rawLine))
            if !line.isEmpty {
                result.append(line)
            }
        }
        return result
    }

    /// 单行清理：替换特殊空白、删除零宽字符、压缩连续空格、trim。
    public static func cleanLine(_ line: String) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(line.count)
        var lastWasSpace = true // 行首不保留空格
        for scalar in line.unicodeScalars {
            switch scalar {
            case "\u{00A0}", "\u{3000}", "\t", " ":
                if !lastWasSpace {
                    cleaned.unicodeScalars.append(" ")
                    lastWasSpace = true
                }
            case "\u{200B}", "\u{FEFF}", "\u{200C}":
                continue
            default:
                cleaned.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        // 去掉行尾可能多出的一个空格
        if cleaned.hasSuffix(" ") {
            cleaned.removeLast()
        }
        return cleaned
    }

    /// 提取结果统一清理：trim 首尾空白、NBSP 与零宽字符（保留中间内容原样）。
    public static func trimmedExtraction(_ text: String) -> String {
        var scalars = Array(text.unicodeScalars)
        let trimmable: Set<Unicode.Scalar> = [" ", "\t", "\n", "\r", "\u{00A0}", "\u{3000}", "\u{200B}", "\u{FEFF}", "\u{200C}"]
        while let first = scalars.first, trimmable.contains(first) {
            scalars.removeFirst()
        }
        while let last = scalars.last, trimmable.contains(last) {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// 有效字符数：去掉所有空白字符（含换行）后的字符个数。
    public static func effectiveCharacterCount(_ text: String) -> Int {
        text.reduce(0) { $0 + ($1.isWhitespace ? 0 : 1) }
    }
}
