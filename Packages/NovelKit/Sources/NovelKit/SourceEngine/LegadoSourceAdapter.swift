import Foundation

/// 「阅读（Legado）」书源备份的导入适配层（M6 增量）。
///
/// 目标：把 Legado 备份（单个书源对象、书源数组，或 `{"sources":[…]}` 包装）中
/// **能用 NovelReader v1 子集表达**的书源自动转换成 v1 书源文档，再走与原生 v1 相同的
/// 校验、规范化、冲突检测与导入流程；无法转换的条目逐条跳过并给出原因，不阻塞其余条目。
///
/// 支持的子集（与 v1 引擎能力一致，不扩大能力边界）：
/// - 仅 GET + HTTPS；不支持 POST 请求体 / Legado 请求选项、JavaScript、登录态（Cookie / Authorization
///   请求头）、验证码、付费绕过与任何反爬规避；
/// - 选择器：CSS（`@css:` 前缀或裸选择器；`@text` / `@href` / `@src` 等单后缀；`class.` / `id.` / `tag.`
///   单段旧式写法）与 JSONPath（`@json:`）；不支持 XPath、`@js:` / `<js>`、组合选择器（`&&` / `||` / `%%`）、
///   `@html` / `@all`、多段旧式选择器与列表倒序 `-` 前缀；
/// - 正文清理：仅 `ruleContent.replaceRegex` 中「替换为空」的正则条目（`##正则##`）；带替换文本的条目丢弃；
/// - 搜索模板：`{{key}}` / `{{searchKey}}` / `{{keyword}}` → `{{keyword}}`，`{{baseUrl}}` → 站点根地址，
///   `{{page}}` → `1`；其它模板变量视为不支持；
/// - 只映射 v1 实际使用的字段：`bookSourceUrl` / `bookSourceName` / `enabled` / `charset` / `header` /
///   `searchUrl` / `ruleSearch` / `ruleBookInfo` / `ruleToc` / `ruleContent`；其余 Legado 字段忽略。
public enum LegadoSourceAdapter {

    // MARK: - 探测

    /// 输入是否为 Legado 书源（数组含 Legado 条目、单个 Legado 对象，或 `{"sources":[…]}` 包装）。
    static func isLegadoInput(_ value: JSONValue) -> Bool {
        switch value {
        case let .array(items):
            return items.contains { looksLikeLegadoSource($0) }
        case let .object(object):
            if object["schemaVersion"] != nil || object["format"] != nil { return false }
            if object["bookSourceUrl"] != nil || object["bookSourceName"] != nil { return true }
            if let sources = object["sources"]?.arrayValue {
                return sources.contains { looksLikeLegadoSource($0) }
            }
            return false
        default:
            return false
        }
    }

    private static func looksLikeLegadoSource(_ value: JSONValue) -> Bool {
        guard case let .object(object) = value else { return false }
        return object["bookSourceUrl"] != nil || object["bookSourceName"] != nil
    }

    // MARK: - 适配入口

    /// 把 Legado 输入适配为 v1 导入预览。
    ///
    /// - 可转换且通过 v1 校验的条目进入 `sources`；
    /// - 无法转换或未通过 v1 校验的条目进入 `skipped`（非阻塞，不写入 `issues`）；
    /// - 若没有任何可导入条目，`issues` 追加一条汇总错误（`isValid == false`），并由界面展示跳过列表。
    public static func inspect(
        value: JSONValue,
        existingIDs: Set<String> = [],
        policy: SourceValidationPolicy = .strictHTTPS
    ) -> SourceImportPreview {
        let entries: [JSONValue]
        var isBatch = false
        switch value {
        case let .array(items):
            entries = items
            isBatch = true
        case let .object(object):
            if object["bookSourceUrl"] == nil,
               object["bookSourceName"] == nil,
               let sources = object["sources"]?.arrayValue {
                entries = sources
                isBatch = true
            } else {
                entries = [value]
                isBatch = false
            }
        default:
            entries = []
        }

        guard !entries.isEmpty else {
            return SourceImportPreview(
                isBatch: isBatch,
                sources: [],
                issues: [SourceImportIssue(
                    index: nil,
                    id: nil,
                    pointer: "",
                    message: "没有可适配的阅读（Legado）书源：输入为空"
                )],
                conflictingIDs: [],
                duplicateIDs: [],
                origin: .legado,
                skipped: []
            )
        }

        var normalizedList: [NormalizedSource] = []
        var skipped: [SourceImportSkip] = []
        var usedIDs = Set<String>()

        for (index, entry) in entries.enumerated() {
            let name = (entry.objectValue?["bookSourceName"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let v1 = try convert(entry: entry, usedIDs: &usedIDs, policy: policy)
                do {
                    let document = try SourceValidator.validate(value: .object(v1), policy: policy)
                    let normalized = try SourceNormalizer.normalize(document)
                    normalizedList.append(normalized)
                } catch {
                    skipped.append(SourceImportSkip(
                        index: index,
                        name: name.isEmpty ? nil : name,
                        reason: describeValidationError(error)
                    ))
                }
            } catch let error as ConversionError {
                skipped.append(SourceImportSkip(
                    index: index,
                    name: name.isEmpty ? nil : name,
                    reason: error.reason
                ))
            } catch {
                skipped.append(SourceImportSkip(
                    index: index,
                    name: name.isEmpty ? nil : name,
                    reason: "无法适配"
                ))
            }
        }

        var issues: [SourceImportIssue] = []
        if normalizedList.isEmpty {
            issues.append(SourceImportIssue(
                index: nil,
                id: nil,
                pointer: "",
                message: "没有可导入的书源：\(entries.count) 个条目均无法适配为 NovelReader 书源（原因见跳过列表）"
            ))
        }
        let validIDs = Set(normalizedList.map { $0.document.id })
        return SourceImportPreview(
            isBatch: isBatch,
            sources: normalizedList,
            issues: issues,
            conflictingIDs: validIDs.intersection(existingIDs).sorted(),
            duplicateIDs: [],
            origin: .legado,
            skipped: skipped
        )
    }

    // MARK: - 错误

    private struct ConversionError: Error {
        let reason: String
    }

    private static func describeValidationError(_ error: Error) -> String {
        if let appError = error as? AppError, case let .validation(pointer, message) = appError {
            return pointer.isEmpty ? message : "\(message)（位置：\(pointer)）"
        }
        return "适配结果未通过 v1 校验"
    }

    // MARK: - 单条转换

    private static func convert(
        entry: JSONValue,
        usedIDs: inout Set<String>,
        policy: SourceValidationPolicy
    ) throws -> [String: JSONValue] {
        guard case let .object(object) = entry else {
            throw ConversionError(reason: "不是 JSON 对象")
        }

        // 1) 站点地址与 id
        let rawURL = (object["bookSourceUrl"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty else {
            throw ConversionError(reason: "缺少 bookSourceUrl")
        }
        guard let parsed = parseOrigin(rawURL) else {
            throw ConversionError(reason: "bookSourceUrl 不是合法的 http/https 地址")
        }
        if parsed.origin.hasPrefix("http://") && !policy.allowInsecureHTTP {
            throw ConversionError(reason: "站点地址是 http://（当前构建仅支持 HTTPS 书源）")
        }
        let origin = parsed.origin
        let id = makeID(host: parsed.host, used: &usedIDs)

        // 2) 名称、启用状态、字符集
        let name = normalizedName(object["bookSourceName"]?.stringValue, fallback: parsed.host)
        var enabled = true
        if let enabledValue = object["enabled"], case let .bool(flag) = enabledValue {
            enabled = flag
        }
        let charsetRaw = (object["charset"]?.stringValue ?? object["bookSourceCharset"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        var charset = "utf-8"
        switch charsetRaw {
        case "auto":
            charset = "auto"
        case "gbk", "gb2312":
            charset = "gbk"
        case "gb18030":
            charset = "gb18030"
        default:
            charset = "utf-8"
        }

        // 3) 请求头与搜索地址
        let headers = try convertHeaders(object["header"])
        let searchURL = try convertSearchURL(
            object["searchUrl"]?.stringValue ?? "",
            origin: origin,
            policy: policy
        )

        // 4) 四阶段规则
        guard let ruleSearch = object["ruleSearch"]?.objectValue else {
            throw ConversionError(reason: "缺少搜索规则 ruleSearch")
        }
        guard let ruleBookInfo = object["ruleBookInfo"]?.objectValue else {
            throw ConversionError(reason: "缺少详情规则 ruleBookInfo")
        }
        guard let ruleToc = object["ruleToc"]?.objectValue else {
            throw ConversionError(reason: "缺少目录规则 ruleToc")
        }
        guard let ruleContent = object["ruleContent"]?.objectValue else {
            throw ConversionError(reason: "缺少正文规则 ruleContent")
        }

        let searchList = try convertSelector(
            ruleString(ruleSearch, "bookList"),
            context: "搜索列表 bookList",
            defaultAttr: nil,
            list: true
        )
        let searchName = try convertSelector(
            ruleString(ruleSearch, "name"),
            context: "搜索书名 name",
            defaultAttr: nil,
            list: false
        )
        let searchAuthor = try convertSelector(
            ruleString(ruleSearch, "author"),
            context: "搜索作者 author",
            defaultAttr: nil,
            list: false
        )
        let searchDetailURL = try convertSelector(
            ruleString(ruleSearch, "bookUrl"),
            context: "搜索详情链接 bookUrl",
            defaultAttr: "href",
            list: false
        )
        var latestChapter: JSONValue?
        let lastChapterRaw = ruleString(ruleSearch, "lastChapter")
        if !lastChapterRaw.isEmpty {
            latestChapter = try? convertSelector(
                lastChapterRaw,
                context: "搜索最新章 lastChapter",
                defaultAttr: nil,
                list: false
            )
        }

        let detailName = try convertSelector(
            ruleString(ruleBookInfo, "name"),
            context: "详情书名 name",
            defaultAttr: nil,
            list: false
        )
        let detailAuthor = try convertSelector(
            ruleString(ruleBookInfo, "author"),
            context: "详情作者 author",
            defaultAttr: nil,
            list: false
        )
        let detailIntro = try convertSelector(
            ruleString(ruleBookInfo, "intro"),
            context: "详情简介 intro",
            defaultAttr: nil,
            list: false
        )
        let detailCover = try convertSelector(
            ruleString(ruleBookInfo, "coverUrl"),
            context: "详情封面 coverUrl",
            defaultAttr: "src",
            list: false
        )
        let detailTocURL = try convertTocURL(
            ruleString(ruleBookInfo, "tocUrl"),
            origin: origin,
            policy: policy
        )

        let tocList = try convertSelector(
            ruleString(ruleToc, "chapterList"),
            context: "目录列表 chapterList",
            defaultAttr: nil,
            list: true
        )
        let tocName = try convertSelector(
            ruleString(ruleToc, "chapterName"),
            context: "目录章节名 chapterName",
            defaultAttr: nil,
            list: false
        )
        let tocURL = try convertSelector(
            ruleString(ruleToc, "chapterUrl"),
            context: "目录章节链接 chapterUrl",
            defaultAttr: "href",
            list: false
        )

        let contentText = try convertSelector(
            ruleString(ruleContent, "content"),
            context: "正文 content",
            defaultAttr: nil,
            list: false
        )
        let cleanRules = convertCleanRules(ruleString(ruleContent, "replaceRegex"))

        // 5) 组装 v1 书源文档
        var searchRules: [String: JSONValue] = [
            "list": searchList,
            "name": searchName,
            "author": searchAuthor,
            "detailUrl": searchDetailURL,
        ]
        if let latestChapter {
            searchRules["latestChapter"] = latestChapter
        }
        let detailRules: [String: JSONValue] = [
            "name": detailName,
            "author": detailAuthor,
            "intro": detailIntro,
            "coverUrl": detailCover,
            "tocUrl": detailTocURL,
        ]
        let tocRules: [String: JSONValue] = [
            "list": tocList,
            "name": tocName,
            "url": tocURL,
        ]
        let contentRules: [String: JSONValue] = [
            "clean": .array(cleanRules),
            "text": contentText,
        ]
        let rules: [String: JSONValue] = [
            "search": .object(searchRules),
            "detail": .object(detailRules),
            "toc": .object(tocRules),
            "content": .object(contentRules),
        ]
        return [
            "schemaVersion": .number(1),
            "id": .string(id),
            "name": .string(name),
            "enabled": .bool(enabled),
            "charset": .string(charset),
            "baseUrl": .string(origin),
            "searchUrl": .string(searchURL),
            "headers": .object(headers),
            "rules": .object(rules),
        ]
    }

    // MARK: - 基础字段

    private static func ruleString(_ rules: [String: JSONValue], _ key: String) -> String {
        (rules[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseOrigin(_ raw: String) -> (origin: String, host: String)? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        var origin = "\(scheme)://\(host)"
        if let port = components.port {
            origin += ":\(port)"
        }
        return (origin, host)
    }

    private static func normalizedName(_ raw: String?, fallback: String) -> String {
        var text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = fallback }
        text = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        text = truncated(text, maxScalars: 80)
        return text.isEmpty ? "未命名书源" : text
    }

    private static func truncated(_ text: String, maxScalars: Int) -> String {
        if text.unicodeScalars.count <= maxScalars { return text }
        var result = ""
        for scalar in text.unicodeScalars.prefix(maxScalars) {
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// 由站点 host 生成稳定的 v1 书源 id（`legado-<host 规范化>`，批内冲突追加 `-2`、`-3`…）。
    private static func makeID(host: String, used: inout Set<String>) -> String {
        var slug = ""
        var lastWasDash = false
        for scalar in host.lowercased().unicodeScalars {
            switch scalar.value {
            case 97...122, 48...57:
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            case 45, 46:
                slug.unicodeScalars.append(scalar)
                lastWasDash = false
            default:
                if !lastWasDash {
                    slug.append("-")
                    lastWasDash = true
                }
            }
        }
        // 去掉首尾的非字母数字（id 必须以小写字母或数字开头）
        let allowedStart = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        while let first = slug.first, !allowedStart.contains(first) {
            slug.removeFirst()
        }
        while let last = slug.last, last == "-" || last == "." {
            slug.removeLast()
        }
        if slug.isEmpty { slug = "source" }
        if slug.count > 55 { slug = String(slug.prefix(55)) }
        while let last = slug.last, last == "-" || last == "." {
            slug.removeLast()
        }
        if slug.isEmpty { slug = "source" }

        let base = "legado-" + slug
        var candidate = base
        var suffix = 2
        while used.contains(candidate) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        used.insert(candidate)
        return candidate
    }

    // MARK: - 请求头

    private static func convertHeaders(_ value: JSONValue?) throws -> [String: JSONValue] {
        guard let value else { return [:] }
        let parsed: [String: JSONValue]
        switch value {
        case .null:
            return [:]
        case let .object(object):
            parsed = object
        case let .string(text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return [:] }
            guard let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
                throw ConversionError(reason: "header 不是合法的 JSON 对象")
            }
            parsed = decoded
        default:
            throw ConversionError(reason: "header 格式不支持")
        }

        let forbidden: Set<String> = [
            "host", "content-length", "connection", "transfer-encoding", "proxy-connection",
        ]
        let credentialHeaders: Set<String> = ["cookie", "authorization", "proxy-authorization"]
        var result: [String: JSONValue] = [:]
        for key in parsed.keys.sorted() {
            let lower = key.lowercased()
            if forbidden.contains(lower) { continue }
            if credentialHeaders.contains(lower) {
                throw ConversionError(reason: "请求头含 \(key)（需要登录态，本应用不支持）")
            }
            guard key.range(of: "^[A-Za-z0-9!#$%&'*+.^_`|~-]+$", options: .regularExpression) != nil else {
                continue
            }
            guard let headerValue = parsed[key], case let .string(raw) = headerValue else { continue }
            if raw.contains("\r") || raw.contains("\n") { continue }
            if raw.unicodeScalars.count > 2048 { continue }
            if result.count >= 20 { break }
            result[key] = .string(raw)
        }
        return result
    }

    // MARK: - 搜索地址

    private static func convertSearchURL(
        _ raw: String,
        origin: String,
        policy: SourceValidationPolicy
    ) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw ConversionError(reason: "缺少 searchUrl")
        }
        if text.hasPrefix("@js:") || text.contains("<js>") {
            throw ConversionError(reason: "searchUrl 含 JavaScript（不支持）")
        }
        if text.range(of: #",\s*\{"#, options: .regularExpression) != nil {
            throw ConversionError(reason: "searchUrl 使用 Legado 的 POST/请求选项（不支持）")
        }

        text = text.replacingOccurrences(of: "{{baseUrl}}", with: origin)
        text = text.replacingOccurrences(of: "{{key}}", with: "{{keyword}}")
        text = text.replacingOccurrences(of: "{{searchKey}}", with: "{{keyword}}")
        text = text.replacingOccurrences(of: "{{page}}", with: "1")

        if let regex = try? NSRegularExpression(pattern: #"\{\{([^{}]*)\}\}"#) {
            let nsText = text as NSString
            let matchesList = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
            for match in matchesList {
                let variable = nsText.substring(with: match.range(at: 1))
                if variable != "keyword" {
                    throw ConversionError(reason: "searchUrl 含不支持的模板变量 {{\(variable)}}")
                }
            }
        }
        let withoutKeyword = text.replacingOccurrences(of: "{{keyword}}", with: "")
        if withoutKeyword.contains("{") || withoutKeyword.contains("}") {
            throw ConversionError(reason: "searchUrl 的模板语法无法识别")
        }
        if text.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            throw ConversionError(reason: "searchUrl 含空白字符")
        }
        guard text.unicodeScalars.count <= 2048 else {
            throw ConversionError(reason: "searchUrl 超过 2048 个字符")
        }

        let probe = text.replacingOccurrences(of: "{{keyword}}", with: "keyword")
        guard let url = URL(string: probe),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            throw ConversionError(reason: "searchUrl 不是合法的 http/https 地址")
        }
        if scheme == "http" && !policy.allowInsecureHTTP {
            throw ConversionError(reason: "searchUrl 是 http://（当前构建仅支持 HTTPS）")
        }
        return text
    }

    // MARK: - 目录页链接

    private static func convertTocURL(
        _ raw: String,
        origin: String,
        policy: SourceValidationPolicy
    ) throws -> JSONValue {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Legado：ruleBookInfo.tocUrl 为空表示目录与详情同页
        if text.isEmpty { return .string("{{bookUrl}}") }
        if text.hasPrefix("@js:") || text.contains("<js>") {
            throw ConversionError(reason: "目录页链接 tocUrl 含 JavaScript（不支持）")
        }
        if text.contains("{{") {
            let resolved = text.replacingOccurrences(of: "{{baseUrl}}", with: origin)
            if let regex = try? NSRegularExpression(pattern: #"\{\{([^{}]*)\}\}"#) {
                let nsText = resolved as NSString
                let matchesList = regex.matches(in: resolved, options: [], range: NSRange(location: 0, length: nsText.length))
                for match in matchesList {
                    let variable = nsText.substring(with: match.range(at: 1))
                    if variable != "bookUrl" {
                        throw ConversionError(reason: "目录页链接 tocUrl 含不支持的模板变量 {{\(variable)}}")
                    }
                }
            }
            let withoutBookURL = resolved.replacingOccurrences(of: "{{bookUrl}}", with: "")
            if withoutBookURL.contains("{") || withoutBookURL.contains("}") {
                throw ConversionError(reason: "目录页链接 tocUrl 的模板语法无法识别")
            }
            if resolved.hasPrefix("http://") && !policy.allowInsecureHTTP {
                throw ConversionError(reason: "目录页链接 tocUrl 是 http://（当前构建仅支持 HTTPS）")
            }
            if !resolved.hasPrefix("https://") && !resolved.hasPrefix("http://") && !resolved.hasPrefix("{{bookUrl}}") && !resolved.hasPrefix("/") {
                throw ConversionError(reason: "目录页链接 tocUrl 的模板格式不支持")
            }
            return .string(resolved)
        }
        if text.hasPrefix("https://") || text.hasPrefix("http://") {
            if text.hasPrefix("http://") && !policy.allowInsecureHTTP {
                throw ConversionError(reason: "目录页链接 tocUrl 是 http://（当前构建仅支持 HTTPS）")
            }
            guard let url = URL(string: text), url.host?.isEmpty == false else {
                throw ConversionError(reason: "目录页链接 tocUrl 不是合法 URL")
            }
            return .string(text)
        }
        if text.hasPrefix("/") {
            return .string(origin + text)
        }
        return try convertSelector(text, context: "目录页链接 tocUrl", defaultAttr: "href", list: false)
    }

    // MARK: - 选择器 / 提取器

    /// 把 Legado 选择器转换为 v1 提取器（字符串简写或对象）。
    ///
    /// - `defaultAttr` 非空时表示这是 URL / 属性字段：未写后缀的 CSS 选择器按该属性提取（返回对象形式）；
    /// - `list == true` 表示列表提取器：不接受属性提取与倒序前缀。
    private static func convertSelector(
        _ raw: String,
        context: String,
        defaultAttr: String?,
        list: Bool
    ) throws -> JSONValue {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw ConversionError(reason: "\(context) 规则为空")
        }
        if text.contains("@js:") || text.contains("<js>") {
            throw ConversionError(reason: "\(context) 使用 JavaScript（不支持）")
        }
        if text.hasPrefix("@XPath:") || text.hasPrefix("@Xpath:") || text.hasPrefix("@xpath:") || text.hasPrefix("//") {
            throw ConversionError(reason: "\(context) 使用 XPath（不支持）")
        }
        if list && (text.hasPrefix("-") || text.hasPrefix("+")) {
            throw ConversionError(reason: "\(context) 使用倒序 / 合并前缀（不支持）")
        }

        // Legado 字段级净化后缀（`选择器##正则##替换`）：v1 字段提取不支持后处理，这里剥离净化部分
        if let cleanup = text.range(of: "##") {
            text = String(text[..<cleanup.lowerBound])
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else {
            throw ConversionError(reason: "\(context) 规则为空")
        }

        // JSONPath
        if text.hasPrefix("@json:") || text.hasPrefix("@JSON:") {
            var expr = String(text.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expr.isEmpty else {
                throw ConversionError(reason: "\(context) 的 JSONPath 为空")
            }
            if !expr.hasPrefix("$") {
                expr = expr.hasPrefix("[") ? "$" + expr : "$." + expr
            }
            guard expr.unicodeScalars.count <= 1024 else {
                throw ConversionError(reason: "\(context) 的 JSONPath 超过 1024 个字符")
            }
            return .string("jsonpath:\(expr)")
        }
        // Legado 的 JSON 规则也常省略 @json: 前缀，直接写 $.xxx / $[0]
        if text.hasPrefix("$.") || text.hasPrefix("$[") {
            guard text.unicodeScalars.count <= 1024 else {
                throw ConversionError(reason: "\(context) 的 JSONPath 超过 1024 个字符")
            }
            return .string("jsonpath:\(text)")
        }

        // CSS 前缀
        if text.hasPrefix("@css:") || text.hasPrefix("@CSS:") {
            text = String(text.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw ConversionError(reason: "\(context) 规则为空")
            }
        }

        // 后缀：@text / @href / @src 等
        var expr = text
        var explicitAttr: String?
        var explicitText = false
        if let atRange = expr.range(of: "@", options: .backwards) {
            let suffix = String(expr[atRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let base = String(expr[..<atRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = suffix.lowercased()
            if ["text", "owntext", "textnodes"].contains(lower) {
                expr = base
                explicitText = true
            } else if lower == "html" || lower == "all" || lower == "innerhtml" || lower == "outerhtml" {
                throw ConversionError(reason: "\(context) 使用 @\(suffix) 提取（不支持）")
            } else if suffix.range(of: "^[A-Za-z_:][-A-Za-z0-9_:.]*$", options: .regularExpression) != nil {
                guard !list else {
                    throw ConversionError(reason: "\(context) 列表选择器带 @\(suffix) 后缀（不支持）")
                }
                expr = base
                explicitAttr = suffix
            } else {
                throw ConversionError(reason: "\(context) 使用不支持的 @\(suffix) 后缀")
            }
        }
        expr = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expr.isEmpty else {
            throw ConversionError(reason: "\(context) 规则为空")
        }

        // 旧式单段选择器：class.x / id.x / tag.x
        if expr.range(of: "^(class|tag|id)\\.[A-Za-z0-9_-]+$", options: .regularExpression) != nil {
            let parts = expr.components(separatedBy: ".")
            if parts.count == 2 {
                switch parts[0] {
                case "class":
                    expr = "." + parts[1]
                case "id":
                    expr = "#" + parts[1]
                default:
                    expr = parts[1]
                }
            }
        } else if expr.hasPrefix("class.") || expr.hasPrefix("id.") || expr.hasPrefix("tag.") || expr.hasPrefix("text.") {
            throw ConversionError(reason: "\(context) 使用 Legado 旧式多段选择器语法（不支持）")
        }

        // 组合选择器 / 模板
        if expr.contains("&&") || expr.contains("||") || expr.contains("%%") || expr.contains("{{") || expr.contains("}}") {
            throw ConversionError(reason: "\(context) 使用 Legado 组合或模板语法（不支持）")
        }
        guard expr.unicodeScalars.count <= 1024 else {
            throw ConversionError(reason: "\(context) 选择器超过 1024 个字符")
        }

        if explicitText || (explicitAttr == nil && defaultAttr == nil) {
            return .string("css:\(expr)")
        }
        let attr = explicitAttr ?? defaultAttr ?? "text"
        return .object([
            "engine": .string("css"),
            "expr": .string(expr),
            "attr": .string(attr),
        ])
    }

    // MARK: - 正文清理

    /// `replaceRegex` → v1 `clean` 中的 `regex` 删除步骤（仅保留「替换为空」的条目，最多 30 条）。
    private static func convertCleanRules(_ raw: String) -> [JSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var result: [JSONValue] = []
        for rawLine in trimmed.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") && !line.hasPrefix("##") { continue }
            guard line.hasPrefix("##") else { continue }
            let body = String(line.dropFirst(2))
            let parts = body.components(separatedBy: "##")
            let pattern = parts[0]
            let replacement = parts.count > 1 ? parts.dropFirst().joined(separator: "##") : ""
            guard !pattern.isEmpty else { continue }
            // 带替换文本的净化无法在 v1 表达（v1 regex 清理只删除匹配），直接丢弃
            guard replacement.isEmpty else { continue }
            guard pattern.unicodeScalars.count <= 1024 else { continue }
            guard (try? NSRegularExpression(pattern: pattern)) != nil else { continue }
            if result.count >= 30 { break }
            result.append(.string("regex:\(pattern)"))
        }
        return result
    }
}
