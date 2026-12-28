import Foundation

/// URL 模板渲染与 URL 解析（设计方案 3.2）。
///
/// - `{{keyword}}`：先按 `queryCharset` 把关键词编码成字节，再做 RFC 3986 百分号编码（空格为 `%20`，`+` 不会被当作空格）；
/// - `{{bookUrl}}` / `{{chapterUrl}}`：替换为已经解析好的绝对 URL，不做额外编码；
/// - 未知变量、残留 `{{…}}` / 花括号、结果不是 http/https → 抛 `AppError.parsing`。
public enum URLTemplateRenderer {

    /// 关键词百分号编码：未保留字符（`A-Z a-z 0-9 - . _ ~`）原样，其余按字节编码为大写 `%XX`。
    public static func encodeKeyword(_ keyword: String, charset: KeywordCharset) -> String {
        let bytes: [UInt8]
        switch charset {
        case .utf8:
            bytes = Array(keyword.utf8)
        case .gbk, .gb18030:
            if let data = keyword.data(using: CharsetDecoder.gb18030Encoding) {
                bytes = Array(data)
            } else {
                // 目标字符集无法表示的字符（如 emoji）：退回 UTF-8 字节，避免整条规则失效。
                bytes = Array(keyword.utf8)
            }
        }
        return percentEncode(bytes)
    }

    /// 对 UTF-8 字节做 RFC 3986 百分号编码（仅 `A-Z a-z 0-9 - . _ ~` 不编码）。
    public static func percentEncode(_ bytes: [UInt8]) -> String {
        var output = ""
        output.reserveCapacity(bytes.count * 3)
        for byte in bytes {
            if isUnreserved(byte) {
                output.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                output += String(format: "%%%02X", byte)
            }
        }
        return output
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
            return true
        default:
            return false
        }
    }

    /// 渲染模板：`variables` 是本次允许的变量名 → 已准备好的替换值（`keyword` 需由调用方先编码）。
    /// 模板中出现的每个 `{{name}}` 都必须在 `variables` 里；替换后不得残留 `{` 或 `}`。
    public static func render(_ template: String, variables: [String: String]) throws -> String {
        var output = ""
        var remainder = template[...]
        while let open = remainder.range(of: "{{") {
            output += remainder[..<open.lowerBound]
            let afterOpen = remainder[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else {
                throw AppError.parsing("URL 模板变量语法不完整（缺少 }}）：\(template)")
            }
            let name = String(afterOpen[..<close.lowerBound])
            guard !name.isEmpty, !name.contains("{") else {
                throw AppError.parsing("URL 模板变量语法非法：\(template)")
            }
            guard let value = variables[name] else {
                let allowed = variables.keys.sorted().map { "{{\($0)}}" }.joined(separator: "、")
                throw AppError.parsing("URL 模板使用了未知变量 {{\(name)}}（允许：\(allowed.isEmpty ? "无" : allowed)）")
            }
            output += value
            remainder = afterOpen[close.upperBound...]
        }
        output += remainder
        if output.contains("{") || output.contains("}") {
            throw AppError.parsing("URL 模板替换后残留花括号（字面花括号须写成 %7B / %7D）：\(template)")
        }
        return output
    }
}

/// URL 解析与协议白名单：只允许 http / https，拒绝 `file:`、`data:`、`javascript:` 等。
public enum URLResolver {

    public static func resolve(_ raw: String, relativeTo base: URL?) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppError.parsing("URL 为空")
        }
        guard let url = URL(string: trimmed, relativeTo: base)?.absoluteURL else {
            throw AppError.parsing("URL 非法：\(trimmed)")
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw AppError.parsing("只允许 http/https 链接：\(trimmed)")
        }
        guard let host = url.host, !host.isEmpty else {
            throw AppError.parsing("URL 缺少主机名：\(trimmed)")
        }
        return url
    }
}
