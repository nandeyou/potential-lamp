import Foundation
import SwiftSoup

/// CSS 提取器（SwiftSoup，设计方案 3.3）。
///
/// - 列表上下文：返回所有匹配元素，每个元素作为一个 item 作用域；
/// - 字段上下文：取第一个匹配元素；`attr` 给出时返回属性值（属性缺失返回空串，由调用方视为空结果），
///   否则返回元素本身（最终由块感知文本转成字符串）；
/// - 作用域为字符串（正则列表项 / 管道中间结果）时先按 HTML 片段解析；
/// - 作用域为 JSON 时属于类型不匹配 → `AppError.parsing`；
/// - 选择器无效或求值失败 → `AppError.parsing`；空匹配不算错误（返回空）。
enum CSSExtractor {

    static func list(_ extractor: Extractor, in input: ExtractionInput) throws -> [ExtractionInput] {
        try query(extractor.expr, in: input).map { ExtractionInput.element($0) }
    }

    static func single(_ extractor: Extractor, in input: ExtractionInput) throws -> ExtractionInput? {
        let elements = try query(extractor.expr, in: input)
        guard let first = elements.first else { return nil }
        if let attr = extractor.cssAttr {
            let value = try first.attr(attr)
            return .string(value)
        }
        return .element(first)
    }

    static func query(_ selector: String, in input: ExtractionInput) throws -> [Element] {
        switch input {
        case let .document(document):
            return try document.select(selector)
        case let .element(element):
            do {
                return try element.select(selector).array()
            } catch {
                throw AppError.parsing("CSS 选择器无效或无法求值：\(selector)")
            }
        case let .string(text):
            // 正则列表项 / 字段管道中间结果：把字符串当作 HTML 片段解析后再选择。
            let fragment = try HTMLDocument.parse(text)
            return try fragment.select(selector)
        case .json:
            throw AppError.parsing("CSS 提取器不能作用于 JSON 数据（当前作用域是 JSON，应使用 jsonpath）")
        }
    }
}
