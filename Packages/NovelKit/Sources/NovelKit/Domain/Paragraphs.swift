import Foundation

/// 段落切分工具（设计方案 2.4 / 3.4）：所有模块必须使用同一份切分规则，禁止各自 trim / 过滤。
///
/// 约定：
/// - `Cache.content` 是清洗后的纯文本，段落之间用 `\n` 分隔、无空行；
/// - 切分时先把 `\r\n` / `\r` 统一为 `\n`，再按 `\n` 切开，丢弃空行与仅含空白字符的行；
/// - 其余行保留原文（不做首尾裁剪），下标即 `paragraph_index`；
/// - `join(split(x))` 得到规范正文：段落以单个 `\n` 连接、无空行。
///
/// 偏移一律按 **UTF-16 码元**计数（与 `NSRange`、`AVSpeechUtterance.willSpeakRangeOfSpeechString` 对齐）。
public enum Paragraphs {

    /// 把正文切分为段落数组（见类型说明的规则）。
    public static func split(_ content: String) -> [String] {
        let unified = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return unified
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// 把段落数组拼回规范正文（段落之间用单个 `\n` 连接）。
    public static func join(_ paragraphs: [String]) -> String {
        paragraphs.joined(separator: "\n")
    }

    /// 规范正文：`join(split(content))`，即去掉空行、统一换行后的形式。
    public static func canonical(_ content: String) -> String {
        join(split(content))
    }

    /// 段落数组的 UTF-16 总长度（不含分隔换行）。
    public static func totalUTF16Length(_ paragraphs: [String]) -> Int {
        paragraphs.reduce(0) { $0 + $1.utf16.count }
    }
}
