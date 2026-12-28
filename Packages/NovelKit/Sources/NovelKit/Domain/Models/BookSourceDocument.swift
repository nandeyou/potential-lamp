import Foundation

// MARK: - 请求策略

/// 书源 `request` 字段（单书源网络策略）。
///
/// 解码时缺省字段按 `SourceRequestDefaults` 补齐：`timeoutSeconds=15`、`retries=1`、`minIntervalMs=1000`；
/// `userAgent` 仅在给出时保留。编码时总是输出前三个字段，`userAgent` 为 nil 时省略。
public struct SourceRequest: Codable, Equatable, Sendable {

    public var timeoutSeconds: Int
    public var retries: Int
    public var minIntervalMs: Int
    public var userAgent: String?

    public init(
        timeoutSeconds: Int = SourceRequestDefaults.timeoutSeconds,
        retries: Int = SourceRequestDefaults.retries,
        minIntervalMs: Int = SourceRequestDefaults.minIntervalMs,
        userAgent: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.retries = retries
        self.minIntervalMs = minIntervalMs
        self.userAgent = userAgent
    }

    private enum CodingKeys: String, CodingKey {
        case timeoutSeconds
        case retries
        case minIntervalMs
        case userAgent
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? SourceRequestDefaults.timeoutSeconds
        retries = try container.decodeIfPresent(Int.self, forKey: .retries) ?? SourceRequestDefaults.retries
        minIntervalMs = try container.decodeIfPresent(Int.self, forKey: .minIntervalMs) ?? SourceRequestDefaults.minIntervalMs
        userAgent = try container.decodeIfPresent(String.self, forKey: .userAgent)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try container.encode(retries, forKey: .retries)
        try container.encode(minIntervalMs, forKey: .minIntervalMs)
        try container.encodeIfPresent(userAgent, forKey: .userAgent)
    }
}

// MARK: - 提取器

/// 提取器引擎（设计方案 3.3）。`xpath` 为可选扩展，校验通过但需要引擎开关，测试/搜索时可能返回不支持。
public enum ExtractorEngine: String, Codable, Sendable, CaseIterable {
    case css
    case regex
    case jsonpath
    case xpath
}

/// 对象形式的提取器：`{"engine": "...", "expr": "...", "attr": "...", "group": 0, "flags": "i"}`。
/// 引擎相关选项（`attr` 仅 css，`group` / `flags` 仅 regex）由 L2 校验保证。
public struct ExtractorObject: Codable, Equatable, Sendable {
    public var engine: ExtractorEngine
    public var expr: String
    public var attr: String?
    public var group: Int?
    public var flags: String?
}

/// 单个提取器：字符串简写 `"css:selector"` / `"regex:pattern"` / `"jsonpath:$.x"` / `"xpath://div"`，或对象形式。
public enum Extractor: Equatable, Sendable {

    case shorthand(engine: ExtractorEngine, expr: String)
    case object(ExtractorObject)

    /// 解析字符串简写：第一个 `:` 之前的必须是合法引擎名，之后必须非空；不合法返回 nil。
    static func parseShorthand(_ text: String) -> (engine: ExtractorEngine, expr: String)? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let prefix = String(text[text.startIndex..<colon])
        guard let engine = ExtractorEngine(rawValue: prefix) else { return nil }
        let expr = String(text[text.index(after: colon)...])
        guard !expr.isEmpty else { return nil }
        return (engine, expr)
    }

    /// 字符串简写形式（对象形式时返回 nil）。
    public var shorthandText: String? {
        if case let .shorthand(engine, expr) = self {
            return "\(engine.rawValue):\(expr)"
        }
        return nil
    }

    public var engine: ExtractorEngine {
        switch self {
        case let .shorthand(engine, _):
            return engine
        case let .object(object):
            return object.engine
        }
    }

    public var expr: String {
        switch self {
        case let .shorthand(_, expr):
            return expr
        case let .object(object):
            return object.expr
        }
    }

    public var usesXPath: Bool { engine == .xpath }
}

extension Extractor: Codable {

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            guard let parsed = Self.parseShorthand(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "提取器简写缺少合法的引擎前缀")
            }
            self = .shorthand(engine: parsed.engine, expr: parsed.expr)
        } else {
            self = .object(try container.decode(ExtractorObject.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .shorthand(engine, expr):
            try container.encode("\(engine.rawValue):\(expr)")
        case let .object(object):
            try container.encode(object)
        }
    }
}

/// 非 URL 字段：单个提取器，或按顺序执行的提取器管道（1–6 个，Schema 的 `field`）。
public enum Field: Equatable, Sendable {

    case single(Extractor)
    case pipe([Extractor])

    public var extractors: [Extractor] {
        switch self {
        case let .single(extractor):
            return [extractor]
        case let .pipe(extractors):
            return extractors
        }
    }

    public var usesXPath: Bool { extractors.contains { $0.usesXPath } }
}

extension Field: Codable {

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let pipe = try? container.decode([Extractor].self) {
            self = .pipe(pipe)
        } else {
            self = .single(try Extractor(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .single(extractor):
            try container.encode(extractor)
        case let .pipe(extractors):
            try container.encode(extractors)
        }
    }
}

/// URL 字段（设计方案 3.3 / Schema 的 `urlField`）：
/// - 不带引擎前缀的字符串是 URL 或模板（`{{bookUrl}}` / `{{chapterUrl}}` 等）；
/// - 带引擎前缀的字符串按提取器简写处理；对象是提取器；数组是提取器管道。
public enum URLField: Equatable, Sendable {

    case template(String)
    case extractor(Extractor)
    case pipe([Extractor])

    public var extractors: [Extractor] {
        switch self {
        case .template:
            return []
        case let .extractor(extractor):
            return [extractor]
        case let .pipe(extractors):
            return extractors
        }
    }

    public var usesXPath: Bool { extractors.contains { $0.usesXPath } }
}

extension URLField: Codable {

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            if let parsed = Extractor.parseShorthand(text) {
                self = .extractor(.shorthand(engine: parsed.engine, expr: parsed.expr))
            } else {
                self = .template(text)
            }
        } else if let pipe = try? container.decode([Extractor].self) {
            self = .pipe(pipe)
        } else {
            self = .extractor(.object(try container.decode(ExtractorObject.self)))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .template(text):
            try container.encode(text)
        case let .extractor(extractor):
            try container.encode(extractor)
        case let .pipe(extractors):
            try container.encode(extractors)
        }
    }
}

// MARK: - 清理规则

/// `clean` 步骤可用的引擎（`jsonpath` 不适用于清理）。
public enum CleanEngine: String, Codable, Sendable, CaseIterable {
    case css
    case regex
    case xpath
}

/// 正文清理步骤（设计方案 3.4）：`css` / `xpath` 删除 DOM 节点，`regex` 在最终正文纯文本上删除匹配。
/// 字符串简写（`"css:aside.ad"`、`"regex:..."`）或对象形式（`flags` 仅 regex 可用）。
public struct CleanRule: Equatable, Sendable {

    public var engine: CleanEngine
    public var expr: String
    public var flags: String?

    public init(engine: CleanEngine, expr: String, flags: String? = nil) {
        self.engine = engine
        self.expr = expr
        self.flags = flags
    }

    static func parseShorthand(_ text: String) -> CleanRule? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let prefix = String(text[text.startIndex..<colon])
        guard let engine = CleanEngine(rawValue: prefix) else { return nil }
        let expr = String(text[text.index(after: colon)...])
        guard !expr.isEmpty else { return nil }
        return CleanRule(engine: engine, expr: expr)
    }

    public var usesXPath: Bool { engine == .xpath }
}

extension CleanRule: Codable {

    private struct ObjectForm: Codable {
        var engine: CleanEngine
        var expr: String
        var flags: String?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            guard let parsed = Self.parseShorthand(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "清理规则简写缺少合法的引擎前缀")
            }
            self = parsed
        } else {
            let object = try container.decode(ObjectForm.self)
            self.init(engine: object.engine, expr: object.expr, flags: object.flags)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let flags {
            try container.encode(ObjectForm(engine: engine, expr: expr, flags: flags))
        } else {
            try container.encode("\(engine.rawValue):\(expr)")
        }
    }
}

// MARK: - 规则与书源文档

/// 搜索规则（`rules.search`）。
public struct SearchRules: Codable, Equatable, Sendable {
    public var list: Extractor
    public var name: Field
    public var author: Field
    public var detailUrl: URLField
    public var latestChapter: Field?
}

/// 详情规则（`rules.detail`）。
public struct DetailRules: Codable, Equatable, Sendable {
    public var name: Field
    public var author: Field
    public var intro: Field
    public var coverUrl: URLField
    public var tocUrl: URLField
}

/// 目录规则（`rules.toc`）。
public struct TocRules: Codable, Equatable, Sendable {
    public var list: Extractor
    public var name: Field
    public var url: URLField
}

/// 正文规则（`rules.content`）。
public struct ContentRules: Codable, Equatable, Sendable {
    public var url: URLField?
    public var clean: [CleanRule]
    public var text: Field
}

/// 四阶段规则（`rules`）。
public struct SourceRules: Codable, Equatable, Sendable {
    public var search: SearchRules
    public var detail: DetailRules
    public var toc: TocRules
    public var content: ContentRules
}

/// 书源文档：与 `docs/schema/book-source.schema.json` 一一对应（字段名、可选性、结构）。
///
/// 解码前必须先通过 `SourceValidator` 的 L1 + L2 校验（Schema 的 `additionalProperties:false`、
/// 长度/正则/枚举/取值范围等约束都在校验器里完成，`Codable` 只负责把已校验的 JSON 映射为强类型）。
/// `request` 可为 nil（原始 JSON 省略了该对象）；`SourceNormalizer.normalize` 会补上缺省值。
public struct BookSourceDocument: Codable, Equatable, Sendable {

    public var schemaVersion: Int
    public var id: String
    public var name: String
    public var enabled: Bool
    public var charset: SourceCharset
    public var queryCharset: KeywordCharset?
    public var baseUrl: String
    public var searchUrl: String
    public var headers: [String: String]
    public var request: SourceRequest?
    public var rules: SourceRules

    /// 是否用到了 `xpath` 引擎（提取器或清理步骤）。为 true 时表示需要 XPath 引擎开关；不影响保存。
    public var usesXPath: Bool {
        let search = rules.search
        let detail = rules.detail
        let toc = rules.toc
        let content = rules.content
        return search.list.usesXPath
            || search.name.usesXPath
            || search.author.usesXPath
            || search.detailUrl.usesXPath
            || (search.latestChapter?.usesXPath ?? false)
            || detail.name.usesXPath
            || detail.author.usesXPath
            || detail.intro.usesXPath
            || detail.coverUrl.usesXPath
            || detail.tocUrl.usesXPath
            || toc.list.usesXPath
            || toc.name.usesXPath
            || toc.url.usesXPath
            || (content.url?.usesXPath ?? false)
            || content.text.usesXPath
            || content.clean.contains { $0.usesXPath }
    }
}
