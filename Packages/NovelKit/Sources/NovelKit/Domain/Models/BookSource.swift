import Foundation
import GRDB

/// 响应解码字符集（书源 `charset` 字段）。
public enum SourceCharset: String, Codable, Sendable, CaseIterable {
    case auto = "auto"
    case utf8 = "utf-8"
    case gbk = "gbk"
    case gb18030 = "gb18030"
}

/// 关键字编码字符集（书源可选 `queryCharset` 字段，不含 auto）。
public enum KeywordCharset: String, Codable, Sendable, CaseIterable {
    case utf8 = "utf-8"
    case gbk = "gbk"
    case gb18030 = "gb18030"
}

/// 书源，对应表 `book_source`（设计方案 2.3）。
///
/// 四个 JSON 列（headers/request/rules/raw）都由同一个已通过校验的书源文档派生，并必须在同一事务写入，
/// 避免列与 `raw_json` 不一致。解析后的规则文档类型（`BookSourceDocument`）在 M1 批次 3 引入。
public struct BookSource: FetchableRecord, PersistableRecord, Sendable, Equatable {

    public static let databaseTableName = "book_source"

    /// 来自书源 JSON 的 `id`（小写字母/数字/._-，2..64 位）。
    public var id: String
    public var name: String
    /// 是否参与聚合搜索与测试。
    public var enabled: Bool
    /// 书源格式版本，目前固定为 1。
    public var schemaVersion: Int
    /// 响应解码方式。
    public var charset: SourceCharset
    /// 关键字编码字符集；nil 表示按 Schema 缺省规则推导（charset 为 gbk/gb18030 则沿用，否则 utf-8）。
    public var queryCharset: KeywordCharset?
    public var baseURL: String
    public var searchURL: String
    /// 规范化 JSON 对象（请求头）。
    public var headersJSON: String
    /// 规范化 JSON（timeoutSeconds / retries / minIntervalMs / userAgent，已补齐缺省值）。
    public var requestJSON: String
    /// 规范化规则对象（引擎直接解码）。
    public var rulesJSON: String
    /// 规范化后的完整书源（编辑器/导出用）。
    public var rawJSON: String
    public var createdAt: Double
    public var updatedAt: Double
    /// 最近一次测试时间（epoch 秒）。
    public var lastTestedAt: Double?
    /// 最近一次测试是否通过。
    public var lastTestOK: Bool?
    /// 最近一次测试的错误摘要（不含正文/敏感头）。
    public var lastError: String?

    public init(
        id: String,
        name: String,
        enabled: Bool,
        schemaVersion: Int = 1,
        charset: SourceCharset,
        queryCharset: KeywordCharset? = nil,
        baseURL: String,
        searchURL: String,
        headersJSON: String,
        requestJSON: String,
        rulesJSON: String,
        rawJSON: String,
        createdAt: Double,
        updatedAt: Double,
        lastTestedAt: Double? = nil,
        lastTestOK: Bool? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.schemaVersion = schemaVersion
        self.charset = charset
        self.queryCharset = queryCharset
        self.baseURL = baseURL
        self.searchURL = searchURL
        self.headersJSON = headersJSON
        self.requestJSON = requestJSON
        self.rulesJSON = rulesJSON
        self.rawJSON = rawJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastTestedAt = lastTestedAt
        self.lastTestOK = lastTestOK
        self.lastError = lastError
    }

    public init(row: Row) {
        id = row["id"]
        name = row["name"]
        enabled = row["enabled"]
        schemaVersion = row["schema_version"]
        let charsetRaw: String = row["charset"]
        charset = SourceCharset(rawValue: charsetRaw) ?? .auto
        let queryRaw: String? = row["query_charset"]
        queryCharset = queryRaw.flatMap(KeywordCharset.init(rawValue:))
        baseURL = row["base_url"]
        searchURL = row["search_url"]
        headersJSON = row["headers_json"]
        requestJSON = row["request_json"]
        rulesJSON = row["rules_json"]
        rawJSON = row["raw_json"]
        createdAt = row["created_at"]
        updatedAt = row["updated_at"]
        lastTestedAt = row["last_tested_at"]
        lastTestOK = row["last_test_ok"]
        lastError = row["last_error"]
    }

    public func encode(to container: inout PersistenceContainer) {
        container["id"] = id
        container["name"] = name
        container["enabled"] = enabled
        container["schema_version"] = schemaVersion
        container["charset"] = charset.rawValue
        container["query_charset"] = queryCharset?.rawValue
        container["base_url"] = baseURL
        container["search_url"] = searchURL
        container["headers_json"] = headersJSON
        container["request_json"] = requestJSON
        container["rules_json"] = rulesJSON
        container["raw_json"] = rawJSON
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
        container["last_tested_at"] = lastTestedAt
        container["last_test_ok"] = lastTestOK
        container["last_error"] = lastError
    }
}
