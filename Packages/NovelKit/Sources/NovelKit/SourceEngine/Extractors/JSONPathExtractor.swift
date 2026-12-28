import Foundation

/// JSONPath 提取器（受限子集，基于 `JSONPath`，设计方案 3.3）。
///
/// - 作用域必须是 JSON：`.json` 直接使用；`.string` 先按 JSON 解析（管道中正则捕获到 JSON 片段的情形）；HTML 作用域 → `AppError.parsing`；
/// - 列表上下文：表达式结果只有一个值且该值是数组时返回其元素，否则把所有命中值作为 item（`[*]` / `..key` 产生的多结果）；
/// - 字段上下文：取第一个结果；null / 缺失 → nil（空）；字符串/数字/布尔 → 文本（数字去掉多余的 `.0`）；
///   对象/数组作为字段值 → `AppError.parsing`（类型错误）；
/// - 语法不在子集内（过滤、切片、脚本、函数）→ `JSONPath.parse` 抛 `AppError.validation`。
enum JSONPathExtractor {

    static func rootValue(_ input: ExtractionInput) throws -> JSONValue {
        switch input {
        case let .json(value):
            return value
        case let .string(text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else {
                throw AppError.parsing("JSONPath 提取器需要 JSON 输入，当前文本不是 JSON")
            }
            return try JSONPath.parseJSONValue(from: Data(trimmed.utf8))
        case .document, .element:
            throw AppError.parsing("JSONPath 提取器只能用于 JSON 响应（当前作用域是 HTML，应使用 css 或 regex）")
        }
    }

    static func list(_ extractor: Extractor, in input: ExtractionInput) throws -> [ExtractionInput] {
        let root = try rootValue(input)
        let results = try JSONPath.evaluate(extractor.expr, on: root)
        if results.isEmpty { return [] }
        if results.count == 1, case let .array(items) = results[0] {
            return items.map { ExtractionInput.json($0) }
        }
        return results.map { ExtractionInput.json($0) }
    }

    static func single(_ extractor: Extractor, in input: ExtractionInput) throws -> ExtractionInput? {
        let root = try rootValue(input)
        let results = try JSONPath.evaluate(extractor.expr, on: root)
        guard let first = results.first else { return nil }
        switch first {
        case .null:
            return nil
        case .object, .array:
            throw AppError.parsing("JSONPath 字段结果不是标量（对象/数组）：\(extractor.expr)")
        case .string, .number, .bool:
            guard let text = first.scalarText() else { return nil }
            return .string(text)
        }
    }
}
