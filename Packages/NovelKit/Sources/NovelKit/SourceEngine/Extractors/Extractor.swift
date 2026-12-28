import Foundation
import SwiftSoup

/// 提取器的输入 / 中间值（设计方案 3.3）。
///
/// 列表项作用域与字段管道中间结果共用同一个类型：
/// - `search.list` / `toc.list` 在页面作用域（`.document` 或 `.json`）上求值，得到一组列表项；
/// - 字段在列表项作用域上执行提取器管道（1–6 个），前一个提取器的输出是后一个的输入，空结果提前终止返回空。
enum ExtractionInput {
    /// 整页 HTML 文档（搜索 / 详情 / 目录 / 正文的页面作用域）。
    case document(HTMLDocument)
    /// 单个 HTML 元素（CSS 列表项、CSS 字段中间结果）。
    case element(Element)
    /// JSON 值（JSONPath 页面 / 列表项）。
    case json(JSONValue)
    /// 纯文本或 HTML 片段（正则列表项 / 正则字段结果）。
    case string(String)
}

extension Extractor {

    /// `attr` 选项（仅 css 对象形式有效）。
    var cssAttr: String? {
        if case let .object(object) = self, object.engine == .css {
            return object.attr
        }
        return nil
    }

    /// `group` 选项（仅 regex；缺省 0 表示整个匹配）。
    var regexGroup: Int {
        if case let .object(object) = self, object.engine == .regex {
            return max(0, object.group ?? 0)
        }
        return 0
    }

    /// `flags` 选项（仅 regex；`i/m/s/x` 子集）。
    var regexFlags: String? {
        if case let .object(object) = self, object.engine == .regex {
            return object.flags
        }
        return nil
    }
}

/// 提取器调度（设计方案 3.3 表）。
///
/// 引擎语义摘要：
/// - `css`：列表上下文返回所有匹配元素（每个元素一个 item）；字段上下文取第一个匹配元素，默认块感知文本（`<br>` 与块级标签为换行），
///   `attr` 给出时取属性值（属性缺失返回空串）；作用域是字符串时先按 HTML 片段解析。
/// - `regex`：输入是“当前作用域的文本或序列化 HTML”——HTML 文档/元素用序列化 HTML，JSON 用紧凑 JSON 文本，字符串原样；
///   列表上下文返回所有匹配（按出现顺序），字段上下文取第一个匹配的第 `group` 组（默认 0 整个匹配）；`group` 超出范围 → `AppError.parsing`。
/// - `jsonpath`：见 `JSONPathExtractor`。
/// - `xpath`：默认构建未启用，直接 `AppError.unsupportedEngine("xpath")`。
enum Extractors {

    // MARK: - 列表上下文

    /// 在页面/元素作用域上求值 `search.list` / `toc.list`，返回列表项（可能为空数组）。
    static func listItems(_ extractor: Extractor, from input: ExtractionInput) throws -> [ExtractionInput] {
        switch extractor.engine {
        case .css:
            return try CSSExtractor.list(extractor, in: input)
        case .regex:
            return try RegexExtractor.list(extractor, in: input)
        case .jsonpath:
            return try JSONPathExtractor.list(extractor, in: input)
        case .xpath:
            throw AppError.unsupportedEngine("xpath")
        }
    }

    // MARK: - 字段上下文

    /// 字段提取（单个提取器或 1–6 个提取器的管道）：返回清理了首尾空白与零宽字符的文本；空结果返回 `""`。
    static func fieldString(_ field: Field, in input: ExtractionInput) throws -> String {
        let extractors = field.extractors
        guard !extractors.isEmpty else { return "" }
        var current: ExtractionInput? = input
        for extractor in extractors {
            guard let value = current else { return "" }
            switch extractor.engine {
            case .css:
                current = try CSSExtractor.single(extractor, in: value)
            case .regex:
                current = try RegexExtractor.single(extractor, in: value)
            case .jsonpath:
                current = try JSONPathExtractor.single(extractor, in: value)
            case .xpath:
                throw AppError.unsupportedEngine("xpath")
            }
        }
        guard let final = current else { return "" }
        let text = try finalize(final)
        return ParagraphNormalizer.trimmedExtraction(text)
    }

    /// URL 字段求值：模板（`{{变量}}` 渲染）或提取器/管道；结果经协议白名单解析为绝对 URL；空结果 → nil。
    ///
    /// - 模板：`variables` 只包含该字段允许的变量（设计方案 3.2 表），未知变量抛 `AppError.parsing`；
    /// - 提取器/管道：先按字段规则得到文本，空 → nil，否则相对 `base` 解析。
    static func urlValue(
        _ field: URLField,
        in input: ExtractionInput,
        variables: [String: String],
        base: URL?
    ) throws -> URL? {
        switch field {
        case let .template(template):
            let rendered = try URLTemplateRenderer.render(template, variables: variables)
            return try URLResolver.resolve(rendered, relativeTo: base)
        case let .extractor(extractor):
            return try urlFromExtractors([extractor], in: input, base: base)
        case let .pipe(extractors):
            return try urlFromExtractors(extractors, in: input, base: base)
        }
    }

    private static func urlFromExtractors(_ extractors: [Extractor], in input: ExtractionInput, base: URL?) throws -> URL? {
        let text = try fieldString(.pipe(extractors), in: input)
        guard !text.isEmpty else { return nil }
        return try URLResolver.resolve(text, relativeTo: base)
    }

    /// 管道最终值的文本化：
    /// - 元素/文档 → 块感知文本（保留 `<br>` 与块级边界的换行）并按 `ParagraphNormalizer` 规范化空白（每行压缩空白并 trim、丢空行）；
    /// - 字符串原样（仅由调用方做首尾清理）；
    /// - JSON 仅允许标量（对象/数组 → `AppError.parsing`）。
    static func finalize(_ input: ExtractionInput) throws -> String {
        switch input {
        case let .document(document):
            return ParagraphNormalizer.normalized(HTMLText.blockAwareText(of: document.document))
        case let .element(element):
            return ParagraphNormalizer.normalized(HTMLText.blockAwareText(of: element))
        case let .string(text):
            return text
        case let .json(value):
            guard let text = value.scalarText() else {
                throw AppError.parsing("JSONPath 字段结果不是标量（对象/数组），无法作为文本字段")
            }
            return text
        }
    }
}
