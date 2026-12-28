import Foundation

/// 书源校验策略。
public struct SourceValidationPolicy: Equatable, Sendable {

    /// 是否允许 `http://` 书源。默认 `false`（严格 HTTPS 模式，设计方案 3.7）：
    /// 仅当用户确有自有 HTTP 域名、已在 `Info.plist` 为该域名加 ATS 例外并开启构建开关时才设为 `true`。
    public var allowInsecureHTTP: Bool

    public static let strictHTTPS = SourceValidationPolicy(allowInsecureHTTP: false)

    public init(allowInsecureHTTP: Bool = false) {
        self.allowInsecureHTTP = allowInsecureHTTP
    }
}

/// 书源校验器：L1（结构，对齐 `docs/schema/book-source.schema.json`）+ L2（语义，设计方案 3.7）。
///
/// 入口接受单源 JSON 的文本/数据，依次执行：
/// 1. JSON 语法解析（顶层必须是对象）；
/// 2. L1：必填、未知字段拒绝（`additionalProperties:false`）、类型、枚举、长度、正则、HTTP 头格式（拒绝 CR/LF）；
/// 3. L2：提取器对象选项与引擎匹配（`attr` 仅 css；`group` / `flags` 仅 regex；`flags` 不可重复）、regex 可编译、
///    请求头黑名单（Host / Content-Length / Connection / Transfer-Encoding / Proxy-Connection，大小写不敏感）、
///    URL 模板变量白名单（设计方案 3.2）、默认严格 HTTPS 下拒绝 `http://` 的 baseUrl / searchUrl / URL 模板；
/// 4. 解码为 `BookSourceDocument` 返回。
///
/// 所有错误都是 `AppError.validation(pointer:message:)`，`pointer` 为 RFC 6901 JSON Pointer（相对单源对象根，根为 `""`）。
/// 本校验器不做网络请求（L3 测试由 M2 的书源测试流程负责）；`xpath` 允许通过校验（引擎关闭时由测试/搜索报不支持，
/// 可用 `BookSourceDocument.usesXPath` 判断是否需要 XPath 引擎）。
public enum SourceValidator {

    // MARK: - 公开入口

    /// 校验 JSON 文本，返回通过 L1 + L2 的书源文档（未规范化：`request` 可能为 nil，键序与原文一致）。
    public static func validate(jsonText: String, policy: SourceValidationPolicy = .strictHTTPS) throws -> BookSourceDocument {
        guard let data = jsonText.data(using: .utf8) else {
            throw AppError.validation(pointer: "", message: "JSON 文本不是合法的 UTF-8")
        }
        return try validate(data: data, policy: policy)
    }

    /// 校验 JSON 数据，返回通过 L1 + L2 的书源文档。
    public static func validate(data: Data, policy: SourceValidationPolicy = .strictHTTPS) throws -> BookSourceDocument {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw AppError.validation(pointer: "", message: "JSON 语法错误：无法解析为合法 JSON")
        }
        return try validate(value: value, policy: policy)
    }

    /// 对已解析的 JSON 树执行 L1 + L2 并解码为文档（批量包逐项校验时复用）。
    static func validate(value: JSONValue, policy: SourceValidationPolicy = .strictHTTPS) throws -> BookSourceDocument {
        try validateSource(value, root: "", policy: policy)
        do {
            let data = try value.jsonData()
            return try JSONDecoder().decode(BookSourceDocument.self, from: data)
        } catch {
            throw AppError.validation(pointer: "", message: "书源文档无法解析为内部结构")
        }
    }

    // MARK: - 常量

    private static let topLevelKeys: Set<String> = [
        "schemaVersion", "id", "name", "enabled", "charset", "queryCharset",
        "baseUrl", "searchUrl", "headers", "request", "rules",
    ]

    private static let forbiddenRequestHeaders: Set<String> = [
        "host", "content-length", "connection", "transfer-encoding", "proxy-connection",
    ]

    private static let maxHeaderCount = 20
    private static let maxCleanRules = 30
    private static let maxPipeLength = 6

    private static let idPattern = #"\A[a-z0-9][a-z0-9._-]{1,63}\z"#
    private static let httpURLPattern = #"\Ahttps?://[^\s]+\z"#
    private static let headerNamePattern = #"\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z"#
    private static let headerValuePattern = #"\A[^\r\n]*\z"#
    private static let extractorShorthandPattern = #"\A(css|regex|jsonpath|xpath):[\s\S]+\z"#
    private static let cleanShorthandPattern = #"\A(css|regex|xpath):[\s\S]+\z"#
    private static let attrPattern = #"\A[A-Za-z_:][-A-Za-z0-9_:.]*\z"#
    private static let flagsPattern = #"\A[imsx]*\z"#
    private static let noWhitespacePattern = #"\A[^\s]+\z"#
    private static let userAgentPattern = #"\A[^\r\n]+\z"#
    private static let schemePattern = #"\A[a-z][a-z0-9+.-]*://"#
    private static let templateVariablePattern = #"\{\{([^{}]*)\}\}"#

    // MARK: - 顶层书源对象

    private static func validateSource(_ value: JSONValue, root: String, policy: SourceValidationPolicy) throws {
        let object = try requireObject(value, pointer: root, what: "书源")
        try rejectUnknownKeys(object, allowed: topLevelKeys, pointer: root)
        try requireKeys(object, ["schemaVersion", "id", "name", "enabled", "charset", "baseUrl", "searchUrl", "headers", "rules"], pointer: root)

        let schemaVersion = try requireInteger(
            object["schemaVersion"] ?? .null,
            pointer: subpointer(root, "schemaVersion"),
            what: "schemaVersion"
        )
        guard schemaVersion == 1 else {
            throw AppError.validation(
                pointer: subpointer(root, "schemaVersion"),
                message: "schemaVersion 目前只支持 1（实际 \(schemaVersion)）"
            )
        }

        _ = try string(
            object["id"] ?? .null,
            pointer: subpointer(root, "id"),
            what: "id",
            minLength: 2,
            maxLength: 64,
            pattern: idPattern,
            patternMessage: "id 只能由小写字母、数字和 . _ - 组成，长度 2–64，且以字母或数字开头"
        )

        _ = try string(
            object["name"] ?? .null,
            pointer: subpointer(root, "name"),
            what: "name",
            minLength: 1,
            maxLength: 80
        )

        guard case .bool? = object["enabled"] else {
            throw AppError.validation(pointer: subpointer(root, "enabled"), message: "enabled 必须是布尔值")
        }

        _ = try validateEnum(
            object["charset"] ?? .null,
            pointer: subpointer(root, "charset"),
            allowed: SourceCharset.allCases.map { $0.rawValue },
            what: "charset"
        )
        if let queryCharset = object["queryCharset"] {
            _ = try validateEnum(
                queryCharset,
                pointer: subpointer(root, "queryCharset"),
                allowed: KeywordCharset.allCases.map { $0.rawValue },
                what: "queryCharset"
            )
        }

        _ = try validateHTTPURL(
            object["baseUrl"] ?? .null,
            pointer: subpointer(root, "baseUrl"),
            what: "baseUrl",
            policy: policy
        )
        let searchURL = try validateHTTPURL(
            object["searchUrl"] ?? .null,
            pointer: subpointer(root, "searchUrl"),
            what: "searchUrl",
            policy: policy
        )
        try validateTemplate(
            searchURL,
            allowedVariables: ["keyword"],
            pointer: subpointer(root, "searchUrl"),
            policy: policy,
            what: "searchUrl"
        )

        try validateHeaders(object["headers"] ?? .null, pointer: subpointer(root, "headers"))

        if let request = object["request"] {
            try validateRequest(request, pointer: subpointer(root, "request"))
        }

        try validateRules(object["rules"] ?? .null, pointer: subpointer(root, "rules"), policy: policy)
    }

    // MARK: - headers / request

    private static func validateHeaders(_ value: JSONValue, pointer base: String) throws {
        let headers = try requireObject(value, pointer: base, what: "headers")
        guard headers.count <= maxHeaderCount else {
            throw AppError.validation(
                pointer: base,
                message: "headers 最多 \(maxHeaderCount) 个请求头（实际 \(headers.count)）"
            )
        }
        for key in headers.keys.sorted() {
            let keyPointer = subpointer(base, key)
            guard matches(key, pattern: headerNamePattern) else {
                throw AppError.validation(pointer: keyPointer, message: "请求头名称不是合法的 HTTP token：\(key)")
            }
            if forbiddenRequestHeaders.contains(key.lowercased()) {
                throw AppError.validation(pointer: keyPointer, message: "不允许设置请求头：\(key)")
            }
            guard let raw = headers[key] else { continue }
            _ = try string(
                raw,
                pointer: keyPointer,
                what: "请求头值",
                maxLength: 2048,
                pattern: headerValuePattern,
                patternMessage: "请求头值不能包含换行（CR/LF）"
            )
        }
    }

    private static func validateRequest(_ value: JSONValue, pointer base: String) throws {
        let request = try requireObject(value, pointer: base, what: "request")
        try rejectUnknownKeys(request, allowed: ["timeoutSeconds", "retries", "minIntervalMs", "userAgent"], pointer: base)

        if let timeout = request["timeoutSeconds"] {
            _ = try requireInteger(
                timeout,
                pointer: subpointer(base, "timeoutSeconds"),
                range: SourceRequestDefaults.timeoutSecondsRange,
                what: "timeoutSeconds"
            )
        }
        if let retries = request["retries"] {
            _ = try requireInteger(
                retries,
                pointer: subpointer(base, "retries"),
                range: SourceRequestDefaults.retriesRange,
                what: "retries"
            )
        }
        if let interval = request["minIntervalMs"] {
            _ = try requireInteger(
                interval,
                pointer: subpointer(base, "minIntervalMs"),
                range: SourceRequestDefaults.minIntervalMsRange,
                what: "minIntervalMs"
            )
        }
        if let userAgent = request["userAgent"] {
            _ = try string(
                userAgent,
                pointer: subpointer(base, "userAgent"),
                what: "userAgent",
                minLength: 1,
                maxLength: 512,
                pattern: userAgentPattern,
                patternMessage: "userAgent 不能包含换行（CR/LF）"
            )
        }
    }

    // MARK: - rules

    private static func validateRules(_ value: JSONValue, pointer base: String, policy: SourceValidationPolicy) throws {
        let rules = try requireObject(value, pointer: base, what: "rules")
        try rejectUnknownKeys(rules, allowed: ["search", "detail", "toc", "content"], pointer: base)
        try requireKeys(rules, ["search", "detail", "toc", "content"], pointer: base)

        // search：list 是单个提取器；name / author / latestChapter 是字段；detailUrl 是 URL 字段（不允许模板变量）。
        let searchPointer = subpointer(base, "search")
        let search = try requireObject(rules["search"] ?? .null, pointer: searchPointer, what: "rules.search")
        try rejectUnknownKeys(search, allowed: ["list", "name", "author", "detailUrl", "latestChapter"], pointer: searchPointer)
        try requireKeys(search, ["list", "name", "author", "detailUrl"], pointer: searchPointer)
        try validateExtractor(search["list"] ?? .null, pointer: subpointer(searchPointer, "list"))
        try validateField(search["name"] ?? .null, pointer: subpointer(searchPointer, "name"))
        try validateField(search["author"] ?? .null, pointer: subpointer(searchPointer, "author"))
        try validateURLField(
            search["detailUrl"] ?? .null,
            pointer: subpointer(searchPointer, "detailUrl"),
            allowedVariables: [],
            policy: policy
        )
        if let latestChapter = search["latestChapter"] {
            try validateField(latestChapter, pointer: subpointer(searchPointer, "latestChapter"))
        }

        // detail：tocUrl 允许 {{bookUrl}}；coverUrl 不允许模板变量。
        let detailPointer = subpointer(base, "detail")
        let detail = try requireObject(rules["detail"] ?? .null, pointer: detailPointer, what: "rules.detail")
        try rejectUnknownKeys(detail, allowed: ["name", "author", "intro", "coverUrl", "tocUrl"], pointer: detailPointer)
        try requireKeys(detail, ["name", "author", "intro", "coverUrl", "tocUrl"], pointer: detailPointer)
        try validateField(detail["name"] ?? .null, pointer: subpointer(detailPointer, "name"))
        try validateField(detail["author"] ?? .null, pointer: subpointer(detailPointer, "author"))
        try validateField(detail["intro"] ?? .null, pointer: subpointer(detailPointer, "intro"))
        try validateURLField(
            detail["coverUrl"] ?? .null,
            pointer: subpointer(detailPointer, "coverUrl"),
            allowedVariables: [],
            policy: policy
        )
        try validateURLField(
            detail["tocUrl"] ?? .null,
            pointer: subpointer(detailPointer, "tocUrl"),
            allowedVariables: ["bookUrl"],
            policy: policy
        )

        // toc：url 允许 {{bookUrl}}。
        let tocPointer = subpointer(base, "toc")
        let toc = try requireObject(rules["toc"] ?? .null, pointer: tocPointer, what: "rules.toc")
        try rejectUnknownKeys(toc, allowed: ["list", "name", "url"], pointer: tocPointer)
        try requireKeys(toc, ["list", "name", "url"], pointer: tocPointer)
        try validateExtractor(toc["list"] ?? .null, pointer: subpointer(tocPointer, "list"))
        try validateField(toc["name"] ?? .null, pointer: subpointer(tocPointer, "name"))
        try validateURLField(
            toc["url"] ?? .null,
            pointer: subpointer(tocPointer, "url"),
            allowedVariables: ["bookUrl"],
            policy: policy
        )

        // content：url 可选，允许 {{bookUrl}} / {{chapterUrl}}；clean 1 个对象或数组（≤30 条）；text 是字段。
        let contentPointer = subpointer(base, "content")
        let content = try requireObject(rules["content"] ?? .null, pointer: contentPointer, what: "rules.content")
        try rejectUnknownKeys(content, allowed: ["url", "clean", "text"], pointer: contentPointer)
        try requireKeys(content, ["clean", "text"], pointer: contentPointer)
        if let url = content["url"] {
            try validateURLField(
                url,
                pointer: subpointer(contentPointer, "url"),
                allowedVariables: ["bookUrl", "chapterUrl"],
                policy: policy
            )
        }
        let cleanValue = content["clean"] ?? .null
        guard case let .array(cleanItems) = cleanValue else {
            throw AppError.validation(pointer: subpointer(contentPointer, "clean"), message: "clean 必须是数组")
        }
        guard cleanItems.count <= maxCleanRules else {
            throw AppError.validation(
                pointer: subpointer(contentPointer, "clean"),
                message: "clean 最多 \(maxCleanRules) 条（实际 \(cleanItems.count)）"
            )
        }
        let cleanPointer = subpointer(contentPointer, "clean")
        for (index, item) in cleanItems.enumerated() {
            try validateCleanRule(item, pointer: subpointer(cleanPointer, String(index)))
        }
        try validateField(content["text"] ?? .null, pointer: subpointer(contentPointer, "text"))
    }

    // MARK: - 提取器 / 字段 / URL 字段 / 清理规则

    /// 单个提取器：字符串简写（必须带引擎前缀）或对象。
    private static func validateExtractor(_ value: JSONValue, pointer: String) throws {
        switch value {
        case .string:
            let text = try string(
                value,
                pointer: pointer,
                what: "提取器",
                minLength: 1,
                maxLength: 1024,
                pattern: extractorShorthandPattern,
                patternMessage: "提取器简写必须为 css:/regex:/jsonpath:/xpath: 前缀加非空表达式"
            )
            guard let parsed = Extractor.parseShorthand(text) else {
                throw AppError.validation(pointer: pointer, message: "提取器简写必须为 css:/regex:/jsonpath:/xpath: 前缀加非空表达式")
            }
            if parsed.engine == .regex {
                try compileRegex(parsed.expr, flags: "", pointer: pointer)
            }
        case .object:
            try validateExtractorObject(value, pointer: pointer)
        default:
            throw AppError.validation(pointer: pointer, message: "提取器必须是带引擎前缀的字符串或对象")
        }
    }

    /// 对象形式提取器：L1 结构 + L2 引擎选项匹配、flags 不重复、regex 可编译。
    private static func validateExtractorObject(_ value: JSONValue, pointer: String) throws {
        let object = try requireObject(value, pointer: pointer, what: "提取器对象")
        try rejectUnknownKeys(object, allowed: ["engine", "expr", "attr", "group", "flags"], pointer: pointer)
        try requireKeys(object, ["engine", "expr"], pointer: pointer)

        let engine = try validateExtractorEngine(object["engine"] ?? .null, pointer: subpointer(pointer, "engine"))
        let expr = try string(
            object["expr"] ?? .null,
            pointer: subpointer(pointer, "expr"),
            what: "expr",
            minLength: 1,
            maxLength: 1024
        )

        if let attrValue = object["attr"] {
            _ = try string(
                attrValue,
                pointer: subpointer(pointer, "attr"),
                what: "attr",
                minLength: 1,
                maxLength: 64,
                pattern: attrPattern,
                patternMessage: "attr 必须是合法的属性名（字母或下划线开头，仅含字母、数字、_ : . -）"
            )
            if engine != .css {
                throw AppError.validation(
                    pointer: subpointer(pointer, "attr"),
                    message: "attr 仅适用于 css 提取器（当前 engine 为 \(engine.rawValue)）"
                )
            }
        }

        if let groupValue = object["group"] {
            _ = try requireInteger(groupValue, pointer: subpointer(pointer, "group"), range: 0...9, what: "group")
            if engine != .regex {
                throw AppError.validation(
                    pointer: subpointer(pointer, "group"),
                    message: "group 仅适用于 regex 提取器（当前 engine 为 \(engine.rawValue)）"
                )
            }
        }

        var flags = ""
        if let flagsValue = object["flags"] {
            flags = try validateFlags(flagsValue, pointer: subpointer(pointer, "flags"))
            if engine != .regex {
                throw AppError.validation(
                    pointer: subpointer(pointer, "flags"),
                    message: "flags 仅适用于 regex 提取器（当前 engine 为 \(engine.rawValue)）"
                )
            }
        }

        if engine == .regex {
            try compileRegex(expr, flags: flags, pointer: pointer)
        }
    }

    /// 非 URL 字段：单个提取器或 1–6 个提取器的管道。
    private static func validateField(_ value: JSONValue, pointer base: String) throws {
        if case let .array(items) = value {
            guard !items.isEmpty, items.count <= maxPipeLength else {
                throw AppError.validation(
                    pointer: base,
                    message: "提取器管道必须包含 1–\(maxPipeLength) 个提取器（实际 \(items.count) 个）"
                )
            }
            for (index, item) in items.enumerated() {
                try validateExtractor(item, pointer: subpointer(base, String(index)))
            }
        } else {
            try validateExtractor(value, pointer: base)
        }
    }

    /// URL 字段：不带引擎前缀的字符串是 URL/模板；带前缀的字符串是提取器简写；对象是提取器；数组是管道。
    private static func validateURLField(
        _ value: JSONValue,
        pointer base: String,
        allowedVariables: Set<String>,
        policy: SourceValidationPolicy
    ) throws {
        switch value {
        case .array(let items):
            guard !items.isEmpty, items.count <= maxPipeLength else {
                throw AppError.validation(
                    pointer: base,
                    message: "提取器管道必须包含 1–\(maxPipeLength) 个提取器（实际 \(items.count) 个）"
                )
            }
            for (index, item) in items.enumerated() {
                try validateExtractor(item, pointer: subpointer(base, String(index)))
            }
        case .object:
            try validateExtractorObject(value, pointer: base)
        case .string:
            let text = try requireString(value, pointer: base, what: "URL 字段")
            if let parsed = Extractor.parseShorthand(text) {
                _ = try string(
                    value,
                    pointer: base,
                    what: "提取器",
                    minLength: 1,
                    maxLength: 1024,
                    pattern: extractorShorthandPattern,
                    patternMessage: "提取器简写必须为 css:/regex:/jsonpath:/xpath: 前缀加非空表达式"
                )
                if parsed.engine == .regex {
                    try compileRegex(parsed.expr, flags: "", pointer: base)
                }
            } else if hasExtractorPrefix(text) {
                // 带引擎前缀但表达式为空（如 "css:"）：按提取器简写处理并拒绝，而不是当成 URL 模板。
                throw AppError.validation(pointer: base, message: "提取器简写必须为 css:/regex:/jsonpath:/xpath: 前缀加非空表达式")
            } else {
                _ = try string(
                    value,
                    pointer: base,
                    what: "URL 字段",
                    minLength: 1,
                    maxLength: 2048,
                    pattern: noWhitespacePattern,
                    patternMessage: "URL 字段不能包含空白字符"
                )
                try validateTemplate(
                    text,
                    allowedVariables: allowedVariables,
                    pointer: base,
                    policy: policy,
                    what: "URL 字段"
                )
            }
        default:
            throw AppError.validation(pointer: base, message: "URL 字段必须是 URL/模板字符串、提取器或提取器管道")
        }
    }

    /// 清理步骤：字符串简写（css:/regex:/xpath:，不允许 jsonpath）或对象（engine/expr/flags，flags 仅 regex）。
    private static func validateCleanRule(_ value: JSONValue, pointer: String) throws {
        switch value {
        case .string:
            let text = try string(
                value,
                pointer: pointer,
                what: "清理规则",
                minLength: 1,
                maxLength: 1024,
                pattern: cleanShorthandPattern,
                patternMessage: "清理规则简写必须为 css:/regex:/xpath: 前缀加非空表达式（不支持 jsonpath）"
            )
            guard let parsed = CleanRule.parseShorthand(text) else {
                throw AppError.validation(pointer: pointer, message: "清理规则简写必须为 css:/regex:/xpath: 前缀加非空表达式（不支持 jsonpath）")
            }
            if parsed.engine == .regex {
                try compileRegex(parsed.expr, flags: "", pointer: pointer)
            }

        case .object:
            let object = try requireObject(value, pointer: pointer, what: "清理规则")
            try rejectUnknownKeys(object, allowed: ["engine", "expr", "flags"], pointer: pointer)
            try requireKeys(object, ["engine", "expr"], pointer: pointer)

            let engineRaw = try validateEnum(
                object["engine"] ?? .null,
                pointer: subpointer(pointer, "engine"),
                allowed: CleanEngine.allCases.map { $0.rawValue },
                what: "engine"
            )
            guard let engine = CleanEngine(rawValue: engineRaw) else {
                throw AppError.validation(pointer: subpointer(pointer, "engine"), message: "清理规则不支持该引擎：\(engineRaw)")
            }
            let expr = try string(
                object["expr"] ?? .null,
                pointer: subpointer(pointer, "expr"),
                what: "expr",
                minLength: 1,
                maxLength: 1024
            )
            var flags = ""
            if let flagsValue = object["flags"] {
                flags = try validateFlags(flagsValue, pointer: subpointer(pointer, "flags"))
                if engine != .regex {
                    throw AppError.validation(
                        pointer: subpointer(pointer, "flags"),
                        message: "flags 仅适用于 regex 清理规则（当前 engine 为 \(engine.rawValue)）"
                    )
                }
            }
            if engine == .regex {
                try compileRegex(expr, flags: flags, pointer: pointer)
            }

        default:
            throw AppError.validation(pointer: pointer, message: "清理规则必须是字符串简写或对象")
        }
    }

    // MARK: - URL 与模板

    private static func validateHTTPURL(
        _ value: JSONValue,
        pointer: String,
        what: String,
        policy: SourceValidationPolicy
    ) throws -> String {
        let text = try string(
            value,
            pointer: pointer,
            what: what,
            minLength: 8,
            maxLength: 2048,
            pattern: httpURLPattern,
            patternMessage: "\(what) 必须是 http(s):// 开头且不含空白字符的地址"
        )
        try checkScheme(text, pointer: pointer, what: what, policy: policy)
        return text
    }

    private static func checkScheme(_ text: String, pointer: String, what: String, policy: SourceValidationPolicy) throws {
        let lower = text.lowercased()
        if lower.hasPrefix("https://") {
            return
        }
        if lower.hasPrefix("http://") {
            if policy.allowInsecureHTTP {
                return
            }
            throw AppError.validation(pointer: pointer, message: "当前构建仅支持 HTTPS：\(what) 必须使用 https://")
        }
        throw AppError.validation(pointer: pointer, message: "\(what) 只允许 http/https 协议")
    }

    /// 校验 URL 模板：显式协议（`scheme://` 开头）必须是 https（或策略允许的 http）；
    /// `{{变量}}` 必须全部在白名单内，替换掉合法占位符后不得残留任何 `{` / `}`（字面花括号须写成 %7B / %7D）。
    private static func validateTemplate(
        _ text: String,
        allowedVariables: Set<String>,
        pointer: String,
        policy: SourceValidationPolicy,
        what: String
    ) throws {
        let lower = text.lowercased()
        if matches(lower, pattern: schemePattern) {
            try checkScheme(text, pointer: pointer, what: what, policy: policy)
        }

        guard let regex = try? NSRegularExpression(pattern: templateVariablePattern) else {
            throw AppError.validation(pointer: pointer, message: "内部错误：URL 模板变量正则无法编译")
        }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matchesList = regex.matches(in: text, options: [], range: fullRange)

        var residual = ""
        var cursor = 0
        for match in matchesList {
            let gap = NSRange(location: cursor, length: match.range.location - cursor)
            residual += nsText.substring(with: gap)
            let name = nsText.substring(with: match.range(at: 1))
            guard allowedVariables.contains(name) else {
                let allowedText = allowedVariables.isEmpty
                    ? "此处不允许任何模板变量"
                    : "允许：" + allowedVariables.sorted().map { "{{\($0)}}" }.joined(separator: "、")
                throw AppError.validation(pointer: pointer, message: "不允许使用 URL 模板变量 {{\(name)}}（\(allowedText)）")
            }
            cursor = match.range.location + match.range.length
        }
        residual += nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
        if residual.contains("{") || residual.contains("}") {
            throw AppError.validation(pointer: pointer, message: "URL 模板变量语法不完整或无法识别（应为 {{变量名}}；字面花括号请写成 %7B / %7D）")
        }
    }

    private static func hasExtractorPrefix(_ text: String) -> Bool {
        for prefix in ["css:", "regex:", "jsonpath:", "xpath:"] where text.hasPrefix(prefix) {
            return true
        }
        return false
    }

    // MARK: - 引擎与正则

    private static func validateExtractorEngine(_ value: JSONValue, pointer: String) throws -> ExtractorEngine {
        let raw = try validateEnum(
            value,
            pointer: pointer,
            allowed: ExtractorEngine.allCases.map { $0.rawValue },
            what: "engine"
        )
        guard let engine = ExtractorEngine(rawValue: raw) else {
            throw AppError.validation(pointer: pointer, message: "不支持的提取器引擎：\(raw)")
        }
        return engine
    }

    /// flags：先按 Schema 校验字符集（`i/m/s/x`），再要求不可重复（L2）。
    private static func validateFlags(_ value: JSONValue, pointer: String) throws -> String {
        let flags = try string(
            value,
            pointer: pointer,
            what: "flags",
            pattern: flagsPattern,
            patternMessage: "flags 只能由 i、m、s、x 组成"
        )
        var seen = Set<Character>()
        for character in flags {
            guard seen.insert(character).inserted else {
                throw AppError.validation(pointer: pointer, message: "flags 中的标志不能重复：\(flags)")
            }
        }
        return flags
    }

    /// 按 `i/m/s/x` 映射到 `NSRegularExpression.Options` 并编译；失败抛 `.validation(pointer:)`（指针指向提取器/清理步骤本身）。
    private static func compileRegex(_ pattern: String, flags: String, pointer: String) throws {
        var options: NSRegularExpression.Options = []
        for character in flags {
            switch character {
            case "i":
                options.insert(.caseInsensitive)
            case "m":
                options.insert(.anchorsMatchLines)
            case "s":
                options.insert(.dotMatchesLineSeparators)
            case "x":
                options.insert(.allowCommentsAndWhitespace)
            default:
                break
            }
        }
        do {
            _ = try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            let preview = pattern.count > 60 ? String(pattern.prefix(60)) + "…" : pattern
            throw AppError.validation(pointer: pointer, message: "正则表达式无法编译：\(preview)")
        }
    }

    // MARK: - 基础断言与指针

    /// 拼接 JSON Pointer：`base + "/" + escape(token)`，token 按 RFC 6901 转义（`~` → `~0`，`/` → `~1`）。
    private static func subpointer(_ base: String, _ token: String) -> String {
        let escaped = token
            .replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
        return base + "/" + escaped
    }

    private static func requireObject(_ value: JSONValue, pointer: String, what: String) throws -> [String: JSONValue] {
        guard case let .object(dictionary) = value else {
            throw AppError.validation(pointer: pointer, message: "\(what) 必须是 JSON 对象")
        }
        return dictionary
    }

    private static func requireString(_ value: JSONValue, pointer: String, what: String) throws -> String {
        guard case let .string(text) = value else {
            throw AppError.validation(pointer: pointer, message: "\(what) 必须是字符串")
        }
        return text
    }

    private static func requireInteger(
        _ value: JSONValue,
        pointer: String,
        range: ClosedRange<Int>? = nil,
        what: String
    ) throws -> Int {
        guard let integer = value.intValue else {
            throw AppError.validation(pointer: pointer, message: "\(what) 必须是整数")
        }
        if let range, !range.contains(integer) {
            throw AppError.validation(
                pointer: pointer,
                message: "\(what) 超出允许范围 \(range.lowerBound)…\(range.upperBound)（实际 \(integer)）"
            )
        }
        return integer
    }

    /// 字符串断言：长度按 Unicode 码点数计（与 JSON Schema 的 minLength / maxLength 一致），`pattern` 为锚定的完整匹配模式。
    private static func string(
        _ value: JSONValue,
        pointer: String,
        what: String,
        minLength: Int = 0,
        maxLength: Int? = nil,
        pattern: String? = nil,
        patternMessage: String? = nil
    ) throws -> String {
        let text = try requireString(value, pointer: pointer, what: what)
        let length = text.unicodeScalars.count
        if length < minLength {
            throw AppError.validation(pointer: pointer, message: "\(what) 长度不能少于 \(minLength)（实际 \(length)）")
        }
        if let maxLength, length > maxLength {
            throw AppError.validation(pointer: pointer, message: "\(what) 长度不能超过 \(maxLength)（实际 \(length)）")
        }
        if let pattern, !matches(text, pattern: pattern) {
            throw AppError.validation(pointer: pointer, message: patternMessage ?? "\(what) 格式不合法")
        }
        return text
    }

    private static func validateEnum(_ value: JSONValue, pointer: String, allowed: [String], what: String) throws -> String {
        let text = try requireString(value, pointer: pointer, what: what)
        guard allowed.contains(text) else {
            throw AppError.validation(pointer: pointer, message: "\(what) 只能是：\(allowed.joined(separator: " / "))（实际 \(text)）")
        }
        return text
    }

    private static func rejectUnknownKeys(_ object: [String: JSONValue], allowed: Set<String>, pointer base: String) throws {
        for key in object.keys.sorted() where !allowed.contains(key) {
            throw AppError.validation(pointer: subpointer(base, key), message: "未知字段：\(key)")
        }
    }

    private static func requireKeys(_ object: [String: JSONValue], _ keys: [String], pointer base: String) throws {
        for key in keys where object[key] == nil {
            throw AppError.validation(pointer: subpointer(base, key), message: "缺少必填字段：\(key)")
        }
    }

    private static func matches(_ text: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return false
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
