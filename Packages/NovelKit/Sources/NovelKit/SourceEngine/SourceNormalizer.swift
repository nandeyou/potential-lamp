import Foundation

/// 规范化后的书源：可直接组装为 `BookSource` 记录的四个 JSON 列与派生列。
public struct NormalizedSource: Equatable, Sendable {

    /// 补齐 `request` 缺省值后的文档。
    public var document: BookSourceDocument
    /// `headers` 的规范 JSON（键排序、不转义斜杠）。
    public var headersJSON: String
    /// `request` 补齐缺省值后的规范 JSON（始终含 timeoutSeconds / retries / minIntervalMs；userAgent 仅在给出时输出）。
    public var requestJSON: String
    /// `rules` 的规范 JSON。
    public var rulesJSON: String
    /// 规范化后的完整书源（`BookSource.rawJSON` 列；request 已补齐、键排序、queryCharset 缺省时省略）。
    public var rawJSON: String

    /// 组装为可入库的 `BookSource` 记录。
    ///
    /// - `now` 同时用作 `createdAt` / `updatedAt`（更新已有书源时 `BookSourceRepository` 会保留库中的 `created_at`）；
    /// - `enabled` 非空时覆盖文档里的 `enabled`（用于编辑保存等保留运行时开关的场景；`raw_json` 仍保持文档本身的值，
    ///   `BookSourceColumnCheck` 不比较 `enabled`）；导入时传 nil，取文档的 `enabled`；
    /// - `last_tested_at` / `last_test_ok` / `last_error` 一律为 nil（新导入或编辑后的书源需要重新测试）。
    public func makeBookSource(now: Double, enabled: Bool? = nil) -> BookSource {
        BookSource(
            id: document.id,
            name: document.name,
            enabled: enabled ?? document.enabled,
            schemaVersion: document.schemaVersion,
            charset: document.charset,
            queryCharset: document.queryCharset,
            baseURL: document.baseUrl,
            searchURL: document.searchUrl,
            headersJSON: headersJSON,
            requestJSON: requestJSON,
            rulesJSON: rulesJSON,
            rawJSON: rawJSON,
            createdAt: now,
            updatedAt: now
        )
    }
}

/// 书源规范化：把已通过 `SourceValidator` 的文档转成稳定、可入库的形式。
///
/// 规则：
/// - `request` 缺省（nil）时补成 `SourceRequest()`，默认值来自 `SourceRequestDefaults`
///   （`timeoutSeconds=15`、`retries=1`、`minIntervalMs=1000`；`userAgent` 不输出）——与批次 2a
///   `BookSourceColumnCheck` 核对 `request_json` / `raw_json` 时使用的是**同一组常量**；
/// - `queryCharset` 缺省时保持缺省（JSON 中省略，DB 列为 NULL，运行时按 Schema 缺省规则推导）；
/// - 所有 JSON 使用键排序、不转义斜杠（`/` 原样输出，URL 可读；同一文档多次输出逐字节一致）；
/// - `headersJSON` / `requestJSON` / `rulesJSON` 分别是 `rawJSON` 中 `headers` / `request` / `rules` 的同一份规范化结果，
///   因此必然通过 `BookSourceRepository` 的列一致性核对。
public enum SourceNormalizer {

    /// 规范化一份已校验的书源文档。
    public static func normalize(_ document: BookSourceDocument) throws -> NormalizedSource {
        var normalized = document
        if normalized.request == nil {
            normalized.request = SourceRequest()
        }
        let request = normalized.request ?? SourceRequest()
        do {
            let headersJSON = try canonicalJSONString(normalized.headers)
            let requestJSON = try canonicalJSONString(request)
            let rulesJSON = try canonicalJSONString(normalized.rules)
            let rawJSON = try canonicalJSONString(normalized)
            return NormalizedSource(
                document: normalized,
                headersJSON: headersJSON,
                requestJSON: requestJSON,
                rulesJSON: rulesJSON,
                rawJSON: rawJSON
            )
        } catch {
            throw AppError.validation(pointer: "", message: "书源文档无法规范化为 JSON")
        }
    }

    /// 从单源 JSON 数据一站式得到可入库的 `BookSource`：校验（L1 + L2）→ 规范化 → 组装记录。
    public static func prepare(
        data: Data,
        now: Double,
        enabled: Bool? = nil,
        policy: SourceValidationPolicy = .strictHTTPS
    ) throws -> BookSource {
        let document = try SourceValidator.validate(data: data, policy: policy)
        let normalized = try normalize(document)
        return normalized.makeBookSource(now: now, enabled: enabled)
    }

    /// 从单源 JSON 文本一站式得到可入库的 `BookSource`（同 `prepare(data:...)`）。
    public static func prepare(
        jsonText: String,
        now: Double,
        enabled: Bool? = nil,
        policy: SourceValidationPolicy = .strictHTTPS
    ) throws -> BookSource {
        guard let data = jsonText.data(using: .utf8) else {
            throw AppError.validation(pointer: "", message: "JSON 文本不是合法的 UTF-8")
        }
        return try prepare(data: data, now: now, enabled: enabled, policy: policy)
    }

    /// 键排序、不转义斜杠的紧凑 JSON 字符串。
    static func canonicalJSONString<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw AppError.validation(pointer: "", message: "书源文档无法编码为 UTF-8 JSON")
        }
        return text
    }
}
