import Foundation

/// JSONPath 受限子集（设计方案 3.3）：只支持 `$`、`.key`、`['key']`、`["key"]`、`[n]`、`[*]`、`..key`。
/// 不支持过滤表达式、切片、脚本、函数；出现这些语法直接抛 `AppError.validation`（校验/测试时报错）。
public enum JSONPath {

    public struct Expression: Equatable, Sendable {
        public enum Step: Equatable, Sendable {
            /// `.key` 或 `['key']`
            case key(String)
            /// `[n]`
            case index(Int)
            /// `[*]`
            case wildcard
            /// `..key`
            case recursiveKey(String)
        }

        public let source: String
        public let steps: [Step]

        public init(source: String, steps: [Step]) {
            self.source = source
            self.steps = steps
        }
    }

    // MARK: - 解析

    public static func parse(_ expr: String) throws -> Expression {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$") else {
            throw AppError.validation(pointer: "", message: "JSONPath 必须以 $ 开头：\(expr)")
        }
        let chars = Array(trimmed)
        var index = 1
        var steps: [Expression.Step] = []

        func readKey(until terminators: Set<Character>) throws -> String {
            let start = index
            while index < chars.count, !terminators.contains(chars[index]) {
                index += 1
            }
            let key = String(chars[start..<index])
            guard !key.isEmpty else {
                throw AppError.validation(pointer: "", message: "JSONPath 语法错误（缺少 key）：\(expr)")
            }
            return key
        }

        while index < chars.count {
            let ch = chars[index]
            if ch == "." {
                if index + 1 < chars.count, chars[index + 1] == "." {
                    // ..key
                    index += 2
                    let key = try readKey(until: [".", "["])
                    steps.append(.recursiveKey(key))
                } else {
                    index += 1
                    let key = try readKey(until: [".", "["])
                    if key.contains("*") || key.contains("?") || key.contains("(") || key.contains(" ") {
                        throw AppError.validation(pointer: "", message: "JSONPath 不支持该语法（过滤/通配 key/函数）：\(expr)")
                    }
                    steps.append(.key(key))
                }
            } else if ch == "[" {
                guard let close = chars[index...].firstIndex(of: "]") else {
                    throw AppError.validation(pointer: "", message: "JSONPath 缺少 ]：\(expr)")
                }
                let inner = String(chars[(index + 1)..<close]).trimmingCharacters(in: .whitespaces)
                if inner == "*" {
                    steps.append(.wildcard)
                } else if inner.hasPrefix("'") && inner.hasSuffix("'") && inner.count >= 2 {
                    steps.append(.key(String(inner.dropFirst().dropLast())))
                } else if inner.hasPrefix("\"") && inner.hasSuffix("\"") && inner.count >= 2 {
                    steps.append(.key(String(inner.dropFirst().dropLast())))
                } else if let number = Int(inner), number >= 0 {
                    steps.append(.index(number))
                } else {
                    throw AppError.validation(
                        pointer: "",
                        message: "JSONPath 不支持该下标写法（仅支持 [n]、[*]、['key']；不支持切片/过滤/函数）：[\(inner)]"
                    )
                }
                index = close + 1
            } else {
                throw AppError.validation(pointer: "", message: "JSONPath 语法错误（位置 \(index)）：\(expr)")
            }
        }
        return Expression(source: expr, steps: steps)
    }

    // MARK: - 求值

    /// 在 `root` 上求值，返回全部命中值（按文档顺序）。
    public static func evaluate(_ expression: Expression, on root: JSONValue) -> [JSONValue] {
        var current: [JSONValue] = [root]
        for step in expression.steps {
            var next: [JSONValue] = []
            switch step {
            case .key(let key):
                for value in current {
                    if case .object(let object) = value, let child = object[key] {
                        next.append(child)
                    }
                }
            case .index(let index):
                for value in current {
                    if case .array(let items) = value, index >= 0, index < items.count {
                        next.append(items[index])
                    }
                }
            case .wildcard:
                for value in current {
                    switch value {
                    case .array(let items):
                        next.append(contentsOf: items)
                    case .object(let object):
                        next.append(contentsOf: object.keys.sorted().compactMap { object[$0] })
                    default:
                        break
                    }
                }
            case .recursiveKey(let key):
                for value in current {
                    collectRecursive(key: key, from: value, into: &next)
                }
            }
            current = next
            if current.isEmpty { break }
        }
        return current
    }

    private static func collectRecursive(key: String, from value: JSONValue, into output: inout [JSONValue]) {
        switch value {
        case .object(let object):
            if let hit = object[key] {
                output.append(hit)
            }
            for childKey in object.keys.sorted() {
                if let child = object[childKey] {
                    collectRecursive(key: key, from: child, into: &output)
                }
            }
        case .array(let items):
            for item in items {
                collectRecursive(key: key, from: item, into: &output)
            }
        default:
            break
        }
    }

    /// 解析 + 求值（便捷入口）。语法错误抛 `AppError.validation`。
    public static func evaluate(_ expr: String, on root: JSONValue) throws -> [JSONValue] {
        try evaluate(try parse(expr), on: root)
    }

    /// 把 JSON 文本解析成 `JSONValue`（供 JSONPath 使用）；失败抛 `AppError.parsing`。
    public static func parseJSONValue(from data: Data) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw AppError.parsing("JSON 解析失败：\(error)")
        }
    }
}
