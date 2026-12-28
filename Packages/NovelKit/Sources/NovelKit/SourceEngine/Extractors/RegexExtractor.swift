import Foundation

/// 正则提取器（`NSRegularExpression`，设计方案 3.3）。
///
/// - 输入文本：字符串原样；HTML 文档/元素用序列化 HTML；JSON 用紧凑 JSON 文本；
/// - 列表上下文：返回所有匹配（按出现顺序），每个匹配取第 `group` 组文本作为 item（`group` 缺省 0 = 整个匹配）；
/// - 字段上下文：取第一个匹配的第 `group` 组文本；
/// - `flags` 仅支持 `i`（忽略大小写）、`m`（^/$ 按行）、`s`（`.` 匹配换行）、`x`（忽略空白与注释）；
/// - 编译失败 / 标志非法 / `group` 超出分组数 → `AppError.parsing`（校验层已保证编译与标志合法，运行时再兜底一次）。
enum RegexExtractor {

    static func compile(pattern: String, flags: String?) throws -> NSRegularExpression {
        var options: NSRegularExpression.Options = []
        for flag in flags ?? "" {
            switch flag {
            case "i":
                options.insert(.caseInsensitive)
            case "m":
                options.insert(.anchorsMatchLines)
            case "s":
                options.insert(.dotMatchesLineSeparators)
            case "x":
                options.insert(.allowCommentsAndWhitespace)
            default:
                throw AppError.parsing("正则标志非法：\(flag)（仅支持 i/m/s/x）")
            }
        }
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            throw AppError.parsing("正则表达式无法编译：\(pattern)")
        }
    }

    /// 正则提取器的输入文本。
    static func stringInput(_ input: ExtractionInput) throws -> String {
        switch input {
        case let .string(text):
            return text
        case let .element(element):
            do {
                return try element.outerHtml()
            } catch {
                throw AppError.parsing("HTML 元素序列化失败")
            }
        case let .document(document):
            return try document.html()
        case let .json(value):
            return value.compactJSONString()
        }
    }

    static func list(_ extractor: Extractor, in input: ExtractionInput) throws -> [ExtractionInput] {
        let regex = try compile(pattern: extractor.expr, flags: extractor.regexFlags)
        let group = extractor.regexGroup
        let text = try stringInput(input)
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        var items: [ExtractionInput] = []
        for match in matches {
            guard let range = try captureRange(of: match, group: group) else { continue }
            items.append(.string(ns.substring(with: range)))
        }
        return items
    }

    static func single(_ extractor: Extractor, in input: ExtractionInput) throws -> ExtractionInput? {
        let regex = try compile(pattern: extractor.expr, flags: extractor.regexFlags)
        let group = extractor.regexGroup
        let text = try stringInput(input)
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        guard let range = try captureRange(of: match, group: group) else { return nil }
        return .string(ns.substring(with: range))
    }

    /// 取第 `group` 个分组的范围；`group` 超出分组数 → `AppError.parsing`；可选组未参与匹配 → nil。
    private static func captureRange(of match: NSTextCheckingResult, group: Int) throws -> NSRange? {
        guard group < match.numberOfRanges else {
            throw AppError.parsing("正则分组 group=\(group) 超出匹配的分组数（共 \(max(0, match.numberOfRanges - 1)) 个捕获组）")
        }
        let range = match.range(at: group)
        guard range.location != NSNotFound else { return nil }
        return range
    }
}
