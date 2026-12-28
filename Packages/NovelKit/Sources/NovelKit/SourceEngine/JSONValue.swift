import Foundation

/// 内部 JSON 值模型：供书源校验（L1/L2）、批量包解析与导出使用。
///
/// - 解码用 `JSONDecoder` 的单值容器依次尝试 Bool → Double → String → Array → Object：
///   `JSONDecoder` 严格区分 Bool 与数字（不会把 `1` 解码成 `true`），数字统一存为 `Double`；
/// - 整数判断用 `intValue`（有限、无小数部分、在精确整数范围内），`15.0` 视为整数，`15.5` / `true` / `"15"` 不算；
/// - 编码时对象键按字典序输出，数字以 `Double` 编码（整数形式如 `15` 仍输出为 `15`）。
public enum JSONValue: Codable, Equatable, Sendable {

    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 值")
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .object(dictionary):
            var container = encoder.container(keyedBy: DynamicKey.self)
            for key in dictionary.keys.sorted() {
                if let value = dictionary[key] {
                    try container.encode(value, forKey: DynamicKey(key))
                }
            }
        case let .array(items):
            var container = encoder.unkeyedContainer()
            for item in items {
                try container.encode(item)
            }
        case let .string(value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case let .number(value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case let .bool(value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int?

        init(_ key: String) {
            self.stringValue = key
            self.intValue = nil
        }

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}

extension JSONValue {

    var objectValue: [String: JSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    /// 整数视图：仅当值是有限、无小数部分且在 ±2^53 以内的数字时返回。
    var intValue: Int? {
        guard case let .number(value) = self,
              value.isFinite,
              value.rounded() == value,
              abs(value) <= 9_007_199_254_740_992
        else {
            return nil
        }
        return Int(value)
    }

    /// JSON 文本（紧凑、键排序、不转义斜杠），用于把已校验的子树重新编码后交给 `JSONDecoder` 解码为强类型文档。
    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

extension JSONValue {

    /// 紧凑 JSON 文本（键排序、不转义斜杠）：供正则提取器/日志摘要使用。
    func compactJSONString() -> String {
        guard let data = try? jsonData() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// 标量转字段文本：字符串原样、数字去掉多余 `.0`、布尔 `true/false`、null → nil；对象/数组不是标量。
    func scalarText() -> String? {
        switch self {
        case .string(let value): return value
        case .number(let value):
            if value.isFinite, value.rounded() == value, abs(value) <= 9_007_199_254_740_992 {
                return String(Int(value))
            }
            return String(value)
        case .bool(let value): return value ? "true" : "false"
        case .null, .object, .array: return nil
        }
    }
}
